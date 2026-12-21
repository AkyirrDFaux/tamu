/// What may be written at the caret: the completion a script's own text and the loaded setup make
/// legal there.
///
/// `Docs/Services/Script Language.md` is the specification. Every site below is one of its
/// sentences, and the item list is derived from the document being edited, never from a table of
/// guesses:
///
/// | site | the document | what is offered |
/// | --- | --- | --- |
/// | [ScriptCompletionSite.library] | `:225` "A constant file and a function library are outside the language for now" | nothing, and the note says so |
/// | [ScriptCompletionSite.registerBlock] | `:96` a field is written `@Block.Field` | the setup's block names |
/// | [ScriptCompletionSite.registerField] | `:96` the same sentence | the named block's fields |
/// | [ScriptCompletionSite.aliasField] | `:92` `name := @Block.Field` | the setup's fields, filtered to the struct the name declares (`:102`) |
/// | [ScriptCompletionSite.type] | `:16-22` a declaration states a type | the five scalar names and the declared structs |
/// | [ScriptCompletionSite.value] | `:12` names declared above the caret | the visible values, then `true`/`false` |
/// | [ScriptCompletionSite.condition] | `:146` "A condition is a `bool`" | the visible values whose type is `bool` |
/// | [ScriptCompletionSite.member] | `:137-144` the member list | the members the subject's type has |
/// | [ScriptCompletionSite.operator] | `:106-114` the binding order | the operators the left operand's type accepts |
/// | [ScriptCompletionSite.subscript] | `:184,134` an index at or above n is an error | `0`..`n-1`, never n |
///
/// Three rules the card states and this file enforces:
///
///  * **the replacement is the partial word only** - [ScriptCompletionResult.start]/`.end` are the
///    identifier token the caret is in, or an empty range at the caret, and nothing else on the
///    line is touched;
///  * **every item is legal where it is offered** - an item the compile would refuse is not in the
///    list (a name out of scope is not offered, a member is offered only on a subject whose type
///    has it, an out-of-range subscript is never offered), and `test/script_completion_test.dart`
///    compiles the completed document to prove it;
///  * **no completion inside a comment or a literal** - both answer with a named note and no items.
///
/// `vector<n>` and `matrix<r, c>` are deliberately NOT offered at a type site: each needs a length
/// the document has not written, so an inserted head would refuse at compile time. The list is the
/// five scalar names and the declared structs, and that is a documented limit, not an oversight.
library;

import 'script_ast.dart';
import 'script_lexer.dart';
import 'script_scope.dart';

/// The context the caret is in: which kind of item is legal, and what the completion is doing.
enum ScriptCompletionSite {
  /// After `use` - a library path. The language has no `use` yet.
  library,

  /// The block name of a `@Block.Field`, right after `@`.
  registerBlock,

  /// The field name of a `@Block.Field`, after `@Block.`.
  registerField,

  /// A render instruction's operand word, after `@r<number>`: `@r0.8.2`
  /// (`Script Language.md:27,96`). The render space is not the register space, so no block name
  /// is offered here.
  renderWord,

  /// The field a `:=` links, after the operator.
  aliasField,

  /// A type in a declaration: the line's first token, or after `const`.
  type,

  /// An operand in an expression.
  value,

  /// A block header's condition: `if (...)`, `while (...)`, `else if (...)`.
  condition,

  /// A member after a value and a `.`.
  member,

  /// A binary operator after a value.
  operator,

  /// An index inside a subscript.
  subscript,

  /// Inside a `//` comment.
  comment,

  /// Inside a number literal.
  literal,

  /// No site this completion knows: nothing is offered and the note says which.
  none,
}

/// The stable names a completion result reports, in the vocabulary of the front end's diagnostics.
abstract final class ScriptCompletionNotes {
  /// The caret is inside a `//` comment (`Script Language.md:6`).
  static const inComment = 'SCRIPT_COMPLETE_IN_COMMENT';

  /// The caret is inside a number literal, which is never completed (`Script Language.md:7`).
  static const inLiteral = 'SCRIPT_COMPLETE_IN_LITERAL';

  /// `use` names a library, and a constant file and a function library are outside the language
  /// (`Script Language.md:225`).
  static const noLibrary = 'SCRIPT_COMPLETE_NO_LIBRARY';

  /// The setup carries no block list, so nothing about `@Block.Field` can be offered without
  /// inventing a field the device does not have (`Script Language.md:104`).
  static const noSetup = 'SCRIPT_COMPLETE_NO_SETUP';

  /// A render word is three numbers (`@r<index>.<handle>.<word>`, `Script Language.md:27`), and
  /// its head `@r<number>` is not a block name: nothing is offered, and the note says the form.
  static const renderWord = 'SCRIPT_COMPLETE_RENDER_WORD';

  /// The subject's type is not known, so no member or operator is legal to suggest
  /// (`Script Language.md:137-144`).
  static const unknownSubject = 'SCRIPT_COMPLETE_UNKNOWN_SUBJECT';

  /// The subject's type has no member at all (`Script Language.md:137-144`).
  static const noMember = 'SCRIPT_COMPLETE_NO_MEMBER';
}

/// What one item is, so a reader (and the pane's ink) can tell a name from a type.
enum ScriptCompletionKind {
  type,
  value,
  alias,
  block,
  field,
  member,
  operator,
  subscriptIndex,
  literal,
}

/// One completion: the text an insertion writes, what it is, and one phrase about it.
class ScriptCompletionItem {
  const ScriptCompletionItem(this.label, this.kind, [this.detail = '']);

  /// The text the insertion writes, exactly as the language spells it (`sum()`, `@Panel.Frame`,
  /// `&&`).
  final String label;

  final ScriptCompletionKind kind;

  /// One phrase for the pane: what the item is, or where it comes from.
  final String detail;

  @override
  bool operator ==(Object other) =>
      other is ScriptCompletionItem &&
      other.label == label &&
      other.kind == kind &&
      other.detail == detail;

  @override
  int get hashCode => Object.hash(label, kind, detail);

  @override
  String toString() => '$label (${kind.name})';
}

/// What may be inserted at a caret: the items, the range they replace, and the site they are for.
///
/// [start] and [end] are the partial word's own span - the identifier token the caret is inside,
/// or an empty range at the caret - so accepting an item replaces that word and nothing else.
class ScriptCompletionResult {
  const ScriptCompletionResult({
    required this.site,
    required this.start,
    required this.end,
    this.items = const [],
    this.note,
  });

  final ScriptCompletionSite site;
  final int start;
  final int end;
  final List<ScriptCompletionItem> items;

  /// A stable name for why [items] is empty, when the site has an answer worth saying.
  final String? note;

  bool get isEmpty => items.isEmpty;

  /// The labels in order - what the pinned table in the tests asserts.
  List<String> get labels => [for (final item in items) item.label];

  /// [text] with [item] inserted over the replaced range: what accepting it would write.
  String applied(String text, ScriptCompletionItem item) =>
      text.replaceRange(start, end, item.label);

  @override
  String toString() =>
      '${site.name} [$start,$end): ${items.join(', ')}${note == null ? '' : ' ($note)'}';
}

/// The completion at [caret] in [text], against the loaded [setup].
///
/// Pure: the answer depends on the text, the caret and the setup, and no state is touched, so a
/// test asserts a document and an offset and the pane renders the same list.
ScriptCompletionResult scriptCompletionAt(
  String text,
  int caret, {
  ScriptSetup setup = const ScriptSetup(),
}) {
  final at = caret.clamp(0, text.length);
  final lexed = lexScript(text);
  final starts = _lineStarts(text);
  final lineNumber = _lineOf(text, at) + 1;
  final line = _lineAt(lexed, lineNumber);

  // `Script Language.md:6`: a comment takes the rest of its line, so nothing in it completes.
  for (final comment in lexed.comments) {
    if (at >= comment.offset && at <= comment.end) {
      return ScriptCompletionResult(
        site: ScriptCompletionSite.comment,
        start: at,
        end: at,
        note: ScriptCompletionNotes.inComment,
      );
    }
  }

  // The partial word the caret is inside: the identifier a keystroke has begun, or nothing. A
  // symbol the caret sits just after is NOT a partial word - `v.|` must complete a member of `v`,
  // not re-offer `v` over the dot - so only an identifier (or the number that refuses one) moves
  // the range back.
  var start = at;
  var end = at;
  ScriptToken? partial;
  for (final token in line?.tokens ?? const <ScriptToken>[]) {
    if (token.kind == ScriptTokenKind.symbol) continue;
    final offset = starts[lineNumber - 1] + token.column - 1;
    final tokenEnd = offset + token.text.length;
    if (at > offset && at <= tokenEnd) {
      partial = token;
      start = offset;
      end = tokenEnd;
      break;
    }
  }
  // The tokens already closed before the partial word; a caret at a token's start leaves that
  // token out, because it is what is about to be written.
  final before = <ScriptToken>[
    for (final token in line?.tokens ?? const <ScriptToken>[])
      if (starts[lineNumber - 1] + token.column - 1 + token.text.length <= start)
        token,
  ];

  // `@r<index>.<handle>.<word>` is the render space's address (`Script Language.md:27,96`): its
  // head is `r` and a number, never a block name, so no block is offered there - and a number
  // inside the address is not a literal the language refuses to complete.
  if (_isRenderAddressSite(before, partial)) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.renderWord,
      start: start,
      end: end,
      note: ScriptCompletionNotes.renderWord,
    );
  }

  if (partial != null &&
      (partial.kind == ScriptTokenKind.decimal ||
          partial.kind == ScriptTokenKind.hex)) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.literal,
      start: start,
      end: end,
      note: ScriptCompletionNotes.inLiteral,
    );
  }

  // `use` names a library, and the language has none.
  if (before.isNotEmpty && before.first.isName('use')) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.library,
      start: start,
      end: end,
      note: ScriptCompletionNotes.noLibrary,
    );
  }

  final register = _registerSite(before);
  if (register != null) {
    return _registerCompletion(register, setup, start: start, end: end, lexed: lexed);
  }

  if (before.isNotEmpty && before.last.isSymbol(':=')) {
    return _aliasCompletion(before, lexed, setup, start: start, end: end);
  }

  if (before.length >= 2 && before.last.isSymbol('.')) {
    return _memberCompletion(
      before,
      lexed,
      lineNumber,
      setup,
      start: start,
      end: end,
    );
  }

  if (before.isNotEmpty && before.last.isSymbol('[')) {
    return _subscriptCompletion(
      before,
      lexed,
      lineNumber,
      setup,
      start: start,
      end: end,
    );
  }

  if (before.isEmpty ||
      (before.length == 1 && before.first.isName('const'))) {
    return _typeCompletion(lexed, start: start, end: end);
  }

  if (_isConditionSite(before)) {
    return _conditionCompletion(
      lexed,
      lineNumber,
      setup,
      start: start,
      end: end,
    );
  }

  if (_isOperatorSite(text, before, start, partial)) {
    return _operatorCompletion(
      before,
      lexed,
      lineNumber,
      setup,
      start: start,
      end: end,
    );
  }

  return _valueCompletion(lexed, lineNumber, setup, start: start, end: end);
}

// -------------------------------------------------------------------------------------------------
// The sites
// -------------------------------------------------------------------------------------------------

/// Whether the caret is in a render address: `@r<number>` followed by nothing else yet, a `.`,
/// another number, or the head still being typed after the `@`.
///
/// The head is read by the lexer's own [scriptRenderIndex], the same reader the parser uses, so
/// completion and the parser cannot disagree about which names belong to the render space. A
/// register reference (`@Panel.Frame`) is not one, whatever the block is called.
bool _isRenderAddressSite(List<ScriptToken> before, ScriptToken? partial) {
  if (partial != null &&
      partial.kind == ScriptTokenKind.identifier &&
      scriptRenderIndex(partial.text) != null &&
      before.isNotEmpty &&
      before.last.isSymbol('@')) {
    return true;
  }
  var at = -1;
  for (var i = before.length - 1; i >= 0; i--) {
    if (before[i].isSymbol('@')) {
      at = i;
      break;
    }
  }
  if (at < 0) return false;
  final after = before.sublist(at + 1);
  if (after.isEmpty) return false;
  final head = after.first;
  if (head.kind != ScriptTokenKind.identifier ||
      scriptRenderIndex(head.text) == null) {
    return false;
  }
  if (after.length == 1) return true;
  return after[1].isSymbol('.') ||
      after[1].kind == ScriptTokenKind.decimal ||
      after[1].kind == ScriptTokenKind.hex;
}

/// `@`, `@Block`, or `@Block.` - a register reference's own name form (`Script Language.md:96`).
///
/// Returns the block name when the caret is past a `.`, and null otherwise, so the caller knows
/// whether it is completing a block or a field.
({String? block})? _registerSite(List<ScriptToken> before) {
  var at = -1;
  for (var i = before.length - 1; i >= 0; i--) {
    if (before[i].isSymbol('@')) {
      at = i;
      break;
    }
  }
  if (at < 0) return null;
  final after = before.sublist(at + 1);
  if (after.isEmpty) return (block: null);
  if (after.length == 1 && after.first.kind == ScriptTokenKind.identifier) {
    return (block: null);
  }
  if (after.length == 2 &&
      after[0].kind == ScriptTokenKind.identifier &&
      after[1].isSymbol('.')) {
    return (block: after[0].text);
  }
  return null;
}

ScriptCompletionResult _registerCompletion(
  ({String? block}) register,
  ScriptSetup setup,
  {required int start,
  required int end,
  required ScriptLexResult lexed}) {
  if (setup.isEmpty) {
    return ScriptCompletionResult(
      site: register.block == null
          ? ScriptCompletionSite.registerBlock
          : ScriptCompletionSite.registerField,
      start: start,
      end: end,
      note: ScriptCompletionNotes.noSetup,
    );
  }
  if (register.block == null) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.registerBlock,
      start: start,
      end: end,
      items: [
        for (final block in setup.blocks)
          ScriptCompletionItem(
            block.name,
            ScriptCompletionKind.block,
            '${block.fields.length} field(s)',
          ),
      ],
    );
  }
  final block = setup.block(register.block!);
  if (block == null) {
    // A block the setup does not carry: its fields are not the device's, so none is offered.
    return ScriptCompletionResult(
      site: ScriptCompletionSite.registerField,
      start: start,
      end: end,
      note: ScriptCompletionNotes.noSetup,
    );
  }
  return ScriptCompletionResult(
    site: ScriptCompletionSite.registerField,
    start: start,
    end: end,
    items: [
      for (final field in block.fields)
        ScriptCompletionItem(
          field.name,
          ScriptCompletionKind.field,
          field.type.text,
        ),
    ],
  );
}

/// `name := ` - the field the alias links (`Script Language.md:92`), filtered to the struct the
/// name declares (`:102`: a struct over a field "names one key for one field ... in count, type and
/// order").
ScriptCompletionResult _aliasCompletion(
  List<ScriptToken> before,
  ScriptLexResult lexed,
  ScriptSetup setup,
  {required int start,
  required int end}) {
  if (setup.isEmpty) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.aliasField,
      start: start,
      end: end,
      note: ScriptCompletionNotes.noSetup,
    );
  }
  final target = before.length >= 2 ? before[before.length - 2] : null;
  final declared = target != null &&
          target.kind == ScriptTokenKind.identifier
      ? _structFieldsOf(lexed, target.text)
      : null;
  final items = <ScriptCompletionItem>[];
  for (final entry in setup.fields) {
    if (declared != null && !_fieldFitsStruct(entry.field, declared)) continue;
    items.add(
      ScriptCompletionItem(
        '@${entry.block.name}.${entry.field.name}',
        ScriptCompletionKind.field,
        entry.field.type.text,
      ),
    );
  }
  return ScriptCompletionResult(
    site: ScriptCompletionSite.aliasField,
    start: start,
    end: end,
    items: items,
  );
}

/// Whether [field] can be the record a struct's fields describe: the same keys in the same order
/// when the setup states them, otherwise the same number of cells of the same type.
bool _fieldFitsStruct(ScriptSetupField field, List<ScriptType> fields) {
  if (field.keys.isNotEmpty) {
    if (field.keys.length != fields.length) return false;
    for (var i = 0; i < fields.length; i++) {
      if (field.keys[i] != fields[i]) return false;
    }
    return true;
  }
  if (fields.length == 1) return field.type == fields.first;
  return field.type.kind == ScriptTypeKind.vector &&
      field.type.vectorLength == fields.length &&
      fields.every((type) => type.kind == ScriptTypeKind.number);
}

/// The field types a `struct` [name] declares, or null when the text declares no such struct.
List<ScriptType>? _structFieldsOf(ScriptLexResult lexed, String name) {
  final lines = lexed.lines;
  for (var i = 0; i < lines.length; i++) {
    final tokens = lines[i].tokens;
    if (!tokens[0].isName('struct') || tokens.length < 2) continue;
    if (tokens[1].text != name) continue;
    final out = <ScriptType>[];
    for (var j = i + 1; j < lines.length; j++) {
      final inner = lines[j];
      if (inner.depth <= lines[i].depth) break;
      final written = scriptTypeAt(inner.tokens, 0);
      if (written != null) out.add(written.type);
    }
    return out;
  }
  return null;
}

/// The members `value.` may write (`Script Language.md:137-144`), from the subject's type.
ScriptCompletionResult _memberCompletion(
  List<ScriptToken> before,
  ScriptLexResult lexed,
  int lineNumber,
  ScriptSetup setup,
  {required int start,
  required int end}) {
  final subject = _typeOf(before, before.length - 2, lexed, lineNumber, setup);
  if (subject == null) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.member,
      start: start,
      end: end,
      note: ScriptCompletionNotes.unknownSubject,
    );
  }
  final labels = _membersOf(subject, lexed);
  if (labels.isEmpty) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.member,
      start: start,
      end: end,
      note: ScriptCompletionNotes.noMember,
    );
  }
  return ScriptCompletionResult(
    site: ScriptCompletionSite.member,
    start: start,
    end: end,
    items: [
      for (final label in labels)
        ScriptCompletionItem(
          label,
          label.endsWith('()') ? ScriptCompletionKind.member : ScriptCompletionKind.field,
          _memberDetail(subject, label),
        ),
    ],
  );
}

/// The member list for [type], in the order `Script Language.md:139-144` states it.
///
/// A struct-typed value's members are its own fields, read from the declaration the compile
/// resolves, so a field the struct does not have is never offered.
List<String> _membersOf(ScriptType type, ScriptLexResult lexed) {
  switch (type.kind) {
    case ScriptTypeKind.vector:
      return const ['size()', 'sum()', 'dot()'];
    case ScriptTypeKind.matrix:
      return const ['rows()', 'cols()'];
    case ScriptTypeKind.number:
      return const ['floor()', 'ceil()', 'round()'];
    case ScriptTypeKind.named:
      return [for (final field in scriptStructFields(lexed, type.name!)) field.name];
    case ScriptTypeKind.indexCell:
    case ScriptTypeKind.bool:
    case ScriptTypeKind.colour:
    case ScriptTypeKind.uint32:
      return const [];
    case ScriptTypeKind.unknown:
      // The cell's own type is not known, so no member of a type can be offered for it: `floor()`
      // on a raw word would be a guess (card t_e3198576).
      return const [];
  }
}

String _memberDetail(ScriptType type, String label) {
  final subject = type.text;
  if (label.endsWith('()')) return '$subject · ${label.substring(0, label.length - 2)}';
  return '$subject · field';
}

/// The indices a subscript may write: `0`..`n-1`, and never `n` (`Script Language.md:184`).
ScriptCompletionResult _subscriptCompletion(
  List<ScriptToken> before,
  ScriptLexResult lexed,
  int lineNumber,
  ScriptSetup setup,
  {required int start,
  required int end}) {
  final subject = _typeOf(before, before.length - 2, lexed, lineNumber, setup);
  var count = 0;
  if (subject != null && subject.kind == ScriptTypeKind.vector) {
    count = subject.vectorLength ?? 0;
    // `v[0, 1]` is refused on a vector (`:59`), so a comma still means the same list.
  } else if (subject != null && subject.kind == ScriptTypeKind.matrix) {
    final comma = before.lastIndexWhere((token) => token.isSymbol(','));
    final open = before.lastIndexWhere((token) => token.isSymbol('['));
    count = comma > open
        ? subject.matrixColumns ?? 0
        : subject.matrixRows ?? 0;
  } else {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.subscript,
      start: start,
      end: end,
      note: ScriptCompletionNotes.unknownSubject,
    );
  }
  return ScriptCompletionResult(
    site: ScriptCompletionSite.subscript,
    start: start,
    end: end,
    items: [
      for (var i = 0; i < count; i++)
        ScriptCompletionItem('$i', ScriptCompletionKind.subscriptIndex, 'index'),
    ],
  );
}

/// The types a declaration may state (`Script Language.md:16-22`).
ScriptCompletionResult _typeCompletion(
  ScriptLexResult lexed,
  {required int start,
  required int end}) {
  final structs = <String>[
    for (final line in lexed.lines)
      if (line.depth == 0 &&
          line.tokens.length >= 2 &&
          line.tokens[0].isName('struct') &&
          line.tokens[1].kind == ScriptTokenKind.identifier)
        line.tokens[1].text,
  ];
  return ScriptCompletionResult(
    site: ScriptCompletionSite.type,
    start: start,
    end: end,
    items: [
      for (final name in const [
        'bool',
        'colour',
        'index',
        'number',
        'uint32',
        'unknown',
      ])
        ScriptCompletionItem(name, ScriptCompletionKind.type, 'type'),
      for (final name in structs)
        ScriptCompletionItem(name, ScriptCompletionKind.type, 'struct'),
    ],
  );
}

/// The values a condition may name: the visible ones whose type is `bool`
/// (`Script Language.md:146`).
ScriptCompletionResult _conditionCompletion(
  ScriptLexResult lexed,
  int lineNumber,
  ScriptSetup setup,
  {required int start,
  required int end}) {
  return ScriptCompletionResult(
    site: ScriptCompletionSite.condition,
    start: start,
    end: end,
    items: [
      for (final declared in scriptValuesVisibleAt(lexed, lineNumber))
        if (scriptTypeOfName(declared, setup)?.kind == ScriptTypeKind.bool)
          ScriptCompletionItem(
            declared.name,
            ScriptCompletionKind.value,
            'bool · line ${declared.line}',
          ),
      const ScriptCompletionItem('true', ScriptCompletionKind.literal, 'bool'),
      const ScriptCompletionItem('false', ScriptCompletionKind.literal, 'bool'),
    ],
  );
}

/// The operators the left operand's type takes (`Script Language.md:106-116`).
ScriptCompletionResult _operatorCompletion(
  List<ScriptToken> before,
  ScriptLexResult lexed,
  int lineNumber,
  ScriptSetup setup,
  {required int start,
  required int end}) {
  final left = _typeOf(before, before.length - 1, lexed, lineNumber, setup);
  if (left == null) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.operator,
      start: start,
      end: end,
      note: ScriptCompletionNotes.unknownSubject,
    );
  }
  final labels = _operatorsOf(left);
  if (labels.isEmpty) {
    return ScriptCompletionResult(
      site: ScriptCompletionSite.operator,
      start: start,
      end: end,
      note: ScriptCompletionNotes.unknownSubject,
    );
  }
  return ScriptCompletionResult(
    site: ScriptCompletionSite.operator,
    start: start,
    end: end,
    items: [
      for (final label in labels)
        ScriptCompletionItem(label, ScriptCompletionKind.operator, left.text),
    ],
  );
}

/// The binary operators that take [left]: `&&`/`||` take two `bool`s, a comparison takes two
/// scalars of one representation, `.*`/`./` take two compounds of one shape, and `*`/`/` refuse
/// two compounds (`Script Language.md:118-126`).
List<String> _operatorsOf(ScriptType left) {
  switch (left.kind) {
    case ScriptTypeKind.bool:
      return const ['&&', '||', '==', '!='];
    case ScriptTypeKind.number:
      return const ['==', '!=', '<', '<=', '>', '>=', '+', '-', '*', '/'];
    case ScriptTypeKind.indexCell:
      return const ['+', '-', '<', '<=', '>', '>=', '==', '!='];
    case ScriptTypeKind.uint32:
      // Only the operators the compile allows between two `uint32` values: `+` (the 32-bit add)
      // and `%` (the remainder), plus the comparisons. `-` wraps below zero and `*`/`/` are
      // Q16.16, so neither is offered (card t_537d3062, G3).
      return const ['+', '%', '==', '!=', '<', '<=', '>', '>='];
    case ScriptTypeKind.vector:
    case ScriptTypeKind.matrix:
      return const ['+', '-', '.*', './'];
    case ScriptTypeKind.colour:
      return const ['==', '!='];
    case ScriptTypeKind.named:
      return const [];
    case ScriptTypeKind.unknown:
      // Nothing is stated about what the cell holds, so only the operators that need no type are
      // offered: a comparison compares two raw words (`Script Language.md` "Types", card
      // t_e3198576).
      return const ['==', '!='];
  }
}

/// The values an operand may name: the visible ones in declaration order, then the two bool
/// literals (`Script Language.md:12,7`).
ScriptCompletionResult _valueCompletion(
  ScriptLexResult lexed,
  int lineNumber,
  ScriptSetup setup,
  {required int start,
  required int end}) {
  return ScriptCompletionResult(
    site: ScriptCompletionSite.value,
    start: start,
    end: end,
    items: [
      for (final declared in scriptValuesVisibleAt(lexed, lineNumber))
        ScriptCompletionItem(
          declared.name,
          declared.role == ScriptNameRole.alias
              ? ScriptCompletionKind.alias
              : ScriptCompletionKind.value,
          '${scriptTypeOfName(declared, setup)?.text ?? 'value'} · line ${declared.line}',
        ),
      const ScriptCompletionItem('true', ScriptCompletionKind.literal, 'bool'),
      const ScriptCompletionItem('false', ScriptCompletionKind.literal, 'bool'),
    ],
  );
}

// -------------------------------------------------------------------------------------------------
// Places and types
// -------------------------------------------------------------------------------------------------

/// Whether the caret is in a block header's condition: the innermost open `(` before it belongs to
/// `if`, `while`, `else if`, or the second part of a `for` header (`Script Language.md:44-49,146`).
bool _isConditionSite(List<ScriptToken> before) {
  var depth = 0;
  for (var i = before.length - 1; i >= 0; i--) {
    final token = before[i];
    if (token.isSymbol(')')) {
      depth++;
      continue;
    }
    if (!token.isSymbol('(')) continue;
    if (depth > 0) {
      depth--;
      continue;
    }
    final head = i > 0 ? before[i - 1] : null;
    if (head == null) return false;
    if (head.isName('if') || head.isName('while')) return true;
    if (head.isName('for')) {
      var commas = 0;
      var inner = 0;
      for (var j = i + 1; j < before.length; j++) {
        final token = before[j];
        if (token.isSymbol('(') || token.isSymbol('[')) inner++;
        if (token.isSymbol(')') || token.isSymbol(']')) inner--;
        if (inner == 0 && token.isSymbol(',')) commas++;
      }
      return commas == 1;
    }
    return false;
  }
  return false;
}

/// Whether the caret stands where a binary operator belongs: after a value, with a space typed
/// since it.
bool _isOperatorSite(
  String text,
  List<ScriptToken> before,
  int start,
  ScriptToken? partial,
) {
  if (partial != null || before.isEmpty) return false;
  final last = before.last;
  final endsValue =
      last.kind == ScriptTokenKind.identifier ||
      last.kind == ScriptTokenKind.decimal ||
      last.kind == ScriptTokenKind.hex ||
      last.isSymbol(')') ||
      last.isSymbol(']');
  if (!endsValue) return false;
  // A word in a declaration position is not a value: `number` alone is a type, not an operand.
  if (before.length == 1 &&
      last.kind == ScriptTokenKind.identifier &&
      (scriptTypeNames.contains(last.text) || last.text == 'const')) {
    return false;
  }
  // The operator is written after a space: `a ` + caret, not `a` + caret.
  return start > 0 && start <= text.length && text[start - 1] == ' ';
}

/// The type of the value ending at [index] in [before], or null where this engine cannot tell.
///
/// It knows what an item needs: a declared name, a struct member, a call to a declared function or
/// a member, and a subscript. Anything else (an arithmetic expression, a bracket literal) is null,
/// and the caller offers nothing rather than guessing.
ScriptType? _typeOf(
  List<ScriptToken> before,
  int index,
  ScriptLexResult lexed,
  int lineNumber,
  ScriptSetup setup,
) {
  if (index < 0 || index >= before.length) return null;
  final token = before[index];
  if (token.isSymbol(']')) {
    // `name[...]` ends at the `]`: the element type of the target.
    var open = -1;
    var depth = 0;
    for (var i = index; i >= 0; i--) {
      if (before[i].isSymbol(']')) depth++;
      if (before[i].isSymbol('[')) {
        depth--;
        if (depth == 0) {
          open = i;
          break;
        }
      }
    }
    if (open <= 0) return null;
    final target = _typeOf(before, open - 1, lexed, lineNumber, setup);
    if (target == null) return null;
    if (target.kind == ScriptTypeKind.vector ||
        target.kind == ScriptTypeKind.matrix) {
      return const ScriptType.number();
    }
    return null;
  }
  if (token.isSymbol(')')) {
    // A call: `f(...)` or `value.member(...)`.
    var open = -1;
    var depth = 0;
    for (var i = index; i >= 0; i--) {
      if (before[i].isSymbol(')')) depth++;
      if (before[i].isSymbol('(')) {
        depth--;
        if (depth == 0) {
          open = i;
          break;
        }
      }
    }
    if (open <= 0) return null;
    final callee = before[open - 1];
    if (callee.kind != ScriptTokenKind.identifier) return null;
    if (open >= 2 && before[open - 2].isSymbol('.')) {
      return _memberType(callee.text);
    }
    for (final declared in scriptNamesVisibleAt(lexed, lineNumber)) {
      if (declared.name == callee.text && declared.role == ScriptNameRole.function) {
        final results = _functionResults(lexed, declared.name);
        return results.length == 1 ? results.first : null;
      }
    }
    return _builtinType(callee.text);
  }
  if (token.kind != ScriptTokenKind.identifier) {
    return token.kind == ScriptTokenKind.decimal ||
            token.kind == ScriptTokenKind.hex
        ? const ScriptType.number()
        : null;
  }
  // A member read after a `.` takes the struct's field type.
  if (index >= 2 && before[index - 1].isSymbol('.')) {
    final base = _typeOf(before, index - 2, lexed, lineNumber, setup);
    if (base == null || base.kind != ScriptTypeKind.named) return null;
    final fields = scriptStructFields(lexed, base.name!);
    for (var i = 0; i < fields.length; i++) {
      if (fields[i].name == token.text) return fields[i].type;
    }
    return null;
  }
  for (final declared in scriptNamesVisibleAt(lexed, lineNumber)) {
    if (declared.name != token.text) continue;
    if (declared.role == ScriptNameRole.struct) {
      return ScriptType.named(declared.name);
    }
    if (declared.role == ScriptNameRole.function) return null;
    return scriptTypeOfName(declared, setup);
  }
  return null;
}

/// The type a member call yields (`Script Language.md:137-144`).
ScriptType? _memberType(String member) => switch (member) {
  'size' || 'rows' || 'cols' => const ScriptType.index(),
  'sum' || 'dot' || 'floor' || 'ceil' || 'round' => const ScriptType.number(),
  _ => null,
};

/// The type a free builtin call yields, or null when it is not one this engine knows.
ScriptType? _builtinType(String name) => switch (name) {
  'time' => const ScriptType.index(),
  'min' || 'max' || 'abs' || 'limit' || 'select' || 'pow' => const ScriptType.number(),
  _ => null,
};

/// The result types of the function [name] declares.
List<ScriptType> _functionResults(ScriptLexResult lexed, String name) {
  for (final line in lexed.lines) {
    final tokens = line.tokens;
    final fn = tokens.indexWhere((token) => token.isName('fn'));
    if (fn <= 0 || fn + 1 >= tokens.length) continue;
    if (tokens[fn + 1].text != name) continue;
    final out = <ScriptType>[];
    for (var i = 1; i < fn; i++) {
      if (tokens[i].isSymbol(')')) break;
      final written = scriptTypeAt(tokens, i);
      if (written == null) continue;
      out.add(written.type);
      i = written.next - 1;
    }
    return out;
  }
  return const [];
}

// -------------------------------------------------------------------------------------------------
// Text places
// -------------------------------------------------------------------------------------------------

/// Where each line begins in [text], so a token's 1-based column becomes an absolute offset.
List<int> _lineStarts(String text) {
  final out = <int>[0];
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) == 0x0A) out.add(i + 1);
  }
  return out;
}

/// The 0-based line [offset] falls on.
int _lineOf(String text, int offset) {
  var line = 0;
  for (var i = 0; i < offset && i < text.length; i++) {
    if (text.codeUnitAt(i) == 0x0A) line++;
  }
  return line;
}

/// The lexer's line [number], or null when the line holds no token (a blank or comment-only
/// line, which `Script Language.md:6` makes free).
ScriptSourceLine? _lineAt(ScriptLexResult lexed, int number) {
  for (final line in lexed.lines) {
    if (line.number == number) return line;
  }
  return null;
}
