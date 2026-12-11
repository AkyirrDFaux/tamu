/// The writer map over a setup's scripts: which field each script writes, and where two scripts
/// write the same one.
///
/// The owner's rule (2026-12-06): *"only thing that could happen is the app warning you that there
/// is a possible conflict between two scripts writing to a same field... but no prevention"*. This
/// file is that warning's whole substance: it names a field two or more scripts write, the scripts
/// by slot and name, and the line in each that writes it. It never refuses anything - [image]
/// building, the compile and the upload path do not consult it - and a caller decides what to show.
///
/// The map is read from the TEXTS, because that is where an alias is: `Docs/Services/Script
/// Language.md:87` makes `name := @Block.Field` the declaration that turns a name into a write, and
/// only the text carries the line a write stands on. A script whose text the app does not hold
/// contributes no sites and is reported as such ([ScriptWriter.unmapped]), never guessed at from a
/// body's addresses.
///
/// What is one field here:
///  * the block AND the field - two blocks' fields of one name are two fields;
///  * a dictionary entry's key - `@Left_Eye.Field_10.Size` and `@Left_Eye.Field_10.Left` are two
///    fields, because a script writes one entry of the dictionary, not the dictionary;
///  * the names are compared after the one fold (`foldScriptName`): a script writes `_` where the
///    stored name holds a space (`Script Language.md:100`), and nothing is collapsed.
///
/// What is NOT a conflict: one script writing a field twice (its own business), a script that only
/// reads a field (it writes nothing), and two references the text spells differently (a written
/// `@Panel.F.3` and `@Panel.F.Size` are two spellings here, not one address: resolving them would
/// need the device's metadata, and this map is a statement about the texts - a spelling the app
/// cannot match is a missed warning, never a false one).
library;

import 'name_fold.dart';
import 'script_ast.dart';
import 'script_diagnostics.dart';
import 'script_lexer.dart' show lexScript;
import 'script_parser.dart' show parseScriptLines, scriptStructNames;

/// One field a script writes, as the writer map compares it.
class ScriptWrittenField {
  const ScriptWrittenField({
    required this.block,
    required this.field,
    this.keyName,
    this.key,
    this.blockIsNumber = false,
  });

  /// The block's name, with `_` folded back to the space it stands for.
  final String block;

  /// The field's name, folded the same way.
  final String field;

  /// A dictionary entry's name as the text wrote it (`Size`), or null when the text names no entry.
  final String? keyName;

  /// A key written as the dotted number component (`@Block.Field.4`), or null when the text writes
  /// none or a name.
  final int? key;

  /// Whether the text named the field by number (`@12.2.5`), so [text] reads as numbers.
  final bool blockIsNumber;

  /// `Block.Field`, plus the key when the text names one: `Panel.Lux`, `Left_Eye.Field 10.Size`,
  /// `Panel.Field.4` - the key as the component the language writes.
  String get text {
    final base = '$block.$field';
    if (keyName != null) return '$base.$keyName';
    if (key != null) return '$base.$key';
    return base;
  }

  /// The value two references must share to be one field.
  ///
  /// Folded names plus the key: the fold is the language's own comparison, and the key is what
  /// makes two entries of one dictionary two fields. A key written by name and the same key written
  /// by index are two identities here - the map states what the texts write.
  String get identity {
    final base = '${foldScriptName(block)}.${foldScriptName(field)}';
    if (keyName != null) return '$base.${foldScriptName(keyName!)}';
    if (key != null) return '$base.$key';
    return base;
  }

  @override
  bool operator ==(Object other) =>
      other is ScriptWrittenField && other.identity == identity;

  @override
  int get hashCode => identity.hashCode;

  @override
  String toString() => text;
}

/// One line that writes a field.
class ScriptWriteSite {
  const ScriptWriteSite({
    required this.field,
    required this.line,
    required this.column,
    required this.written,
  });

  /// The field the line writes.
  final ScriptWrittenField field;

  /// The 1-based source line the store stands on.
  final int line;

  /// The 1-based column of the store's first token.
  final int column;

  /// The reference as the text writes it (`@Panel.Lux`), so the owner can find the line.
  final String written;

  @override
  String toString() => 'line $line: $written';
}

/// One script of a setup, as the caller hands it to the map: its slot, its name and its text.
class ScriptWriterSource {
  const ScriptWriterSource({
    required this.slot,
    required this.name,
    required this.text,
  });

  /// The slot the script runs in (`Script 3` is slot 3), or the file id when it is not loaded.
  final int slot;

  /// The name the owner sees for it.
  final String name;

  /// Its document (`Script Language.md:1`). Empty for a script the app holds no text for.
  final String text;
}

/// One script's writes, in source order.
class ScriptWriter {
  const ScriptWriter({
    required this.slot,
    required this.name,
    required this.writes,
    this.unmapped,
  });

  final int slot;
  final String name;

  /// Every field store the text states, one site per store, in source order.
  final List<ScriptWriteSite> writes;

  /// Why this script contributed no writes, in the parser's own words - null when its text parsed
  /// and its writes are in [writes]. A text that does not parse writes nothing (it cannot run),
  /// and that is said rather than shown as a script with no writes.
  final String? unmapped;

  /// Whether the text parsed, so [writes] is this script's whole map.
  bool get mapped => unmapped == null;

  /// `slot 3 "Breathe"`.
  String get label => 'slot $slot "$name"';
}

/// One script's side of a conflict: who writes the field, and where.
class ScriptConflictWriter {
  const ScriptConflictWriter({required this.writer, required this.site});

  final ScriptWriter writer;

  /// The first line of this script that writes the field.
  final ScriptWriteSite site;

  /// `slot 3 "Breathe" (line 7)`.
  String get text => '${writer.label} (line ${site.line})';
}

/// Two or more scripts write one field.
class ScriptWriteConflict {
  const ScriptWriteConflict({required this.field, required this.writers});

  /// The field they all write, named by the first writer's spelling.
  final ScriptWrittenField field;

  /// One entry per script, ordered by slot; a script that writes the field twice appears once,
  /// at its first line.
  final List<ScriptConflictWriter> writers;

  /// The scripts, as one clause: `slot 2 "Fan" (line 7), slot 3 "Fan 2" (line 4)`.
  String get writerList => writers.map((w) => w.text).join(', ');

  /// The warning, exactly as the tests assert and the pages show it.
  ///
  /// One sentence: the field, every script and its line, and the owner's rule - a warning only,
  /// nothing refused. `Script Language.md:186` already makes a warning something the caller shows
  /// while the file is still written; this is the same shape for a fact that spans scripts.
  String get text =>
      '${ScriptDiagnostics.writeConflict}: @${field.text} is written by '
      '${writers.length} scripts: $writerList. A possible conflict and advice only: the file '
      'still compiles and the upload proceeds.';

  @override
  String toString() => text;
}

/// The whole map: every script's writes and every field two of them write.
class ScriptWriterMap {
  const ScriptWriterMap({required this.writers, required this.conflicts});

  /// One entry per source, in the order the caller gave them.
  final List<ScriptWriter> writers;

  /// The fields two or more scripts write, ordered by the field's name.
  final List<ScriptWriteConflict> conflicts;

  /// Whether any field has two writers.
  bool get any => conflicts.isNotEmpty;

  /// The scripts whose text did not parse, so this map does not cover them.
  List<ScriptWriter> get unmapped => [
    for (final writer in writers)
      if (!writer.mapped) writer,
  ];

  /// The conflicts [slot] is part of, for the editor open on that slot.
  List<ScriptWriteConflict> conflictsOf(int slot) => [
    for (final conflict in conflicts)
      if (conflict.writers.any((w) => w.writer.slot == slot)) conflict,
  ];

  /// The other scripts of every conflict [slot] is part of, named once each: what the editor
  /// tells the owner it is in a possible conflict WITH.
  List<String> othersOf(int slot) => [
    for (final conflict in conflictsOf(slot))
      for (final writer in conflict.writers)
        if (writer.writer.slot != slot) writer.text,
  ];
}

/// Reads every script's writes and groups them by field.
///
/// A field with two writers is one [ScriptWriteConflict]; a field one script writes twice is not,
/// and a script that only reads a field has no site at all. Nothing here compiles, refuses or
/// writes: the map is a statement about the texts.
ScriptWriterMap buildScriptWriterMap(Iterable<ScriptWriterSource> sources) {
  final writers = [for (final source in sources) scriptWriterOf(source)];
  final byField = <String, List<ScriptConflictWriter>>{};
  for (final writer in writers) {
    if (!writer.mapped) continue;
    // One script's second store of the same field is its own business: the conflict is between
    // SCRIPTS, so each script contributes one site per field.
    final seen = <String>{};
    for (final site in writer.writes) {
      if (!seen.add(site.field.identity)) continue;
      byField
          .putIfAbsent(site.field.identity, () => <ScriptConflictWriter>[])
          .add(ScriptConflictWriter(writer: writer, site: site));
    }
  }
  final conflicts = <ScriptWriteConflict>[];
  for (final entry in byField.entries) {
    final sides = entry.value;
    if (sides.map((side) => side.writer.slot).toSet().length < 2) continue;
    sides.sort((a, b) => a.writer.slot.compareTo(b.writer.slot));
    conflicts.add(ScriptWriteConflict(field: sides.first.site.field, writers: sides));
  }
  conflicts.sort((a, b) => a.field.text.compareTo(b.field.text));
  return ScriptWriterMap(writers: writers, conflicts: conflicts);
}

/// [source]'s writes, read from its text alone.
///
/// The text is lexed and parsed exactly as the compile reads it (`lexScript` then
/// `parseScriptLines`), but the CHECKS are not run: this map states what the text writes, and a
/// store the checks would refuse for another reason is still a store here. A text that does not
/// parse is [ScriptWriter.unmapped] with the parser's first error.
ScriptWriter scriptWriterOf(ScriptWriterSource source) {
  if (source.text.trim().isEmpty) {
    return ScriptWriter(
      slot: source.slot,
      name: source.name,
      writes: const [],
      unmapped: 'its text is empty, so the app holds no document for it',
    );
  }
  final lexed = lexScript(source.text);
  final tree = parseScriptLines(
    lines: lexed.lines,
    structNames: scriptStructNames(lexed.lines),
  );
  final program = tree.program;
  if (program == null) {
    final errors = [
      for (final diagnostic in tree.diagnostics)
        if (diagnostic.severity == ScriptDiagnosticSeverity.error) diagnostic,
    ];
    return ScriptWriter(
      slot: source.slot,
      name: source.name,
      writes: const [],
      unmapped: errors.isEmpty
          ? 'the text is not a whole program, and parsing it wrote no reason'
          : errors.first.text,
    );
  }
  // The aliases: the names a store writes the field THROUGH (`Script Language.md:92`). A name
  // declared as anything else is a cell, so a store into it writes no field.
  final aliases = <String, ScriptFieldRef>{};
  for (final declaration in program.declarations) {
    if (declaration is ScriptAliasDecl) {
      aliases[declaration.name] = declaration.field;
    }
  }
  final sites = <ScriptWriteSite>[];

  void addRef(ScriptFieldRef ref, int line, int column) {
    sites.add(
      ScriptWriteSite(
        field: _fieldOf(ref),
        line: line,
        column: column,
        written: ref.writtenAt,
      ),
    );
  }

  /// A store into [target]: a field only when the name is an alias. A vector element of an alias
  /// (`a[0] = 1`) writes the same field, so the subscript does not change what is written.
  void addTarget(ScriptTarget target) {
    if (target is! ScriptLvalue) return;
    final ref = aliases[target.name.name];
    if (ref == null) return;
    addRef(ref, target.line, target.column);
  }

  void walk(List<ScriptStatement> body) {
    for (final statement in body) {
      switch (statement) {
        // `register "=" expression` (`Script Language.md:96`): a store with no alias, which
        // writes the field where the line stands.
        case ScriptFieldStore store:
          addRef(store.field, store.line, store.column);
        case ScriptAssign assign:
          addTarget(assign.target);
        case ScriptResultAssign assign:
          for (final target in assign.targets) {
            addTarget(target);
          }
        case ScriptForIndex loop:
          // The step is a store like any other: a counter that is an alias writes that field.
          addTarget(loop.stepTarget);
          walk(loop.body);
        case ScriptIf branch:
          for (final arm in branch.branches) {
            walk(arm.body);
          }
          final elseBody = branch.elseBody;
          if (elseBody != null) walk(elseBody);
        case ScriptWhile loop:
          walk(loop.body);
        case ScriptForSelector loop:
          walk(loop.body);
        case ScriptSwitch selection:
          for (final arm in selection.cases) {
            walk(arm.body);
          }
        // A render word is an address of the render space's own (`@r0.8.2`), never a Register
        // field, so a store into one writes no field this analysis tracks.
        case ScriptRenderWordStore():
          break;
        default:
          break;
      }
    }
  }

  walk(program.statements);
  for (final function in program.functions) {
    walk(function.body);
  }
  return ScriptWriter(
    slot: source.slot,
    name: source.name,
    writes: sites,
  );
}

/// The field [ref] names, with its key when it writes one.
///
/// A dictionary entry written by NAME keeps the name, because that is what the owner can read and
/// what the text says; an entry written by index keeps the index. The two are different identities
/// (the doc comment on the library says why).
ScriptWrittenField _fieldOf(ScriptFieldRef ref) {
  final blockName = ref.block;
  final typeName = ref.typeName;
  return ScriptWrittenField(
    block: blockName != null
        ? foldScriptName(blockName)
        : typeName != null
        ? '${writeScriptName(typeName)}[${ref.instance}]'
        : '${ref.blockType}.${ref.instance}',
    field: ref.field != null ? foldScriptName(ref.field!) : '${ref.fieldIndex}',
    keyName: ref.dictName == null ? null : foldScriptName(ref.dictName!),
    key: ref.keyIndex ?? _keyIndexOf(ref.key),
    blockIsNumber: blockName == null && typeName == null,
  );
}

/// The whole number a key is written as, or null when it is not a literal.
int? _keyIndexOf(ScriptExpression? key) {
  if (key is! ScriptLiteral) return null;
  final number = key.number;
  if (number is int) return number;
  if (number != null && number == number.roundToDouble()) return number.toInt();
  return null;
}
