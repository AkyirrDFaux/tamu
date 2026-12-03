/// Programmatic RSBus bootloader upload (not part of the routine HIL suite).
///
/// Pushes a host-built node application image into a device sitting in bootloader mode,
/// over the relay core's passthrough - Docs/Services/Bootloader.md, "Core Bootloader
/// Passthrough Commands (002x)". The passthrough reaches whichever node is in bootloader
/// mode without addressing it, so no device id is needed.
///
///   TAMU_HIL=/dev/ttyACM1 TAMU_DAS_IMAGE=firmware/.pio/build/DAS_v0_1/firmware.bin \
///     flutter test --concurrency=1 test/hil_bootloader_upload_test.dart
///
/// Driven by `./upload.sh rsbus das [core-port]`, which builds the image and sets both
/// variables. Destructive: it replaces the target node's application image, and the node
/// must already be in bootloader mode (the DAS runs a `-D BOOTLOADER_FORCE` build).
///
/// Three environment switches turn the same run into the writer card's measurements, because this
/// file is the only harness that drives the APP's own writer over a real wire:
///
///   TAMU_FLASH_RUNS=n         flash the image n times in a row (the reliability corpus: 5 is the
///                             bar, zero CRC failures and byte-exact read-back). Run 2 onwards is
///                             also the no-change path: the identity CRC must end it with no read,
///                             no erase and no write.
///   TAMU_FLASH_PERTURB=n      flip n bytes at the end of the image first - the "a few bytes
///                             changed" path, which must erase one page and write two chunks and
///                             read back only that page.
///   TAMU_FLASH_FIXTURE=half-blank
///                             install a 256-byte synthetic image whose first page has one blank
///                             half, the shape a staged-page bootloader cannot take as a lone half;
///                             the CRC and the read-back are what prove the page programmed. The
///                             real image is flashed afterwards, so the node is left known.
///
/// Tagged `hil` so `./test.sh` (which excludes that tag) never runs it. Once the tool has
/// opted in via TAMU_DAS_IMAGE this file FAILS on a missing rig instead of skipping - a
/// silent skip would be reported as a successful upload. A bare `flutter test` skips.
@Tags(['hil'])
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/bootloader_client.dart';

import 'hil/hil_api.dart';
import 'hil/hil_env.dart';

/// The core whose RSBus relays the raw bootloader frames onto the bus.
const HilPrereq _relayCore = HilPrereq(isCore: true);

void main() {
  final env = HilEnv();
  setUpAll(env.connectAndScan);
  tearDownAll(env.finish);

  test('upload a node application image over the RSBus passthrough', () async {
    // Driven by `./upload.sh rsbus das`. A bare `flutter test` must not fail for want of a
    // rig, so it skips unless the tool opted in; the `hil` tag keeps it out of ./test.sh.
    // The flash checks the identity CRC first (a no-change update ends there), compares every
    // page, writes only the ones that differ, and then verifies by the CRC plus a read-back of
    // the chunks it wrote, so the per-test timeout is disabled below (Timeout.none) rather than
    // guessed at.
    final imagePath = Platform.environment['TAMU_DAS_IMAGE'];
    if (imagePath == null) {
      markTestSkipped('not an upload run (use ./upload.sh rsbus das)');
      return;
    }

    expect(
      env.hilRequested,
      isTrue,
      reason: "TAMU_HIL must name the relay core's port (upload.sh sets it)",
    );
    expect(env.rig.isEmpty, isFalse, reason: 'the rig reported no devices');

    final image = File(imagePath);
    expect(image.existsSync(), isTrue, reason: 'no image at $imagePath');

    final cores = env.rig.satisfying(_relayCore);
    final coreId = cores.isEmpty ? 1 : cores.first.id;

    final boot = BootloaderClient(coreId: coreId);
    final identity = await boot.identify();
    // ignore: avoid_print
    print('IDENTIFY core $coreId -> ${identity ?? 'no response'}');
    expect(
      identity,
      isNotNull,
      reason: 'no node answered the identify; is it in bootloader mode?',
    );
    final appSize = identity!.appSize;

    final bytes = Uint8List.fromList(image.readAsBytesSync());
    // ignore: avoid_print
    print('UPLOAD ${image.path}: ${bytes.length} B into a $appSize B app space');

    final runs =
        int.tryParse(Platform.environment['TAMU_FLASH_RUNS'] ?? '') ?? 1;
    final perturb =
        int.tryParse(Platform.environment['TAMU_FLASH_PERTURB'] ?? '') ?? 0;
    final fixture = Platform.environment['TAMU_FLASH_FIXTURE'] ?? '';

    if (fixture == 'half-blank') {
      // A page the device programs whole (a DAS page is 2 x the 32-byte payload) commits only when
      // its second chunk arrives, so a page with one blank half is the shape that a client sending
      // only the non-blank half cannot install. The CRC over the whole synthetic image and the
      // read-back of the page are what say whether it programmed.
      final synthetic = Uint8List(256);
      for (var i = 0; i < synthetic.length; i++) {
        synthetic[i] = 0xA0 | (i & 0x1F);
      }
      synthetic.fillRange(0, Bootloader.payloadSize, 0xFF);
      final installed = await boot.flash(
        synthetic,
        maxImageSize: appSize,
        onProgress: (p) {
          // ignore: avoid_print
          print('  fixture ${p.phase.name} ${p.completed}/${p.total}');
        },
      );
      // ignore: avoid_print
      print(
        'FIXTURE half-blank page: ${installed.counts}; '
        '${installed.outcome.label}; ${installed.statsLine}',
      );
      expect(
        installed.clean,
        isTrue,
        reason: 'a page with one blank half has to program, or be refused by name - '
            'not left half written',
      );
    }

    final upload = Uint8List.fromList(bytes);
    if (perturb > 0) {
      for (var i = 0; i < perturb; i++) {
        final at = upload.length - 1 - i;
        upload[at] = upload[at] ^ 0xFF;
      }
      // ignore: avoid_print
      print('PERTURB $perturb byte(s) at the end of the image: the diff path');
    }

    for (var run = 1; run <= runs; run++) {
      final started = DateTime.now();
      final result = await boot.flash(
        upload,
        maxImageSize: appSize,
        onProgress: (p) {
          // ignore: avoid_print
          print('  run $run ${p.phase.name} ${p.completed}/${p.total}');
        },
      );
      // ignore: avoid_print
      print(
        'RESULT run $run/$runs in ${DateTime.now().difference(started).inMilliseconds} ms: '
        'verified by ${result.outcome.label} (crc=${result.verify.crc}); '
        '${result.counts}; ${result.statsLine}',
      );
      expect(result.clean, isTrue, reason: 'run $run did not verify');
    }
  }, timeout: Timeout.none);
}
