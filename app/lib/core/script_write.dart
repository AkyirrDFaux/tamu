/// The app's one write-side path for an authored script: the document's TEXT is COMPILED to a v3
/// body (`Docs/Services/Script.md`) and only then handed to the storage write.
///
/// `Script Language.md:1`: "A script is a text the app compiles into a script file. The text is the
/// whole definition." [compileScriptDocument] is that door - text in, image out - and it is the
/// only one the editor uses: a picker edit is written as the same text ([printScriptDraft],
/// `script_document.dart`) and goes through it, so editing a script either way writes the same
/// bytes. Nothing here falls back to the draft compile or to the previous generation's encoder: a
/// text that does not compile leaves the device's file exactly as it was, and the refusal is a
/// named kind with the line it came from.
///
/// [writeScriptDraft] is the ARCHIVE lane's path (a setup archive restores a stored draft); that
/// lane is converted to the text door by its own card, so it keeps the draft compile here rather
/// than reading the old structured form as a source of truth in this one.
library;

import 'dart:typed_data';

import 'script_analysis.dart' show ScriptBlockKeys;
import 'script_compiler.dart';
import 'script_diagnostics.dart';
import 'script_document.dart';
import 'script_draft.dart';
import 'script_emitter.dart' show ScriptEmitRefused;
import 'script_instructions.dart';
import 'script_lexer.dart';
import 'types.dart';

/// One successful write: the compiled body that went out, and whether the device took it.
class ScriptWrite {
  const ScriptWrite({required this.image, required this.written, required this.report});

  /// The v3 image `write` was handed.
  final Uint8List image;

  /// The storage write's own result.
  final bool written;

  /// What the compile proved about the image (budgets, frames, peak).
  final ScriptCompileReport report;
}

/// One text compile's outcome: the image when the text is a whole program, what the compile proved,
/// and every refusal with its named kind and the line it came from.
class ScriptDocumentCompile {
  const ScriptDocumentCompile({
    required this.text,
    this.compiled,
    this.diagnostics = const [],
    this.refusal,
    this.notes = const [],
  });

  /// The text that was compiled, exactly as it was read.
  final String text;

  /// Notes about how the text was READ rather than about the program - one sentence each, for a
  /// caller that has the archive's own text in front of it. The restore's archive door puts the
  /// re-spelling of an old label address here (`respellLegacyLabelAddresses`); a compile the app
  /// reads as typed leaves it empty.
  final List<String> notes;

  /// The compiled body, or null when something refused the text.
  final ScriptCompiled? compiled;

  /// The front end's diagnostics, in the order the passes raised them.
  final List<ScriptDiagnostic> diagnostics;

  /// The layout refusal the compile raised (a budget, a binding, a call, an emit limit), or null.
  /// A parse or check refusal arrives as a [ScriptDiagnostic] in [diagnostics] instead.
  final ScriptDocumentRefusal? refusal;

  /// Whether the text compiled to an image.
  bool get ok => compiled != null;

  Uint8List? get image => compiled?.image;

  ScriptCompileReport? get report => compiled?.report;

  /// The link descriptions the image carries: one per field the script names.
  int get links => compiled?.source.bindings.length ?? 0;

  /// The refusals: nothing was written.
  List<ScriptDiagnostic> get errors => [
    for (final d in diagnostics)
      if (d.severity == ScriptDiagnosticSeverity.error) d,
  ];

  /// The warnings: the file is written and the caller shows these
  /// (`Script Language.md:186`).
  List<ScriptDiagnostic> get warnings => [
    for (final d in diagnostics)
      if (d.severity == ScriptDiagnosticSeverity.warning) d,
  ];

  /// The report the card asks a write path for: instructions, cells, stack depth, data words and
  /// links, as one line, or the refusal when there is nothing proven.
  String get summaryLine {
    final report = this.report;
    if (report == null) return refusalText;
    return '${report.budgetLine}, DataCount ${report.dataWords}, links $links';
  }

  /// The first thing that stopped the compile, in the app's `NAME (line N): sentence` form.
  String get refusalText {
    final refusal = this.refusal;
    if (refusal != null) return refusal.text;
    final errors = this.errors;
    if (errors.isNotEmpty) return errors.first.text;
    return ok ? '' : 'SCRIPT_COMPILE_REFUSED: the text produced no image';
  }
}

/// Compiles [text] - a document of `Docs/Services/Script Language.md` - to a `SCR` image.
///
/// This is the one entry point: parse, check, lower, prove and emit, returning the image plus the
/// report ([ScriptDocumentCompile.summaryLine]) and every refusal ([ScriptDocumentCompile.refusal],
/// the front end's own diagnostics in [ScriptDocumentCompile.diagnostics]). It never throws for a
/// refused text: a caller decides what to show, and nothing reaches a storage write.
///
/// [fields] resolves each `Block.Field` a binding or a store names to the device field it mirrors,
/// exactly as `compileScriptText` does; [blockKeys] is the device's block metadata, for the
/// struct-binding check; [properties] is the header's Properties word.
ScriptDocumentCompile compileScriptDocument(
  String text, {
  Map<String, ScriptFieldBinding> fields = const {},
  List<ScriptBlockKeys> blockKeys = const [],
  int properties = 0,
  bool optimize = true,
}) {
  ScriptTextCompile outcome;
  try {
    outcome = compileScriptText(
      text,
      fields: fields,
      blockKeys: blockKeys,
      properties: properties,
      optimize: optimize,
    );
  } on ScriptCompileRefused catch (e) {
    return ScriptDocumentCompile(
      text: text,
      refusal: scriptDocumentRefusalOf(e),
    );
  } on ScriptEmitRefused catch (e) {
    return ScriptDocumentCompile(
      text: text,
      refusal: ScriptDocumentRefusal(
        name: e.codeName,
        line: 0,
        message: e.problem,
      ),
    );
  }
  return ScriptDocumentCompile(
    text: text,
    compiled: outcome.compiled,
    diagnostics: outcome.diagnostics,
  );
}

/// `compileScriptDocument` for an ARCHIVE's text, with the one compatibility an old archive needs.
///
/// A setup archive keeps the script's text as it was written, and a text captured before the one
/// address form (`4b1b8fa`) addresses an unnamed row by the LABEL the app printed for it:
/// `lux := @Subscriptions.Field_0`. The language now reads an address component that starts with a
/// digit as an INDEX and refuses a label ("a field the register does not hold is not an
/// address"), so a restore of that healthy archive reported
/// `Cannot compile: SCRIPT_COMPILE_NO_BINDING (line 13)` for field 0 - a row the device holds
/// (xmas, 2026-12-06).
///
/// The text is re-spelled ONLY where it has to be ([respellLegacyLabelAddresses]): a label the
/// setup states as a stored name stays a name, and the re-spelled text is compiled from scratch.
/// If the number does not resolve either, the ORIGINAL refusal stands - with the attempt noted -
/// so nothing is claimed about an address this had to guess.
///
/// [ScriptDocumentCompile.text] is the text that compiled (the archive's own when nothing was
/// re-spelled) and [ScriptDocumentCompile.notes] says, in one sentence per address, what was read
/// instead and why.
ScriptDocumentCompile compileArchivedDocument(
  String text, {
  Map<String, ScriptFieldBinding> fields = const {},
  List<ScriptBlockKeys> blockKeys = const [],
  int properties = 0,
}) {
  final first = compileScriptDocument(
    text,
    fields: fields,
    blockKeys: blockKeys,
    properties: properties,
  );
  if (first.ok) return first;
  final respelled = respellLegacyLabelAddresses(text, fields);
  if (respelled.respelled.isEmpty) return first;
  final second = compileScriptDocument(
    respelled.text,
    fields: fields,
    blockKeys: blockKeys,
    properties: properties,
  );
  if (!second.ok) {
    return ScriptDocumentCompile(
      text: text,
      diagnostics: first.diagnostics,
      refusal: first.refusal,
      notes: [
        for (final note in respelled.respelled)
          '$note - and the re-spelled text was refused too: ${second.refusalText}',
      ],
    );
  }
  return ScriptDocumentCompile(
    text: respelled.text,
    compiled: second.compiled,
    diagnostics: second.diagnostics,
    notes: respelled.respelled,
  );
}

/// The row index an address component written as a LABEL names: `Field_7` -> 7, `Key_3` -> 3.
///
/// Only the two labels a walk prints (`backup.dart` `visitedFieldLabel`/`keyName`) and only in
/// their canonical spelling: `Field_07` is not one this app wrote, so it is not read as 7.
int? legacyLabelIndex(String written) {
  for (final prefix in const ['Field_', 'Key_']) {
    if (!written.startsWith(prefix)) continue;
    final digits = written.substring(prefix.length);
    if (digits.isEmpty || digits.length > 1 && digits.startsWith('0')) return null;
    for (final unit in digits.codeUnits) {
      if (unit < 0x30 || unit > 0x39) return null;
    }
    return int.tryParse(digits);
  }
  return null;
}

/// [text] with every address it writes as a row LABEL re-spelled to that row's number, and one
/// sentence per re-spelling naming the line and why.
///
/// The substitution is decidable, which is why it is made at all rather than reported as an
/// unknown: a label is not a name (`deviceRowName`), so when [fields] states NO name
/// `Block.Field_N` the only address that component can mean is field N. A stored name that really
/// reads `Field 0` IS in [fields], and it is then left exactly as written - the map is the whole
/// authority for what the setup names (`Script Language.md:104`).
///
/// The edit is made on the lexer's own token spans, so a label inside a comment or a string is
/// never touched, and the rest of the line - spacing, comments, a keyed subscript - is preserved
/// byte for byte.
({String text, List<String> respelled}) respellLegacyLabelAddresses(
  String text,
  Map<String, ScriptFieldBinding> fields,
) {
  final raw = text.split('\n');
  final lexed = lexScript(text);
  final edits =
      <({int line, int start, int end, String replacement, String note})>[];
  for (final line in lexed.lines) {
    final tokens = line.tokens;
    for (var i = 0; i + 3 < tokens.length; i++) {
      if (!tokens[i].isSymbol('@')) continue;
      final block = tokens[i + 1];
      final field = tokens[i + 3];
      if (block.kind != ScriptTokenKind.identifier) continue;
      if (!tokens[i + 2].isSymbol('.')) continue;
      if (field.kind != ScriptTokenKind.identifier) continue;
      final index = legacyLabelIndex(field.text);
      if (index == null) continue;
      if (fields.containsKey('${block.text}.${field.text}')) continue;
      final start = field.column - 1;
      if (start < 0 || start + field.text.length > line.text.length) continue;
      if (line.text.substring(start, start + field.text.length) != field.text) {
        continue;
      }
      edits.add((
        line: line.number,
        start: start,
        end: start + field.text.length,
        replacement: '$index',
        note:
            'line ${line.number}: "@${block.text}.${field.text}" is the LABEL of '
            '${block.text} field $index, and the setup states no such name there '
            '(a name is what the device names, a label is what a view prints), so '
            'the archive\'s text was read as "@${block.text}.$index"',
      ));
    }
  }
  if (edits.isEmpty) return (text: text, respelled: const <String>[]);
  final byLine = <int, List<({int line, int start, int end, String replacement, String note})>>{};
  for (final edit in edits) {
    (byLine[edit.line] ??= []).add(edit);
  }
  for (final entry in byLine.entries) {
    var content = raw[entry.key - 1];
    final ordered = [...entry.value]
      ..sort((a, b) => b.start.compareTo(a.start));
    for (final edit in ordered) {
      content = content.replaceRange(edit.start, edit.end, edit.replacement);
    }
    raw[entry.key - 1] = content;
  }
  return (
    text: raw.join('\n'),
    respelled: [for (final edit in edits) edit.note],
  );
}

/// The compile's own refusal as the document layer states it.
///
/// `ScriptCompileRefused.item` is the line the refusal names for every source refusal - the
/// lowering's `_refuse` and each declaration check pass the line - so those keep it; a budget or a
/// call-graph refusal passes a count or a function index instead, and states "no line".
ScriptDocumentRefusal scriptDocumentRefusalOf(ScriptCompileRefused refused) =>
    ScriptDocumentRefusal(
      name: refused.fault.name,
      line: _itemIsALine(refused.fault) ? refused.item : 0,
      message: refused.problem,
    );

/// The faults whose `item` is the 1-based source line the refusal came from.
bool _itemIsALine(ScriptCompileFault fault) => switch (fault) {
  ScriptCompileFault.malformedSource ||
  ScriptCompileFault.uint32Range ||
  ScriptCompileFault.uint32Mix ||
  ScriptCompileFault.unresolvedBinding ||
  ScriptCompileFault.ambiguousName ||
  ScriptCompileFault.bindingType ||
  ScriptCompileFault.bindingTooLarge ||
  ScriptCompileFault.readOnlyBinding ||
  ScriptCompileFault.missingKey ||
  ScriptCompileFault.keyOnSingleValue ||
  ScriptCompileFault.keyAsSubscript ||
  ScriptCompileFault.missingKeyName ||
  ScriptCompileFault.nameOnNonDictionary ||
  ScriptCompileFault.missingConstant ||
  ScriptCompileFault.renderBlockName ||
  ScriptCompileFault.loopWithoutBackEdge => true,
  _ => false,
};

/// A text write: the compile it ran, and whether the device took the image.
class ScriptTextWrite {
  const ScriptTextWrite({required this.compile, required this.written});

  /// The compile, refusal included: nothing is written when it did not produce an image.
  final ScriptDocumentCompile compile;

  /// The storage write's own result: false when the compile refused, so no write was attempted.
  final bool written;

  Uint8List? get image => compile.image;

  ScriptCompileReport? get report => compile.report;

  bool get ok => compile.ok;

  /// The first thing that stopped the write, in the app's `NAME (line N): sentence` form.
  String get refusalText => compile.refusalText;
}

/// Compiles [text] and hands the proven v3 body to [write].
///
/// A refused text calls [write] zero times and answers with the named refusal
/// ([ScriptTextWrite.refusalText]), so a script that does not compile leaves the device's file
/// exactly as it was.
Future<ScriptTextWrite> writeScriptText(
  String text, {
  required Future<bool> Function(Uint8List image) write,
  Map<String, ScriptFieldBinding> fields = const {},
  List<ScriptBlockKeys> blockKeys = const [],
  int properties = 0,
}) async {
  final compiled = compileScriptDocument(
    text,
    fields: fields,
    blockKeys: blockKeys,
    properties: properties,
  );
  final image = compiled.image;
  if (image == null) return ScriptTextWrite(compile: compiled, written: false);
  final written = await write(image);
  return ScriptTextWrite(compile: compiled, written: written);
}

/// The function bodies a compile lays out from [draft]'s own declarations.
///
/// The draft's function table indexes every `Call` line's `functionTarget`, so the list keeps the
/// draft's order and length. A local or macro body is laid out; a global function has no body in
/// this file (it is linked through a reservation record, which this compile does not write), so a
/// `Call` naming one is refused rather than laid out as an empty body.
List<ScriptCompileFunction> scriptCompileFunctions(ScriptDraft draft) {
  _refuseGlobalCalls(draft.lines, 'the main program', draft);
  for (var i = 0; i < draft.functions.length; i++) {
    final f = draft.functions[i];
    if (!f.hasBody) continue;
    _refuseGlobalCalls(f.body, 'function "${f.name}"', draft);
  }
  return [
    for (final f in draft.functions)
      ScriptCompileFunction(
        name: f.name,
        body: f.hasBody ? f.body : const <ScriptLine>[],
      ),
  ];
}

void _refuseGlobalCalls(List<ScriptLine> lines, String where, ScriptDraft draft) {
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (!line.isCall) continue;
    final target = line.functionTarget;
    if (target == null || target < 0 || target >= draft.functions.length) {
      continue; // the compile names an out-of-range target itself
    }
    final function = draft.functions[target];
    if (function.hasBody) continue;
    throw ScriptCompileRefused(
      ScriptCompileFault.unresolvedCall,
      target,
      '$where calls the global function "${function.name}" on line $i; the compile lays '
          'out the bodies of this file, and a global function is linked, not compiled here',
    );
  }
}

/// Compiles [draft] and hands the proven v3 body to [write].
///
/// [bindings] resolves the draft's declared inputs and outputs to fields. Omitted, it is
/// [scriptDraftBindings] of the draft itself - the fields the editor recorded on the declarations -
/// so a draft with an input or output and no binding is refused with
/// [ScriptCompileFault.unresolvedBinding] naming it. [fieldTypes] and [fieldCells] describe the
/// field a constant names, for the read/write conversions; a constant with no entry is `Number`,
/// one cell.
///
/// Throws [ScriptCompileRefused] (or [ScriptEmitRefused]) BEFORE [write] runs, so a script that
/// does not compile leaves the device's file exactly as it was.
Future<ScriptWrite> writeScriptDraft(
  ScriptDraft draft, {
  required Future<bool> Function(Uint8List image) write,
  List<ScriptCompileBinding>? bindings,
  Map<int, DataType> fieldTypes = const {},
  Map<int, int> fieldCells = const {},
}) async {
  final compiled = compileScript(
    draft,
    bindings: bindings,
    functions: scriptCompileFunctions(draft),
    fieldTypes: fieldTypes,
    fieldCells: fieldCells,
  );
  final written = await write(compiled.image);
  return ScriptWrite(
    image: compiled.image,
    written: written,
    report: compiled.report,
  );
}
