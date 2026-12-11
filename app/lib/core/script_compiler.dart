/// The script compile step: source ([ScriptDraft]) to a proven [ScriptSource] and image
/// (Docs/Services/Script.md "Memory Layout", "Stack", "Emitted by the App").
///
/// [ScriptEmitter] is an encoder: it writes the counts, cells, constants and branch targets it is
/// given and refuses only what the format cannot state. This module is the prover that supplies
/// those numbers:
///
///  * **Cell allocation.** Inputs, outputs and variables are laid into the cell space in
///    declaration order, each value taking the cells its type occupies (`Script.md:14-31`); the
///    constants go into the data section, one data word per cell of the literal (`:286`).
///  * **Frame overlay.** Each function body's frame is placed in the one cell space; two frames
///    share cells only when neither function can reach the other in the call graph (`:32`), and
///    the report records every frame's base, size and stack peak.
///  * **Stack proof.** Every instruction's effect comes from the one instruction table
///    ([scriptInstructionTable], whose effect strings the disassembler shows); the depth is proven
///    at every instruction, along branches and calls. The proof follows the call graph, not the
///    body order: a callee is proved before its caller, so a call site adds the callee's own peak
///    above the caller's depth however the functions are declared. Each frame reports its own peak
///    and its peak along its calls, and a worst case above `SCRIPT_STACK_CELLS` (32) is refused at
///    compile time with the function and the depth named (`:34`, `:38`, `:90`).
///  * **`Yield` insertion.** One `Yield` at every loop back edge, so a pass advances one
///    iteration and cannot be starved; the backstop is the 2,048-instruction budget (`:68`, `:72`,
///    `:213`). The back edge is the unconditional `Jump` that closes a loop - the one an
///    `End block` emits for a `While`, and any authored `Jump` whose target lies at or before it.
///    A loop form with no identifiable back edge is refused, not skipped.
///  * **n-ary and vector lowering.** `Add`/`Subtract`/`Multiply`/`Divide`/`Minimum`/`Maximum`/
///    `And`/`Or` over a chain are one instruction whose parameter is the operand count (`:181`);
///    element-wise container arithmetic is one vector instruction of the container's element
///    count (`:185`, `:217`). No vector logical operation exists in this format, so a vector
///    `and`/`or` lowers to one scalar `And`/`Or` per element.
///  * **Conversion insertion.** `IntToNumber`, `NumberToInt` and `ToBool` where the written
///    representation differs from the stored one - the only conversion words the app emits
///    (`:199`, `:215`).
///  * **Refusals before a file is written.** Over the cell budget, over the stack, an unresolved
///    binding, a missing constant, a malformed expression, recursion and a call graph deeper than
///    the VM's cap are each a named [ScriptCompileRefused] carrying the offending item.
///
/// The front end is this app's line model: a [ScriptDraft]'s lines hold destinations, an
/// instruction and operands, and a `Set`/`If`/`While`/`Wait until` line's operands are an infix
/// expression stream (`script_instructions.dart`, `expressionOps`). The grammar mirrors the
/// editor's validator exactly - left to right, no precedence - so a script the editor accepts is
/// the script this compiler reads.
///
/// The second front end is the language's own tree: [compileScriptText] parses
/// `Docs/Services/Script Language.md` with the front end in `script_frontend.dart` and lowers the
/// [ScriptProgram] onto the same cell allocation, frame overlay, stack proof, `Yield` insertion
/// and emitter this module already carries (`script_program_compiler.dart`, a part of this
/// library). The line model above stays the editor's; the lowering only ADDS a front end, so the
/// emitter and the proofs have one implementation.
library;

import 'dart:typed_data';

import 'name_fold.dart';
import 'render_dict.dart'
    show isRenderDictType, renderDictKeyIndexOf, renderDictKeyNames;
import 'script_analysis.dart' show ScriptBlockKeys;
import 'script_ast.dart';
import 'script_description.dart';
import 'script_diagnostics.dart';
import 'script_disassembler.dart';
import 'script_draft.dart';
import 'script_emitter.dart';
import 'script_frontend.dart' show parseScriptText;
import 'script_instructions.dart';
import 'script_lexer.dart' show scriptRenderIndex;
import 'script_optimizer.dart';
import 'script_value_types.dart';
import 'types.dart';

part 'script_program_compiler.dart';

/// `SCR_CELL_BUDGET` as the compile step applies it (`Script.md:14`).
const int scriptCellBudget = 4096;

/// `SCRIPT_STACK_CELLS` (`Script.md:34`).
const int scriptStackCells = 32;

/// The VM's call-depth cap (`Script.md:38`).
const int scriptCallDepthCap = 8;

/// The per-dispatch instruction budget a yielded loop never reaches (`Script.md:72`).
const int scriptDispatchBudget = 2048;

/// Why a compile refused to produce a file. Each kind carries the loader code the refusal answers
/// with where the format has one, so a page shows it the way it shows a load refusal.
enum ScriptCompileFault {
  /// `CellCount` above `SCR_CELL_BUDGET`.
  overCellBudget(ScriptRefusalCode.stack, 'SCRIPT_COMPILE_OVER_BUDGET'),

  /// The proven depth is above `SCRIPT_STACK_CELLS`.
  overStackDepth(ScriptRefusalCode.stack, 'SCRIPT_COMPILE_OVER_STACK'),

  /// A declared input or output has no binding record, so its field never reaches its cells.
  unresolvedBinding(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_NO_BINDING'),

  /// A written name matches two stored names once every `_` reads as a space, so the compile
  /// cannot tell which field the reference means (`Register.md`, names of blocks and fields).
  ambiguousName(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_AMBIGUOUS_NAME'),

  /// A binding's declared type or size disagrees with the field's metadata, which the device
  /// compares with its own copy at load (`Script.md:317`).
  bindingType(ScriptRefusalCode.bindingType, 'SCRIPT_COMPILE_BINDING_TYPE'),

  /// A binding's field spans more cells than an alias record can state: its count is a `uint16`,
  /// so the description block cannot name the field's true length. The compile refuses by name
  /// rather than write a wrapped count that every view would then trust.
  bindingTooLarge(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_BINDING_TOO_LARGE'),

  /// A write binding names a read-only field, so the write cannot succeed (`Script.md:317`).
  readOnlyBinding(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_READ_ONLY_BINDING'),

  /// A keyed register reference names a key the field does not have, so the address it asks for is
  /// not one the device holds. Named with the key and the field rather than folding into
  /// [unresolvedBinding]: the field is there and the key is what is wrong.
  missingKey(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_NO_KEY'),

  /// A keyed register reference names a key of a field that holds one value, so there is no key to
  /// choose: the key the text wrote is meaningless and is refused rather than ignored.
  keyOnSingleValue(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_SINGLE_VALUE_KEY'),

  /// A register reference writes its key as a SUBSCRIPT (`@Block.Field[COLOUR_1]`). A key is a
  /// component of the address (`Script Language.md:27` brackets the block's instance and nothing
  /// else), so the reference is refused naming the entry's own component form - the dictionary's
  /// name, or the index (owner, 2026-12-06; card t_10773674).
  keyAsSubscript(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_KEY_SUBSCRIPT'),

  /// A dictionary reference names an entry the field's dictionary does not have, so the name is a
  /// typo and the address it asks for is not one the device holds. The keys of a dictionary field
  /// are NAMED, so the name itself is the check: it is refused by name rather than indexed to a
  /// guessed key, and the refusal lists nothing rather than inviting the reader to count indices.
  missingKeyName(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_NO_KEY_NAME'),

  /// A dictionary reference names an entry of a field that is not a dictionary, so there are no
  /// entry names to resolve: the field is named and the reference refused by this kind, not as a
  /// missing field or a missing key.
  nameOnNonDictionary(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_NAME_NOT_DICTIONARY'),

  /// A symbol names a constant the draft does not hold.
  missingConstant(ScriptRefusalCode.operand, 'SCRIPT_COMPILE_NO_CONSTANT'),

  /// The source cannot be lowered: an unknown instruction, a bad expression, an unsupported
  /// shape.
  malformedSource(ScriptRefusalCode.encoding, 'SCRIPT_COMPILE_MALFORMED'),

  /// A literal in a `uint32` site has no `uint32` value: it is negative, fractional, or past
  /// 4294967295, so writing it would have to wrap or round. Named with the value rather than
  /// folded into [malformedSource], because the literal is well-formed and the TYPE is what
  /// cannot hold it (card t_537d3062, G3).
  uint32Range(ScriptRefusalCode.operand, 'SCRIPT_COMPILE_UINT32_RANGE'),

  /// An expression mixes `uint32` with `number`, `index`, `bool` or `colour`. There is no silent
  /// promotion in either direction: a `uint32` cell is a raw 32-bit word and the others are not,
  /// so the refusal names the conversion the text would need (card t_537d3062, G3).
  uint32Mix(ScriptRefusalCode.operand, 'SCRIPT_COMPILE_UINT32_MIX'),

  /// A literal in an `unknown` site has no raw cell: it is fractional or outside the cell's 32
  /// bits, so writing it would round or wrap. Named with the value rather than folded into
  /// [malformedSource], because the literal is well-formed and the CELL is what cannot hold it
  /// (card t_e3198576).
  unknownLiteral(ScriptRefusalCode.operand, 'SCRIPT_COMPILE_UNKNOWN_LITERAL'),

  /// A value whose type is not known - an `unknown` - is assigned to a variable or stored into a
  /// field of known type. `unknown` is a statement about the cell, not a wildcard: the language
  /// states no conversion from it, so the assignment is refused by kind, naming both types, rather
  /// than inventing one (card t_e3198576).
  unknownAssign(ScriptRefusalCode.bindingType, 'SCRIPT_COMPILE_UNKNOWN_ASSIGN'),

  /// A written block name is `r` followed by a buffer index, which is the render space's own head
  /// (`@r0.8.2`, `Script Language.md:27`). One spelling would then name two addresses, so the
  /// compile refuses the block by name rather than leaving the parse to pick a space.
  renderBlockName(ScriptRefusalCode.binding, 'SCRIPT_COMPILE_RENDER_BLOCK_NAME'),

  /// The call graph has a cycle; the format has no recursion (`Script.md:32`).
  recursion(ScriptRefusalCode.encoding, 'SCRIPT_COMPILE_RECURSION'),

  /// A `Call` names a function the compile was not given, or the nesting is past the cap.
  unresolvedCall(ScriptRefusalCode.target, 'SCRIPT_COMPILE_NO_FUNCTION'),

  /// A loop form has no identifiable back edge, so the one `Yield` its back edge needs cannot be
  /// placed (`Script.md:213`). A silent skip would leave the loop starving a pass.
  loopWithoutBackEdge(ScriptRefusalCode.encoding, 'SCRIPT_COMPILE_NO_BACK_EDGE');

  const ScriptCompileFault(this.refusalCode, this.name);

  /// The loader refusal code this compile refusal stands in for.
  final int refusalCode;

  /// A stable name for the fault.
  final String name;
}

/// A source this compile step refuses to write, with the offending item named.
class ScriptCompileRefused implements Exception {
  const ScriptCompileRefused(this.fault, this.item, this.problem);

  final ScriptCompileFault fault;

  /// The offending item: a cell count, a stack depth, a declaration index, a line index, a
  /// function index - the loader's own `uint16` shape.
  final int item;

  /// One sentence naming the offending thing, including the function where there is one.
  final String problem;

  /// The loader's code name the refusal answers with.
  String get codeName => ScriptRefusalCode.name(fault.refusalCode);

  String get text => '${fault.name} ($codeName/${fault.refusalCode}) item $item: $problem';

  @override
  String toString() => text;
}

/// One binding the compile lays into the file: the field a declared input or output mirrors.
///
/// `Script.md:8`, `:306-317`: a binding is one block field and the cell range that mirrors it.
/// The caller declares the pairs and a declared value with no binding is refused
/// ([ScriptCompileFault.unresolvedBinding]).
///
/// [type] and [size] are the field's own metadata (`ValueInfo.type`, `ValueInfo.size` in bytes),
/// which the record carries and the device compares with its copy at load (`Script.md:317`). A
/// declaration that disagrees with them is refused ([ScriptCompileFault.bindingType]); when they
/// are omitted the declaration's own type and byte size are what the record states.
class ScriptCompileBinding {
  const ScriptCompileBinding({
    required this.name,
    required this.target,
    this.kind = ScriptBindingKind.read,
    this.type,
    this.size,
    this.readOnly = false,
  });

  /// The name of the input or output declaration this binding mirrors.
  final String name;

  /// The field's `BlockInfo` word: type 10 bits, instance 6, field 8, key 8.
  final int target;

  /// Read (the field into the cells) or write (the cells into the field).
  final ScriptBindingKind kind;

  /// The field's `DataType` as the Register reports it, or null when the caller states only the
  /// declaration.
  final int? type;

  /// The field's value length in bytes as the Register reports it, or null.
  final int? size;

  /// Whether the Register's metadata marks the field read-only: a write binding to one cannot
  /// succeed (`Script.md:317`).
  final bool readOnly;
}

/// A function the compile lays out: its body, the cells its frame needs and its calling
/// convention (`Script.md:39-48`).
///
/// [locals] is the cell range the body uses for its own values; the compile overlays it with the
/// frames of every function it cannot reach (`Script.md:32`). A `Call` line names the function in
/// `functionTarget` and lists its arguments in `operands`, pushed left to right before the call.
class ScriptCompileFunction {
  const ScriptCompileFunction({
    required this.name,
    required this.body,
    this.locals = 0,
    this.inCount = 0,
    this.outCount = 0,
  });

  final String name;
  final List<ScriptLine> body;

  /// Cells this body's frame needs for its own values.
  final int locals;

  /// Words the caller pushes before the call.
  final int inCount;

  /// Words the body leaves on the stack for the caller.
  final int outCount;
}

/// One frame the compile placed: where it starts, how many cells, and its stack peak.
class ScriptFrameReport {
  const ScriptFrameReport({
    required this.name,
    required this.base,
    required this.cells,
    required this.peakDepth,
    required this.callPeakDepth,
    required this.sharedWith,
  });

  final String name;

  /// First cell of the frame.
  final int base;

  /// Cells the frame reserves.
  final int cells;

  /// The static stack peak inside this body, from its entry depth, ignoring the bodies it calls.
  final int peakDepth;

  /// The static stack peak of this body along its calls, from its entry depth: the worst case
  /// this function sets when it runs (`Script.md:34-38`).
  final int callPeakDepth;

  /// The other frames that share these cells, in declaration order.
  final List<String> sharedWith;

  @override
  String toString() =>
      '$name: base $base, $cells cell(s), peak $peakDepth, call peak $callPeakDepth'
      '${sharedWith.isEmpty ? '' : ', shares with ${sharedWith.join(', ')}'}';
}

/// Everything the compile proved about a script, for the handoff and the editor's file view.
class ScriptCompileReport {
  const ScriptCompileReport({
    required this.instructionCount,
    required this.cellCount,
    required this.localCellCount,
    required this.dataWords,
    required this.stackDepth,
    required this.peakFunction,
    required this.peakInstruction,
    required this.frames,
    required this.passBudgetPeak,
  });

  final int instructionCount;

  /// The header's `CellCount` (`Script.md:238`).
  final int cellCount;

  /// The header's `LocalCellCount` (`Script.md:239`).
  final int localCellCount;

  /// The header's `DataCount` (`Script.md:248`).
  final int dataWords;

  /// The proven `StackDepth`, 1-32 (`Script.md:240`).
  final int stackDepth;

  /// The function whose body reaches [stackDepth].
  final String peakFunction;

  /// The instruction index in the loaded body where the peak is reached.
  final int peakInstruction;

  /// One entry per frame: main first, then the function bodies in file order.
  final List<ScriptFrameReport> frames;

  /// The most instructions one dispatch executes: the run from instruction 0 to the first word
  /// that ends the pass (`Yield`/`Halt`/a backward jump), which one `Yield` per back edge keeps
  /// bounded well under the 2,048-instruction budget (`Script.md:68-72`).
  final int passBudgetPeak;

  /// The three budgets, as percentages, for a handoff line.
  String get budgetLine =>
      'InstructionCount $instructionCount (${_pct(instructionCount, scriptDispatchBudget)} of '
      '$scriptDispatchBudget), CellCount $cellCount '
      '(${_pct(cellCount, scriptCellBudget)} of $scriptCellBudget), '
      'StackDepth $stackDepth (${_pct(stackDepth, scriptStackCells)} of $scriptStackCells)';

  static String _pct(int value, int budget) =>
      '${(value * 100 / budget).toStringAsFixed(1)}%';

  @override
  String toString() => 'ScriptCompileReport($budgetLine, data $dataWords, '
      'peak $peakFunction#$peakInstruction, frames ${frames.length})';
}

/// A compiled script: the proven source, the image it writes, what was proven, and the local
/// functions the body carries.
class ScriptCompiled {
  const ScriptCompiled({
    required this.source,
    required this.image,
    required this.report,
    required this.instructions,
    this.functions = const [],
  });

  final ScriptSource source;
  final Uint8List image;
  final ScriptCompileReport report;

  /// The body in instruction order, for a viewer or a test that reads the lowering back.
  final List<ScriptSourceInstruction> instructions;

  /// The local functions the compile laid out, in table order: each one's body entry, its name
  /// and the two counts. This is the metadata the description block carries, because the body
  /// no longer holds a function table (`Script.md:248`, `:291`).
  final List<ScriptCompiledFunction> functions;
}

/// One local function a compile laid out: where its body starts and what it takes and leaves.
class ScriptCompiledFunction {
  const ScriptCompiledFunction({
    required this.name,
    required this.entry,
    this.inCount = 0,
    this.outCount = 0,
  });

  final String name;

  /// Instruction index of the body's first instruction: what a `Call` carries.
  final int entry;

  /// Words the caller pushes before the call. For a text-compiled body that takes parameters this
  /// is one more than the parameter words: the callee's frame base is pushed first and is the
  /// `PullN` index (`Script.md:174`).
  final int inCount;

  /// Words the body leaves on the stack for the caller.
  final int outCount;

  @override
  String toString() => '$name: entry $entry, $inCount in, $outCount out';
}

/// Compiles [draft] to a v3 image, or throws [ScriptCompileRefused].
///
/// [bindings] resolves the draft's declared inputs and outputs to fields; a declared value with
/// no binding is refused. Omitted, it is [scriptDraftBindings] of the draft itself - the fields the
/// editor recorded on the declarations. [functions] declares the bodies a `Call` line may name;
/// each body is laid out after the main program and addressed by its first instruction, which is
/// what a `Call` carries, and its name and counts are written into the description block.
/// [fieldTypes] gives the declared `DataType` of the field each constant names, which is what a
/// read's result and a write's value are converted to; [fieldCells] its cell length when it is
/// more than the type's default.
ScriptCompiled compileScript(
  ScriptDraft draft, {
  List<ScriptCompileBinding>? bindings,
  List<ScriptCompileFunction> functions = const [],
  Map<int, DataType> fieldTypes = const {},
  Map<int, int> fieldCells = const {},
  bool optimize = true,
}) =>
    _Compiler(
      draft: draft,
      bindings: bindings ?? scriptDraftBindings(draft),
      functions: functions,
      fieldTypes: fieldTypes,
      fieldCells: fieldCells,
      optimize: optimize,
    ).run();

/// The bindings [draft]'s declarations carry: one read record per input bound to a field and one
/// write record per output bound to one (`Script.md` "Binding Refresh": a read binding copies the
/// field into the cells before the dispatch, a write binding copies them into the field after it).
///
/// A declaration with no field is absent here, so the compile refuses it by name
/// ([ScriptCompileFault.unresolvedBinding]) rather than writing a record it does not have.
List<ScriptCompileBinding> scriptDraftBindings(ScriptDraft draft) {
  ScriptCompileBinding binding(
    ScriptDraftValue value,
    ScriptBindingKind kind,
  ) {
    final field = value.binding!;
    return ScriptCompileBinding(
      name: value.name,
      target: field.target,
      kind: kind,
      type: field.type,
      size: field.size,
      readOnly: field.readOnly,
    );
  }

  return [
    for (final v in draft.inputs)
      if (v.binding != null) binding(v, ScriptBindingKind.read),
    for (final v in draft.outputs)
      if (v.binding != null) binding(v, ScriptBindingKind.write),
  ];
}

/// Cells a declared value occupies (`Script.md:16-31`).
int scriptCellsOf(DataType type, int sizeBytes) => switch (type) {
  DataType.name => 4,
  DataType.filename => 2,
  DataType.vector || DataType.matrix => (sizeBytes <= 0 ? 4 : sizeBytes) ~/ 4,
  DataType.text => (sizeBytes + 3) ~/ 4,
  _ => 1,
};

bool _isContainer(DataType type) =>
    type == DataType.vector || type == DataType.matrix;

// ---------------------------------------------------------------------------------------------
// Values, slots and expressions.
// ---------------------------------------------------------------------------------------------

/// The cell range of one declared value.
class _Slot {
  const _Slot(
    this.base,
    this.cells,
    this.type,
    this.name, {
    this.link,
    this.target,
  });

  final int base;
  final int cells;
  final DataType type;
  final String name;

  /// The link that addresses the field this slot mirrors, or null for a body
  /// cell. An input reads its field live; a body cell (and an output) is a
  /// plain cell.
  final int? link;

  /// The field's `BlockInfo` word behind [link], so an element read can make a
  /// link of its own at that element's byte offset.
  final int? target;
}

/// What an expression node yields: its scalar type and its cell count (more than one for a
/// container), which decides between a scalar instruction and a vector one.
class _Value {
  const _Value(this.type, this.cells);

  final DataType type;
  final int cells;

  bool get isContainer => _isContainer(type);
  bool get isNumber => type == DataType.number;
  bool get isInteger => type == DataType.integer || type == DataType.uint32;
}

abstract class _Expr {
  const _Expr();
}

class _SymExpr extends _Expr {
  const _SymExpr(this.symbol);
  final ScriptSymbol symbol;
}

class _LitExpr extends _Expr {
  const _LitExpr(this.value);
  final int value;
}

class _OpExpr extends _Expr {
  const _OpExpr(this.op, this.args);
  final int op;
  final List<_Expr> args;
}

// Operator values (`scriptPredefineMathOps`).
const int _opAdd = 0;
const int _opSub = 1;
const int _opMul = 2;
const int _opDiv = 3;
const int _opMod = 4;
const int _opPow = 5;
const int _opAnd = 6;
const int _opOr = 7;
const int _opXor = 8;
const int _opNot = 9;
const int _opEq = 12;
const int _opNe = 13;
const int _opLt = 14;
const int _opLe = 15;
const int _opGt = 16;
const int _opGe = 17;
const int _openParen = mathOpOpenParen;
const int _closeParen = mathOpCloseParen;

const Map<int, String> _binaryMnemonic = {
  _opAdd: 'Add',
  _opSub: 'Subtract',
  _opMul: 'Multiply',
  _opDiv: 'Divide',
  _opAnd: 'And',
  _opOr: 'Or',
  _opEq: 'Equal',
  _opNe: 'NotEqual',
  _opLt: 'Less',
  _opLe: 'LessOrEqual',
  _opGt: 'Greater',
  _opGe: 'GreaterOrEqual',
};

const Map<int, String> _vectorMnemonic = {
  _opAdd: 'AddV',
  _opSub: 'SubV',
  _opMul: 'MulV',
  _opDiv: 'DivV',
};

/// The operators whose chain is one n-ary instruction (`Script.md:181`).
const Set<int> _naryOps = {_opAdd, _opSub, _opMul, _opDiv, _opAnd, _opOr};

/// The operators the instruction table states in Q16.16, so their cells are converted to
/// `Number` before the word reads them (`Script.md:121-123`).
const Set<int> _fixedPointOps = {_opMul, _opDiv, _opPow};

const Set<int> _comparisons = {
  _opEq,
  _opNe,
  _opLt,
  _opLe,
  _opGt,
  _opGe,
};

// ---------------------------------------------------------------------------------------------
// The compiler.
// ---------------------------------------------------------------------------------------------

class _Compiler {
  _Compiler({
    required this.draft,
    required this.bindings,
    required this.functions,
    required this.fieldTypes,
    required this.fieldCells,
    this.program,
    this.optimize = true,
  });

  final ScriptDraft draft;
  final List<ScriptCompileBinding> bindings;
  final List<ScriptCompileFunction> functions;
  final Map<int, DataType> fieldTypes;
  final Map<int, int> fieldCells;

  /// The language front end a text compile lowers, or null for the editor's line model.
  final _ProgramFrontEnd? program;

  /// Whether the emitted stream is optimised (`script_optimizer.dart`). A test that measures a
  /// pass compiles with it off and on from the same source; nothing else does.
  final bool optimize;

  /// The header's properties word, from the text compile or the editor's draft.
  int get _properties => program != null ? program!.properties : draft.properties;

  final List<_Slot> _inputs = [];
  final List<_Slot> _outputs = [];
  final List<_Slot> _variables = [];
  int _nextCell = 0;

  /// The link descriptions the image carries, in table order.
  final List<ScriptSourceBinding> _links = [];

  /// The text compile's link table once the links no access names were dropped, or null when
  /// nothing was dropped.
  List<ScriptSourceBinding>? _linksAfterPrune;
  final Map<String, int> _linkOf = {};

  /// The link each field constant names, by constant index.
  final Map<int, int> _fieldLinks = {};

  /// The data section: the draft's constants first, in declaration order, then pooled literals.
  final List<int> _data = [];
  final List<int> _constantBase = [];

  /// The emitted body, with unresolved labels.
  final List<_Emitted> _code = [];

  /// The field length of each instruction the proof reads, in stream order: the emitted bodies'
  /// own lengths, or the optimised stream's (an optimisation carries them through a rewrite).
  List<int> _streamFieldCells = const [];

  /// The emitted index each source line starts at, for a `Jump` naming a line.
  ///
  /// A line index means a line in one body, so the table is rebuilt per body: a `Jump` in main
  /// must never resolve to an instruction of a function body that happens to have the same line
  /// index (and vice versa), or a back edge could be read into another body.
  Map<int, _Label> _lineLabels = {};

  /// The body [_lineLabels] currently describes: `null` for main, else the function index.
  int? _lineLabelsBody;
  bool _lineLabelsSet = false;

  /// The blocks open at the current line, innermost last.
  final List<_OpenBlock> _openBlocks = [];

  late final List<int> _laidOut;
  late final Map<int, int> _recordOf;
  late final Map<int, int> _bodyStart;

  /// Each body's entry instruction -> the function it belongs to, the inverse of [_bodyStart].
  /// A `Call`'s parameter is the entry index, so this is how the proof finds the callee. The
  /// optimisation rebuilds it once the stream has moved.
  late Map<int, int> _functionAtEntry;
  late final Map<int, int> _frameBase;
  late final Map<int, List<String>> _frameShares;
  int _mainEnd = 0;

  ScriptCompiled run() {
    final int mainCells;
    final Map<int, List<int>> edges;
    if (program != null) {
      mainCells = _allocateProgramCells(this, program!);
      edges = program!.edges;
    } else {
      _allocate(draft.inputs, _inputs, 'Input');
      _allocate(draft.outputs, _outputs, 'Output');
      _allocate(draft.variables, _variables, 'Variable');
      mainCells = _nextCell;
      _layoutConstants();
      _checkBindings();
      _planLinks();
      edges = _callGraph();
    }
    _checkRecursion(edges);
    _checkCallDepth(edges);
    _layoutFunctions(edges, mainCells);

    if (program != null) {
      _emitProgramMain(this, program!);
    } else {
      _emitLines(draft.lines, null);
    }
    if (_code.isEmpty || _code.last.mnemonic != 'Halt') _emit('Halt');
    _mainEnd = _code.length;

    _bodyStart[0] = 0;
    for (var i = 0; i < _laidOut.length; i++) {
      final f = _laidOut[i];
      _bodyStart[f] = _code.length;
      if (program != null) {
        final body = program!.bodies[f];
        if (body == null) {
          throw StateError('the text compile has no body for function $f');
        }
        _emitProgramFunction(this, f);
      } else {
        _emitLines(functions[f].body, f);
        _emit('Return', endOfBody: true);
      }
    }
    _functionAtEntry = {for (final f in _laidOut) _bodyStart[f]!: f};

    // The optimisation runs on the resolved stream, where a label is already an instruction
    // index: a pass deletes and rewrites whole instructions, and every branch target, `Call`
    // target and body entry is a barrier it never removes, so the map below is all it takes to
    // put the stream back together. A `Call`'s parameter is a body entry, so it maps the same way
    // a branch does.
    final bodyStartBefore = Map<int, int>.of(_bodyStart);
    final mainEndBefore = _mainEnd;
    var instructions = _resolve();
    _streamFieldCells = [for (final e in _code) e.fieldCells];
    if (optimize) {
      final opt = optimizeScriptStream(
        instructions,
        fieldCells: _streamFieldCells,
        data: _data,
        targets: _streamTargets(),
        bodies: _streamBodies(bodyStartBefore),
      );
      instructions = _retarget(opt, instructions.length);
      _streamFieldCells = opt.fieldCells;
      _mainEnd = opt.map(mainEndBefore);
      _bodyStart[0] = 0;
      for (final f in _laidOut) {
        _bodyStart[f] = opt.map(bodyStartBefore[f]!);
      }
      _functionAtEntry = {for (final f in _laidOut) _bodyStart[f]!: f};
    }

    final compiledFunctions = [
      for (final f in _laidOut)
        ScriptCompiledFunction(
          name: functions[f].name,
          entry: _bodyStart[f]!,
          inCount: _entryWords(f),
          outCount: functions[f].outCount,
        ),
    ];

    final proof = _prove(instructions, _mainEnd);
    if (proof.depth > scriptStackCells) {
      throw ScriptCompileRefused(
        ScriptCompileFault.overStackDepth,
        proof.depth,
        'function "${proof.function}" reaches stack depth ${proof.depth} at instruction '
        '${proof.instruction}; SCRIPT_STACK_CELLS is $scriptStackCells',
      );
    }
    if (_nextCell > scriptCellBudget) {
      throw ScriptCompileRefused(
        ScriptCompileFault.overCellBudget,
        _nextCell,
        'the cell space needs $_nextCell cells; SCR_CELL_BUDGET is $scriptCellBudget',
      );
    }
    if (instructions.length > 0xFFFF) {
      throw ScriptCompileRefused(
        ScriptCompileFault.malformedSource,
        instructions.length,
        'the body is ${instructions.length} instructions; the format states at most 65,535',
      );
    }

    final isLibrary = _properties & 0x04 != 0;
    // A script carries no entry table (`Script.md:238`): what a `Call` names is an
    // instruction index, patched from the layout above, and the local functions' names and
    // counts travel in the description block, which is what the editor and the readable view
    // read now that the body holds none of it. A library's own functions ARE its entry table.
    //
    // Every alias the script names contributes one alias record for the same reason: a field
    // access names a `BlockInfo`, and nothing else in the image says what the script called that
    // field, so a view would have to fall back to `block6.f2`. One entry per alias, both
    // directions together.
    instructions = _pruneUnusedLinks(instructions);
    final aliases = _usedAliases(_sourceAliases(), instructions);
    final entries = <ScriptDescriptionEntry>[
      ...aliases,
      // A declared input's default is the image's input-default block, and it is not bound to an
      // access: a declaration that the body never reads still states the value its field starts
      // at, so these entries are not pruned with the alias records.
      if (program != null) ...program!.declaredDefaults,
      for (final f in compiledFunctions)
        ScriptDescriptionEntry.localFunction(
          entry: f.entry,
          name: f.name,
          inCount: f.inCount,
          outCount: f.outCount,
        ),
    ];
    final source = ScriptSource(
      cellCount: _nextCell,
      localCellCount: _nextCell,
      stackDepth: proof.depth < 1 ? 1 : proof.depth,
      instructions: instructions,
      constants: _data,
      entryTable: isLibrary
          ? [
              for (final f in compiledFunctions)
                ScriptSourceEntry(
                  entry: f.entry,
                  inCount: f.inCount,
                  outCount: f.outCount,
                ),
            ]
          : const [],
      bindings: _sourceBindings(),
      loadOnBoot: _properties & 0x01 != 0,
      runOnLoad: _properties & 0x02 != 0,
      functionLibrary: isLibrary,
      slot: (_properties >> 8) & 0xFF,
      description: entries.isEmpty
          ? null
          : ScriptSourceDescription.entries(entries),
    );
    final image = ScriptEmitter.emit(source);
    return ScriptCompiled(
      source: source,
      image: image,
      instructions: instructions,
      functions: List.unmodifiable(compiledFunctions),
      report: ScriptCompileReport(
        instructionCount: instructions.length,
        cellCount: _nextCell,
        localCellCount: _nextCell,
        dataWords: _data.length,
        stackDepth: proof.depth < 1 ? 1 : proof.depth,
        peakFunction: proof.function,
        peakInstruction: proof.instruction,
        passBudgetPeak: _passPeak(instructions),
        frames: [
          ScriptFrameReport(
            name: 'main',
            base: 0,
            cells: mainCells,
            peakDepth: proof.perBody[0] ?? 0,
            callPeakDepth: proof.callDepth[0] ?? 0,
            sharedWith: const [],
          ),
          for (final f in _laidOut)
            ScriptFrameReport(
              name: functions[f].name,
              base: _frameBase[f]!,
              cells: functions[f].locals,
              peakDepth: proof.perBody[_recordOf[f]! + 1] ?? 0,
              callPeakDepth: proof.callDepth[_recordOf[f]! + 1] ?? 0,
              sharedWith: List.unmodifiable(_frameShares[f] ?? const []),
            ),
        ],
      ),
    );
  }

  // -- cells -----------------------------------------------------------------------------------

  void _allocate(
    List<ScriptDraftValue> values,
    List<_Slot> into,
    String prefix,
  ) {
    for (var i = 0; i < values.length; i++) {
      final v = values[i];
      final cells = scriptCellsOf(v.type, v.size);
      if (cells <= 0) {
        throw ScriptCompileRefused(
          ScriptCompileFault.malformedSource,
          i,
          '$prefix "${v.name}" has no cells ($cells)',
        );
      }
      into.add(_Slot(_nextCell, cells, v.type, v.name));
      _nextCell += cells;
      if (_nextCell > scriptCellBudget) {
        throw ScriptCompileRefused(
          ScriptCompileFault.overCellBudget,
          _nextCell,
          '$prefix "${v.name}" takes $cells cell(s); the cell space would be '
          '$_nextCell cells, above SCR_CELL_BUDGET $scriptCellBudget',
        );
      }
    }
  }

  void _layoutConstants() {
    for (var i = 0; i < draft.constants.length; i++) {
      final c = draft.constants[i];
      if (c.type == DataType.blockInfo) {
        // A field constant is an address, not a data word: `_planLinks` turns it
        // into a link, and the data section holds only literal constants.
        _constantBase.add(-1);
        continue;
      }
      final cells = scriptCellsOf(c.type, c.size);
      _constantBase.add(_data.length);
      for (var cell = 0; cell < cells; cell++) {
        _data.add(_wordOf(c, cell));
      }
    }
  }

  /// One data word of a constant: its value bytes, little endian, cell [cell] of the literal.
  int _wordOf(ScriptDraftValue c, int cell) {
    final at = cell * 4;
    var word = 0;
    for (var b = 0; b < 4; b++) {
      final index = at + b;
      if (index < c.value.length) word |= c.value[index] << (8 * b);
    }
    return word;
  }

  void _checkBindings() {
    for (var i = 0; i < draft.inputs.length; i++) {
      _requireBinding(draft.inputs[i], i, ScriptBindingKind.read, _inputs[i]);
    }
    for (var i = 0; i < draft.outputs.length; i++) {
      _requireBinding(draft.outputs[i], i, ScriptBindingKind.write, _outputs[i]);
    }
  }

  void _requireBinding(
    ScriptDraftValue value,
    int index,
    ScriptBindingKind kind,
    _Slot slot,
  ) {
    final matches = bindings.where(
      (b) => b.name == value.name && b.kind == kind,
    );
    if (matches.isEmpty) {
      throw ScriptCompileRefused(
        ScriptCompileFault.unresolvedBinding,
        index,
        'the ${kind == ScriptBindingKind.read ? 'input' : 'output'} "${value.name}" has no '
        '${kind == ScriptBindingKind.read ? 'read' : 'write'} binding record, so its field '
        'would never reach cell ${slot.base}',
      );
    }
    for (final b in matches) {
      _checkBindingMetadata(value, index, kind, slot, b);
    }
  }

  /// The link descriptions the image carries, in table order: a bound input's
  /// field, a bound output's field and every field constant's field, each
  /// stated once.
  ///
  /// A link is an address (`Block u16 | Field u16 | Offset u16 | Length u16`),
  /// so an input reads its field live and an output writes it live: nothing is
  /// copied before or after a dispatch, and no link reserves a cell.
  void _planLinks() {
    for (var i = 0; i < draft.inputs.length; i++) {
      final value = draft.inputs[i];
      final binding = _bindingNamed(value.name, ScriptBindingKind.read);
      if (binding == null) continue; // _checkBindings refused it by name
      final slot = _inputs[i];
      _inputs[i] = _Slot(
        slot.base,
        slot.cells,
        slot.type,
        slot.name,
        link: _link(binding.target, 0, binding.size ?? value.size),
        target: binding.target,
      );
    }
    for (var i = 0; i < draft.outputs.length; i++) {
      final value = draft.outputs[i];
      final binding = _bindingNamed(value.name, ScriptBindingKind.write);
      if (binding == null) continue;
      final slot = _outputs[i];
      _outputs[i] = _Slot(
        slot.base,
        slot.cells,
        slot.type,
        slot.name,
        link: _link(binding.target, 0, binding.size ?? value.size),
        // No `target`: an output's cells are the body's own and a read of the
        // name reads them; only the write-back at the end of the line touches
        // the field.
      );
    }
    for (var i = 0; i < draft.constants.length; i++) {
      final c = draft.constants[i];
      if (c.type != DataType.blockInfo) continue;
      // A field reference's value is its `BlockInfo`, the four bytes at offset 0.
      // A declaration that carries no value yet (the create path lets a field be
      // chosen afterwards) states 0, the address the device then refuses if no
      // such block is registered.
      var target = 0;
      for (var b = 0; b < 4 && b < c.value.length; b++) {
        target |= c.value[b] << (8 * b);
      }
      final cells = _fieldCells(i);
      _fieldLinks[i] = _link(target, 0, cells * 4);
    }
  }

  ScriptCompileBinding? _bindingNamed(String name, ScriptBindingKind kind) {
    for (final b in bindings) {
      if (b.name == name && b.kind == kind) return b;
    }
    return null;
  }

  /// The link for [target]'s byte range [offset, offset + length), created on
  /// first use: the access operand names an index into this table.
  int _link(int target, int offset, int length) {
    final key = '$target:$offset:$length';
    final existing = _linkOf[key];
    if (existing != null) return existing;
    final index = _links.length;
    _links.add(
      ScriptSourceBinding(target: target, offset: offset, length: length),
    );
    _linkOf[key] = index;
    return index;
  }

  /// The parameter word of an access: the link index in bits 15-8 and the cell
  /// count in bits 7-0 (`Script.md` "Instruction Set", settled 2026-12-05).
  int _access(int link, int cells) => ((link & 0xFF) << 8) | (cells & 0xFF);

  /// The record's declared type and size are the compile-time view the device compares with the
  /// field's own metadata at load (`Script.md:317`), so a declaration that disagrees with the field
  /// is refused here, by name, instead of being uploaded to be refused as
  /// `SCRIPT_REFUSE_BINDING_TYPE`.
  void _checkBindingMetadata(
    ScriptDraftValue value,
    int index,
    ScriptBindingKind kind,
    _Slot slot,
    ScriptCompileBinding binding,
  ) {
    if (binding.type == null && binding.size == null) return; // declaration-only binding
    final fieldType = DataType.fromValue(binding.type ?? value.type.value);
    final fieldBytes = binding.size ?? value.size;
    if (fieldType != value.type || fieldBytes != value.size) {
      throw ScriptCompileRefused(
        ScriptCompileFault.bindingType,
        index,
        'the ${kind == ScriptBindingKind.read ? 'input' : 'output'} "${value.name}" declares '
        '${dataTypeWord(value.type)}, ${value.size} B in ${slot.cells} cell(s), but the field '
        'it binds is ${dataTypeWord(fieldType)}, $fieldBytes B in '
        '${scriptCellsOf(fieldType, fieldBytes)} cell(s)',
      );
    }
    if (kind == ScriptBindingKind.write && binding.readOnly) {
      throw ScriptCompileRefused(
        ScriptCompileFault.readOnlyBinding,
        index,
        'the output "${value.name}" writes the field its binding names, and that field is '
        'read-only: the write cannot succeed',
      );
    }
  }

  /// The alias records the description block carries: one per field the script's declarations bind.
  ///
  /// `Script Language.md:92`: an alias is a name linked to a field, and nothing in the body says
  /// what the script called that field. The draft records the field's own name on each bound input
  /// and output, so the record carries the name as stored; the block's name is not in the draft at
  /// all, and it is decoration - the `BlockInfo` is the id (`script_description.dart:30`).
  /// Drops the links no access names, and renumbers the ones that remain.
  ///
  /// A text compile plans one link per alias it declares; an alias the body never reads or writes
  /// leaves a binding record describing a field the script does not touch. The record is an address
  /// entry, so an unused one is dead - but the link INDEX is what an access parameter carries in its
  /// high byte, so the surviving links are renumbered and every access is rewritten with them.
  /// Only the text compile is compacted: the line model's input/output bindings are copies the
  /// device performs before and after a dispatch, which no access instruction names.
  List<ScriptSourceInstruction> _pruneUnusedLinks(
    List<ScriptSourceInstruction> instructions,
  ) {
    if (program == null) return instructions;
    final links = program!.bindings;
    final used = <int>{};
    for (final instruction in instructions) {
      if (instruction.info?.parameterKind != ScriptParameterKind.access) continue;
      used.add((instruction.parameter >> 8) & 0xFF);
    }
    if (used.length == links.length) return instructions;
    final order = [
      for (var i = 0; i < links.length; i++)
        if (used.contains(i)) i,
    ];
    final moved = <int, int>{for (var n = 0; n < order.length; n++) order[n]: n};
    _linksAfterPrune = [for (final i in order) links[i]];
    return [
      for (final instruction in instructions)
        if (instruction.info?.parameterKind == ScriptParameterKind.access &&
            moved.containsKey((instruction.parameter >> 8) & 0xFF))
          ScriptSourceInstruction(
            instruction.opcode,
            (moved[(instruction.parameter >> 8) & 0xFF]! << 8) | (instruction.parameter & 0xFF),
          )
        else
          instruction,
    ];
  }

  /// The alias records a body actually needs: one per field an access reaches.
  ///
  /// A description entry is what lets a view name the field a link addresses, so an alias the
  /// body never touches has nothing to describe - and no entry means no name invented for a link
  /// that is not there. The link index comes from the access parameter (link in the high byte,
  /// cell count in the low byte) and the field's `BlockInfo` from the binding record the link
  /// index names, which is the same pair the emitter writes.
  List<ScriptDescriptionEntry> _usedAliases(
    List<ScriptDescriptionEntry> aliases,
    List<ScriptSourceInstruction> instructions,
  ) {
    // The line model is left alone: its input/output bindings are copies the device performs
    // around a dispatch, so a bound field is live even when no access instruction names it.
    if (program == null || aliases.isEmpty) return aliases;
    final links = _sourceBindings();
    final used = <int>{};
    for (final instruction in instructions) {
      if (instruction.info?.parameterKind != ScriptParameterKind.access) continue;
      final link = (instruction.parameter >> 8) & 0xFF;
      if (link < links.length) used.add(links[link].target);
    }
    return [
      for (final alias in aliases)
        if (used.contains(alias.index)) alias,
    ];
  }

  List<ScriptDescriptionEntry> _sourceAliases() {
    if (program != null) return program!.aliases;
    final out = <ScriptDescriptionEntry>[];
    final named = <int>{};
    for (final b in bindings) {
      final values = b.kind == ScriptBindingKind.read
          ? draft.inputs
          : draft.outputs;
      final index = values.indexWhere((v) => v.name == b.name);
      if (index < 0) continue; // a binding for an undeclared value resolves to nothing
      if (!named.add(b.target)) continue; // one record per field, both directions together
      final slot = b.kind == ScriptBindingKind.read ? _inputs[index] : _outputs[index];
      final field = values[index].binding;
      out.add(
        ScriptDescriptionEntry.alias(
          blockInfo: b.target,
          count: slot.cells,
          name: b.name,
          fieldName: field == null ? '' : foldScriptName(field.name),
        ),
      );
    }
    return out;
  }

  List<ScriptSourceBinding> _sourceBindings() {
    if (program != null) return _linksAfterPrune ?? program!.bindings;
    // The link table is built while the layout is planned (`_planLinks`), so its
    // order is the order the access operands were handed out in.
    return _links;
  }

  // -- call graph --------------------------------------------------------------------------------

  Map<int, List<int>> _callGraph() {
    final edges = <int, List<int>>{
      for (var i = 0; i < functions.length; i++) i: <int>[],
      -1: <int>[],
    };
    void scan(List<ScriptLine> lines, int from, List<int> into) {
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        if (!line.isCall) continue;
        final target = line.functionTarget;
        if (target == null || target < 0 || target >= functions.length) {
          throw ScriptCompileRefused(
            ScriptCompileFault.unresolvedCall,
            target ?? -1,
            'a Call on line $i names function ${target ?? 'none'}, but only '
            '${functions.length} are declared',
          );
        }
        into.add(target);
      }
    }

    scan(draft.lines, -1, edges[-1]!);
    for (var i = 0; i < functions.length; i++) {
      scan(functions[i].body, i, edges[i]!);
    }
    return edges;
  }

  void _checkRecursion(Map<int, List<int>> edges) {
    final color = List<int>.filled(functions.length, 0);
    final path = <int>[];
    void visit(int node) {
      if (color[node] == 2) return;
      if (color[node] == 1) {
        final cycle = [...path.sublist(path.indexOf(node)), node];
        throw ScriptCompileRefused(
          ScriptCompileFault.recursion,
          node,
          'the call graph recurses (${cycle.map((i) => functions[i].name).join(' -> ')}); '
          'a frame is never live twice, so recursion is refused',
        );
      }
      color[node] = 1;
      path.add(node);
      for (final next in edges[node]!) {
        visit(next);
      }
      path.removeLast();
      color[node] = 2;
    }

    for (var i = 0; i < functions.length; i++) {
      visit(i);
    }
  }

  void _checkCallDepth(Map<int, List<int>> edges) {
    final memo = <int, int>{};
    int longest(int node) {
      if (memo.containsKey(node)) return memo[node]!;
      memo[node] = 0;
      var best = 0;
      for (final next in edges[node]!) {
        final d = 1 + longest(next);
        if (d > best) best = d;
      }
      memo[node] = best;
      return best;
    }

    var deepest = 0;
    for (final root in edges[-1]!) {
      final frames = 1 + longest(root);
      if (frames > deepest) deepest = frames;
    }
    if (deepest > scriptCallDepthCap) {
      throw ScriptCompileRefused(
        ScriptCompileFault.unresolvedCall,
        deepest,
        'the call graph nests $deepest frames; the call stack holds $scriptCallDepthCap',
      );
    }
  }

  /// Lays the function frames out: two frames share cells only when neither function can reach
  /// the other (`Script.md:32`).
  void _layoutFunctions(Map<int, List<int>> edges, int mainCells) {
    final reachable = <int>{};
    void mark(int node) {
      if (!reachable.add(node)) return;
      for (final next in edges[node]!) {
        mark(next);
      }
    }

    for (final root in edges[-1]!) {
      mark(root);
    }
    _laidOut = [
      for (var i = 0; i < functions.length; i++)
        if (reachable.contains(i)) i,
    ];

    final reaches = <int, Set<int>>{};
    for (final f in _laidOut) {
      final seen = <int>{};
      void walk(int node) {
        for (final next in edges[node]!) {
          if (seen.add(next)) walk(next);
        }
      }

      walk(f);
      reaches[f] = seen;
    }

    bool comparable(int a, int b) =>
        (reaches[a]?.contains(b) ?? false) || (reaches[b]?.contains(a) ?? false);

    final groups = <List<int>>[];
    for (final f in _laidOut) {
      List<int>? home;
      for (final g in groups) {
        if (g.every((other) => !comparable(f, other))) {
          home = g;
          break;
        }
      }
      if (home == null) groups.add(home = <int>[]);
      home.add(f);
    }

    _frameBase = {};
    _frameShares = {};
    var base = mainCells;
    for (final g in groups) {
      var size = 0;
      for (final f in g) {
        if (functions[f].locals > size) size = functions[f].locals;
      }
      final groupBase = base;
      for (final f in g) {
        _frameBase[f] = base;
        _frameShares[f] = [
          for (final other in g)
            if (other != f) functions[other].name,
        ];
      }
      base += size;
      if (base > scriptCellBudget) {
        final largest = g.reduce(
          (a, b) => functions[a].locals >= functions[b].locals ? a : b,
        );
        throw ScriptCompileRefused(
          ScriptCompileFault.overCellBudget,
          base,
          'the frame of "${functions[largest].name}" starts at cell $groupBase and is '
          '${functions[largest].locals} cell(s); the cell space would be $base cells, '
          'above SCR_CELL_BUDGET $scriptCellBudget',
        );
      }
    }
    _nextCell = base;
    _recordOf = {for (var i = 0; i < _laidOut.length; i++) _laidOut[i]: i};
    _bodyStart = {};
  }

  // -- emission --------------------------------------------------------------------------------

  int _currentLineCount = 0;

  void _emitLines(List<ScriptLine> lines, int? function) {
    _currentLineCount = lines.length;
    if (!_lineLabelsSet || _lineLabelsBody != function) {
      _lineLabels = {};
      _lineLabelsBody = function;
      _lineLabelsSet = true;
    }
    final blocks = _matchBlocks(lines);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final def = line.def;
      if (def == null) {
        _malformed(i, 'unknown instruction');
      }
      _lineLabel(i).at = _code.length;
      if (def.category != catFlow) {
        _emitLine(line, i);
        _flushLineOutputs(line);
        continue;
      }
      switch (def.op) {
        case 0: // If
          final end = blocks[i];
          if (end == null) _malformed(i, 'If has no End block');
          _emitCondition(line.operands, i);
          final skip = _label();
          _emit('If', label: skip);
          _openBlocks.add(_OpenBlock.ifBlock(skip));
        case 1: // While
          final end = blocks[i];
          if (end == null) _malformed(i, 'While has no End block');
          final header = _label()..at = _code.length;
          _emitCondition(line.operands, i);
          final skip = _label();
          _emit('While', label: skip);
          _openBlocks.add(_OpenBlock.whileBlock(skip, header));
        case 2: // End block
          if (_openBlocks.isEmpty) _malformed(i, 'End block has no If/While');
          final open = _openBlocks.removeLast();
          if (open.header != null) {
            // A While's back edge: one Yield, then the Jump to the condition code (`:213`).
            _emitBackEdgeYield();
            _emit('Jump', label: open.header);
          }
          open.skip.at = _code.length;
        case 3: // Jump
          _emitJump(line, i);
        case 4: // Call
          _emitCall(line, i);
          _flushLineOutputs(line);
        case 5: // Return
          if (function == null) _malformed(i, 'Return outside a function body');
          _emit('Return', endOfBody: true);
        case 6:
          _emit('Halt');
        default:
          _malformed(i, 'unknown Flow instruction');
      }
    }
  }

  Map<int, int> _matchBlocks(List<ScriptLine> lines) {
    final ends = <int, int>{};
    final stack = <int>[];
    for (var i = 0; i < lines.length; i++) {
      final def = lines[i].def;
      if (def == null || def.category != catFlow) continue;
      if (def.op == 0 || def.op == 1) stack.add(i);
      if (def.op == 2) {
        if (stack.isEmpty) _malformed(i, 'End block has no If/While');
        ends[stack.removeLast()] = i;
      }
    }
    if (stack.isNotEmpty) {
      final opener = stack.last;
      final op = lines[opener].def!.op;
      if (op == 1) {
        // A loop the front end cannot close: no `End block`, so no back edge to yield at.
        throw ScriptCompileRefused(
          ScriptCompileFault.loopWithoutBackEdge,
          opener,
          'the While at line $opener is never closed by an End block, so its back edge cannot '
          'be identified and no Yield can be placed for it',
        );
      }
      _malformed(opener, 'block is never closed');
    }
    return ends;
  }

  /// A condition's code: the expression's cells, left on the stack for `If`/`While` to pop
  /// (`Script.md:187` - the condition code runs again and pushes a condition of its own).
  void _emitCondition(List<ScriptSymbol> tokens, int at) {
    if (tokens.isEmpty) _malformed(at, 'a branch needs a condition');
    _emitExpr(_parseExpression(tokens, at), at);
  }

  void _emitLine(ScriptLine line, int at) {
    final def = line.def!;
    if (def.category == catMath && def.op == 0) {
      _emitSet(line, at);
      return;
    }
    switch ((def.category, def.op)) {
      case (catMath, 5): // Modulo
        _emitScalarOp(line, at, 'Modulo', 2);
      case (catMath, 6): // Minimum
        _emitFoldOrScalar(line, at, 'Minimum', _opMin);
      case (catMath, 7): // Maximum
        _emitFoldOrScalar(line, at, 'Maximum', _opMax);
      case (catMath, 9): // Absolute
        _emitScalarOp(line, at, 'Absolute', 1);
      case (catMath, 10): // Limit
        _emitScalarOp(line, at, 'Limit', 3);
      case (catMath, 11): // Transform
        _emitScalarOp(line, at, 'Transform', 6);
      case (catLogic, 12): // Select
        _emitScalarOp(line, at, 'Select', 3);
      case (catTime, 0): // Delay: the span is the parameter word, not a stack operand
        if (line.operands.length != 1) _malformed(at, 'Delay takes one span');
        final span = line.operands.first;
        if (span.type != symPredefine ||
            (span.subtype != preIndex && span.subtype != preNumber)) {
          _malformed(at, 'Delay needs a literal span');
        }
        _emit('Delay', literalParameter: span.value & 0xFFFF);
      case (catTime, 2): // Get time
        _emit('GetTime');
        _storeTo(line.destinations, at, from: const _Value(DataType.integer, 1));
      case (catService, 0): // Log
        _emitLiteralOperand(line, at);
        _emit('Log');
      case (catService, 1): // Register read
        _emitFieldRead(line, at);
      case (catService, 2): // Register write
        _emitFieldWrite(line, at);
      case (catService, 4):
        _emit('Nop');
      case (catService, 9):
      case (catService, 10):
      case (catService, 11):
      case (catService, 12):
        const verbs = {
          9: 'Start',
          10: 'Stop',
          11: 'Pause',
          12: 'Resume',
        };
        _emitValueOrCell(line, at);
        _emit(verbs[def.op]!);
        _emit('Drop');
      case (catService, 13): // Error
        _emitLiteralOperand(line, at);
        _emit('Error');
      case (catService, 14):
        _emit('ReportInfo');
      default:
        _malformed(at, 'instruction "${def.label}" has no lowering in this format');
    }
  }

  void _emitValueOrCell(ScriptLine line, int at) {
    if (line.operands.isEmpty) {
      _pushLiteral(0); // the script's own slot
      return;
    }
    _emitValue(line.operands.first, at);
  }

  static const int _opMin = 24;
  static const int _opMax = 25;

  void _emitSet(ScriptLine line, int at) {
    if (line.destinations.length != 1) _malformed(at, 'Set needs one destination');
    if (line.operands.isEmpty) _malformed(at, 'Set has no value');
    final slot = _slotOf(line.destinations.single, at);
    final expr = _parseExpression(line.operands, at);
    final value = _typeOf(expr, at);
    if (value.isContainer) {
      _emitContainerSet(expr, slot, at);
      return;
    }
    if (_containsContainer(expr, at)) {
      _malformed(at, 'a container may only be the whole right-hand side of a Set');
    }
    _emitExpr(expr, at);
    _coerce(value.type, slot.type, at);
    _store(slot);
  }

  bool _containsContainer(_Expr expr, int at) {
    if (expr is _SymExpr) return _typeOf(expr, at).isContainer;
    if (expr is _LitExpr) return false;
    return (expr as _OpExpr).args.any((a) => _containsContainer(a, at));
  }

  /// A container-valued `Set`: a copy is one `Copy` of the cell range, element-wise arithmetic is
  /// one vector instruction, and element-wise logic is one scalar `And`/`Or` per element
  /// (`Script.md:185`, `:216-217`).
  ///
  /// One instruction carries one element count, and its operands are read element by element from
  /// consecutive cells (`Script.md:185`), so every container operand must carry the same declared
  /// length and the destination must hold exactly that many cells. An operand of another length
  /// would read its neighbour's cells, so it is refused instead of padded or truncated.
  void _emitContainerSet(_Expr expr, _Slot dest, int at) {
    if (expr is _SymExpr) {
      if (dest.cells > 0xFFFF) _malformed(at, 'a copy above 65,535 cells');
      // `Copy` pops the source INDEX under the destination index (`Script.md:175`): the address
      // is a literal, not the cell's value (`Push` at `:171` would push that value).
      _pushLiteral(_slotForSymbol(expr.symbol, at).base);
      _pushLiteral(dest.base);
      _emit('Copy', literalParameter: dest.cells);
      return;
    }
    final node = expr as _OpExpr;
    final op = _binaryMnemonic[node.op] ?? 'operator ${node.op}';
    if (_vectorMnemonic[node.op] == null && node.op != _opAnd && node.op != _opOr) {
      _malformed(at, 'the operator $op has no container lowering');
    }
    final types = [for (final a in node.args) _typeOf(a, at)];
    var cells = 0;
    String? lengthFrom;
    for (var i = 0; i < node.args.length; i++) {
      if (!types[i].isContainer) continue;
      final name = _operandName(node.args[i], at);
      _requireDeclaredLength(node.args[i], types[i], at, op, name);
      if (lengthFrom == null) {
        cells = types[i].cells;
        lengthFrom = name;
        continue;
      }
      if (types[i].cells != cells) {
        _malformed(
          at,
          '$op: $name carries ${types[i].cells} element(s) and $lengthFrom carries $cells; '
          'one vector operation takes one element count',
        );
      }
    }
    if (lengthFrom == null || cells < 1) {
      _malformed(at, '$op has no element count to lower');
    }
    if (dest.cells != cells) {
      _malformed(
        at,
        '$op produces $cells element(s) and "${dest.name}" holds ${dest.cells}; a vector '
        'result fills its destination exactly',
      );
    }
    if (cells > scriptStackCells ~/ 2) {
      throw ScriptCompileRefused(
        ScriptCompileFault.overStackDepth,
        cells,
        'a $cells-element vector operation needs ${2 * cells} stack cells for its operands; '
        'SCRIPT_STACK_CELLS is $scriptStackCells',
      );
    }
    final mnemonic = _vectorMnemonic[node.op];
    if (mnemonic != null) {
      // `AddV`..`DivV` are Q16.16 on every element (`Script.md:125-128`), so a scalar broadcast
      // is a Number before it is pushed (`Docs/Data Formats.md:12`: a `Vector` holds `Number`s).
      for (var arg = 0; arg < node.args.length; arg++) {
        for (var element = 0; element < cells; element++) {
          _emitElement(node.args[arg], element, at, as: DataType.number);
        }
      }
      _emit(mnemonic, literalParameter: cells);
      for (var cell = dest.cells - 1; cell >= 0; cell--) {
        _emit('Store', literalParameter: dest.base + cell);
      }
      return;
    }
    // `And`/`Or` read 0 or 1 cells (`Script.md:132-133`); there is no vector logical operation
    // (`Script.md:185`), so each element is one scalar word over coerced Bool cells.
    final logic = node.op == _opAnd ? 'And' : 'Or';
    for (var element = 0; element < cells; element++) {
      for (var arg = 0; arg < node.args.length; arg++) {
        _emitElement(node.args[arg], element, at, as: DataType.bool_);
      }
      _emit(logic, literalParameter: node.args.length);
      _emit('Store', literalParameter: dest.base + element);
    }
  }

  /// A container operand the lowering has to count: its declaration must state how many elements
  /// it carries, because `scriptCellsOf` falls back to four cells for a size-less `Vector`.
  void _requireDeclaredLength(
    _Expr expr,
    _Value value,
    int at,
    String op,
    String name,
  ) {
    if (value.cells < 1) {
      _malformed(at, '$op: $name has no element count to lower');
    }
    final symbol = expr is _SymExpr ? expr.symbol : null;
    if (symbol == null) return;
    final declared = _declaredOf(symbol);
    if (declared != null && _isContainer(declared.type) && declared.size <= 0) {
      _malformed(
        at,
        '$op: $name is declared without a length, so the element count is unknown',
      );
    }
  }

  /// The draft entry a symbol names, or null for a predefine or an index the draft cannot hold.
  ScriptDraftValue? _declaredOf(ScriptSymbol symbol) {
    final index = symbol.value;
    if (index < 0) return null;
    return switch (symbol.type) {
      symInput => index < draft.inputs.length ? draft.inputs[index] : null,
      symOutput => index < draft.outputs.length ? draft.outputs[index] : null,
      symVariable => index < draft.variables.length ? draft.variables[index] : null,
      symConstant => index < draft.constants.length ? draft.constants[index] : null,
      _ => null,
    };
  }

  String _operandName(_Expr expr, int at) {
    if (expr is _SymExpr) {
      final declared = _declaredOf(expr.symbol);
      if (declared != null && declared.name.isNotEmpty) return '"${declared.name}"';
      return 'a value';
    }
    if (expr is _LitExpr) return 'the literal ${expr.value}';
    return 'the expression';
  }

  void _emitElement(_Expr expr, int element, int at, {DataType? as}) {
    final value = _typeOf(expr, at);
    if (!value.isContainer) {
      _emitExpr(expr, at); // scalar broadcast to every element
      if (as != null) _coerce(value.type, as, at);
      return;
    }
    if (expr is _SymExpr) {
      _readSlot(_slotForSymbol(expr.symbol, at), element);
      // A container element is a `Number` whatever the operation wants (`Docs/Data Formats.md:12`).
      if (as != null) _coerce(DataType.number, as, at);
      return;
    }
    _malformed(at, 'only a declared value can be read element by element');
  }

  void _emitScalarOp(ScriptLine line, int at, String mnemonic, int arity) {
    if (line.operands.length != arity) {
      _malformed(at, '$mnemonic takes $arity operand(s), ${line.operands.length} given');
    }
    for (final o in line.operands) {
      _emitValue(o, at);
    }
    _emit(mnemonic);
    _storeTo(line.destinations, at, from: const _Value(DataType.number, 1));
  }

  void _emitFoldOrScalar(ScriptLine line, int at, String mnemonic, int op) {
    final expr = _parseExpression(line.operands, at);
    if (expr is! _OpExpr || expr.op != op) {
      _emitScalarOp(line, at, mnemonic, 2);
      return;
    }
    _emitNary(expr, at, mnemonic);
    _storeTo(line.destinations, at, from: const _Value(DataType.number, 1));
  }

  void _emitFieldRead(ScriptLine line, int at) {
    if (line.operands.isEmpty || line.destinations.length != 1) {
      _malformed(at, 'Register read needs one field constant and one destination');
    }
    final index = _constantIndex(line.operands.first, at);
    final cells = _fieldCells(index);
    final type = fieldTypes[index] ?? DataType.number;
    final link = _fieldLinks[index];
    if (link == null) {
      _malformed(
        at,
        'the Register read names constant $index, which is not a field reference',
      );
    }
    _emit(
      'ReadField',
      literalParameter: _access(link, cells),
      fieldCells: cells,
    );
    final slot = _slotOf(line.destinations.single, at);
    if (_isContainer(type) || cells > 1) {
      for (var cell = cells - 1; cell >= 0; cell--) {
        _emit('Store', literalParameter: slot.base + cell);
      }
      return;
    }
    _coerce(type, slot.type, at);
    _store(slot);
  }

  void _emitFieldWrite(ScriptLine line, int at) {
    if (line.operands.length != 2) {
      _malformed(at, 'Register write needs one field constant and one value');
    }
    final index = _constantIndex(line.operands.first, at);
    final cells = _fieldCells(index);
    final type = fieldTypes[index] ?? DataType.number;
    final link = _fieldLinks[index];
    if (link == null) {
      _malformed(
        at,
        'the Register write names constant $index, which is not a field reference',
      );
    }
    final operand = line.operands[1];
    if (cells > 1) {
      final slot = _slotForSymbol(operand, at);
      if (slot.cells != cells) {
        _malformed(
          at,
          'the write moves $cells cell(s) and "${slot.name}" holds ${slot.cells}',
        );
      }
      for (var cell = 0; cell < cells; cell++) {
        _readSlot(slot, cell);
      }
    } else {
      _emitValue(operand, at);
      _coerce(_valueOfSymbol(operand, at).type, type, at);
    }
    _emit(
      'WriteField',
      literalParameter: _access(link, cells),
      fieldCells: cells,
    );
  }

  int _fieldCells(int constant) {
    final declared = fieldCells[constant];
    if (declared != null) return declared;
    final type = fieldTypes[constant];
    if (type == null || type == DataType.blockInfo) return 1;
    return scriptCellsOf(type, 0);
  }

  int _constantIndex(ScriptSymbol symbol, int at) {
    if (symbol.type != symConstant) {
      _malformed(at, 'the operand must be a stored constant');
    }
    if (symbol.value < 0 || symbol.value >= draft.constants.length) {
      throw ScriptCompileRefused(
        ScriptCompileFault.missingConstant,
        symbol.value,
        'constant ${symbol.value} is referenced but the draft holds '
        '${draft.constants.length}',
      );
    }
    return symbol.value;
  }

  void _emitJump(ScriptLine line, int at) {
    final operand = line.operands.isEmpty ? null : line.operands.first;
    if (operand == null || operand.type != symPredefine || operand.subtype != preIndex) {
      _malformed(at, 'Jump needs a line target');
    }
    final target = operand.value;
    if (target < 0 || target >= _currentLineCount) {
      _malformed(at, 'Jump targets line $target of $_currentLineCount');
    }
    final label = _lineLabel(target);
    // A target at or before this instruction closes a loop: the jump is that loop's back edge
    // (`Script.md:213`). A target the emitter has not reached yet (no position) is a forward
    // jump, which is not a back edge and takes no `Yield`.
    if (label.at >= 0 && label.at <= _code.length) {
      _emitBackEdgeYield();
    }
    _emit('Jump', label: label);
  }

  /// The one `Yield` a loop back edge carries (`Script.md:68`, `:72`, `:213`).
  ///
  /// A pass ends at the `Yield`, so the loop advances exactly one iteration per dispatch. The
  /// Yield already sitting in front of the edge counts as the edge's own: an authored `Yield`
  /// line, or a `While` body whose last instruction is already the edge's Yield, must not grow a
  /// second one.
  void _emitBackEdgeYield() {
    if (_code.isNotEmpty && _code.last.mnemonic == 'Yield') return;
    _emit('Yield');
  }

  void _emitCall(ScriptLine line, int at) {
    final target = line.functionTarget;
    if (target == null || !_recordOf.containsKey(target)) {
      throw ScriptCompileRefused(
        ScriptCompileFault.unresolvedCall,
        target ?? -1,
        'a Call names a function the compile did not lay out',
      );
    }
    for (final arg in line.operands) {
      _emitValue(arg, at);
    }
    // `Call` carries the callee's first instruction, which is only known once the bodies are
    // laid out - so this is resolved after the layout, exactly like a branch target
    // (`Script.md:203`). The entry is what a function's own description entry names.
    _emit(
      'Call',
      literalParameter: target,
      literalKind: _ParameterKind.function,
    );
  }

  // -- expressions -----------------------------------------------------------------------------

  _Expr _parseExpression(List<ScriptSymbol> tokens, int at) {
    var i = 0;
    late _Expr Function() parseExpr;

    _Expr parseUnary() {
      if (i >= tokens.length) _malformed(at, 'expression ends early');
      final t = tokens[i];
      if (t.type == symPredefine && t.subtype == preMathOp) {
        final op = t.value;
        if (op == _opSub || op == _opNot) {
          i++;
          return _OpExpr(op, [parseUnary()]);
        }
        if (op == _openParen) {
          i++;
          final inner = parseExpr();
          if (i >= tokens.length ||
              tokens[i].type != symPredefine ||
              tokens[i].value != _closeParen) {
            _malformed(at, 'expression has an unclosed parenthesis');
          }
          i++;
          return inner;
        }
        _malformed(at, 'expression has an operator where a value is expected');
      }
      i++;
      if (t.type == symPredefine) {
        if (t.subtype == preNumber) {
          // A predefine Number is a Q8.8 literal; its Q16.16 value is 256x (`:199`).
          return _LitExpr(_signExtend16(t.value) * 256);
        }
        if (t.subtype == preIndex || t.subtype == preBool) {
          return _LitExpr(t.value);
        }
        _malformed(at, 'predefine ${ScriptSymbol.predefineName(t.subtype)} is not a value');
      }
      return _SymExpr(t);
    }

    parseExpr = () {
      var left = parseUnary();
      while (i < tokens.length &&
          tokens[i].type == symPredefine &&
          tokens[i].subtype == preMathOp &&
          expressionOps.contains(tokens[i].value) &&
          tokens[i].value != _openParen &&
          tokens[i].value != _closeParen &&
          !expressionFunctions.containsKey(tokens[i].value)) {
        final op = tokens[i].value;
        i++;
        final right = parseUnary();
        if (_naryOps.contains(op) && left is _OpExpr && left.op == op) {
          left = _OpExpr(op, [...left.args, right]);
        } else {
          left = _OpExpr(op, [left, right]);
        }
      }
      return left;
    };

    final expr = parseExpr();
    if (i != tokens.length) _malformed(at, 'trailing symbols after the expression');
    return expr;
  }

  static int _signExtend16(int value) =>
      (value & 0x8000) != 0 ? value - 0x10000 : value;

  _Value _typeOf(_Expr expr, int at) {
    if (expr is _LitExpr) return const _Value(DataType.integer, 1);
    if (expr is _SymExpr) return _valueOfSymbol(expr.symbol, at);
    final node = expr as _OpExpr;
    if (node.args.length == 1) {
      return switch (node.op) {
        _opNot => const _Value(DataType.bool_, 1),
        _ => _typeOf(node.args[0], at),
      };
    }
    final args = [for (final a in node.args) _typeOf(a, at)];
    if (_comparisons.contains(node.op)) return const _Value(DataType.bool_, 1);
    if (node.op == _opAnd ||
        node.op == _opOr ||
        node.op == _opXor) {
      if (args.any((a) => a.isContainer)) return _Value(DataType.vector, args.map((a) => a.cells).reduce((a, b) => a > b ? a : b));
      return const _Value(DataType.bool_, 1);
    }
    if (node.op == _opMod || node.op == _opPow) {
      // `Modulo` is an integer remainder (`Script.md:113`), so its result is an `Index`; `Power`
      // is Q16.16 on both operands and its result (`:123`).
      return node.op == _opMod
          ? const _Value(DataType.integer, 1)
          : const _Value(DataType.number, 1);
    }
    if (args.any((a) => a.isContainer)) {
      return _Value(
        DataType.vector,
        args.map((a) => a.cells).reduce((a, b) => a > b ? a : b),
      );
    }
    // A fixed-point word writes Q16.16 back, so a product or quotient is never an `Index`
    // (`Script.md:121-122`); an `Add`/`Subtract` over integers stays an integer (`:119-120`).
    if (args.every((a) => a.isInteger) && !_fixedPointOps.contains(node.op)) {
      return const _Value(DataType.integer, 1);
    }
    return const _Value(DataType.number, 1);
  }

  void _emitExpr(_Expr expr, int at) {
    if (expr is _LitExpr) {
      _pushLiteral(expr.value);
      return;
    }
    if (expr is _SymExpr) {
      _emitValue(expr.symbol, at);
      return;
    }
    final node = expr as _OpExpr;
    if (node.args.length == 1) {
      _emitExpr(node.args[0], at);
      switch (node.op) {
        case _opSub:
          _emit('Negate');
        case _opNot:
          _emit('ToBool');
          _emit('Not');
        default:
          _malformed(at, 'unary operator ${node.op} has no lowering');
      }
      return;
    }
    final types = [for (final a in node.args) _typeOf(a, at)];
    if (_comparisons.contains(node.op)) {
      final kind = _wider(types[0], types[1]);
      _emitExpr(node.args[0], at);
      _coerce(types[0].type, kind.type, at);
      _emitExpr(node.args[1], at);
      _coerce(types[1].type, kind.type, at);
      _emit(_binaryMnemonic[node.op]!);
      return;
    }
    if (node.op == _opXor) {
      _emitExpr(node.args[0], at);
      _coerce(types[0].type, DataType.bool_, at);
      _emitExpr(node.args[1], at);
      _coerce(types[1].type, DataType.bool_, at);
      _emit('Xor');
      return;
    }
    if (node.op == _opMod || node.op == _opPow) {
      // `Power` is Q16.16 on both operands (`Script.md:123`); `Modulo` is an integer remainder
      // (`:113`), so a `Number` operand is truncated to the integer the word divides.
      final wanted = node.op == _opPow ? DataType.number : DataType.integer;
      _emitExpr(node.args[0], at);
      _coerce(types[0].type, wanted, at);
      _emitExpr(node.args[1], at);
      _coerce(types[1].type, wanted, at);
      _emit(node.op == _opMod ? 'Modulo' : 'Power');
      return;
    }
    if (_naryOps.contains(node.op)) {
      _emitNary(node, at, _binaryMnemonic[node.op]!);
      return;
    }
    _malformed(at, 'operator ${node.op} has no lowering');
  }

  /// One n-ary instruction over the chain's operands (`Script.md:181`, `:217`).
  ///
  /// The operands are pushed left to right, so the first is the deepest cell and `Subtract` /
  /// `Divide` fold from it (`Script.md:120`, `:122`, `:181`). Every operand is converted to the
  /// one representation the instruction reads before the fold word is emitted.
  void _emitNary(_OpExpr node, int at, String mnemonic) {
    if (node.args.length < 2) _malformed(at, '$mnemonic over fewer than two operands');
    final types = [for (final a in node.args) _typeOf(a, at)];
    if (types.any((t) => t.isContainer)) {
      _malformed(
        at,
        '$mnemonic over a container: no vector logical operation exists '
        '(`Script.md:185`), so a container $mnemonic is only lowered as the whole '
        'right-hand side of a Set',
      );
    }
    final kind = _foldKind(node.op, types);
    for (var i = 0; i < node.args.length; i++) {
      _emitExpr(node.args[i], at);
      _coerce(types[i].type, kind.type, at);
    }
    _emit(mnemonic, literalParameter: node.args.length);
  }

  /// The representation one n-ary instruction's operands are converted to.
  ///
  /// `Multiply` and `Divide` are fixed point, so their cells are Q16.16 however the source typed
  /// them (`Script.md:121-122`), and `Power` likewise (`:123`). `And` and `Or` read 0 or 1 cells
  /// (`:132-133`). `Add` and `Subtract` are integer addition on the cells, so they fold the wider
  /// of the operands' representations unchanged (`:119-120`), and a comparison or a fold keeps one
  /// representation on both sides (`:183`).
  static _Value _foldKind(int op, List<_Value> types) {
    if (_fixedPointOps.contains(op)) return const _Value(DataType.number, 1);
    if (op == _opAnd || op == _opOr) return const _Value(DataType.bool_, 1);
    var kind = types.first;
    for (final t in types.skip(1)) {
      kind = _wider(kind, t);
    }
    return kind;
  }

  static _Value _wider(_Value a, _Value b) {
    if (a.type == DataType.number || b.type == DataType.number) {
      return const _Value(DataType.number, 1);
    }
    if (a.type == DataType.bool_ || b.type == DataType.bool_) {
      return const _Value(DataType.bool_, 1);
    }
    if (a.isInteger && b.isInteger) return const _Value(DataType.integer, 1);
    return const _Value(DataType.number, 1);
  }

  /// A conversion word where [from] is not [to] (`Script.md:199`, `:215`).
  ///
  /// `Bool`, `Index` and `Uint32` are all integer cells `IntToNumber` accepts: a 0 or 1 `Bool`
  /// used where a `Number` is written becomes 0.0 or 1.0, never a Q16.16 cell reading 1/65,536.
  void _coerce(DataType from, DataType to, int at) {
    if (from == to) return;
    // `DataType.none` is an `unknown` cell's representation (`script_program_compiler.dart`'s
    // `_programDataType`). The cell's own type is NOT known, so no conversion is applied to it: the
    // raw word travels unchanged, which is what `unknown p = 0` and `p + 1` both mean. A value of
    // `unknown` entering a TYPED place is refused by kind where the store is made, never converted
    // (card t_e3198576).
    if (from == DataType.none) return;
    if (to == DataType.number &&
        (from == DataType.integer ||
            from == DataType.uint32 ||
            from == DataType.bool_)) {
      _emit('IntToNumber');
      return;
    }
    if ((to == DataType.integer || to == DataType.uint32) && from == DataType.number) {
      _emit('NumberToInt');
      return;
    }
    if (to == DataType.bool_ && from != DataType.bool_) {
      _emit('ToBool');
      return;
    }
    // Every other conversion is statically decidable and is lowered to nothing (`Script.md:199`).
  }

  // -- values ----------------------------------------------------------------------------------

  void _emitValue(ScriptSymbol symbol, int at) {
    switch (symbol.type) {
      case symInput:
        // An input is an address, not a copy: every read is a live `ReadField`.
        _readSlot(_slotForSymbol(symbol, at), 0);
        return;
      case symOutput:
      case symVariable:
        _emit(
          'Push',
          literalParameter: _slotForSymbol(symbol, at).base,
        );
        return;
      case symConstant:
        final index = _constantIndex(symbol, at);
        if (_constantBase[index] < 0) {
          _malformed(
            at,
            'constant $index is a field reference, an address the field '
            'operations take, never a value',
          );
        }
        _emit(
          'PushConst',
          literalParameter: _constantBase[index],
          literalKind: _ParameterKind.offset,
          fieldCells: scriptCellsOf(
            draft.constants[index].type,
            draft.constants[index].size,
          ),
        );
        return;
      case symPredefine:
        if (symbol.subtype == preNumber) {
          _pushLiteral(_signExtend16(symbol.value) * 256);
          return;
        }
        if (symbol.subtype == preIndex || symbol.subtype == preBool) {
          _pushLiteral(symbol.value);
          return;
        }
        _malformed(at, 'predefine ${ScriptSymbol.predefineName(symbol.subtype)} is not a value');
      default:
        _malformed(at, 'symbol type ${symbol.type} has no lowering');
    }
  }

  /// The value a symbol yields, for conversion decisions.
  _Value _valueOfSymbol(ScriptSymbol symbol, int at) {
    if (symbol.type == symPredefine) {
      return switch (symbol.subtype) {
        preNumber => const _Value(DataType.number, 1),
        preBool => const _Value(DataType.bool_, 1),
        _ => const _Value(DataType.integer, 1),
      };
    }
    final slot = _slotForSymbol(symbol, at);
    return _Value(slot.type, slot.cells);
  }

  void _pushLiteral(int value) {
    if (value >= -0x8000 && value <= 0x7FFF) {
      _emit('PushImm', literalParameter: value & 0xFFFF);
      return;
    }
    var index = _data.indexOf(value);
    if (index < 0) {
      index = _data.length;
      _data.add(value);
    }
    _emit(
      'PushConst',
      literalParameter: index,
      literalKind: _ParameterKind.offset,
    );
  }

  void _emitLiteralOperand(ScriptLine line, int at) {
    if (line.operands.length != 1) {
      _malformed(at, '${line.def?.label} takes one operand');
    }
    final o = line.operands.first;
    if (o.type == symPredefine &&
        (o.subtype == preIndex || o.subtype == preNumber)) {
      _pushLiteral(o.subtype == preNumber ? _signExtend16(o.value) * 256 : o.value);
      return;
    }
    _emitValue(o, at);
  }

  void _storeTo(
    List<ScriptSymbol> destinations,
    int at, {
    required _Value from,
  }) {
    if (destinations.isEmpty) {
      _emit('Drop');
      return;
    }
    final slot = _slotOf(destinations.first, at);
    _coerce(from.type, slot.type, at);
    _store(slot);
  }

  void _store(_Slot slot) => _emit('Store', literalParameter: slot.base);

  _Slot _slotOf(ScriptSymbol symbol, int at) => _slotForSymbol(symbol, at);

  _Slot _slotForSymbol(ScriptSymbol symbol, int at) {
    switch (symbol.type) {
      case symInput:
        if (symbol.value < _inputs.length) return _inputs[symbol.value];
      case symOutput:
        if (symbol.value < _outputs.length) return _outputs[symbol.value];
      case symVariable:
        if (symbol.value < _variables.length) return _variables[symbol.value];
      case symConstant:
        final index = _constantIndex(symbol, at);
        if (_constantBase[index] < 0) {
          _malformed(
            at,
            'constant $index is a field reference, an address the field '
            'operations take, never a value',
          );
        }
        final c = draft.constants[index];
        return _Slot(
          _constantBase[index],
          scriptCellsOf(c.type, c.size),
          c.type,
          c.name,
        );
    }
    _malformed(at, 'the symbol names a value the draft does not hold');
  }

  // -- emission primitives ---------------------------------------------------------------------

  _Label _label() => _Label();

  _Label _lineLabel(int line) => _lineLabels.putIfAbsent(line, _Label.new);

  /// Pushes one cell of [slot]: a live `ReadField` when the slot is an input,
  /// whose link names the field at that element's byte offset, else a `Push`.
  void _readSlot(_Slot slot, int element) {
    final target = slot.target;
    if (target == null) {
      _emit('Push', literalParameter: slot.base + element);
      return;
    }
    final link = slot.cells == 1
        ? slot.link!
        : _link(target, element * 4, 4);
    _emit('ReadField', literalParameter: _access(link, 1), fieldCells: 1);
  }

  /// Writes back every output field the line stored into.
  ///
  /// An output's cells are the body's own; the `WriteField` that puts them in
  /// the field is emitted once, after the line finished storing, so a
  /// multi-cell output is written whole and not cell by cell.
  void _flushLineOutputs(ScriptLine line) {
    for (final dest in line.destinations) {
      if (dest.type != symOutput || dest.value >= _outputs.length) continue;
      final slot = _outputs[dest.value];
      final link = slot.link;
      if (link == null) continue;
      for (var cell = 0; cell < slot.cells; cell++) {
        _emit('Push', literalParameter: slot.base + cell);
      }
      _emit(
        'WriteField',
        literalParameter: _access(link, slot.cells),
        fieldCells: slot.cells,
      );
    }
  }

  void _emit(
    String mnemonic, {
    _Label? label,
    int literalParameter = 0,
    _ParameterKind? literalKind,
    int fieldCells = 0,
    bool endOfBody = false,
  }) {
    _code.add(
      _Emitted(
        mnemonic,
        labelParameter: label,
        literalParameter: literalParameter,
        literalKind: literalKind,
        fieldCells: fieldCells,
        endOfBody: endOfBody,
      ),
    );
  }

  Never _malformed(int at, String problem) {
    throw ScriptCompileRefused(
      ScriptCompileFault.malformedSource,
      at,
      'line $at: $problem',
    );
  }

  List<ScriptSourceInstruction> _resolve() {
    final out = <ScriptSourceInstruction>[];
    for (final e in _code) {
      var parameter = e.resolve();
      if (e.literalKind == _ParameterKind.function) {
        // A `Call`'s parameter is the callee's instruction index, patched here once every
        // body has an entry (`Script.md:203`).
        parameter = _bodyStart[_laidOut[e.literalParameter]]!;
      }
      out.add(ScriptSourceInstruction.named(e.mnemonic, parameter));
    }
    return out;
  }

  /// Every instruction index something lands on: the first instruction, each body's entry, and
  /// each branch or `Call` target. An optimisation never removes one of these, so an arrival at
  /// one still executes what it executed before.
  Set<int> _streamTargets() {
    final targets = <int>{0, ..._bodyStart.values};
    for (final e in _code) {
      final label = e.labelParameter;
      if (label != null && label.at >= 0) targets.add(label.at);
    }
    return targets;
  }

  /// Every body's first instruction, ascending: main at 0, then each laid-out function's entry.
  /// The reachability pass needs the boundary, because an instruction may not fall out of one
  /// body into the next.
  List<int> _streamBodies(Map<int, int> bodyStart) {
    final starts = <int>[0, for (final f in _laidOut) bodyStart[f]!]..sort();
    return starts;
  }

  /// The optimised stream with every branch and `Call` parameter moved to where its target went.
  ///
  /// A parameter that named the end of the stream still names the end of the stream: a `switch`
  /// emits `Jump` past its last arm, and that position is a boundary rather than an instruction.
  List<ScriptSourceInstruction> _retarget(ScriptOptResult opt, int before) {
    final out = <ScriptSourceInstruction>[];
    for (final instruction in opt.instructions) {
      if (!scriptInstructionBranches(instruction)) {
        out.add(instruction);
        continue;
      }
      if (instruction.parameter >= before) {
        out.add(
          ScriptSourceInstruction(instruction.opcode, opt.instructions.length & 0xFFFF),
        );
        continue;
      }
      final mapped = opt.map(instruction.parameter);
      if (mapped >= opt.instructions.length) {
        throw ScriptCompileRefused(
          ScriptCompileFault.malformedSource,
          instruction.parameter,
          'instruction ${instruction.parameter} disappeared from under a branch or call that '
          'targets it',
        );
      }
      out.add(ScriptSourceInstruction(instruction.opcode, mapped & 0xFFFF));
    }
    return out;
  }

  // -- proofs ----------------------------------------------------------------------------------

  /// The words a call site pushes before the call: the argument words, plus - under the text
  /// front end's calling convention - the callee's frame base beneath them, which its `PullN`
  /// reads as the index (`Script.md:174`). The line model's bodies take their arguments straight
  /// off the stack and push nothing of their own, so its count stays the argument word count.
  int _entryWords(int function) {
    final inCount = functions[function].inCount;
    if (inCount == 0 || program == null) return inCount;
    return inCount + 1;
  }

  _StackProofResult _prove(
    List<ScriptSourceInstruction> instructions,
    int mainEnd,
  ) {
    final effects = <_Effect>[];
    for (var i = 0; i < instructions.length; i++) {
      final info = instructions[i].info!;
      effects.add(
        _Effect.parse(
          info.stackEffect,
          parameter: instructions[i].parameter,
          fieldCells: i < _streamFieldCells.length ? _streamFieldCells[i] : 0,
        ),
      );
    }
    // A Call's effect comes from the callee's own counts (`Script.md:39-50`), which the body no
    // longer states: its parameter is the callee's entry instruction, and the compile's own
    // function list is what carries the two numbers.
    for (var i = 0; i < instructions.length; i++) {
      if (instructions[i].info!.mnemonic != 'Call') continue;
      final f = _functionAtEntry[instructions[i].parameter];
      if (f == null) {
        throw ScriptCompileRefused(
          ScriptCompileFault.malformedSource,
          i,
          'instruction $i is a Call to ${instructions[i].parameter}, which is no function '
              'body this compile laid out',
        );
      }
      effects[i] = _Effect(
        _entryWords(f),
        functions[f].outCount,
      );
    }

    final bodies = <int, (int start, int end, int entry)>{
      0: (0, mainEnd, 0),
    };
    for (var i = 0; i < _laidOut.length; i++) {
      final f = _laidOut[i];
      final start = _bodyStart[f]!;
      final end = i + 1 < _laidOut.length
          ? _bodyStart[_laidOut[i + 1]]!
          : instructions.length;
      bodies[_recordOf[f]! + 1] = (start, end, _entryWords(f));
    }

    final names = <int, String>{
      0: 'main',
      for (final f in _laidOut) _recordOf[f]! + 1: functions[f].name,
    };
    // A call site needs its callee's peak, and a body's place in the file is declaration order,
    // which is not the call order, so the call graph decides the proof order: every callee is
    // proved before the caller that names it. `_checkRecursion` has already refused a cycle, so
    // this walk cannot revisit a body.
    final callsOf = <int, Set<int>>{};
    for (final MapEntry(key: key, value: (start, end, _)) in bodies.entries) {
      final calls = <int>{
        for (var at = start; at < end; at++)
          if (instructions[at].info!.mnemonic == 'Call')
            _recordOf[_functionAtEntry[instructions[at].parameter]!]! + 1,
      };
      calls.removeWhere((callee) => !bodies.containsKey(callee));
      callsOf[key] = calls;
    }
    final order = <int>[];
    final placed = <int>{};
    void place(int key) {
      if (!placed.add(key)) return;
      for (final callee in callsOf[key]!) {
        place(callee);
      }
      order.add(key);
    }

    bodies.keys.forEach(place);

    final peaks = <int, int>{};
    final depths = <int, _DepthPeak>{};
    var overall = 0;
    var overallFunction = 'main';
    var overallInstruction = 0;

    for (final key in order) {
      final (start, end, entry) = bodies[key]!;
      final body = _proveBody(instructions, effects, start, end, entry);
      peaks[key] = body.peak;
      var own = _DepthPeak(body.peak, body.peakAt, names[key]!);
      if (callsOf[key]!.isNotEmpty) {
        final context = _callPeak(
          instructions,
          effects,
          start,
          end,
          entry,
          own,
          depths,
        );
        if (context.depth > own.depth) own = context;
      }
      depths[key] = own;
      if (own.depth > overall) {
        overall = own.depth;
        overallFunction = own.function;
        overallInstruction = own.at;
      }
    }

    return _StackProofResult(
      depth: overall,
      function: overallFunction,
      instruction: overallInstruction,
      perBody: peaks,
      callDepth: {for (final MapEntry(key: key, value: d) in depths.entries) key: d.depth},
    );
  }

  /// The peak depth inside one body, in cells from an empty stack.
  _BodyPeak _proveBody(
    List<ScriptSourceInstruction> instructions,
    List<_Effect> effects,
    int start,
    int end,
    int entryDepth,
  ) {
    final depthAt = <int, int>{start: entryDepth};
    final queue = <int>[start];
    var peak = entryDepth;
    var peakAt = start;
    while (queue.isNotEmpty) {
      final at = queue.removeLast();
      final depthIn = depthAt[at]!;
      if (depthIn > peak) {
        peak = depthIn;
        peakAt = at;
      }
      final effect = effects[at];
      final out = depthIn - effect.pop + effect.push;
      if (out < 0) {
        throw ScriptCompileRefused(
          ScriptCompileFault.malformedSource,
          at,
          'instruction $at pops ${effect.pop} from a $depthIn-cell stack',
        );
      }
      if (out > peak) {
        peak = out;
        peakAt = at;
      }
      _successors(instructions, at, start, end, (next) {
        final known = depthAt[next];
        if (known == null) {
          depthAt[next] = out;
          queue.add(next);
        } else if (known != out) {
          throw ScriptCompileRefused(
            ScriptCompileFault.malformedSource,
            next,
            'instruction $next (${instructions[next].label}) is reached at depth $known and at '
            'depth $out; the format states one depth per instruction',
          );
        }
      }, at);
    }
    return _BodyPeak(peak, peakAt);
  }

  /// The depth a body reaches including what each callee adds above the caller's stack.
  ///
  /// [callees] holds every body's proven depth, entry depth included, so a call site's absolute
  /// depth is the caller's depth at the call, less the arguments the call pops, plus the callee's
  /// own proven depth. The peak is attributed to the function whose body reaches it.
  _DepthPeak _callPeak(
    List<ScriptSourceInstruction> instructions,
    List<_Effect> effects,
    int start,
    int end,
    int entryDepth,
    _DepthPeak own,
    Map<int, _DepthPeak> callees,
  ) {
    final depthAt = <int, int>{start: entryDepth};
    final queue = <int>[start];
    var peak = own;
    while (queue.isNotEmpty) {
      final at = queue.removeLast();
      final depthIn = depthAt[at]!;
      final effect = effects[at];
      final out = depthIn - effect.pop + effect.push;
      if (instructions[at].info!.mnemonic == 'Call') {
        final f = _functionAtEntry[instructions[at].parameter];
        final callee = f == null ? null : callees[_recordOf[f]! + 1];
        if (callee == null) {
          throw StateError(
            'the callee of instruction $at was not proved before its caller',
          );
        }
        final combined = depthIn - effect.pop + callee.depth;
        if (combined > peak.depth) {
          peak = _DepthPeak(combined, callee.at, callee.function);
        }
      }
      _successors(instructions, at, start, end, (next) {
        if (!depthAt.containsKey(next)) {
          depthAt[next] = out;
          queue.add(next);
        }
      }, at);
    }
    return peak;
  }

  void _successors(
    List<ScriptSourceInstruction> instructions,
    int at,
    int start,
    int end,
    void Function(int next) visit,
    int from,
  ) {
    void target(int next) {
      if (next == end) return; // falling off the body's end ends it, like a Return
      if (next < start || next >= end) {
        throw ScriptCompileRefused(
          ScriptCompileFault.malformedSource,
          from,
          'a branch at instruction $from targets $next, outside the body [$start,$end)',
        );
      }
      visit(next);
    }

    switch (instructions[at].info!.mnemonic) {
      case 'Halt':
      case 'Error':
      case 'Return':
        return;
      case 'Jump':
        target(instructions[at].parameter);
      case 'If':
      case 'While':
      case 'WaitUntil':
        target(instructions[at].parameter);
        target(at + 1);
      default:
        target(at + 1);
    }
  }

  /// The most instructions one dispatch runs: the run from instruction 0 to the first word that
  /// ends the pass (`Script.md:68-72`).
  int _passPeak(List<ScriptSourceInstruction> instructions) {
    var count = 0;
    var cursor = 0;
    final seen = <int>{};
    while (cursor < instructions.length && seen.add(cursor)) {
      count++;
      final info = instructions[cursor].info!;
      if (info.mnemonic == 'Yield' || info.mnemonic == 'Halt') break;
      if (info.mnemonic == 'Jump' && instructions[cursor].parameter < cursor) break;
      cursor++;
    }
    return count;
  }
}

class _BodyPeak {
  const _BodyPeak(this.peak, this.peakAt);
  final int peak;
  final int peakAt;
}

/// A depth, the instruction that reaches it, and the function whose body reaches it.
class _DepthPeak {
  const _DepthPeak(this.depth, this.at, this.function);
  final int depth;
  final int at;
  final String function;
}

class _StackProofResult {
  const _StackProofResult({
    required this.depth,
    required this.function,
    required this.instruction,
    required this.perBody,
    required this.callDepth,
  });

  /// The script's proven `StackDepth`: the deepest any body reaches, calls included.
  final int depth;

  final String function;
  final int instruction;

  /// Each body's own peak, its entry depth included, ignoring the bodies it calls.
  final Map<int, int> perBody;

  /// Each body's peak along its calls, its entry depth included: the per-function worst case.
  final Map<int, int> callDepth;
}

/// One instruction's stack effect, parsed from the table's own string (`Script.md:111-179`).
class _Effect {
  const _Effect(this.pop, this.push);

  final int pop;
  final int push;

  static _Effect parse(
    String effect, {
    required int parameter,
    required int fieldCells,
  }) {
    final arrow = effect.split('→');
    if (arrow.length != 2) {
      throw StateError('the instruction table carries an unreadable effect "$effect"');
    }
    int value(String term) {
      final t = term.trim();
      final n = int.tryParse(t);
      if (n != null) return n;
      switch (t) {
        case 'n':
          return parameter;
        case '2n':
          return 2 * parameter;
        case 'count':
          return fieldCells != 0 ? fieldCells : parameter;
        case 'count + 1':
          return (fieldCells != 0 ? fieldCells : parameter) + 1;
        case 'in':
        case 'out':
          return 0; // replaced from the callee's record before the proof reads it
      }
      throw StateError('the instruction table carries an unreadable effect "$effect"');
    }

    return _Effect(value(arrow[0]), value(arrow[1]));
  }
}

/// One emitted instruction: a mnemonic, a parameter that is a literal or a label resolved once
/// every instruction has an index, and the field length a field instruction carries.
class _Emitted {
  _Emitted(
    this.mnemonic, {
    this.labelParameter,
    this.literalParameter = 0,
    this.literalKind,
    this.fieldCells = 0,
    this.endOfBody = false,
  });

  final String mnemonic;
  final _Label? labelParameter;
  final int literalParameter;
  final _ParameterKind? literalKind;
  final int fieldCells;
  final bool endOfBody;

  int resolve() {
    if (labelParameter == null) return literalParameter & 0xFFFF;
    final at = labelParameter!.at;
    if (at < 0) {
      throw StateError('a label of $mnemonic was never placed');
    }
    return at;
  }
}

enum _ParameterKind {
  /// A constant offset, written as given.
  offset,

  /// A function index into the laid-out bodies, resolved to the body's entry instruction once
  /// the layout is complete (`Call`).
  function,
}

/// A branch target resolved once its position is known.
class _Label {
  int at = -1;
}

class _OpenBlock {
  _OpenBlock._(this.skip, this.header);

  factory _OpenBlock.ifBlock(_Label skip) => _OpenBlock._(skip, null);
  factory _OpenBlock.whileBlock(_Label skip, _Label header) =>
      _OpenBlock._(skip, header);

  /// Where the block's guarded region ends (the instruction after its `End block`).
  final _Label skip;

  /// The condition code's first instruction, for a `While`'s back edge.
  final _Label? header;
}
