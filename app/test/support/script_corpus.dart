/// The one script image the disassembler's suites decode (Docs/Services/Script.md).
///
/// A 25-instruction program with every parameter space in it - a literal, cell indexes, an n-ary
/// `Add` (count 3), a vector `AddV` (count 3, `2n → n`), a `PushConst`, a `Copy`, a `Call` to the
/// body that starts at instruction 24 and `Return`s, an `If` and a `Delay` - plus one data word.
/// A script carries no entry table (`Script.md:238`), so the `Call` names instruction 24 itself
/// and the body states nothing about it: its name and counts are description-block metadata.
///
/// It is built from the documented layout by `script_image_builder.dart`: the expected rows below
/// are written from the instruction table, not generated from the decoder. It is the spec-built
/// image, not a transcription of a firmware case - `script_disassembler_test.dart` decodes the
/// frozen corpus (`test/fixtures/corpus/`) beside it, so the two halves stay apart.
library;

import 'script_image_builder.dart';

/// The program, index by index (the comment on each line is its expected mnemonic/parameter).
List<int> scriptCorpusImage() => buildScriptImage(
  cellCount: 16,
  localCellCount: 16,
  stackDepth: 8,
  words: [
    ...instructionWords(0xC4, 3), // 0  PushImm 3
    ...instructionWords(0xC2, 0), // 1  Store cell 0
    ...instructionWords(0xC1, 1), // 2  Push cell 1
    ...instructionWords(0xC1, 2), // 3  Push cell 2
    ...instructionWords(0x0C, 3), // 4  Add count 3 (n-ary)
    ...instructionWords(0xC2, 3), // 5  Store cell 3
    ...instructionWords(0xC1, 4), // 6  Push cell 4
    ...instructionWords(0xC1, 5), // 7  Push cell 5
    ...instructionWords(0xC1, 6), // 8  Push cell 6
    ...instructionWords(0xC1, 7), // 9  Push cell 7
    ...instructionWords(0xC1, 8), // 10 Push cell 8
    ...instructionWords(0xC1, 9), // 11 Push cell 9
    ...instructionWords(0x12, 3), // 12 AddV count 3 (vector)
    ...instructionWords(0xC2, 10), // 13 Store cell 10
    ...instructionWords(0xC3, 0), // 14 PushConst const 0
    ...instructionWords(0xC2, 11), // 15 Store cell 11
    ...instructionWords(0xC1, 12), // 16 Push cell 12
    ...instructionWords(0xC1, 13), // 17 Push cell 13
    ...instructionWords(0xC5, 2), // 18 Copy count 2
    ...instructionWords(0x44, 24), // 19 Call -> 24
    ...instructionWords(0x40, 22), // 20 If -> 22
    ...instructionWords(0x63), // 21 Yield
    ...instructionWords(0x60, 250), // 22 Delay span 250 ms
    ...instructionWords(0x46), // 23 Halt
    ...instructionWords(0x45), // 24 Return
  ],
  dataWords: [0x00010000],
);

/// The mnemonics of [scriptCorpusImage], in instruction order: the row-by-row expectation.
const List<String> scriptCorpusMnemonics = [
  'PushImm',
  'Store',
  'Push',
  'Push',
  'Add',
  'Store',
  'Push',
  'Push',
  'Push',
  'Push',
  'Push',
  'Push',
  'AddV',
  'Store',
  'PushConst',
  'Store',
  'Push',
  'Push',
  'Copy',
  'Call',
  'If',
  'Yield',
  'Delay',
  'Halt',
  'Return',
];
