/// The editor's page for a script this phone did not write: shown, not refused.
///
/// The owner (2026-12-05): "i am unable to inspect the script in app". The xmas setup was uploaded
/// from the PC, so the phone holds no source record - and the page's no-record path used to fail
/// with `ScriptDraft.fromStoredImage`'s v3 refusal. These tests drive the real page over a fake
/// device that serves the real xmas body, and pin the three things the owner asked for: the rows
/// are readable, the page SAYS what it is showing, and Upload/Edit are disabled with that reason.
///
/// The owner's next report (2026-12-07) was that the body was not shown AS THE LANGUAGE. The page
/// now asks the reverse interpreter first, so this file also pins the two visible outcomes: the
/// recovered text when the interpreter offers one, and the named structural fallback when it
/// refuses (the xmas body is the refusing case - it carries no description block).
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/script_editor_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/script_body_device.dart';

/// The banner the page shows over a body it holds no source for. Pinned verbatim: this sentence
/// is what tells the owner why he cannot edit the script he can see.
const String readOnlyBanner =
    'No source for SCR_001 on this phone: this is the compiled body, shown read-only. Editing '
    'needs the source it was compiled from.';

Widget _app([String name = 'SCR_001', int fileId = 1]) => MaterialApp(
  theme: buildTheme(),
  home: ScriptEditorPage(
    // A fresh page per open: a second pump with the same type and no key would reuse the State
    // (and its already-loaded body) instead of loading again at the new size.
    key: UniqueKey(),
    deviceId: 1,
    fileId: fileId,
    name: name,
    loaded: false,
  ),
);

Future<void> _open(
  WidgetTester tester,
  Size size, {
  String name = 'SCR_001',
  int fileId = 1,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(_app(name, fileId));
  // The load is a table read, a file read, and - for a body this phone holds no source for - the
  // register's own block walk. A few dozen short frames let all of them land.
  for (var i = 0; i < 60; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// A body the language CAN state, compiled against the akyirr capture's own rows: the Right Eye
/// block is named and its rows are labels, so the address is `@Right_Eye.3...` (the owner's
/// form), and the program calls `time()`.
///
/// The fake device answers no register blocks, so the page's type maps are empty and the
/// dictionary key is written by its index here; `script_recovered_source_view_test.dart` builds
/// the same view from a real map and quotes `@Right_Eye.3.Colour_1`.
List<int> _recoverableBody() {
  final rightEye = dynamicTypeForIndex(2);
  final fields = scriptFieldsFromSites([
    for (final row in [
      (field: 3, key: 0, type: DataType.texture.value, size: 0),
      (field: 3, key: 3, type: DataType.number.value, size: 4),
      (field: 3, key: 4, type: DataType.colour.value, size: 4),
      (field: 3, key: 5, type: DataType.colour.value, size: 4),
    ])
      (
        blockType: rightEye,
        instance: 2,
        blockName: 'Right Eye',
        field: row.field,
        key: row.key,
        fieldName: 'Field ${row.field}',
        meta: ValueInfo(type: row.type, size: row.size),
      ),
  ]);
  final compiled = compileScriptText(
    'index t = 0\n'
    't = time()\n'
    '@Right_Eye.3.Colour_1 = 0xFF00FF00\n'
    'if (t > 0):\n'
    '\t@Right_Eye.3.Colour_1 = 0xFF0000FF\n',
    fields: fields,
    optimize: false,
    properties: 0x8 | (3 << 8),
  );
  expect(compiled.errors, isEmpty);
  return compiled.compiled!.image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final xmas = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();

  late ScriptBodyDevice device;

  setUp(() {
    device = ScriptBodyDevice('SCR_001', xmas);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));
  });

  testWidgets('a body with no source here is shown with its rows and its reason', (
    tester,
  ) async {
    await _open(tester, const Size(900, 2000));

    // The device really served the script: this is the page's stored-file path, not a fresh draft.
    expect(device.fileSends, 1);

    // What is being shown, in the one sentence the owner can act on.
    expect(find.text(readOnlyBanner), findsOneWidget);

    // The rows: the xmas program's own shape, with the placeholder names a body no metadata
    // names carries.
    expect(
      find.text('write block6.f0 ← [number(100)]'),
      findsNWidgets(2),
      reason: 'instructions #0..2 and #35..37 write the same field',
    );
    expect(find.text('while 1 is 0 → exit #49, repeat #3'), findsOneWidget);
    expect(find.text('c0 = block1008.f0[0]'), findsOneWidget);
    expect(find.text('Readable · structure only'), findsOneWidget);
    expect(find.text('18 lines'), findsOneWidget);

    // The interpreter refused first, and the page says so with the refusal's own name and
    // message where the recovered text would be - the structural rows below are the labelled
    // fallback, never a silent substitute.
    expect(find.text('Structural fallback'), findsOneWidget);
    expect(find.text('Recovered source'), findsNothing);
    expect(find.text('SCRIPT_DECOMPILE_UNSUPPORTED'), findsOneWidget);
    expect(
      find.textContaining('the description block records that field with no alias name'),
      findsOneWidget,
    );

    // The description facts the card prints: hash and the counts.
    String factValue(WidgetTester tester, String label) => tester
        .widgetList<Text>(
          find.descendant(
            of: find.byKey(ValueKey('body-fact-$label')),
            matching: find.byType(Text),
          ),
        )
        .last
        .data!;
    expect(factValue(tester, 'Body hash'), '0x4fb6f274');
    expect(factValue(tester, 'Instructions'), '50');
    expect(factValue(tester, 'Cells'), '3');
    expect(factValue(tester, 'Links'), '2');

    // Save and Edit are DISABLED, and the reason is not hidden behind a silent no-op.
    final upload = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.upload_file),
    );
    expect(upload.onPressed, isNull);
    expect(upload.tooltip, readOnlyBanner);
    final check = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.rule),
    );
    expect(check.onPressed, isNull);
    expect(check.tooltip, readOnlyBanner);
    final edit = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Edit'),
    );
    expect(edit.onPressed, isNull);

    // No editable card is drawn: the text pane, the function card and the value sections would
    // all be a buffer that saves a different script.
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Function name'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the read-only page fits a portrait phone', (tester) async {
    await _open(tester, const Size(360, 640));
    expect(tester.takeException(), isNull);
    expect(find.text(readOnlyBanner), findsOneWidget);
  });

  testWidgets('the read-only page fits a landscape phone', (tester) async {
    await _open(tester, const Size(800, 360));
    expect(tester.takeException(), isNull);
    expect(find.text(readOnlyBanner), findsWidgets);
  });

  testWidgets('a body the interpreter can state is shown as its RECOVERED TEXT', (
    tester,
  ) async {
    // The page asks the register for the type maps and the reverse interpreter for the text; a
    // device that answers no blocks leaves the maps empty, so the text addresses the dictionary
    // key by its index - but the block and field are the register's own, and it is the program.
    final image = _recoverableBody();
    installRequestChannel(ScriptBodyDevice('SCR_003', image));
    await _open(tester, const Size(900, 2000), name: 'SCR_003', fileId: 3);

    expect(find.text('Recovered source'), findsOneWidget);
    expect(find.text('Structural fallback'), findsNothing);

    final text = tester
        .widget<SelectableText>(
          find.descendant(
            of: find.byKey(const ValueKey('body-recovered-text')),
            matching: find.byType(SelectableText),
          ),
        )
        .data!;
    expect(text, contains('@Right_Eye.3.'));
    expect(text, contains('time()'));
    expect(text, isNot(contains('block1008')));

    // Still read-only: no source record is invented and Upload stays disabled with its reason.
    expect(find.byType(TextField), findsNothing);
    final upload = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.upload_file),
    );
    expect(upload.onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the recovered page fits a portrait phone', (tester) async {
    installRequestChannel(ScriptBodyDevice('SCR_003', _recoverableBody()));
    await _open(tester, const Size(360, 640), name: 'SCR_003', fileId: 3);
    // The body card is below the facts card on a phone-height screen: a ListView builds only what
    // it shows, so the reader scrolls to it - which is the layout, not a missing card.
    await tester.scrollUntilVisible(
      find.text('Recovered source'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Recovered source'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the recovered page fits a landscape phone', (tester) async {
    installRequestChannel(ScriptBodyDevice('SCR_003', _recoverableBody()));
    await _open(tester, const Size(800, 360), name: 'SCR_003', fileId: 3);
    await tester.scrollUntilVisible(
      find.text('Recovered source'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Recovered source'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
