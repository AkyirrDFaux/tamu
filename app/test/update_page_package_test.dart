/// The Update page detects its own route (USB / BLE / RSBus) and checks a file against it.
///
/// Three transports exist and they are not interchangeable, because a package's manifest names a
/// target: USB writes the core, the core's RSBus relay writes a node, and Bluetooth writes whichever
/// bonded device answered. So the page asks every transport what it reaches, takes the first that
/// can carry the CHOSEN package's target (USB, then BLE, then RSBus), and verifies the file against
/// that target. A target no reachable transport can carry is refused by name - never written over a
/// route that does not fit it - and the manual override re-checks the same file against the route
/// the user ends up on. The fakes per transport are in `support/route_fakes.dart`.
library;

import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/bootloader_client.dart';
import 'package:tamuapp/core/firmware_package.dart';
import 'package:tamuapp/ui/update_page.dart';

import 'support/bootloader_transport.dart';
import 'support/fw_package.dart';
import 'support/route_fakes.dart';

/// Mounts the page tall enough to build every card.
Future<void> mount(WidgetTester tester, UpdatePage page) async {
  tester.view.physicalSize = const Size(1000, 3000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(MaterialApp(home: page));
  await tester.pumpAndSettle();
}

/// Whether the Update button can be pressed.
bool canUpdate(WidgetTester tester) =>
    tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, 'Update'))
        .onPressed !=
    null;

/// The rig as the detection sees it: the core answering on its USB port and four DAS nodes the
/// core names on its bus. That is the bench case where autodetection has to pick by TARGET rather
/// than by "something is attached".
RouteDetector rigDetector() => fakeRouteDetector(
  usb: answers(UpdateRoute.usb, DeviceType.tamuV20A),
  rsbus: answers(UpdateRoute.rsbus, DeviceType.dualAnalogSensor),
);

void main() {
  group('detection rules', () {
    test('an identify name maps to the device class it names', () {
      expect(deviceTypeOfIdentify('DAS v0.1'), DeviceType.dualAnalogSensor);
      expect(deviceTypeOfIdentify('Tamu v2.0A'), DeviceType.tamuV20A);
      // The core bootloader's BLE advertisement name is not its identify name.
      expect(deviceTypeOfIdentify('Tamu updater'), isNull);
      expect(deviceTypeOfIdentify(''), isNull);
    });

    test('a transport carries only the targets it can write', () {
      expect(routeCarriesTarget(UpdateRoute.usb, coreTarget), isTrue);
      expect(routeCarriesTarget(UpdateRoute.usb, nodeTarget), isFalse);
      expect(routeCarriesTarget(UpdateRoute.rsbus, nodeTarget), isTrue);
      expect(routeCarriesTarget(UpdateRoute.rsbus, coreTarget), isFalse);
      expect(routeCarriesTarget(UpdateRoute.ble, coreTarget), isTrue);
      expect(routeCarriesTarget(UpdateRoute.ble, nodeTarget), isTrue);
    });

    test('a manifest target is readable before anything is verified', () {
      expect(
        declaredPackageTarget(PackageForTest(target: 'DAS_v0_1').build()),
        'DAS_v0_1',
      );
      expect(
        declaredPackageTarget(PackageForTest(target: 'Tamu_v2_0A').build()),
        'Tamu_v2_0A',
      );
      // A bare image carries no manifest, so nothing is declared.
      expect(
        declaredPackageTarget(Uint8List.fromList([1, 2, 3, 4])),
        isNull,
      );
    });

    test('USB is preferred over BLE when both can carry the target', () async {
      final detection = await RouteDetector(
        prober: (route, _) async => switch (route) {
          UpdateRoute.usb => answers(UpdateRoute.usb, DeviceType.tamuV20A),
          UpdateRoute.ble => answers(UpdateRoute.ble, DeviceType.tamuV20A),
          UpdateRoute.rsbus => RouteProbe.absent(
            UpdateRoute.rsbus,
            'the core is unreachable (no link)',
          ),
        },
      ).detect(coreTarget);

      expect(detection.route, UpdateRoute.usb);
      expect(detection.reason, contains('chosen over BLE'));
    });

    test('a node image is refused by the core route, by name', () async {
      // USB and the relay are both up; a DAS image has exactly one candidate, and the sentence
      // says why the core on USB did not take it.
      final detection = await RouteDetector(
        prober: (route, _) async => switch (route) {
          UpdateRoute.usb => answers(UpdateRoute.usb, DeviceType.tamuV20A),
          UpdateRoute.ble => RouteProbe.absent(
            UpdateRoute.ble,
            'no bonded device connected',
          ),
          UpdateRoute.rsbus => answers(
            UpdateRoute.rsbus,
            DeviceType.dualAnalogSensor,
          ),
        },
      ).detect(nodeTarget);

      expect(detection.route, UpdateRoute.rsbus);
      expect(detection.reason, contains('USB cannot carry DAS_v0_1'));
    });
  });

  testWidgets('update page lays out and gates the Update button', (tester) async {
    await mount(tester, UpdatePage(detector: fakeRouteDetector()));

    // The guide, target, package and log sections all render.
    expect(find.text('How to update'), findsOneWidget);
    expect(find.text('Target'), findsOneWidget);
    expect(find.text('Package'), findsOneWidget);
    expect(find.text('Log'), findsOneWidget);
    expect(find.text('Choose package'), findsOneWidget);

    // Without a chosen package (and with no link) the Update button is disabled.
    expect(canUpdate(tester), isFalse);
  });

  // --- the six detection cases ------------------------------------------------

  testWidgets('a core package with USB present detects USB and verifies', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'Tamu_v2_0A');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: fakeRouteDetector(
          usb: answers(UpdateRoute.usb, DeviceType.tamuV20A),
        ),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(
      find.textContaining('USB: /dev/ttyACM0 answered identify as Tamu v2.0A'),
      findsOneWidget,
      reason: 'the page states the route and what decided it',
    );
    expect(find.text('Tamu_v2_0A at 0x00090000'), findsOneWidget);
    expect(canUpdate(tester), isTrue);
  });

  testWidgets('a core package with only a bonded device detects BLE', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'Tamu_v2_0A');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: fakeRouteDetector(
          ble: answers(UpdateRoute.ble, DeviceType.tamuV20A),
        ),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(
      find.textContaining(
        'BLE: 11:22:33:44:55:66 answered identify as Tamu v2.0A',
      ),
      findsOneWidget,
    );
    expect(find.text('Tamu_v2_0A at 0x00090000'), findsOneWidget);
    expect(canUpdate(tester), isTrue);
  });

  testWidgets('a DAS package with the core present detects RSBus', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'DAS_v0_1');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(
      find.textContaining('RSBus via core: 4 node(s), DAS v0.1'),
      findsOneWidget,
      reason: 'the only route for a DAS is the core relay to its bus',
    );
    expect(
      find.textContaining('USB cannot carry DAS_v0_1'),
      findsOneWidget,
      reason: 'the core on USB was found and still cannot take a node image',
    );
    expect(find.text('DAS_v0_1 at 0x08000800'), findsOneWidget);
    expect(find.text('DAS_v0_1'), findsOneWidget);
    expect(canUpdate(tester), isTrue);
  });

  testWidgets('USB wins over RSBus for a core package, and the page names why', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'Tamu_v2_0A');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(
      find.textContaining('USB: /dev/ttyACM0 answered identify as Tamu v2.0A'),
      findsOneWidget,
    );
    expect(
      find.textContaining('the only transport that can carry Tamu_v2_0A'),
      findsOneWidget,
      reason: 'direct first: USB, then BLE, then the relay',
    );
    expect(
      find.textContaining('RSBus cannot carry Tamu_v2_0A'),
      findsOneWidget,
      reason: 'the relay is named as unfit rather than left unexplained',
    );
    expect(find.text('Tamu_v2_0A at 0x00090000'), findsOneWidget);
    expect(canUpdate(tester), isTrue);
  });

  testWidgets('a target no available transport can carry is refused by name', (
    tester,
  ) async {
    // Only the core's bus is up, and a node bus cannot take a core image.
    final fake = PackageForTest(target: 'Tamu_v2_0A');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: fakeRouteDetector(
          rsbus: answers(UpdateRoute.rsbus, DeviceType.dualAnalogSensor),
        ),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(
      find.textContaining('No route can carry Tamu_v2_0A'),
      findsWidgets,
      reason: 'the refusal names the target, and so does the Route row',
    );
    expect(
      find.textContaining('cannot carry Tamu_v2_0A'),
      findsOneWidget,
      reason: 'the node bus was found and named as unfit, not silently used',
    );
    expect(
      find.text('DAS_v0_1 at 0x08000800'),
      findsNothing,
      reason: 'the route did not switch itself to the node target',
    );
    expect(canUpdate(tester), isFalse);
  });

  testWidgets('nothing reachable names each detection failure', (tester) async {
    final fake = PackageForTest(target: 'Tamu_v2_0A');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: fakeRouteDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(find.textContaining('no serial port on this host'), findsOneWidget);
    expect(find.textContaining('no bonded device connected'), findsOneWidget);
    expect(
      find.textContaining('the core is unreachable'),
      findsOneWidget,
      reason: 'the bus route names the core, not the nodes',
    );
    expect(
      find.textContaining('No route can carry Tamu_v2_0A'),
      findsWidgets,
    );
    expect(canUpdate(tester), isFalse);
  });

  // --- the package gate -------------------------------------------------------

  testWidgets('a package for the detected route is reported as checked', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'DAS_v0_1');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(find.text('Package'), findsOneWidget);
    expect(find.text(fake.name), findsOneWidget);
    expect(find.text('DAS_v0_1 at 0x08000800'), findsOneWidget);
    expect(find.text('26.11.12.4 · abc123def456'), findsOneWidget);
    expect(
      find.textContaining(hex32(Bootloader.crc32Padded(fake.image))),
      findsWidgets,
      reason:
          'the card (and the log) show the digest the device is '
          'compared with',
    );
    expect(canUpdate(tester), isTrue);
  });

  testWidgets('a bare .bin is refused, naming the package it wants', (
    tester,
  ) async {
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        pickFile: () async => PickedFirmwareFile(
          'DAS_v0_1.bin',
          Uint8List.fromList(List.generate(128, (i) => i & 0xFF)),
        ),
      ),
    );

    await tester.tap(find.widgetWithText(OutlinedButton, 'Choose package'));
    await tester.pumpAndSettle();

    expect(find.textContaining('DAS_v0_1.bin is a bare image'), findsOneWidget);
    expect(
      find.textContaining('binaries/DAS_v0_1-<version>.fw.zip'),
      findsOneWidget,
      reason: 'the refusal says which package carries the image',
    );
    expect(find.textContaining('nothing was written'), findsOneWidget);
    expect(
      canUpdate(tester),
      isFalse,
      reason: 'a refused file has no bytes the page may write',
    );
  });

  testWidgets('a damaged package is refused on the page, with its offset', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'DAS_v0_1');
    final damaged = Uint8List.fromList(fake.image);
    damaged[0x40] ^= 0x5A;
    fake.payload = damaged;

    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );

    expect(find.text('refused - see below'), findsOneWidget);
    expect(find.textContaining('offset 0x00000040'), findsOneWidget);
    expect(find.textContaining('the manifest expects 0x40'), findsOneWidget);
    expect(canUpdate(tester), isFalse);
  });

  testWidgets('a package for the node route verifies once it is chosen', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'DAS_v0_1');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        pickFile: () async => PickedFirmwareFile(fake.name, fake.build()),
      ),
    );

    await tester.tap(find.widgetWithText(OutlinedButton, 'Choose package'));
    await tester.pumpAndSettle();

    expect(find.text('DAS_v0_1 at 0x08000800'), findsOneWidget);
    expect(canUpdate(tester), isTrue);
  });

  // --- the override -----------------------------------------------------------

  testWidgets('overriding to USB re-checks the package against the core target', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'DAS_v0_1');
    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
      ),
    );
    expect(canUpdate(tester), isTrue);

    await tester.tap(find.byKey(const Key('update-route-override')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('USB - the core over its USB port'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Overridden to USB'), findsOneWidget);
    expect(
      find.textContaining('the package is for DAS_v0_1, but this route'),
      findsOneWidget,
      reason: 'the core route writes Tamu_v2_0A, so this file is not its image',
    );
    expect(canUpdate(tester), isFalse);
  });

  // --- the flash still runs over the detected route ---------------------------

  testWidgets('flashPackage is called and logs version from manifest', (
    tester,
  ) async {
    final fake = PackageForTest(target: 'DAS_v0_1');
    // The image is 1024 B padded but the device's app space is 2048 B, so the run's whole-space
    // CRC and the manifest's crc32_padded are DIFFERENT values: this is the shape that a
    // flashPackage passing crc32_padded as expectedCrc refused (review round 1, item 1).
    final device = FakeBootloaderTransport(
      appSize: 2048,
      pageSize: 64,
      name: 'DAS v0.1',
    );

    await mount(
      tester,
      UpdatePage(
        isConnected: () => true,
        detector: rigDetector(),
        initialPackage: fake.build(),
        initialPackageName: fake.name,
        clientFactory: () => BootloaderClient(transport: device),
      ),
    );

    expect(canUpdate(tester), isTrue);

    await tester.tap(find.widgetWithText(FilledButton, 'Update'));
    await tester.pumpAndSettle();
    // Wait for the async flash operations to complete
    await tester.pump(const Duration(seconds: 1));

    expect(device.identifies, greaterThan(0), reason: 'identify is called');
    expect(
      device.holds(fake.image),
      isTrue,
      reason: 'the package image is what the device now holds',
    );

    // The log should show the version from the manifest (added by flashPackage).
    expect(find.textContaining('Version: ${fake.version}'), findsOneWidget);
    expect(
      find.textContaining('abc123def456'),
      findsWidgets,
      reason: 'the commit is in the package card and in the finished run log',
    );
    expect(find.textContaining('target DAS_v0_1'), findsOneWidget);
  });
}
