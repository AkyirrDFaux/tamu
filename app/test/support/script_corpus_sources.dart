/// Hand-written sources for the eleven firmware corpus cases
/// (`test/fixtures/corpus/*.json`), for the emitter's byte-for-byte comparison.
///
/// Each entry below is written from what the case's program DOES - its
/// instruction list, its cell and stack counts, its data words, its function
/// record, its binding - and never read back out of the case's `image`. That is
/// the whole point of the comparison: the firmware lane assembled these bodies
/// by hand from Docs/Services/Script.md, this app emits them from source, and the
/// two must agree byte for byte. A source decoded from the image would agree with
/// itself and prove nothing.
///
/// Two cases therefore need a note:
///
///  * `if_true` and `if_false` are the same body; only the initial cell 0
///    differs, which is runtime state and not part of the image.
///  * `load_refused_target` is a body the LOADER refuses (its `If` targets
///    instruction 9 in a three-instruction body). It is here because the emitter
///    is an encoder, not a prover: a program-level proof is the compile step's
///    (`Script.md:90`), so the target is written as given, exactly as the
///    firmware lane's image carries it.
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
  'binding_read_status': ScriptSource(
    cellCount: 8,
    localCellCount: 8,
    stackDepth: 2,
    // Field 0x102 read by instruction 1, field 0x103 by instruction 7: the
    // data section holds the two BlockInfo words, in that order.
    constants: const [0x0102, 0x0103],
    // Field 0x101 mirrored into cell 0 before the dispatch; declared Number
    // (type 6) at the size the case's own field carries (4 bytes).
    bindings: const [
      ScriptSourceBinding(target: 0x0101, cell: 0, type: 0x06, size: 4),
    ],
    instructions: [
      _i('PushImm', 0),
      _i('ReadField', 0),
      _i('Store', 1),
      _i('Store', 2),
      _i('Push', 0),
      _i('Store', 3),
      _i('PushImm', 0),
      _i('ReadField', 1),
      _i('Store', 4),
      _i('Store', 5),
      _i('Halt'),
    ],
  ),
  'load_refused_target': ScriptSource(
    cellCount: 4,
    localCellCount: 4,
    stackDepth: 2,
    instructions: [_i('Push', 0), _i('If', 9), _i('Halt')],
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
