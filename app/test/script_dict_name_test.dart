/// A dictionary entry addressed by its NAME (`@Block.Field.Size`), card `t_74c7dd6f`.
///
/// The owner's ruling (2026-12-06, verbatim): *"A key can shift in some cases, therefore it should
/// not be looped over... Additionally keys in some fields (dictionaries) are already named,
/// therefore we could address them as @LeftEye.Field_3.Size"*.
///
/// The new address form (card `t_e35cff41`) writes the field by its NAME when the setup states
/// one, so these fields are named `Pupil` (2), `Iris` (3) and `Lid` (10) and the texts below say
/// `@Left_Eye.Lid.Colour_1`; `Field_10` is a walk label, not a name, and no longer compiles.
///
///  * the name resolves through the field's own dict type to the key index, and from there to that
///    key's own `BlockInfo` - the same address the numeric key already gives, never the field's
///    base;
///  * the same word resolves to DIFFERENT indexes on a Geometry and a Texture field, which is the
///    stability the form exists for: the source says `Size`, the index is the implementation's;
///  * a name the dictionary does not declare is refused by its own kind, naming the field and the
///    name and listing no keys; a name on a field that is not a dictionary is refused by another;
///  * a bare index still works and compiles to the identical image;
///  * the name survives the printer, and the decompiler writes a keyed access back as the name when
///    it is told the field's dict type - with the round trip byte for byte either way.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/render_dict.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_printer.dart';
import 'package:tamuapp/core/script_symbolic.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart';

/// The dynamic bank the rig's eye blocks live in (`Dynamic[1]`/`Dynamic[2]` in the archive's words).
final int leftEyeType = dynamicTypeForIndex(1);

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

/// The device the compile is given, with the keys the akyirr archive actually holds
/// (`akyirr_setup.zip`, `1_Tamu_v2.0A.json`, blocks `Left Eye` = `Dynamic[1]`):
///
///  * `Pupil` (field 2) is a GEOMETRY dict (key 0 marker) and holds key 3 (a 28-byte matrix), key 4
///    (`Size`, a Number) and key 5 (`Fade`);
///  * `Iris` (field 3) is a TEXTURE dict and holds key 3 (`Size`, a Number);
///  * `Lid` (field 10) is a TEXTURE dict and holds key 1 (`Type`, an Enum) and key 4 (`Colour 1`);
///  * `Panel.Lux` is one value: not a dictionary at all.
///
/// `Size` is key 4 on the geometry field and key 3 on the texture ones - the index moves with the
/// dict, the name does not, and that is exactly what these tests measure.
Map<String, ScriptFieldBinding> dictFields() => scriptFieldsFromSites([
  for (final row in [
    (field: 2, key: 0, type: DataType.geometry, size: 0),
    (field: 2, key: 1, type: DataType.enum_, size: 1),
    (field: 2, key: 3, type: DataType.matrix, size: 28),
    (field: 2, key: 4, type: DataType.number, size: 4),
    (field: 2, key: 5, type: DataType.number, size: 4),
    (field: 3, key: 0, type: DataType.texture, size: 0),
    (field: 3, key: 1, type: DataType.enum_, size: 1),
    (field: 3, key: 3, type: DataType.number, size: 4),
    (field: 3, key: 4, type: DataType.colour, size: 4),
    (field: 10, key: 0, type: DataType.texture, size: 0),
    (field: 10, key: 1, type: DataType.enum_, size: 1),
    (field: 10, key: 4, type: DataType.colour, size: 4),
  ])
    (
      blockType: leftEyeType,
      instance: 1,
      blockName: 'Left Eye',
      field: row.field,
      key: row.key,
      fieldName: switch (row.field) {
        2 => 'Pupil',
        3 => 'Iris',
        10 => 'Lid',
        _ => 'Field ${row.field}',
      },
      meta: ValueInfo(type: row.type.value, size: row.size),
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

/// The same device without Iris's key-0 marker: the field's keys are there but nothing states
/// which dictionary they belong to, so a NAME cannot be resolved - only an index.
Map<String, ScriptFieldBinding> unmarkedDictFields() => scriptFieldsFromSites([
  for (final row in [
    (key: 1, type: DataType.enum_, size: 1),
    (key: 3, type: DataType.number, size: 4),
  ])
    (
      blockType: leftEyeType,
      instance: 1,
      blockName: 'Left Eye',
      field: 3,
      key: row.key,
      fieldName: 'Iris',
      meta: ValueInfo(type: row.type.value, size: row.size),
    ),
]);

/// Compiles with the optimiser off, so the listing quoted below is the lowering itself.
ScriptTextCompile compilePlain(
  String text, [
  Map<String, ScriptFieldBinding>? fields,
]) => compileScriptText(
  text,
  fields: fields ?? dictFields(),
  optimize: false,
  properties: 0x8,
);

/// One instruction per line: `index mnemonic parameter`.
String listing(List<int> image) {
  final d = ScriptDisassembler.disassemble(image);
  return [
    for (final i in d.instructions)
      '${i.index.toString().padLeft(3)} ${i.mnemonic.padRight(12)} ${i.parameterText}',
  ].join('\n');
}

void main() {
  group('a dictionary entry addressed by name', () {
    test('the name resolves through the field dict type to that key own address', () {
      // Geometry: `Size` is key 4. The field's base address is key 0, the dict marker.
      final compiled = compilePlain('@Left_Eye.Pupil.Size = 9.0\n');
      expect(
        compiled.ok,
        isTrue,
        reason: compiled.diagnostics.map((d) => d.text).join('\n'),
      );
      final body = compiled.compiled!;
      final link = body.source.bindings.single;
      // ignore: avoid_print
      print(
        '--- @Left_Eye.Pupil.Size = 9.0 -> ${body.image.length} B\n'
        '${listing(body.image)}\n'
        '    link  target 0x${link.target.toRadixString(16).padLeft(8, '0')} '
        'offset ${link.offset} length ${link.length} '
        '(field base 0x${blockInfo(leftEyeType, 1, 2).toRadixString(16).padLeft(8, '0')})',
      );
      expect(link.target, blockInfo(leftEyeType, 1, 2, 4));
      expect(link.target, isNot(blockInfo(leftEyeType, 1, 2, 0)));
      expect(link.length, 4);
    });

    test('the same word is two different keys, one per dictionary', () {
      // Texture: `Size` is key 3. Same source word, different index - the index is the dict's.
      final geometry = compilePlain('@Left_Eye.Pupil.Size = 9.0\n');
      final texture = compilePlain('@Left_Eye.Iris.Size = 9.0\n');
      expect(
        texture.ok,
        isTrue,
        reason: texture.diagnostics.map((d) => d.text).join('\n'),
      );
      final geometryKey = geometry.compiled!.source.bindings.single.target & 0xFF;
      final textureKey = texture.compiled!.source.bindings.single.target & 0xFF;
      // ignore: avoid_print
      print(
        '--- Size is key $geometryKey on the Geometry field 2 '
        '(0x101 -> "${renderDictKeyName(geometryDictType, geometryKey)}") and key $textureKey '
        'on the Texture field 3 '
        '(0x102 -> "${renderDictKeyName(textureDictType, textureKey)}")',
      );
      expect(geometryKey, 4);
      expect(textureKey, 3);
      expect(
        texture.compiled!.source.bindings.single.target,
        blockInfo(leftEyeType, 1, 3, 3),
      );
    });

    test('a name with an underscore folds to the stored name', () {
      // The dictionary stores `Colour 1`; a script writes `Colour_1` (the one fold, t_0e299b2c).
      final compiled = compilePlain('@Left_Eye.Lid.Colour_1 = 0xFF00FF00\n');
      expect(
        compiled.ok,
        isTrue,
        reason: compiled.diagnostics.map((d) => d.text).join('\n'),
      );
      final body = compiled.compiled!;
      // ignore: avoid_print
      print(
        '--- @Left_Eye.Lid.Colour_1 = 0xFF00FF00 -> ${body.image.length} B\n'
        '${listing(body.image)}',
      );
      expect(
        body.source.bindings.single.target,
        blockInfo(leftEyeType, 1, 10, 4),
      );
    });

    test('a bare index still works and compiles to the identical image', () {
      final byName = compilePlain('@Left_Eye.Pupil.Size = 9.0\n');
      final byIndex = compilePlain('@Left_Eye.Pupil[4] = 9.0\n');
      expect(byName.ok, isTrue);
      expect(byIndex.ok, isTrue);
      expect(byName.compiled!.image, byIndex.compiled!.image);
      expect(
        sha256Hex(byName.compiled!.image),
        sha256Hex(byIndex.compiled!.image),
      );
    });

    test('a name the dictionary does not declare is refused by its own kind', () {
      // `Fade` is a GEOMETRY key (5); a Texture dict has no such entry. The refusal names the field
      // and the name, says the keys are named, and lists NO index - a typo must be visible.
      final outcome = compileScriptDocument(
        '@Left_Eye.Lid.Fade = 1.0\n',
        fields: dictFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- unknown entry name: ${refusal.text}');
      expect(refusal.name, 'SCRIPT_COMPILE_NO_KEY_NAME');
      expect(refusal.name, ScriptCompileFault.missingKeyName.name);
      expect(refusal.message, contains('@Left_Eye.Lid.Fade'));
      expect(refusal.message, contains('"Fade"'));
      expect(refusal.message, contains('named'));
      // Nothing is listed: not the keys the field holds, not a suggestion.
      expect(refusal.message, isNot(contains('(0, 1, 4)')));
      expect(refusal.message, isNot(contains('key(s)')));
      expect(refusal.line, 1);
    });

    test('a name the dictionary HAS but this field does not hold names the key', () {
      // `Colour 2` is a real Texture name (key 5) and Lid (field 10) holds keys 0, 1 and 4: the name is
      // right and the ADDRESS is missing, so the refusal is the missing-key kind.
      final outcome = compileScriptDocument(
        '@Left_Eye.Lid.Colour_2 = 0xFF00FF00\n',
        fields: dictFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- entry the field does not hold: ${refusal.text}');
      expect(refusal.name, 'SCRIPT_COMPILE_NO_KEY');
      expect(refusal.message, contains('key 5'));
      expect(refusal.message, contains('(0, 1, 4)'));
    });

    test('the card example on this rig: Lid is a Texture dict with no Size row', () {
      // The card's name route is `@LeftEye.Field_10.Size` on a setup that names the field; here the
      // Lid (field 10) holds keys 0 (the Texture marker), 1 (Type) and 4 (Colour 1) - so the NAME
      // resolves (Texture `Size` is key 3) and the ADDRESS is what the field lacks. The compile
      // says exactly that, and does not invent a row.
      final outcome = compileScriptDocument(
        '@Left_Eye.Lid.Size = 9.0\n',
        fields: dictFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- @Left_Eye.Lid.Size on this archive: ${refusal.text}');
      expect(refusal.name, 'SCRIPT_COMPILE_NO_KEY');
      expect(refusal.message, contains('key 3'));
      expect(refusal.message, contains('(0, 1, 4)'));
    });

    test('a name on a field that is not a dictionary is refused by its own kind', () {
      final outcome = compileScriptDocument(
        '@Panel.Lux.Size = 1.0\n',
        fields: dictFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- name on a non-dictionary: ${refusal.text}');
      expect(refusal.name, 'SCRIPT_COMPILE_NAME_NOT_DICTIONARY');
      expect(refusal.name, ScriptCompileFault.nameOnNonDictionary.name);
      expect(refusal.message, contains('@Panel.Lux.Size'));
      expect(refusal.message, contains('@Panel.Lux'));
      expect(refusal.message, contains('not a dictionary'));
    });

    test('without a dict marker the field states no names, and the name is refused', () {
      final outcome = compileScriptDocument(
        '@Left_Eye.Iris.Size = 9.0\n',
        fields: unmarkedDictFields(),
      );
      expect(outcome.ok, isFalse);
      final refusal = outcome.refusal!;
      // ignore: avoid_print
      print('--- unmarked field: ${refusal.text}');
      expect(refusal.name, 'SCRIPT_COMPILE_NAME_NOT_DICTIONARY');
      // The index still resolves, because a key needs no dictionary - only a name does.
      final byIndex = compileScriptText(
        '@Left_Eye.Iris[3] = 9.0\n',
        fields: unmarkedDictFields(),
        optimize: false,
      );
      expect(byIndex.ok, isTrue);
    });

    test('the dictionary marker has no value, and its name is refused', () {
      final outcome = compileScriptDocument(
        '@Left_Eye.Pupil.Dictionary = 1.0\n',
        fields: dictFields(),
      );
      expect(outcome.ok, isFalse);
      // ignore: avoid_print
      print('--- marker: ${outcome.refusal?.text}');
      expect(outcome.refusal?.name, 'SCRIPT_COMPILE_BINDING_TYPE');
      expect(outcome.refusal?.message, contains('marker'));
    });

    test('the name survives the printer, so an edited line keeps its access', () {
      final parse = parseScriptText(
        'px := @Left_Eye.Lid.Colour_1\n'
        'px = 0xFF00FF00\n',
      );
      expect(parse.ok, isTrue, reason: parse.report);
      final printed = printScript(parse.program!);
      // ignore: avoid_print
      print('--- printed:\n$printed');
      expect(printed, contains('px := @Left_Eye.Lid.Colour_1'));
      // The printed text compiles to the same access.
      final reparsed = compilePlain(printed);
      expect(
        reparsed.ok,
        isTrue,
        reason: reparsed.diagnostics.map((d) => d.text).join('\n'),
      );
      expect(
        reparsed.compiled!.source.bindings.single.target,
        blockInfo(leftEyeType, 1, 10, 4),
      );
    });

    test('the symbolic view keeps the name as one atom, so an edit rewrites the access', () {
      // The editor edits the SYMBOLIC projection: an atom exists only when the text at its
      // line/column equals the written source, so a name the projection needed to normalise would
      // lose its atom and the row would stop being editable in place.
      const text = '@Left_Eye.Lid.Colour_1 = 0xFF00FF00\n';
      final document = ScriptSymbolicDocument.parse(text);
      final atoms = [
        for (final atom in document.atoms)
          if (atom.kind == ScriptSymbolicAtomKind.field) atom.text,
      ];
      // ignore: avoid_print
      print('--- field atoms: $atoms; reassembled == source: '
          '${symbolicRoundTrip(document) == text}');
      expect(atoms, ['@Left_Eye.Lid.Colour_1']);
      expect(symbolicRoundTrip(document), text);
    });

    test('an inline name and a key cannot be written for one address', () {
      final parse = parseScriptText('@Left_Eye.Lid.Colour_1[4] = 0xFF00FF00\n');
      expect(parse.ok, isFalse);
      // ignore: avoid_print
      print('--- name and index together: ${parse.report}');
      expect(parse.report, contains('never both'));
    });
  });

  group('the decompiler writes a keyed access by name', () {
    const text = '@Left_Eye.Lid.Colour_1 = 0xFF00FF00\n';
    List<int> body() {
      final compiled = compilePlain(text);
      expect(compiled.ok, isTrue);
      return compiled.compiled!.image;
    }

    test('with the dict type known the entry is the NAME, and the round trip holds', () {
      final image = body();
      final result = decompileScriptBody(image, dictTypes: {
        blockInfo(leftEyeType, 1, 10, 0) & ~0xFF: textureDictType,
      });
      // ignore: avoid_print
      print(
        '--- decompiled by name:\n${result.text}\n'
        '${result.summaryLine}',
      );
      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('@Left_Eye.Lid.Colour_1'));
      expect(result.text, isNot(contains('Lid[')));
      expect(sha256Hex(image), result.bodySha256);
      expect(sha256Hex(image), result.reportedSha256);
    });

    test('without the dict type the index is written, and it is still exact', () {
      final image = body();
      final result = decompileScriptBody(image);
      // ignore: avoid_print
      print(
        '--- decompiled by index:\n${result.text}\n'
        '${result.summaryLine}',
      );
      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('@Left_Eye.Lid[4]'));
      expect(sha256Hex(image), result.reportedSha256);
    });
  });
}
