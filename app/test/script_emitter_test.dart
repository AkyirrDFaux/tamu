import 'dart:io' show stdout;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart' show Bootloader;
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_emitter.dart';
import 'package:tamuapp/core/types.dart' show uint32FromBytes;

import 'support/frozen_corpus.dart';
import 'support/script_corpus.dart';
import 'support/script_corpus_sources.dart';

/// The emitter against the contract (Docs/Services/Script.md "File Format",
/// "Instruction Encoding", "Instruction Set").
///
/// The proof this file exists for is the first group: the eleven bodies in
/// `test/fixtures/corpus/` were hand-assembled by the firmware lane from the
/// service doc, independently of any app code, and the sources in
/// `support/script_corpus_sources.dart` were written from what each case's
/// program does - never read back out of the image. Emitting one and comparing it
/// with the other is two independent readings of the spec agreeing; one
/// implementation agreeing with itself is not.
///
/// The rest holds the emitter to the same standard as the reader: every emitted
/// image must decode back through `ScriptDisassembler` to the instruction
/// sequence it came from, a source the format cannot state must be refused by
/// name (never an escaping exception, never a truncated image), and the two
/// boundary counts - 0 and 65,535 instructions - must be exact.
void main() {
  group('the frozen corpus, byte for byte', () {
    test('all eleven cases are emitted exactly', () {
      final cases = loadFrozenCorpus();
      if (cases.isEmpty) fail('the frozen corpus fixture is empty - re-sync it');
      expect(cases.length, 11, reason: 'the corpus is eleven cases');
      expect(
        scriptCorpusSources.keys.toSet(),
        {for (final one in cases) one.name},
        reason:
            'every frozen case needs a hand-written source, and no source may '
            'name a case the corpus does not hold',
      );

      final rows = <String>[];
      final mismatched = <String>[];
      for (final one in cases) {
        final source = scriptCorpusSource(one.name)!;
        final image = ScriptEmitter.emit(source);
        final difference = _firstDifference(image, one.image);
        rows.add(
          '${one.name}: ${image.length} B, '
          '${difference ?? 'no difference'}',
        );
        if (difference != null) mismatched.add(one.name);
      }
      // The table, every run: it is the acceptance this card is judged on, so it
      // is printed rather than only raised on a failure.
      stdout.writeln('emitted vs the frozen corpus:');
      for (final row in rows) {
        stdout.writeln('  $row');
      }
      expect(
        mismatched,
        isEmpty,
        reason: 'cases that do not match:\n${rows.join('\n')}',
      );
    });

    test('the spec-built image the disassembler pins is reproduced', () {
      // `scriptCorpusImage()` is laid out from the documented parts by
      // `support/script_image_builder.dart`, which knows nothing about this
      // module: a second, independent writer agreeing on the same layout.
      expect(ScriptEmitter.emit(specCorpusSource()), scriptCorpusImage());
    });
  });

  group('the header', () {
    test('InstructionCount counts whole 4-byte instructions, not words', () {
      final image = ScriptEmitter.emit(specCorpusSource());
      final header = ScriptDisassembler.readHeader(image);
      expect(header.instructionCount, 25);
      expect(header.codeEnd - header.codeOffset, 100);
    });

    test('the counts and the properties word are the source\'s', () {
      final image = ScriptEmitter.emit(
        _source(
          cellCount: 8,
          localCellCount: 5,
          stackDepth: 3,
          loadOnBoot: true,
          runOnLoad: true,
          functionLibrary: true,
          slot: 3,
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.properties, 0x08 | 0x01 | 0x02 | 0x04 | (3 << 8));
      expect(
        header.properties & ScriptImageProperties.encoding,
        ScriptImageProperties.encoding,
      );
      expect(header.loadsOnBoot, isTrue);
      expect(header.runsOnLoad, isTrue);
      expect(header.isFunctionLibrary, isTrue);
      expect(header.slot, 3);
      expect(header.cellCount, 8);
      expect(header.localCellCount, 5);
      expect(header.stackDepth, 3);
      expect(header.constantFileId, scriptNoConstantFile);
      expect(header.constantHash, 0);
    });

    test('every part is a whole number of 4-byte units', () {
      final image = ScriptEmitter.emit(
        _source(
          constants: const [0x00010000],
          bindings: const [
            ScriptSourceBinding(target: 0x0101, cell: 0, type: 0x06, size: 4),
          ],
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.codeOffset % 4, 0);
      expect(header.codeEnd, header.dataOffset);
      expect(header.dataEnd % 4, 0);
      expect(header.descriptionOffset, header.bindingOffset + 12);
      expect(image.length, header.imageEnd);
    });

    test('the one padding lands before the code, after an odd library table', () {
      // 32 B header + one 2 B library id = 34, rounded to 36.
      final image = ScriptEmitter.emit(
        _source(
          cellCount: 4,
          localCellCount: 4,
          libraries: const [0x010],
          instructions: [const ScriptSourceInstruction(0x46)],
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.libraryOffset, 32);
      expect(header.entryTableOffset, 34);
      expect(header.codeOffset, 36);
      expect(header.dataOffset, 40);
      expect(image.length, 40);
      expect(
        ScriptDisassembler.disassemble(image).instructions.single.mnemonic,
        'Halt',
      );
    });

    test('a library entry table needs no padding: code follows it exactly', () {
      // 32 B header + two 4 B entries = 40, already aligned (Script.md:238).
      final image = ScriptEmitter.emit(
        _source(
          cellCount: 4,
          localCellCount: 4,
          functionLibrary: true,
          entryTable: const [
            ScriptSourceEntry(entry: 8, inCount: 2, outCount: 1),
            ScriptSourceEntry(entry: 12),
          ],
          instructions: List<ScriptSourceInstruction>.filled(
            4,
            const ScriptSourceInstruction(0x84),
          ),
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.isFunctionLibrary, isTrue);
      expect(header.functionCount, 2);
      expect(header.libraryCount, 0);
      expect(header.entryTableOffset, 32);
      expect(header.codeOffset, 40);
      expect(image.length, 56);
      final entries = ScriptDisassembler.disassemble(image).entries;
      expect(entries.map((e) => e.entry), [8, 12]);
      expect(entries.first.inCount, 2);
      expect(entries.first.outCount, 1);
    });

    test('a script states no entry table and a library no library table', () {
      final script = _refusalOf(
        _source(
          entryTable: const [ScriptSourceEntry(entry: 0)],
        ),
      );
      expect(script.code, ScriptRefusalCode.header);
      expect(script.problem, contains('no entry table'));
      final library = _refusalOf(
        _source(
          functionLibrary: true,
          libraries: const [0x010],
          entryTable: const [ScriptSourceEntry(entry: 0)],
        ),
      );
      expect(library.code, ScriptRefusalCode.header);
      expect(library.problem, contains('one level deep'));
    });
  });

  group('both hashes', () {
    test('CRC32("123456789") is 0xCBF43926, the pinned form', () {
      // CRC-32/ISO-HDLC: reflected 0xEDB88320, init 0xFFFFFFFF, final XOR.
      expect(Bootloader.crc32('123456789'.codeUnits), 0xCBF43926);
    });

    test('the description block\'s hash covers the file through its last '
        'binding record', () {
      final image = ScriptEmitter.emit(
        _source(
          bindings: const [
            ScriptSourceBinding(target: 0x0101, cell: 0, type: 0x06, size: 4),
          ],
          description: const ScriptSourceDescription.payload([]),
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.descriptionLength, 4);
      expect(image.length, header.descriptionOffset + 4);
      expect(
        uint32FromBytes(image, header.descriptionOffset),
        Bootloader.crc32(image.sublist(0, header.descriptionOffset)),
      );
      // The app's own reader computes the same range from the header.
      expect(
        scriptBodyHash(image),
        Bootloader.crc32(image.sublist(0, header.descriptionOffset)),
      );
    });

    test('ConstantHash is the CRC-32 of the constant file, 0 with no file', () {
      const file = <int>[0x01, 0x02, 0x03, 0x04];
      final image = ScriptEmitter.emit(
        _source(constantFileId: 0x010, constantFile: file),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.constantFileId, 0x010);
      expect(header.constantHash, Bootloader.crc32(file));
      expect(header.constantHash, isNot(0));
    });

    test('a description payload built from entries verifies in the reader', () {
      final image = ScriptEmitter.emit(
        _source(
          description: const ScriptSourceDescription.entries([
            ScriptDescriptionEntry(
              kind: ScriptDescriptionKind.cell,
              index: 0,
              name: 'timer',
            ),
            ScriptDescriptionEntry.localFunction(
              entry: 0,
              name: 'sine',
              inCount: 2,
              outCount: 1,
            ),
          ]),
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      final block = ScriptDescription.read(image);
      expect(block, isNotNull);
      expect(block!.problem, isNull);
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');
      expect(block.cellNames[0], 'timer');
      expect(block.localFunctions[0]?.name, 'sine');
      expect(block.localFunctions[0]?.inCount, 2);
      expect(block.localFunctions[0]?.outCount, 1);
      expect(
        header.descriptionLength,
        4 +
            ScriptDescription.encodePayload(const [
              ScriptDescriptionEntry(
                kind: ScriptDescriptionKind.cell,
                index: 0,
                name: 'timer',
              ),
              ScriptDescriptionEntry.localFunction(
                entry: 0,
                name: 'sine',
                inCount: 2,
                outCount: 1,
              ),
            ]).length,
      );
    });
  });

  group('round-trip through the disassembler', () {
    test('every emitted case decodes back to its source instructions', () {
      final cases = loadFrozenCorpus();
      if (cases.isEmpty) fail('the frozen corpus fixture is empty - re-sync it');
      for (final one in cases) {
        final source = scriptCorpusSource(one.name);
        expect(source, isNotNull, reason: '${one.name} has no source');
        final image = ScriptEmitter.emit(source!);
        final decoded = ScriptDisassembler.disassemble(image);
        expect(
          decoded.header.instructionCount,
          source.instructions.length,
          reason: '${one.name}: the header\'s count',
        );
        expect(
          decoded.instructions.length,
          source.instructions.length,
          reason: '${one.name}: instructions decoded',
        );
        for (var index = 0; index < source.instructions.length; index++) {
          final expected = source.instructions[index];
          final actual = decoded.instructions[index];
          expect(
            actual.opcodeWord,
            expected.opcodeWord,
            reason: '${one.name}: instruction $index opcode',
          );
          expect(
            actual.parameterWord,
            expected.parameter & 0xFFFF,
            reason: '${one.name}: instruction $index parameter',
          );
          expect(actual.info, isNotNull,
              reason: '${one.name}: instruction $index is not in the table');
        }
        expect(
          [for (final row in decoded.instructions) row.mnemonic],
          [for (final row in source.instructions) row.label],
          reason: '${one.name}: mnemonics read back',
        );
        expect(decoded.dataWords, source.constants, reason: '${one.name}: data');
      }
    });

    test('a refused-target body decodes to its instructions and says so', () {
      // `load_refused_target` is a body the LOADER refuses: its `If` names
      // instruction 9 in a three-instruction body. The reader still decodes it,
      // and reports the target as the problem it is.
      final source = scriptCorpusSource('load_refused_target')!;
      final decoded = ScriptDisassembler.disassemble(
        ScriptEmitter.emit(source),
      );
      expect(decoded.instructions.length, 3);
      expect(decoded.instructions[1].mnemonic, 'If');
      expect(decoded.instructions[1].resolved, 9);
      expect(decoded.problems.single, contains('outside the 3 instructions'));
    });
  });

  group('a source the format cannot state is refused by name', () {
    test('a body above 65,535 instructions', () {
      final refused = _refusalOf(
        _source(
          instructions: List<ScriptSourceInstruction>.filled(
            scriptMaxInstructions + 1,
            const ScriptSourceInstruction(0x84),
          ),
        ),
      );
      expect(refused.code, ScriptRefusalCode.memory);
      expect(refused.codeName, 'SCRIPT_REFUSE_MEMORY');
      expect(refused.item, 0xFFFF);
      expect(refused.problem, contains('65536'));
    });

    test('a constant table above 65,535 words', () {
      final refused = _refusalOf(
        _source(constants: List<int>.filled(scriptMaxDataWords + 1, 0)),
      );
      expect(refused.code, ScriptRefusalCode.memory);
      expect(refused.item, 0xFFFF);
      expect(refused.problem, contains('data section'));
    });

    test('an unresolved binding names its record', () {
      final refused = _refusalOf(
        _source(
          cellCount: 8,
          localCellCount: 8,
          bindings: const [
            ScriptSourceBinding(target: 0x0101, cell: 9, type: 0x06, size: 4),
          ],
        ),
      );
      expect(refused.code, ScriptRefusalCode.binding);
      expect(refused.codeName, 'SCRIPT_REFUSE_BINDING');
      expect(refused.item, 0);
      expect(refused.problem, contains('CellCount 8'));
    });

    test('an unassigned or retired opcode names its instruction index', () {
      final refused = _refusalOf(
        _source(instructions: const [ScriptSourceInstruction(0x00)]),
      );
      expect(refused.code, ScriptRefusalCode.encoding);
      expect(refused.item, 0);
      expect(refused.problem, contains('0x00'));
    });

    test('a retired opcode is refused at its own index', () {
      final refused = _refusalOf(
        _source(
          instructions: const [
            ScriptSourceInstruction(0x46),
            ScriptSourceInstruction(0x42),
          ],
        ),
      );
      expect(refused.code, ScriptRefusalCode.encoding);
      expect(refused.item, 1);
    });

    test('a fold of fewer than two cells', () {
      final refused = _refusalOf(
        _source(
          instructions: const [
            ScriptSourceInstruction(0xC1, 0),
            ScriptSourceInstruction(0x0C, 1),
            ScriptSourceInstruction(0x46),
          ],
        ),
      );
      expect(refused.code, ScriptRefusalCode.operand);
      expect(refused.item, 1);
      expect(refused.problem, contains('at least 2'));
    });

    test('a literal wider than the immediate, named in full', () {
      final refused = _refusalOf(
        _source(
          instructions: const [
            ScriptSourceInstruction(0xC4, 40000),
            ScriptSourceInstruction(0x46),
          ],
        ),
      );
      expect(refused.code, ScriptRefusalCode.operand);
      expect(refused.item, 40000 & 0xFFFF);
      expect(refused.problem, contains('40000'));
    });

    test('a parameter where the opcode takes none', () {
      final refused = _refusalOf(
        _source(instructions: const [ScriptSourceInstruction(0x46, 7)]),
      );
      expect(refused.code, ScriptRefusalCode.operand);
      expect(refused.item, 7);
      expect(refused.problem, contains('takes no parameter'));
    });

    test('StackDepth 0 and 33', () {
      final atZero = _refusalOf(_source(stackDepth: 0));
      expect(atZero.code, ScriptRefusalCode.stack);
      expect(atZero.item, 0);
      final above = _refusalOf(_source(stackDepth: 33));
      expect(above.code, ScriptRefusalCode.stack);
      expect(above.item, 33);
    });

    test('a cell space above the budget, or a local count above the whole', () {
      final above = _refusalOf(_source(cellCount: scriptCellBudget + 1,
          localCellCount: scriptCellBudget + 1));
      expect(above.code, ScriptRefusalCode.stack);
      expect(above.item, scriptCellBudget + 1);
      final local = _refusalOf(_source(cellCount: 8, localCellCount: 9));
      expect(local.code, ScriptRefusalCode.stack);
      expect(local.item, 9);
    });

    test('a table that does not fit its uint8 header field', () {
      final bindings = _refusalOf(
        _source(
          bindings: List<ScriptSourceBinding>.filled(
            256,
            const ScriptSourceBinding(
              target: 0x0101,
              cell: 0,
              type: 0x06,
              size: 4,
            ),
          ),
        ),
      );
      expect(bindings.code, ScriptRefusalCode.header);
      expect(bindings.item, 256);
      final entries = _refusalOf(
        _source(
          functionLibrary: true,
          entryTable: List<ScriptSourceEntry>.filled(
            256,
            const ScriptSourceEntry(entry: 0),
          ),
        ),
      );
      expect(entries.code, ScriptRefusalCode.header);
      expect(entries.item, 256);
    });

    test('a library id outside the file table', () {
      final refused = _refusalOf(_source(libraries: const [0x1000]));
      expect(refused.code, ScriptRefusalCode.id);
      expect(refused.item, 0x1000);
    });

    test('a constant file the source does not carry', () {
      final refused = _refusalOf(_source(constantFileId: 0x010));
      expect(refused.code, ScriptRefusalCode.constant);
      expect(refused.item, 0x010);
    });

    test('constant-file bytes with no id to hash them under', () {
      final refused = _refusalOf(_source(constantFile: const [1, 2, 3]));
      expect(refused.code, ScriptRefusalCode.header);
      expect(refused.item, 0xFFFF);
    });

    test('a slot outside the Properties bits 8-15', () {
      final refused = _refusalOf(_source(slot: 256));
      expect(refused.code, ScriptRefusalCode.operand);
      expect(refused.item, 256);
    });

    test('an entry field wider than its own', () {
      final refused = _refusalOf(
        _source(
          functionLibrary: true,
          entryTable: const [ScriptSourceEntry(entry: 0, inCount: 300)],
        ),
      );
      expect(refused.code, ScriptRefusalCode.operand);
      expect(refused.item, 300);
    });

    test('every refusal carries a name and one sentence', () {
      for (final refused in [
        _refusalOf(_source(stackDepth: 0)),
        _refusalOf(_source(libraries: const [0x1000])),
        _refusalOf(_source(constantFileId: 0x010)),
      ]) {
        expect(refused.code, isNot(ScriptRefusalCode.none));
        expect(refused.codeName, startsWith('SCRIPT_REFUSE_'));
        expect(refused.text, contains(refused.codeName));
        expect(refused.text, contains('item ${refused.item}'));
      }
    });
  });

  group('boundaries', () {
    test('InstructionCount 0 is a header and nothing else', () {
      final image = ScriptEmitter.emit(
        _source(cellCount: 1, localCellCount: 1, instructions: const []),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.instructionCount, 0);
      expect(header.codeOffset, 32);
      expect(header.codeEnd, 32);
      expect(image.length, 32);
      expect(ScriptDisassembler.disassemble(image).instructions, isEmpty);
    });

    test('InstructionCount 65,535 fills the instruction part exactly', () {
      final image = ScriptEmitter.emit(
        _source(
          cellCount: 1,
          localCellCount: 1,
          instructions: List<ScriptSourceInstruction>.filled(
            scriptMaxInstructions,
            const ScriptSourceInstruction(0x84),
          ),
        ),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.instructionCount, scriptMaxInstructions);
      // 32 B header + 65,535 instructions at 4 B each = 262,172 B.
      expect(header.codeEnd - header.codeOffset, 262140);
      expect(image.length, 262172);
      expect(header.codeEnd, image.length);
      expect(image[image.length - 4], 0x00);
      expect(image[image.length - 3], 0x84); // Nop's opcode word, high byte
      expect(image[image.length - 2], 0x00);
      expect(image[image.length - 1], 0x00);
    });

    test('a body one instruction past the 256 KB ceiling is refused', () {
      final refused = _refusalOf(
        _source(
          instructions: List<ScriptSourceInstruction>.filled(
            scriptMaxInstructions + 1,
            const ScriptSourceInstruction(0x84),
          ),
        ),
      );
      expect(refused.codeName, 'SCRIPT_REFUSE_MEMORY');
      expect(refused.item, 0xFFFF);
    });

    test('zero constants and zero bindings are counts, not omissions', () {
      final image = ScriptEmitter.emit(_source());
      final header = ScriptDisassembler.readHeader(image);
      expect(header.dataCount, 0);
      expect(header.bindingCount, 0);
      expect(header.functionCount, 0);
      expect(header.libraryCount, 0);
      expect(header.instructionCount, 1);
    });

    test('a description block of length 4 is its hash and nothing else', () {
      final image = ScriptEmitter.emit(
        _source(description: const ScriptSourceDescription.payload([])),
      );
      final header = ScriptDisassembler.readHeader(image);
      expect(header.descriptionLength, 4);
      expect(header.descriptionOffset, 36);
      expect(image.length, 40);
      // The reader parses the header, and the block is too short for a payload
      // it can name anything from - which is what a hash-only block is.
      final block = ScriptDescription.read(image);
      expect(block, isNotNull);
      expect(block!.problem, contains('payload is empty'));
    });

    test('a description block of length 0 is no block at all', () {
      final image = ScriptEmitter.emit(_source());
      final header = ScriptDisassembler.readHeader(image);
      expect(header.descriptionLength, 0);
      expect(header.imageEnd, image.length);
      expect(ScriptDescription.read(image), isNull);
    });
  });
}

/// A minimal well-formed source, with each field the test varies.
ScriptSource _source({
  int cellCount = 8,
  int? localCellCount,
  int stackDepth = 1,
  List<ScriptSourceInstruction>? instructions,
  List<int> constants = const [],
  List<ScriptSourceEntry> entryTable = const [],
  List<ScriptSourceBinding> bindings = const [],
  List<int> libraries = const [],
  bool loadOnBoot = false,
  bool runOnLoad = false,
  bool functionLibrary = false,
  int slot = 0,
  int constantFileId = scriptNoConstantFile,
  List<int>? constantFile,
  ScriptSourceDescription? description,
}) => ScriptSource(
  cellCount: cellCount,
  localCellCount: localCellCount ?? cellCount,
  stackDepth: stackDepth,
  instructions: instructions ?? const [ScriptSourceInstruction(0x46)],
  constants: constants,
  entryTable: entryTable,
  bindings: bindings,
  libraries: libraries,
  loadOnBoot: loadOnBoot,
  runOnLoad: runOnLoad,
  functionLibrary: functionLibrary,
  slot: slot,
  constantFileId: constantFileId,
  constantFile: constantFile,
  description: description,
);

/// [source] emitted, or the refusal it must produce. Any OTHER exception
/// escapes and fails the test, which is the "no exceptions escaping" half of the
/// acceptance.
ScriptEmitRefused _refusalOf(ScriptSource source) {
  try {
    ScriptEmitter.emit(source);
  } on ScriptEmitRefused catch (refused) {
    return refused;
  }
  throw StateError('the emitter wrote an image for a source it must refuse');
}

/// The first byte where [actual] and [expected] differ, or null when the two are
/// identical byte for byte.
String? _firstDifference(List<int> actual, List<int> expected) {
  final limit = actual.length < expected.length
      ? actual.length
      : expected.length;
  for (var index = 0; index < limit; index++) {
    if (actual[index] != expected[index]) {
      return 'first difference at byte $index: emitted '
          '0x${_hex(actual[index])}, corpus 0x${_hex(expected[index])}';
    }
  }
  if (actual.length != expected.length) {
    return 'sizes differ: emitted ${actual.length} B, corpus '
        '${expected.length} B';
  }
  return null;
}

String _hex(int byte) => byte.toRadixString(16).padLeft(2, '0');
