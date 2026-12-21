/// The two shapes the owner asked for on the Device view (Docs/App/Device view.md):
/// the enter-bootloader command is an app-bar action and is nowhere in the page's
/// lists, and the Device info block opens with its first three fields and reveals the
/// rest on a tap.
///
/// What these cases cannot prove: the node's own cycle. A Device CID 4 that really
/// takes a node out of its app (and the bootloader identify that answers for it
/// afterwards) is a rig measurement - the HIL card owns it. Here the widget layer is
/// pinned: which request leaves, when the action is barred, and which outcome word a
/// failure reports.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/device_db.dart';
import 'package:tamuapp/core/enter_bootloader.dart';
import 'package:tamuapp/core/notice.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/device_view_page.dart';
import 'package:tamuapp/ui/notice_host.dart';
import 'package:tamuapp/ui/theme.dart';
import 'package:tamuapp/ui/widgets.dart';

import 'support/fake_bus.dart';
import 'support/layout_gate.dart';

/// A bus that scripts Device CID 4 and answers everything else with the bare ack the
/// page's background reads already tolerate.
class _BootloaderBus extends FakeBus {
  /// What Device CID 4 answers. [hold], when set, keeps the request in flight until
  /// the test completes it, which is what the busy state is measured on.
  PacketResponse reply = busRefused;
  Completer<PacketResponse>? hold;

  /// The target each enter-bootloader request named, in the order it was sent.
  final List<int> enterRequests = [];

  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async {
    if (service == ServiceType.device &&
        functionCid == deviceCidEnterBootloader) {
      enterRequests.add(targetId);
      final pending = hold;
      return pending == null ? reply : pending.future;
    }
    return busAccepted;
  }
}

/// A node with every field the info block lists filled in, so the block always has
/// more rows than it shows while collapsed.
DeviceEntry _fullDevice() => DeviceEntry(id: 2)
  ..name = 'DAS Alpha'
  ..type = DeviceType.dualAnalogSensor
  ..serialNumber = 'CDABA26400000000000000000000'
  ..softwareVersion = '26.11.24.4'
  ..capabilities = Capability.appInterface | Capability.scripts
  ..uptimeMs = 61000
  ..avgLoopTimeMs = 1.25
  ..maxLoopTimeMs = 3.5
  ..timeOffsetMs = 120;

/// A roster holding [entry], with the link to the device shut: the page then reads
/// nothing on its own and the bus sees only what a user action sends.
DeviceDatabase _database(DeviceEntry entry) {
  final db = DeviceDatabase.forTest()..linkIsUpOverride = false;
  db.seedDeviceForTest(entry);
  return db;
}

/// Mounts the Device view over [_database] (or [entry]) and returns the bus it talks
/// to. A tall window keeps every row of the expanded info card laid out, so a label's
/// presence is the widget's and not the viewport's.
Future<_BootloaderBus> _mount(
  WidgetTester tester, {
  bool connected = true,
  DeviceEntry? entry,
}) async {
  useWindow(tester, const Size(900, 1600));
  final bus = _BootloaderBus();
  final db = _database(entry ?? _fullDevice());
  installRequestChannel(bus);
  NoticeCenter.instance.reset();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    installRequestChannel(null);
    NoticeCenter.instance.reset();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(),
      builder: noticeHostBuilder,
      home: DeviceViewPage(
        deviceId: 2,
        database: db,
        isConnected: () => connected,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return bus;
}

/// The app-bar action itself, so a case can read whether it is barred.
IconButton _action(WidgetTester tester) =>
    tester.widget<IconButton>(find.byKey(const ValueKey('enter-bootloader')));

/// The header's own semantics annotation - the one that carries `expanded` - or null
/// when the control announces no state at all.
Semantics? _headerExpander(WidgetTester tester) {
  final ancestors = tester.widgetList<Semantics>(
    find.ancestor(
      of: find.text('Device info'),
      matching: find.byType(Semantics),
    ),
  );
  for (final node in ancestors) {
    if (node.properties.expanded != null) return node;
  }
  return null;
}

/// The rows the collapsed card hides, in the page's own order.
const List<String> _hiddenLabels = [
  'Serial number',
  'Software version',
  'Uptime',
  'Avg loop time',
  'Max loop time',
  'Time offset',
  'Capabilities',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('enter bootloader', () {
    testWidgets('the action is in the app bar, not in the page list', (
      tester,
    ) async {
      await _mount(tester);

      final action = find.byTooltip('Enter bootloader');
      expect(action, findsOneWidget);
      expect(
        find.descendant(of: find.byType(AppBar), matching: action),
        findsOneWidget,
        reason: 'the command is an app-bar action',
      );
      // Nothing in the body carries it any more: no services row and no menu item.
      expect(find.text('Enter Bootloader'), findsNothing);
      expect(find.widgetWithText(ListTile, 'Enter Bootloader'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(ListView),
          matching: find.byIcon(Icons.usb_off),
        ),
        findsNothing,
        reason: 'the list keeps only the service links',
      );
    });

    testWidgets('tapping it confirms first, and a cancel sends nothing', (
      tester,
    ) async {
      final bus = await _mount(tester);

      await tester.tap(find.byTooltip('Enter bootloader'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        find.text(
          'This will restart the device into bootloader mode. Continue?',
        ),
        findsOneWidget,
        reason: 'the same confirmation the list used to ask',
      );

      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(bus.enterRequests, isEmpty, reason: 'a cancel sends no request');
      expect(_action(tester).onPressed, isNotNull);
    });

    testWidgets('with no link the gate answers before the dialog or a request', (
      tester,
    ) async {
      final bus = await _mount(tester, connected: false);

      await tester.tap(find.byTooltip('Enter bootloader'));
      await tester.pump();

      expect(bus.enterRequests, isEmpty);
      expect(
        find.text(
          'This will restart the device into bootloader mode. Continue?',
        ),
        findsNothing,
      );
      expect(NoticeCenter.instance.current?.message, 'Not connected');
    });

    testWidgets(
      'a confirmed tap sends one CID 4, bars the action while it is out, '
      'and names the refusal',
      (tester) async {
        final bus = await _mount(tester);
        bus.hold = Completer<PacketResponse>();

        await tester.tap(find.byTooltip('Enter bootloader'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(
          find.widgetWithText(FilledButton, 'Enter Bootloader'),
        );
        await tester.pump();
        await tester.pump();

        expect(bus.enterRequests, [2]);
        // In flight: the action cannot be pressed a second time, and says so.
        expect(_action(tester).onPressed, isNull);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('enter-bootloader')),
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );

        bus.hold!.complete(busRefused);
        await tester.pump();
        await tester.pump();

        expect(_action(tester).onPressed, isNotNull);
        expect(
          NoticeCenter.instance.current?.message,
          'Failed to enter bootloader: refused',
          reason: 'the notice names which failure the node gave',
        );
      },
    );
  });

  group('device info', () {
    testWidgets('three fields while collapsed, all of them on a tap', (
      tester,
    ) async {
      await _mount(tester);

      expect(find.text('Device info'), findsOneWidget);
      // The first three fields, in the order the page has always listed them.
      expect(find.text('ID'), findsOneWidget);
      expect(find.text('Net'), findsOneWidget);
      expect(find.text('Device type'), findsOneWidget);
      final idY = tester.getTopLeft(find.text('ID')).dy;
      final netY = tester.getTopLeft(find.text('Net')).dy;
      final typeY = tester.getTopLeft(find.text('Device type')).dy;
      expect(idY, lessThan(netY));
      expect(netY, lessThan(typeY));

      for (final label in _hiddenLabels) {
        expect(
          find.text(label),
          findsNothing,
          reason: '$label is behind the expander while collapsed',
        );
      }
      expect(_headerExpander(tester)?.properties.expanded, isFalse);
      expect(_headerExpander(tester)?.properties.button, isTrue);
      expect(find.byIcon(Icons.expand_more), findsOneWidget);

      await tester.tap(find.text('Device info'));
      await tester.pump();

      for (final label in _hiddenLabels) {
        expect(
          find.text(label),
          findsOneWidget,
          reason: '$label is shown once expanded',
        );
      }
      // Nothing re-ordered: the first field is still above the last one.
      expect(
        tester.getTopLeft(find.text('ID')).dy,
        lessThan(tester.getTopLeft(find.text('Capabilities')).dy),
      );
      expect(_headerExpander(tester)?.properties.expanded, isTrue);
      expect(find.byIcon(Icons.expand_less), findsOneWidget);
      expect(find.byIcon(Icons.expand_more), findsNothing);

      await tester.tap(find.text('Device info'));
      await tester.pump();

      for (final label in _hiddenLabels) {
        expect(find.text(label), findsNothing);
      }
      expect(_headerExpander(tester)?.properties.expanded, isFalse);
      expect(find.byIcon(Icons.expand_more), findsOneWidget);
    });

    for (final count in const [2, 3]) {
      testWidgets('a $count-field card gets no expander at all', (tester) async {
        useWindow(tester, const Size(900, 400));
        await tester.pumpWidget(
          MaterialApp(
            theme: buildTheme(),
            home: Scaffold(
              body: ListView(
                padding: Insets.page,
                children: [
                  ExpandableInfoCard(
                    title: 'Device info',
                    children: [
                      for (var i = 0; i < count; i++)
                        InfoRow('Field $i', '$i'),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        for (var i = 0; i < count; i++) {
          expect(
            find.text('Field $i'),
            findsOneWidget,
            reason: 'every field is shown while collapsed',
          );
        }
        // Nothing to reveal: no chevron, no tap, no state announced.
        expect(find.byIcon(Icons.expand_more), findsNothing);
        expect(find.byIcon(Icons.expand_less), findsNothing);
        expect(_headerExpander(tester), isNull);
      });
    }
  });
}
