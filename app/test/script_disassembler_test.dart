import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_disassembler.dart';

import 'support/frozen_corpus.dart';
import 'support/script_corpus.dart';
import 'support/script_image_builder.dart';

/// The disassembler against images built from the documented layout
/// (Docs/Services/Script.md "File Format", "Instruction Encoding", "Instruction Set").
///
/// Two sources: `scriptCorpusImage()` - one image carrying every parameter space, built by
/// `support/script_image_builder.dart` and pinned byte for byte - and the corpus the firmware
/// lane's v3 interpreter runs, which this suite reads from the copy frozen into this package.
///
/// ## The frozen corpus, and how it is re-synced
///
/// `firmware/test/corpus/` is AUTHORITATIVE: the firmware lane writes it as the interpreter grows.
/// This suite must never read that path again - it read `../firmware/test/corpus` until
/// 2026-12-04, so the app's suite went red whenever that lane was mid-work, for reasons that had
/// nothing to do with the app. It reads `test/fixtures/corpus/`, the frozen copy, which is the
/// app's contract and changes only on a deliberate re-sync:
///
///  1. copy the cases verbatim out of `firmware/test/corpus/`, deleting a case the firmware lane
///     has removed - the exact commands are in `test/fixtures/corpus/SOURCE.md`;
///  2. record the firmware commit the copy came from (`git log -1 --format=%h --
///     firmware/test/corpus`) in `test/fixtures/corpus/SOURCE.md` and in the commit message;
///  3. run `flutter test --exclude-tags hil`, and settle a case the decoder cannot read in the
///     decoder or in the fixture - never by pointing a test back at the live directory.
///
/// The copy at this commit came from firmware cf5dec1 (2026-12-05), the access
/// link form: 8-byte link descriptions, an access operand of link index and cell
/// count, and no status word on `ReadField`/`WriteField`.
void main() {
  group('header', () {
    test('reads every count and lays the parts out from them', () {
      final image = scriptCorpusImage();
      final header = ScriptDisassembler.readHeader(image);
      expect(header.cellCount, 16);
      expect(header.localCellCount, 16);
      expect(header.stackDepth, 8);
      expect(header.functionCount, 0, reason: 'a script carries no entry table');
      expect(header.instructionCount, 25);
      expect(header.dataCount, 1);
      expect(header.isFunctionLibrary, isFalse);
      // 32 B header, no library table and no entry table: the code starts at 32.
      expect(header.codeOffset, 32);
      expect(header.codeEnd, 132);
      expect(header.dataOffset, 132);
      expect(image.length, 136);
    });

    test("a script's code starts after its library table, a library's after its "
        'entry table', () {
      // 32 B header + one 2 B library id = 34, rounded up to 36.
      final script = buildScriptImage(
        libraries: [0x010],
        words: instructionWords(0x46),
      );
      final scriptHeader = ScriptDisassembler.readHeader(script);
      expect(scriptHeader.libraryOffset, 32);
      expect(scriptHeader.entryTableOffset, 34);
      expect(scriptHeader.codeOffset, 36);
      expect(scriptHeader.codeEnd, 40);
      expect(scriptHeader.dataOffset, 40);

      // A library carries no library table: its entry table starts at 32 and the code follows
      // it exactly (`Script.md:238`).
      final library = buildScriptImage(
        properties: 0x08 | 0x04,
        entries: [functionEntry(3, 2, 1), functionEntry(9, 0, 0)],
        words: instructionWords(0x46),
      );
      final libraryHeader = ScriptDisassembler.readHeader(library);
      expect(libraryHeader.isFunctionLibrary, isTrue);
      expect(libraryHeader.functionCount, 2);
      expect(libraryHeader.libraryCount, 0);
      expect(libraryHeader.entryTableOffset, 32);
      expect(libraryHeader.codeOffset, 40);
      expect(libraryHeader.codeEnd, 44);
    });

    test('a file that still carries the previous link layout is refused by name', () {
      // Offset 8 held LocalFunctionCount there.
      expect(
        () => ScriptDisassembler.disassemble(
          buildScriptImage(words: instructionWords(0x46), reserved8: 1),
        ),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            allOf(
              contains('offset 8'),
              contains('previous link layout'),
            ),
          ),
        ),
      );
      // A script's FunctionCount was the count of its own function records.
      expect(
        () => ScriptDisassembler.disassemble(
          buildScriptImage(words: instructionWords(0x46), functionCountOverride: 1),
        ),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            allOf(contains('FunctionCount'), contains('no entry table')),
          ),
        ),
      );
    });

    test('a library that names a library is the load refusal it is, named here', () {
      expect(
        () => ScriptDisassembler.disassemble(
          buildScriptImage(
            properties: 0x08 | 0x04,
            libraryCountOverride: 1,
            words: instructionWords(0x46),
          ),
        ),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            allOf(contains('LibraryCount'), contains('library')),
          ),
        ),
      );
    });

    test('a two-instruction image is exact, byte for byte', () {
      final image = buildScriptImage(
        words: [...instructionWords(0xC4, 7), ...instructionWords(0x46)],
      );
      expect(
        hexOf(image),
        '08 00 10 00 10 00 08 00 00 00 00 00 02 00 00 00 00 00 ff ff '
        '00 00 00 00 00 00 00 00 00 00 00 00 00 c4 07 00 00 46 00 00',
      );
    });
  });

  group('instructions', () {
    test('decodes every row of the corpus image', () {
      final decoded = ScriptDisassembler.disassemble(scriptCorpusImage());
      expect(decoded.instructions.length, 25);
      expect(decoded.problems, isEmpty);
      expect([
        for (final i in decoded.instructions) i.mnemonic,
      ], scriptCorpusMnemonics);
    });

    test('an n-ary op carries its operand count', () {
      final add = ScriptDisassembler.disassemble(
        scriptCorpusImage(),
      ).instructions[4];
      expect(add.mnemonic, 'Add');
      expect(add.category, ScriptInstructionCategory.math);
      expect(add.parameterKind, ScriptParameterKind.count);
      expect(add.parameter, 3);
      expect(add.resolved, 3);
      expect(add.parameterText, 'count 3');
      expect(add.parameterMeaning, 'count');
      expect(add.info?.stackEffect, 'n → 1');
      expect(add.problem, isNull);
    });

    test('a vector op carries its element count and its 2n stack effect', () {
      final addV = ScriptDisassembler.disassemble(
        scriptCorpusImage(),
      ).instructions[12];
      expect(addV.mnemonic, 'AddV');
      expect(addV.category, ScriptInstructionCategory.math);
      expect(addV.parameterText, 'count 3');
      expect(addV.info?.stackEffect, '2n → n');
      expect(addV.info?.meaning, contains('two vectors of n elements'));
    });

    test('a copy carries its cell count', () {
      final copy = ScriptDisassembler.disassemble(
        scriptCorpusImage(),
      ).instructions[18];
      expect(copy.mnemonic, 'Copy');
      expect(copy.parameterText, 'count 2');
      expect(copy.info?.stackEffect, '2 → 0');
    });

    test(
      'cell indexes, constant offsets, literals and spans read as their space',
      () {
        final rows = ScriptDisassembler.disassemble(
          scriptCorpusImage(),
        ).instructions;
        expect(rows[0].parameterText, 'imm 3');
        expect(rows[0].parameterKind, ScriptParameterKind.literal);
        expect(rows[0].resolved, 3);
        expect(rows[16].parameterText, 'cell 12');
        expect(rows[16].parameterKind, ScriptParameterKind.cellIndex);
        expect(rows[16].parameterMeaning, 'cell index');
        expect(rows[16].resolved, 12);
        expect(rows[14].parameterText, 'const 0');
        expect(rows[14].parameterKind, ScriptParameterKind.constantOffset);
        expect(rows[14].parameterMeaning, 'constant offset');
        expect(rows[22].parameterText, 'span 250 ms');
        expect(rows[22].parameterMeaning, 'span');
        expect(rows[22].resolved, 250);
        expect(rows[0].parameterMeaning, 'literal');
        expect(rows[23].parameterMeaning, 'no parameter');
        expect(rows[23].parameterText, '');
      },
    );

    test('a branch target reads as the instruction index it jumps to', () {
      final branch = ScriptDisassembler.disassemble(
        scriptCorpusImage(),
      ).instructions[20];
      expect(branch.mnemonic, 'If');
      expect(branch.parameterText, '-> 22');
      expect(branch.resolved, 22);
      expect(branch.problem, isNull);
    });

    test('a call names the callee by its instruction index', () {
      final decoded = ScriptDisassembler.disassemble(scriptCorpusImage());
      final call = decoded.instructions[19];
      expect(call.parameterKind, ScriptParameterKind.branchTarget);
      expect(call.parameterText, '-> 24');
      expect(call.resolved, 24);
      expect(call.problem, isNull);
      // `Return` carries no parameter: its body is where the layout put it.
      expect(decoded.instructions[24].mnemonic, 'Return');
      expect(decoded.instructions[24].parameterKind, ScriptParameterKind.none);
      expect(decoded.instructions[24].parameterWord, 0);
    });

    test('a CallLib decodes as its library slot and function index', () {
      final image = buildScriptImage(
        libraries: [0x010, 0x011],
        words: [
          ...instructionWords(0x47, (1 << 12) | 3), // CallLib lib 1, function 3
          ...instructionWords(0x47, 0), // CallLib lib 0, function 0
          ...instructionWords(0x46),
        ],
      );
      final decoded = ScriptDisassembler.disassemble(image);
      final linked = decoded.instructions.first;
      expect(linked.mnemonic, 'CallLib');
      expect(linked.category, ScriptInstructionCategory.flow);
      expect(linked.parameterKind, ScriptParameterKind.libraryFunction);
      expect(linked.parameterText, 'lib.1[3]');
      expect(linked.librarySlot, 1);
      expect(linked.libraryFunctionIndex, 3);
      expect(linked.resolved, (1 << 12) | 3);
      expect(linked.problem, isNull);
      expect(decoded.instructions[1].parameterText, 'lib.0[0]');
    });

    test('a CallLib slot at or above LibraryCount is a row problem', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(libraries: [0x010], words: instructionWords(0x47, 1 << 12)),
      );
      expect(decoded.instructions.single.librarySlot, 1);
      expect(
        decoded.instructions.single.problem,
        contains('at or above LibraryCount 1'),
      );
    });

    test(
      'the record keeps each instruction byte offset and its two words as hex',
      () {
        final first = ScriptDisassembler.disassemble(
          scriptCorpusImage(),
        ).instructions.first;
        expect(first.index, 0);
        expect(first.byteOffset, 32);
        expect(first.opcodeWord, 0xC400);
        expect(first.parameterWord, 3);
        expect(first.rawHex, '00 c4 03 00');
      },
    );

    test('a negative literal is sign-extended into the cell', () {
      final push = ScriptDisassembler.disassemble(
        buildScriptImage(words: instructionWords(0xC4, 0xFFFB)),
      ).instructions.single;
      expect(push.parameterText, 'imm -5');
      expect(push.resolved, -5);
    });

    test('the data section reads back as words', () {
      final decoded = ScriptDisassembler.disassemble(scriptCorpusImage());
      expect(decoded.dataWords, [0x00010000]);
    });

    test('category counts add up to the instruction count', () {
      final decoded = ScriptDisassembler.disassemble(scriptCorpusImage());
      final counts = decoded.categoryCounts;
      expect(counts[ScriptInstructionCategory.math], 2);
      expect(counts[ScriptInstructionCategory.flow], 4);
      expect(counts[ScriptInstructionCategory.time], 2);
      expect(counts[ScriptInstructionCategory.stack], 17);
      expect(counts.values.fold(0, (a, b) => a + b), 25);
    });
  });

  group('a parameter outside its space is a row problem, not a guess', () {
    test('a cell index at or above CellCount', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(cellCount: 16, words: instructionWords(0xC1, 40)),
      );
      expect(decoded.instructions.single.resolved, 40);
      expect(decoded.instructions.single.problem, contains('CellCount 16'));
      expect(decoded.problems.single, contains('instruction 0 (Push)'));
    });

    test('a constant offset at or above DataCount', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(
          dataWords: [1],
          words: [...instructionWords(0xC3, 0), ...instructionWords(0xC3, 1)],
        ),
      );
      expect(decoded.instructions[0].problem, isNull);
      expect(decoded.instructions[1].problem, contains('DataCount 1'));
    });

    test('a branch target outside the instruction-word part', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(
          words: [...instructionWords(0x43, 5), ...instructionWords(0x46)],
        ),
      );
      expect(
        decoded.instructions.first.problem,
        contains('outside the 2 instructions'),
      );
    });

    test('a Call target at or above InstructionCount', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(words: instructionWords(0x44, 2)),
      );
      expect(
        decoded.instructions.single.problem,
        contains('outside the 1 instructions'),
      );
    });
  });

  group('an opcode this format does not run is named, not executed', () {
    test('a retired opcode keeps its reserved number', () {
      final row = ScriptDisassembler.disassemble(
        buildScriptImage(words: instructionWords(0x00)),
      ).instructions.single;
      expect(row.isRetired, isTrue);
      expect(row.isUnknown, isTrue);
      expect(row.mnemonic, '0x00');
      expect(row.problem, contains('retired'));
      expect(row.problem, contains('Set'));
    });

    test('an unassigned opcode says so', () {
      final row = ScriptDisassembler.disassemble(
        buildScriptImage(words: instructionWords(0xD0)),
      ).instructions.single;
      expect(row.isUnknown, isTrue);
      expect(row.isRetired, isFalse);
      expect(row.mnemonic, '0xd0');
      expect(row.problem, contains('unassigned'));
    });

    test('an unassigned opcode is reported at its instruction index', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(
          words: [
            ...instructionWords(0xC1, 0),
            ...instructionWords(0xC2, 1),
            ...instructionWords(0x46),
            ...instructionWords(0xD0),
          ],
        ),
      );
      expect(decoded.instructions.length, 4);
      expect(decoded.problems.single, contains('instruction 3 (0xd0)'));
      expect(decoded.problems.single, contains('unassigned'));
    });

    test('a parameter on an opcode that takes none is reported', () {
      final decoded = ScriptDisassembler.disassemble(
        buildScriptImage(words: instructionWords(0x46, 7)),
      );
      expect(decoded.instructions.single.mnemonic, 'Halt');
      expect(decoded.problems.single, contains('takes no parameter'));
    });
  });

  group('a body that does not fit is refused, never decoded short', () {
    test('an image shorter than the header', () {
      expect(
        () => ScriptDisassembler.disassemble([0x08, 0x00, 0x10]),
        throwsA(isA<ScriptImageRefused>()),
      );
    });

    test('a file in the previous instruction format is named as such', () {
      expect(
        () => ScriptDisassembler.disassemble(
          buildScriptImage(properties: 0x00, words: instructionWords(0x46)),
        ),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            contains('previous instruction format'),
          ),
        ),
      );
    });

    test('instructions that run past the end of the image', () {
      final image = buildScriptImage(words: instructionWords(0xC4, 1));
      final truncated = image.sublist(0, image.length - 2);
      expect(
        () => ScriptDisassembler.disassemble(truncated),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            allOf(contains('instruction words'), contains('past the end')),
          ),
        ),
      );
    });

    test('a data section that runs past the end of the image', () {
      final image = buildScriptImage(
        words: instructionWords(0x46),
        dataWords: [0xDEADBEEF],
      );
      expect(
        () =>
            ScriptDisassembler.disassemble(image.sublist(0, image.length - 4)),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            contains('data section'),
          ),
        ),
      );
    });

    test('a non-zero Reserved at offset 14 is an inconsistent header', () {
      expect(
        () => ScriptDisassembler.disassemble(
          buildScriptImage(words: instructionWords(0x46), reserved16: 1),
        ),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            allOf(contains('Reserved'), contains('offset 14')),
          ),
        ),
      );
    });

    test('an InstructionCount the code part cannot fill is refused', () {
      // Two instructions in the file, eight declared: the code part ends 28 B past the end.
      expect(
        () => ScriptDisassembler.disassemble(
          buildScriptImage(
            words: [...instructionWords(0xC4, 1), ...instructionWords(0x46)],
            instructionCountOverride: 8,
          ),
        ),
        throwsA(
          isA<ScriptImageRefused>().having(
            (r) => r.problems.single,
            'the reason',
            allOf(contains('instruction words'), contains('past the end')),
          ),
        ),
      );
    });
  });

  // The firmware lane's golden images, read from the frozen copy in `test/fixtures/corpus/`
  // (the sync procedure is at the top of this file). Reading the copy is the point: the live
  // `firmware/test/corpus/` belongs to another lane and changes under this suite's feet.
  group('the frozen corpus', () {
    test('every case decodes, and an empty fixture is a broken contract', () {
      final cases = loadFrozenCorpus();
      if (cases.isEmpty) {
        fail('the frozen corpus fixture is empty - re-sync it');
      }
      for (final one in cases) {
        final decoded = _decodeOrFail(one);
        expect(
          decoded.instructions,
          isNotEmpty,
          reason: '${one.source} decoded to no instruction',
        );
        for (final row in decoded.instructions) {
          final opcode = (row.opcodeWord >> 8)
              .toRadixString(16)
              .padLeft(2, '0');
          expect(
            row.info,
            isNotNull,
            reason: '${one.source}: opcode 0x$opcode has no table row',
          );
        }
        if (one.stackDepth != null) {
          expect(
            decoded.header.stackDepth,
            one.stackDepth,
            reason: '${one.source}: the header\'s StackDepth',
          );
        }
      }
    });
  });
}

/// [one] decoded, or a failure naming the fixture file when the decoder refuses it.
ScriptDisassembly _decodeOrFail(FrozenScriptCase one) {
  try {
    return ScriptDisassembler.disassemble(one.image);
  } on ScriptImageRefused catch (refusal) {
    fail('${one.source} is a refused image: ${refusal.problems.join(' ')}');
  }
}

/// Space-separated lowercase hex, the way the builder's bytes are pinned.
String hexOf(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');
