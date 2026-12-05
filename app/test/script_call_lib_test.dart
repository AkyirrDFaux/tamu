/// The `CallLib` fixtures (`test/fixtures/script/`, written by `tool/script_fixture.dart`): a
/// script that calls a linked library function, and the function library it names.
///
/// These are the layout's linked-call pair in one place: the script carries a library table and
/// no entry table, the library carries an entry table and no library table (`Script.md:227-238`),
/// and the `CallLib` parameter is the slot in the high 4 bits and the entry index in the low 12
/// (`Script.md:99`, `:203`). The reader decodes the pair, and the readable view labels the call
/// from the description block.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_readable.dart';

Uint8List _fixture(String name) {
  final file = File('test/fixtures/script/$name');
  if (!file.existsSync()) {
    fail('the fixture ${file.path} is missing - run `dart run tool/script_fixture.dart`');
  }
  final bytes = file.readAsBytesSync();
  if (bytes.isEmpty) fail('the fixture ${file.path} is empty');
  return bytes;
}

void main() {
  group('the function library', () {
    late final ScriptDisassembly decoded;
    setUpAll(() {
      decoded = ScriptDisassembler.disassemble(_fixture('LIB_010_v3.bin'));
    });

    test('carries its entry table at offset 32 and no library table', () {
      final header = decoded.header;
      expect(header.isFunctionLibrary, isTrue);
      expect(header.functionCount, 1);
      expect(header.libraryCount, 0);
      expect(header.entryTableOffset, 32);
      expect(header.libraryOffset, 32);
      expect(header.codeOffset, 36);
      expect(decoded.entries, hasLength(1));
      expect(decoded.entries.single.entry, 0);
      expect(decoded.entries.single.inCount, 2);
      expect(decoded.entries.single.outCount, 1);
    });

    test('decodes to Add then Return, which takes no parameter', () {
      expect([for (final row in decoded.instructions) row.mnemonic], [
        'Add',
        'Return',
      ]);
      expect(decoded.instructions.first.parameterText, 'count 2');
      expect(decoded.instructions.last.parameterKind, ScriptParameterKind.none);
      expect(decoded.problems, isEmpty);
    });

    test('its description block names the entry by its instruction index', () {
      final readable = ScriptReadable.build(
        image: _fixture('LIB_010_v3.bin'),
        disassembly: decoded,
      );
      expect(readable.localFunctions[0]?.name, 'add');
      expect(readable.localFunctions[0]?.inCount, 2);
      expect(readable.localFunctions[0]?.outCount, 1);
    });
  });

  group('the pair', () {
    // The header's ONE count relation (`Script.md:270`): `CellCount` is this file's own cells
    // plus the `CellCount` of every file in the library table, and a file that breaks it is
    // refused `SCRIPT_REFUSE_STACK` at load (`Script.md:309`). The library's number is read
    // back from the library fixture's own header, so neither side can drift behind a stored
    // total: a library that grows cells fails this test until the script's total follows.
    test('the script CellCount is its own cells plus the linked library', () {
      final library = ScriptDisassembler.disassemble(_fixture('LIB_010_v3.bin'));
      final script = ScriptDisassembler.disassemble(_fixture('SCR_call_lib_v3.bin'));

      final linkedCells = library.header.cellCount;
      expect(
        linkedCells,
        greaterThan(0),
        reason: 'the library must own cells for the sum to be a relation',
      );
      expect(library.header.libraryCount, 0);
      expect(script.header.libraryCount, 1);
      expect(
        script.header.cellCount,
        script.header.localCellCount + linkedCells,
        reason:
            'CellCount ${script.header.cellCount} must equal LocalCellCount '
            '${script.header.localCellCount} + the library CellCount $linkedCells',
      );
    });
  });

  group('the script that calls it', () {
    final image = _fixture('SCR_call_lib_v3.bin');
    late final ScriptDisassembly decoded;
    late final ScriptReadable readable;
    setUpAll(() {
      decoded = ScriptDisassembler.disassemble(image);
      readable = ScriptReadable.build(image: image, disassembly: decoded);
    });

    test('carries a library table and no entry table', () {
      final header = decoded.header;
      expect(header.isFunctionLibrary, isFalse);
      expect(header.functionCount, 0);
      expect(header.libraryCount, 1);
      expect(header.libraryOffset, 32);
      expect(header.entryTableOffset, 34);
      expect(header.codeOffset, 36, reason: 'the odd library table pads once');
      expect(decoded.entries, isEmpty);
    });

    test('the CallLib row is the library slot and the entry index', () {
      final call = decoded.instructions[2];
      expect(call.mnemonic, 'CallLib');
      expect(call.category, ScriptInstructionCategory.flow);
      expect(call.parameterKind, ScriptParameterKind.libraryFunction);
      expect(call.parameterWord, 0x0000);
      expect(call.librarySlot, 0);
      expect(call.libraryFunctionIndex, 0);
      expect(call.parameterText, 'lib.0[0]');
      expect(call.problem, isNull);
      expect(decoded.problems, isEmpty);
    });

    test('the readable view labels the linked call from the description block', () {
      expect(readable.mode, ScriptReadableMode.named);
      expect([for (final line in readable.lines) line.text], [
        'add(…) · linked as lib.0[0]',
        'sum = ?',
        'halt · the script enters Finished',
      ]);
      // The library's counts are not in this file, so the depth past the call is not claimed.
      expect(readable.instructionDepths, [0, 1, 2, null, null]);
    });
  });
}
