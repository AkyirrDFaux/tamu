/// A script whose SOURCE the app keeps opens in the editor AS THAT TEXT.
///
/// `Script Language.md:1` makes the text the whole definition, so the app's record of a script
/// (`script_source_store.dart`) is its document: the text plus the slot, the Properties words and
/// the links it declares. This test drives the real editor page over a fake device that serves the
/// xmas body and a store that holds the record for it - the case the owner hit, where a setup was
/// uploaded from another machine and the app could only show the body read-only.
///
/// It pins what the page does with such a record: the pane holds the record's TEXT (not a printed
/// draft), the page says the source is kept, Upload is enabled, and the draft-shaped cards
/// (declarations, instructions) are not drawn - they would describe a buffer this script does not
/// have. The byte-identical re-save is pinned at the store level (`script_source_store_test.dart`,
/// `backup_restore_script_source_test.dart`), where a write can be compared without a page.
library;

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/device_db.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/ui/script_editor_page.dart';
import 'package:tamuapp/ui/script_text_editor.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/script_body_device.dart';

const String _fileName = 'SCR_001';

/// The document the record holds: a whole program, so the pane's own compile has something to
/// place a diagnostic on.
const String _text = 'end\n';

Widget _app(ScriptSourceStore store) => MaterialApp(
  theme: buildTheme(),
  home: ScriptEditorPage(
    deviceId: 1,
    fileId: 1,
    name: _fileName,
    loaded: false,
    sourceStore: store,
  ),
);

/// Pumps the page until its load lands. The page's auto-refresh timer never settles, so this is a
/// loop of short frames rather than `pumpAndSettle`.
Future<void> _open(WidgetTester tester, ScriptSourceStore store, Size size) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(_app(store));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final xmas = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();

  late Directory dir;
  late File storeFile;
  late ScriptBodyDevice device;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('tamu_editor_text_source');
    storeFile = File('${dir.path}/script_sources.json');
    addTearDown(() => dir.deleteSync(recursive: true));
    device = ScriptBodyDevice(_fileName, xmas);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));
  });

  /// A store holding the record for this device + file, as a save (or an adopted archive) writes
  /// it: the text, the facts outside it, and the hash of the bytes the device serves.
  ///
  /// Run inside [WidgetTester.runAsync]: the store writes its file with real I/O, which the fake
  /// async zone a widget test runs in would never let finish.
  ///
  /// [deviceKey] is the identity the record is filed under. A save runs when the app has read the
  /// device's serial, so the app's real records are filed under `serial:...`; the address form is
  /// the fallback for a device whose System block was never read.
  Future<ScriptSourceStore> storeWithRecord(
    WidgetTester tester, {
    String? deviceKey,
  }) async {
    final store = ScriptSourceStore(file: storeFile);
    final record = ScriptSourceRecord.fromText(
      _text,
      bodyHash: scriptBodyHash(xmas),
      functionName: 'Blinker',
      properties: 0x01 | (1 << 8),
      links: const [],
    );
    expect(record, isNotNull);
    final ready = await tester.runAsync(() async {
      await store.put(
        deviceKey ?? scriptSourceDeviceKey(deviceId: 1),
        _fileName,
        record!,
      );
      return store;
    });
    return ready!;
  }

  testWidgets('the record\'s text is the document the editor opens', (tester) async {
    final store = await storeWithRecord(tester);
    await _open(tester, store, const Size(900, 2000));

    // The device really served the script: this is the stored-file path, not a fresh draft.
    expect(device.fileSends, 1);

    // The pane holds the RECORD'S text, character for character. (The page has a second text
    // field - the function name - so the pane is found inside its own widget.)
    final editable = tester.widget<EditableText>(
      find.descendant(
        of: find.byType(ScriptTextEditor),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.controller.text, _text);

    // The page says where the source came from, and the read-only body view is NOT what is shown.
    expect(find.text('Source kept for this script'), findsOneWidget);
    expect(find.textContaining('shown read-only'), findsNothing);

    // Editing is available: Upload is enabled (no read-only reason).
    final upload = tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, Icons.upload_file),
    );
    expect(upload.onPressed, isNotNull);

    // The facts outside the text are still editable: the function card carries the name and the
    // Properties words, which the record keeps beside the document.
    expect(find.text('Function name'), findsOneWidget);

    // The declaration/instruction cards are NOT drawn: they describe a draft, and this script is a
    // document.
    expect(find.text('Instructions'), findsNothing);
    expect(find.text('Variables'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  /// The first script opened after connecting: the app's record is filed under the device's
  /// SERIAL, and the serial identity arrives from the Register's System block a moment after the
  /// session comes up. A load that looked the record up by the identity it knew at that instant
  /// (`id:0.1` - the address) missed it and showed the compiled body read-only; the same action a
  /// second later opened the editable document. Measured on the rig (xmas, /dev/ttyACM0,
  /// 26.12.06 iteration 13) in three fresh sessions, first attempt vs the retry.
  ///
  /// The record is found by the BODY's hash, so both opens of a session open the same document and
  /// the identity the app has read so far cannot decide what a script opens as.
  testWidgets('a record filed under the serial opens before the serial is read', (
    tester,
  ) async {
    // The state the load is made in: the database has no serial for this device yet.
    expect(DeviceDatabase.instance.byId(1)?.serialNumber, isNull);
    final store = await storeWithRecord(
      tester,
      deviceKey: scriptSourceDeviceKey(
        deviceId: 1,
        serial: 'E4B063C8205C0000000000000000',
      ),
    );
    await _open(tester, store, const Size(900, 2000));

    expect(device.fileSends, 1);
    // The fault this pins: with the identity the app had read at the instant of the load, the
    // app's own record was not found and the page showed the compiled body read-only.
    expect(find.textContaining('shown read-only'), findsNothing);
    expect(find.text('Source kept for this script'), findsOneWidget);
    final editable = tester.widget<EditableText>(
      find.descendant(
        of: find.byType(ScriptTextEditor),
        matching: find.byType(EditableText),
      ),
    );
    expect(editable.controller.text, _text);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the page with a kept source fits a landscape phone', (tester) async {
    final store = await storeWithRecord(tester);
    await _open(tester, store, const Size(800, 360));
    expect(find.text('Source kept for this script'), findsOneWidget);
    expect(
      tester
          .widget<EditableText>(
            find.descendant(
              of: find.byType(ScriptTextEditor),
              matching: find.byType(EditableText),
            ),
          )
          .controller
          .text,
      _text,
    );
    expect(tester.takeException(), isNull);
  });
}
