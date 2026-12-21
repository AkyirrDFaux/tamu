/// Script image disassembler (Docs/Services/Script.md: "File Format", "Instruction Encoding"
/// and "Instruction Set").
///
/// The device runs a script as a 32-byte header followed by its library table, its code, its
/// data section, its binding records and, optionally, its description block; a function library
/// carries an entry table instead of a library table (`Script.md:226-240`). This module turns a
/// stored `SCR_XXX` **image** into the list of instructions it holds, so a viewer can show the raw
/// bytecode and everything above it has a floor to build on.
///
/// It is deliberately Flutter-free and stateless: bytes in, records out. No widget, no device,
/// no file. The widget that paints it is `ui/script_bytecode_view.dart`; the readable
/// reconstruction is a later layer over the same records.
///
/// Two rules shape the API:
///
///  * **The header is the authority.** `CellCount`, `InstructionCount` and `DataCount` come
///    from the 32-byte header, and each parameter is checked against the space the header
///    declares. A body whose instructions run past the end of the image is REFUSED
///    ([ScriptImageRefused]), never decoded short: guessing the missing words would invent
///    instructions.
///  * **The opcode fixes the parameter's space** (`Script.md:95`), so a parameter carries no type
///    tag here either: the table below is the single place an opcode's meaning is stated.
library;

import 'types.dart' show align4, u16FromBytes, uint32FromBytes;

/// Bytes of a script file's header (Docs/Services/Script.md "Header").
const int scriptImageHeaderSize = 32;

/// The opcode bytes that carry a field's `BlockInfo` as a data-word offset: `ReadField`,
/// `WriteField` and their foreign siblings (`Script.md:191`). A viewer that names a field reads
/// the parameter as an offset into the data section, and this is the one place the set is stated.
const Set<int> scriptFieldOpcodes = {0x81, 0x82, 0x85, 0x86};

/// Bytes of one instruction: an opcode word and a parameter word, each 16 bits.
const int scriptInstructionBytes = 4;

/// The largest instruction count a script file may declare. `InstructionCount` is a uint16, so
/// the field itself carries the 65,535-instruction cap of `Script.md:96` - 256 KB at 4 B per
/// instruction - and a file larger than that cannot state it.
const int scriptMaxInstructions = 65535;

/// The bytes of one entry in a library's entry table (Docs "Function Entries"):
/// `entry uint16 | in_count uint8 | out_count uint8`.
const int scriptEntryBytes = 4;

/// The bytes of one link description in the binding part (Docs "Binding
/// Record", settled 2026-12-05): `Block u16 | Field u16 | Offset u16 |
/// Length u16`. The access operand a `ReadField`/`WriteField` carries is this
/// table's index.
const int scriptLinkBytes = 8;

/// The categories of opcode, in the order the byte's bits 7-5 number them
/// (`Script.md:107`: "Math 0, Logic 1, Flow 2, Time 3, Service 4, Compose 5, Stack 6 and
/// Conversion 7").
enum ScriptInstructionCategory {
  math(0, 'Math'),
  logic(1, 'Logic'),
  flow(2, 'Flow'),
  time(3, 'Time'),
  service(4, 'Service'),

  /// Retired with the container symbols: every Compose opcode is refused at load.
  compose(5, 'Compose'),
  stack(6, 'Stack'),
  conversion(7, 'Conversion');

  const ScriptInstructionCategory(this.code, this.label);

  /// The value of bits 7-5 of the opcode byte.
  final int code;

  /// The category's name, as the instruction table heads it.
  final String label;

  /// The category an opcode byte names, or null when the byte is not an opcode at all.
  static ScriptInstructionCategory? ofOpcodeByte(int opcodeByte) {
    final code = (opcodeByte >> 5) & 0x07;
    for (final category in values) {
      if (category.code == code) return category;
    }
    return null;
  }
}

/// What an instruction's parameter word is (`Script.md:95-101`): the opcode fixes the space
/// and the width, so this is the whole of a parameter's type information.
enum ScriptParameterKind {
  /// The opcode takes no parameter; the word is 0 and carries nothing.
  none('none', 'no parameter'),

  /// A cell index in the loaded cell space (`Push`, `Store`), 16 bits.
  cellIndex('cell', 'cell index'),

  /// A data-word offset in the data section (`PushConst`, the field operations).
  constantOffset('const', 'constant offset'),

  /// An instruction index in the instruction-word part (`If`, `While`, `Jump`, `Call`,
  /// `WaitUntil`).
  branchTarget('target', 'branch target'),

  /// A library slot in the high 4 bits and a function index in the low 12 (`CallLib`).
  libraryFunction('lib', 'library slot and function index'),

  /// The parameter word itself, sign-extended into the cell (`PushImm`).
  literal('literal', 'literal'),

  /// An operand or transfer count (`Add`, `AddV`, `Copy`, `PushN`, `PullN`, ...).
  count('count', 'count'),

  /// A millisecond span (`Delay`).
  span('span', 'span'),

  /// A script-defined fault code (`Error`).
  code('code', 'code'),

  /// The cells a field operation moves: the link index in the high byte and the
  /// cell count in the low byte (`ReadField`, `WriteField`).
  access('link', 'link index and cell count');

  const ScriptParameterKind(this.label, this.description);

  /// A short word for the kind, used where a column is narrow.
  final String label;

  /// The kind spelled out, e.g. `cell index` - what the parameter *is*.
  final String description;
}

/// One row of the instruction table (`Script.md:111-179`): the opcode, what its parameter
/// means, its stack effect, and what the instruction does.
class ScriptInstructionInfo {
  const ScriptInstructionInfo({
    required this.opcode,
    required this.category,
    required this.mnemonic,
    required this.parameterKind,
    required this.stackEffect,
    required this.meaning,
    this.fault,
  });

  /// The opcode byte, `category << 5 | number` (`Script.md:105`).
  final int opcode;

  final ScriptInstructionCategory category;

  /// The mnemonic the instruction table gives the opcode.
  final String mnemonic;

  final ScriptParameterKind parameterKind;

  /// The stack effect, as the table's Pop/Push columns state it (`2 → 1`, `2n → n`,
  /// `count + 1 → 0`, `in → out`). A literal string because the arity is part of the opcode's
  /// definition, not a number the disassembler can compute for every opcode.
  final String stackEffect;

  /// What the instruction does - the table's Note column, which is what a viewer's note
  /// column shows.
  final String meaning;

  /// The fault the instruction can raise, or null when it cannot fault
  /// (`Script.md:335-349`).
  final String? fault;
}

/// The instruction table, keyed by opcode byte. This is the ONE place an opcode's meaning is
/// stated; the disassembler and any viewer read it from here.
const Map<int, ScriptInstructionInfo> scriptInstructionTable = {
  // Math (category 0).
  0x05: ScriptInstructionInfo(
    opcode: 0x05,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Modulo',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Integer remainder, the left operand the dividend.',
    fault: 'OPERAND on a zero modulus',
  ),
  0x06: ScriptInstructionInfo(
    opcode: 0x06,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Minimum',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning: 'The smallest of the n cells.',
  ),
  0x07: ScriptInstructionInfo(
    opcode: 0x07,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Maximum',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning: 'The largest of the n cells.',
  ),
  0x09: ScriptInstructionInfo(
    opcode: 0x09,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Absolute',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'The magnitude of a Q16.16 value.',
  ),
  0x0A: ScriptInstructionInfo(
    opcode: 0x0A,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Limit',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '3 → 1',
    meaning: 'Clamp; value, minimum, maximum with the maximum on top.',
  ),
  0x0B: ScriptInstructionInfo(
    opcode: 0x0B,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Transform',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '6 → 6',
    meaning:
        '2x3 matrix from rotation, offset x, offset y, scale x, scale y, skew; result '
        'row-major, first cell deepest.',
    fault: 'TYPE on a result outside the Q16.16 range',
  ),
  0x0C: ScriptInstructionInfo(
    opcode: 0x0C,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Add',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning: 'Q16.16 addition of the n cells.',
  ),
  0x0D: ScriptInstructionInfo(
    opcode: 0x0D,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Subtract',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning:
        'Q16.16 subtraction folded left to right from the deepest, so the order matters.',
  ),
  0x0E: ScriptInstructionInfo(
    opcode: 0x0E,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Multiply',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning: 'Q16.16 multiplication of the n cells.',
  ),
  0x0F: ScriptInstructionInfo(
    opcode: 0x0F,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Divide',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning:
        'Q16.16 division folded left to right from the deepest, so the order matters.',
    fault: 'OPERAND on a zero divisor',
  ),
  0x10: ScriptInstructionInfo(
    opcode: 0x10,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Power',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: "Base, exponent; the exponent's integer part is at most 64.",
    fault:
        'TYPE on a negative base with a fractional exponent or an exponent above 64',
  ),
  0x11: ScriptInstructionInfo(
    opcode: 0x11,
    category: ScriptInstructionCategory.math,
    mnemonic: 'Negate',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Sign change.',
  ),
  0x12: ScriptInstructionInfo(
    opcode: 0x12,
    category: ScriptInstructionCategory.math,
    mnemonic: 'AddV',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2n → n',
    meaning: 'Element-wise Q16.16 addition of two vectors of n elements.',
  ),
  0x13: ScriptInstructionInfo(
    opcode: 0x13,
    category: ScriptInstructionCategory.math,
    mnemonic: 'SubV',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2n → n',
    meaning: 'Element-wise Q16.16 subtraction of two vectors of n elements.',
  ),
  0x14: ScriptInstructionInfo(
    opcode: 0x14,
    category: ScriptInstructionCategory.math,
    mnemonic: 'MulV',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2n → n',
    meaning: 'Element-wise Q16.16 multiplication of two vectors of n elements.',
  ),
  0x15: ScriptInstructionInfo(
    opcode: 0x15,
    category: ScriptInstructionCategory.math,
    mnemonic: 'DivV',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2n → n',
    meaning: 'Element-wise Q16.16 division of two vectors of n elements.',
    fault: 'OPERAND on a zero divisor element',
  ),
  0x16: ScriptInstructionInfo(
    opcode: 0x16,
    category: ScriptInstructionCategory.math,
    mnemonic: 'MinV',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2n → n',
    meaning: 'The smaller of each pair of elements.',
  ),
  0x17: ScriptInstructionInfo(
    opcode: 0x17,
    category: ScriptInstructionCategory.math,
    mnemonic: 'MaxV',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2n → n',
    meaning: 'The larger of each pair of elements.',
  ),
  // Logic (category 1).
  0x2C: ScriptInstructionInfo(
    opcode: 0x2C,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Select',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '3 → 1',
    meaning: 'Condition, value for true, value for false with the last on top.',
  ),
  0x2D: ScriptInstructionInfo(
    opcode: 0x2D,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'And',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning: 'Boolean and of the n 0 or 1 cells.',
  ),
  0x2E: ScriptInstructionInfo(
    opcode: 0x2E,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Or',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'n → 1',
    meaning: 'Boolean or of the n 0 or 1 cells.',
  ),
  0x2F: ScriptInstructionInfo(
    opcode: 0x2F,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Xor',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Boolean exclusive or.',
  ),
  0x30: ScriptInstructionInfo(
    opcode: 0x30,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Not',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: '1 for a zero cell, 0 otherwise.',
  ),
  0x31: ScriptInstructionInfo(
    opcode: 0x31,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Equal',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: '1 when the cells are equal.',
  ),
  0x32: ScriptInstructionInfo(
    opcode: 0x32,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'NotEqual',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: '1 when the cells differ.',
  ),
  0x33: ScriptInstructionInfo(
    opcode: 0x33,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Less',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Signed comparison of the two cells.',
  ),
  0x34: ScriptInstructionInfo(
    opcode: 0x34,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'LessOrEqual',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Signed comparison of the two cells.',
  ),
  0x35: ScriptInstructionInfo(
    opcode: 0x35,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'Greater',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Signed comparison of the two cells.',
  ),
  0x36: ScriptInstructionInfo(
    opcode: 0x36,
    category: ScriptInstructionCategory.logic,
    mnemonic: 'GreaterOrEqual',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Signed comparison of the two cells.',
  ),
  // Flow (category 2).
  0x40: ScriptInstructionInfo(
    opcode: 0x40,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'If',
    parameterKind: ScriptParameterKind.branchTarget,
    stackEffect: '1 → 0',
    meaning: 'Jumps to the target when the popped cell is 0.',
    fault: 'BOUNDS on a target outside the instruction-word part',
  ),
  0x41: ScriptInstructionInfo(
    opcode: 0x41,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'While',
    parameterKind: ScriptParameterKind.branchTarget,
    stackEffect: '1 → 0',
    meaning:
        'Jumps to the target when the popped cell is 0; a non-zero cell falls through into '
        'the body.',
    fault: 'BOUNDS on a target outside the instruction-word part',
  ),
  0x43: ScriptInstructionInfo(
    opcode: 0x43,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'Jump',
    parameterKind: ScriptParameterKind.branchTarget,
    stackEffect: '0 → 0',
    meaning: 'Unconditional jump.',
    fault: 'BOUNDS on a target outside the instruction-word part',
  ),
  0x44: ScriptInstructionInfo(
    opcode: 0x44,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'Call',
    parameterKind: ScriptParameterKind.branchTarget,
    stackEffect: 'in → out',
    meaning:
        'Pushes the return word on the call stack and jumps to the callee\'s entry, an '
        'instruction index of this body; the callee pops its arguments in push order and '
        'leaves out_count results, both counts the app proved.',
    fault: 'STACK on a ninth nested call; BOUNDS on a target outside the instruction-word part',
  ),
  0x45: ScriptInstructionInfo(
    opcode: 0x45,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'Return',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '0 → 0',
    meaning:
        'Pops the return word from the call stack and jumps to it, with the callee\'s results '
        'on the stack.',
    fault: 'STACK on an empty call stack',
  ),
  0x46: ScriptInstructionInfo(
    opcode: 0x46,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'Halt',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '0 → 0',
    meaning: 'The script enters Finished at this instruction.',
  ),
  0x47: ScriptInstructionInfo(
    opcode: 0x47,
    category: ScriptInstructionCategory.flow,
    mnemonic: 'CallLib',
    parameterKind: ScriptParameterKind.libraryFunction,
    stackEffect: 'in → out',
    meaning:
        'Pushes the return word on the call stack and jumps to the entry the loader resolved '
        'for the library slot and function index; the counts are that entry\'s, and the callee '
        'pops its arguments in push order and leaves out_count results.',
    fault: 'STACK on a ninth nested call',
  ),
  // Time (category 3).
  0x60: ScriptInstructionInfo(
    opcode: 0x60,
    category: ScriptInstructionCategory.time,
    mnemonic: 'Delay',
    parameterKind: ScriptParameterKind.span,
    stackEffect: '0 → 0',
    meaning:
        'Parks the script until the span has elapsed (0-65,535 ms) and yields.',
  ),
  0x61: ScriptInstructionInfo(
    opcode: 0x61,
    category: ScriptInstructionCategory.time,
    mnemonic: 'WaitUntil',
    parameterKind: ScriptParameterKind.branchTarget,
    stackEffect: '1 → 0',
    meaning:
        'Parks the script on a zero condition with the instruction pointer at the target; a '
        'non-zero condition falls through.',
    fault: 'BOUNDS on a target outside the instruction-word part',
  ),
  0x62: ScriptInstructionInfo(
    opcode: 0x62,
    category: ScriptInstructionCategory.time,
    mnemonic: 'GetTime',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '0 → 1',
    meaning: 'Pushes the millisecond counter as a signed 32-bit integer.',
  ),
  0x63: ScriptInstructionInfo(
    opcode: 0x63,
    category: ScriptInstructionCategory.time,
    mnemonic: 'Yield',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '0 → 0',
    meaning:
        'Parks the script until the next pass and does no further work in this one.',
  ),
  // Service (category 4).
  0x80: ScriptInstructionInfo(
    opcode: 0x80,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Log',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 0',
    meaning: 'Writes one log entry carrying the popped 32-bit code.',
  ),
  0x81: ScriptInstructionInfo(
    opcode: 0x81,
    category: ScriptInstructionCategory.service,
    mnemonic: 'ReadField',
    parameterKind: ScriptParameterKind.access,
    stackEffect: '0 → count',
    meaning:
        'Reads the link the parameter names into the count cells on top of the '
        'stack, the first cell deepest. No status is pushed: an address either '
        'resolves or the access faults.',
  ),
  0x82: ScriptInstructionInfo(
    opcode: 0x82,
    category: ScriptInstructionCategory.service,
    mnemonic: 'WriteField',
    parameterKind: ScriptParameterKind.access,
    stackEffect: 'count → 0',
    meaning:
        'Writes the count cells on top of the stack into the link the parameter '
        'names and pushes nothing: an address either resolves or the access '
        'faults.',
  ),
  0x84: ScriptInstructionInfo(
    opcode: 0x84,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Nop',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '0 → 0',
    meaning: 'Does nothing.',
  ),
  0x85: ScriptInstructionInfo(
    opcode: 0x85,
    category: ScriptInstructionCategory.service,
    mnemonic: 'ReadFieldForeign',
    parameterKind: ScriptParameterKind.constantOffset,
    stackEffect: 'count + 1 → count + 1',
    meaning:
        'Reads a field on another device and pushes the values then the status; the device '
        'address is the deepest of the count + 1 words it pops.',
  ),
  0x86: ScriptInstructionInfo(
    opcode: 0x86,
    category: ScriptInstructionCategory.service,
    mnemonic: 'WriteFieldForeign',
    parameterKind: ScriptParameterKind.constantOffset,
    stackEffect: 'count + 1 → 1',
    meaning:
        'Writes a field on another device and pushes the status; the device address is the '
        'deepest of the count + 1 words it pops.',
  ),
  0x87: ScriptInstructionInfo(
    opcode: 0x87,
    category: ScriptInstructionCategory.service,
    mnemonic: 'LoadScript',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning:
        'Loads a file into a slot; the file id is deeper, the slot on top, and the result is '
        'Management CID 1.',
  ),
  0x88: ScriptInstructionInfo(
    opcode: 0x88,
    category: ScriptInstructionCategory.service,
    mnemonic: 'UnloadScript',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Unloads a slot; the result is Management CID 2.',
  ),
  0x89: ScriptInstructionInfo(
    opcode: 0x89,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Start',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning:
        'Starts a slot, clearing its fault, its instruction pointer, its stack and its call '
        'depth.',
  ),
  0x8A: ScriptInstructionInfo(
    opcode: 0x8A,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Stop',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Stops a slot.',
  ),
  0x8B: ScriptInstructionInfo(
    opcode: 0x8B,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Pause',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Pauses a slot.',
  ),
  0x8C: ScriptInstructionInfo(
    opcode: 0x8C,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Resume',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Resumes a slot.',
  ),
  0x8D: ScriptInstructionInfo(
    opcode: 0x8D,
    category: ScriptInstructionCategory.service,
    mnemonic: 'Error',
    parameterKind: ScriptParameterKind.code,
    stackEffect: '0 → 0',
    meaning:
        'Writes the log entry and enters Error with the parameter as its code (its low 8 bits '
        'are the fault code).',
  ),
  0x8E: ScriptInstructionInfo(
    opcode: 0x8E,
    category: ScriptInstructionCategory.service,
    mnemonic: 'ReportInfo',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '0 → 0',
    meaning: "Logs the script's state and carries on.",
  ),
  // Render editing (Script.md, the Service rows 0x9000-0x9300). The address is three cells on
  // the stack - the buffer index, the handle and the operand word, index deepest - never a
  // parameter word, so a script can choose the buffer with a value.
  0x90: ScriptInstructionInfo(
    opcode: 0x90,
    category: ScriptInstructionCategory.service,
    mnemonic: 'RenderRead',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '3 → 1',
    meaning:
        'Reads one operand word of a render instruction; the buffer index, the handle and the '
        'word offset are popped, index deepest, and the word is pushed.',
    fault:
        'LINK when the index, the handle or the offset is not one the buffer holds',
  ),
  0x91: ScriptInstructionInfo(
    opcode: 0x91,
    category: ScriptInstructionCategory.service,
    mnemonic: 'RenderWrite',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '4 → 1',
    meaning:
        'Writes one operand word; the buffer index, the handle, the word offset and the value '
        'are popped, index deepest, and 1 is pushed. The renderer applies it as one operation.',
    fault: 'LINK on a handle or an offset the buffer does not hold',
  ),
  0x92: ScriptInstructionInfo(
    opcode: 0x92,
    category: ScriptInstructionCategory.service,
    mnemonic: 'RenderPush',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'count + 3 → 1',
    meaning:
        'Inserts an instruction behind a handle: the buffer index, the handle to insert behind '
        '(0 is the front), then count words of the instruction itself, deepest first. The new '
        'handle is pushed.',
    fault:
        'LINK on a missing handle; OPERAND when the instruction does not fit the buffer',
  ),
  0x93: ScriptInstructionInfo(
    opcode: 0x93,
    category: ScriptInstructionCategory.service,
    mnemonic: 'RenderPull',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning:
        'Removes an instruction: the buffer index and the handle are popped, and 1 is pushed when '
        'it was removed, 0 when the handle was not there.',
  ),
  // Stack (category 6).
  0xC0: ScriptInstructionInfo(
    opcode: 0xC0,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'Drop',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 0',
    meaning: 'Discards the top word, used for a status the author ignores.',
    fault: 'STACK on an empty stack',
  ),
  0xC1: ScriptInstructionInfo(
    opcode: 0xC1,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'Push',
    parameterKind: ScriptParameterKind.cellIndex,
    stackEffect: '0 → 1',
    meaning: "Pushes the cell's value.",
    fault: 'OPERAND on an index at or above CellCount',
  ),
  0xC2: ScriptInstructionInfo(
    opcode: 0xC2,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'Store',
    parameterKind: ScriptParameterKind.cellIndex,
    stackEffect: '1 → 0',
    meaning: 'Pops the value into the cell.',
    fault: 'STACK on an empty stack; OPERAND on an index at or above CellCount',
  ),
  0xC3: ScriptInstructionInfo(
    opcode: 0xC3,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'PushConst',
    parameterKind: ScriptParameterKind.constantOffset,
    stackEffect: '0 → 1',
    meaning: 'Pushes the data word at that offset in the data section.',
    fault: 'OPERAND on an offset at or above DataCount',
  ),
  0xC4: ScriptInstructionInfo(
    opcode: 0xC4,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'PushImm',
    parameterKind: ScriptParameterKind.literal,
    stackEffect: '0 → 1',
    meaning: 'Pushes the parameter word, sign-extended to 32 bits.',
  ),
  0xC5: ScriptInstructionInfo(
    opcode: 0xC5,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'Copy',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2 → 0',
    meaning:
        'Copies count cells within the cell space, from the source index the deeper of the '
        'two words it pops to the destination index on top.',
    fault: 'OPERAND on a range outside the cell space',
  ),
  0xC6: ScriptInstructionInfo(
    opcode: 0xC6,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'PushN',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '1 → count',
    meaning:
        'Pushes count consecutive cells from the index on top of the stack, the first cell '
        'deepest.',
    fault:
        'STACK on a push beyond StackDepth; OPERAND on a range outside the cell space',
  ),
  0xC7: ScriptInstructionInfo(
    opcode: 0xC7,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'PullN',
    parameterKind: ScriptParameterKind.count,
    stackEffect: 'count + 1 → 0',
    meaning:
        'Pops count words into consecutive cells from the index, which is the deepest word it '
        'pops.',
    fault: 'STACK on an empty stack; OPERAND on a range outside the cell space',
  ),
  0xC8: ScriptInstructionInfo(
    opcode: 0xC8,
    category: ScriptInstructionCategory.stack,
    mnemonic: 'CopyFromConst',
    parameterKind: ScriptParameterKind.count,
    stackEffect: '2 → 0',
    meaning:
        'Copies count data words into cells from the destination index on top of the stack, '
        'the constant offset beneath it.',
    fault: 'OPERAND on a range outside the data section or the cell space',
  ),
  // Conversion (category 7).
  0xE0: ScriptInstructionInfo(
    opcode: 0xE0,
    category: ScriptInstructionCategory.conversion,
    mnemonic: 'IntToNumber',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Index to Q16.16.',
    fault: 'TYPE on a value beyond the Q16.16 range',
  ),
  0xE1: ScriptInstructionInfo(
    opcode: 0xE1,
    category: ScriptInstructionCategory.conversion,
    mnemonic: 'NumberToInt',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: 'Q16.16 to Index, rounding toward zero.',
  ),
  0xE2: ScriptInstructionInfo(
    opcode: 0xE2,
    category: ScriptInstructionCategory.conversion,
    mnemonic: 'ToBool',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '1 → 1',
    meaning: '0 stays 0, any other cell becomes 1.',
  ),
  0xE3: ScriptInstructionInfo(
    opcode: 0xE3,
    category: ScriptInstructionCategory.conversion,
    mnemonic: 'ByteGet',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '2 → 1',
    meaning: 'Cell and byte index 0-3, pushes the byte as 0-255.',
    fault: 'OPERAND on an index above 3',
  ),
  0xE4: ScriptInstructionInfo(
    opcode: 0xE4,
    category: ScriptInstructionCategory.conversion,
    mnemonic: 'BytePut',
    parameterKind: ScriptParameterKind.none,
    stackEffect: '3 → 1',
    meaning: 'Cell, byte index and byte, pushes the edited cell.',
    fault: 'OPERAND on an index above 3',
  ),
};

/// The opcode numbers a previous format used and this one keeps reserved
/// (`Script.md:200-210`): they are refused at load, never executed, so a disassembler shows
/// them as retired rather than as an unknown byte.
const Map<int, String> _retiredOpcodes = {
  0x00: 'Set, replaced by Push, PushImm, PushConst and Store',
  0x01: 'the previous Add',
  0x02: 'the previous Subtract',
  0x03: 'the previous Multiply',
  0x04: 'the previous Divide',
  0x08: 'Neg',
  0x20: 'an expression comparison or logic operator',
  0x21: 'an expression comparison or logic operator',
  0x22: 'an expression comparison or logic operator',
  0x23: 'an expression comparison or logic operator',
  0x24: 'an expression comparison or logic operator',
  0x25: 'an expression comparison or logic operator',
  0x26: 'an expression comparison or logic operator',
  0x27: 'an expression comparison or logic operator',
  0x28: 'an expression comparison or logic operator',
  0x29: 'an expression comparison or logic operator',
  0x2A: 'an expression comparison or logic operator',
  0x2B: 'an expression comparison or logic operator',
  0x42: 'the previous loop terminator, replaced by Jump',
  0x83: 'the previous state instruction',
  0xA0: 'Compose, retired with the container symbols',
  0xA1: 'Extract, retired with the container symbols',
};

/// Properties bits of the header (`Script.md:253-260`).
///
/// Deliberately not `ScriptProperties` from `script_file.dart`: that one belongs to the
/// previous file generation, and sharing a flag word between two formats is how one of them
/// silently reinterprets the other's bits.
abstract final class ScriptImageProperties {
  static const int loadOnBoot = 1 << 0;
  static const int runOnLoad = 1 << 1;
  static const int functionLibrary = 1 << 2;

  /// Set by this format. A file without it is in the previous instruction format and is
  /// refused at load, never decoded (`Script.md:258`).
  static const int encoding = 1 << 3;

  static const int slotShift = 8;
  static const int slotMask = 0xFF << slotShift;
}

/// The header of a script image, with the offset each part of the file starts at.
class ScriptImageHeader {
  const ScriptImageHeader({
    required this.properties,
    required this.cellCount,
    required this.localCellCount,
    required this.stackDepth,
    required this.functionCount,
    required this.libraryCount,
    required this.bindingCount,
    required this.instructionCount,
    required this.dataCount,
    required this.constantFileId,
    required this.descriptionLength,
    required this.constantHash,
    required this.libraryOffset,
    required this.entryTableOffset,
    required this.codeOffset,
    required this.codeEnd,
    required this.dataOffset,
    required this.dataEnd,
    required this.bindingOffset,
    required this.descriptionOffset,
    required this.imageEnd,
  });

  final int properties;

  /// Cells of the loaded cell space, this file's own bodies and every linked one.
  final int cellCount;
  final int localCellCount;

  /// Cells the app proved across the whole call graph, 1-32.
  final int stackDepth;

  /// The header's `FunctionCount` at offset 7: entries in this file's own entry table, so a
  /// library's own functions and 0 in a script (`Script.md:248`).
  final int functionCount;
  final int libraryCount;
  final int bindingCount;

  /// This file's own instructions, 4 B each: the header's `InstructionCount`, a uint16 at
  /// offset 12 (`Script.md:246`).
  final int instructionCount;

  /// Data words in the data section.
  final int dataCount;
  final int constantFileId;
  final int descriptionLength;
  final int constantHash;

  /// Where the library table starts (the first part after the header): 32 in a script.
  final int libraryOffset;

  /// Where a library's entry table starts: directly behind the header, because a library
  /// carries no library table (`Script.md:238`). A script carries no entry table, and this is
  /// where its code would start were the library table empty.
  final int entryTableOffset;

  /// Where the instruction words start: `32 + library table`, rounded up to a 4-byte boundary
  /// (`Script.md:240`).
  final int codeOffset;

  /// The end of the code, `codeOffset + 4 x InstructionCount`.
  final int codeEnd;

  /// Where the data section starts: the code's end, rounded up to a 4-byte boundary (the
  /// padding halfword sits between them when it is not aligned).
  final int dataOffset;
  final int dataEnd;

  /// Where the binding records start (the first record after the data section).
  final int bindingOffset;

  /// Where the description block starts, or its size-0 position when there is none.
  final int descriptionOffset;

  /// Where the image ends as the header's own counts describe it.
  final int imageEnd;

  bool get isFunctionLibrary =>
      properties & ScriptImageProperties.functionLibrary != 0;

  bool get loadsOnBoot => properties & ScriptImageProperties.loadOnBoot != 0;

  bool get runsOnLoad => properties & ScriptImageProperties.runOnLoad != 0;

  /// The slot a load-on-boot script loads into (bits 8-15).
  int get slot =>
      (properties & ScriptImageProperties.slotMask) >>
      ScriptImageProperties.slotShift;
}

/// One entry of a library's entry table (`Script.md:39-48`): where a body starts and how many
/// words it takes in and leaves.
///
/// Only a library carries one. A script's local bodies are addressed by `Call`'s instruction
/// index, and their names and counts live in the description block, not in the body.
class ScriptLibraryEntry {
  const ScriptLibraryEntry({
    required this.index,
    required this.entry,
    required this.inCount,
    required this.outCount,
  });

  final int index;

  /// Instruction index of the body's first instruction, in the library's own array.
  final int entry;

  /// Words the caller pushes before the call.
  final int inCount;

  /// Words the callee leaves on the stack.
  final int outCount;
}

/// One link description from the binding part (Docs "Binding Record", settled
/// 2026-12-05): `Block u16 | Field u16 | Offset u16 | Length u16`.
///
/// A link is an address into a field's value, never a copy map: an access
/// instruction carries the link's index and a cell count, and the field, its
/// type and its length come from the block the index names.
class ScriptLink {
  const ScriptLink({
    required this.index,
    required this.block,
    required this.field,
    required this.offset,
    required this.length,
  });

  /// The index an access operand's high byte carries.
  final int index;

  /// Type (10 bits) << 6 | instance (6 bits).
  final int block;

  /// The block table's `Field&Key`: field (8 bits) << 8 | key (8 bits).
  final int field;

  /// Byte offset into the field's value: 4 per cell.
  final int offset;

  /// The bytes this link covers.
  final int length;

  /// The `BlockInfo` word the two halves make: type 10, instance 6, field 8,
  /// key 8.
  int get blockInfo => (block << 16) | field;

  /// The cells this link covers, 4 bytes each.
  int get cells => (length + 3) ~/ 4;
}

/// One decoded instruction: everything a viewer prints about it, and nothing it has to
/// recompute.
class ScriptInstruction {
  const ScriptInstruction({
    required this.index,
    required this.byteOffset,
    required this.opcodeWord,
    required this.parameterWord,
    required this.category,
    required this.mnemonic,
    required this.parameterKind,
    required this.parameterText,
    required this.rawHex,
    this.info,
    this.resolved,
    this.problem,
  });

  /// The instruction index: what a branch target, the report record's `Word` and the editor's
  /// line counter all count.
  final int index;

  /// The instruction's byte offset in the image (not the loaded copy: a linked library's body
  /// is appended in RAM, not in this file).
  final int byteOffset;

  final int opcodeWord;
  final int parameterWord;

  /// The raw parameter word under the card's name for it: the second word of the instruction,
  /// before it is read as a cell index, constant offset, branch target, count or literal.
  int get parameter => parameterWord;

  /// The category bits 7-5 name.
  final ScriptInstructionCategory category;

  /// The mnemonic, or `0xNN` when no assigned opcode has that byte.
  final String mnemonic;

  final ScriptParameterKind parameterKind;

  /// The parameter as a viewer prints it: `cell 7`, `const 3`, `-> 41`, `count 3`, `imm -5`,
  /// `span 250 ms`, `code 12`, `lib.1[3]`, `link 0, 4 cells`. Empty for an opcode with no
  /// parameter.
  final String parameterText;

  /// The instruction's two words as bytes, lowercase hex pairs.
  final String rawHex;

  /// The table row, or null for an unassigned/retired opcode.
  final ScriptInstructionInfo? info;

  /// The value the parameter names (a cell index, a constant offset, an instruction index, a
  /// literal, a count), or null when it names nothing. For `CallLib` it is the parameter word
  /// itself, the slot and index kept together.
  final int? resolved;

  /// The library slot a `CallLib` names: the parameter word's high 4 bits (`Script.md:99`).
  int get librarySlot => (parameterWord >> 12) & 0xF;

  /// The function index a `CallLib` names: the parameter word's low 12 bits.
  int get libraryFunctionIndex => parameterWord & 0xFFF;

  /// Why this instruction cannot mean what it says: a cell index past `CellCount`, a constant
  /// offset past `DataCount`, a branch target past the body, a library slot at or above
  /// `LibraryCount`, an unassigned or retired opcode. Null when the row is sound.
  final String? problem;

  /// True when the opcode byte belongs to no assigned instruction.
  bool get isUnknown => info == null;

  /// What the parameter word is: `cell index`, `constant offset`, `branch target`,
  /// `function record`, `literal`, `count`, `span`, `code` - or `no parameter`. The opcode
  /// fixes it, so this is read off the table rather than inferred from the word.
  String get parameterMeaning => parameterKind.description;

  /// True when the opcode is one a previous format used and this one keeps reserved.
  bool get isRetired =>
      info == null && _retiredOpcodes.containsKey(opcodeWord >> 8);
}

/// A decoded image: its header, its instructions, its library entry table and every problem the
/// decoder found.
class ScriptDisassembly {
  const ScriptDisassembly({
    required this.header,
    required this.imageSize,
    required this.instructions,
    required this.entries,
    required this.links,
    required this.dataWords,
    required this.problems,
  });

  final ScriptImageHeader header;

  /// Bytes of the image the decoder was handed.
  final int imageSize;

  final List<ScriptInstruction> instructions;

  /// The library's own entry table, in table order; empty for a script, which carries none.
  final List<ScriptLibraryEntry> entries;

  /// The link descriptions, in table order: what an access operand's high byte
  /// indexes.
  final List<ScriptLink> links;

  /// The data section, one 32-bit word per constant.
  final List<int> dataWords;

  /// Structural problems that do not stop a decode (a cell index past `CellCount`, a branch
  /// target past the body, a retired opcode), one sentence each, in instruction order.
  final List<String> problems;

  /// Instructions per category, for a viewer's filter.
  Map<ScriptInstructionCategory, int> get categoryCounts {
    final counts = <ScriptInstructionCategory, int>{};
    for (final instruction in instructions) {
      counts[instruction.category] = (counts[instruction.category] ?? 0) + 1;
    }
    return counts;
  }
}

/// An image this decoder will not read, with one sentence per failed check - the shape
/// `PackageRefused` uses, so a page can show every reason at once.
class ScriptImageRefused implements Exception {
  const ScriptImageRefused(this.problems);

  final List<String> problems;

  /// The refusal as one sentence.
  String get text =>
      'This file cannot be decoded as a script image: ${problems.join(' ')}';

  @override
  String toString() => text;
}

/// Reads images (Docs/Services/Script.md, "File Format").
abstract final class ScriptDisassembler {
  /// The header of [image], without decoding the body.
  ///
  /// Throws [ScriptImageRefused] when the image is too short, when it is in the previous
  /// instruction format, or when a part the header declares runs past the end of the image.
  static ScriptImageHeader readHeader(List<int> image) => _layout(image);

  /// [readHeader] without throwing: the v3 header, or null when [image] is not one.
  ///
  /// A caller that must tell the two generations apart (a page loading a stored file, an editor
  /// deciding whether a body can become a draft) asks this instead of a length: a previous-
  /// generation image can pass a length check and still be a body this format cannot decode.
  static ScriptImageHeader? tryReadHeader(List<int> image) {
    try {
      return _layout(image);
    } on ScriptImageRefused {
      return null;
    }
  }

  /// Decodes [image] into its instructions.
  ///
  /// Throws [ScriptImageRefused] rather than decoding a short body: without the words the
  /// image does not carry there is no instruction list, only a guess.
  static ScriptDisassembly disassemble(List<int> image) {
    final header = _layout(image);
    final entries = _readEntries(image, header);
    final links = <ScriptLink>[
      for (var i = 0; i < header.bindingCount; i++)
        ScriptLink(
          index: i,
          block: u16FromBytes(image, header.bindingOffset + i * scriptLinkBytes),
          field: u16FromBytes(
            image,
            header.bindingOffset + i * scriptLinkBytes + 2,
          ),
          offset: u16FromBytes(
            image,
            header.bindingOffset + i * scriptLinkBytes + 4,
          ),
          length: u16FromBytes(
            image,
            header.bindingOffset + i * scriptLinkBytes + 6,
          ),
        ),
    ];
    final dataWords = <int>[
      for (var i = 0; i < header.dataCount; i++)
        uint32FromBytes(image, header.dataOffset + i * 4),
    ];
    final problems = <String>[];
    final instructions = <ScriptInstruction>[];
    for (var index = 0; index < header.instructionCount; index++) {
      final offset = header.codeOffset + index * scriptInstructionBytes;
      final opcodeWord = u16FromBytes(image, offset);
      final parameterWord = u16FromBytes(image, offset + 2);
      final opcodeByte = (opcodeWord >> 8) & 0xFF;
      final category = ScriptInstructionCategory.ofOpcodeByte(opcodeByte);
      final info = scriptInstructionTable[opcodeByte];
      final resolution = _resolveParameter(
        info?.parameterKind ?? ScriptParameterKind.none,
        parameterWord,
        header,
      );
      final instruction = ScriptInstruction(
        index: index,
        byteOffset: offset,
        opcodeWord: opcodeWord,
        parameterWord: parameterWord,
        category: info?.category ?? category ?? ScriptInstructionCategory.math,
        mnemonic: info?.mnemonic ?? '0x${_hex2(opcodeByte)}',
        parameterKind: info?.parameterKind ?? ScriptParameterKind.none,
        parameterText: resolution.text,
        rawHex: _hexBytes(image, offset, scriptInstructionBytes),
        info: info,
        resolved: resolution.value,
        problem: info == null
            ? (_retiredOpcodes.containsKey(opcodeByte)
                  ? 'opcode 0x${_hex2(opcodeByte)} is retired (${_retiredOpcodes[opcodeByte]}); '
                        'refused at load, never executed'
                  : 'opcode 0x${_hex2(opcodeByte)} is unassigned; refused at load, never '
                        'executed')
            : resolution.problem,
      );
      instructions.add(instruction);
      // A parameter word on an opcode that takes none is not a fault (the encoder writes 0),
      // but a non-zero one means the image was not written by this format's compiler: say so
      // instead of dropping it.
      if (info != null &&
          info.parameterKind == ScriptParameterKind.none &&
          parameterWord != 0) {
        problems.add(
          'instruction $index (${info.mnemonic}): takes no parameter but its word is '
          '$parameterWord',
        );
      }
      if (instruction.problem != null) {
        problems.add(
          'instruction $index (${instruction.mnemonic}): '
          '${instruction.problem}',
        );
      }
    }
    if (header.localCellCount > header.cellCount) {
      problems.add(
        'LocalCellCount ${header.localCellCount} is above CellCount ${header.cellCount}',
      );
    }
    return ScriptDisassembly(
      header: header,
      imageSize: image.length,
      instructions: instructions,
      entries: entries,
      links: links,
      dataWords: dataWords,
      problems: problems,
    );
  }
}

/// The resolved parameter of one instruction.
class _Resolution {
  const _Resolution({this.value, this.text = '', this.problem});

  final int? value;
  final String text;
  final String? problem;
}

_Resolution _resolveParameter(
  ScriptParameterKind kind,
  int parameter,
  ScriptImageHeader header,
) {
  switch (kind) {
    case ScriptParameterKind.none:
      return const _Resolution();
    case ScriptParameterKind.cellIndex:
      return _Resolution(
        value: parameter,
        text: 'cell $parameter',
        problem: parameter >= header.cellCount
            ? 'cell $parameter is at or above CellCount ${header.cellCount}'
            : null,
      );
    case ScriptParameterKind.constantOffset:
      return _Resolution(
        value: parameter,
        text: 'const $parameter',
        problem: parameter >= header.dataCount
            ? 'constant offset $parameter is at or above DataCount ${header.dataCount}'
            : null,
      );
    case ScriptParameterKind.branchTarget:
      return _Resolution(
        value: parameter,
        text: '-> $parameter',
        problem: parameter >= header.instructionCount
            ? 'target $parameter is outside the ${header.instructionCount} instructions'
            : null,
      );
    case ScriptParameterKind.libraryFunction:
      final slot = (parameter >> 12) & 0xF;
      final index = parameter & 0xFFF;
      return _Resolution(
        value: parameter,
        text: 'lib.$slot[$index]',
        problem: slot >= header.libraryCount
            ? 'library slot $slot is at or above LibraryCount ${header.libraryCount}'
            : null,
      );
    case ScriptParameterKind.literal:
      final value = parameter >= 0x8000 ? parameter - 0x10000 : parameter;
      return _Resolution(value: value, text: 'imm $value');
    case ScriptParameterKind.count:
      return _Resolution(value: parameter, text: 'count $parameter');
    case ScriptParameterKind.span:
      return _Resolution(value: parameter, text: 'span $parameter ms');
    case ScriptParameterKind.code:
      return _Resolution(value: parameter, text: 'code $parameter');
    case ScriptParameterKind.access:
      final link = (parameter >> 8) & 0xFF;
      final cells = parameter & 0xFF;
      final problem = cells == 0
          ? 'the access moves 0 cells'
          : link >= header.bindingCount
          ? 'link $link is at or above BindingCount ${header.bindingCount}'
          : null;
      return _Resolution(
        value: parameter,
        text: 'link $link, $cells cell${cells == 1 ? '' : 's'}',
        problem: problem,
      );
  }
}

/// The header and part offsets of [image], or a refusal naming what runs past the end.
ScriptImageHeader _layout(List<int> image) {
  if (image.length < scriptImageHeaderSize) {
    throw ScriptImageRefused([
      'the file is ${image.length} B, shorter than the $scriptImageHeaderSize-byte header',
    ]);
  }
  final properties = u16FromBytes(image, 0);
  if (properties & ScriptImageProperties.encoding == 0) {
    throw const ScriptImageRefused([
      'Properties bit 3 (encoding) is clear, so the file is in the previous instruction '
          'format: it is refused at load and there is no bytecode to decode',
    ]);
  }
  final cellCount = u16FromBytes(image, 2);
  final localCellCount = u16FromBytes(image, 4);
  final stackDepth = image[6];
  final functionCount = image[7];
  final reserved8 = image[8];
  final libraryCount = image[9];
  final bindingCount = image[10];
  final instructionCount = u16FromBytes(image, 12);
  final reserved16 = u16FromBytes(image, 14);
  final dataCount = u16FromBytes(image, 16);
  final constantFileId = u16FromBytes(image, 18);
  final descriptionLength = uint32FromBytes(image, 20);
  final constantHash = uint32FromBytes(image, 24);
  final isLibrary = properties & ScriptImageProperties.functionLibrary != 0;

  // The two fields this layout removed. A file that still carries them is the previous
  // link layout - the one that put function records between the library table and the code -
  // and reading it with these offsets would decode the records as instructions. Refuse it by
  // name instead (`Script.md:248`, `:270`).
  if (reserved8 != 0) {
    throw ScriptImageRefused([
      'the header Reserved field at offset 8 is $reserved8, and this format keeps it 0: a file '
          'in the previous link layout carries LocalFunctionCount there, so it cannot be read '
          'with these offsets',
    ]);
  }
  if (!isLibrary && functionCount != 0) {
    throw ScriptImageRefused([
      'the header states FunctionCount $functionCount at offset 7 for a script, and a script '
          'carries no entry table: a file in the previous link layout has function records '
          'there, so it cannot be read with these offsets',
    ]);
  }
  if (isLibrary && libraryCount != 0) {
    throw ScriptImageRefused([
      'the header states LibraryCount $libraryCount at offset 9 for a function library, and a '
          'library carries no library table (`Script.md:270`); such a file is refused at load',
    ]);
  }
  if (libraryCount > 16) {
    throw ScriptImageRefused([
      'the header states LibraryCount $libraryCount at offset 9, above the 16 a CallLib\'s '
          '4-bit slot addresses (`Script.md:270`)',
    ]);
  }
  if (descriptionLength > 0 && descriptionLength < 4) {
    throw ScriptImageRefused([
      'DescriptionLength $descriptionLength at offset 20 is 1-3 bytes, too short for the '
          'description block\'s 4-byte hash (`Script.md:272`)',
    ]);
  }

  final libraryOffset = scriptImageHeaderSize;
  final libraryTableBytes = isLibrary ? 0 : libraryCount * 2;
  final entryTableOffset = libraryOffset + libraryTableBytes;
  final entryTableBytes = isLibrary ? functionCount * scriptEntryBytes : 0;
  final codeOffset = align4(entryTableOffset + entryTableBytes);
  final codeEnd = codeOffset + instructionCount * scriptInstructionBytes;
  final dataOffset = align4(codeEnd);
  final dataEnd = dataOffset + dataCount * 4;
  final bindingOffset = dataEnd;
  final descriptionOffset = bindingOffset + bindingCount * scriptLinkBytes;
  final imageEnd = descriptionOffset + descriptionLength;

  // Every part the counts imply must be inside the file, in the order the parts sit
  // (`Script.md:227`): a body that runs past the end is refused here, before any instruction
  // is decoded.
  final parts = <(String, int)>[
    ('library table', entryTableOffset),
    ('entry table', codeOffset),
    ('instruction words', codeEnd),
    ('data section', dataEnd),
    ('link descriptions', descriptionOffset),
    ('description block', imageEnd),
  ];
  for (final (name, end) in parts) {
    if (end > image.length) {
      throw ScriptImageRefused([
        'the $name runs past the end of the image: the header needs $end B, the file is '
            '${image.length} B',
      ]);
    }
  }
  // A non-zero Reserved is a header this format never writes (`Script.md:265`), the same kind
  // of inconsistency a part table that runs past the file is: say so rather than decode a body
  // whose position the header cannot be trusted to state.
  if (reserved16 != 0) {
    throw ScriptImageRefused([
      'the header Reserved field at offset 14 is $reserved16, and this format keeps it 0',
    ]);
  }
  return ScriptImageHeader(
    properties: properties,
    cellCount: cellCount,
    localCellCount: localCellCount,
    stackDepth: stackDepth,
    functionCount: functionCount,
    libraryCount: libraryCount,
    bindingCount: bindingCount,
    instructionCount: instructionCount,
    dataCount: dataCount,
    constantFileId: constantFileId,
    descriptionLength: descriptionLength,
    constantHash: constantHash,
    libraryOffset: libraryOffset,
    entryTableOffset: entryTableOffset,
    codeOffset: codeOffset,
    codeEnd: codeEnd,
    dataOffset: dataOffset,
    dataEnd: dataEnd,
    bindingOffset: bindingOffset,
    descriptionOffset: descriptionOffset,
    imageEnd: imageEnd,
  );
}

/// A library's entry table, `FunctionCount` entries of 4 bytes each (`Script.md:238`); empty for
/// a script.
List<ScriptLibraryEntry> _readEntries(
  List<int> image,
  ScriptImageHeader header,
) => [
  for (var i = 0; i < header.functionCount; i++)
    ScriptLibraryEntry(
      index: i,
      entry: u16FromBytes(image, header.entryTableOffset + i * scriptEntryBytes),
      inCount: image[header.entryTableOffset + i * scriptEntryBytes + 2],
      outCount: image[header.entryTableOffset + i * scriptEntryBytes + 3],
    ),
];

String _hex2(int value) => value.toRadixString(16).padLeft(2, '0');

String _hexBytes(List<int> bytes, int offset, int length) =>
    [for (var i = 0; i < length; i++) _hex2(bytes[offset + i])].join(' ');
