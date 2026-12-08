/// A whole-file read that lost fragments: detected, re-requested, and never decoded from a
/// prefix.
///
/// The failure is the owner's report ("the storage and emote editor doesn't even open"), captured
/// on the rig on 2026-11-04:
///
///   * `test/fixtures/ble_filetable_reply.bin` - the `.TABLE  ` read over BLE from THIS host
///     (`E4:B0:63:C8:20:72`, advertised as `Akyirr`), captured by an independent probe that speaks
///     the App Interface framing and shares no code with the app. It is **223 of 256 fragments**,
///     the first hole at fragment **202**, and the STOP frame never came: the core answers a bolt
///     of 16 kB from one handler into an 8 kB transmit ring and drops whole frames when the link
///     back-pressures (Issues.md E74).
///   * `test/fixtures/table_reply_usb.bin` - the same read over the rig's USB serial link
///     (`dart run tool/storage_read.dart --capture test/fixtures/table_reply_usb.bin` on
///     2026-11-04): **256 of 256 fragments with the STOP frame**, 16384 bytes of table.
///
/// The app's answer is the owner's ruling - "process it correctly no matter what (re-request if
/// something fails, detect it)": a reply with a hole is never parsed (`StorageClient`'s read
/// policy), and since CID 5 took a content offset (firmware `559a340`) the re-request RESUMES at
/// the first missing byte instead of asking for the whole file again.
///
/// The captured replies in this file are what an OLD device answers: the fake repeats the same
/// stream from fragment 0 whatever offset it is asked for, which is the shape of a firmware with
/// no offset form. The client here STATES [Capability.storageRange], so the reply's own first
/// index - fragment 0 to a request for a later fragment - is what exposes the lie; the policy's
/// answer is exactly one whole-file re-request, and then the failure is reported. A device that
/// does not carry the bit at all is read whole from the start, said once: see
/// `storage_read_resume_test.dart`.
///
/// The failure names the hole and the attempt count: `fragment 202 of 256 never arrived (33 of
/// 256 missing, 223 received) ... It was asked 3 time(s).` and `lastReadFailure` says which KIND
/// it was ([ReadFailure]).
library;

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/fragment_reassembler.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/types.dart' show Capability, uint32FromBytes;

import 'support/fake_channel.dart';
import 'support/storage_fixtures.dart';
import 'package:tamuapp/core/storage_client.dart';

const int _txId = 0xF321; // the transaction the probe used

/// Replays a captured packet stream the way the app's link does: parse the frames, feed the
/// reassembler, and close a stream that stopped without its STOP frame.
///
/// A strict stream aborts at the first gap, which is the pre-fix behaviour this file still pins;
/// a tolerant one yields every fragment it got plus the gap.
PacketResponse _replay(List<int> stream, {bool tolerant = true}) {
  final frames = PacketStreamParser().feed(stream);
  final reassembler = FragmentReassembler()..begin(_txId, tolerant: tolerant);
  FragmentEvent? last;
  for (final frame in frames) {
    last = reassembler.feed(_txId, frame);
    if (last is FragmentAbort) break;
  }
  if (last is FragmentComplete) {
    return PacketResponse(
      payload: last.payload,
      success: true,
      fail: false,
      chunks: last.chunks,
      missing: last.missing,
      stopped: last.stopped,
      total: last.total,
    );
  }
  final done = reassembler.finish(_txId)!;
  return PacketResponse(
    payload: done.payload,
    success: true,
    fail: false,
    chunks: done.chunks,
    missing: done.missing,
    stopped: false,
    total: done.total,
  );
}

/// Replays already-parsed frames the way the app's link does, closing the stream without a STOP
/// frame - the shape of a reply the device stopped sending.
PacketResponse _replayFrames(List<PacketFrame> frames) {
  final reassembler = FragmentReassembler()..begin(_txId, tolerant: true);
  for (final frame in frames) {
    reassembler.feed(_txId, frame);
  }
  final done = reassembler.finish(_txId)!;
  return PacketResponse(
    payload: done.payload,
    success: true,
    fail: false,
    chunks: done.chunks,
    missing: done.missing,
    stopped: false,
    total: done.total,
  );
}

/// The device's own reply, cut after [count] fragments: the link lost the rest AND the STOP frame.
List<PacketFrame> _firstFragments(List<int> stream, int count) =>
    PacketStreamParser().feed(stream).take(count).toList();

/// A channel that answers a storage read from a list of replies, repeating the last one; a null
/// entry is "the device did not answer".
class _ReplyChannel extends FakeTolerantChannel {
  _ReplyChannel(this.replies);

  final List<PacketResponse?> replies;
  final List<String> asked = [];

  /// The content offset each request carried, as the wire says it: 0 for a name-only payload.
  final List<int> offsets = [];

  @override
  int takeTxId() => 0xF900;

  @override
  Future<PacketResponse> answer(
    int targetId,
    ServiceType service,
    int functionCid, {
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 2),
  }) async {
    asked.add(StorageClient.unpadName(payload));
    offsets.add(payload.length >= 12 ? uint32FromBytes(payload, 8) : 0);
    final reply = replies[math.min(asked.length - 1, replies.length - 1)];
    if (reply == null) throw StateError('the device did not answer');
    return reply;
  }
}

void main() {
  final truncated = fixture('ble_filetable_reply.bin');
  final whole = fixture('table_reply_usb.bin');

  group('the captured BLE reply (223 of 256, no STOP)', () {
    late List<PacketFrame> frames;

    setUpAll(() {
      // The probe received 480-byte notifications; the parser is chunk-size independent, which
      // is why a fixed split is faithful.
      final parser = PacketStreamParser();
      frames = <PacketFrame>[];
      for (var off = 0; off < truncated.length; off += 480) {
        frames.addAll(
          parser.feed(
            truncated.sublist(off, math.min(off + 480, truncated.length)),
          ),
        );
      }
    });

    test('is a fragmented reply that stops without its STOP frame', () {
      expect(frames, hasLength(223), reason: '223 fragments arrived of 256');
      expect(frames.every((f) => f.isFrag), isTrue);
      expect(frames.any((f) => f.isStop), isFalse, reason: 'no closing frame');
      final first = fragInfoOf(frames.first.payload);
      expect(first.current, 0);
      expect(first.total, 256, reason: 'a 16 kB file at 64 bytes per fragment');
      final indexes = [for (final f in frames) fragInfoOf(f.payload).current];
      expect(indexes.contains(202), isFalse, reason: 'the first hole');
      expect(indexes.contains(214), isTrue);
    });

    test('a strict stream still aborts at the hole', () {
      final strict = FragmentReassembler()..begin(_txId);
      FragmentEvent? last;
      for (final frame in frames) {
        last = strict.feed(_txId, frame);
        if (last is FragmentAbort) break;
      }
      expect(last, isA<FragmentAbort>());
      expect(
        (last! as FragmentAbort).reason,
        'fragment 214/256 out of order (expected 202/256)',
        reason: 'the exact line this failure logged, quoted verbatim',
      );
    });

    test('the gap names the hole index and the missing STOP', () {
      final response = _replay(truncated);
      expect(response.partial, isTrue);
      expect(response.gap!.firstHole, 202);
      expect(response.missing, hasLength(33));
      expect(
        response.gap!.message,
        'fragment 202 of 256 never arrived (33 of 256 missing, 223 received); '
        'the stream stopped without its STOP frame',
      );
    });

    test('the hole is resumed at its own offset, and a device with no offset form '
        'gets ONE whole re-request', () async {
      // The 223-of-256 capture is what an old firmware answers: it ignores the 4 bytes after the
      // name and repeats the same stream from fragment 0. The read asks for byte 12928 (fragment
      // 202, the first hole), sees the answer start at fragment 0, says so once and re-reads the
      // whole file a single time - never a loop of whole-file bursts.
      final channel = _ReplyChannel([_replay(truncated)]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final client = StorageClient(
        deviceId: 1,
        capabilities: Capability.storageRange,
      );
      final table = await client.readFileTable();

      expect(table, isNull, reason: 'a partial table is never data');
      expect(
        channel.offsets,
        [0, 202 * 64, 0],
        reason:
            'the re-request carried the first missing byte (12928), not 0; the device '
            'answered from fragment 0, so the fallback asked for the whole file once',
      );
      expect(
        channel.asked,
        hasLength(3),
        reason: 'one offset resume, one whole-file re-request, then it is reported',
      );
      expect(channel.asked, everyElement('.TABLE'));
      expect(client.lastReadAttempts, 3);
      expect(client.lastReadFailure, ReadFailure.fragmentHole);
      expect(
        client.lastReadError,
        contains('fragment 202 of 256 never arrived'),
        reason: 'the hole is still named in the report',
      );
      expect(
        client.lastReadError,
        contains('no offset form'),
        reason: 'the fallback is stated, not silent',
      );
      expect(client.lastReadError, contains('fragment hole'));
    });

    test('a stream cut at 200 of 256 resumes at 12800 and is bounded', () async {
      // The card's fixture shape: the device's own 256-fragment table, with everything from
      // fragment 200 on lost. The read asks for byte 12800 first; the fake - an old device -
      // answers from fragment 0 again, which costs exactly one whole-file re-request.
      final cut = _replayFrames(_firstFragments(whole, 200));
      expect(cut.total, 256);
      expect(cut.chunks, hasLength(200));
      expect(cut.missing, hasLength(56));
      expect(cut.stopped, isFalse);

      final channel = _ReplyChannel([cut]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final client = StorageClient(
        deviceId: 1,
        capabilities: Capability.storageRange,
      );
      final read = await client.readFileTableResult();

      expect(read.ok, isFalse);
      expect(read.partial, isTrue);
      expect(read.failure, ReadFailure.fragmentHole);
      expect(channel.offsets, [0, 200 * 64, 0]);
      expect(read.attempts, 3, reason: 'bounded: the range budget plus the one fallback');
      expect(
        read.detail,
        contains(
          'fragment 200 of 256 never arrived (56 of 256 missing, 200 received)',
        ),
      );
      expect(read.detail, contains('asked 3 time(s)'));
    });
  });

  group('recovery', () {
    /// A reply that carried NOT ONE fragment: the head of a reply, cut before it started. The
    /// app's own link no longer produces this shape (the stall watchdog is armed by the first
    /// fragment, so the request deadline owns the head), but a channel can report it - and the
    /// read policy's answer to it is the one this group pins.
    const emptyHead = PacketResponse(
      payload: [],
      success: true,
      fail: false,
      stopped: false,
      total: 0,
    );

    test('a reply that carried nothing is a head, and it is asked again', () async {
      // A head is not a hole: nothing of the answer arrived, so the question is unanswered rather
      // than answered short. The read re-sends (the shape the review found being reported once as
      // a device that sent no part of the reply).
      final channel = _ReplyChannel([emptyHead, _replay(whole)]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final read = await StorageClient(deviceId: 1).readFileTableResult();

      expect(read.ok, isTrue, reason: 'the re-send arrived whole');
      expect(read.records, hasLength(32));
      expect(read.attempts, 2, reason: 'one re-send, then the answer');
      expect(channel.asked, hasLength(2));
    });

    test('a head that never starts is bounded by the attempt count', () async {
      final channel = _ReplyChannel([emptyHead]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final client = StorageClient(deviceId: 1);
      final read = await client.readFileTableResult();

      expect(read.ok, isFalse);
      expect(
        channel.asked,
        hasLength(StorageClient.readAttempts),
        reason: 'a head is retried like any failed attempt, and then it stops',
      );
      expect(read.detail, contains('no part of the reply'));
      expect(read.detail, contains('asked 3 time(s)'));
      expect(client.lastReadAttempts, StorageClient.readAttempts);
    });

    test('the read heals the hole itself, on a link with no offset form', () async {
      // A device that ignores the offset costs one whole-file re-request, and this fake answers
      // the second read whole - so the read recovers without the user ever pressing Try again.
      final channel = _ReplyChannel([_replay(truncated), _replay(whole)]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final client = StorageClient(
        deviceId: 1,
        capabilities: Capability.storageRange,
      );
      final table = await client.readFileTable();

      expect(table, isNotNull, reason: 'the resumed read arrived whole');
      expect(table, hasLength(32));
      expect(
        channel.offsets,
        [0, 202 * 64],
        reason:
            'the re-request carried the first missing byte (12928), not 0 - and that '
            'answer was the whole file, so no fallback re-read was owed',
      );
      expect(client.lastReadAttempts, 2);
      expect(client.lastReadError, isNull);
      expect(client.lastReadFailure, isNull);
    });

    test('the whole reply is the device\'s 32 files, LAY_1 included', () async {
      final channel = _ReplyChannel([_replay(whole)]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final client = StorageClient(deviceId: 1);
      final table = await client.readFileTable();
      expect(channel.asked, hasLength(1), reason: 'whole first time');
      expect(client.lastReadAttempts, 1);

      final names = [for (final r in table!) normalizeFileName(r.name)];
      expect(names, hasLength(32), reason: 'the files the device stores');
      expect(names, contains('.TABLE'));
      expect(names, contains('.SNREG'));
      // The two LED layouts - the "emote" files whose viewer is the editor the owner meant.
      expect(names, contains('LAY_1'));
      expect(names, contains('LAY_2'));
      final lay = table.firstWhere((r) => normalizeFileName(r.name) == 'LAY_1');
      expect(lay.size, 223);
      expect(lay.offset, 8192);
    });
  });

  group('a file read', () {
    test('a body that lost its tail is resumed, then healed', () async {
      final channel = _ReplyChannel([
        lay1Reply(loseTheLast: true),
        lay1Reply(),
      ]);
      installRequestChannel(channel);
      addTearDown(() => installRequestChannel(null));

      final client = StorageClient(
        deviceId: 1,
        capabilities: Capability.storageRange,
      );
      final read = await client.readFileWhole('LAY_1', size: 223);

      expect(
        read.bytes,
        isNotNull,
        reason: 'the hole is asked for by offset: 192 is the lost fragment\'s first byte',
      );
      expect(read.bytes, hasLength(223));
      expect(read.bytes, lay1Content());
      expect(
        channel.offsets,
        [0, 3 * 64],
        reason:
            'the tail is resumed at byte 192, and that answer covered the file',
      );
      expect(read.attempts, 2);
      expect(client.lastReadError, isNull);
    });
  });

  test(
    'the retry policy is bounded, stated, and only for a request that threw',
    () {
      expect(
        StorageClient.readAttempts,
        3,
        reason:
            'one attempt + two re-sends, for a request that never placed a reply '
            '(not for a reply that arrived short)',
      );
      expect(StorageClient.readRetryBackoff, hasLength(2));
      expect(
        StorageClient.readRetryBackoff.map((d) => d.inMilliseconds).toList(),
        [200, 600],
      );
    },
  );
}
