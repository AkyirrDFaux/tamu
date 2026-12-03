/// The core's own bootloader over its USB port - the third flash route, and the only one no
/// harness covered before.
///
/// The app writes a node through the core's RSBus passthrough (`hil_bootloader_upload_test.dart`)
/// and a bonded device over Bluetooth (`hil_bootloader_ble_test.dart`); the CORE itself, straight
/// down its USB Serial/JTAG port, had only the Python ladder probe. This drives the app's own
/// writer down that route: `BootloaderClient` over `DirectUsbTransport`, whose `wireDepth` is 2 -
/// the core bootloader reads its frames from a ring that holds two whole frames, so two reads may
/// be in flight. The depth-2 window is the one claim no test had exercised against real silicon;
/// every RESULT line below carries the window it settled on and its retry count.
///
/// Requirement: the core must be running its application (this test asks it into its bootloader
/// with Device CID 4), and nothing else may hold its port.
///
///   TAMU_HIL=/dev/ttyACM0 TAMU_CORE_IMAGE=firmware/.pio/build/Tamu_v2_0A/firmware.bin \
///     flutter test --timeout none --concurrency=1 test/hil_bootloader_usb_test.dart
///
/// `TAMU_FLASH_RUNS=n` sets the number of full writes (3 by default); a no-change run follows
/// them. The test jumps the core back into its application at the end and waits for it to ping.
///
/// Tagged `hil` so `./test.sh` (which excludes that tag) never runs it. Without the two variables
/// it skips - a bare `flutter test` must not need a rig.
@Tags(['hil'])
library;

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader_client.dart';
import 'package:tamuapp/core/connection.dart';
import 'package:tamuapp/core/device_db.dart';
import 'package:tamuapp/core/enter_bootloader.dart';
import 'package:tamuapp/core/transport.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;

  test('core application image over the core USB bootloader', () async {
    final port = Platform.environment['TAMU_HIL'];
    final imagePath = Platform.environment['TAMU_CORE_IMAGE'];
    if (port == null || imagePath == null) {
      markTestSkipped('needs TAMU_HIL=<core port> and TAMU_CORE_IMAGE=<image>');
      return;
    }

    final image = File(imagePath);
    expect(image.existsSync(), isTrue, reason: 'no image at $imagePath');
    final runs = int.tryParse(Platform.environment['TAMU_FLASH_RUNS'] ?? '') ?? 3;

    final mgr = ConnectionManager.instance;
    await mgr.setAutoRefresh(false);
    final error = await mgr.connectTo(
      DiscoveredLink(id: port, type: LinkType.usb, name: 'Tamu core'),
    );
    expect(error, isNull, reason: 'connect to $port failed: $error');
    final link = mgr.transport;
    expect(
      link,
      isA<UsbTransport>(),
      reason: 'the core port must be open as a USB serial link',
    );
    final usb = link! as UsbTransport;

    // The core's own bootloader, over the port this session already holds: no relay, no second
    // open (a second handle on the CDC port is EBUSY, and opening a CDC port resets the C3).
    final transport = DirectUsbTransport(usb);
    final boot = BootloaderClient(transport: transport);

    // The ack goes out and the core then restarts into its bootloader (a drain of the TX ring,
    // esp_restart, then the image's own start-up), so the identify probe is RETRIED rather than
    // asked once: a single 800 ms probe lands in the restart window and reads as "no bootloader",
    // which is the verdict a lost ack and an unimplemented command share (measured 2026-12-03:
    // the core did enter, and a probe a few seconds later answered 'Tamu v2.0A').
    Future<BootloaderIdentity?> probeBootloader(Duration _) async {
      final deadline = DateTime.now().add(const Duration(seconds: 12));
      while (DateTime.now().isBefore(deadline)) {
        try {
          final answer = await transport.identify(const Duration(milliseconds: 900));
          if (answer != null) return answer;
        } on PassthroughFailure {
          // Not up yet (or the frame was swallowed by the restart): ask again.
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      return null;
    }

    // Device CID 4 puts the core back into its bootloader.
    final entered = await enterNodeBootloader(
      coreId,
      identify: probeBootloader,
    );
    // ignore: avoid_print
    print('ENTER ${entered.message}');
    expect(
      entered.mode,
      NodeMode.bootloader,
      reason: 'the core did not enter its bootloader: ${entered.message}',
    );

    final identity = await boot.identify();
    // ignore: avoid_print
    print('IDENTIFY core $coreId -> ${identity?.name} '
        '(${identity?.appSize} B app space, ${identity?.pageSize} B pages)');
    expect(identity, isNotNull, reason: 'the core bootloader did not answer identify');
    final appSize = identity!.appSize;

    final bytes = Uint8List.fromList(image.readAsBytesSync());
    // ignore: avoid_print
    print('UPLOAD ${image.path}: ${bytes.length} B into a $appSize B app space');

    for (var run = 1; run <= runs; run++) {
      final started = DateTime.now();
      final result = await boot.flash(
        bytes,
        maxImageSize: appSize,
        onProgress: (p) {
          // ignore: avoid_print
          print('  run $run ${p.phase.name} ${p.completed}/${p.total}');
        },
      );
      // ignore: avoid_print
      print(
        'RESULT run $run/$runs in '
        '${DateTime.now().difference(started).inMilliseconds} ms: '
        'verified by ${result.outcome.label} (crc=${result.verify.crc}); '
        '${result.counts}; ${result.statsLine}',
      );
      expect(result.clean, isTrue, reason: 'run $run did not verify');
    }

    // The no-change run: the device now holds this image, so the identity CRC must end it with
    // no read, no erase and no write.
    final noChange = await boot.flash(bytes, maxImageSize: appSize);
    // ignore: avoid_print
    print(
      'RESULT no-change: verified by ${noChange.outcome.label} '
      '(crc=${noChange.verify.crc}); ${noChange.counts}; ${noChange.statsLine}',
    );
    expect(noChange.clean, isTrue, reason: 'the no-change run did not verify');
    expect(
      noChange.stats.reads + noChange.stats.erases + noChange.stats.writes,
      0,
      reason: 'a no-change run must not read, erase or write',
    );

    // Leave bootloader mode: the bootloader never jumps by itself, and the image just written is
    // what boots. The port can be torn down by the core's USB reset, so the link is rebuilt if
    // the first ping after the jump misses.
    final jumped = await boot.jump();
    // ignore: avoid_print
    print('JUMP ack=$jumped');
    await Future<void>.delayed(const Duration(seconds: 3));

    final db = DeviceDatabase.instance;
    var live = false;
    for (var i = 0; i < 12 && !live; i++) {
      live = await db.pingCore();
      if (!live) await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    if (!live) {
      // ignore: avoid_print
      print('CORE did not ping on the held link; reconnecting');
      await mgr.disconnect();
      await Future<void>.delayed(const Duration(seconds: 2));
      final again = await mgr.connectTo(
        DiscoveredLink(id: port, type: LinkType.usb, name: 'Tamu core'),
      );
      expect(again, isNull, reason: 'reconnect to $port failed: $again');
      await mgr.refresh();
      for (var i = 0; i < 12 && !live; i++) {
        live = await db.pingCore();
        if (!live) await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    // ignore: avoid_print
    print('CORE alive after the jump: $live');
    expect(live, isTrue, reason: 'the core did not come back after the jump');

    await mgr.disconnect();
  }, timeout: Timeout.none);
}
