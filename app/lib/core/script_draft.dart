/// Editable in-memory model of a script (Docs/App/Service views/Script.md). The editor
/// loads a `SCR_XXX` file into a [ScriptDraft], edits it, and writes it back by COMPILING it to a
/// v3 body (`lib/core/script_write.dart`), which is the only form a current loader accepts.
/// [ScriptDraft.toImage] is the previous generation's encoder, kept for the backup lane's
/// read/compare side, not for a write.
library;

import 'dart:typed_data';

import 'script_disassembler.dart';
import 'script_file.dart';
import 'script_functions.dart';
import 'script_instructions.dart';
import 'script_literals.dart';
import 'types.dart';

/// The Register field a declared input or output mirrors (`Docs/Services/Script.md:306`, "Binding
/// Record"): the field's `BlockInfo` word plus the metadata the Register reports for it.
///
/// The metadata travels with the declaration because it is what the record's `ValueInfo` must
/// hold: the device compares it with its own copy at load (`Script.md:317`), so a declaration whose
/// type or range disagrees with the field is refused by the compile instead of being uploaded to be
/// refused as `SCRIPT_REFUSE_BINDING_TYPE`.
class ScriptFieldBinding {
  const ScriptFieldBinding({
    required this.target,
    required this.name,
    required this.type,
    required this.size,
    this.readOnly = false,
  });

  /// The field's `BlockInfo` word: type 10 bits, instance 6, field 8, key 8.
  final int target;

  /// The field's name as the Register shows it. The file carries no name binding
  /// (`Script.md:317`), so this label lives in the draft only.
  final String name;

  /// The field's `DataType` (`ValueInfo.type`).
  final int type;

  /// The field's value length in bytes (`ValueInfo.size`).
  final int size;

  /// The Register's read-only flag: a write binding to this field cannot succeed.
  final bool readOnly;

  /// The same field, as the source record stores it.
  ScriptFieldBinding copy() => ScriptFieldBinding(
    target: target,
    name: name,
    type: type,
    size: size,
    readOnly: readOnly,
  );

  @override
  String toString() => '$name (${dataTypeWord(DataType.fromValue(type))}, '
      '${size}B${readOnly ? ', read-only' : ''})';
}

class ScriptDraftValue {
  String name;
  DataType type;

  /// The wire type code this declaration states, or null when it is derived.
  ///
  /// A container's SHAPE is in its type code (owner, 2026-12-06): `0x0104` is a vector of 4 and
  /// `0x0212` a 2x3 matrix. [type] is only the family, so the whole code is kept here whenever it
  /// is known - from a device field, from a `vector<n>`/`matrix<r, c>` declaration, or from a file
  /// that carries it - and [typeCode] derives it otherwise.
  int? _typeCode;

  /// Constant value / input default (unused for outputs and variables). When non-empty,
  /// the declared size follows the value's byte length.
  Uint8List value;

  /// Declared size for value-less entries (outputs/variables); ignored while [value] is set.
  int _declaredSize;

  /// UI specification (inputs only).
  ScriptInputSpec spec;

  /// The Register field this input or output mirrors, or null when the declaration names none.
  ///
  /// The compile writes one binding record per bound declaration and refuses an unbound input or
  /// output by name; variables and constants have no field to bind.
  ScriptFieldBinding? binding;

  ScriptDraftValue({
    this.name = '',
    DataType type = DataType.number,
    int? typeCode,
    int? size,
    Uint8List? value,
    this.spec = const ScriptInputSpec(),
    this.binding,
  }) : type = typeCode == null ? type : DataType.fromValue(typeCode),
       value = value ?? Uint8List(0),
       _declaredSize = 0 {
    _typeCode = typeCode;
    _declaredSize = size ?? defaultSizeForType(this.type);
  }

  /// Size is derived: from the value bytes when present, otherwise from the type.
  int get size => value.isNotEmpty ? value.length : _declaredSize;

  /// The wire type code: the explicit one when the declaration states it, otherwise the family's
  /// bare base for a scalar and, for a container, the shape the declaration's own size implies -
  /// a vector's element count is `size / 4`, and a matrix is 2x3 (the wire's default for a
  /// declaration that states no shape, `defaultSizeForType`).
  int get typeCode {
    final explicit = _typeCode;
    if (explicit != null) return explicit;
    switch (type) {
      case DataType.vector:
        final n = size ~/ 4;
        return vectorTypeCode(n < 1 ? 1 : (n > 255 ? 255 : n));
      case DataType.matrix:
        // A matrix's shape cannot be derived from a byte count: a declaration that states no shape
        // takes the default it is created with, 2x3 (24 B, `defaultSizeForType`).
        return matrixTypeCode(2, 3);
      default:
        return type.value;
    }
  }

  /// Changes the type, deriving a new default size and clearing any value.
  void setType(DataType next) {
    type = next;
    _typeCode = null;
    value = Uint8List(0);
    _declaredSize = defaultSizeForType(next);
    if (!uiStylesForType(next).contains(spec.uiType)) {
      spec = ScriptInputSpec(uiType: ScriptUiType.auto);
    }
  }

  /// Declares the whole type code, keeping [type] as its family and the size as the shape's own
  /// byte length when the code states one.
  void setTypeCode(int code) {
    final next = DataType.fromValue(code);
    type = next;
    _typeCode = code;
    value = Uint8List(0);
    _declaredSize = valueShapeOfType(code)?.sizeBytes ?? defaultSizeForType(next);
    if (!uiStylesForType(next).contains(spec.uiType)) {
      spec = ScriptInputSpec(uiType: ScriptUiType.auto);
    }
  }

  /// Sets the value bytes; the declared size follows the value length.
  void setValue(Uint8List next) {
    value = next;
    if (next.isNotEmpty) _declaredSize = next.length;
  }

  ValueInfo get info => ValueInfo(type: typeCode, size: size);
}

/// One constant of a draft and what the small-literal pass decided about it
/// ([convertScriptLiterals]).
class ScriptConstantUse {
  const ScriptConstantUse({
    required this.index,
    required this.name,
    required this.type,
    required this.operands,
    required this.predefine,
    required this.reason,
  });

  /// The constant's index in the draft the pass read.
  final int index;
  final String name;
  final DataType type;

  /// Operand positions (in the program and in every local/macro body) that reference it.
  final int operands;

  /// The predefine that now carries the value in those positions, or null when the constant
  /// stays stored.
  final ScriptSymbol? predefine;

  /// Why the constant stays stored (empty when [predefine] is set).
  final String reason;

  bool get converts => predefine != null;
}

/// A draft's constant table and program after its small literals became predefine operands
/// (Docs/Services/Script.md symbol kind 6; see `script_literals.dart`).
class ScriptLiteralConversion {
  const ScriptLiteralConversion({
    required this.constants,
    required this.lines,
    required this.functions,
    required this.uses,
  });

  /// The constants that stay stored, in their original order (only the converted ones are gone,
  /// so the survivors keep their relative order and meaning).
  final List<ScriptDraftValue> constants;

  /// The program with every referencing operand rewritten - and the remaining constant symbols
  /// renumbered to the survivors' new indices.
  final List<ScriptLine> lines;

  /// The declared functions, with local/macro bodies rewritten the same way.
  final List<ScriptFunction> functions;

  /// One entry per constant of the draft the pass read, in index order.
  final List<ScriptConstantUse> uses;

  List<ScriptConstantUse> get converted => [
    for (final u in uses)
      if (u.converts) u,
  ];
}

/// Replaces every small literal constant an operand references with the predefine that carries
/// it, and drops the constant.
///
/// The value is only ever converted when the predefine reproduces it bit-exactly
/// ([scriptLiteralPredefine]); a `BlockInfo`, a container, a lossy fraction, a constant no
/// operand references, or a constant a Flow `Jump`/`Call` uses as a line target stays stored.
/// Conversion does not change the instruction stream's length: one 4-byte symbol replaces
/// another, so flow targets and function layout are untouched.
///
/// The program and every local/macro body are rewritten together with the table - a dropped
/// constant's indices would otherwise shift the references of the survivors - so a re-save
/// cannot renumber or drop a constant in a way that changes what the script does.
ScriptLiteralConversion convertScriptLiterals({
  required List<ScriptDraftValue> constants,
  required List<ScriptLine> lines,
  List<ScriptFunction> functions = const [],
}) {
  // 1. Which constants a predefine can carry at all.
  final candidate = <int, ScriptSymbol>{};
  final reason = <int, String>{};
  for (var i = 0; i < constants.length; i++) {
    final c = constants[i];
    final decision = scriptLiteralPredefine(c.type, c.value);
    if (decision.converts) {
      candidate[i] = decision.symbol!;
    } else {
      reason[i] = decision.reason;
    }
  }

  // 2. How many operands reference each constant, which are line targets, and which a
  //    destination names (a destination must be writable, so such a constant is malformed
  //    already - it is never rewritten into a predefine, only renumbered).
  final uses = <int, int>{};
  final unwritable = <int>{};
  void scan(List<ScriptLine> program) {
    for (final line in program) {
      final def = line.def;
      final isTarget =
          def != null &&
          def.category == catFlow &&
          (def.op == 3 || def.op == 4);
      for (final d in line.destinations) {
        if (d.type != symConstant) continue;
        uses[d.value] = (uses[d.value] ?? 0) + 1;
        unwritable.add(d.value);
      }
      for (var i = 0; i < line.operands.length; i++) {
        final o = line.operands[i];
        if (o.type != symConstant) continue;
        uses[o.value] = (uses[o.value] ?? 0) + 1;
        if (isTarget && i == 0) unwritable.add(o.value);
      }
    }
  }

  scan(lines);
  for (final f in functions) {
    if (f.hasBody) scan(f.body);
  }

  // 3. A constant nothing references has no operand position to move into, and a line target or
  //    a destination is not a literal: those stay stored (nothing is silently deleted).
  for (final i in candidate.keys.toList()) {
    if ((uses[i] ?? 0) == 0) {
      reason[i] = 'no operand references it';
      candidate.remove(i);
    } else if (unwritable.contains(i)) {
      reason[i] = 'a Flow Jump/Call or a destination names it';
      candidate.remove(i);
    }
  }

  final analyses = <ScriptConstantUse>[
    for (var i = 0; i < constants.length; i++)
      ScriptConstantUse(
        index: i,
        name: constants[i].name,
        type: constants[i].type,
        operands: uses[i] ?? 0,
        predefine: candidate[i],
        reason: reason[i] ?? '',
      ),
  ];
  if (candidate.isEmpty) {
    // Nothing converts: hand back what was read, so a load stays allocation-free.
    return ScriptLiteralConversion(
      constants: constants,
      lines: lines,
      functions: functions,
      uses: analyses,
    );
  }

  // 4. The survivors' new indices, in their original order.
  final newIndex = <int, int>{};
  final kept = <ScriptDraftValue>[];
  for (var i = 0; i < constants.length; i++) {
    if (candidate.containsKey(i)) continue;
    newIndex[i] = kept.length;
    kept.add(constants[i]);
  }

  /// A constant symbol keeps its meaning: it follows the survivors' renumbering. Only an
  /// operand is ever replaced by a predefine - a destination cannot be one (it must be
  /// writable) and neither can a flow target (it is an address).
  ScriptSymbol renumber(ScriptSymbol symbol) {
    if (symbol.type != symConstant) return symbol;
    final index = newIndex[symbol.value];
    return index == null ? symbol : ScriptSymbol.constant(index);
  }

  ScriptSymbol rewrite(ScriptSymbol symbol) {
    if (symbol.type != symConstant) return symbol;
    final literal = candidate[symbol.value];
    return literal ?? renumber(symbol);
  }

  ScriptLine rewriteLine(ScriptLine line) => ScriptLine(
    destinations: [for (final d in line.destinations) renumber(d)],
    instruction: line.instruction,
    operands: [for (final o in line.operands) rewrite(o)],
    functionTarget: line.functionTarget,
  );

  assert(() {
    // The survivors keep their original relative order: only converted entries are removed.
    final survivors = [
      for (var i = 0; i < constants.length; i++)
        if (!candidate.containsKey(i)) constants[i],
    ];
    if (survivors.length != kept.length) return false;
    for (var i = 0; i < survivors.length; i++) {
      if (!identical(survivors[i], kept[i])) return false;
    }
    return true;
  }());
  return ScriptLiteralConversion(
    constants: kept,
    lines: [for (final l in lines) rewriteLine(l)],
    functions: [
      for (final f in functions)
        f.hasBody
            ? ScriptFunction(
                name: f.name,
                kind: f.kind,
                body: [for (final l in f.body) rewriteLine(l)],
                globalFileId: f.globalFileId,
                globalMemOffset: f.globalMemOffset,
                globalInstrOffset: f.globalInstrOffset,
              )
            : f,
    ],
    uses: analyses,
  );
}

class ScriptDraft {
  String functionName;
  int properties;
  final List<ScriptDraftValue> inputs;
  final List<ScriptDraftValue> outputs;
  final List<ScriptDraftValue> variables;
  final List<ScriptDraftValue> constants;

  /// Function reservations carried through unchanged (one 16-byte record per linked global
  /// function; the count is the file header's Function count).
  List<List<int>> functionReservations;

  /// Declared functions (local/macro bodies + global parameters), kept in the file's app-only
  /// UI blob and laid out at assembly (Docs/Services/Script.md "Functions and Macros").
  final List<ScriptFunction> functions;

  List<ScriptLine> lines;

  ScriptDraft({
    this.functionName = '',
    this.properties = 0,
    List<ScriptDraftValue>? inputs,
    List<ScriptDraftValue>? outputs,
    List<ScriptDraftValue>? variables,
    List<ScriptDraftValue>? constants,
    List<List<int>>? functionReservations,
    List<ScriptFunction>? functions,
    List<ScriptLine>? lines,
  }) : inputs = inputs ?? [],
       outputs = outputs ?? [],
       variables = variables ?? [],
       constants = constants ?? [],
       functionReservations = functionReservations ?? [],
       functions = functions ?? [],
       lines = lines ?? [];

  /// A fresh script's draft from the declarations a "new script" dialog collects: an empty
  /// program with the file's function name and properties and its declared inputs, outputs,
  /// variables and constants (`Docs/Services/Script.md` "File Format").
  ///
  /// An input or output the dialog bound to a Register field carries that field
  /// ([ScriptFieldBinding]); one left unbound carries none, and the compile refuses it by name
  /// ([ScriptCompileFault.unresolvedBinding]) instead of writing a binding it does not have - the
  /// create path never falls back to a body without bindings.
  factory ScriptDraft.fromDeclarations({
    String functionName = '',
    int properties = 0,
    List<ValueInfo> inputs = const [],
    List<ValueInfo> outputs = const [],
    List<ValueInfo> variables = const [],
    List<ValueInfo> constants = const [],
    List<ScriptFieldBinding?> inputBindings = const [],
    List<ScriptFieldBinding?> outputBindings = const [],
  }) {
    ScriptDraftValue declared(
      ValueInfo info,
      String prefix,
      int index,
      ScriptFieldBinding? binding,
    ) => ScriptDraftValue(
      name: '$prefix ${index + 1}',
      type: info.dataType,
      typeCode: info.type,
      size: info.size,
      binding: binding,
    );
    return ScriptDraft(
      functionName: functionName,
      properties: properties,
      inputs: [
        for (var i = 0; i < inputs.length; i++)
          declared(
            inputs[i],
            'Input',
            i,
            i < inputBindings.length ? inputBindings[i] : null,
          ),
      ],
      outputs: [
        for (var i = 0; i < outputs.length; i++)
          declared(
            outputs[i],
            'Output',
            i,
            i < outputBindings.length ? outputBindings[i] : null,
          ),
      ],
      variables: [
        for (var i = 0; i < variables.length; i++)
          declared(variables[i], 'Variable', i, null),
      ],
      constants: [
        for (var i = 0; i < constants.length; i++)
          declared(constants[i], 'Constant', i, null),
      ],
    );
  }

  /// The draft a stored `SCR_XXX` file decodes to for editing.
  ///
  /// A v3 image (the format this app now writes, `Docs/Services/Script.md`) is a COMPILED body:
  /// its source lines, function names and app-only UI spec do not survive the compile, so it is
  /// refused by [fileName] instead of being half-read into a draft that a later save would
  /// recompile into a different script. A previous-generation image is decoded with the old
  /// parser; saving it compiles it to v3 (`lib/core/script_write.dart`).
  factory ScriptDraft.fromStoredImage(List<int> image, {required String fileName}) {
    // The generation is decided by the encoding bit, never by a length: an old-format body can
    // pass every length the old parser checks and still be unreadable as a v3 image.
    if (ScriptDisassembler.tryReadHeader(image) != null) {
      throw FormatException(
        '$fileName is a v3 script image (Properties bit 3 set). It is a compiled body, and the '
        'editor cannot recover a source draft from one: its lines, function names and input '
        'specification are not stored in the file. The Scripts page still decodes it as bytecode.',
      );
    }
    return ScriptDraft.fromFile(ScriptFileData.parse(image));
  }

  factory ScriptDraft.fromFile(ScriptFileData f) {
    final inputs = <ScriptDraftValue>[];
    for (var i = 0; i < f.inputs.length; i++) {
      inputs.add(
        ScriptDraftValue(
          name: f.nameOf(f.inputNames, i, 'Input'),
          type: f.inputs[i].dataType,
          typeCode: f.inputs[i].type,
          size: f.inputs[i].size,
          value: f.inputDefault(i),
          spec: i < f.inputSpecs.length
              ? f.inputSpecs[i]
              : const ScriptInputSpec(),
        ),
      );
    }
    final outputs = <ScriptDraftValue>[];
    for (var i = 0; i < f.outputs.length; i++) {
      outputs.add(
        ScriptDraftValue(
          name: f.nameOf(f.outputNames, i, 'Output'),
          type: f.outputs[i].dataType,
          typeCode: f.outputs[i].type,
          size: f.outputs[i].size,
        ),
      );
    }
    final variables = <ScriptDraftValue>[];
    for (var i = 0; i < f.variables.length; i++) {
      variables.add(
        ScriptDraftValue(
          name: f.nameOf(f.variableNames, i, 'Variable'),
          type: f.variables[i].dataType,
          typeCode: f.variables[i].type,
          size: f.variables[i].size,
        ),
      );
    }
    final constants = <ScriptDraftValue>[];
    for (var i = 0; i < f.constants.length; i++) {
      constants.add(
        ScriptDraftValue(
          name: f.nameOf(f.constantNames, i, 'Constant'),
          type: f.constants[i].dataType,
          typeCode: f.constants[i].type,
          size: f.constants[i].size,
          value: f.constantValue(i),
        ),
      );
    }
    final allLines = decodeScriptLines(f.instructions);
    // With functions the instruction stream is the assembled program (main then bodies); the
    // bodies are reconstructed from the UI-blob definitions, so only the main program's head is
    // kept as the editable program.
    final mainCount = f.functions.isEmpty
        ? allLines.length
        : (f.functionMainLineCount <= allLines.length
              ? f.functionMainLineCount
              : allLines.length);
    final mainLines = allLines.sublist(0, mainCount);
    for (final e in f.mainCallTargets.entries) {
      if (e.key >= 0 && e.key < mainLines.length) {
        mainLines[e.key].functionTarget = e.value;
      }
    }
    // The small literals this file stores as constants become predefine operands here, so the
    // editor shows a literal as a literal from the first load (and a save writes it back that
    // way). `script_literals.dart` owns the exactness gate.
    final literals = convertScriptLiterals(
      constants: constants,
      lines: mainLines,
      functions: [for (final fn in f.functions) fn.copy()],
    );
    return ScriptDraft(
      functionName: f.functionName,
      properties: f.properties,
      inputs: inputs,
      outputs: outputs,
      variables: variables,
      constants: literals.constants,
      functionReservations: [
        for (
          var o = 0;
          o + scriptFunctionReservationSize <= f.functionReservations.length;
          o += scriptFunctionReservationSize
        )
          f.functionReservations.sublist(o, o + scriptFunctionReservationSize),
      ],
      functions: literals.functions,
      lines: literals.lines,
    );
  }

  /// Assembles the program with its functions: the instruction stream (main + laid-out
  /// bodies), the function reservations for referenced global functions, and any assembly
  /// errors (a cycle or too-deep nesting).
  ScriptAssembly assemble() =>
      assembleScriptProgram(mainLines: lines, functions: functions);

  /// Main-program `Call` line index -> function index, for the file's UI blob.
  Map<int, int> _mainCallTargets(List<ScriptLine> program) => {
    for (var i = 0; i < program.length; i++)
      if (program[i].isCall && program[i].functionTarget != null)
        i: program[i].functionTarget!,
  };

  /// Serialises this draft with the PREVIOUS generation's encoder (24-byte header, symbol stream).
  ///
  /// This is a READ-SIDE form: the backup/restore lane rebuilds an archived script's old-format
  /// body with it, and compares an archive's semantics with a device's stored bytes. It is NOT the
  /// editor's write path - `lib/core/script_write.dart` compiles the draft to the v3 body the
  /// current loader accepts, and a v3 core refuses what this returns (`SCRIPT_REFUSE_HEADER`).
  /// Never hand its bytes to a storage write.
  Uint8List toImage() {
    // The encoder's literal rule (Docs/Services/Script.md symbol kind 6): a small literal is
    // emitted as a predefine in its operand position rather than as a constant slot. Applied
    // here as well as at load, so every image the app writes obeys the rule - including one
    // built from an archive's semantic form, which never passes through `fromFile`.
    final literals = convertScriptLiterals(
      constants: constants,
      lines: lines,
      functions: functions,
    );
    final program = literals.lines;
    final assembly = assembleScriptProgram(
      mainLines: program,
      functions: literals.functions,
    );
    // Assembly must be clean before upload - the editor refuses a cyclic/too-deep graph first.
    // If it is not (a direct toImage caller skipped validation), fall back to the unassembled
    // program rather than writing an empty instruction stream.
    final hasFunctions = literals.functions.isNotEmpty;
    final assembled = hasFunctions && assembly.ok;
    return ScriptFileBuilder(
      properties: properties,
      inputs: [for (final v in inputs) v.info],
      outputs: [for (final v in outputs) v.info],
      variables: [for (final v in variables) v.info],
      constants: [for (final v in literals.constants) v.info],
      inputDefaults: [for (final v in inputs) v.value.toList()],
      constantValues: [for (final v in literals.constants) v.value.toList()],
      instructions: encodeScriptLines(assembled ? assembly.lines : program),
      functionName: functionName,
      inputNames: [for (final v in inputs) v.name],
      outputNames: [for (final v in outputs) v.name],
      variableNames: [for (final v in variables) v.name],
      constantNames: [for (final v in literals.constants) v.name],
      inputSpecs: [for (final v in inputs) v.spec],
      functionReservations: assembled
          ? assembly.reservations
          : functionReservations,
      functions: literals.functions,
      functionMainLineCount: assembled ? assembly.mainLineCount : 0,
      mainCallTargets: assembled ? _mainCallTargets(program) : const {},
    ).build();
  }

  ScriptValidationContext get validationContext => ScriptValidationContext(
    inputTypes: [for (final v in inputs) v.type.value],
    outputTypes: [for (final v in outputs) v.type.value],
    variableTypes: [for (final v in variables) v.type.value],
    constantTypes: [for (final v in constants) v.type.value],
  );

  /// The declared data type a symbol refers to (null for predefines/unknown).
  DataType? valueTypeOf(ScriptSymbol s) => switch (s.type) {
    symInput => s.value < inputs.length ? inputs[s.value].type : null,
    symOutput => s.value < outputs.length ? outputs[s.value].type : null,
    symVariable => s.value < variables.length ? variables[s.value].type : null,
    symConstant => s.value < constants.length ? constants[s.value].type : null,
    _ => null,
  };

  /// The list backing [category].
  List<ScriptDraftValue> listOf(ScriptValueCategory category) =>
      switch (category) {
        ScriptValueCategory.input => inputs,
        ScriptValueCategory.output => outputs,
        ScriptValueCategory.variable => variables,
        ScriptValueCategory.constant => constants,
      };
}

/// The four value lists of a script draft, shared by the editor UI.
enum ScriptValueCategory {
  input,
  output,
  variable,
  constant;

  /// The Register field the category is exposed through (variables/constants are internal).
  int get field => switch (this) {
    input => ScriptField.input,
    output => ScriptField.output,
    variable => ScriptField.variable,
    constant => ScriptField.constant,
  };

  /// The symbol type that references an entry of this category.
  int get symbolType => switch (this) {
    input => symInput,
    output => symOutput,
    variable => symVariable,
    constant => symConstant,
  };

  String get label => switch (this) {
    input => 'Input',
    output => 'Output',
    variable => 'Variable',
    constant => 'Constant',
  };

  String get pluralLabel => switch (this) {
    input => 'Inputs',
    output => 'Outputs',
    variable => 'Variables',
    constant => 'Constants',
  };
}
