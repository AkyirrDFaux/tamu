/// The script image emitter: source to the complete `SCR` image
/// (Docs/Services/Script.md "File Format", "Instruction Encoding",
/// "Instruction Set").
///
/// The device runs a script as a 32-byte header followed by its library table,
/// its code, its data section, its binding records and, optionally, its
/// description block (`Script.md:226-240`). A function library runs a header, its
/// own entry table and code, and carries no library table. This module is the
/// only writer of that image: `script_disassembler.dart` is its reader, and the
/// two share the one instruction table, so an opcode's meaning is stated once.
///
/// Five rules shape it:
///
///  * **The counts are the layout.** The header's counts place every part, and
///    `InstructionCount` counts whole 4-byte instructions - an opcode word and a
///    parameter word - never words (`Script.md:93`, `:246`). Every part behind
///    the code is a whole number of 4-byte units, so no padding falls between
///    them; the header and the library table run together, and the one padding
///    lands before the code (`Script.md:227`).
///  * **Operands are taken as given.** Cell allocation, frame overlay, stack
///    depth proofs, `Yield` insertion and n-ary/vector lowering belong to the
///    compile step, not here: a `Push` of cell 40 in an 8-cell file is written as
///    the caller gave it, and the load refuses it if the program is wrong. What
///    THIS module refuses is a source the format cannot state - a body above
///    65,535 instructions, a data section above 65,535 words, a table above its
///    uint8 header field, a literal outside the immediate's range, a binding that
///    cannot resolve against the cell space.
///  * **A refusal is named, never a panic.** Every refusal is a
///    [ScriptEmitRefused] carrying the loader's own code (`SCRIPT_REFUSE_*`) and
///    the offending item, the shape a load refusal has, so a page can show it the
///    way it shows a `LoadFailed` slot.
///  * **Both hashes are one function.** The description block's `BodyHash`
///    covers the file's bytes from offset 0 through the last binding record, and
///    the header's `ConstantHash` covers the whole constant file; both are
///    CRC-32/ISO-HDLC, the function [Bootloader.crc32] computes
///    (`Script.md:284`).
///  * **Nothing is guessed.** Where the spec is silent the source carries the
///    number: a library entry's `entry` and `in_count`/`out_count`, a binding's
///    declared type and size, a cell count and a stack depth are the app's
///    figures, written as they are given.
library;

import 'dart:typed_data';

import 'bootloader.dart' show Bootloader;
import 'script_description.dart';
import 'script_disassembler.dart';
import 'types.dart' show align4;

/// Bytes of a binding record (`Script.md:306-316`): 11 of fields, one reserved.
const int scriptBindingRecordBytes = 12;

/// The largest file id a script may name: a `SCR_XXX`/`CON_XXX` id is in
/// 0x000-0xFFF (`Script.md:3`, `:249`).
const int scriptMaxFileId = 0xFFF;

/// `SCR_CELL_BUDGET`: the cell budget the app checks a compile against
/// (`Script.md:14`). A chosen limit, not one the format derives.
const int scriptCellBudget = 4096;

/// `SCRIPT_STACK_CELLS`: the cells a loaded script's stack has, and therefore
/// the range `StackDepth` must lie in - 1 to 32, since a file that declares 0 or
/// more is refused at load (`Script.md:34`).
const int scriptStackCellLimit = 32;

/// The largest data section a `uint16` `DataCount` can state (`Script.md:248`).
const int scriptMaxDataWords = 0xFFFF;

/// The `ConstantFileId` of a file that shares no constant file
/// (`Script.md:249`).
const int scriptNoConstantFile = 0xFFFF;

/// The loader's refusal codes (`Script.md:320-338`), as the emitter uses them.
///
/// The emitter answers in the loader's own vocabulary on purpose: a compile that
/// produces something the device would refuse is refused here, by the same name
/// and with the same item, so the app never writes a file it knows will not load.
/// The names are the service doc's; the app's registry of them lives here because
/// this is the only surface that produces one today.
abstract final class ScriptRefusalCode {
  /// The script loaded: never a refusal.
  static const int none = 0;

  /// The file id is outside the file table, or no such file exists.
  static const int id = 1;

  /// The header is short, or a part it declares lies outside the file.
  static const int header = 2;

  /// Properties bit 3 is clear, or an opcode is unassigned.
  static const int encoding = 3;

  /// The named slot already holds a loaded script.
  static const int occupied = 4;

  /// `StackDepth` is out of range, or `CellCount` is above the cell budget.
  static const int stack = 5;

  /// A library file in the table is absent.
  static const int library = 6;

  /// A branch target or a function entry lies outside the instruction part.
  static const int target = 7;

  /// A cell index, constant offset, record index or immediate is out of space.
  static const int operand = 8;

  /// `ConstantFileId` names a constant file that is not present.
  static const int constant = 9;

  /// The constant file's bytes do not hash to `ConstantHash`.
  static const int constantHash = 10;

  /// A binding's block field is absent, or it names a read-only field.
  static const int binding = 12;

  /// A binding's declared type or size does not match its field.
  static const int bindingType = 13;

  /// A loaded part cannot be allocated.
  static const int memory = 14;

  /// Code -> name, in the service doc's numbering, the reserved codes included.
  static const Map<int, String> names = {
    none: 'SCRIPT_REFUSE_NONE',
    id: 'SCRIPT_REFUSE_ID',
    header: 'SCRIPT_REFUSE_HEADER',
    encoding: 'SCRIPT_REFUSE_ENCODING',
    occupied: 'SCRIPT_REFUSE_OCCUPIED',
    stack: 'SCRIPT_REFUSE_STACK',
    library: 'SCRIPT_REFUSE_LIBRARY',
    target: 'SCRIPT_REFUSE_TARGET',
    operand: 'SCRIPT_REFUSE_OPERAND',
    constant: 'SCRIPT_REFUSE_CONSTANT',
    constantHash: 'SCRIPT_REFUSE_CONSTANT_HASH',
    binding: 'SCRIPT_REFUSE_BINDING',
    bindingType: 'SCRIPT_REFUSE_BINDING_TYPE',
    memory: 'SCRIPT_REFUSE_MEMORY',
  };

  /// The name of [code]; a code outside the registry is still named as text.
  static String name(int code) => names[code] ?? 'Unnamed refusal $code';
}

/// A source the emitter will not write, with the loader's code and the offending
/// item (`Script.md:318-353`).
///
/// The item is a `uint16`, because the loader's record is; a value that does not
/// fit one (a literal above 32,767, a negative count) is carried truncated and
/// named in full in [problem], which is the sentence a page shows.
class ScriptEmitRefused implements Exception {
  const ScriptEmitRefused({
    required this.code,
    required int item,
    required this.problem,
  }) : item = item & 0xFFFF;

  /// The `SCRIPT_REFUSE_*` code the device would answer with.
  final int code;

  /// The offending item, as the loader's record carries it.
  final int item;

  /// One sentence naming the offending thing.
  final String problem;

  /// The code's name, e.g. `SCRIPT_REFUSE_STACK`.
  String get codeName => ScriptRefusalCode.name(code);

  /// The refusal as one sentence.
  String get text => 'This script cannot be emitted: $codeName ($code) with item '
      '$item - $problem';

  @override
  String toString() => text;
}

/// One instruction of a source: its opcode byte and its parameter word
/// (`Script.md:93`).
class ScriptSourceInstruction {
  /// An instruction whose opcode byte is [opcode] - `0xC1` for `Push` - and
  /// whose parameter word is [parameter].
  const ScriptSourceInstruction(this.opcode, [this.parameter = 0]);

  /// The instruction a mnemonic names, e.g. `named('Add', 4)`.
  ///
  /// Throws [ArgumentError] when no assigned instruction has that mnemonic: that
  /// is a bug in the caller, not a source the emitter refuses.
  factory ScriptSourceInstruction.named(String mnemonic, [int parameter = 0]) {
    final opcode = scriptOpcodeOfMnemonic(mnemonic);
    if (opcode == null) {
      throw ArgumentError.value(
        mnemonic,
        'mnemonic',
        'no assigned instruction of this format has this mnemonic',
      );
    }
    return ScriptSourceInstruction(opcode, parameter);
  }

  /// The opcode byte: the category in bits 7-5 and the instruction number in
  /// bits 4-0 (`Script.md:105`).
  final int opcode;

  /// The parameter word: a cell index, constant offset, branch target (or a
  /// `Call`'s callee entry), a library slot and function index, literal, count,
  /// span or code, as the opcode fixes it.
  final int parameter;

  /// The opcode word: the opcode byte in bits 15-8 and zero in bits 7-0.
  int get opcodeWord => (opcode & 0xFF) << 8;

  /// The instruction table's row, or null for an unassigned or retired opcode.
  ScriptInstructionInfo? get info => scriptInstructionTable[opcode & 0xFF];

  /// The mnemonic, or `0xNN` for an opcode with no table row.
  String get label => info?.mnemonic ?? '0x${_hex2(opcode)}';
}

/// The opcode byte a mnemonic names, or null when this format has no instruction
/// with that mnemonic.
///
/// The one table is `scriptInstructionTable`, so the emitter and the
/// disassembler cannot disagree about what an opcode means.
int? scriptOpcodeOfMnemonic(String mnemonic) {
  for (final info in scriptInstructionTable.values) {
    if (info.mnemonic == mnemonic) return info.opcode;
  }
  return null;
}

/// What a binding does (`Script.md:313`): 0 reads the field into the cells, 1
/// writes the cells into the field.
enum ScriptBindingKind {
  /// The field's cells are copied into the bound cells before the dispatch.
  read(0),

  /// The bound cells are copied into the field after the dispatch.
  write(1);

  const ScriptBindingKind(this.code);

  /// The byte the record's Kind field carries.
  final int code;
}

/// One binding record: a block field and the cell range that mirrors it
/// (`Script.md:306-317`).
///
/// The declared `type` and `size` are the compile-time view the device compares
/// with the field's own metadata at load, so they are the app's figures and are
/// written as given - this module never derives them.
class ScriptSourceBinding {
  const ScriptSourceBinding({
    required this.target,
    required this.cell,
    required this.type,
    required this.size,
    this.kind = ScriptBindingKind.read,
    this.flags = 0,
  });

  /// The field's `BlockInfo` word: type 10 bits, instance 6, field 8, key 8.
  final int target;

  /// The first cell of the range.
  final int cell;

  /// The declared type, a `uint16` - the `DataType` the app compiled against.
  final int type;

  /// The declared size, a `uint8`: the length of the range, at least 1.
  final int size;

  /// Whether the binding reads the field into the cells or writes them into it.
  final ScriptBindingKind kind;

  /// The `ValueInfo` word's flags byte.
  final int flags;

  /// The record's `ValueInfo` word: type 16 bits, size 8, flags 8
  /// (`Script.md:315`).
  int get valueInfo =>
      (type & 0xFFFF) | ((size & 0xFF) << 16) | ((flags & 0xFF) << 24);
}

/// One entry of a library's entry table (`Script.md:39-48`): where its body
/// starts and how many words it takes in and leaves.
///
/// Only a library carries one. A script's local bodies are addressed by the
/// instruction index a `Call` carries, and their names and counts live in the
/// description block, so a script's entry table is empty and its
/// `FunctionCount` is 0 (`Script.md:238`, `:248`).
class ScriptSourceEntry {
  const ScriptSourceEntry({
    required this.entry,
    this.inCount = 0,
    this.outCount = 0,
  });

  /// Instruction index of the body's first instruction, in the library's own
  /// array.
  final int entry;

  /// Words the caller pushes before the call, a `uint8`.
  final int inCount;

  /// Words the callee leaves on the stack, a `uint8`.
  final int outCount;
}

/// The description block a compile writes (`Script.md:276-284`).
///
/// The block's first four bytes are its `BodyHash`, which the emitter computes
/// over the file through its last binding record; everything behind it is the
/// app's payload, which the device treats as opaque.
class ScriptSourceDescription {
  /// A block whose payload is [ScriptDescription.encodePayload] of [entries].
  const ScriptSourceDescription.entries(
    List<ScriptDescriptionEntry> this.entries,
  ) : payload = null;

  /// A block whose payload is given verbatim. An empty list writes a block of
  /// exactly its 4-byte hash.
  const ScriptSourceDescription.payload(List<int> this.payload) : entries = null;

  /// The names and struct view to encode, when the payload is built from them.
  final List<ScriptDescriptionEntry>? entries;

  /// The payload bytes, when it is given verbatim.
  final List<int>? payload;

  /// The block's payload, without the four-byte hash in front of it.
  List<int> encode() =>
      payload ?? ScriptDescription.encodePayload(entries ?? const []);
}

/// A parsed script: everything the image carries, and nothing the compile step
/// derives.
///
/// The counts are the app's: `cellCount` covers this file's own bodies and every
/// linked one, `localCellCount` this file's own, and `stackDepth` the depth the
/// app proved across the whole call graph. Nothing here is computed from the
/// instructions, because allocating cells and proving the depth is the compile
/// step's work, not the encoder's.
class ScriptSource {
  const ScriptSource({
    required this.cellCount,
    required this.localCellCount,
    required this.stackDepth,
    this.instructions = const [],
    this.constants = const [],
    this.entryTable = const [],
    this.bindings = const [],
    this.libraries = const [],
    this.loadOnBoot = false,
    this.runOnLoad = false,
    this.functionLibrary = false,
    this.slot = 0,
    this.constantFileId = scriptNoConstantFile,
    this.constantFile,
    this.description,
  });

  /// Cells of the loaded cell space, this file's own bodies and every linked
  /// one (`Script.md:238`).
  final int cellCount;

  /// Cells of this file's own bodies (`Script.md:239`).
  final int localCellCount;

  /// Cells the app proved across the whole call graph, 1-32 (`Script.md:240`).
  final int stackDepth;

  /// The body, in instruction order: each a 4-byte instruction.
  final List<ScriptSourceInstruction> instructions;

  /// The data section, one 32-bit data word per constant, in offset order.
  final List<int> constants;

  /// The entry table: a library's own functions, in table order (`Script.md:238`).
  /// Empty for a script, which carries none.
  final List<ScriptSourceEntry> entryTable;

  /// The binding records, in table order.
  final List<ScriptSourceBinding> bindings;

  /// File ids of the linked bodies, in link order.
  final List<int> libraries;

  /// Properties bit 0: load at boot into the declared slot (`Script.md:256`).
  final bool loadOnBoot;

  /// Properties bit 1: run as soon as it is loaded (`Script.md:257`).
  final bool runOnLoad;

  /// Properties bit 2: the file is a function library, not a script
  /// (`Script.md:258`).
  final bool functionLibrary;

  /// Properties bits 8-15: the slot a load-on-boot script loads into.
  final int slot;

  /// The device-scope constant file the script shares, or
  /// [scriptNoConstantFile] when it shares none (`Script.md:249`).
  final int constantFileId;

  /// The constant file's bytes, whose CRC-32 becomes the header's
  /// `ConstantHash`; required whenever an id is named.
  final List<int>? constantFile;

  /// The description block, or null when the file carries none.
  final ScriptSourceDescription? description;
}

/// Writes script images (Docs/Services/Script.md, "File Format").
abstract final class ScriptEmitter {
  /// The complete `SCR` image [source] describes.
  ///
  /// Throws [ScriptEmitRefused] when the source cannot be stated as one: the
  /// counts the header declares must fit their fields, every instruction's
  /// opcode must be one this format assigns, every parameter must fit its
  /// space's width, and every table must fit its own count. The checks run in
  /// this order - header counts, table counts, instructions, the entry table,
  /// bindings, constant file - and the first failure is the refusal.
  static Uint8List emit(ScriptSource source) {
    _checkHeader(source);
    _checkTables(source);
    for (var index = 0; index < source.instructions.length; index++) {
      _checkInstruction(source, index);
    }
    for (var index = 0; index < source.entryTable.length; index++) {
      _checkEntry(source, index);
    }
    for (var index = 0; index < source.bindings.length; index++) {
      _checkBinding(source, index);
    }
    final constantHash = _constantHash(source);

    final payload = source.description?.encode();
    final descriptionLength = payload == null ? 0 : 4 + payload.length;

    // A script runs header, library table, code; a library runs header, entry
    // table, code (`Script.md:227`, `:238`). Only the library table is an odd
    // number of bytes, so the one padding lands before the code only when a
    // script links an odd number of libraries; behind the code every part is a
    // whole number of 4-byte units.
    final libraryOffset = scriptImageHeaderSize;
    final libraryTableBytes = source.functionLibrary
        ? 0
        : source.libraries.length * 2;
    final entryTableOffset = libraryOffset + libraryTableBytes;
    final entryTableBytes = source.functionLibrary
        ? source.entryTable.length * scriptEntryBytes
        : 0;
    final codeOffset = align4(entryTableOffset + entryTableBytes);
    final codeEnd =
        codeOffset + source.instructions.length * scriptInstructionBytes;
    final dataOffset = align4(codeEnd);
    final dataEnd = dataOffset + source.constants.length * 4;
    final bindingOffset = dataEnd;
    final descriptionOffset =
        bindingOffset + source.bindings.length * scriptBindingRecordBytes;
    final image = Uint8List(descriptionOffset + descriptionLength);

    final properties =
        ScriptImageProperties.encoding |
        (source.loadOnBoot ? ScriptImageProperties.loadOnBoot : 0) |
        (source.runOnLoad ? ScriptImageProperties.runOnLoad : 0) |
        (source.functionLibrary ? ScriptImageProperties.functionLibrary : 0) |
        (source.slot << ScriptImageProperties.slotShift);

    _u16(image, 0, properties);
    _u16(image, 2, source.cellCount);
    _u16(image, 4, source.localCellCount);
    image[6] = source.stackDepth;
    // FunctionCount is the library's own entry count and 0 in a script; offset 8
    // is Reserved, which the previous link layout used for LocalFunctionCount.
    image[7] = source.functionLibrary ? source.entryTable.length : 0;
    image[8] = 0; // Reserved
    image[9] = source.functionLibrary ? 0 : source.libraries.length;
    image[10] = source.bindings.length;
    image[11] = 0; // Reserved
    _u16(image, 12, source.instructions.length);
    _u16(image, 14, 0); // Reserved
    _u16(image, 16, source.constants.length);
    _u16(image, 18, source.constantFileId);
    _u32(image, 20, descriptionLength);
    _u32(image, 24, constantHash);
    _u32(image, 28, 0); // Reserved

    if (!source.functionLibrary) {
      for (var index = 0; index < source.libraries.length; index++) {
        _u16(image, libraryOffset + index * 2, source.libraries[index]);
      }
    }
    if (source.functionLibrary) {
      for (var index = 0; index < source.entryTable.length; index++) {
        final entry = source.entryTable[index];
        final at = entryTableOffset + index * scriptEntryBytes;
        _u16(image, at, entry.entry);
        image[at + 2] = entry.inCount;
        image[at + 3] = entry.outCount;
      }
    }
    for (var index = 0; index < source.instructions.length; index++) {
      final instruction = source.instructions[index];
      final at = codeOffset + index * scriptInstructionBytes;
      _u16(image, at, instruction.opcodeWord);
      _u16(image, at + 2, instruction.parameter);
    }
    for (var index = 0; index < source.constants.length; index++) {
      _u32(image, dataOffset + index * 4, source.constants[index]);
    }
    for (var index = 0; index < source.bindings.length; index++) {
      final binding = source.bindings[index];
      final at = bindingOffset + index * scriptBindingRecordBytes;
      _u32(image, at, binding.target);
      _u16(image, at + 4, binding.cell);
      image[at + 6] = binding.kind.code;
      image[at + 7] = 0; // Reserved
      _u32(image, at + 8, binding.valueInfo);
    }
    if (payload != null) {
      // The hash covers the file through its last binding record, which is
      // where the block starts (`Script.md:278`).
      _u32(image, descriptionOffset, Bootloader.crc32(
        image.sublist(0, descriptionOffset),
      ));
      image.setRange(descriptionOffset + 4, image.length, payload);
    }
    return image;
  }

  /// The header's own counts, each against the range its field states.
  static void _checkHeader(ScriptSource source) {
    if (source.cellCount < 0 || source.cellCount > scriptCellBudget) {
      _refuse(
        ScriptRefusalCode.stack,
        source.cellCount,
        'CellCount ${source.cellCount} is outside 0-$scriptCellBudget cells, '
            'the SCR_CELL_BUDGET the app checks a compile against',
      );
    }
    if (source.localCellCount < 0 ||
        source.localCellCount > source.cellCount) {
      _refuse(
        ScriptRefusalCode.stack,
        source.localCellCount,
        'LocalCellCount ${source.localCellCount} is above CellCount '
            '${source.cellCount}',
      );
    }
    if (source.stackDepth < 1 || source.stackDepth > scriptStackCellLimit) {
      _refuse(
        ScriptRefusalCode.stack,
        source.stackDepth,
        'StackDepth ${source.stackDepth} is outside 1-$scriptStackCellLimit, the '
            'range a loaded script\'s stack allows',
      );
    }
    if (source.slot < 0 || source.slot > 0xFF) {
      _refuse(
        ScriptRefusalCode.operand,
        source.slot,
        'slot ${source.slot} is outside 0-255, the Properties bits 8-15 a '
            'load-on-boot script names',
      );
    }
  }

  /// The table counts, each against its header field or the format's limit.
  static void _checkTables(ScriptSource source) {
    if (source.instructions.length > scriptMaxInstructions) {
      _refuse(
        ScriptRefusalCode.memory,
        0xFFFF,
        'the body is ${source.instructions.length} instructions, above the '
            '$scriptMaxInstructions a uint16 InstructionCount can state - 256 KB '
            'at 4 B each',
      );
    }
    if (source.constants.length > scriptMaxDataWords) {
      _refuse(
        ScriptRefusalCode.memory,
        0xFFFF,
        'the data section is ${source.constants.length} words, above the '
            '$scriptMaxDataWords a uint16 DataCount can state',
      );
    }
    _checkTableField(source.bindings.length, 'BindingCount');
    if (source.functionLibrary) {
      // A library's entry table is its `FunctionCount` (`Script.md:238`), and
      // linking is one level deep: a library names no library and declares no
      // binding records (`Script.md:282`).
      _checkTableField(source.entryTable.length, 'FunctionCount');
      if (source.libraries.isNotEmpty) {
        _refuse(
          ScriptRefusalCode.header,
          source.libraries.first,
          'the source is a function library and names ${source.libraries.length} '
              'librar${source.libraries.length == 1 ? 'y' : 'ies'}; linking is one '
              'level deep, so a library carries no library table',
        );
      }
      if (source.bindings.isNotEmpty) {
        _refuse(
          ScriptRefusalCode.header,
          source.bindings.length,
          'the source is a function library and declares '
              '${source.bindings.length} binding record(s); a binding is a script\'s '
              'own block I/O and a library declares none',
        );
      }
    } else if (source.entryTable.isNotEmpty) {
      // A script carries no entry table: its `Call` names an instruction index
      // and its local functions live in the description block (`Script.md:248`).
      _refuse(
        ScriptRefusalCode.header,
        source.entryTable.length,
        'the source is a script and carries ${source.entryTable.length} entry '
            'table entr${source.entryTable.length == 1 ? 'y' : 'ies'}: a script '
            'carries no entry table and states 0 in FunctionCount, recording its '
            'local functions in the description block',
      );
    }
    _checkTableField(source.libraries.length, 'LibraryCount');
    if (source.libraries.length > 16) {
      _refuse(
        ScriptRefusalCode.header,
        source.libraries.length,
        'the source links ${source.libraries.length} libraries, above the 16 a '
            'CallLib\'s 4-bit slot addresses',
      );
    }
    for (final id in source.libraries) {
      if (id < 0 || id > scriptMaxFileId) {
        _refuse(
          ScriptRefusalCode.id,
          id,
          'library file id $id is outside 0x000-0xFFF',
        );
      }
    }
  }

  /// A count that a `uint8` header field states.
  static void _checkTableField(int count, String field) {
    if (count > 0xFF) {
      _refuse(
        ScriptRefusalCode.header,
        count,
        '$field $count does not fit the header\'s uint8 field, which states '
            '0-255',
      );
    }
  }

  /// One instruction: an assigned opcode, and a parameter its space holds.
  static void _checkInstruction(ScriptSource source, int index) {
    final instruction = source.instructions[index];
    final info = instruction.info;
    if (info == null) {
      throw ScriptEmitRefused(
        code: ScriptRefusalCode.encoding,
        item: index,
        problem:
            'instruction $index carries opcode 0x${_hex2(instruction.opcode)}, '
            'which is not an assigned instruction of this format: a retired or '
            'unassigned opcode is refused at load, never executed',
      );
    }
    final parameter = instruction.parameter;
    if (parameter < -0x8000 || parameter > 0xFFFF) {
      _refuse(
        ScriptRefusalCode.operand,
        parameter,
        'instruction $index (${info.mnemonic}) carries parameter $parameter, '
            'which does not fit the 16-bit parameter word',
      );
    }
    switch (info.parameterKind) {
      case ScriptParameterKind.none:
        if (parameter != 0) {
          _refuse(
            ScriptRefusalCode.operand,
            parameter,
            'instruction $index (${info.mnemonic}) takes no parameter, and this '
                'format writes 0 in that word; the source carries $parameter',
          );
        }
      case ScriptParameterKind.literal:
        if (parameter < -0x8000 || parameter > 0x7FFF) {
          _refuse(
            ScriptRefusalCode.operand,
            parameter,
            'instruction $index (${info.mnemonic}) carries literal $parameter, '
                'outside -32,768 to 32,767: a wider value is a constant in the '
                'data section, not an immediate',
          );
        }
      case ScriptParameterKind.count:
        if (_isNaryFold(info.opcode) && parameter < 2) {
          _refuse(
            ScriptRefusalCode.operand,
            parameter,
            'instruction $index (${info.mnemonic}) folds $parameter cells: an '
                'n-ary operation the app emits takes at least 2',
          );
        }
      case ScriptParameterKind.cellIndex:
      case ScriptParameterKind.constantOffset:
      case ScriptParameterKind.branchTarget:
      case ScriptParameterKind.libraryFunction:
      case ScriptParameterKind.span:
      case ScriptParameterKind.code:
        if (parameter < 0) {
          _refuse(
            ScriptRefusalCode.operand,
            parameter,
            'instruction $index (${info.mnemonic}) carries a negative '
                '${info.parameterKind.description} ($parameter)',
          );
        }
    }
  }

  /// One entry of a library's entry table: each field inside the width it is written in.
  static void _checkEntry(ScriptSource source, int index) {
    final entry = source.entryTable[index];
    if (entry.entry < 0 || entry.entry > 0xFFFF) {
      _refuse(
        ScriptRefusalCode.operand,
        entry.entry,
        'entry $index has entry ${entry.entry}, which does not fit its uint16 field',
      );
    }
    _checkByte(entry.inCount, 'entry $index has in_count');
    _checkByte(entry.outCount, 'entry $index has out_count');
  }

  /// One binding record: a `BlockInfo` target, a cell range that resolves, and
  /// a declared type and size the `ValueInfo` word holds.
  static void _checkBinding(ScriptSource source, int index) {
    final binding = source.bindings[index];
    if (binding.target < 0 || binding.target > 0xFFFFFFFF) {
      _refuse(
        ScriptRefusalCode.binding,
        index,
        'binding $index names target ${binding.target}, which is not a 32-bit '
            'BlockInfo word',
      );
    }
    if (binding.cell < 0 || binding.cell > 0xFFFF) {
      _refuse(
        ScriptRefusalCode.binding,
        index,
        'binding $index names first cell ${binding.cell}, which does not fit '
            'the record\'s uint16 Cell field',
      );
    }
    if (binding.cell >= source.cellCount) {
      _refuse(
        ScriptRefusalCode.binding,
        index,
        'binding $index names first cell ${binding.cell}, at or above CellCount '
            '${source.cellCount}: the range cannot resolve against this file\'s '
            'cell space',
      );
    }
    if (binding.size < 1 || binding.size > 0xFF) {
      _refuse(
        ScriptRefusalCode.binding,
        index,
        'binding $index declares size ${binding.size}, outside the 1-255 its '
            'uint8 field states',
      );
    }
    if (binding.type < 0 || binding.type > 0xFFFF) {
      _refuse(
        ScriptRefusalCode.bindingType,
        index,
        'binding $index declares type ${binding.type}, which does not fit the '
            'uint16 its ValueInfo word holds',
      );
    }
    _checkByte(binding.flags, 'binding $index has flags');
  }

  /// A `uint8` field's value.
  static void _checkByte(int value, String what) {
    if (value < 0 || value > 0xFF) {
      _refuse(
        ScriptRefusalCode.operand,
        value,
        '$what $value, which does not fit its uint8 field',
      );
    }
  }

  /// The header's `ConstantHash`: the CRC-32 of the constant file the header
  /// names, or 0 when it names none (`Script.md:251`, `:288`).
  static int _constantHash(ScriptSource source) {
    final id = source.constantFileId;
    final file = source.constantFile;
    if (id == scriptNoConstantFile) {
      if (file != null) {
        _refuse(
          ScriptRefusalCode.header,
          id,
          'the source carries ${file.length} B of constant file but '
              'ConstantFileId is 0xFFFF, which states that it shares none: '
              'ConstantHash would be 0',
        );
      }
      return 0;
    }
    if (id < 0 || id > scriptMaxFileId) {
      _refuse(
        ScriptRefusalCode.id,
        id,
        'ConstantFileId $id is outside 0x000-0xFFF',
      );
    }
    if (file == null) {
      throw ScriptEmitRefused(
        code: ScriptRefusalCode.constant,
        item: id,
        problem:
            'ConstantFileId $id names a constant file this source carries no '
            'bytes for, so ConstantHash cannot be computed',
      );
    }
    return Bootloader.crc32(file);
  }
}

/// True for the eight opcodes whose fold is n-ary and defined
/// (`Script.md:181`: `Add`, `Multiply`, `Minimum`, `Maximum`, `And`, `Or`, and
/// the left folds `Subtract` and `Divide`), which the app emits with at least two
/// operands.
bool _isNaryFold(int opcode) => const {
  0x06, // Minimum
  0x07, // Maximum
  0x0C, // Add
  0x0D, // Subtract
  0x0E, // Multiply
  0x0F, // Divide
  0x2D, // And
  0x2E, // Or
}.contains(opcode);

Never _refuse(int code, int item, String problem) =>
    throw ScriptEmitRefused(code: code, item: item, problem: problem);

void _u16(Uint8List image, int offset, int value) {
  final word = value & 0xFFFF;
  image[offset] = word & 0xFF;
  image[offset + 1] = (word >> 8) & 0xFF;
}

void _u32(Uint8List image, int offset, int value) {
  image[offset] = value & 0xFF;
  image[offset + 1] = (value >> 8) & 0xFF;
  image[offset + 2] = (value >> 16) & 0xFF;
  image[offset + 3] = (value >> 24) & 0xFF;
}

String _hex2(int value) =>
    (value & 0xFF).toRadixString(16).padLeft(2, '0');
