/// A script in a setup archive: its DOCUMENT, plus the setup-specific facts the document cannot
/// state (Docs/App/Backup.md "Script Entry").
///
/// `Script Language.md:1` makes the text the whole definition of a program, so an archive carries
/// the text a restore compiles. Beside it travel only what the text has no place for: the file's
/// slot, its Properties words, and the names of the Register links it declares (the alias a
/// document writes and the `@Block.Field` it names, exactly as written). An archive never carries a
/// compiled image: the body is rebuilt by the app's own compiler on restore.
///
/// An archive written before this form still reads: it stored the previous generation's semantic
/// model (inputs/outputs/variables/constants and the instruction lines), which [toDraft] rebuilds
/// and [convertedText] writes as text once ([printScriptDraft]). Such an entry is re-saved as text
/// the next time it is captured; [text] is null until then and the structured fields are what the
/// restore compiles.
///
/// [textSha256] is the sha256 of the text's UTF-8 bytes. An archive whose text no longer hashes to
/// the recorded digest is REFUSED by kind ([ScriptArchiveFaults.textHash]), never restored: a text
/// edited by hand in the archive is not silently taken for the one the setup was saved with.
library;

import 'dart:typed_data';

import 'backup_value.dart';
import 'hex_bytes.dart';
import 'name_fold.dart';
import 'script_document.dart';
import 'script_draft.dart';
import 'script_file.dart';
import 'script_instructions.dart';
import 'sha256.dart';
import 'types.dart';

/// The stable names this library reports, in the same vocabulary as the compile's faults.
abstract final class ScriptArchiveFaults {
  /// The archived text does not hash to the digest the archive recorded (or carries none).
  static const textHash = 'SCRIPT_ARCHIVE_TEXT_HASH';

  /// A row a pre-text archive declares has no field at the address it was written to on the
  /// target. The row is a hint that LOCATES an existing field (card t_537d3062): when there is
  /// none, the row is named in the report and the entry is refused, never bound to a field the
  /// target does not have.
  static const missingRow = 'SCRIPT_ARCHIVE_MISSING_ROW';
}

class BackupInputSpec {
  final String style; // ScriptUiType label
  final double min;
  final double max;
  final double step;
  // The named choices a dropdown input offers. They live in the SCR_XXX image's UI blob, so with
  // no field here they survive the file codec and die in the semantic form: a restore rebuilds the
  // image with the style but no labels, and a dropdown then renders as nothing at all.
  final List<String> options;

  const BackupInputSpec({
    this.style = 'Auto',
    this.min = 0,
    this.max = 0,
    this.step = 0,
    this.options = const [],
  });

  Map<String, dynamic> toJson() => {
    'style': style,
    'min': min,
    'max': max,
    'step': step,
    // Omitted when empty, so an archive that never carried choices is written exactly as before.
    if (options.isNotEmpty) 'options': options,
  };

  static BackupInputSpec fromJson(Map<String, dynamic> json) => BackupInputSpec(
    style: json['style'] as String? ?? 'Auto',
    min: (json['min'] as num?)?.toDouble() ?? 0,
    max: (json['max'] as num?)?.toDouble() ?? 0,
    step: (json['step'] as num?)?.toDouble() ?? 0,
    options: (json['options'] as List?)?.map((o) => '$o').toList() ?? const [],
  );
}

class BackupScriptValue {
  final String name;
  final String type; // data type word
  final int size;
  final Object?
  value; // input default / constant value (semantic; null when unused)
  final BackupInputSpec? ui; // inputs only

  /// The Register field an input or output mirrors (`Docs/App/Backup.md` "Script Entry": the
  /// binding states the field the value reads or writes). Absent in an archive captured before the
  /// field existed, and on a declaration that names none: the compile then refuses that declaration
  /// by name ([ScriptCompileFault.unresolvedBinding]) rather than writing a binding nobody stated.
  final ScriptFieldBinding? binding;

  const BackupScriptValue({
    required this.name,
    required this.type,
    required this.size,
    this.value,
    this.ui,
    this.binding,
  });

  Map<String, dynamic> toJson() => {
    'name': name,
    'type': type,
    'size': size,
    if (value != null) 'value': value,
    if (ui != null) 'ui': ui!.toJson(),
    if (binding != null)
      'binding': {
        'target': binding!.target,
        'name': binding!.name,
        'type': binding!.type,
        'size': binding!.size,
        'readOnly': binding!.readOnly,
      },
  };

  static BackupScriptValue fromJson(Map<String, dynamic> json) =>
      BackupScriptValue(
        name: json['name'] as String? ?? '',
        type: json['type'] as String? ?? 'Number',
        size: (json['size'] as num?)?.toInt() ?? 4,
        value: json['value'],
        ui: json['ui'] == null
            ? null
            : BackupInputSpec.fromJson(json['ui'] as Map<String, dynamic>),
        binding: _bindingFromJson(json['binding']),
      );
}

/// The Register field [json] states, or null when it states none (or not exactly).
ScriptFieldBinding? _bindingFromJson(Object? json) {
  if (json is! Map) return null;
  final target = json['target'];
  final name = json['name'];
  final type = json['type'];
  final size = json['size'];
  final readOnly = json['readOnly'];
  if (target is! int ||
      name is! String ||
      type is! int ||
      size is! int ||
      readOnly is! bool) {
    return null;
  }
  return ScriptFieldBinding(
    target: target,
    name: name,
    type: type,
    size: size,
    readOnly: readOnly,
  );
}

/// One Register link the document declares, by the names the text writes: the alias an input or
/// output is declared as and the `@Block.Field` (or `@12.2`) it names.
///
/// This is the only setup-specific fact a document cannot state for itself in a form a reader can
/// resolve by name, so the archive records it beside the text (`Docs/App/Backup.md` "Script
/// Entry"). The compile still resolves the field against the TARGET device's metadata, never this
/// record - a name here is the setup's name, not a `BlockInfo` guarantee.
class BackupScriptLink {
  /// The alias, as the document writes it (`lux`).
  final String name;

  /// The field reference, as the document writes it (`@Lux.value`, or `@12.2` by number).
  final String target;

  const BackupScriptLink({required this.name, required this.target});

  Map<String, dynamic> toJson() => {'name': name, 'target': target};

  static BackupScriptLink fromJson(Map<String, dynamic> json) =>
      BackupScriptLink(
        name: json['name'] as String? ?? '',
        target: json['target'] as String? ?? '',
      );
}

/// One program symbol, tagged with a word kind.
class BackupSymbol {
  final String kind;
  final int value;
  final String? subtype; // predefine subtype name
  final String? category; // instruction category name

  const BackupSymbol({
    required this.kind,
    this.value = 0,
    this.subtype,
    this.category,
  });

  Map<String, dynamic> toJson() => {
    'kind': kind,
    if (subtype != null) 'subtype': subtype,
    if (category != null) 'category': category,
    'value': value,
  };

  static BackupSymbol fromJson(Map<String, dynamic> json) => BackupSymbol(
    kind: json['kind'] as String? ?? 'undefined',
    value: (json['value'] as num?)?.toInt() ?? 0,
    subtype: json['subtype'] as String?,
    category: json['category'] as String?,
  );

  static BackupSymbol of(ScriptSymbol s) {
    switch (s.type) {
      case symInput:
        return BackupSymbol(kind: 'input', value: s.value);
      case symOutput:
        return BackupSymbol(kind: 'output', value: s.value);
      case symVariable:
        return BackupSymbol(kind: 'variable', value: s.value);
      case symConstant:
        return BackupSymbol(kind: 'constant', value: s.value);
      case symEndline:
        return const BackupSymbol(kind: 'endline');
      case symPredefine:
        return BackupSymbol(
          kind: 'predefine',
          subtype: ScriptSymbol.predefineName(s.subtype),
          value: s.value,
        );
      case symInstruction:
        return BackupSymbol(
          kind: 'instruction',
          category: ScriptInstructionDef.categoryName(s.subtype),
          value: s.value,
        );
      default:
        return BackupSymbol(kind: 'undefined', value: s.value);
    }
  }

  ScriptSymbol toSymbol() {
    switch (kind) {
      case 'input':
        return ScriptSymbol.input(value);
      case 'output':
        return ScriptSymbol.output(value);
      case 'variable':
        return ScriptSymbol.variable(value);
      case 'constant':
        return ScriptSymbol.constant(value);
      case 'endline':
        return ScriptSymbol.endline;
      case 'predefine':
        return ScriptSymbol.predefine(_predefineSubtype(subtype), value);
      case 'instruction':
        return ScriptSymbol.instruction(_category(category), value);
      default:
        return ScriptSymbol.instruction(catService, 4); // Nop
    }
  }
}

class BackupLine {
  final List<BackupSymbol> destinations;
  final BackupSymbol instruction;
  final List<BackupSymbol> operands;

  /// The declared function a Flow `Call` on this line targets (an index into the script's
  /// functions), or null when the line is not a call into a declared function. The wire operand
  /// carries only the assembled address; the target is what the app-only UI blob preserves.
  final int? functionTarget;

  const BackupLine({
    required this.destinations,
    required this.instruction,
    required this.operands,
    this.functionTarget,
  });

  Map<String, dynamic> toJson() => {
    'destinations': [for (final d in destinations) d.toJson()],
    'instruction': instruction.toJson(),
    'operands': [for (final o in operands) o.toJson()],
    if (functionTarget != null) 'function': functionTarget,
  };

  static BackupLine fromJson(Map<String, dynamic> json) => BackupLine(
    destinations: (json['destinations'] as List? ?? [])
        .map((e) => BackupSymbol.fromJson(e as Map<String, dynamic>))
        .toList(),
    instruction: BackupSymbol.fromJson(
      (json['instruction'] as Map<String, dynamic>?) ??
          const {'kind': 'instruction'},
    ),
    operands: (json['operands'] as List? ?? [])
        .map((e) => BackupSymbol.fromJson(e as Map<String, dynamic>))
        .toList(),
    functionTarget: (json['function'] as num?)?.toInt(),
  );

  static BackupLine of(ScriptLine l) => BackupLine(
    destinations: [for (final d in l.destinations) BackupSymbol.of(d)],
    instruction: BackupSymbol.of(l.instruction),
    operands: [for (final o in l.operands) BackupSymbol.of(o)],
    functionTarget: l.functionTarget,
  );

  ScriptLine toLine() => ScriptLine(
    destinations: [for (final d in destinations) d.toSymbol()],
    instruction: instruction.toSymbol(),
    operands: [for (final o in operands) o.toSymbol()],
    functionTarget: functionTarget,
  );
}

/// A referenced global function's reservation record (Docs/Services/Script.md "File Blocks": a
/// 16-byte record holding the file a linked global function lives in, its memory-space offset
/// and its instruction-space offset).
class BackupFunctionReservation {
  final int library; // file id of the function library
  final int memoryOffset;
  final int instructionOffset;

  const BackupFunctionReservation({
    this.library = 0,
    this.memoryOffset = 0,
    this.instructionOffset = 0,
  });

  Map<String, dynamic> toJson() => {
    'library': library,
    'memoryOffset': memoryOffset,
    'instructionOffset': instructionOffset,
  };

  static BackupFunctionReservation fromJson(Map<String, dynamic> json) =>
      BackupFunctionReservation(
        library: (json['library'] as num?)?.toInt() ?? 0,
        memoryOffset: (json['memoryOffset'] as num?)?.toInt() ?? 0,
        instructionOffset: (json['instructionOffset'] as num?)?.toInt() ?? 0,
      );

  /// Reads the semantic fields from a raw 16-byte reservation record.
  static BackupFunctionReservation of(List<int> record) {
    int u16(int at) => at + 1 < record.length ? u16FromBytes(record, at) : 0;
    return BackupFunctionReservation(
      library: u16(0),
      memoryOffset: u16(2),
      instructionOffset: u16(4),
    );
  }

  /// The 16-byte record this reservation encodes to (Docs "File Blocks").
  List<int> toRecord() => encodeFunctionReservation(
    fileId: library,
    memOffset: memoryOffset,
    instrOffset: instructionOffset,
  );
}

/// One declared function (Docs/Services/Script.md "Functions and Macros"): a local/macro body
/// kept in the file's app-only UI blob, or a linked global function's library parameters.
class BackupFunction {
  final String name;
  final String kind; // ScriptFunctionKind label
  final List<BackupLine> body; // local/macro only
  final int library; // global only
  final int memoryOffset; // global only
  final int instructionOffset; // global only

  const BackupFunction({
    this.name = '',
    this.kind = 'Local',
    this.body = const [],
    this.library = 0,
    this.memoryOffset = 0,
    this.instructionOffset = 0,
  });

  bool get isGlobal => kind == 'Global';

  Map<String, dynamic> toJson() => {
    'name': name,
    'kind': kind,
    if (!isGlobal) 'body': [for (final l in body) l.toJson()],
    if (isGlobal) 'library': library,
    if (isGlobal) 'memoryOffset': memoryOffset,
    if (isGlobal) 'instructionOffset': instructionOffset,
  };

  static BackupFunction fromJson(Map<String, dynamic> json) => BackupFunction(
    name: json['name'] as String? ?? '',
    kind: json['kind'] as String? ?? 'Local',
    body: (json['body'] as List? ?? [])
        .map((e) => BackupLine.fromJson(e as Map<String, dynamic>))
        .toList(),
    library: (json['library'] as num?)?.toInt() ?? 0,
    memoryOffset: (json['memoryOffset'] as num?)?.toInt() ?? 0,
    instructionOffset: (json['instructionOffset'] as num?)?.toInt() ?? 0,
  );

  static BackupFunction of(ScriptFunction f) => BackupFunction(
    name: f.name,
    kind: f.kind.label,
    body: [for (final l in f.body) BackupLine.of(l)],
    library: f.globalFileId,
    memoryOffset: f.globalMemOffset,
    instructionOffset: f.globalInstrOffset,
  );

  ScriptFunction toFunction() => ScriptFunction(
    name: name,
    kind: _functionKind(kind),
    body: [for (final l in body) l.toLine()],
    globalFileId: library,
    globalMemOffset: memoryOffset,
    globalInstrOffset: instructionOffset,
  );
}

ScriptFunctionKind _functionKind(String word) => switch (word) {
  'Macro' => ScriptFunctionKind.macro,
  'Global' => ScriptFunctionKind.global,
  _ => ScriptFunctionKind.local,
};

int _predefineSubtype(String? name) {
  for (final (value, label) in scriptPredefineSubtypes) {
    if (label == name) return value;
  }
  return preBool;
}

int _category(String? name) {
  for (var c = 0; c <= catCompose; c++) {
    if (ScriptInstructionDef.categoryName(c) == name) return c;
  }
  return catService;
}

/// The Properties words a script entry (and the app's source record) carries, in bit order.
///
/// `ScriptProperties` owns the bit VALUES; these are the words the archive writes beside a
/// document, and the only spelling a reader of either file sees.
const List<String> scriptPropertyWords = [
  'Load on boot',
  'Run on load',
  'Function library',
];

/// The Properties bits matching [scriptPropertyWords] by index (ScriptProperties owns the values).
const List<int> scriptPropertyBits = [
  ScriptProperties.loadOnBoot,
  ScriptProperties.runOnLoad,
  ScriptProperties.functionLibrary,
];

/// The Properties words [word] sets, in [scriptPropertyWords] order.
///
/// A header's Properties word also carries the slot in bits 8-15; the slot is its own fact in an
/// entry, so it is not a word and does not appear here.
List<String> scriptPropertiesOf(int word) => [
  for (var i = 0; i < scriptPropertyWords.length; i++)
    if (word & scriptPropertyBits[i] != 0) scriptPropertyWords[i],
];

/// The header Properties word [words] set, with [slot] in bits 8-15 when it has one.
///
/// The boot load reads the slot from this word, so an entry without one would declare slot 0 for
/// every file; [slot] < 0 means "no slot written" and leaves the bits alone.
int scriptPropertiesWordOf(Iterable<String> words, {int slot = -1}) {
  final written = words.toSet();
  var props = 0;
  for (var i = 0; i < scriptPropertyWords.length; i++) {
    if (written.contains(scriptPropertyWords[i])) {
      props |= scriptPropertyBits[i];
    }
  }
  if (slot >= 0) props = scriptPropertiesWithSlot(props, slot);
  return props;
}

/// The script as the restore plan names it: its function name and the `SCR_XXX` file / slot it
/// occupies.
///
/// Shared by [BackupScript.toDraft]'s hex-warning attribution and by `restoreItemSubject`, so a
/// warning line and the plan row it belongs to cannot name the same script two different ways.
String backupScriptSubject(BackupScript script) =>
    '${script.functionName.isEmpty ? 'Script' : script.functionName} '
    '(${scriptFileName(script.slot)}'
    '${script.slot < 0 ? ', no slot' : ', slot ${script.slot}'})';

class BackupScript {
  final int slot; // SCR file id (0..4095), or -1 when unknown
  final String functionName;
  final List<String> properties;

  /// The document this script IS: the text a restore compiles
  /// (`Docs/Services/Script Language.md:1`). Null in an archive written before the text form,
  /// whose [inputs]..[lines] are then what a restore compiles.
  final String? text;

  /// The sha256 of [text]'s UTF-8 bytes, as the archive recorded it. An archive whose text does
  /// not hash to this is refused ([textFault], [ScriptArchiveFaults.textHash]).
  final String? textSha256;

  /// The Register links the document declares, by the names it writes ([BackupScriptLink]).
  final List<BackupScriptLink> links;

  /// The named kind a text archive is refused by, or null when the text is intact (or there is
  /// none). Set by [fromJson]: a text that no longer hashes to the recorded digest, or one whose
  /// digest was not recorded, is not silently restored as if it were the saved script.
  final String? textFault;

  /// The old structured form. Read only when [text] is null: a text archive carries no lines,
  /// declarations or function table (`Docs/App/Backup.md` "Script Entry").
  final List<BackupScriptValue> inputs;
  final List<BackupScriptValue> outputs;
  final List<BackupScriptValue> variables;
  final List<BackupScriptValue> constants;
  final List<BackupLine> lines;

  /// Declared functions (local/macro bodies + global parameters) kept in the file's app-only
  /// UI blob (Docs/Services/Script.md "Functions and Macros"). Absent in an older setup JSON
  /// that predates the field: no functions.
  final List<BackupFunction> functions;

  /// Function reservations, one per referenced global function (the file's Function count).
  /// Regenerated on assembly when [functions] is present, so a backup carries them only to
  /// preserve a file that has no function block (an older image).
  final List<BackupFunctionReservation> functionReservations;

  const BackupScript({
    required this.slot,
    required this.functionName,
    required this.properties,
    required this.inputs,
    required this.outputs,
    required this.variables,
    required this.constants,
    required this.lines,
    this.functions = const [],
    this.functionReservations = const [],
    this.text,
    this.textSha256,
    this.links = const [],
    this.textFault,
  });

  /// The archive's text form for [text]: the document plus the facts it cannot state.
  factory BackupScript.fromText(
    int slot,
    String text, {
    String functionName = '',
    List<String> properties = const [],
    List<BackupScriptLink> links = const [],
  }) => BackupScript(
    slot: slot,
    functionName: functionName,
    properties: properties,
    inputs: const [],
    outputs: const [],
    variables: const [],
    constants: const [],
    lines: const [],
    text: text,
    textSha256: sha256OfText(text),
    links: links,
  );

  /// Whether this entry still carries the previous generation's structured model. A script
  /// captured today carries the text and nothing else.
  bool get hasStructuredForm =>
      inputs.isNotEmpty ||
      outputs.isNotEmpty ||
      variables.isNotEmpty ||
      constants.isNotEmpty ||
      lines.isNotEmpty ||
      functions.isNotEmpty ||
      functionReservations.isNotEmpty;

  /// The same document as the entry for [slot]: the text, the Properties words and the links,
  /// re-stated with another slot.
  ///
  /// A source record states the slot its body was COMPILED with (a load-on-boot script may load
  /// into a slot other than its file's), while an archive names the `SCR_XXX` file its entry
  /// restores; a capture asks for the file's own id here, so the archive keeps writing a file name
  /// and a header it always did. Only a text entry may be re-slotted: a structured entry's slot
  /// reaches the file name and nothing else, and is set where it is built.
  BackupScript withSlot(int slot) {
    final text = this.text;
    if (text == null) return this;
    return BackupScript.fromText(
      slot,
      text,
      functionName: functionName,
      properties: properties,
      links: links,
    );
  }

  /// The header Properties word: the words this entry carries plus the slot in bits 8-15.
  int get propertiesWord => scriptPropertiesWordOf(properties, slot: slot);

  Map<String, dynamic> toJson() {
    final text = this.text;
    if (text != null) {
      // The document and the facts outside it. No image, no lines, no declaration tables: the
      // body is the compiler's to rebuild (`Docs/App/Backup.md` "Script Entry").
      return {
        'slot': slot,
        'function': functionName,
        'properties': properties,
        'text': text,
        'textSha256': textSha256 ?? sha256OfText(text),
        if (links.isNotEmpty) 'links': [for (final l in links) l.toJson()],
      };
    }
    return {
      'slot': slot,
      'function': functionName,
      'properties': properties,
      'inputs': [for (final v in inputs) v.toJson()],
      'outputs': [for (final v in outputs) v.toJson()],
      'variables': [for (final v in variables) v.toJson()],
      'constants': [for (final v in constants) v.toJson()],
      'lines': [for (final l in lines) l.toJson()],
      if (functions.isNotEmpty)
        'functions': [for (final f in functions) f.toJson()],
      if (functionReservations.isNotEmpty)
        'functionReservations': [
          for (final r in functionReservations) r.toJson(),
        ],
    };
  }

  static BackupScript fromJson(Map<String, dynamic> json) {
    final slot = (json['slot'] as num?)?.toInt() ?? -1;
    final functionName = json['function'] as String? ?? '';
    final properties = (json['properties'] as List?)?.cast<String>() ?? const [];
    final rawText = json['text'];
    if (rawText is String) {
      // A text entry: everything else is the document or a fact outside it.
      final recorded = json['textSha256'];
      final actual = sha256OfText(rawText);
      final String? fault;
      if (recorded is! String) {
        fault = ScriptArchiveFaults.textHash;
      } else if (recorded.toLowerCase() != actual) {
        fault = ScriptArchiveFaults.textHash;
      } else {
        fault = null;
      }
      return BackupScript(
        slot: slot,
        functionName: functionName,
        properties: properties,
        inputs: const [],
        outputs: const [],
        variables: const [],
        constants: const [],
        lines: const [],
        text: rawText,
        textSha256: recorded is String ? recorded : null,
        textFault: fault,
        links: (json['links'] as List? ?? [])
            .map((e) => BackupScriptLink.fromJson(e as Map<String, dynamic>))
            .toList(),
      );
    }
    return BackupScript(
      slot: slot,
      functionName: functionName,
      properties: properties,
      inputs: _values(json['inputs']),
      outputs: _values(json['outputs']),
      variables: _values(json['variables']),
      constants: _values(json['constants']),
      lines: (json['lines'] as List? ?? [])
          .map((e) => BackupLine.fromJson(e as Map<String, dynamic>))
          .toList(),
      functions: (json['functions'] as List? ?? [])
          .map((e) => BackupFunction.fromJson(e as Map<String, dynamic>))
          .toList(),
      functionReservations: (json['functionReservations'] as List? ?? [])
          .map(
            (e) => BackupFunctionReservation.fromJson(e as Map<String, dynamic>),
          )
          .toList(),
    );
  }

  /// Why a text archive is refused, in the app's `NAME: sentence` form, or null when it is not.
  String? get textFaultText {
    final fault = textFault;
    if (fault == null) return null;
    final recorded = textSha256;
    return recorded == null
        ? '$fault: the archive carries this script\'s text but not the sha256 it was saved with, '
              'so a text edited in the archive cannot be told from the saved one'
        : '$fault: the archived text no longer hashes to the digest the archive recorded '
              '($recorded), so it was edited in the archive after it was saved';
  }

  /// The text one writing of this script: the document an archive predates, converted once
  /// (`toDraft` -> paren source). Throws a [ScriptDocumentRefusal] when the structured form holds
  /// something the language cannot state; a caller that must not lose such a script falls back to
  /// [toDraft]'s own compile.
  String convertedText({List<HexTruncation>? warnings}) =>
      printScriptDraft(toDraft(warnings: warnings));

  static List<BackupScriptValue> _values(Object? raw) => (raw as List? ?? [])
      .map((e) => BackupScriptValue.fromJson(e as Map<String, dynamic>))
      .toList();

  /// Decodes a raw `SCR_XXX` image into the entry: the document when the language can state the
  /// program, otherwise the structured model.
  static BackupScript fromImage(int slot, List<int> image) =>
      fromDocument(slot, ScriptDraft.fromFile(ScriptFileData.parse(image)));

  /// The archive entry [draft] is captured as: its DOCUMENT (`printScriptDraft`) when the language
  /// can state the program, and the structured model when it cannot.
  ///
  /// A program the language has no statement for (a field read into a variable, a `wait until`, a
  /// raw jump or call) keeps the model, and so does a draft whose function table or reservations
  /// would be lost: the text states a signature the draft does not carry (`noSignature`), and a
  /// reservation record is a file part the text has no place for, so writing the document would
  /// archive a different file.
  static BackupScript fromDocument(int slot, ScriptDraft draft) {
    if (draft.functions.isNotEmpty || draft.functionReservations.isNotEmpty) {
      return fromDraft(slot, draft);
    }
    final structured = fromDraft(slot, draft);
    final String text;
    try {
      text = printScriptDraft(draft);
    } on ScriptDocumentRefusal {
      return structured; // the language cannot state this program: keep the model
    }
    if (text.isEmpty) return structured; // an empty program is not a document
    return BackupScript(
      slot: slot,
      functionName: draft.functionName,
      properties: structured.properties,
      inputs: const [],
      outputs: const [],
      variables: const [],
      constants: const [],
      lines: const [],
      text: text,
      textSha256: sha256OfText(text),
      links: scriptLinksOf(draft),
    );
  }

  /// The structured model of [draft]: the previous generation's form, which an archive written
  /// before the text form carries and which stays the fallback for a program the language cannot
  /// state. Never the form a capture prefers - [fromDocument] is.
  static BackupScript fromDraft(int slot, ScriptDraft draft) {
    BackupScriptValue value(ScriptDraftValue v, {required bool isInput}) =>
        BackupScriptValue(
          name: v.name,
          type: dataTypeWord(v.type),
          size: v.size,
          value: v.value.isEmpty
              ? null
              : encodeSemantic(v.type, v.value, typeCode: v.typeCode),
          ui: isInput
              ? BackupInputSpec(
                  style: ScriptUiType.label(v.spec.uiType),
                  min: v.spec.min,
                  max: v.spec.max,
                  step: v.spec.step,
                  options: v.spec.options,
                )
              : null,
          binding: v.binding?.copy(),
        );
    return BackupScript(
      slot: slot,
      functionName: draft.functionName,
      properties: scriptPropertiesOf(draft.properties),
      inputs: [for (final v in draft.inputs) value(v, isInput: true)],
      outputs: [for (final v in draft.outputs) value(v, isInput: false)],
      variables: [for (final v in draft.variables) value(v, isInput: false)],
      constants: [for (final v in draft.constants) value(v, isInput: false)],
      lines: [for (final l in draft.lines) BackupLine.of(l)],
      functions: [for (final f in draft.functions) BackupFunction.of(f)],
      functionReservations: [
        for (final r in draft.functionReservations)
          BackupFunctionReservation.of(r),
      ],
    );
  }

  /// Rebuilds the editable draft, which the restore compiles to the v3 image it writes
  /// (`compileArchivedScript` in `backup_restore.dart`). [toImage] stays the READ-side encoder of
  /// the previous generation - never the form a write sends.
  ///
  /// [warnings] is the archive-import side of the hex ruling (`hex_bytes.dart`), the same list
  /// `decodeSemantic` takes: a hex-carrying value whose digits do not pair up still decodes - a
  /// script that restores today keeps restoring - and every dropped digit is appended here,
  /// attributed to this script's slot and to the value it was read from. The restore's script
  /// write path passes a list and reports what it collected; a caller that is only re-encoding or
  /// comparing images passes nothing and pays nothing.
  ScriptDraft toDraft({List<HexTruncation>? warnings}) {
    if (text != null && !hasStructuredForm) {
      throw StateError(
        'this archive carries the script\'s text, not the structured form: compile the text '
        '(`compileArchivedScript` in backup_restore.dart)',
      );
    }
    ScriptDraftValue value(
      BackupScriptValue v,
      String section, {
      bool isInput = false,
    }) {
      final type = dataTypeFromWord(v.type) ?? DataType.number;
      // The whole type code the archived row states: a container's shape is in the type, and the
      // archive carries it in the row's size (a vector) or its semantic value (a matrix).
      final code = archiveEntryTypeCode(v.type, v.size, v.value);
      final rowWarnings = <HexTruncation>[];
      final bytes = decodeSemantic(
        type,
        v.value,
        size: v.size,
        typeCode: code,
        warnings: rowWarnings,
      );
      for (final warning in rowWarnings) {
        warnings?.add(
          warning.at('${backupScriptSubject(this)} / $section "${v.name}"'),
        );
      }
      return ScriptDraftValue(
        name: v.name,
        type: type,
        typeCode: code,
        size: v.size,
        value: bytes == null ? Uint8List(0) : Uint8List.fromList(bytes),
        spec: v.ui == null
            ? const ScriptInputSpec()
            : ScriptInputSpec(
                uiType: _uiStyle(v.ui!.style),
                min: v.ui!.min,
                max: v.ui!.max,
                step: v.ui!.step,
                options: v.ui!.options,
              ),
        binding: v.binding?.copy(),
      );
    }

    final props = propertiesWord;
    // A draft never carries a literal a predefine can carry (`script_literals.dart`), so the
    // archive's semantic form and the image rebuilt from it agree on the constant table.
    final literals = convertScriptLiterals(
      constants: [for (final v in constants) value(v, 'constant')],
      lines: [for (final l in lines) l.toLine()],
      functions: [for (final f in functions) f.toFunction()],
    );
    return ScriptDraft(
      functionName: functionName,
      properties: props,
      inputs: [for (final v in inputs) value(v, 'input', isInput: true)],
      outputs: [for (final v in outputs) value(v, 'output')],
      variables: [for (final v in variables) value(v, 'variable')],
      constants: literals.constants,
      lines: literals.lines,
      functions: literals.functions,
      functionReservations: [
        for (final r in functionReservations) r.toRecord(),
      ],
    );
  }
}

/// One Register link [draft] declares, by the names its document writes: the alias a declaration
/// is written as and the `@Block.Field` (or `@12.2`) its binding names.
///
/// The one place the links of a document are built, so the archive's capture, the app's source
/// store and an archive's adoption of a text cannot disagree about what a link line says. A
/// declaration with no binding names no field and contributes nothing.
List<BackupScriptLink> scriptLinksOf(ScriptDraft draft) => [
  for (final v in [...draft.inputs, ...draft.outputs])
    if (v.binding != null)
      BackupScriptLink(
        name: writeScriptName(v.name),
        target: fieldReference(v.binding!.target),
      ),
];

/// `@Block.Field` by the metadata's own indices, the reference a converted document writes
/// (`Script Language.md:96`, `script_document.dart`'s own `_fieldText`).
String fieldReference(int info) => '@${(info >> 22) & 0x3FF}.${(info >> 8) & 0xFF}';

int _uiStyle(String style) {
  for (final v in [
    ScriptUiType.auto,
    ScriptUiType.number,
    ScriptUiType.slider,
    ScriptUiType.toggle,
    ScriptUiType.button,
    ScriptUiType.dropdown,
    ScriptUiType.swatch,
  ]) {
    if (ScriptUiType.label(v) == style) return v;
  }
  return ScriptUiType.auto;
}
