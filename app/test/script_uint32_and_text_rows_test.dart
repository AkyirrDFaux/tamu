/// `uint32` as its own script type, and an archive's text stating its own I/O rows.
///
/// Card `t_537d3062`, the two blockers the akyirr rewrite measured in round 2 that remain after
/// the owner's rulings of 2026-12-06:
///
///  * **G2 - the rows are compiled from the TEXT.** "The I/O should be compiled from the text":
///    a document declares a row where it uses it (`Target := @Script_0.Input[0] = 30`), so a text
///    archive entry carries no `inputs`/`outputs` array and the compile derives the row sites
///    from the document. `compileArchivedScript` must compile such an entry with no live device.
///  * **G3 - `uint32` is a script type.** "Make uint32 a separate datatype (if it exists in
///    register, it should be in script too)": a Register `Uint32` field binds 1:1 - the cell IS
///    the field's raw 32-bit word, with no `index` view and no conversion - `@Fan2.Duty = 40` is
///    one 4-byte `WriteField`, and a value the type cannot hold is a compile refusal naming it.
///
/// G1 (a script's own Output row writable) is NOT here: the owner struck the read-only guard
/// itself (firmware card `t_b11d3c66`), so there is no app-side exception to write and a store to
/// an output row still refuses exactly as it did before this card.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/script_vm.dart';

/// The `BlockInfo` word `Script.md:315` states: type 10 bits, instance 6, field 8, key 8.
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

/// `Fan2` field 1 `Duty`: `PWM.h:21`'s `Uint32`, 4 bytes (`PWM` is block type 4).
ScriptVmField fanDuty({int size = 4}) => ScriptVmField(
  block: (0x04 << 6) | 1,
  field: 1 << 8,
  size: size,
);

/// The Register fields a compile resolves against: `Fan2.Duty` as the archive cannot carry it
/// (the akyirr setup's own capture predates the row) and `Panel.Lux` as a plain number.
Map<String, ScriptFieldBinding> deviceRows() => scriptFieldsFromSites([
  (
    blockType: 0x04,
    instance: 1,
    blockName: 'Fan2',
    field: 1,
    key: 0,
    fieldName: 'Duty',
    meta: ValueInfo(type: DataType.uint32.value, size: 4),
  ),
  (
    blockType: 0x06,
    instance: 0,
    blockName: 'Panel',
    field: 1,
    key: 0,
    fieldName: 'Lux',
    meta: ValueInfo(type: DataType.number.value, size: 4),
  ),
]);

/// A compile of [text] with the optimiser OFF, so a quoted listing is the lowering itself.
ScriptDocumentCompile compilePlain(String text, {Map<String, ScriptFieldBinding>? fields}) =>
    compileScriptDocument(
      text,
      fields: fields ?? deviceRows(),
      optimize: false,
    );

/// The named kind a refused text answers with: the compile's own refusal, or the first parse or
/// check diagnostic (a declaration's literal is refused by the ANALYSIS, which holds the declared
/// type, before the lowering runs).
String faultName(ScriptDocumentCompile compiled) =>
    compiled.refusal?.name ?? compiled.errors.first.name;

/// One instruction per line: `index mnemonic parameter`.
String listing(List<int> image) {
  final d = ScriptDisassembler.disassemble(image);
  return [
    for (final i in d.instructions)
      '${i.index.toString().padLeft(3)} ${i.mnemonic.padRight(12)} ${i.parameterText}',
  ].join('\n');
}

void main() {
  group('G3: uint32 is its own type, 1:1 with a Register Uint32 row', () {
    test('@Fan2.Duty = 40 is one 4-byte write, with no conversion', () {
      final compiled = compilePlain('@Fan2.Duty = 40\n');
      expect(
        compiled.ok,
        isTrue,
        reason: compiled.refusalText,
      );
      final body = compiled.compiled!;
      final link = body.source.bindings.single;
      expect(link.target, blockInfo(0x04, 1, 1, 0));
      expect(link.offset, 0);
      expect(link.length, 4, reason: "the row's own four bytes, in one access");
      expect(link.cells, 1);
      final text = listing(body.image);
      // ignore: avoid_print
      print('--- @Fan2.Duty = 40, ${body.image.length} B\n$text');
      expect(RegExp('WriteField').allMatches(text).length, 1, reason: text);
      expect(text, isNot(contains('NumberToInt')));
      expect(text, isNot(contains('IntToNumber')));

      // Host read-back: the field's own 32-bit word, not a Q16.16 reading of it.
      final duty = fanDuty();
      final result = runScriptImage(
        body.image,
        fields: {duty.blockInfo: duty},
        ticks: 4,
      );
      expect(result.faultCode, ScriptVmFault.none,
          reason: 'faulted at instruction ${result.faultIp}');
      expect(result.state, ScriptVmState.finished);
      expect(result.fields[duty.blockInfo], [40]);
    });

    test('a value the type cannot hold refuses by kind, naming the value', () {
      for (final written in ['-1', '40.5', '4294967296']) {
        final compiled = compilePlain('@Fan2.Duty = $written\n');
        expect(compiled.ok, isFalse, reason: '$written compiled');
        // ignore: avoid_print
        print('--- @Fan2.Duty = $written: ${compiled.refusalText}');
        expect(faultName(compiled), 'SCRIPT_COMPILE_UINT32_RANGE');
        expect(compiled.refusalText, contains(written));
      }
    });

    test('the top of the range is a value, not a wrap', () {
      final compiled = compilePlain('@Fan2.Duty = 4294967295\n');
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final duty = fanDuty();
      final result = runScriptImage(
        compiled.image!,
        fields: {duty.blockInfo: duty},
        ticks: 4,
      );
      expect(result.faultCode, ScriptVmFault.none);
      expect(result.fields[duty.blockInfo]!.single & 0xFFFFFFFF, 4294967295);
    });

    test('the alias form is the same view: whole writes land, a fraction refuses', () {
      final compiled = compilePlain(
        'duty := @Fan2.Duty\n'
        'duty = 40\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final duty = fanDuty();
      final result = runScriptImage(
        compiled.image!,
        fields: {duty.blockInfo: duty},
        ticks: 4,
      );
      expect(result.faultCode, ScriptVmFault.none);
      expect(result.fields[duty.blockInfo], [40]);
      final refused = compilePlain(
        'duty := @Fan2.Duty\n'
        'duty = 40.5\n',
      );
      expect(refused.ok, isFalse);
      expect(faultName(refused), 'SCRIPT_COMPILE_UINT32_RANGE');
      expect(refused.refusalText, contains('40.5'));
    });

    test('a uint32 declaration and a constant hold whole unsigned words', () {
      final compiled = compilePlain(
        'uint32 d = 40\n'
        'const uint32 K = 3000000000\n'
        'd = d + K\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final text = listing(compiled.image!);
      expect(RegExp('Add').allMatches(text).length, 1, reason: text);
      final refused = compilePlain('const uint32 K = -1\n');
      expect(refused.ok, isFalse);
      expect(faultName(refused), 'SCRIPT_COMPILE_UINT32_RANGE');
    });

    test('the operators it has are + and %, and each is pinned', () {
      for (final source in [
        'duty = duty + 1',
        'duty = duty % 10',
      ]) {
        final compiled = compilePlain(
          'duty := @Fan2.Duty\n'
          'duty = 40\n'
          '$source\n',
        );
        expect(compiled.ok, isTrue, reason: '$source: ${compiled.refusalText}');
        // ignore: avoid_print
        print('--- $source\n${listing(compiled.image!)}');
      }
      // `-` wraps below zero; `*` and `/` are Q16.16 and would reinterpret the word.
      for (final (source, kind) in [
        ('duty = duty - 1', 'SCRIPT_COMPILE_UINT32_RANGE'),
        ('duty = duty * 2', 'SCRIPT_COMPILE_UINT32_MIX'),
        ('duty = duty / 2', 'SCRIPT_COMPILE_UINT32_MIX'),
        ('duty = -duty', 'SCRIPT_COMPILE_UINT32_RANGE'),
      ]) {
        final compiled = compilePlain(
          'duty := @Fan2.Duty\n'
          'duty = 40\n'
          '$source\n',
        );
        expect(compiled.ok, isFalse, reason: '$source compiled');
        // ignore: avoid_print
        print('--- $source: ${compiled.refusalText}');
        expect(faultName(compiled), kind);
      }
    });

    test('a mixed expression refuses with the conversion named', () {
      final compiled = compilePlain(
        'number n = 1\n'
        'duty := @Fan2.Duty\n'
        'duty = duty + n\n',
      );
      expect(compiled.ok, isFalse);
      // ignore: avoid_print
      print('--- duty + n: ${compiled.refusalText}');
      expect(faultName(compiled), 'SCRIPT_COMPILE_UINT32_MIX');
      expect(compiled.refusalText, contains('`uint32`'));
      expect(compiled.refusalText, contains('`number`'));
      expect(compiled.refusalText, contains('NumberToInt'));
      expect(compiled.refusalText, contains('IntToNumber'));
    });

    test('a uint32 is not a condition', () {
      final compiled = compilePlain(
        'duty := @Fan2.Duty\n'
        'if (duty):\n'
        '\tduty = 1\n',
      );
      expect(compiled.ok, isFalse);
      // ignore: avoid_print
      print('--- if (duty): ${compiled.refusalText}');
      expect(faultName(compiled), 'SCRIPT_COMPILE_UINT32_MIX');
      expect(compiled.refusalText, contains('uint32'));
    });

    test('equality covers the whole range; an ordering past the signed top refuses', () {
      final equal = compilePlain(
        'duty := @Fan2.Duty\n'
        'bool full = duty == 4294967295\n',
      );
      expect(equal.ok, isTrue, reason: equal.refusalText);
      final ordered = compilePlain(
        'duty := @Fan2.Duty\n'
        'bool below = duty < 4294967295\n',
      );
      expect(ordered.ok, isFalse);
      // ignore: avoid_print
      print('--- duty < 4294967295: ${ordered.refusalText}');
      expect(faultName(ordered), 'SCRIPT_COMPILE_UINT32_RANGE');
      expect(ordered.refusalText, contains('2147483647'));
      final inRange = compilePlain(
        'duty := @Fan2.Duty\n'
        'bool low = duty < 100\n',
      );
      expect(inRange.ok, isTrue, reason: inRange.refusalText);
    });
  });

  group('G2: a text entry states its rows, and the compile reads them', () {
    final temperature = BackupScript.fromText(
      0,
      'Target := @Script_0.Input[0] = 30\n'
      'number t = Target\n',
      functionName: 'Temperature regulation',
      properties: const ['Load on boot', 'Run on load'],
    );
    final lidTimer = BackupScript.fromText(
      2,
      'P := @Script_2.Input[5] = true\n'
      'bool p = P\n',
      functionName: 'Lid timer',
      properties: const ['Load on boot'],
    );

    test('the document states its own rows: no inputs/outputs array is read', () {
      expect(temperature.inputs, isEmpty);
      expect(temperature.outputs, isEmpty);
      final sites = scriptTextRowSitesOf(temperature.text!);
      final rendered = [
        for (final site in sites)
          '${site.blockName}.${site.fieldName}[${site.key}] type 0x${site.meta.type.toRadixString(16)} '
              '${site.meta.size} B${site.meta.readOnly ? ' read-only' : ''}',
      ];
      // ignore: avoid_print
      print('--- rows "${temperature.functionName}" states: $rendered');
      expect(rendered, [
        'Script 0.Input[0] type 0x6 4 B',
      ]);
      final cross =
          scriptTextRowSitesOf(lidTimer.text!)
              .map((s) => '${s.blockName}.${s.fieldName}[${s.key}] 0x${s.meta.type.toRadixString(16)} '
                  '${s.meta.size} B')
              .toList();
      // ignore: avoid_print
      print('--- rows "${lidTimer.functionName}" states: $cross');
      expect(cross, ['Script 2.Input[5] 0x4 1 B']);
    });

    test('no live device: the target answers no blocks, the rows come from the texts', () {
      final target = LiveDevice(id: 1, name: 'Tamu', blocks: const []);
      final fields = scriptFieldsForLive(
        target,
        scripts: [temperature, lidTimer],
      );
      final rows = fields.keys
          .where((k) => k.startsWith('Script') && k.contains('['))
          .toList()
        ..sort();
      // ignore: avoid_print
      print('--- rows scriptFieldsForLive derives: $rows');
      expect(rows, ['Script 0.Input[0]', 'Script 2.Input[5]']);
      expect(fields['Script 0.Input[0]']!.type, DataType.number.value);
      expect(fields['Script 0.Input[0]']!.size, 4);
      expect(fields['Script 2.Input[5]']!.type, DataType.bool_.value);
      expect(fields['Script 2.Input[5]']!.size, 1);

      final compiled = compileArchivedScript(temperature, fields: fields);
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      // ignore: avoid_print
      print('--- compile, restore map: ${compiled.summaryLine}');
      expect(compiled.image, isNotNull);
      expect(compiled.compiled!.source.bindings.single.target,
          blockInfo(scriptTypeForIndex(0), scriptInstanceForIndex(0), 1, 0));
    });

    test('the entry compiles even when the caller passes no map at all', () {
      final compiled = compileArchivedScript(temperature, fields: const {});
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      // ignore: avoid_print
      print('--- compile, empty caller map: ${compiled.summaryLine}');
    });

    test('a row the text names but does not type is refused, never guessed', () {
      final untyped = BackupScript.fromText(
        5,
        'o := @Script_5.Output[0]\n'
        'number n = o\n',
      );
      final compiled = compileArchivedScript(untyped, fields: const {});
      expect(compiled.ok, isFalse);
      // ignore: avoid_print
      print('--- untyped row: ${compiled.refusalText}');
      expect(faultName(compiled), 'SCRIPT_COMPILE_NO_BINDING');
      expect(compiled.refusalText, contains('Script_5.Output'));
    });
  });
}
