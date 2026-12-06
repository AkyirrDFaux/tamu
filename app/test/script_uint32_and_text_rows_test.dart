/// `uint32` as its own script type, and a script's I/O as links to fields the text names.
///
/// Card `t_537d3062`, on the owner's rulings of 2026-12-06:
///
///  * **A - there are no script rows.** *"Script blocks don't exist anymore, we dropped them in
///    favour of more dynamic blocks... script output is a link to an existing register
///    field/block"*. A loaded script exposes no `Input`/`Output` rows, so an archive stores none:
///    the compile's field map is the TARGET's own walk, and the document names the fields it uses
///    (`@Fan2.Duty`). A pre-text entry's rows are only a HINT at the field each row was written to,
///    and a row with no counterpart on the target is a missing field named in the report - never a
///    field invented for it.
///  * **B - `uint32` is a script type.** *"Make uint32 a separate datatype (if it exists in
///    register, it should be in script too)"*: a Register `Uint32` field binds 1:1 - the cell IS
///    the field's raw 32-bit word, with no `index` view and no conversion - `@Fan2.Duty = 40` is
///    one 4-byte `WriteField`, and a value the type cannot hold is a compile refusal naming it.
///
/// G1 (a script's own Output row writable) is NOT here: the owner struck the read-only guard
/// itself (firmware card `t_b11d3c66`) and the rows are gone altogether (firmware card
/// `t_0f9e4c89`), so there is no app-side exception to write.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_input_defaults.dart';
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

/// The TARGET's own walk, as `scriptFieldsForLive` builds it from a device snapshot: `Fan2.Duty`,
/// `Panel.Lux`, and - when [scriptRows] is set - the two `Input` rows of `Script 0` that the
/// register answered before firmware card `t_0f9e4c89` removed them. Nothing is invented here:
/// the script block exists only in the second shape, and only because a device answered it.
LiveDevice target({bool scriptRows = false}) => LiveDevice(
  id: 1,
  name: 'Tamu',
  blocks: [
    LiveBlock(
      type: 0x04,
      instance: 1,
      name: 'Fan2',
      isDynamic: false,
      entries: [
        LiveEntry(
          field: 1,
          key: 0,
          fieldName: 'Duty',
          keyName: 'Key 0',
          meta: ValueInfo(type: DataType.uint32.value, size: 4),
        ),
      ],
    ),
    LiveBlock(
      type: 0x06,
      instance: 0,
      name: 'Panel',
      isDynamic: false,
      entries: [
        LiveEntry(
          field: 1,
          key: 0,
          fieldName: 'Lux',
          keyName: 'Key 0',
          meta: ValueInfo(type: DataType.number.value, size: 4),
        ),
      ],
    ),
    if (scriptRows)
      LiveBlock(
        type: scriptTypeForIndex(0),
        instance: scriptInstanceForIndex(0),
        name: scriptRowBlockName(0),
        isDynamic: false,
        entries: [
          for (var key = 0; key < 2; key++)
            LiveEntry(
              field: scriptInputField,
              key: key,
              fieldName: 'Input',
              keyName: 'Key $key',
              meta: ValueInfo(type: DataType.number.value, size: 4),
            ),
        ],
      ),
  ],
);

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

    test('+ and - are the arithmetic, both defined to wrap modulo 2^32', () {
      // `Core/Services/ScriptInterp.h:441-442` computes Add/Subtract as
      // `(uint32_t)((int32_t)Acc +/- (int32_t)X)`: 32-bit twos complement, which IS unsigned
      // add/subtract modulo 2^32. So the wrap is the stated definition, not a silent one, and it
      // is pinned at both ends of the range (card t_537d3062, G3).
      for (final (source, initial, expected) in [
        ('duty = duty + 1', '40', 41),
        ('duty = duty + 1', '4294967295', 0),
        ('duty = duty - 1', '40', 39),
        ('duty = duty - 1', '0', 4294967295),
      ]) {
        final compiled = compilePlain(
          'duty := @Fan2.Duty\n'
          'duty = $initial\n'
          '$source\n',
        );
        expect(compiled.ok, isTrue, reason: '$source from $initial: ${compiled.refusalText}');
        // ignore: avoid_print
        print('--- $source (from $initial)\n${listing(compiled.image!)}');
        final duty = fanDuty();
        final result = runScriptImage(
          compiled.image!,
          fields: {duty.blockInfo: duty},
          ticks: 8,
        );
        expect(result.faultCode, ScriptVmFault.none,
            reason: 'faulted at instruction ${result.faultIp}');
        expect(
          result.fields[duty.blockInfo]!.single & 0xFFFFFFFF,
          expected,
          reason: '$source from $initial',
        );
        // ignore: avoid_print
        print(
          '--- $source from $initial stored the word 0x'
          '${(result.fields[duty.blockInfo]!.single & 0xFFFFFFFF).toRadixString(16)} '
          '(expected $expected)',
        );
      }
    });

    test('% is refused between two uint32 values, naming the signed remainder', () {
      // The dividend is ≥ 2^31 on purpose: at 40 the defect cannot exist. Host VM measurement of
      // the refused lowering (signed `Modulo`, `ScriptInterp.h:401-416`): 3000000001 % 10 stored
      // 0xFFFFFFFB (-5) where the unsigned remainder is 1, and % 7 stored -6 where it is 5.
      final compiled = compilePlain(
        'duty := @Fan2.Duty\n'
        'duty = 3000000001\n'
        'duty = duty % 10\n',
      );
      expect(compiled.ok, isFalse, reason: '`%` compiled');
      // ignore: avoid_print
      print('--- duty % 10 at 3000000001: ${compiled.refusalText}');
      expect(faultName(compiled), 'SCRIPT_COMPILE_UINT32_RANGE');
      expect(compiled.refusalText, contains('SIGNED'));
      expect(compiled.refusalText, contains('3000000001'));
      expect(compiled.refusalText, contains('-5'));
    });

    test('*, / and unary - are refused, and each names why', () {
      // `*` and `/` are Q16.16 and would reinterpret the word; unary `-` is a negative value,
      // which the type has no representation for.
      for (final (source, kind) in [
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

    test('a mixed expression refuses with the conversion named, for each other type', () {
      // The body names `number`, `index`, `bool` and `colour`; one measurement each, so the
      // enumeration is pinned rather than assumed.
      for (final (declaration, expression, conversion) in [
        ('number n = 1\n', 'duty = duty + n', 'NumberToInt'),
        ('index i = 1\n', 'duty = duty + i', 'IntToNumber'),
        ('bool b = true\n', 'duty = duty + b', 'ToBool'),
        ('colour c = 0xFF000000\n', 'duty = duty + c', 'NumberToInt'),
      ]) {
        final compiled = compilePlain(
          '$declaration'
          'duty := @Fan2.Duty\n'
          '$expression\n',
        );
        expect(compiled.ok, isFalse, reason: '$expression compiled');
        // ignore: avoid_print
        print('--- $expression: ${compiled.refusalText}');
        expect(faultName(compiled), 'SCRIPT_COMPILE_UINT32_MIX');
        expect(compiled.refusalText, contains('`uint32`'));
        expect(compiled.refusalText, contains(conversion));
      }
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

    test('equality is exact over the whole range; every ordering refuses', () {
      // The runtime value is what the comparison reads, and it can be ≥ 2^31 whatever the
      // literal is, so no literal bound makes ordering exact: the VM's comparison is signed 32-bit
      // (`ScrOpLess`, `ScriptInterp.h:608`).
      final equal = compilePlain(
        'duty := @Fan2.Duty\n'
        'bool full = duty == 4294967295\n',
      );
      expect(equal.ok, isTrue, reason: equal.refusalText);
      for (final op in ['<', '<=', '>', '>=']) {
        final ordered = compilePlain(
          'duty := @Fan2.Duty\n'
          'bool result = duty $op 100\n',
        );
        expect(ordered.ok, isFalse, reason: '`$op` compiled');
        // ignore: avoid_print
        print('--- duty $op 100: ${ordered.refusalText}');
        expect(faultName(ordered), 'SCRIPT_COMPILE_UINT32_RANGE');
        expect(ordered.refusalText, contains('signed'));
      }
    });
  });

  group('A: a text entry names its fields, and there are no rows', () {
    /// The akyirr archive's slot 0 in its own shape: `Temperature regulation` with two `Number`
    /// inputs, no `binding` field (the archive predates it), and no document.
    BackupScript akyirrSlotZero() => const BackupScript(
      slot: 0,
      functionName: 'Temperature regulation',
      properties: ['Load on boot', 'Run on load'],
      inputs: [
        BackupScriptValue(
          name: 'Target temperature',
          type: 'Number',
          size: 4,
          value: 30.0,
        ),
        BackupScriptValue(name: 'P constant', type: 'Number', size: 4, value: 4.0),
      ],
      outputs: [],
      variables: [],
      constants: [],
      lines: [],
    );

    test('the text compiles against the target walk, with no rows array', () {
      final entry = BackupScript.fromText(
        0,
        'duty := @Fan2.Duty\n'
        'lux := @Panel.Lux\n'
        '@Fan2.Duty = 40\n'
        '@Panel.Lux = lux + 1.0\n',
        functionName: 'Duty and lux',
        properties: const ['Load on boot'],
      );
      // A text entry stores NO rows and no declarations: the document is the whole definition.
      expect(entry.inputs, isEmpty);
      expect(entry.outputs, isEmpty);
      expect(entry.text, isNotNull);

      final fields = scriptFieldsForLive(target());
      final compiled = compileArchivedScript(entry, fields: fields);
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      // The fields the text names, and nothing else: the map it resolved against is the target's
      // own walk (two fields), and the image links exactly the two the document names.
      final named = [
        for (final b in compiled.compiled!.source.bindings) b.target,
      ]..sort();
      // ignore: avoid_print
      print(
        '--- text-only compile: ${compiled.image!.length} B, target walk ${fields.length} '
        'field(s), links ${named.length}: ${compiled.summaryLine}\n'
        '${listing(compiled.image!)}',
      );
      expect(named, [
        blockInfo(0x04, 1, 1, 0),
        blockInfo(0x06, 0, 1, 0),
      ]);
      expect(RegExp('WriteField').allMatches(listing(compiled.image!)).length, 2);
    });

    test('a field the target does not have refuses by kind, naming block, field, key', () {
      for (final (text, named) in [
        ('x := @Fan3.Duty\nnumber n = x\n', '@Fan3.Duty'),
        ('x := @Script_2.Input[5]\nnumber n = x\n', '@Script_2.Input[5]'),
        ('x := @Script_2.Input\nnumber n = x\n', '@Script_2.Input'),
      ]) {
        final entry = BackupScript.fromText(4, text);
        final compiled = compileArchivedScript(
          entry,
          fields: scriptFieldsForLive(target()),
        );
        expect(compiled.ok, isFalse, reason: '$named compiled');
        // ignore: avoid_print
        print('--- $named: ${compiled.refusalText}');
        expect(faultName(compiled), 'SCRIPT_COMPILE_NO_BINDING');
        expect(compiled.refusalText, contains(named));
      }
    });

    test('a row with no counterpart on the target is a missing field by name', () {
      final entry = akyirrSlotZero();
      final compiled = compileArchivedScript(
        entry,
        fields: scriptFieldsForLive(target()),
      );
      expect(compiled.ok, isFalse);
      // ignore: avoid_print
      print('--- akyirr slot 0, no rows on the target: ${compiled.refusalText}');
      expect(compiled.refusal!.name, 'SCRIPT_ARCHIVE_MISSING_ROW');
      // Named by block, field, key AND the archive's own row name - both rows, not just the first.
      expect(compiled.refusalText, contains('Script 0.Input[0] "Target temperature"'));
      expect(compiled.refusalText, contains('Script 0.Input[1] "P constant"'));
    });

    test('a target that still answers the rows restores through the hint', () {
      // The shape a device answered before firmware t_0f9e4c89: the register carried `Script
      // 0.Input[0..1]`. The hint LOCATES those fields; it does not make them.
      final fields = scriptFieldsForLive(target(scriptRows: true));
      final compiled = compileArchivedScript(akyirrSlotZero(), fields: fields);
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      // ignore: avoid_print
      print(
        '--- hint restore: ${compiled.image!.length} B\n'
        'text:\n${compiled.text}'
        '${listing(compiled.image!)}',
      );
      // The declarations became aliases to the two rows the target answered, key 1 included -
      // the key the row was written to, not the field's lowest key. A declaration with no access
      // emits no link, so the evidence is the image's input-default block, which names every
      // declared row and its bytes.
      final defaults = scriptDeclaredInputs(compiled.image!);
      expect(defaults.ok, isTrue, reason: defaults.problem);
      final bound = [for (final input in defaults.inputs) input.field]..sort();
      expect(bound, [
        blockInfo(scriptTypeForIndex(0), scriptInstanceForIndex(0), scriptInputField, 0),
        blockInfo(scriptTypeForIndex(0), scriptInstanceForIndex(0), scriptInputField, 1),
      ]);
      // The hint's text names the fields by number AND key, so the row it binds is the row it
      // means: a conversion that dropped the key would bind key 0 twice. Every level is written -
      // the type, the instance, the field and the key (card t_10773674) - because a block type and
      // a field with no instance between them states no address.
      expect(
        compiled.text,
        contains(
          'Target_temperature := @${scriptTypeForIndex(0)}.'
          '${scriptInstanceForIndex(0)}.$scriptInputField ',
        ),
      );
      expect(
        compiled.text,
        contains(
          'P_constant := @${scriptTypeForIndex(0)}.'
          '${scriptInstanceForIndex(0)}.$scriptInputField.1',
        ),
      );
    });
  });
}
