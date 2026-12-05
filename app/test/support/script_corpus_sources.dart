/// Hand-written sources for every firmware corpus case
/// (`test/fixtures/corpus/*.json`), for the emitter's byte-for-byte comparison.
///
/// Each entry below is written from what the case's program DOES - its
/// instruction list, its cell and stack counts, its data words, its links, its
/// library table - and never read back out of the case's `image`. That is the
/// whole point of the comparison: the firmware lane assembled these bodies by
/// hand from Docs/Services/Script.md, this app emits them from source, and the
/// two must agree byte for byte. A source decoded from the image would agree
/// with itself and prove nothing.
///
/// Three cases therefore need a note:
///
///  * `if_true` and `if_false` are the same body; only the initial cell 0
///    differs, which is runtime state and not part of the image.
///  * `load_refused_target` is a body the LOADER refuses (its `If` targets
///    instruction 9 in a three-instruction body). It is here because the emitter
///    is an encoder, not a prover: a program-level proof is the compile step's
///    (`Script.md:90`), so the target is written as given, exactly as the
///    firmware lane's image carries it.
///  * the `access_refused_*` cases are likewise images the loader refuses: a
///    link to an unregistered block, to a field the block lacks, past its
///    field's bytes, or a write to a read-only field. The emitter writes the
///    link as given; the load is where the refusal belongs.
library;

import 'package:tamuapp/core/script_emitter.dart';

/// The source of the case [name], or null when this file has none.
ScriptSource? scriptCorpusSource(String name) => scriptCorpusSources[name];

/// Every frozen case, by its corpus name.
final Map<String, ScriptSource> scriptCorpusSources = {
  'add_nary': ScriptSource(
    cellCount: 8,
    localCellCount: 8,
    stackDepth: 4,
    instructions: [
      _i('Push', 0),
      _i('Push', 1),
      _i('Push', 2),
      _i('Push', 3),
      _i('Add', 4),
      _i('Store', 4),
      _i('Halt'),
    ],
  ),
  'div_zero': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 2,
    instructions: [
      _i('Push', 0),
      _i('Push', 1),
      _i('Divide', 2),
      _i('Halt'),
    ],
  ),
  'if_true': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 2,
    instructions: [
      _i('Push', 0),
      _i('If', 4),
      _i('PushImm', 42),
      _i('Store', 1),
      _i('Halt'),
    ],
  ),
  'if_false': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 2,
    instructions: [
      _i('Push', 0),
      _i('If', 4),
      _i('PushImm', 42),
      _i('Store', 1),
      _i('Halt'),
    ],
  ),
  'loop_yield': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 2,
    instructions: [
      _i('Push', 0),
      _i('Push', 1),
      _i('Less'),
      _i('While', 10),
      _i('Push', 0),
      _i('PushImm', 1),
      _i('Add', 2),
      _i('Store', 0),
      _i('Yield'),
      _i('Jump', 0),
      _i('Halt'),
    ],
  ),
  'call_two_args': ScriptSource(
    cellCount: 6,
    localCellCount: 6,
    stackDepth: 2,
    // A script carries no entry table (`Script.md:238`): the callee is the body at instruction
    // 5, and `Call` names that index directly. Its name and counts are description metadata.
    instructions: [
      _i('Push', 0),
      _i('Push', 1),
      _i('Call', 5),
      _i('Store', 2),
      _i('Halt'),
      _i('Add', 2),
      _i('Return'),
    ],
  ),
  'vector_add': ScriptSource(
    cellCount: 12,
    localCellCount: 12,
    stackDepth: 6,
    instructions: [
      _i('Push', 0),
      _i('Push', 1),
      _i('Push', 2),
      _i('Push', 3),
      _i('Push', 4),
      _i('Push', 5),
      _i('AddV', 3),
      _i('Store', 8),
      _i('Store', 7),
      _i('Store', 6),
      _i('Halt'),
    ],
  ),
  'conversion': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 1,
    instructions: [
      _i('Push', 0),
      _i('IntToNumber'),
      _i('Store', 1),
      _i('Push', 1),
      _i('NumberToInt'),
      _i('Store', 2),
      _i('Halt'),
    ],
  ),
  'copy': ScriptSource(
    cellCount: 6,
    localCellCount: 6,
    stackDepth: 2,
    instructions: [
      _i('PushImm', 0),
      _i('PushImm', 2),
      _i('Copy', 2),
      _i('Halt'),
    ],
  ),
  'load_refused_target': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 2,
    instructions: [_i('Push', 0), _i('If', 9), _i('Halt')],
  ),

  // -- the access form: a link table, an access operand, no status word --------
  'access_scalar': ScriptSource(
    cellCount: 1,
    localCellCount: 1,
    stackDepth: 2,
    bindings: const [
      ScriptSourceBinding(target: 0x00000101, length: 4),
      ScriptSourceBinding(target: 0x00000102, length: 4),
    ],
    instructions: [
      // Read link 0 into cell 0, then write cell 0 through link 1.
      _i('ReadField', 0x0001),
      _i('Store', 0),
      _i('Push', 0),
      _i('WriteField', 0x0101),
      _i('Halt'),
    ],
  ),
  'access_struct': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 5,
    bindings: const [
      // Field 0x104: sixteen bytes, four cells, read and written whole.
      ScriptSourceBinding(target: 0x00000104, length: 16),
    ],
    instructions: [
      _i('ReadField', 0x0004),
      _i('Store', 0),
      _i('Store', 1),
      _i('Store', 2),
      _i('Store', 3),
      _i('Push', 0),
      _i('Push', 1),
      _i('Push', 2),
      _i('Push', 3),
      _i('WriteField', 0x0004),
      _i('Halt'),
    ],
  ),
  'access_vector': ScriptSource(
    cellCount: 3,
    localCellCount: 3,
    stackDepth: 4,
    bindings: const [
      // A Vector<3>: twelve bytes, three cells, one access each way.
      ScriptSourceBinding(target: 0x00000103, length: 12),
    ],
    instructions: [
      _i('ReadField', 0x0003),
      _i('Store', 0),
      _i('Store', 1),
      _i('Store', 2),
      _i('Push', 2),
      _i('Push', 1),
      _i('Push', 0),
      _i('WriteField', 0x0003),
      _i('Halt'),
    ],
  ),
  'access_vector_sum': ScriptSource(
    cellCount: 1,
    localCellCount: 1,
    stackDepth: 4,
    bindings: const [
      ScriptSourceBinding(target: 0x00000103, length: 12),
    ],
    instructions: [
      _i('ReadField', 0x0003),
      _i('Add', 3),
      _i('Store', 0),
      _i('Halt'),
    ],
  ),
  'access_element': ScriptSource(
    cellCount: 3,
    localCellCount: 3,
    stackDepth: 4,
    bindings: const [
      // Link 0 is the whole Vector<3>; link 1 its middle element (offset 4, one cell).
      ScriptSourceBinding(target: 0x00000103, length: 12),
      ScriptSourceBinding(target: 0x00000103, offset: 4, length: 4),
    ],
    instructions: [
      _i('ReadField', 0x0003),
      _i('Store', 0),
      _i('Store', 1),
      _i('Store', 2),
      _i('PushImm', 7),
      _i('WriteField', 0x0101),
      _i('Halt'),
    ],
  ),
  'access_full_stack': ScriptSource(
    cellCount: 32,
    localCellCount: 32,
    stackDepth: 32,
    bindings: const [
      // A 32-cell field: its read is exactly the stack's size.
      ScriptSourceBinding(target: 0x00000106, length: 128),
    ],
    instructions: [_i('ReadField', 0x0020), _i('Halt')],
  ),
  'access_refused_block': ScriptSource(
    cellCount: 1,
    localCellCount: 1,
    stackDepth: 2,
    bindings: const [
      // Block index 5 is not a registered block.
      ScriptSourceBinding(target: 0x00050101, length: 4),
    ],
    instructions: [_i('ReadField', 0x0001), _i('Halt')],
  ),
  'access_refused_field': ScriptSource(
    cellCount: 1,
    localCellCount: 1,
    stackDepth: 2,
    bindings: const [
      // The block is registered, field 2 is not on it.
      ScriptSourceBinding(target: 0x00000202, length: 4),
    ],
    instructions: [_i('ReadField', 0x0001), _i('Halt')],
  ),
  'access_refused_length': ScriptSource(
    cellCount: 1,
    localCellCount: 1,
    stackDepth: 2,
    bindings: const [
      // Four bytes from offset 4 of a four-byte field.
      ScriptSourceBinding(target: 0x00000101, offset: 4, length: 4),
    ],
    instructions: [_i('ReadField', 0x0001), _i('Halt')],
  ),
  'access_refused_readonly': ScriptSource(
    cellCount: 1,
    localCellCount: 1,
    stackDepth: 2,
    bindings: const [
      ScriptSourceBinding(target: 0x00000101, length: 4),
    ],
    instructions: [_i('WriteField', 0x0001), _i('Halt')],
  ),

  // -- a linked library: the library table is the caller's, the bodies belong
  //    to the separate library file the case carries beside its image ----------
  'call_lib_good': ScriptSource(
    cellCount: 6,
    localCellCount: 4,
    stackDepth: 2,
    libraries: const [0x020],
    instructions: [
      _i('Push', 0),
      _i('CallLib', 0x0000),
      _i('Store', 1),
      _i('Push', 1),
      _i('CallLib', 0x0001),
      _i('Store', 2),
      _i('Halt'),
    ],
  ),
  'call_lib_bad_slot': ScriptSource(
    cellCount: 6,
    localCellCount: 4,
    stackDepth: 2,
    libraries: const [0x020],
    instructions: [
      _i('Push', 0),
      _i('CallLib', 0x1000),
      _i('Store', 1),
      _i('Push', 1),
      _i('CallLib', 0x0001),
      _i('Store', 2),
      _i('Halt'),
    ],
  ),
  'call_lib_bad_index': ScriptSource(
    cellCount: 6,
    localCellCount: 4,
    stackDepth: 2,
    libraries: const [0x020],
    instructions: [
      _i('Push', 0),
      _i('CallLib', 0x0002),
      _i('Store', 1),
      _i('Push', 1),
      _i('CallLib', 0x0001),
      _i('Store', 2),
      _i('Halt'),
    ],
  ),
};

/// The 25-instruction program `support/script_corpus.dart` builds by hand for
/// the disassembler's suite.
///
/// Writing the same program through the emitter and comparing it with
/// `scriptCorpusImage()` is a second, independent check of the layout: that image
/// was laid out from the documented parts by a writer that knows nothing about
/// this module.
ScriptSource specCorpusSource() => ScriptSource(
  cellCount: 16,
  localCellCount: 16,
  stackDepth: 8,
  instructions: [
    _i('PushImm', 3),
    _i('Store', 0),
    _i('Push', 1),
    _i('Push', 2),
    _i('Add', 3),
    _i('Store', 3),
    _i('Push', 4),
    _i('Push', 5),
    _i('Push', 6),
    _i('Push', 7),
    _i('Push', 8),
    _i('Push', 9),
    _i('AddV', 3),
    _i('Store', 10),
    _i('PushConst', 0),
    _i('Store', 11),
    _i('Push', 12),
    _i('Push', 13),
    _i('Copy', 2),
    _i('Call', 24),
    _i('If', 22),
    _i('Yield'),
    _i('Delay', 250),
    _i('Halt'),
    _i('Return'),
  ],
  constants: const [0x00010000],
);

ScriptSourceInstruction _i(String mnemonic, [int parameter = 0]) =>
    ScriptSourceInstruction.named(mnemonic, parameter);
