/// One address form for a register field, in text: names or numbers, per component, and mixing
/// (card `t_e35cff41`; owner 2026-12-06: *"each field uses either a name (@LeftEye.Pupil.Size for
/// dynamic, @Fan[0].Value for static instance) or an index (@152.1.5.4, mirrors blockindex), or a
/// mix"*).
///
/// The form is `@` + block + `.` + field + an optional `.<key>`:
///  * a **name** route - `@Left_Eye.Pupil.Size`: the block's own name, the field's name, the
///    dictionary key's name;
///  * a **number** route - `@1008.1.5.3`: `type.instance.field.key`, the four levels of the
///    `BlockInfo` a `.DI` record carries;
///  * a **static block by type** - `@PWM[0].Duty`: the block type's name and the instance;
///  * any component may take either route independently - `@Left_Eye.5.Size`, `@1008.1.Pupil.3`.
///
/// The one property every test here measures: the routes do not differ. They land on one address,
/// one link entry, and - because the record states the setup's own names whichever way the text
/// wrote them - one image.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/name_fold.dart';
import 'package:tamuapp/core/render_dict.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_printer.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart';

/// `Dynamic[1]`: the type and per-bank instance the rig's `Left Eye` block answers as.
final int leftEyeType = dynamicTypeForIndex(1);
final int leftEyeInstance = dynamicInstanceForIndex(1);

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) => makeBlockInfo(
  type,
  instance,
  field,
  key,
);

/// The setup the texts below are compiled against:
///
///  * `Left Eye` (dynamic, global 1) - field 5 named `Pupil`, a TEXTURE dictionary whose key 3 is
///    `Size` (a number) and key 4 is `Colour 1`;
///  * `Fan1` / `Fan2` - two instances of the PWM block type (4), fields 0 `Frequency` and 1 `Duty`.
///
/// The names are the setup's own: `Left Eye`, `Pupil`, and the dictionary's `Size`. A walk that
/// read no name file states none of them, and [unnamedRig] is that setup.
Map<String, ScriptFieldBinding> namedRig() => scriptFieldsFromSites([
  for (final row in [
    (key: 0, type: DataType.texture, size: 0),
    (key: 1, type: DataType.enum_, size: 1),
    (key: 3, type: DataType.number, size: 4),
    (key: 4, type: DataType.colour, size: 4),
  ])
    (
      blockType: leftEyeType,
      instance: leftEyeInstance,
      blockName: 'Left Eye',
      field: 5,
      key: row.key,
      fieldName: 'Pupil',
      meta: ValueInfo(type: row.type.value, size: row.size),
    ),
  (
    blockType: 0x04,
    instance: 0,
    blockName: 'Fan1',
    field: 1,
    key: 0,
    fieldName: 'Duty',
    meta: ValueInfo(type: DataType.uint32.value, size: 4),
  ),
  (
    blockType: 0x04,
    instance: 1,
    blockName: 'Fan2',
    field: 0,
    key: 0,
    fieldName: 'Frequency',
    meta: ValueInfo(type: DataType.uint32.value, size: 4),
  ),
]);

/// The same device with no name file read: the dynamic block names nothing and its field is the
/// walk's unnamed row. Only numbers address it.
Map<String, ScriptFieldBinding> unnamedRig() => scriptFieldsFromSites([
  for (final row in [
    (key: 0, type: DataType.texture, size: 0),
    (key: 3, type: DataType.number, size: 4),
  ])
    (
      blockType: leftEyeType,
      instance: leftEyeInstance,
      blockName: '',
      field: 5,
      key: row.key,
      fieldName: '',
      meta: ValueInfo(type: row.type.value, size: row.size),
    ),
]);

/// One instruction per line: `index mnemonic parameter`.
String listing(List<int> image) {
  final d = ScriptDisassembler.disassemble(image);
  return [
    for (final i in d.instructions)
      '${i.index.toString().padLeft(3)} ${i.mnemonic.padRight(12)} ${i.parameterText}',
  ].join('\n');
}

ScriptTextCompile compilePlain(
  String text, [
  Map<String, ScriptFieldBinding>? fields,
]) => compileScriptText(
  text,
  fields: fields ?? namedRig(),
  optimize: false,
);

/// The named kind a refused compile answers with.
String faultName(ScriptDocumentCompile compiled) =>
    compiled.refusal?.name ?? compiled.errors.first.name;

void main() {
  group('one address, three routes', () {
    const byName = '@Left_Eye.Pupil.Size = 9.0\n';
    const byNumber = '@1008.1.5.3 = 9.0\n';

    test('name, number and mix compile to the same link entry', () {
      final name = compilePlain(byName);
      final number = compilePlain(byNumber);
      // The block is a number, the field and the key are names - the mix the owner describes.
      final mixed = compilePlain(
        '@$leftEyeType.$leftEyeInstance.Pupil.3 = 9.0\n',
      );
      for (final outcome in [name, number, mixed]) {
        expect(
          outcome.ok,
          isTrue,
          reason: outcome.diagnostics.map((d) => d.text).join('\n'),
        );
      }
      final link = name.compiled!.source.bindings.single;
      // ignore: avoid_print
      print(
        '--- $byName'
        '${listing(name.compiled!.image)}\n'
        '    link target 0x${link.target.toRadixString(16).padLeft(8, '0')} '
        'offset ${link.offset} length ${link.length}\n'
        '--- $byNumber'
        '${listing(number.compiled!.image)}\n'
        '    link target 0x'
        '${number.compiled!.source.bindings.single.target.toRadixString(16).padLeft(8, '0')} '
        'offset ${number.compiled!.source.bindings.single.offset} '
        'length ${number.compiled!.source.bindings.single.length}\n'
        '--- mixed\n${listing(mixed.compiled!.image)}\n'
        '    link target 0x'
        '${mixed.compiled!.source.bindings.single.target.toRadixString(16).padLeft(8, '0')} '
        'offset ${mixed.compiled!.source.bindings.single.offset} '
        'length ${mixed.compiled!.source.bindings.single.length}',
      );
      for (final outcome in [number, mixed]) {
        final other = outcome.compiled!.source.bindings.single;
        expect(other.target, link.target);
        expect(other.offset, link.offset);
        expect(other.length, link.length);
        expect(sha256Hex(outcome.compiled!.image), sha256Hex(name.compiled!.image));
      }
      expect(link.target, blockInfo(leftEyeType, leftEyeInstance, 5, 3));
    });

    test('the dictionary key by name and by number is the same key', () {
      final byNameRoute = compilePlain('@Left_Eye.Pupil.Size = 9.0\n');
      final byIndex = compilePlain('@Left_Eye.Pupil.3 = 9.0\n');
      for (final outcome in [byNameRoute, byIndex]) {
        expect(outcome.ok, isTrue, reason: outcome.diagnostics.join('\n'));
      }
      // ignore: avoid_print
      print(
        '--- Texture `Size` is key '
        '${renderDictKeyIndexOf(textureDictType, 'Size')}; by name and by index: 0x'
        '${byNameRoute.compiled!.source.bindings.single.target.toRadixString(16)} / 0x'
        '${byIndex.compiled!.source.bindings.single.target.toRadixString(16)}',
      );
      expect(
        byIndex.compiled!.source.bindings.single.target,
        byNameRoute.compiled!.source.bindings.single.target,
      );
      // The SUBSCRIPT spelling of that same key is refused, and the refusal names the component
      // form this test just compiled (owner, 2026-12-06).
      ScriptCompileRefused? refused;
      try {
        compilePlain('@Left_Eye.Pupil[3] = 9.0\n');
      } on ScriptCompileRefused catch (error) {
        refused = error;
      }
      expect(refused, isNotNull);
      // ignore: avoid_print
      print('--- subscript key: ${refused!.text}');
      expect(refused.fault, ScriptCompileFault.keyAsSubscript);
      expect(refused.problem, contains('not a subscript'));
      expect(refused.problem, contains('@Left_Eye.Pupil.3'));
    });

    test('a static block by type and instance is the same field as its numbers', () {
      // PWM is this device's block type 4, and the register address prints its type name `PWM`.
      // (`@Fan[0].Value` is the card's word for a setup whose own type name is `Fan`; the rule is
      // the type's name followed by the instance.)
      final byType = compilePlain('@PWM[0].Duty = 40\n');
      final byNumber = compilePlain('@4.0.1.0 = 40\n');
      expect(byType.ok, isTrue, reason: byType.diagnostics.join('\n'));
      expect(byNumber.ok, isTrue, reason: byNumber.diagnostics.join('\n'));
      // ignore: avoid_print
      print(
        '--- @PWM[0].Duty and @4.0.1.0: 0x'
        '${byType.compiled!.source.bindings.single.target.toRadixString(16)} / 0x'
        '${byNumber.compiled!.source.bindings.single.target.toRadixString(16)}',
      );
      expect(
        byNumber.compiled!.source.bindings.single.target,
        byType.compiled!.source.bindings.single.target,
      );
      expect(
        byType.compiled!.source.bindings.single.target,
        blockInfo(4, 0, 1, 0),
      );
      // The other fan is a different instance, not a different type.
      final second = compilePlain('@PWM[1].Frequency = 25000\n');
      expect(
        second.compiled!.source.bindings.single.target,
        blockInfo(4, 1, 0, 0),
      );
    });

    test('the printer writes each route back as it was written', () {
      for (final line in [
        '@Left_Eye.Pupil.Size = 9.5',
        '@Left_Eye.5.3 = 9.5',
        '@PWM[0].Duty = 40',
        '@4.0.1.0 = 40',
        '@Left_Eye.Pupil.3 = 9.5',
      ]) {
        final parsed = parseScriptText('$line\n');
        expect(parsed.ok, isTrue, reason: '$line: ${parsed.report}');
        final printed = printScript(parsed.program!);
        // ignore: avoid_print
        print('--- written $line -> printed ${printed.trim()}');
        expect(printed.trim(), line);
      }
    });
  });

  group('a component that is wrong is refused by kind, naming what exists', () {
    test('a bad block name lists the blocks', () {
      final outcome = compileScriptDocument(
        '@Right_Eye.Pupil.Size = 9.0\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad block: ${outcome.refusal?.text}');
      expect(outcome.ok, isFalse);
      expect(faultName(outcome), ScriptCompileFault.unresolvedBinding.name);
      expect(outcome.refusal!.message, contains('"Right_Eye"'));
      expect(outcome.refusal!.message, contains('"Left Eye"'));
      expect(outcome.refusal!.message, contains('"Fan1"'));
    });

    test('a bad field name lists the block\'s fields', () {
      final outcome = compileScriptDocument(
        '@Left_Eye.Nose.Size = 9.0\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad field: ${outcome.refusal?.text}');
      expect(outcome.ok, isFalse);
      expect(faultName(outcome), ScriptCompileFault.unresolvedBinding.name);
      expect(outcome.refusal!.message, contains('"Nose"'));
      expect(outcome.refusal!.message, contains('"Pupil" (f5)'));
    });

    test('a bad type lists the types; a bad instance lists the instances', () {
      final type = compileScriptDocument(
        '@999.0.0.0 = 1\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad type: ${type.refusal?.text}');
      expect(faultName(type), ScriptCompileFault.unresolvedBinding.name);
      expect(type.refusal!.message, contains('999'));
      expect(type.refusal!.message, contains('PWM[0]'));

      final instance = compileScriptDocument(
        '@4.7.1.0 = 1\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad instance: ${instance.refusal?.text}');
      expect(faultName(instance), ScriptCompileFault.unresolvedBinding.name);
      expect(instance.refusal!.message, contains('instance 7'));
      expect(instance.refusal!.message, contains('0, 1'));
    });

    test('a bad numeric field lists the fields', () {
      final outcome = compileScriptDocument(
        '@PWM[0].9 = 1\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad numeric field: ${outcome.refusal?.text}');
      expect(faultName(outcome), ScriptCompileFault.unresolvedBinding.name);
      expect(outcome.refusal!.message, contains('field 9'));
      expect(outcome.refusal!.message, contains('"Duty" (f1)'));
    });

    test('a bad numeric key lists the keys the field holds', () {
      final outcome = compileScriptDocument(
        '@4.0.1.9 = 1\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad numeric key: ${outcome.refusal?.text}');
      expect(faultName(outcome), ScriptCompileFault.missingKey.name);
      expect(outcome.refusal!.message, contains('key 9'));
      expect(outcome.refusal!.message, contains('(0)'));
    });

    test('a key name the dictionary does not declare is refused by its own kind', () {
      final outcome = compileScriptDocument(
        '@Left_Eye.Pupil.Nose = 1\n',
        fields: namedRig(),
      );
      // ignore: avoid_print
      print('--- bad key name: ${outcome.refusal?.text}');
      expect(faultName(outcome), ScriptCompileFault.missingKeyName.name);
      expect(outcome.refusal!.message, contains('"Nose"'));
    });
  });

  group('names and numbers never overlap', () {
    test('a row the name file does not name has no name: only its number addresses it', () {
      // What the walk hands the compile for a dynamic block whose `.DN_` file states no name
      // for this row: the block is named, the field is not (`fieldName` is ''). A label the walk
      // could print (`Field 5`) is never in the map.
      final unnamedRow = scriptFieldsFromSites([
        for (final row in [
          (key: 0, type: DataType.texture, size: 0),
          (key: 3, type: DataType.number, size: 4),
        ])
          (
            blockType: leftEyeType,
            instance: leftEyeInstance,
            blockName: 'Left Eye',
            field: 5,
            key: row.key,
            fieldName: '',
            meta: ValueInfo(type: row.type.value, size: row.size),
          ),
      ]);
      final byLabel = compileScriptDocument(
        '@Left_Eye.Field_5 = 9.0\n',
        fields: unnamedRow,
      );
      // ignore: avoid_print
      print('--- @Left_Eye.Field_5: ${byLabel.refusal?.text}');
      expect(byLabel.ok, isFalse);
      expect(faultName(byLabel), ScriptCompileFault.unresolvedBinding.name);
      expect(byLabel.refusal!.message, contains('"Field_5"'));
      // The number is how that field is written.
      final byNumber = compileScriptText(
        '@Left_Eye.5.3 = 9.0\n',
        fields: unnamedRow,
        optimize: false,
      );
      expect(byNumber.ok, isTrue, reason: byNumber.diagnostics.join('\n'));
    });

    test('a setup with no name file: the name route refuses, the numbers compile', () {
      final name = compileScriptDocument(
        '@Left_Eye.Pupil.Size = 9.0\n',
        fields: unnamedRig(),
      );
      // ignore: avoid_print
      print('--- no .DN_: ${name.refusal?.text}');
      expect(name.ok, isFalse);
      expect(faultName(name), ScriptCompileFault.unresolvedBinding.name);
      expect(name.refusal!.message, contains('"Left_Eye"'));

      final numeric = compileScriptText(
        '@$leftEyeType.$leftEyeInstance.5.3 = 9.0\n',
        fields: unnamedRig(),
        optimize: false,
      );
      expect(numeric.ok, isTrue, reason: numeric.diagnostics.join('\n'));
      expect(
        numeric.compiled!.source.bindings.single.target,
        blockInfo(leftEyeType, leftEyeInstance, 5, 3),
      );
    });

    test('a name may not begin with a numeral: the text reads it as an index', () {
      // `1st` is an index `1` and a name `st` with no separator, so the line does not parse. A
      // setup whose stored name began with a digit is refused where names are made.
      final parsed = parseScriptText('@Left_Eye.1st.Size = 9.0\n');
      // ignore: avoid_print
      print('--- @Left_Eye.1st.Size: ${parsed.report}');
      expect(parsed.ok, isFalse);
      expect(scriptAddressNameWritable('1st'), isFalse);
      expect(scriptAddressNameWritable('Pupil'), isTrue);
      expect(
        () => scriptNameTable<Object?>([
          ScriptNameEntry(block: 'Left Eye', field: '1st', value: const Object()),
        ]),
        throwsA(isA<ScriptNameStartsWithDigit>()),
      );
    });
  });
}
