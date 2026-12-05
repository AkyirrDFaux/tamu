/// Semantic script representation for backups (Docs/App/Backup.md: the storage
/// format describes "all the functionalities", including Scripts, in words).
///
/// A `SCR_XXX` file is decoded into a [BackupScript] (function name, properties,
/// inputs/outputs/variables/constants with type words and semantic values, and the
/// instruction lines) so a firmware change to the binary packing does not invalidate
/// a backup. It re-serialises through the normal [ScriptDraft] codec.
library;

import 'dart:typed_data';

import 'backup_value.dart';
import 'hex_bytes.dart';
import 'script_draft.dart';
import 'script_file.dart';
import 'script_instructions.dart';
import 'types.dart';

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

  const BackupScriptValue({
    required this.name,
    required this.type,
    required this.size,
    this.value,
    this.ui,
  });

  Map<String, dynamic> toJson() => {
    'name': name,
    'type': type,
    'size': size,
    if (value != null) 'value': value,
    if (ui != null) 'ui': ui!.toJson(),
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

const List<String> _propertyWords = [
  'Load on boot',
  'Run on load',
  'Function library',
];

/// The Properties bits matching [_propertyWords] by index (ScriptProperties owns the values).
const List<int> _propertyBits = [
  ScriptProperties.loadOnBoot,
  ScriptProperties.runOnLoad,
  ScriptProperties.functionLibrary,
];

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
  });

  Map<String, dynamic> toJson() => {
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

  static BackupScript fromJson(Map<String, dynamic> json) => BackupScript(
    slot: (json['slot'] as num?)?.toInt() ?? -1,
    functionName: json['function'] as String? ?? '',
    properties: (json['properties'] as List?)?.cast<String>() ?? const [],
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

  static List<BackupScriptValue> _values(Object? raw) => (raw as List? ?? [])
      .map((e) => BackupScriptValue.fromJson(e as Map<String, dynamic>))
      .toList();

  /// Decodes a raw `SCR_XXX` image into the semantic form.
  static BackupScript fromImage(int slot, List<int> image) {
    final file = ScriptFileData.parse(image);
    final draft = ScriptDraft.fromFile(file);
    return fromDraft(slot, draft);
  }

  static BackupScript fromDraft(int slot, ScriptDraft draft) {
    BackupScriptValue value(ScriptDraftValue v, {required bool isInput}) =>
        BackupScriptValue(
          name: v.name,
          type: dataTypeWord(v.type),
          size: v.size,
          value: v.value.isEmpty ? null : encodeSemantic(v.type, v.value),
          ui: isInput
              ? BackupInputSpec(
                  style: ScriptUiType.label(v.spec.uiType),
                  min: v.spec.min,
                  max: v.spec.max,
                  step: v.spec.step,
                  options: v.spec.options,
                )
              : null,
        );
    return BackupScript(
      slot: slot,
      functionName: draft.functionName,
      properties: [
        for (var i = 0; i < _propertyWords.length; i++)
          if (draft.properties & _propertyBits[i] != 0) _propertyWords[i],
      ],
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
    ScriptDraftValue value(
      BackupScriptValue v,
      String section, {
      bool isInput = false,
    }) {
      final type = dataTypeFromWord(v.type) ?? DataType.number;
      final rowWarnings = <HexTruncation>[];
      final bytes = decodeSemantic(
        type,
        v.value,
        size: v.size,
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
      );
    }

    var props = 0;
    for (var i = 0; i < _propertyWords.length; i++) {
      if (properties.contains(_propertyWords[i])) props |= _propertyBits[i];
    }
    // The Properties word also declares the slot (bits 8-15). The boot load reads it to know
    // where an on-boot file goes; without it every file declares slot 0 and they collide.
    if (slot >= 0) props = scriptPropertiesWithSlot(props, slot);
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
