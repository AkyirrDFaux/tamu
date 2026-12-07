/// The reverse interpreter on the akyirr set: the rig's own blocks, a dictionary key by name, and
/// a value whose type the stream does not fix.
///
/// Card `t_534d8640`. The owner (2026-12-06): *"@Right_Eye.3[Anything] is definetly wrong / it
/// should be @Right_Eye.3.Colour_1"* and *"if type is unknown it's acceptable to say so in the
/// variable declaration... unknown p = 0"*.
///
/// The bodies below are compiled against the rows the akyirr archive really holds
/// (`tamu-setup/akyirr/akyirr_setup.zip`, `1_Tamu_v2.0A.json`, copied into
/// `test/fixtures/di/akyirr_tamu_v2.0A.json`): the eye's Texture dict on field 3 with `Colour 1` at
/// key 4, its Geometry dict on field 2, the Subscriptions block's number and bool rows. A dynamic
/// row's entry carries a display LABEL (`Field 3`), not a name, so the address is the owner's own
/// form: the block by its name, the field by its number, the key by the dictionary's name.
///
/// The rule under test is the one the whole module is built on: a text is offered only when
/// recompiling it reproduces the body's own length and sha256 - so every quote below is a pair, and
/// the body that touches a dictionary key comes back with no `[` in it at all.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/render_dict.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart';

import 'support/akyirr_setup.dart' as setup;

/// `Dynamic[1]`, `Dynamic[2]` in the archive's words.
final int leftEyeType = dynamicTypeForIndex(1);
final int rightEyeType = dynamicTypeForIndex(2);
final int subscriptionsType = dynamicTypeForIndex(0);

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

/// The akyirr archive's rows for the blocks the bodies below touch.
///
/// A row's archive name is a LABEL (`Field 3`), so `scriptFieldsFromSites` states it as no name and
/// the field is addressed by its number - which is what `deviceRowName` is for. The matrix rows are
/// stated at the shape the CURRENT encoding gives them (a 2x3 is `0x0212` over 24 B); the archive's
/// own 28-byte rows are the legacy prefix form its age is stamped with, not a second shape.
Map<String, ScriptFieldBinding> akyirrFields() => scriptFieldsFromSites([
  for (final row in [
    (field: 2, key: 0, type: DataType.geometry.value, size: 0),
    (field: 2, key: 1, type: DataType.enum_.value, size: 1),
    (field: 2, key: 3, type: matrixTypeCode(2, 3), size: 24),
    (field: 2, key: 4, type: DataType.number.value, size: 4),
    (field: 3, key: 0, type: DataType.texture.value, size: 0),
    (field: 3, key: 1, type: DataType.enum_.value, size: 1),
    (field: 3, key: 2, type: matrixTypeCode(2, 3), size: 24),
    (field: 3, key: 3, type: DataType.number.value, size: 4),
    (field: 3, key: 4, type: DataType.colour.value, size: 4),
    (field: 3, key: 5, type: DataType.colour.value, size: 4),
    (field: 4, key: 4, type: vectorTypeCode(2), size: 8),
  ])
    (
      blockType: rightEyeType,
      instance: 2,
      blockName: 'Right Eye',
      field: row.field,
      key: row.key,
      fieldName: 'Field ${row.field}',
      meta: ValueInfo(type: row.type, size: row.size),
    ),
  for (final row in [
    (field: 0, key: 0, type: DataType.number.value, size: 4),
    (field: 1, key: 0, type: DataType.number.value, size: 4),
    (field: 4, key: 0, type: DataType.bool_.value, size: 1),
  ])
    (
      blockType: subscriptionsType,
      instance: 0,
      blockName: 'Subscriptions',
      field: row.field,
      key: row.key,
      fieldName: 'Field ${row.field}',
      meta: ValueInfo(type: row.type, size: row.size),
    ),
]);

/// The dictionary a field's key-0 marker states, for the decompiler's `dictTypes`.
Map<int, int> akyirrDictTypes() => {
  blockInfo(rightEyeType, 2, 2, 0) & ~0xFF: DataType.geometry.value,
  blockInfo(rightEyeType, 2, 3, 0) & ~0xFF: DataType.texture.value,
};

/// A field's own `ValueInfo` type, for the decompiler's `fieldTypes`.
Map<int, int> akyirrFieldTypes() => {
  for (final entry in akyirrFields().entries) entry.value.target: entry.value.type,
};

ScriptTextCompile compilePlain(String text) => compileScriptText(
  text,
  fields: akyirrFields(),
  optimize: false,
  properties: 0x8,
);

/// Compiles [source], decompiles the image against the akyirr metadata, and asserts the round trip.
ScriptDecompile measure(String source) {
  final compiled = compilePlain(source);
  expect(
    compiled.errors,
    isEmpty,
    reason: compiled.errors.map((e) => e.text).join('\n'),
  );
  final image = compiled.compiled!.image;
  // The record is evidence in its own right: the row these bodies address has NO name, so the
  // description block states an empty field name, and the reader must take it (an empty name is a
  // state the writer produces, not a broken payload). A refusal here would leave `text` null.
  final description = ScriptDescription.read(image);
  // ignore: avoid_print
  print(
    '--- description: version ${description?.version}, entries '
    '${description?.entries.length}, problem ${description?.problem}, '
    'verified ${description?.isVerified}',
  );
  final result = decompileScriptBody(
    image,
    dictTypes: akyirrDictTypes(),
    fieldTypes: akyirrFieldTypes(),
  );
  // ignore: avoid_print
  print(
    '--- source:\n$source--- recovered text:\n${result.text}\n'
    '--- ${image.length} B, body sha256 ${result.bodySha256}\n'
    '--- reproduced by ${result.reproducedBy?.label}: ${result.reportedSha256}',
  );
  expect(result.offered, isTrue, reason: result.summaryLine);
  expect(result.reportedSha256, result.bodySha256);
  expect(result.reportedSha256, sha256Hex(image));
  return result;
}

void main() {
  group('the akyirr set comes back as the language, key and all', () {
    test('a dictionary key is the address\' third component', () {
      final result = measure('@Right_Eye.3.Colour_1 = 0xFF00FF00\n');
      expect(result.text, contains('@Right_Eye.3.Colour_1'));
      expect(result.text, isNot(contains('[')));
      // The name is the dictionary's own word, and it is a key of the Texture field: `Colour 1` is
      // index 4 there (the same word is a different index on a Geometry field).
      expect(renderDictKeyNames(DataType.texture.value)![4], 'Colour 1');
    });

    test('two keys of one field, written by name, in one body', () {
      final result = measure(
        '@Right_Eye.3.Colour_1 = 0xFF00FF00\n'
        '@Right_Eye.3.Colour_2 = 0x00FF00FF\n'
        '@Right_Eye.3.3 = 9.0\n',
      );
      expect(result.text, contains('@Right_Eye.3.Colour_1'));
      expect(result.text, contains('@Right_Eye.3.Colour_2'));
      // Field 3's key 3 is the Texture dict's own `Size`, so the key's NAME comes back too.
      expect(result.text, contains('@Right_Eye.3.Size'));
      expect(result.text, isNot(contains('[')));
    });

    test('a keyed colour read into a cell is typed by the field, not guessed', () {
      final result = measure(
        'px := @Right_Eye.3.Colour_1\n'
        'colour held = px\n'
        '@Right_Eye.3.Colour_2 = held\n',
      );
      expect(result.text, contains('colour pxValue'));
      expect(result.text, isNot(contains('[')));
    });

    test('a value the stream does not type is declared unknown, and still round-trips', () {
      final result = measure(
        'unknown p = 0\n'
        'while (true):\n'
        '\tp = p + 1\n'
        '\tdelay(10)\n',
      );
      expect(result.text, contains('unknown '));
      expect(result.text, isNot(contains('\nnumber ')));
      expect(result.text, isNot(contains('unknown p = 0\nnumber')));
    });

    test('a body over the Subscriptions rows: a number read, a bool written, a colour key', () {
      final result = measure(
        'lux := @Subscriptions.0\n'
        'number level = lux\n'
        '@Subscriptions.4 = true\n'
        'if (level > 10):\n'
        '\t@Right_Eye.3.Colour_1 = 0xFF0000FF\n',
      );
      expect(result.text, contains('number luxValue'));
      expect(result.text, contains('@Subscriptions.4'));
      expect(result.text, contains('@Right_Eye.3.Colour_1'));
      expect(result.text, isNot(contains('[')));
    });
  });

  // The whole set, not one feature at a time: eight documents the rig really runs, compiled from
  // their own source and read back. Each one is a pair of facts - the body's length and sha256, and
  // the text recompiling to that same pair - because a body that comes back as *some* text is not
  // the claim the card makes.
  //
  // The set needed a local call (`Call`/`PullN`/`Copy`/`Return` over the description block's
  // `localFunction` records), `time()`, `colour(r, g, b, a)` and a `bool` cell whose only evidence
  // is `Push; Not` - each one found by a body that would not come back without it.
  group('every document of the akyirr set comes back and recompiles', () {
    const expected = <int, (String, int, String)>{
      0: (
        'Temperature regulation',
        324,
        'c5c66103fb529e10a205f0e829cc3d51ee4eb499645f0eaddc9c3ca038e2e967',
      ),
      1: (
        'Eye movement',
        658,
        '930cf46ea5f1140692e171dfe3b49ec3e3bc6411390256c8f7ef14589b6f25e8',
      ),
      2: (
        'Lid timer',
        2186,
        '3aec91805211787936391fe3701a9a87407eac7b24068821da555744af1c279a',
      ),
      3: (
        'Brightness regulation',
        1444,
        'a4e60dbd932d6c33a4304d412ca631c342f50b7f433d78542b5746fa51533c38',
      ),
      4: (
        'Emote selector',
        4727,
        '3e60b23a70f272e726b2824609735ba950d7427f60310a4f8f2ddb474b9bdc4f',
      ),
      5: (
        'Style selector',
        355,
        '714c0f6168d81819c8b36995dc14b9fbd5de13b107c25833e28c7a36a47acf45',
      ),
      6: (
        'Notification LED',
        999,
        '10749bb732c954628a82ff62a09310fd4971ba6752ae5a4280d04525ea8a143d',
      ),
      7: (
        'Lid blink switch',
        1008,
        'eb62d52e85b65abf6d52046e9af654e7207ea08df1f157dbb9c35ba0f36b2691',
      ),
    };

    test('eight of eight, length and sha256, before and after', () {
      final fields = setup.akyirrFields();
      final scripts = setup.akyirrScripts();
      expect(scripts.map((s) => s.slot).toList(), [0, 1, 2, 3, 4, 5, 6, 7]);
      for (final script in scripts) {
        final properties = 0x8 | (script.slot << 8);
        final compiled = compileScriptText(
          script.text,
          fields: fields,
          optimize: false,
          properties: properties,
        );
        expect(compiled.errors, isEmpty, reason: 'slot ${script.slot}');
        final image = compiled.compiled!.image;
        final want = expected[script.slot]!;
        expect(script.function, want.$1);
        expect(image.length, want.$2, reason: 'slot ${script.slot} length');
        expect(sha256Hex(image), want.$3, reason: 'slot ${script.slot} sha256');

        final result = decompileScriptBody(
          image,
          dictTypes: setup.akyirrDictTypes(),
          fieldTypes: setup.akyirrFieldTypes(),
        );
        expect(
          result.offered,
          isTrue,
          reason: 'slot ${script.slot}: ${result.refusal?.text}',
        );
        expect(result.reportedSha256, want.$3);

        final again = compileScriptText(
          result.text!,
          fields: fields,
          optimize: false,
          properties: properties,
        );
        expect(again.errors, isEmpty, reason: 'slot ${script.slot} recompile');
        expect(again.compiled!.image.length, want.$2,
            reason: 'slot ${script.slot} recompiled length');
        expect(sha256Hex(again.compiled!.image), want.$3,
            reason: 'slot ${script.slot} recompiled sha256');
      }
    });
  });
}
