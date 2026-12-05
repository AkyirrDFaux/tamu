/// A keyed register reference (`@Block.Field[k]`) and a script's own rows in the field map.
///
/// Card `t_579e5b5e` (language gaps 1 and 3 of the akyirr rewrite):
///
///  * `@Block.Field[k]` names ONE key of a multi-key field - a literal key and a computed one -
///    and resolves to that key's own `BlockInfo`, so the read and the write that follow are
///    ordinary link accesses;
///  * a key the field does not have is refused as `SCRIPT_COMPILE_NO_KEY` naming the key and the
///    field, and a key on a single-value field as `SCRIPT_COMPILE_SINGLE_VALUE_KEY`;
///  * a loaded script's own rows (`Script_<slot>.Input[k]` / `.Output[k]`) are in the field map, so
///    the five cross-script links of the rig compile;
///  * the retired `Extract` statement's use - one element of a multi-cell value - is the language's
///    own subscript, and compiles.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/name_fold.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_printer.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

/// The dynamic bank the rig's eye blocks live in (`Dynamic[1]`/`Dynamic[2]` in the archive's
/// words): one block type, one instance per block.
final int leftEyeType = dynamicTypeForIndex(1);

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

/// The device the compile is given, as the one builder makes it from a walk: the eye block's keyed
/// rows (key 0 is the dict marker at size 0, key 4 the notification colour, key 5 a number), the
/// gyro vector, one single-value field, and the rows three loaded scripts expose.
///
/// The counts are the rig's own: `Script_2` (Lid timer) declares six inputs, `Script_4` (Emote
/// selector) one `Enum`, and `Script_1` (Eye movement) two 28-byte matrix outputs.
Map<String, ScriptFieldBinding> deviceFields() => scriptFieldsFromSites([
  for (final row in [
    (key: 0, type: DataType.texture, size: 0),
    (key: 4, type: DataType.colour, size: 4),
    (key: 5, type: DataType.number, size: 4),
  ])
    (
      blockType: leftEyeType,
      instance: 1,
      blockName: 'Left Eye',
      field: 10,
      key: row.key,
      fieldName: 'Field 10',
      meta: ValueInfo(type: row.type.value, size: row.size),
    ),
  (
    blockType: 0x05,
    instance: 0,
    blockName: 'Acc Gyr',
    field: 1,
    key: 0,
    fieldName: 'Gyro',
    meta: ValueInfo(type: DataType.vector.value, size: 12),
  ),
  // ONE value: a subscript on it is meaningless and must be refused, never read as the field.
  (
    blockType: 0x06,
    instance: 0,
    blockName: 'Panel',
    field: 1,
    key: 0,
    fieldName: 'Lux',
    meta: ValueInfo(type: DataType.number.value, size: 4),
  ),
  ...scriptRowSites(1, [
    (
      field: scriptOutputField,
      key: 0,
      fieldName: 'Output',
      type: DataType.matrix.value,
      size: 28,
      readOnly: true,
    ),
    (
      field: scriptOutputField,
      key: 1,
      fieldName: 'Output',
      type: DataType.matrix.value,
      size: 28,
      readOnly: true,
    ),
  ]),
  ...scriptRowSites(2, [
    (
      field: scriptInputField,
      key: 0,
      fieldName: 'Input',
      type: DataType.integer.value,
      size: 4,
      readOnly: false,
    ),
    (
      field: scriptInputField,
      key: 2,
      fieldName: 'Input',
      type: DataType.bool_.value,
      size: 1,
      readOnly: false,
    ),
    (
      field: scriptInputField,
      key: 5,
      fieldName: 'Input',
      type: DataType.bool_.value,
      size: 1,
      readOnly: false,
    ),
  ]),
  ...scriptRowSites(4, [
    (
      field: scriptInputField,
      key: 0,
      fieldName: 'Input',
      type: DataType.enum_.value,
      size: 1,
      readOnly: false,
    ),
  ]),
]);

/// Compiles with the optimiser off, so the listing quoted in the handoff is the lowering itself
/// and not a pass-rewritten stream (the optimiser's own effect is a different card).
ScriptTextCompile compilePlain(String text) =>
    compileScriptText(text, fields: deviceFields(), optimize: false);

/// One instruction per line: `index mnemonic parameter`.
String listing(List<int> image) {
  final d = ScriptDisassembler.disassemble(image);
  return [
    for (final i in d.instructions)
      '${i.index.toString().padLeft(3)} ${i.mnemonic.padRight(12)} ${i.parameterText}',
  ].join('\n');
}

void main() {
  group('a key of a multi-key field', () {
    test('a literal key is that key\'s own address', () {
      final compiled = compilePlain(
        'px := @Left_Eye.Field_10[4]\n'
        'px = 0.5\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.diagnostics.map((d) => d.text).join('\n'));
      final body = compiled.compiled!;
      final link = body.source.bindings.single;
      // The eye block is Dynamic[1], field 10, KEY 4 - not key 0, which is the dict marker.
      expect(link.target, blockInfo(leftEyeType, 1, 10, 4));
      expect(link.target, isNot(blockInfo(leftEyeType, 1, 10, 0)));
      expect(link.offset, 0);
      expect(link.length, 4);
      expect(link.cells, 1);
      final listingText = listing(body.image);
      // ignore: avoid_print
      print('--- @Left_Eye.Field_10[4] write, ${body.image.length} B\n$listingText');
      expect(listingText, contains('WriteField'));
    });

    test('a literal past +-32767 is still a key: the Q16 pool is for values, not keys', () {
      final compiled = compilePlain(
        'px := @Left_Eye.Field_10[5]\n'
        'px = 1\n',
      );
      expect(compiled.ok, isTrue);
      expect(
        compiled.compiled!.source.bindings.single.target,
        blockInfo(leftEyeType, 1, 10, 5),
      );
    });

    test('a computed key resolves through a const and through literal arithmetic', () {
      final viaConst = compilePlain(
        'const index NOTIFY_KEY = 4\n'
        'px := @Left_Eye.Field_10[NOTIFY_KEY]\n'
        'px = 0.5\n',
      );
      expect(viaConst.ok, isTrue, reason: viaConst.diagnostics.map((d) => d.text).join('\n'));
      final viaSum = compilePlain(
        'px := @Left_Eye.Field_10[2 + 2]\n'
        'px = 0.5\n',
      );
      expect(viaSum.ok, isTrue, reason: viaSum.diagnostics.map((d) => d.text).join('\n'));
      final literal = compilePlain(
        'px := @Left_Eye.Field_10[4]\n'
        'px = 0.5\n',
      );
      final want = literal.compiled!.source.bindings.single.target;
      expect(viaConst.compiled!.source.bindings.single.target, want);
      expect(viaSum.compiled!.source.bindings.single.target, want);
      // Literal arithmetic and the plain literal are the same text to the compile: one address,
      // one body. A `const` key adds its own data word, so only its ADDRESS is compared.
      expect(viaSum.compiled!.image, literal.compiled!.image);
    });

    test('a key the field does not have is refused BY KIND, naming key and field', () {
      final outcome = compileScriptDocument(
        'px := @Left_Eye.Field_10[9]\n'
        'px = 0.5\n',
        fields: deviceFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- missing key: ${refusal.text}');
      expect(refusal.name, ScriptCompileFault.missingKey.name);
      expect(refusal.name, 'SCRIPT_COMPILE_NO_KEY');
      expect(refusal.message, contains('key 9'));
      expect(refusal.message, contains('@Left_Eye.Field_10'));
      expect(refusal.message, contains('0, 4, 5'));
      expect(refusal.line, 1);
    });

    test('a key on a single-value field is refused by its own kind', () {
      final outcome = compileScriptDocument(
        'lux := @Panel.Lux[0]\n'
        'lux = 1\n',
        fields: deviceFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- single value: ${refusal.text}');
      expect(refusal.name, 'SCRIPT_COMPILE_SINGLE_VALUE_KEY');
      expect(refusal.message, contains('@Panel.Lux[0]'));
      expect(refusal.message, contains('holds one value'));
    });

    test('a key the compile cannot fold has no address, and is refused by name', () {
      final outcome = compileScriptDocument(
        'index i\n'
        'px := @Left_Eye.Field_10[i]\n'
        'px = 0.5\n',
        fields: deviceFields(),
      );
      expect(outcome.ok, isFalse);
      // ignore: avoid_print
      print('--- unfolded key: ${outcome.refusal?.text ?? outcome.diagnostics.map((d) => d.text).join(' | ')}');
      expect(outcome.refusal?.name, 'SCRIPT_COMPILE_MALFORMED');
      expect(outcome.refusal?.message, contains('not a whole number'));
    });

    test('an inline store writes the key too', () {
      final compiled = compilePlain('@Left_Eye.Field_10[4] = 1.0\n');
      expect(compiled.ok, isTrue, reason: compiled.diagnostics.map((d) => d.text).join('\n'));
      expect(
        compiled.compiled!.source.bindings.single.target,
        blockInfo(leftEyeType, 1, 10, 4),
      );
      // ignore: avoid_print
      print('--- inline keyed store\n${listing(compiled.compiled!.image)}');
    });

    test('the key survives the printer, so an edited line keeps its address', () {
      final parse = parseScriptText(
        'px := @Left_Eye.Field_10[2 + 2]\n'
        'px = 0.5\n',
      );
      expect(parse.ok, isTrue, reason: parse.report);
      final printed = printScript(parse.program!);
      expect(printed, contains('px := @Left_Eye.Field_10[2 + 2]'));
    });
  });

  group("a script's own rows in the field map", () {
    test('the five cross-script links of the rig compile', () {
      // Slot 4 (Emote selector) reading the eye block's two output matrices, and slot 7's writes
      // into slot 2's inputs plus slot 4's `Emote`: the wiring ScriptRewrite.md calls gap 3.
      final text =
          'lidL := @Script_1.Output[0]\n'
          'lidR := @Script_1.Output[1]\n'
          'force := @Script_2.Input[2]\n'
          'periodic := @Script_2.Input[5]\n'
          '@Script_4.Input[0] = 2\n'
          '@Script_2.Input[5] = true\n'
          'number lift = 0\n'
          'bool flag = false\n'
          'lift = lidL[0]\n'
          'lift = lidR[1]\n'
          'flag = force\n'
          'flag = periodic\n';
      final compiled = compilePlain(text);
      expect(compiled.ok, isTrue, reason: compiled.diagnostics.map((d) => d.text).join('\n'));
      final body = compiled.compiled!;
      final targets = [for (final b in body.source.bindings) b.target];
      expect(targets, contains(blockInfo(scriptTypeForIndex(1), 1, scriptOutputField, 0)));
      expect(targets, contains(blockInfo(scriptTypeForIndex(1), 1, scriptOutputField, 1)));
      expect(targets, contains(blockInfo(scriptTypeForIndex(2), 2, scriptInputField, 2)));
      expect(targets, contains(blockInfo(scriptTypeForIndex(2), 2, scriptInputField, 5)));
      expect(targets, contains(blockInfo(scriptTypeForIndex(4), 4, scriptInputField, 0)));
      // ignore: avoid_print
      print(
        '--- five cross-script links, ${body.image.length} B\n'
        'links: ${[for (var i = 0; i < body.source.bindings.length; i++) '${i}:${body.source.bindings[i].target.toRadixString(16)}/${body.source.bindings[i].length}B'].join(' ')}\n'
        '${listing(body.image)}',
      );
    });

    test('an output row is read-only: writing one is refused by kind', () {
      final outcome = compileScriptDocument(
        '@Script_1.Output[0] = 1\n',
        fields: deviceFields(),
      );
      expect(outcome.ok, isFalse);
      expect(outcome.refusal!.name, 'SCRIPT_COMPILE_READ_ONLY_BINDING');
    });

    test('an input row is one cell even at one byte, by ScrCellSpan', () {
      final compiled = compilePlain(
        'force := @Script_2.Input[2]\n'
        'index flag = 0\n'
        'flag = force\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.diagnostics.map((d) => d.text).join('\n'));
      final link = compiled.compiled!.source.bindings.single;
      expect(link.length, 1, reason: 'the link keeps the row byte length');
      expect(link.cells, 1, reason: '(1 + 3) ~/ 4 is the firmware ScrCellSpan');
    });

    test('the archive entry states the rows a target has not loaded', () {
      // Slot 4's `Emote` and slot 2's `Periodic blink`, from the archive's own declarations: the
      // device cannot answer for a slot it has not loaded, and a restore compiles before the load.
      final scripts = [
        const BackupScript(
          slot: 4,
          functionName: 'Emote selector',
          properties: ['Load on boot'],
          inputs: [
            BackupScriptValue(name: 'Emote', type: 'Enum', size: 1),
          ],
          outputs: [],
          variables: [],
          constants: [],
          lines: [],
        ),
        const BackupScript(
          slot: 2,
          functionName: 'Lid timer',
          properties: ['Load on boot'],
          inputs: [
            BackupScriptValue(name: 'Blink delay', type: 'Index', size: 4),
            BackupScriptValue(name: 'Movement time', type: 'Index', size: 4),
            BackupScriptValue(name: 'Force close', type: 'Bool', size: 1),
          ],
          outputs: [],
          variables: [],
          constants: [],
          lines: [],
        ),
      ];
      final fields = scriptFieldsFromSites(archivedScriptRowSites(scripts));
      expect(
        fields['Script 4.Input[0]']!.target,
        blockInfo(scriptTypeForIndex(4), 4, scriptInputField, 0),
      );
      expect(fields['Script 4.Input[0]']!.size, 1);
      expect(
        fields['Script 2.Input[2]']!.target,
        blockInfo(scriptTypeForIndex(2), 2, scriptInputField, 2),
      );
      final compiled = compileScriptText(
        '@Script_4.Input[0] = 2\n',
        fields: fields,
        optimize: false,
      );
      expect(compiled.ok, isTrue, reason: compiled.diagnostics.map((d) => d.text).join('\n'));
    });

    test('the name is the slot the register addresses, and folds like any other', () {
      expect(scriptRowBlockName(2), 'Script 2');
      expect(foldScriptName('Script_2.Input[5]'), 'Script 2.Input[5]');
    });
  });

  group('the retired Extract statement', () {
    test('one element of a multi-cell field is the language\'s own subscript', () {
      // `Extract -> gx g 2#0` of the old form, written as the scale matrix's element 0.
      final compiled = compilePlain(
        'g := @Acc_Gyr.Gyro\n'
        'number gx = 0\n'
        'gx = g[0]\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.diagnostics.map((d) => d.text).join('\n'));
      final body = compiled.compiled!;
      final link = body.source.bindings.single;
      expect(link.target, blockInfo(0x05, 0, 1, 0));
      expect(link.offset, 0);
      // ignore: avoid_print
      print('--- Extract rewrite: gx = g[0]\n${listing(body.image)}');
      expect(listing(body.image), contains('ReadField'));
    });
  });
}
