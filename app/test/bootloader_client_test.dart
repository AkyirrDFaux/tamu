import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/bootloader_client.dart';
import 'package:tamuapp/core/firmware_package.dart';

import 'support/bootloader_transport.dart';
import 'support/fw_package.dart';

/// A client over [t] whose waits are microseconds: the backoff shape is asserted separately, so
/// the cases here measure what the client DOES, not how long it waits.
BootloaderClient _client(FakeBootloaderTransport t) => BootloaderClient(
  transport: t,
  busyBackoff: const Duration(milliseconds: 1),
  busyBackoffCap: const Duration(milliseconds: 2),
);

/// A 1 KiB device with 64-byte pages: 16 pages, 32 chunks - the DAS geometry scaled down.
FakeBootloaderTransport _device() =>
    FakeBootloaderTransport(appSize: 1024, pageSize: 64);

/// Four 64-byte pages of non-blank bytes, with one 32-byte half of page 0 blanked: the shape a
/// staged-page device cannot take as a lone half, because it commits the page only when its second
/// chunk arrives and never commits a held first half.
Uint8List _halfBlankImage({required bool firstHalf}) {
  final image = Uint8List.fromList(
    List<int>.generate(256, (i) => 0xA0 | (i & 0x1F)),
  );
  image.fillRange(firstHalf ? 0 : 32, firstHalf ? 32 : 64, 0xFF);
  return image;
}

void main() {
  group('a whole image into a blank device', () {
    test('identify, compare, write, blank, then both measures', () async {
      final t = _device();
      final image = testImage(1024);
      final phases = <FlashPhase>[];
      final result = await _client(t).flash(
        image,
        onProgress: (p) {
          if (phases.isEmpty || phases.last != p.phase) phases.add(p.phase);
        },
      );

      expect(result.outcome, FlashVerifyOutcome.confirmed);
      expect(result.clean, isTrue);
      expect(t.identifies, 1, reason: 'identify comes first, once');
      expect(result.pagesCompared, 16);
      expect(result.pagesKept, 0, reason: 'a blank device holds none of it');
      expect(result.pagesWritten, 16);
      expect(
        result.pagesBlanked,
        0,
        reason: 'the run never blanks a tail any more',
      );
      expect(result.chunksWritten, 32);
      expect(result.rounds, 1, reason: 'a clean read-back needs no correction');
      expect(result.verify.crc, Bootloader.crc32(image));
      expect(result.verify.expectedCrc, result.verify.crc);
      expect(t.holds(image), isTrue);
      expect(
        phases,
        containsAllInOrder([
          FlashPhase.comparing,
          FlashPhase.writing,
          FlashPhase.verifying,
          FlashPhase.done,
        ]),
      );
      expect(result.note, contains('CRC'));
      expect(result.note, contains('all identical'));
    });

    test('a page that already matches is never written', () async {
      final t = _device();
      final image = testImage(1024);
      await _client(t).flash(image);
      final writesAfterFirst = t.writes;
      final erasesAfterFirst = t.erases;
      final crcsAfterFirst = t.crcs;

      final again = await _client(t).flash(image);

      expect(again.clean, isTrue);
      expect(again.pagesKept, 16);
      expect(again.pagesWritten, 0);
      expect(again.chunksWritten, 0);
      expect(t.writes, writesAfterFirst, reason: 'not one write the second time');
      expect(t.erases, erasesAfterFirst);
      expect(
        t.crcs,
        crcsAfterFirst + 1,
        reason: 'verification still runs both measures',
      );
      expect(again.correctionRounds, 0);
    });
  });

  group('delta upload', () {
    test('only the pages that differ are erased and written', () async {
      final t = _device();
      final image = testImage(1024);
      await _client(t).flash(image);

      // ~200 bytes changed across two pages: 0x100 and 0x80.
      final changed = Uint8List.fromList(image);
      for (var i = 0; i < 100; i++) {
        changed[0x100 + i % 64] = changed[0x100 + i % 64] ^ 0x5A;
      }
      for (var i = 0; i < 64; i++) {
        changed[0x80 + i] = changed[0x80 + i] ^ 0xA5;
      }

      final writesBefore = t.writes;
      final erasesBefore = t.erases;
      final result = await _client(t).flash(changed);

      expect(result.clean, isTrue);
      expect(result.pagesKept, 14);
      expect(result.pagesWritten, 2, reason: '0x80 and 0x100, nothing else');
      expect(t.erases - erasesBefore, 2);
      expect(
        result.chunksWritten,
        lessThanOrEqualTo(4),
        reason: 'two pages are four 32-byte chunks',
      );
      expect(
        t.writes - writesBefore,
        lessThanOrEqualTo(4),
        reason: 'the whole point: 32 chunks became 4',
      );
      expect(t.holds(changed), isTrue);
      expect(result.chunksSkipped, greaterThanOrEqualTo(0));
    });

    test('a changed byte inside one chunk writes that page only', () async {
      final t = _device();
      final image = testImage(1024);
      await _client(t).flash(image);

      final changed = Uint8List.fromList(image);
      changed[0x20] = changed[0x20] ^ 0xFF;

      final result = await _client(t).flash(changed);
      expect(result.clean, isTrue);
      expect(result.pagesWritten, 1);
      expect(result.chunksWritten, 2, reason: 'the page is two chunks');
      expect(t.holds(changed), isTrue);
    });
  });

  group('the identity CRC comes first', () {
    test('a no-change update reads nothing, erases nothing, writes nothing', () async {
      final t = _device();
      final image = testImage(1024);
      await _client(t).flash(image);
      final reads = t.reads;
      final writes = t.writes;
      final erases = t.erases;
      final crcs = t.crcs;

      final again = await _client(t).flash(image);

      expect(again.clean, isTrue);
      expect(again.alreadyCurrent, isTrue);
      expect(again.outcome, FlashVerifyOutcome.confirmed);
      expect(again.rounds, 0, reason: 'no verification round ran');
      expect(again.verify.readBacks, 0, reason: 'nothing was read back');
      expect(t.reads, reads, reason: 'not one page read');
      expect(t.writes, writes);
      expect(t.erases, erases);
      expect(t.crcs, crcs + 1, reason: 'the identity CRC and nothing else');
      expect(again.stats.reads, 0);
      expect(again.stats.crcs, 1);
      expect(again.note, contains('already held this image'));
    });

    test('a few changed bytes rewrite their page and read back only that page', () async {
      final t = _device();
      final image = testImage(1024);
      await _client(t).flash(image);
      final changed = Uint8List.fromList(image);
      changed[0xC4] = changed[0xC4] ^ 0xFF; // the first chunk of page 0xC0
      final reads = t.reads;
      final erases = t.erases;
      final writes = t.writes;

      final result = await _client(t).flash(changed);

      expect(result.clean, isTrue);
      expect(result.pagesWritten, 1);
      expect(result.chunksWritten, 2, reason: 'the page is two chunks');
      expect(t.erases - erases, 1, reason: 'the page holds bytes, so it is erased');
      expect(t.writes - writes, 2);
      expect(
        t.reads - reads,
        33,
        reason: 'the diff probes 16 pages at chunk 0 (the changed page stops there), 15 continue '
            'to chunk 1, and the read-back is the one page the run wrote - 2 chunks',
      );
      expect(t.holds(changed), isTrue);
    });
  });

  group('an erase the page does not need', () {
    test('a page that already reads blank is written without an erase', () async {
      final t = _device();
      final image = testImage(256);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(t.erases, 0, reason: 'every page read blank, so no erase was needed');
      expect(result.stats.erasesSkipped, 4);
      expect(t.holds(image), isTrue);
    });

    test('a page that holds bytes is erased', () async {
      final t = _device();
      final image = testImage(256);
      t.space.setRange(0x40, 0x80, List<int>.filled(64, 0x11));

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(t.erases, 1, reason: 'only the page that held bytes');
      expect(result.stats.erasesSkipped, 3);
      expect(t.holds(image), isTrue);
    });
  });

  group('the window adapts to the wire', () {
    test('reads are pipelined as deep as the transport says, and settle there', () async {
      final t = _device()
        ..wireDepthLimit = 2
        ..readLatency = const Duration(milliseconds: 1);

      final result = await _client(t).flash(testImage(1024));

      expect(result.clean, isTrue);
      expect(
        t.maxReadsInFlight,
        2,
        reason: 'two reads overlapped once the window had grown',
      );
      expect(result.stats.window, 2);
      expect(result.stats.windowLimit, 2);
      expect(result.stats.retries, 0);
    });

    test('a relay that admits one request at a time stays at one', () async {
      final t = _device()..readLatency = const Duration(milliseconds: 1);

      final result = await _client(t).flash(testImage(1024));

      expect(result.clean, isTrue);
      expect(t.maxReadsInFlight, 1);
      expect(result.stats.window, 1);
      expect(result.stats.windowLimit, 1);
    });
  });

  group('the tail', () {
    test('a short image leaves the pages after it alone', () async {
      final t = _device();
      final image = testImage(512);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(result.pagesCompared, 8, reason: '512 B of the 1024 B space');
      expect(
        result.pagesBlanked,
        0,
        reason: 'the run does not blank a tail - the pages past the image stay',
      );
      expect(
        result.verify.expectedCrc,
        Bootloader.crc32(image),
        reason: 'the CRC covers [0, image length), the image itself',
      );
      expect(result.verify.crc, result.verify.expectedCrc);
      expect(
        t.crcLengths,
        everyElement(equals(512)),
        reason: 'the client asks for the image\'s length, not the app space\'s',
      );
      for (var i = 512; i < 1024; i++) {
        expect(t.space[i], 0xFF, reason: 'tail byte $i - untouched, and blank already');
      }
    });

    test('a shrinking image leaves the earlier one\'s tail stale, and both measures pass', () async {
      final t = _device();
      await _client(t).flash(testImage(1024));
      // Now upload a shorter image. Its own range is what is proven; the bytes of the longer image
      // past its end are neither erased nor verified (the owner's trade, 2026-12-03).
      final short = testImage(256);
      final erasesBefore = t.erases;
      final writesBefore = t.writes;

      final result = await _client(t).flash(short);

      expect(result.clean, isTrue);
      expect(result.outcome, FlashVerifyOutcome.confirmed);
      expect(result.pagesBlanked, 0);
      expect(
        result.verify.expectedCrc,
        Bootloader.crc32(short),
        reason: 'the CRC vouches for the image, not for what sits past its end',
      );
      expect(t.crcLengths.last, 256);
      // The stale bytes are still there ...
      for (var i = 256; i < 1024; i++) {
        expect(
          t.space[i],
          i & 0xFF,
          reason: 'tail byte $i still holds the longer image\'s byte',
        );
      }
      // ... and nothing the run did touches them: the shorter image is the longer one's own prefix,
      // so not one page even had to be rewritten - zero erases, zero writes, and the stale tail was
      // never read or erased.
      expect(t.erases, erasesBefore, reason: 'not one erase on the second run');
      expect(t.writes, writesBefore, reason: 'not one write on the second run');
      expect(
        t.erases,
        0,
        reason: 'the first upload found every page blank, so the blank check spared every erase',
      );
    });

    test('no page past the image is ever erased, even a protected one', () async {
      final t = _device();
      // The DAS keeps its 512-byte storage at the top of its app space and its erase stops short
      // of it. The run never asks it to erase anything there any more, so the refusal cannot fire.
      t.protectedPages.add(960);
      t.space.setRange(960, 1024, List<int>.filled(64, 0x5A));

      final result = await _client(t).flash(testImage(512));

      expect(result.clean, isTrue);
      expect(result.pagesProtected, 0, reason: 'nothing is protected from a blank');
      expect(
        t.erases,
        0,
        reason: 'the eight pages the image occupies read blank, so none of them needed an erase '
            '- and none past it was ever asked for',
      );
      expect(t.space.sublist(960, 1024), List<int>.filled(64, 0x5A));
      expect(result.note, isNot(contains('not blankable')));
    });

    test('a protected page the image needs is a node refusal', () async {
      final t = _device();
      t.protectedPages.add(0);
      // The page must be erased for the image to land, and the node will not erase it. It holds
      // bytes, so the blank check does not spare the erase: an already-blank page would simply be
      // written, which is correct and not a refusal.
      t.space.setRange(0, 64, List<int>.filled(64, 0x5A));
      // A page cannot be erased, so the image cannot be written there.
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.nodeRefused)
              .having((a) => a.message, 'message', contains('refused')),
        ),
      );
      expect(t.writes, 0, reason: 'nothing was programmed');
    });
  });

  group('a core-sized page past the image', () {
    test('a 4 KB sector larger than the image is written to its end, no further', () async {
      // The core's erase unit is a 4 KB sector and its image does not fill one: the last page runs
      // past the image's last whole chunk, which is exactly where the model and the read-back must
      // stop (the pre-2026-12-03 model was app-space sized and hid this).
      final t = FakeBootloaderTransport(
        appSize: 8192,
        pageSize: 4096,
        name: 'Tamu v2.0A',
      );
      final image = testImage(5000); // padded to 5024, so the last sector runs 3168 B past it

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(result.outcome, FlashVerifyOutcome.confirmed);
      expect(result.pagesCompared, 2, reason: 'two sectors hold the image');
      expect(result.pagesWritten, 2);
      expect(
        result.chunksWritten,
        157,
        reason: '5000 B is 157 chunks; the sector\'s other 100 are not the image\'s',
      );
      expect(t.crcLengths.last, 5000, reason: 'the image length, not the model\'s');
      expect(t.space.sublist(0, 5000), image, reason: 'byte for byte');
      expect(
        t.space.sublist(5000, 8192),
        List<int>.filled(3192, 0xFF),
        reason: 'the sector read blank, so nothing was erased and only the image\'s chunks went out',
      );
    });

    test('a sector past the image stays stale and a no-change update touches nothing', () async {
      final t = FakeBootloaderTransport(appSize: 12288, pageSize: 4096);
      final image = testImage(5000);
      await _client(t).flash(image);
      // What a longer image used to hold in the third sector: stale, and never read again.
      t.space.setRange(8192, 12288, List<int>.filled(4096, 0x5A));
      final erases = t.erases;
      final writes = t.writes;

      final again = await _client(t).flash(image);

      expect(again.clean, isTrue);
      expect(again.pagesKept, 2);
      expect(again.pagesWritten, 0);
      expect(t.erases, erases, reason: 'zero erase commands on a no-change update');
      expect(t.writes, writes, reason: 'zero writes on a no-change update');
      expect(
        t.space.sublist(8192, 12288),
        List<int>.filled(4096, 0x5A),
        reason: 'the sector past the image is neither erased nor verified',
      );
      expect(again.verify.crc, Bootloader.crc32(image));
    });
  });

  group('a page the device programs whole (the DAS geometry)', () {
    // A 64-byte page with a 32-byte payload is programmed in one step by its SECOND chunk: the
    // bootloader holds the page-start chunk and commits the page when the second arrives, refusing
    // a second half it never staged and never committing a held first half. So a page being
    // written has to go out whole, and the all-0xFF half with it - programming 0xFF over an erased
    // slot is a no-op.

    test('a page whose FIRST half is blank is sent whole, in page order', () async {
      final t = _device()..stagedPages = true;
      final image = _halfBlankImage(firstHalf: true);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue, reason: 'the page programs with both halves');
      expect(t.holds(image), isTrue);
      expect(
        t.writeOffsets,
        [0x00, 0x20, 0x40, 0x60, 0x80, 0xA0, 0xC0, 0xE0],
        reason: 'the blank first half goes out with the second, every page in order',
      );
      expect(result.chunksWritten, 8);
      expect(
        result.chunksSkipped,
        0,
        reason: 'no half of a written page is skipped',
      );
    });

    test('a page whose SECOND half is blank is sent whole, in page order', () async {
      final t = _device()..stagedPages = true;
      final image = _halfBlankImage(firstHalf: false);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(t.holds(image), isTrue);
      expect(
        t.writeOffsets,
        [0x00, 0x20, 0x40, 0x60, 0x80, 0xA0, 0xC0, 0xE0],
        reason: 'a held first half is never committed, so the page needs both',
      );
      expect(result.chunksWritten, 8);
      expect(result.chunksSkipped, 0);
    });

    test('a page blank in BOTH halves is skipped whole and stays erased', () async {
      final t = _device()..stagedPages = true;
      // Page 1 (0x40..0x7F) is blank in the image and holds bytes on the device, so it really is
      // rewritten: a page that already matched would be kept and never reach the write path.
      t.space.setRange(0x40, 0x80, List<int>.filled(64, 0x11));
      final image = Uint8List.fromList(
        List<int>.generate(256, (i) => 0xA0 | (i & 0x1F)),
      )..fillRange(0x40, 0x80, 0xFF);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(t.holds(image), isTrue);
      expect(
        t.writeOffsets,
        [0x00, 0x20, 0x80, 0xA0, 0xC0, 0xE0],
        reason: 'page 0x40 is erased and neither of its chunks is sent',
      );
      expect(result.pagesWritten, 4);
      expect(result.chunksSkipped, 2, reason: 'both halves of the blank page');
      expect(t.space.sublist(0x40, 0x80), List<int>.filled(64, 0xFF));
    });

    test('an image ending mid-page still sends that page\'s second half', () async {
      final t = _device()..stagedPages = true;
      // 208 B is padded to 224, so page 0xC0 starts inside the model (chunk 0xC0 holds image
      // bytes) and its second chunk (0xE0) is the model's 0xFF padding: the erase blanked it and
      // the write leaves it blank, but the page is only programmed when that chunk arrives.
      final image = testImage(208);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(
        t.writeOffsets.sublist(t.writeOffsets.length - 2),
        [0xC0, 0xE0],
      );
      expect(t.space.sublist(208, 224), List<int>.filled(16, 0xFF));
    });

    test('an image with no blank half sends exactly the chunks it always did', () async {
      // The regression guard for the change: with nothing blank the whole-page rule adds nothing,
      // and the sequence is the image's own chunks ascending, as the per-chunk path sent them.
      final t = _device()..stagedPages = true;
      final image = testImage(1024);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(
        t.writeOffsets,
        List<int>.generate(32, (i) => i * Bootloader.payloadSize),
        reason: 'every chunk of every page, ascending',
      );
      expect(result.chunksWritten, 32);
      expect(result.chunksSkipped, 0);
    });

    test('a refused half re-sends the PAGE: an erase and both halves again', () async {
      // A lost ack on the DAS leaves a held first half that nothing can join, so the next chunk is
      // refused. The recovery is the page, not the chunk: erase, then both halves.
      final t = _device()..stagedPages = true;
      final image = testImage(256);
      t.rejectWriteOnce.add(0x20);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(result.stats.writeRetries, 1);
      expect(
        t.writeOffsets.take(4).toList(),
        [0x00, 0x20, 0x00, 0x20],
        reason: 'the page went out again from its first half',
      );
      expect(t.holds(image), isTrue);
    });
  });

  group('a core sector still programs per chunk', () {
    test('a blank chunk inside a 4 KB sector is not sent', () async {
      // The 4 KB sector is programmed chunk by chunk, so a chunk the erase already left blank stays
      // unsent - sending them would inflate a 741 KB image's writes for no gain.
      final t = FakeBootloaderTransport(
        appSize: 8192,
        pageSize: 4096,
        name: 'Tamu v2.0A',
      );
      final image = testImage(4096);
      image.fillRange(0x800, 0x820, 0xFF);

      final result = await _client(t).flash(image);

      expect(result.clean, isTrue);
      expect(result.pagesWritten, 1);
      expect(
        result.chunksWritten,
        127,
        reason: 'the sector is 128 chunks; the blank one is not sent',
      );
      expect(result.chunksSkipped, 1);
      expect(t.writeOffsets, isNot(contains(0x800)));
    });
  });

  group('the two measures', () {
    test('a CRC that matches while a byte differs is its own outcome', () async {
      // The stored bytes and the CRC are right; the READ path is not. One correction round cannot
      // settle that, so five run and the run stops naming both measures.
      final t = _device()..readLies = true;
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.verifyMismatch)
              .having(
                (a) => a.message,
                'message',
                contains('CRC matches, read-back differs'),
              )
              .having((a) => a.mismatches, 'mismatches', isNotNull),
        ),
      );
    });

    test('the read-back is the only measure when the core reports no reason byte', () async {
      // An old core answers a passthrough FAIL with no reason byte; that is the one CRC failure
      // the run tolerates, and the read-back then carries the verification alone.
      final t = _device()..crcUnreported = true;
      final result = await _client(t).flash(testImage(1024));

      expect(result.outcome, FlashVerifyOutcome.readBackOnly);
      expect(result.clean, isTrue);
      expect(result.verify.hasCrc, isFalse);
      expect(result.note, contains('CRC none'));
      expect(result.note, contains('all identical'));
    });

    test('a device that REFUSES the CRC length stops the run, by name', () async {
      // The two ends disagreeing about the protocol is not something the read-back may paper over:
      // the refusal is named, and the image is not reported confirmed.
      final t = _device()..noCrc = true;
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.nodeRefused)
              .having((a) => a.message, 'message', contains('refused')),
        ),
      );
    });

    test('a write the device took and lost is corrected once', () async {
      final t = _device()..dropWriteOnce.add(0x140);
      final result = await _client(t).flash(testImage(1024));

      expect(result.clean, isTrue);
      expect(result.correctionRounds, 1);
      expect(result.rounds, 2);
      expect(result.chunksWritten, greaterThan(32), reason: 'the page was rewritten');
      expect(t.holds(testImage(1024)), isTrue);
    });
  });

  group('correction rounds', () {
    test('one corrupt word mid-verify is named, then fixed', () async {
      final t = _device();
      var corrupted = false;
      t.beforeReadBack = (device, round) {
        // Call 1 is the identity CRC; the first verification's CRC is call 2, and the hook runs
        // between that CRC and its read-back.
        if (round != 2 || corrupted) return;
        corrupted = true;
        // A word damaged between the CRC exchange and the read-back, the way an SWD write does.
        device.space[0x140] = 0xDE;
        device.space[0x141] = 0xAD;
      };

      final result = await _client(t).flash(testImage(1024));

      expect(result.clean, isTrue);
      expect(result.correctionRounds, 1);
      expect(result.corrections, greaterThan(0));
      expect(t.holds(testImage(1024)), isTrue);
    });

    test('five corrupt rounds, and the sixth failure names the offsets', () async {
      final t = _device();
      // Everything the run programs is broken again before every read-back: a flash that will not
      // hold its data, or a bench hook that keeps damaging the same page.
      t.beforeReadBack = (device, round) {
        device.space[0x140] = 0xDE;
        device.space[0x141] = 0xAD;
      };

      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.verifyMismatch)
              .having(
                (a) => a.message,
                'message',
                allOf(contains('five correction rounds'), contains('0x140')),
              )
              .having((a) => a.mismatches?.pages, 'pages', [0x140]),
        ),
      );
      // Five corrections ran, i.e. six verifications plus the identity CRC that opened the run,
      // and then it stopped.
      expect(t.rounds, 7);
    });

    test('a clean read-back rewrites nothing', () async {
      final t = _device();
      await _client(t).flash(testImage(1024));
      final writes = t.writes;
      final erases = t.erases;

      await _client(t).flash(testImage(1024));

      expect(t.writes, writes);
      expect(t.erases, erases);
    });
  });

  group('a v1 bootloader is refused', () {
    test('nothing is written and the message says why', () async {
      final t = _device()..oldBootloader = true;
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.oldBootloader)
              .having(
                (a) => a.message,
                'message',
                allOf(contains('pre-v2'), contains('nothing was written')),
              )
              .having((a) => a.remedy, 'remedy', contains('protocol v2')),
        ),
      );
      expect(t.writes, 0);
      expect(t.erases, 0);
      expect(t.reads, 0);
    });

    test('identify() refuses it too, so a probe says so', () async {
      final t = _device()..oldBootloader = true;
      await expectLater(
        _client(t).identify(),
        throwsA(
          isA<FlashAborted>().having(
            (a) => a.fault,
            'fault',
            FlashFault.oldBootloader,
          ),
        ),
      );
    });
  });

  group('the four passthrough reasons are kept apart', () {
    test('busy is waited out, not treated as a failure', () async {
      final t = _device()..busyLeft = 3;
      final result = await _client(t).flash(testImage(1024));

      expect(result.clean, isTrue);
      expect(t.busyLeft, 0);
    });

    test('a relay that stays busy fails as busy', () async {
      final t = _device()..busyAlways = true;
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.busy)
              .having((a) => a.message, 'message', contains('outstanding')),
        ),
      );
      expect(t.writes, 0);
    });

    test('the busy backoff is bounded, so it cannot livelock', () async {
      // Five waits across six attempts: 250 + 500 + 1000 + 2000 + 2000 = 5.75 s; nothing grows
      // past the cap.
      final client = BootloaderClient();
      expect(client.busyBackoff, const Duration(milliseconds: 250));
      expect(client.busyBackoffCap, const Duration(seconds: 2));
      expect(client.busyAttempts, 6);
      var total = 0;
      var wait = client.busyBackoff;
      for (var i = 1; i < client.busyAttempts; i++) {
        total += wait.inMilliseconds;
        final next = wait.inMilliseconds * 2;
        wait = Duration(
          milliseconds: next > client.busyBackoffCap.inMilliseconds
              ? client.busyBackoffCap.inMilliseconds
              : next,
        );
      }
      expect(total, 5750, reason: 'the whole bounded busy wait for one request');
    });

    test('malformed is a client bug: it stops at once', () async {
      final t = _device()..malformed = true;
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.malformed)
              .having((a) => a.remedy, 'remedy', contains('bug in the app')),
        ),
      );
      expect(t.writes, 0);
      expect(t.reads, 0);
    });

    test('node silent is not retried: it stops the run', () async {
      final t = _device();
      t.beforeReadBack = (device, round) {
        // Silence the node for the read-back, and zero the counter so the assertion below counts
        // the read-back's own attempts and not the compare pass's reads.
        device.silent = true;
        device.reads = 0;
      };
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>().having(
            (a) => a.fault,
            'fault',
            FlashFault.nodeSilent,
          ),
        ),
      );
      // One read attempt, not three: the core's 0x03 is a verdict, not our link.
      expect(t.reads, 1);
    });

    test('a FAIL with no reason byte is its own fault', () async {
      final t = _device()..unreported = true;
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.unreportedRefusal)
              .having((a) => a.remedy, 'remedy', contains('reason')),
        ),
      );
    });

    test('a node that is not there answers identify with nothing', () async {
      final t = _device()..silent = true;
      expect(await _client(t).identify(), isNull);
      await expectLater(
        _client(t).flash(testImage(1024)),
        throwsA(
          isA<FlashAborted>().having(
            (a) => a.fault,
            'fault',
            FlashFault.noAnswer,
          ),
        ),
      );
    });
  });

  group('the run is bounded', () {
    test('an expired deadline stops it before the first chunk', () async {
      final t = _device();
      await expectLater(
        _client(t).flash(
          testImage(1024),
          deadline: const Duration(milliseconds: -1),
        ),
        throwsA(
          isA<FlashAborted>()
              .having((a) => a.fault, 'fault', FlashFault.deadline)
              .having((a) => a.message, 'message', contains('deadline')),
        ),
      );
      expect(t.writes, 0);
    });

    test('the user can cancel between pages', () async {
      final t = _device();
      await expectLater(
        _client(t).flash(
          testImage(1024),
          isCancelled: () => t.writes >= 2,
        ),
        throwsA(
          isA<FlashAborted>().having(
            (a) => a.fault,
            'fault',
            FlashFault.cancelled,
          ),
        ),
      );
      expect(t.writes, lessThan(32), reason: 'it stopped early');
    });

    test('the deadline covers five rounds plus corrections', () {
      // Six verifications of the DAS space (448 chunk reads each, 5.9 s measured) plus the write
      // pass and five correction rounds. 180 s is the firmware probe's floor; this is well past it.
      expect(
        BootloaderClient.flashDeadline.inSeconds,
        greaterThanOrEqualTo(180),
      );
      expect(BootloaderClient.flashDeadline.inMinutes, 10);
    });

    test('an image larger than the app space is refused before anything', () async {
      final t = _device();
      await expectLater(
        _client(t).flash(testImage(2048), maxImageSize: 1024),
        throwsA(isA<ArgumentError>()),
      );
      expect(t.identifies, 0);
      expect(t.writes, 0);
    });

    test('an image needing more than the last page is refused', () async {
      final t = _device();
      await expectLater(
        _client(t).flash(testImage(1025)),
        throwsA(isA<ArgumentError>()),
      );
      expect(t.writes, 0);
    });

    test('a caller CRC that is not the image\'s is refused', () async {
      final t = _device();
      await expectLater(
        _client(t).flash(testImage(512), expectedCrc: 0x12345678),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('the caller CRC is accepted when it is the image\'s', () async {
      final t = _device();
      final result = await _client(t).flash(
        testImage(512),
        expectedCrc: Bootloader.crc32(testImage(512)),
      );
      expect(result.clean, isTrue);
    });
  });

  group('verify() on its own writes nothing', () {
    test('reports both measures and leaves the device alone', () async {
      final t = _device();
      final client = _client(t);
      await client.flash(testImage(512));
      final writes = t.writes;
      final erases = t.erases;

      final clean = await client.verify(testImage(512));
      expect(clean.clean, isTrue);
      expect(clean.outcome, FlashVerifyOutcome.confirmed);

      final other = await client.verify(testImage(1024));
      expect(other.clean, isFalse);
      expect(other.differing, greaterThan(0));
      expect(t.writes, writes, reason: 'a verify is read-only');
      expect(t.erases, erases);
    });
  });

  test('identify exposes the app size, the page size and the name', () async {
    final t = FakeBootloaderTransport(appSize: 14336, pageSize: 64);
    final id = await _client(t).identify();

    expect(id, isNotNull);
    expect(id!.appSize, 14336);
    expect(id.pageSize, 64);
    expect(id.name, 'DAS v0.1');
    expect(id.pages, 224);
    expect(id.toString(), contains('14336'));
  });

  test('identify returns null when the device does not answer', () async {
    final t = _device()..silent = true;
    expect(await _client(t).identify(), isNull);
  });

  // The passthrough CIDs are wire values shared with the firmware's Device.h; a remap on either
  // side would silently break every passthrough operation. Docs/Services/Bootloader.md "Core
  // Bootloader Passthrough Commands (002x)": they follow the bootloader command order.
  group('passthrough command IDs follow the command order', () {
    test('0x20 identify, 0x21 read, 0x22 erase, 0x23 write, 0x24 CRC', () {
      expect(coreBootIdentify, 0x20);
      expect(coreBootRead, 0x21);
      expect(coreBootErase, 0x22);
      expect(coreBootWrite, 0x23);
      expect(coreBootCrc, 0x24);
    });

    test('each CID is its frame\'s operation, in order', () {
      final ids = [
        coreBootIdentify,
        coreBootRead,
        coreBootErase,
        coreBootWrite,
        coreBootCrc,
      ];
      expect(ids, List<int>.generate(5, (i) => 0x20 + i));
      // The bootloader operation bits 1-3 of each pair's request: 0 identify, 1 read, 2 erase,
      // 3 write, 4 CRC.
      for (var rank = 0; rank < 5; rank++) {
        expect((ids[rank] - 0x20), rank);
        expect(Bootloader.cmdIdentifyRequest + (rank << 1), rank << 1);
      }
    });
  });

  group('flashPackage()', () {
    test('a valid package flashes and returns manifest metadata', () async {
      // 960 B of image in a 1024 B app space: the padded image does NOT fill the space, so the
      // manifest's crc32_padded and the run's whole-space CRC differ - the shape that refused
      // every real Tamu_v2_0A package when flashPackage passed crc32_padded as expectedCrc.
      final fake = PackageForTest(image: testImage(960));
      final t = _device();
      final phases = <FlashPhase>[];
      final result = await _client(t).flashPackage(
        fake.build(),
        expectedTarget: 'Tamu_v2_0A',
        name: fake.name,
        onProgress: (p) {
          if (phases.isEmpty || phases.last != p.phase) phases.add(p.phase);
        },
      );

      expect(result.clean, isTrue);
      expect(result.version, fake.version);
      expect(result.buildCommit, fake.buildCommit);
      expect(result.target, 'Tamu_v2_0A');
      expect(result.outcome, FlashVerifyOutcome.confirmed);
      expect(t.holds(fake.image), isTrue);
      expect(
        phases,
        containsAllInOrder([
          FlashPhase.comparing,
          FlashPhase.writing,
          FlashPhase.verifying,
          FlashPhase.done,
        ]),
      );
    });

    test('a tampered package is refused with PackageRefused', () async {
      final fake = PackageForTest();
      final damaged = Uint8List.fromList(fake.image);
      damaged[0x40] ^= 0x5A;
      fake.payload = damaged;

      final t = _device();
      await expectLater(
        _client(t).flashPackage(
          fake.build(),
          expectedTarget: 'Tamu_v2_0A',
          name: fake.name,
        ),
        throwsA(
          isA<PackageRefused>()
              .having((r) => r.problems, 'problems', isNotEmpty),
        ),
      );
      expect(t.writes, 0, reason: 'nothing was written when package refused');
    });

    test('a package for the wrong target is refused', () async {
      final fake = PackageForTest(target: 'DAS_v0_1');
      final t = _device();

      await expectLater(
        _client(t).flashPackage(
          fake.build(),
          expectedTarget: 'Tamu_v2_0A',
          name: fake.name,
        ),
        throwsA(
          isA<PackageRefused>()
              .having(
                (r) => r.problems,
                'problems',
                anyElement(contains('the package is for DAS_v0_1, but this route writes Tamu_v2_0A at 0x00090000')),
              ),
        ),
      );
      expect(t.writes, 0);
    });

    test('a bare image (not a .fw.zip) is refused', () async {
      final t = _device();
      final bareImage = Uint8List.fromList(List.generate(64, (i) => i));

      await expectLater(
        _client(t).flashPackage(
          bareImage,
          expectedTarget: 'Tamu_v2_0A',
          name: 'Tamu_v2_0A.bin',
        ),
        throwsA(
          isA<PackageRefused>()
              .having(
                (r) => r.problems,
                'problems',
                anyElement(contains('is a bare image; choose the package')),
              ),
        ),
      );
      expect(t.writes, 0);
    });

    test('a package with wrong format is refused', () async {
      final fake = PackageForTest()..format = 2;
      final t = _device();

      await expectLater(
        _client(t).flashPackage(
          fake.build(),
          expectedTarget: 'Tamu_v2_0A',
          name: fake.name,
        ),
        throwsA(
          isA<PackageRefused>()
              .having(
                (r) => r.problems,
                'problems',
                anyElement(contains('manifest format is 2, this app verifies 1')),
              ),
        ),
      );
      expect(t.writes, 0);
    });
  });

  group('the window controller', () {
    test('raises one step at a time, never past the wire', () {
      final w = CommandWindow(limit: 2, growth: 2);
      expect(w.depth, 1);
      w.grow();
      expect(w.depth, 1, reason: 'one clean batch is not enough');
      w.grow();
      expect(w.depth, 2);
      for (var i = 0; i < 10; i++) {
        w.grow();
      }
      expect(w.depth, 2, reason: 'the wire holds two frames, not three');
    });

    test('a retry takes it back to one, and counts it', () {
      final w = CommandWindow(limit: 2, growth: 1);
      w.grow();
      expect(w.depth, 2);
      w.backOff();
      expect(w.depth, 1);
      expect(w.backOffs, 1);
      w.backOff();
      expect(w.depth, 1, reason: 'the floor is one command in flight');
      expect(w.backOffs, 2);
    });

    test('the latency is a moving average of the samples', () {
      final w = CommandWindow(alpha: 0.5);
      expect(w.latency, isNull);
      w.observe(const Duration(milliseconds: 10));
      expect(w.latency, const Duration(milliseconds: 10));
      w.observe(const Duration(milliseconds: 20));
      expect(w.latency, const Duration(milliseconds: 15));
    });
  });
}
