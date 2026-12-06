/// What a script declares, where each name is visible, and the setup a completion reads the
/// device's block list from.
///
/// A completion has to know what is legal *at the caret* - `Script Language.md:1` makes the text
/// the whole program, so a name is legal only where the text declares it, above the line being
/// written, in a block that still encloses it, with nothing of the same name nearer. The parser's
/// tree cannot answer that: a document being typed has a partial word in it, so the parse refuses
/// and [ScriptProgram] is null. This pass therefore reads the lexer's own lines
/// ([ScriptLexResult]) and records each declaration with the scope it lives in, which is the same
/// information the parser consumes, before any grammar check can throw the tree away.
///
/// The setup is the second half: the block and field names the loaded device reports, so a
/// `@Block.Field` the editor offers is the setup's field and not a hardcoded one.
library;

import 'block_registry.dart' show blockInfoFor;
import 'name_fold.dart' show writeScriptName;
import 'script_ast.dart';
import 'script_lexer.dart';
import 'types.dart' show BlockType, DataType;

/// What a declared name is, for the kind a completion item shows and for the legality rule each
/// site applies (a condition takes a `bool`; an operand takes a value, not a type).
enum ScriptNameRole {
  /// `name := @Block.Field` - the field itself, read and written through the name.
  alias,

  /// `const type name = literal`.
  constant,

  /// `type name (= expression)?`, at the top level or in a block.
  variable,

  /// `struct Name:` - a type, never a value.
  struct,

  /// `(...) fn name(...):` - a call, never a value.
  function,

  /// One of a `fn`'s `type name` parameters.
  parameter,

  /// A `for` header's counter, element or position name.
  loopBinding,
}

/// One name the text declares, with the lines it is visible on.
///
/// [firstVisibleLine] is the line *after* the declaration (`Script Language.md:72`: a variable is
/// declared by its line, so its own initialiser cannot read it), and [scopeEnd] is the last line
/// of the block the declaration lives in, or [ScriptDeclaredName.noEnd] at the top level. A block
/// header's own bindings (`for` counters, `fn` parameters) start at the line after the header and
/// end with the header's block.
class ScriptDeclaredName {
  const ScriptDeclaredName({
    required this.name,
    required this.role,
    required this.line,
    required this.depth,
    required this.firstVisibleLine,
    required this.scopeEnd,
    required this.order,
    this.type,
    this.aliasField,
  }) : assert(order >= 0);

  /// The sentinel [scopeEnd] takes for a name declared where no line closes its block.
  static const int noEnd = 1 << 30;

  final String name;
  final ScriptNameRole role;

  /// The 1-based line the declaration stands on.
  final int line;

  /// The block depth of the declaration: 0 is the top level.
  final int depth;

  /// The first line the name may be read on.
  final int firstVisibleLine;

  /// The last line of the block [name] is declared in, [noEnd] for the top level.
  final int scopeEnd;

  /// The declaration's place in source order, so two names on one line keep the order they are
  /// written in (a `for` header's element before its position).
  final int order;

  /// The name's type, or null where the setup does not state it (an alias whose field the setup
  /// has no keys for).
  final ScriptType? type;

  /// The field an alias links, written `Block.Field`, so a completion can ask the setup for the
  /// type an alias's read and write hold. Null for every other role.
  final String? aliasField;

  /// Whether the name may be read on [line].
  bool visibleOn(int line) =>
      line >= firstVisibleLine && line <= scopeEnd;

  /// Whether the name is a value: something an operand can stand for.
  bool get isValue => switch (role) {
    ScriptNameRole.alias ||
    ScriptNameRole.constant ||
    ScriptNameRole.variable ||
    ScriptNameRole.parameter ||
    ScriptNameRole.loopBinding => true,
    ScriptNameRole.struct || ScriptNameRole.function => false,
  };

  @override
  String toString() => '$name (${role.name}, line $line)';
}

/// The written type starting at [at], or null when the tokens do not spell one.
///
/// A written type is `number`, `index`, `bool`, `colour`, `vector<n>`, `matrix<r, c>` or a struct
/// the program declares (`Script Language.md:24-25,90`). [next] is the first token after it.
({ScriptType type, int next})? scriptTypeAt(
  List<ScriptToken> tokens,
  int at, {
  Set<String> structs = const {},
}) {
  if (at < 0 || at >= tokens.length) return null;
  final token = tokens[at];
  if (token.kind != ScriptTokenKind.identifier) return null;
  switch (token.text) {
    case 'number':
      return (type: const ScriptType.number(), next: at + 1);
    case 'index':
      return (type: const ScriptType.index(), next: at + 1);
    case 'bool':
      return (type: const ScriptType.bool(), next: at + 1);
    case 'colour':
      return (type: const ScriptType.colour(), next: at + 1);
    case 'uint32':
      return (type: const ScriptType.uint32(), next: at + 1);
    case 'unknown':
      return (type: const ScriptType.unknown(), next: at + 1);
    case 'vector':
      if (at + 3 >= tokens.length) return null;
      if (!tokens[at + 1].isSymbol('<')) return null;
      // A length is a whole decimal (`Script Language.md:25`). A fraction, and a literal too
      // large for `int`, are no length the language has, so the answer here is "nothing", not an
      // exception ([scriptIntValue] would throw, and the type site is asked on every caret move
      // in the editor).
      final length = scriptWholeIntValue(tokens[at + 2]);
      if (length == null) return null;
      if (!tokens[at + 3].isSymbol('>')) return null;
      return (type: ScriptType.vector(length), next: at + 4);
    case 'matrix':
      if (at + 5 >= tokens.length) return null;
      if (!tokens[at + 1].isSymbol('<')) return null;
      final rows = scriptWholeIntValue(tokens[at + 2]);
      if (rows == null) return null;
      if (!tokens[at + 3].isSymbol(',')) return null;
      final columns = scriptWholeIntValue(tokens[at + 4]);
      if (columns == null) return null;
      if (!tokens[at + 5].isSymbol('>')) return null;
      return (
        type: ScriptType.matrix(rows, columns),
        next: at + 6,
      );
  }
  if (structs.contains(token.text)) {
    return (type: ScriptType.named(token.text), next: at + 1);
  }
  return null;
}

/// The type a device field's cells hold, as the compile states it.
///
/// `script_program_compiler.dart` is the one place a field's type becomes a script type: more than
/// one 4-byte cell is `vector<n>`, otherwise the `DataType` decides (`number`, `index`, `bool`,
/// `colour`). A completion must offer a field at the same type the compile would give it, or the
/// suggestion and the refusal would disagree.
ScriptType scriptTypeOfField({required int dataType, required int sizeBytes}) {
  final cells = sizeBytes ~/ 4;
  if (cells > 1) return ScriptType.vector(cells);
  return switch (DataType.fromValue(dataType)) {
    DataType.number => const ScriptType.number(),
    DataType.integer => const ScriptType.index(),
    DataType.bool_ => const ScriptType.bool(),
    DataType.colour => const ScriptType.colour(),
    // A `Uint32` row is its own type - one cell holding the field's raw 32-bit word - exactly as
    // the compile's own view of a field's metadata reads it (`_aliasTypeView`). Missing here, a
    // uint32 field was offered to the editor and the completion as `vector<1>`, which is a type
    // the field does not have (card t_f290608c).
    DataType.uint32 => const ScriptType.uint32(),
    _ => ScriptType.vector(cells < 1 ? 1 : cells),
  };
}

/// One field a `:=` may name: the written name (a space in the stored name is `_`), its type, and
/// the keys under it when the field is a multi-key record.
class ScriptSetupField {
  const ScriptSetupField({
    required this.name,
    required this.type,
    this.keys = const [],
    this.readOnly = false,
  });

  /// The name as the language writes it (`Script Language.md:100`): `Sample`, `Lux_value`.
  final String name;

  /// The type one access to the field holds, as the compile gives it
  /// ([scriptTypeOfField]).
  final ScriptType type;

  /// The types of the record's keys in order, for a field of several keys; empty when the setup
  /// does not state them or the field is one cell.
  final List<ScriptType> keys;

  /// Whether a store to the field is refused (`SCRIPT_COMPILE_READ_ONLY_NAME`).
  final bool readOnly;

  @override
  String toString() => '$name: ${type.text}';
}

/// One block the loaded setup offers: the block's written name and its fields, in the order the
/// device reports them.
class ScriptSetupBlock {
  const ScriptSetupBlock({required this.name, required this.fields});

  /// The block's name as the language writes it (`Panel`, `LED_Display`).
  final String name;

  final List<ScriptSetupField> fields;

  /// The field written [field], or null.
  ScriptSetupField? field(String field) {
    for (final candidate in fields) {
      if (candidate.name == field) return candidate;
    }
    return null;
  }

  @override
  String toString() => '$name: ${fields.length} field(s)';
}

/// The setup a completion reads: the loaded device's block list.
///
/// This is deliberately the device's list and not a table of known blocks: `Script Language.md:104`
/// has the app resolve a field "against the device's block metadata", so a block the device does
/// not carry must not be offered. An empty setup means "no block list" - the register sites then
/// answer nothing and say why, rather than guessing.
class ScriptSetup {
  const ScriptSetup({this.blocks = const []});

  final List<ScriptSetupBlock> blocks;

  bool get isEmpty => blocks.isEmpty;

  /// The block written [name], or null.
  ScriptSetupBlock? block(String name) {
    for (final candidate in blocks) {
      if (candidate.name == name) return candidate;
    }
    return null;
  }

  /// The field written `block.field`, or null.
  ScriptSetupField? field(String block, String field) =>
      this.block(block)?.field(field);

  /// Every field the setup offers, block by block in the device's order, as
  /// `Block.Field`.
  List<({ScriptSetupBlock block, ScriptSetupField field})> get fields => [
    for (final block in blocks)
      for (final field in block.fields) (block: block, field: field),
  ];
}

/// The setup the device reports, as the completion reads it.
///
/// [blocks] are the Register's reported blocks (`ReportedBlock`, reduced to the type and the name
/// this needs); [layout] is `RegisterClient.readStaticFieldLayout`'s answer, which is where a
/// field's declared type lives. A block the app has no metadata for (`block_registry.dart`) is
/// still listed by name with no fields: its name is the device's, and a field list would be
/// invented.
ScriptSetup scriptSetupFromDevice({
  required List<({int type, String name})> blocks,
  Map<int, List<({int field, int size, int type})>> layout = const {},
}) {
  final out = <ScriptSetupBlock>[];
  for (final block in blocks) {
    final info = blockInfoFor(BlockType.fromValue(block.type));
    final fields = <ScriptSetupField>[];
    final stated = layout[block.type] ?? const <({int field, int size, int type})>[];
    if (info != null && info.fields.isNotEmpty) {
      for (var i = 0; i < info.fields.length; i++) {
        final entry = stated.where((e) => e.field == i).firstOrNull;
        // A field the layout does not carry keeps the one type the registry states: a cell.
        fields.add(
          ScriptSetupField(
            name: writeScriptName(info.fields[i].name),
            type: scriptTypeOfField(
              dataType: entry?.type ?? DataType.number.value,
              sizeBytes: entry?.size ?? 4,
            ),
          ),
        );
      }
    }
    out.add(ScriptSetupBlock(name: writeScriptName(block.name), fields: fields));
  }
  return ScriptSetup(blocks: out);
}

/// Every name [lexed] declares, in source order, with the scope each lives in.
///
/// The pass reads the lines the parser reads. A declaration is recognised by the shape
/// `Script Language.md` gives it (`:16-22`): `name := @Block.Field`, `const type name = ...`,
/// `type name ...`, `struct name:`, `(...) fn name(...):`, and a `for` header's own bindings.
List<ScriptDeclaredName> scriptDeclarations(ScriptLexResult lexed) {
  final lines = lexed.lines;
  final structs = <String>{};
  for (final line in lines) {
    final tokens = line.tokens;
    if (line.depth != 0 || tokens.length < 2) continue;
    if (tokens[0].isName('struct') &&
        tokens[1].kind == ScriptTokenKind.identifier) {
      structs.add(tokens[1].text);
    }
  }
  final out = <ScriptDeclaredName>[];
  var order = 0;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final tokens = line.tokens;
    if (tokens.isEmpty) continue;
    // The last line of the block a name declared on this line lives in, and the last line of the
    // block a header on this line opens.
    final ownScopeEnd = _blockEnd(lines, i, line.depth);
    final bodyScopeEnd = _blockEnd(lines, i, line.depth + 1);

    void add(
      String name,
      ScriptNameRole role, {
      ScriptType? type,
      String? aliasField,
      int firstLine = -1,
      int? scopeEnd,
    }) {
      out.add(
        ScriptDeclaredName(
          name: name,
          role: role,
          line: line.number,
          depth: line.depth,
          firstVisibleLine: firstLine < 0 ? line.number + 1 : firstLine,
          scopeEnd: scopeEnd ?? ownScopeEnd,
          order: order++,
          type: type,
          aliasField: aliasField,
        ),
      );
    }

    // `const type name = ...`
    if (tokens[0].isName('const')) {
      final written = scriptTypeAt(tokens, 1, structs: structs);
      if (written != null &&
          written.next < tokens.length &&
          tokens[written.next].kind == ScriptTokenKind.identifier) {
        add(tokens[written.next].text, ScriptNameRole.constant, type: written.type);
      }
      continue;
    }

    // `struct Name:`
    if (tokens[0].isName('struct')) {
      if (tokens.length >= 2 && tokens[1].kind == ScriptTokenKind.identifier) {
        add(
          tokens[1].text,
          ScriptNameRole.struct,
          type: ScriptType.named(tokens[1].text),
        );
      }
      continue;
    }

    // A `for` header declares its counter, or its element and position, for its own block only.
    if (tokens[0].isName('for')) {
      _declareForBindings(
        tokens,
        add: (name, role, type) => add(
          name,
          role,
          type: type,
          firstLine: line.number + 1,
          scopeEnd: bodyScopeEnd,
        ),
        structs: structs,
      );
      continue;
    }

    // `(...) fn name(...)` - the results first, then the name and its parameters.
    final fn = tokens.indexWhere((token) => token.isName('fn'));
    if (fn > 0 && fn + 1 < tokens.length) {
      final name = tokens[fn + 1];
      if (name.kind == ScriptTokenKind.identifier) {
        add(name.text, ScriptNameRole.function);
      }
      for (final parameter in _paramsAfter(tokens, fn + 2, structs: structs)) {
        add(
          parameter.name,
          ScriptNameRole.parameter,
          type: parameter.type,
          firstLine: line.number + 1,
          scopeEnd: bodyScopeEnd,
        );
      }
      continue;
    }

    // `name := @Block.Field`
    if (tokens.length >= 2 &&
        tokens[0].kind == ScriptTokenKind.identifier &&
        tokens[1].isSymbol(':=')) {
      add(
        tokens[0].text,
        ScriptNameRole.alias,
        aliasField: _registerText(tokens, 2),
      );
      continue;
    }

    // `type name (= expression)?`, top level or block.
    final written = scriptTypeAt(tokens, 0, structs: structs);
    if (written != null &&
        written.next < tokens.length &&
        tokens[written.next].kind == ScriptTokenKind.identifier &&
        _isVariableLine(tokens, written.next)) {
      add(
        tokens[written.next].text,
        ScriptNameRole.variable,
        type: written.type,
      );
    }
  }
  return out;
}

/// The names of [lexed] readable on [line], shadow-resolved and in declaration order.
///
/// "Nothing shadowed" is the rule this function exists for: a name a nearer block declares hides
/// the one outside it, so a completion never offers a name the compiler would resolve to another
/// cell. The order is the winning declarations' source order (`ScriptDeclaredName.order`), which is
/// stable for a document and therefore assertable.
List<ScriptDeclaredName> scriptNamesVisibleAt(
  ScriptLexResult lexed,
  int line,
) => scriptVisibleNames(scriptDeclarations(lexed), line);

/// [scriptNamesVisibleAt] for a caller that already has the declaration list.
///
/// A correction scans every line of a document. Reading the declarations once for the whole
/// document rather than once per line is the difference between a scan that fits a keystroke and
/// one that does not: the list is the same for every line, and only the visibility filter changes.
List<ScriptDeclaredName> scriptVisibleNames(
  List<ScriptDeclaredName> declared,
  int line,
) {
  final winners = <String, ScriptDeclaredName>{};
  for (final entry in declared) {
    if (!entry.visibleOn(line)) continue;
    final held = winners[entry.name];
    if (held == null || _outranks(entry, held)) {
      winners[entry.name] = entry;
    }
  }
  final names = winners.values.toList()
    ..sort((a, b) => a.order.compareTo(b.order));
  return names;
}

/// The declared names [lexed] holds on [line] that are values (an operand can name them).
List<ScriptDeclaredName> scriptValuesVisibleAt(
  ScriptLexResult lexed,
  int line,
) =>
    [
      for (final declared in scriptNamesVisibleAt(lexed, line))
        if (declared.isValue) declared,
    ];

/// Whether [declared] is nearer than [held]: a deeper block wins, and within one depth a later
/// declaration does.
bool _outranks(ScriptDeclaredName declared, ScriptDeclaredName held) {
  if (declared.depth != held.depth) return declared.depth > held.depth;
  return declared.order > held.order;
}

/// The last 1-based line of the run of lines at [depth] or deeper that starts at [index].
///
/// A declaration at depth d lives in the block at depth d, which ends at the first later line
/// shallower than d. A block header at depth d opens the block at depth d + 1, so a binding it
/// declares is visible until the first later line at depth d or shallower.
int _blockEnd(List<ScriptSourceLine> lines, int index, int depth) {
  for (var i = index + 1; i < lines.length; i++) {
    if (lines[i].depth < depth) return lines[i - 1].number;
  }
  return ScriptDeclaredName.noEnd;
}

/// Whether the tokens from [nameAt] on spell a variable declaration: `name` and then nothing, an
/// `=`, an increment, or a subscript/assignment target.
bool _isVariableLine(List<ScriptToken> tokens, int nameAt) {
  if (nameAt + 1 >= tokens.length) return true;
  final next = tokens[nameAt + 1];
  return next.isSymbol('=') ||
      next.isSymbol('[') ||
      next.isSymbol('++') ||
      next.isSymbol('--') ||
      next.isSymbol('.'); // a struct-typed name's field: `frame f` is unusual, and harmless
}

/// The `type name` pairs of a parameter list starting at [at] (just past its `(`).
List<({String name, ScriptType type})> _paramsAfter(
  List<ScriptToken> tokens,
  int at, {
  Set<String> structs = const {},
}) {
  final out = <({String name, ScriptType type})>[];
  var i = at;
  while (i < tokens.length) {
    if (tokens[i].isSymbol(')')) break;
    final written = scriptTypeAt(tokens, i, structs: structs);
    if (written == null) {
      i++;
      continue;
    }
    if (written.next < tokens.length &&
        tokens[written.next].kind == ScriptTokenKind.identifier) {
      out.add((name: tokens[written.next].text, type: written.type));
      i = written.next + 1;
      continue;
    }
    i = written.next;
  }
  return out;
}

/// The counter (or element and position) a `for` header binds, for its own block.
void _declareForBindings(
  List<ScriptToken> tokens, {
  required void Function(String name, ScriptNameRole role, ScriptType? type) add,
  required Set<String> structs,
}) {
  var i = 1;
  if (i < tokens.length && tokens[i].isSymbol('(')) i++;
  // Indexed form: `index NAME = start, condition, step`.
  if (i + 1 < tokens.length &&
      tokens[i].isName('index') &&
      tokens[i + 1].kind == ScriptTokenKind.identifier) {
    add(tokens[i + 1].text, ScriptNameRole.loopBinding, const ScriptType.index());
    return;
  }
  // Selector form: `type NAME, index NAME, source`.
  final written = scriptTypeAt(tokens, i, structs: structs);
  if (written == null) return;
  if (written.next < tokens.length &&
      tokens[written.next].kind == ScriptTokenKind.identifier) {
    add(
      tokens[written.next].text,
      ScriptNameRole.loopBinding,
      written.type,
    );
  }
  final indexAt = tokens.indexWhere((token) => token.isName('index'), written.next);
  if (indexAt >= 0 && indexAt + 1 < tokens.length) {
    final name = tokens[indexAt + 1];
    if (name.kind == ScriptTokenKind.identifier) {
      add(name.text, ScriptNameRole.loopBinding, const ScriptType.index());
    }
  }
}

/// What a declared name holds, as the setup states it.
///
/// A variable, a parameter and a loop binding carry their written type. An alias carries none
/// (`Script Language.md:92`): it is the field, not a copy, so its type is the setup field's - and
/// null when the setup does not state that field, because a guessed type is a suggestion the
/// compile could refuse.
ScriptType? scriptTypeOfName(ScriptDeclaredName declared, ScriptSetup setup) {
  final written = declared.type;
  if (written != null) return written;
  final field = declared.aliasField;
  if (field == null) return null;
  final dot = field.indexOf('.');
  if (dot <= 0) return null;
  return setup.field(field.substring(0, dot), field.substring(dot + 1))?.type;
}

/// The `type name` list a `struct` [name] declares, in declaration order.
///
/// Empty when the text declares no such struct: a member offer for an unknown struct is no offer.
List<({String name, ScriptType type})> scriptStructFields(
  ScriptLexResult lexed,
  String name,
) {
  final lines = lexed.lines;
  for (var i = 0; i < lines.length; i++) {
    final tokens = lines[i].tokens;
    if (!tokens[0].isName('struct') || tokens.length < 2) continue;
    if (tokens[1].text != name) continue;
    final out = <({String name, ScriptType type})>[];
    for (var j = i + 1; j < lines.length; j++) {
      final inner = lines[j];
      if (inner.depth <= lines[i].depth) break;
      final written = scriptTypeAt(inner.tokens, 0);
      if (written != null &&
          written.next < inner.tokens.length &&
          inner.tokens[written.next].kind == ScriptTokenKind.identifier) {
        out.add((name: inner.tokens[written.next].text, type: written.type));
      }
    }
    return out;
  }
  return const [];
}

/// The `Block.Field` an address at [at] writes, in the language's one form: `@`, then a block
/// component, a field component and an optional key. Each component may be a name or a number
/// (`@LeftEye.Pupil.Size`, `@LeftEye.10.4`, `@Fan[0].Value`, `@0.1.5.4`), so this reads the tokens
/// the way the parser does rather than assuming two identifiers - a named block with a numeric
/// field must still resolve to the field it names.
String? _registerText(List<ScriptToken> tokens, int at) {
  if (at >= tokens.length || !tokens[at].isSymbol('@')) return null;
  final components = <String>[];
  var i = at + 1;
  while (i < tokens.length && components.length < 2) {
    final token = tokens[i];
    if (token.kind != ScriptTokenKind.identifier &&
        token.kind != ScriptTokenKind.decimal) {
      break;
    }
    final part = StringBuffer(token.text);
    i++;
    // A bracket run after a component is the BLOCK's own: `Fan[0]`'s instance, which is part of the
    // block's text. A bracket after the field is the subscript spelling the compile refuses (a key
    // is a component, `@Block.Field.4`), so it is read past and never part of the address; a third
    // dotted component is a key, and it does not change which field the setup states.
    if (i < tokens.length && tokens[i].isSymbol('[')) {
      final start = i;
      var depth = 0;
      while (i < tokens.length) {
        if (tokens[i].isSymbol('[')) depth++;
        if (tokens[i].isSymbol(']')) {
          depth--;
          i++;
          if (depth == 0) break;
          continue;
        }
        i++;
      }
      if (components.isEmpty) {
        part.write(tokens.sublist(start, i).map((t) => t.text).join());
      }
    }
    components.add(part.toString());
    if (i < tokens.length && tokens[i].isSymbol('.')) {
      i++;
      continue;
    }
    break;
  }
  // Two components are the address a declared name links (`Block.Field`); a third names a key of
  // that field, which does not change which field the setup states for the name.
  if (components.length < 2) return null;
  return components.join('.');
}
