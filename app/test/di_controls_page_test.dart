import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/di_file.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/di_controls_page.dart';
import 'package:tamuapp/ui/theme.dart';
import 'package:tamuapp/ui/widgets.dart' show InfoCard;

import 'support/byte_fixtures.dart' show dynamicNames;
import 'support/di_device.dart';
import 'support/xmas_controls.dart';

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
    DiTestDevice? device,
    Size size = const Size(360, 640),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final dev = device ?? DiTestDevice.fromArchive(_archive, di: di);
    installRequestChannel(dev);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: DiControlsPage(deviceId: 1, isConnected: () => true),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull, reason: 'the page threw');
    return dev;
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
    final list = find
        .descendant(of: find.byType(ListView), matching: find.byType(Scrollable))
        .first;

    // One panel per block since the block's own name titles it, so the list is longer than one
    // screen at 360x640: reach each row the way a user does, and read its kind + ValueInfo beside
    // it - that pair is the control list on screen.
    for (final (label, row) in const [
      ('Left Eye.f1.k4', 'Left Eye.f1.k4 - Swatch - Colour, 4 bytes'),
      ('Left Eye.f2.k1', 'Left Eye.f2.k1 - Dropdown - Enum, 1 byte'),
      ('Subscriptions.f0.k0', 'Subscriptions.f0.k0 - Slider - Number, 4 bytes'),
      ('Subscriptions.f4.k0', 'Subscriptions.f4.k0 - Toggle - Bool, 1 byte'),
      ('Right Eye.f1.k4', 'Right Eye.f1.k4 - Swatch - Colour, 4 bytes'),
    ]) {
      await tester.scrollUntilVisible(find.text(label), 150, scrollable: list);
      expect(find.text(label), findsOneWidget, reason: label);
      expect(find.text(row), findsOneWidget, reason: row);
      print('shown: $row');
    }
    // The reports sit below the controls; the page scrolls, so reach them the way a user does.
    await tester.scrollUntilVisible(
      find.text('Refused records (3)'),
      200,
      scrollable: list,
    );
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

    await tester.scrollUntilVisible(
      find.byType(SwitchListTile),
      150,
      scrollable: find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    // Built is not the same as on screen: the switch sits below the fold of a 360x640 phone.
    await tester.ensureVisible(find.byType(SwitchListTile));
    await tester.pump();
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

  /// The xmas rig's `Controls` block as the device holds it: the three rows `.DT_02` states, their
  /// names from `.DN_02`, and the `.DI` the setup carries. The table the fake generates is checked
  /// against the captured bytes by the first test below.
  ///
  /// [namesBytes] replaces the whole `.DN_` the device answers - a file written for another
  /// revision, which must be ignored rather than applied.
  DiTestDevice xmasDevice({List<int>? namesBytes}) {
    final entries = xmasRowEntries();
    return DiTestDevice(
      blocks: [
        DiFixtureBlock(
          index: xmasControlsIndex,
          name: namesBytes == null ? xmasBlockName : '',
          namesBytes: namesBytes,
          rowNames: {
            for (var i = 0; i < xmasRowNames.length; i++)
              diValueKey(xmasControlsIndex, i, 0): xmasRowNames[i],
          },
          rows: {
            for (var i = 0; i < entries.length; i++)
              diValueKey(xmasControlsIndex, i, 0): DiFixtureRow(
                meta: ValueInfo(
                  type: entries[i].$2,
                  flags: entries[i].$4,
                  size: entries[i].$3,
                ),
                value: xmasRowValues[i],
              ),
          },
        ),
      ],
      di: xmasControlFile(),
    );
  }

  testWidgets('the row names the device carries are the control titles', (
    tester,
  ) async {
    final device = xmasDevice();
    // The table and the name file the fake serves are the captured `.DT_02`/`.DN_02` bytes: the
    // read path below therefore runs against the device's own table, hash and names.
    expect(device.tableOf(xmasControlsIndex), xmasTable02());
    await pump(tester, device: device);

    // The block's own name titles the card, and each row its own: no address on a named row.
    expect(tester.widget<InfoCard>(find.byType(InfoCard)).title, xmasBlockName);
    for (final name in xmasRowNames) {
      expect(find.text(name), findsOneWidget, reason: 'row "$name"');
      // ignore: avoid_print
      print('shown: $xmasBlockName / $name');
    }
    expect(find.text('Controls.f0.k0'), findsNothing);
    // The address stays in the subtitle, so a report still names the value it means.
    expect(find.text('Controls.f0.k0 - Slider - Number, 4 bytes'), findsOneWidget);
    expect(find.text('Controls.f2.k0 - Toggle - Bool, 1 byte'), findsOneWidget);
    expect(find.textContaining('Refused records'), findsNothing);
    expect(find.textContaining('Naming notes'), findsNothing);
  });

  testWidgets('a name file for another revision is a note, never an error', (
    tester,
  ) async {
    // The same four names, written for a table that is not the one on the device.
    final device = xmasDevice(
      namesBytes: dynamicNames(0x11111111, [
        xmasBlockName,
        ...xmasRowNames,
      ]),
    );
    await pump(tester, device: device, size: const Size(800, 1200));

    // Nothing from that file is applied: the block is `Dynamic 2` and its rows are addressed by
    // number, exactly as a device that carries no name file at all.
    expect(find.text('Sway'), findsNothing);
    expect(find.text('Dynamic 2.f0.k0'), findsOneWidget);
    expect(find.text('Dynamic 2.f2.k0'), findsOneWidget);
    // The controls are still drawn and usable...
    expect(find.byType(SwitchListTile), findsOneWidget);
    // ...and the reason is a muted note, not a read failure.
    expect(find.text('NAMING NOTES'), findsOneWidget);
    expect(
      find.text('.DN_02 was written for table 0x11111111 and this table is '
          '0x93BA3DA5, so it names another revision - the block and its rows are '
          'addressed by number'),
      findsOneWidget,
    );
    expect(find.text('The .DI file could not be read'), findsNothing);
  });
}
