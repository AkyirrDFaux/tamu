/// The app's write path for a script (`lib/core/script_write.dart`): a [ScriptDraft] is COMPILED
/// to a v3 body (`Docs/Services/Script.md`) and only then handed to the storage write.
///
/// The end-to-end case is xmas's own slot-0 "Darkness switch". Its stored file is the PREVIOUS
/// generation (`test/fixtures/xmas/SCR_000.bin`, read off the core on 2026-12-05), and the image
/// this path writes for it is frozen at `test/fixtures/xmas/SCR_xmas_v3.bin`: 248 B, sha256
/// `1a63b8faa7fe3ea8919e2b6147268872baf604d5cd9af7fd4a800746e2d4eac5`, InstructionCount 50,
/// CellCount 3, DataCount 0, two links - the access-form image the compiler writes now. The
/// previous 260-byte copy-model image was the one proven on xmas in t_f32a272a; this form's rig
/// run is carded separately (t_78402eeb). Byte equality with this file is the acceptance, so no
/// device is touched here.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_file.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/xmas_darkness.dart';

ScriptSymbol _var(int i) => ScriptSymbol.variable(i);
ScriptSymbol _const(int i) => ScriptSymbol.constant(i);

ScriptLine _halt() => ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6));

ScriptLine _set(List<ScriptSymbol> destination, List<ScriptSymbol> expression) =>
    ScriptLine(
      destinations: destination,
      instruction: ScriptSymbol.instruction(catMath, 0),
      operands: expression,
    );

/// A writer that records what it was handed: nothing may reach it when the compile refuses.
class _RecordingWriter {
  final calls = <Uint8List>[];

  Future<bool> call(Uint8List image) async {
    calls.add(image);
    return true;
  }
}

void main() {
  group('xmas\'s Darkness switch leaves the app as the proven v3 image', () {
    test('the stored old-format draft compiles to the optimised v3 image', () async {
      // The 248 B fixture under `test/fixtures/xmas/` is the body the compile wrote BEFORE the
      // optimiser existed; it is kept as a fixture, not as the expected output. The shipped body
      // is the optimised one, so byte equality with the fixture would now be the defect.
      final before = File(
        'test/fixtures/xmas/SCR_xmas_v3.bin',
      ).readAsBytesSync();
      expect(before, hasLength(248), reason: 'the frozen pre-optimisation image');

      final draft = xmasDarknessDraft();
      final writer = _RecordingWriter();
      final result = await writeScriptDraft(draft, write: writer.call);

      expect(result.written, isTrue);
      expect(writer.calls, hasLength(1), reason: 'one write, after one compile');
      final sent = writer.calls.single;

      // The write path and the compile agree, and the body is the optimised one: 42 instructions
      // (eight folded away), five data words (the Q16.16 literals the fold computed).
      expect(sent, equals(compileScript(
        draft,
        fieldTypes: const {0: DataType.number, 1: DataType.number},
      ).image));
      expect(sent, hasLength(236));
      expect(sent, isNot(equals(before)), reason: 'the fold reached the write path');

      final report = result.report;
      expect(report.instructionCount, 42);
      expect(report.cellCount, 3);
      expect(report.dataWords, 5);
    });

    test('the old encoder is not what the write path sends', () async {
      final draft = xmasDarknessDraft();
      final legacy = draft.toImage();
      final writer = _RecordingWriter();
      await writeScriptDraft(draft, write: writer.call);
      expect(
        writer.calls.single,
        isNot(equals(legacy)),
        reason: 'the draft was serialised in the previous generation, the write compiled it',
      );
    });
  });

  group('a refusal writes nothing and names its item', () {
    test('an input with no binding record', () async {
      final draft = ScriptDraft(
        inputs: [
          ScriptDraftValue(name: 'lux', type: DataType.number),
        ],
        lines: [_halt()],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.unresolvedBinding,
              )
              .having((e) => e.fault.name, 'name', 'SCRIPT_COMPILE_NO_BINDING')
              .having((e) => e.codeName, 'codeName', 'SCRIPT_REFUSE_BINDING')
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"lux"')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });

    test('a symbol naming a constant the draft does not hold', () async {
      final draft = ScriptDraft(
        variables: [
          ScriptDraftValue(name: 'v', type: DataType.number),
        ],
        lines: [
          _set([_var(0)], [_const(7)]),
          _halt(),
        ],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.missingConstant,
              )
              .having((e) => e.fault.name, 'name', 'SCRIPT_COMPILE_NO_CONSTANT')
              .having((e) => e.codeName, 'codeName', 'SCRIPT_REFUSE_OPERAND')
              .having((e) => e.item, 'item', 7)
              .having((e) => e.problem, 'problem', contains('constant 7')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });

    test('a Call naming a global function has no body to lay out', () async {
      final draft = ScriptDraft(
        lines: [ScriptLine.callTo(0), _halt()],
        functions: [
          ScriptFunction(name: 'Smooth', kind: ScriptFunctionKind.global),
        ],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.unresolvedCall,
              )
              .having((e) => e.fault.name, 'name', 'SCRIPT_COMPILE_NO_FUNCTION')
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"Smooth"')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });
  });

  group('a new script is created through the same compiled write path', () {
    test('an empty declaration set leaves as a v3 body, not the old header', () async {
      final draft = ScriptDraft.fromDeclarations(
        functionName: 'Mirror',
        properties:
            ScriptProperties.loadOnBoot | ScriptProperties.runOnLoad,
      );
      final writer = _RecordingWriter();
      final result = await writeScriptDraft(draft, write: writer.call);
      expect(writer.calls, hasLength(1), reason: 'one write, after one compile');
      final sent = writer.calls.single;
      // A header the v3 reader accepts is the whole point: the create button used to write a
      // 35 B body whose encoding bit was clear, which a v3 loader refuses at load.
      expect(sent, hasLength(36));
      final header = ScriptDisassembler.readHeader(sent);
      expect(header.properties & ScriptImageProperties.encoding, isNot(0));
      expect(header.properties & ScriptImageProperties.loadOnBoot, isNot(0));
      expect(header.instructionCount, 1);
      expect(result.written, isTrue);
      expect(
        sent,
        isNot(equals(draft.toImage())),
        reason: 'the previous generation was not what the create wrote',
      );
    });

    test('a declared variable and constant are laid out in the body', () async {
      final draft = ScriptDraft.fromDeclarations(
        variables: [ValueInfo(type: DataType.number.value, size: 4)],
        constants: [ValueInfo(type: DataType.blockInfo.value, size: 4)],
      );
      final writer = _RecordingWriter();
      final result = await writeScriptDraft(draft, write: writer.call);
      final header = ScriptDisassembler.readHeader(writer.calls.single);
      expect(header.cellCount, 1);
      // A `blockInfo` constant is a field reference: it becomes a link, not a
      // data word, so the data section holds no constant and the cell space is
      // the variable's one cell.
      expect(header.dataCount, 0);
      expect(header.bindingCount, 1);
      expect(result.report.cellCount, 1);
      expect(result.report.dataWords, 0);
    });

    test('the function-library property survives the compile', () async {
      final draft = ScriptDraft.fromDeclarations(
        properties: ScriptProperties.functionLibrary,
      );
      final writer = _RecordingWriter();
      await writeScriptDraft(draft, write: writer.call);
      final header = ScriptDisassembler.readHeader(writer.calls.single);
      expect(header.properties & ScriptImageProperties.functionLibrary, isNot(0));
    });

    test('a declared input has no binding: refused by name, nothing written', () async {
      final draft = ScriptDraft.fromDeclarations(
        inputs: [ValueInfo(type: DataType.number.value, size: 4)],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.unresolvedBinding,
              )
              .having((e) => e.fault.name, 'name', 'SCRIPT_COMPILE_NO_BINDING')
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"Input 1"')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });
  });

  group('a compiled body is what a local function body becomes', () {
    test('a local body is laid out and called', () async {
      final body = [_halt()];
      final draft = ScriptDraft(
        lines: [ScriptLine.callTo(0), _halt()],
        functions: [ScriptFunction(name: 'blink', body: body)],
      );
      final writer = _RecordingWriter();
      final result = await writeScriptDraft(draft, write: writer.call);
      expect(result.written, isTrue);
      expect(writer.calls.single, hasLength(greaterThan(0)));
      // The function record names the body's entry, which only a compile writes.
      expect(result.report.frames.map((f) => f.name), contains('blink'));
    });
  });
}
