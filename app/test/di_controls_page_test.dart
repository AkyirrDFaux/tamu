import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/di_file.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/di_controls_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/di_device.dart';

/// The `.DI` controls page, driven over the real register/storage clients against a device built
/// from the captured akyirr setup image.
const String _archive = 'test/fixtures/di/akyirr_tamu_v2.0A.json';

String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  RequestChannel? previous;
  setUp(() => previous = requestChannel);
  tearDown(() => installRequestChannel(previous));

  Future<DiTestDevice> pump(
    WidgetTester tester, {
    List<int>? di,
    Size size = const Size(360, 640),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final device = DiTestDevice.fromArchive(_archive, di: di);
    installRequestChannel(device);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: DiControlsPage(deviceId: 1, isConnected: () => true),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'the page threw');
    return device;
  }

  testWidgets('no .DI file: no controls, and nothing is wrong', (tester) async {
    await pump(tester);

    expect(find.text('No controls'), findsOneWidget);
    expect(find.textContaining('Nothing is wrong'), findsOneWidget);
    expect(find.textContaining('Refused records'), findsNothing);
    expect(find.textContaining('could not be read'), findsNothing);
  });

  testWidgets('the real setup produces its control list and its refusals', (
    tester,
  ) async {
    await pump(tester, di: akyirrControlFile());

    for (final label in [
      'Left Eye.f1.k4',
      'Left Eye.f2.k1',
      'Subscriptions.f0.k0',
      'Subscriptions.f4.k0',
      'Right Eye.f1.k4',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    // Each row carries its kind and the live ValueInfo, which is the control list on screen.
    for (final row in [
      'Left Eye.f1.k4 - Swatch - Colour, 4 bytes',
      'Left Eye.f2.k1 - Dropdown - Enum, 1 byte',
      'Subscriptions.f0.k0 - Slider - Number, 4 bytes',
      'Subscriptions.f4.k0 - Toggle - Bool, 1 byte',
      'Right Eye.f1.k4 - Swatch - Colour, 4 bytes',
    ]) {
      expect(find.text(row), findsOneWidget, reason: row);
      print('shown: $row');
    }
    // The reports sit below the controls; the page scrolls, so reach them the way a user does.
    await tester.scrollUntilVisible(find.text('Refused records (3)'), 200);
    expect(
      find.text('Refused records (3)'),
      findsOneWidget,
      reason: 'the stale, the absent and the non-dynamic record are reported',
    );
    expect(
      find.textContaining(
        'the file expects Number, 4 bytes; the device has Enum, 1 byte',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('block 9'), findsOneWidget);
    expect(
      find.textContaining('Button (type 0x09, instance 5) is not a dynamic block'),
      findsOneWidget,
      reason: 'a BlockIndex outside 0x3F0-0x3F3 is refused through the page',
    );
    // A refused record draws no control: the stale address is not on screen.
    expect(find.text('Right Eye.f2.k2'), findsNothing);
  });

  testWidgets('editing a control writes the field, and the page reads it back', (
    tester,
  ) async {
    final device = await pump(tester, di: akyirrControlFile());

    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(tester.takeException(), isNull);

    expect(device.writes.length, 1, reason: 'one direct register write');
    final write = device.writes.single;
    expect((write.block, write.field, write.key), (0, 4, 0));
    expect(write.meta.dataType, DataType.bool_);
    expect(write.value, [1]);
    print('write  CID 3 -> block ${write.block} field ${write.field} '
        'key ${write.key}: ${_hex(write.payload)}');

    // A fresh read of the same address, through the same register client, is the read-back.
    final client = RegisterClient(deviceId: 1);
    final block = await client.readDynamicBlockMeta(0);
    final row = await client.readDynamicField(block!, 4, 0);
    print('read-back -> ${row!.meta.dataType.word} '
        '${diByteCount(row.meta.size)} = ${_hex(row.value)}');
    expect(row.value, [1]);

    // The page shows the value it read back, not the one it sent.
    final toggle = tester.widget<SwitchListTile>(
      find.byType(SwitchListTile),
    );
    expect(toggle.value, isTrue);
  });

  testWidgets('the panel fits a portrait phone and a landscape window', (
    tester,
  ) async {
    for (final size in const [Size(360, 640), Size(800, 360)]) {
      await pump(tester, di: akyirrControlFile(), size: size);
      expect(find.text('Left Eye.f1.k4'), findsOneWidget, reason: 'at $size');
      expect(find.text('Left Eye.f2.k1'), findsOneWidget, reason: 'at $size');
    }
  });
}
