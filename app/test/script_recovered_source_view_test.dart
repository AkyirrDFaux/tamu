/// What the app SHOWS for a stored body: the reverse interpreter's text, or its refusal.
///
/// The owner (2026-12-07): *"the decompiled script still doesn't match the language (or it isn't
/// shown that way)"*. The reverse interpreter (`core/script_decompiler.dart`) had been reading
/// eight of eight akyirr bodies back to the language for days, and no page drew its text - the
/// editor's read-only body view drew `ScriptReadable`'s structural rows (placeholder names) and
/// said nothing about a text being available.
///
/// These tests pin the two things a reader sees, because they are different things:
///
///  * a body the language can state -> `Recovered source` and the text itself, with the door that
///    reproduced it (`test/script_decompiler_akyirr_test.dart` owns the round-trip proof);
///  * a body it cannot -> `Structural fallback`, the refusal's own name and message where the text
///    would be, and the structural rows below as the labelled fallback.
///
/// The bodies are built the way the page gets them: compiled from text against the akyirr rig's
/// own rows, then read through `readOnlyScriptBody` with the type maps derived from that same
/// register (`decompilerTypeMaps`). No screenshot: `script_body_only_golden_test.dart` is the eye.
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/script_recovered_source_view.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/akyirr_setup.dart' as setup;

/// `Right Eye`, global index 2 of the dynamic range.
final int rightEyeType = dynamicTypeForIndex(2);

/// The eye rows as the akyirr capture states them: the block is named, its rows are labels
/// (`Field 3`), and a dynamic row's name lives only in its `.DN_` file - so the register's own
/// answer for these rows is their number, which is the owner's form `@Right_Eye.3.Colour_1`.
Map<String, ScriptFieldBinding> eyeRowMap() => scriptFieldsFromSites([
  for (final row in [
    (field: 2, key: 0, type: DataType.geometry.value, size: 0),
    (field: 2, key: 3, type: matrixTypeCode(2, 3), size: 24),
    (field: 3, key: 0, type: DataType.texture.value, size: 0),
    (field: 3, key: 3, type: DataType.number.value, size: 4),
    (field: 3, key: 4, type: DataType.colour.value, size: 4),
    (field: 3, key: 5, type: DataType.colour.value, size: 4),
    (field: 7, key: 0, type: DataType.geometry.value, size: 0),
    (field: 7, key: 3, type: matrixTypeCode(2, 3), size: 24),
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
]);

/// A colour key, `time()` and a local call in one body: the three things the card names, and the
/// three the reverse interpreter had to learn before the akyirr set came back.
const String _program = 'index t = 0\n'
    '() fn paint(bool dark):\n'
    '\tif (dark):\n'
    '\t\t@Right_Eye.3.Colour_2 = 0xFF0000FF\n'
    '\telse:\n'
    '\t\t@Right_Eye.3.Colour_2 = 0x00FF00FF\n'
    't = time()\n'
    '@Right_Eye.3.Colour_1 = 0xFF00FF00\n'
    'paint(true)\n'
    'if (t > 0):\n'
    '\tpaint(false)\n';

/// The body [text] compiles to against [fields], read back the way the page reads a stored file.
StoredScriptBody _bodyOf(
  String text,
  Map<String, ScriptFieldBinding> fields, {
  int slot = 3,
}) {
  final compiled = compileScriptText(
    text,
    fields: fields,
    optimize: false,
    properties: 0x8 | (slot << 8),
  );
  expect(
    compiled.errors,
    isEmpty,
    reason: compiled.errors.map((e) => e.text).join('\n'),
  );
  final maps = decompilerTypeMaps(fields);
  final body = readOnlyScriptBody(
    compiled.compiled!.image,
    fileName: 'SCR_${slot.toString().padLeft(3, '0')}',
    fieldTypes: maps.fieldTypes,
    dictTypes: maps.dictTypes,
  );
  expect(body, isNotNull);
  return body!;
}

Future<void> _pump(
  WidgetTester tester,
  StoredScriptBody body,
  Size size,
) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: ListView(
          children: [ScriptRecoveredSourceView(body: body)],
        ),
      ),
    ),
  );
  await tester.pump();
}

/// The recovered document's characters, as drawn.
String _recoveredText(WidgetTester tester) => tester
    .widget<SelectableText>(
      find.descendant(
        of: find.byKey(const ValueKey('body-recovered-text')),
        matching: find.byType(SelectableText),
      ),
    )
    .data!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final xmas = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();

  testWidgets('a body the language states is shown as RECOVERED SOURCE', (
    tester,
  ) async {
    final body = _bodyOf(_program, eyeRowMap());
    expect(body.decompiled.offered, isTrue, reason: body.decompiled.summaryLine);
    await _pump(tester, body, const Size(900, 1600));

    expect(find.text('Recovered source'), findsOneWidget);
    expect(find.text('Structural fallback'), findsNothing);

    final text = _recoveredText(tester);
    // The quote the card asks for: what the app draws, character for character.
    // ignore: avoid_print
    print('--- recovered text for ${body.decompiled.bodySha256}:\n$text');
    // The three things the card names: the dictionary key by its address, the service call, and
    // the local call - never the structural rendering's `k0`/`c0`/`@1008.0` placeholders.
    expect(text, contains('@Right_Eye.3.Colour_1'));
    expect(text, contains('Colour_2'));
    expect(text, contains('time()'));
    expect(text, contains('paint('));
    expect(text, isNot(contains('block1008')));
    expect(text, isNot(contains('c0')));
    expect(text, isNot(contains('k0')));

    // The view says where the text came from: the door that reproduced the body, and its hash.
    expect(
      find.textContaining('reproduces the stored body byte for byte'),
      findsOneWidget,
    );
    expect(find.textContaining(body.decompiled.bodySha256), findsOneWidget);

    // It is a document, not an editor: nothing to type into.
    expect(find.byType(TextField), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the akyirr slot 3 body is recovered with the register\'s own names', (
    tester,
  ) async {
    // `akyirr_setup_rewrite.json` slot 3: Brightness regulation. Its rows are NAMED by that
    // archive (`Iris fill`, `Background fill`, ...), so those are the names the text states -
    // still no placeholder - and it carries the local calls and the colour keys.
    //
    // The card asks for `@Right_Eye.3.Colour_1`, which is the ADDRESS the archive's own source
    // text writes for this store (`@Right_Eye.3.Colour_1 = colour(0, 140, 0, 255)`). The view
    // prints the same address by the name the body's description block records for it - one
    // address, two spellings: `@Right_Eye.3.Colour_1` when the register names no row (the first
    // test in this file is that form), `@Right_Eye.Iris_fill.Colour_1` when it does. Neither is
    // a placeholder; the plain `3` would be the address printed by a body that carries no name.
    final body = _bodyOf(
      setup
          .akyirrScripts()
          .firstWhere((s) => s.function == 'Brightness regulation')
          .text,
      setup.akyirrFields(),
    );
    await _pump(tester, body, const Size(900, 2400));

    final text = _recoveredText(tester);
    // ignore: avoid_print
    print('--- akyirr slot 3 (Brightness regulation):\n$text');
    expect(text, contains('@Right_Eye.Iris_fill.Colour_1'));
    expect(
      text,
      contains('@Right_Eye.Iris_fill.Colour_1 = colour(0, 140, 0, 255)'),
    );
    expect(text, contains('fn paintRight('));
    expect(text, contains('paintRight('));
    expect(text, contains('colour('));
    expect(text, isNot(contains('block1008')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the Lid timer body is recovered as the language it was written in', (
    tester,
  ) async {
    // The card's named body: "akyirr slot 3 (`Lid timer`)" is the third document of the archive
    // (slot index 2), and it is the one that carries all three things asked for - a dictionary
    // key, `time()`, and a local `place(...)` call. Its rows are NAMED by that archive, so the
    // text states `@Right_Eye.Lid_mask.Position` rather than a numeric row: the name the
    // register stores, never a placeholder. No `k0`, `c0`, `block1008` or `@1008.0`.
    final script = setup
        .akyirrScripts()
        .firstWhere((s) => s.function == 'Lid timer');
    final body = _bodyOf(
      script.text,
      setup.akyirrFields(),
      slot: script.slot,
    );
    expect(body.decompiled.offered, isTrue, reason: body.decompiled.summaryLine);
    await _pump(tester, body, const Size(900, 2400));

    final text = _recoveredText(tester);
    // ignore: avoid_print
    print('--- akyirr slot ${script.slot} (${script.function}):\n$text');
    expect(text, contains('@Right_Eye.Lid_mask.Position'));
    expect(text, contains('@Left_Eye.Lid_mask.Position'));
    expect(text, contains('time()'));
    expect(text, contains('fn place('));
    expect(text, contains('place('));
    expect(text, isNot(contains('block1008')));
    expect(text, isNot(contains('@1008.0')));
    expect(text, isNot(contains('k0')));
    expect(text, isNot(contains('c0')));
    expect(find.text('Recovered source'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a body the language cannot state is a NAMED structural fallback', (
    tester,
  ) async {
    final body = readOnlyScriptBody(xmas, fileName: 'SCR_001');
    expect(body, isNotNull);
    expect(body!.decompiled.offered, isFalse);
    await _pump(tester, body, const Size(900, 2000));

    // The two paths are visibly different things.
    expect(find.text('Structural fallback'), findsOneWidget);
    expect(find.text('Recovered source'), findsNothing);

    // The refusal's own name and message, where the text would have been.
    expect(find.text('SCRIPT_DECOMPILE_UNSUPPORTED'), findsOneWidget);
    // ignore: avoid_print
    print(
      '--- refusal for ${body.decompiled.bodySha256}:\n'
      '${body.decompiled.refusal!.text}',
    );
    expect(
      find.text(
        'the body reads @1008.0.0, and the description block records that field with no alias '
        'name: the language reads a field through an alias, and inventing one would write a '
        'different description block',
      ),
      findsOneWidget,
    );

    // And the structural rows are still there, below, as the fallback they are.
    expect(find.text('write block6.f0 ← [number(100)]'), findsNWidgets(2));
    expect(find.text('Readable · structure only'), findsOneWidget);

    // Nothing to type into, and no source record is invented: the body-only path is read-only.
    expect(find.byType(TextField), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the recovered view fits a portrait and a landscape phone', (
    tester,
  ) async {
    final body = _bodyOf(_program, eyeRowMap());
    for (final size in const [Size(360, 640), Size(800, 360)]) {
      await _pump(tester, body, size);
      expect(find.text('Recovered source'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size');
    }
    final refused = readOnlyScriptBody(xmas, fileName: 'SCR_001')!;
    for (final size in const [Size(360, 640), Size(800, 360)]) {
      await _pump(tester, refused, size);
      expect(find.text('Structural fallback'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$size');
    }
  });
}
