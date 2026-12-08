/// The storage reader resumes at the first missing byte (card t_118fc138).
///
/// The device half is firmware `b6560cf` (Docs/Services/Storage.md "File Ranges and Streams"):
/// Storage CID 5's range payload is `[Name 8][Offset u32][Length u32]` and its reply is a stream
/// of `[frag info 4][content]` with NO name, over a RANGE that KEEPS the file's own fragment
/// numbering (`fragInfo.current` = 40 of 73, `FLAG_START` on the first fragment served,
/// `FLAG_STOP` on the last). Fragment `i` always carries content bytes `[i*64, (i+1)*64)`. An
/// 8-byte name-only payload is the older whole-file read, and its reply echoes the name.
///
/// The range form is sent only to a device that states [Capability.storageRange] - a device that
/// does not is read whole from byte 0, because it would ignore the extra bytes.
///
/// This file is the app's half, measured on the host:
///
///   * a 4639 B body (73 fragments) with ONE fragment dropped is re-requested from the first
///     missing byte - the log line quotes 2560, not 0 - and the read is whole;
///   * ten repeats, ten whole reads, every one of them resumed from a non-zero offset;
///   * the failure KINDS stay apart: a queue timeout (never sent), a fragment hole (sent, lost),
///     a missing STOP frame, and an unplugged device (no link) are four different answers;
///   * an old firmware with no offset form costs ONE whole-file re-request, said out loud;
///   * the retry budget is per RANGE, and the read itself is bounded by [StorageClient.readMaxSends].
///
/// The device is modelled as frames fed through the app's own [FragmentReassembler], so the range
/// form of the reassembler (`startIndex`, `missing` counted from the range) is exercised here too,
/// not just the client's arithmetic.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/diagnostics.dart';
import 'package:tamuapp/core/fragment_reassembler.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/request_gate.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart' show Capability, uint32FromBytes;

import 'support/fake_channel.dart';

/// The card's body: 4639 bytes, 73 fragments of 64 content bytes (the last one 31).
const int _bodyLength = 4639;
const int _fragment = 64;
const int _fragments = 73;

List<int> _body() => [for (var i = 0; i < _bodyLength; i++) (i * 37 + 11) & 0xFF];

/// The fragments of [name]'s body that a read starting at content byte [offset] is served: the
/// device serves the fragment CONTAINING the byte and keeps the file's own numbering.
///
/// [echo] is the reply's form: the older whole-file reply prefixes every fragment with the 8-byte
/// name; the range form (Docs/Services/Storage.md) carries `[frag info][content]` and no name.
List<PacketFrame> _rangeFrames(
  String name,
  List<int> body, {
  int offset = 0,
  int? dropFragment,
  bool stopFrame = true,
  int? stopAfter,
  bool echo = true,
}) {
  final total = (body.length + _fragment - 1) ~/ _fragment;
  final first = offset ~/ _fragment;
  final echoBytes = StorageClient.padName(name);
  final frames = <PacketFrame>[];
  var served = 0;
  for (var i = first; i < total; i++) {
    if (stopAfter != null && served >= stopAfter) break;
    if (i == dropFragment) continue; // the link lost this one
    final at = i * _fragment;
    final end = math.min(at + _fragment, body.length);
    final last = i == total - 1;
    frames.add(
      PacketFrame(
        flags:
            flagType |
            flagFrag |
            flagSuccess |
            (served == 0 ? flagStart : 0) |
            (last && stopFrame ? flagStop : 0),
        priority: defaultPriority,
        idTarget: 0xFFFE,
        idSource: 1,
        srvTarget: 0x0305,
        srvSource: 0xF321,
        payload: Uint8List.fromList([
          ...writeFragInfo(i, total),
          if (echo) ...echoBytes,
          ...body.sublist(at, end),
        ]),
      ),
    );
    served++;
  }
  return frames;
}

bool _sameBytes(List<int>? a, List<int> b) {
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < b.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// What the app's link does with the device's frames: feed them to the reassembler, and close a
/// stream that stopped without its STOP frame the way the stall watchdog does.
PacketResponse _stream(List<PacketFrame> frames) {
  const txId = 0xF321;
  final reassembler = FragmentReassembler()..begin(txId, tolerant: true);
  FragmentEvent? last;
  for (final frame in frames) {
    last = reassembler.feed(txId, frame);
    if (last is FragmentAbort) {
      throw StateError('the reply was refused: ${last.reason}');
    }
  }
  if (last is FragmentComplete) return _response(last, stopped: last.stopped);
  final done = reassembler.finish(txId);
  return _response(done, stopped: false);
}

PacketResponse _response(FragmentComplete? done, {required bool stopped}) =>
    PacketResponse(
      payload: done?.payload ?? const <int>[],
      success: true,
      fail: false,
      chunks: done?.chunks ?? const [],
      missing: done?.missing ?? const [],
      stopped: stopped,
      total: done?.total ?? 0,
      startIndex: done?.startIndex ?? 0,
    );

/// The device's own CID-5 answer, as frames the link carries.
class _RangeDevice extends FakeTolerantChannel {
  _RangeDevice(
    this.body, {
    this.rangeForm = true,
    this.dropFragment,
    this.dropTimes = 1,
    this.noStop = false,
    this.stopMissingTimes,
    this.stopAfter,
    this.neverAnswers = false,
    this.queueTimeout = false,
    this.disconnectAfterSends,
  });

  final List<int> body;

  /// False: an old firmware (or a bus-only node) that ignores the 4 bytes after the name and
  /// streams the whole file from fragment 0.
  final bool rangeForm;

  /// The fragment one reply loses; [dropTimes] says how many replies lose it.
  int? dropFragment;

  /// How many replies lose [dropFragment] (1 = the link dropped it once).
  final int dropTimes;

  int _drops = 0;

  /// Every reply's stream ends without its STOP frame.
  final bool noStop;

  /// The first N replies end without their STOP frame; later ones carry it - a device that
  /// recovers on the next ask.
  final int? stopMissingTimes;

  /// A stream that stops after this many fragments, without its STOP frame.
  final int? stopAfter;

  /// The request is never sent: the device does not answer at all.
  final bool neverAnswers;

  /// The link never gives the read a slot.
  final bool queueTimeout;

  /// The link drops after this many answers: an unplugged device.
  final int? disconnectAfterSends;

  /// The content offset each request carried (0 for the name-only form).
  final List<int> offsets = [];

  /// The `Length` each range request carried; empty for a name-only request.
  final List<int> lengths = [];

  /// The whole payload of every request, so the wire shape itself can be asserted: the first
  /// read is 8 B (name alone) and every resume is 16 B ([Name][Offset][Length]).
  final List<List<int>> payloads = [];

  int _served = 0;

  @override
  bool get isConnected => disconnectAfterSends == null || _served < disconnectAfterSends!;

  @override
  Future<PacketResponse> answer(
    int targetId,
    ServiceType service,
    int functionCid, {
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (queueTimeout) {
      throw const RequestQueueTimeout(
        waited: Duration(seconds: 5),
        inFlight: 8,
        limit: 8,
      );
    }
    if (neverAnswers || !isConnected) {
      throw StateError('Not connected');
    }
    final name = StorageClient.unpadName(payload);
    payloads.add(payload);
    // The range form is 16 B: [Name 8][Offset u32][Length u32]. A name-only payload is the older
    // whole-file request (offset 0, length to the end).
    final offset = payload.length >= 16 ? uint32FromBytes(payload, 8) : 0;
    offsets.add(offset);
    if (payload.length >= 16) lengths.add(uint32FromBytes(payload, 12));
    final withoutStop =
        noStop || (stopMissingTimes != null && _served < stopMissingTimes!);
    _served++;
    final dropped = _drops < dropTimes ? dropFragment : null;
    if (dropped != null) _drops++;
    return _stream(
      _rangeFrames(
        name,
        body,
        offset: rangeForm ? offset : 0,
        dropFragment: dropped,
        stopFrame: !withoutStop,
        stopAfter: stopAfter,
        // The reply's shape follows the device's form: a device that only knows the 8-byte read
        // treats any request as that (it ignores the bytes after the name), and a device with the
        // range form answers a 16-byte request without the name (firmware `b6560cf`).
        echo: !rangeForm || payload.length < 16,
      ),
    );
  }
}

List<String> _logsSince(int index) =>
    [for (final e in AppDiagnostics.events.skip(index)) e.message];

/// The client a page builds. `StorageClient(deviceId:)` reads the target's capabilities from the
/// app's device database, which a host test does not fill - so the target states them here. Every
/// test that expects a resume states [Capability.storageRange]; the no-range-form tests do not.
StorageClient _client({bool rangeForm = true, int deviceId = 1}) => StorageClient(
  deviceId: deviceId,
  capabilities: rangeForm ? Capability.storageRange : 0,
);

void main() {
  final body = _body();
  final name = 'xmas';

  test('the 4639 B body with fragment 40 dropped is resumed at byte 2560', () async {
    final device = _RangeDevice(body, dropFragment: 40);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isTrue, reason: 'the hole was healed by the resume');
    expect(read.bytes, hasLength(_bodyLength));
    expect(read.bytes, body, reason: 'every byte of the body, in place');
    expect(
      device.offsets,
      [0, 40 * _fragment],
      reason:
          'the re-request carries the first missing byte (2560), not 0 - the whole '
          'point of the card',
    );
    expect(read.attempts, 2, reason: 'one send, one resume');
    expect(
      device.lengths,
      [_bodyLength - 40 * _fragment],
      reason: 'the resume names Length = the bytes still needed (2079), not the whole tail',
    );
    expect(
      device.payloads.map((p) => p.length).toList(),
      [8, 16],
      reason:
          'the first read stays the old 8-byte form; the resume is the 16-byte '
          '[name][offset][length] form',
    );

    final resumed = _logsSince(
      from,
    ).where((line) => line.contains('re-requesting from byte')).toList();
    expect(resumed, hasLength(1), reason: 'the resume is logged once');
    expect(
      resumed.single,
      contains('re-requesting from byte 2560, length 2079'),
      reason: 'the log line quotes the offset the re-request carried and its length',
    );
    expect(
      resumed.single,
      isNot(contains('from byte 0')),
      reason: 'a re-request that starts at 0 would be the defect this card removes',
    );
    // The exact line the card's handoff quotes.
    print('resume log: ${resumed.single}');
  });

  test('ten repeats, ten whole reads, every one resumed from a non-zero byte', () async {
    var healed = 0;
    final offsetsSeen = <int>[];
    for (var round = 0; round < 10; round++) {
      // A different fragment each round, so the offset is not a constant the test could fake.
      final lost = 5 + round * 7;
      final device = _RangeDevice(body, dropFragment: lost);
      installRequestChannel(device);
      final client = _client();
      final read = await client.readFileWhole('xmas$round', size: _bodyLength);
      if (read.ok && _sameBytes(read.bytes, body)) healed++;
      expect(
        device.offsets.last,
        lost * _fragment,
        reason: 'round $round resumed at the lost fragment\'s first byte',
      );
      offsetsSeen.add(device.offsets.last);
      installRequestChannel(null);
    }
    expect(healed, 10, reason: '10 repeats, 10/10 whole');
    expect(offsetsSeen, everyElement(greaterThan(0)));
    expect(offsetsSeen.toSet(), hasLength(10), reason: 'ten different resume points');
    print('ten repeats: $healed/10 whole; resume offsets $offsetsSeen');
  });

  test('a read with the device unplugged is its own kind, and is not retried', () async {
    final device = _RangeDevice(body, disconnectAfterSends: 0);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.noLink);
    expect(read.attempts, 0, reason: 'nothing was sent: there was no link');
    expect(device.offsets, isEmpty);
    expect(client.lastReadFailure, ReadFailure.noLink);
    expect(read.detail, contains('no link'));
  });

  test('a device unplugged mid-read is no link, not a silent device', () async {
    // The first answer is the body with fragment 40 missing; the link is gone before the resume.
    final device = _RangeDevice(
      body,
      dropFragment: 40,
      disconnectAfterSends: 1,
    );
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.noLink);
    expect(
      device.offsets,
      [0],
      reason:
          'the resume was attempted once and the link was already gone; an unplugged '
          'device is not asked three times',
    );
    expect(read.attempts, 2);
    expect(read.detail, contains('no link'));
    expect(read.detail, isNot(contains('did not answer')));
  });

  test('a queue timeout is never-sent, and ends the read at once', () async {
    final device = _RangeDevice(body, queueTimeout: true);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.queueTimeout);
    expect(read.attempts, 1, reason: 'one queue bound, not three');
    expect(client.trace.fault?.kind, RequestFaultKind.busy);
    expect(read.detail, contains('queue timeout'));
    expect(read.detail, contains('never sent'));
    expect(device.offsets, isEmpty, reason: 'not one frame went out');
  });

  test('a stream the watchdog cut mid-file is a hole, resumed at the first missing byte', () async {
    // The device answered 40 of 73 fragments and the stall watchdog closed the stream: no STOP
    // frame and 33 fragments never sent. What is in hand stays in hand, and the next ask starts
    // at fragment 40's first byte - not at zero.
    final device = _RangeDevice(body, stopAfter: 40);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isTrue);
    expect(read.bytes, body);
    expect(device.offsets, [0, 40 * _fragment]);
    expect(read.attempts, 2);
  });

  test('a device that never answers is its own kind, and the range bound holds', () async {
    // Nothing comes back at all - the send throws and no fragment lands. That is noReply, re-sent
    // up to [StorageClient.readAttempts] times for this range and then reported.
    final device = _RangeDevice(body, neverAnswers: true);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.noReply);
    expect(read.attempts, StorageClient.readAttempts);
    expect(device.offsets, isEmpty, reason: 'nothing was placed, so nothing to resume from');
    expect(read.detail, contains('did not answer'));
  });

  test('a missing STOP is answered by asking for the LAST fragment, not the file', () async {
    // Every fragment arrives; the STOP frame does not. The bytes are in hand, so the resume is
    // the file's last fragment (byte 4608) - not the whole 4639 B body again.
    final device = _RangeDevice(body, stopMissingTimes: 1);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isTrue);
    expect(read.bytes, body);
    expect(device.offsets, [0, (_fragments - 1) * _fragment]);
    expect(read.attempts, 2);
  });

  test('a device that never sends its STOP is a stopMissing kind, bounded', () async {
    final device = _RangeDevice(body, noStop: true);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.stopMissing);
    expect(
      device.offsets,
      [0, 4608, 4608, 4608],
      reason: 'the stopMissing range (the last fragment) gets its own budget',
    );
    expect(read.detail, contains('stop missing'));
    expect(read.detail, contains('without its STOP frame'));
  });

  test('a device that answers the range form from fragment 0 costs ONE whole-file re-request '
      'and says so', () async {
    // The capability claims the range form, but the answer to an offset request starts at
    // fragment 0: this firmware ignores the bytes after the name. The read gives it exactly one
    // whole-file re-request - and then reports, because such a device will not do better.
    final device = _RangeDevice(
      body,
      rangeForm: false,
      dropFragment: 40,
      dropTimes: 3,
    );
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.fragmentHole);
    expect(
      device.offsets,
      [0, 2560, 0],
      reason: 'resume at the hole, then exactly one whole-file re-request',
    );
    expect(
      device.lengths,
      [_bodyLength - 2560],
      reason: 'the resume named the bytes still needed (2079), not the whole tail',
    );
    expect(read.detail, contains('no offset form'));
    expect(read.detail, contains('fragment 40 of 73 never arrived'));
    final lines = _logsSince(from);
    expect(
      lines.any((line) => line.contains('re-requesting the whole file once')),
      isTrue,
      reason: 'the fallback is announced when it is taken',
    );
    expect(
      lines.any((line) => line.contains('the one whole-file re-request failed too')),
      isTrue,
      reason: 'and its failure is stated, not hidden',
    );
    // The exact lines the card's handoff quotes.
    print(
      'fallback log: ${lines.firstWhere((l) => l.contains('re-requesting the whole file once'))}',
    );
    print('fallback outcome: ${read.detail}');
  });

  test('a device with NO range form is read whole, and its one fallback is stated', () async {
    // The capability bit is absent, so the app never sends the 16-byte form to this device: every
    // request is the name-only whole-file read. A lost fragment therefore costs the file once, is
    // re-requested once whole, and the log says why the bytes could not be resumed.
    final device = _RangeDevice(
      body,
      rangeForm: false,
      dropFragment: 40,
      dropTimes: 3,
    );
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;

    final client = _client(rangeForm: false);
    final read = await client.readFileWhole(name, size: _bodyLength);
    // A second read on the same client: the absence is stated once per client, not per read.
    final again = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(
      again.ok,
      isTrue,
      reason: 'the fourth reply is whole, so the second read is healed by its own re-request',
    );
    expect(again.bytes, body);
    expect(
      device.offsets,
      [0, 0, 0, 0],
      reason: 'not one request carried an offset: the device does not state the form',
    );
    expect(device.lengths, isEmpty);
    expect(read.detail, contains('no offset form'));
    expect(read.detail, contains('fragment 40 of 73 never arrived'));
    final lines = _logsSince(from);
    expect(
      lines.where((line) => line.contains('does not state the storage range form')),
      hasLength(1),
      reason: 'said once per client, not once per read',
    );
    expect(
      lines.any((line) => line.contains('re-requesting the whole file once')),
      isTrue,
    );
    print(
      'no-range-form log: ${lines.firstWhere((l) => l.contains('does not state the storage range form'))}',
    );
  });

  test('a device with no range form whose second whole read arrives whole is healed', () async {
    final device = _RangeDevice(
      body,
      rangeForm: false,
      dropFragment: 40,
      dropTimes: 1,
    );
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client(rangeForm: false);
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isTrue);
    expect(read.bytes, body);
    expect(
      device.offsets,
      [0, 0],
      reason: 'the hole is healed by the one whole-file re-request, not by an offset',
    );
    expect(read.attempts, 2);
  });

  test('the retry budget is per RANGE: a hole that keeps coming back is bounded', () async {
    final device = _RangeDevice(body, dropFragment: 40, dropTimes: 100);
    installRequestChannel(device);
    addTearDown(() => installRequestChannel(null));

    final client = _client();
    final read = await client.readFileWhole(name, size: _bodyLength);

    expect(read.ok, isFalse);
    expect(read.failure, ReadFailure.fragmentHole);
    expect(
      device.offsets,
      [0, 2560, 2560, 2560],
      reason:
          'the whole-file range gets one send; the range at 2560 that keeps dropping the '
          'same fragment gets [readAttempts] = 3 and no more',
    );
    expect(device.offsets.length, lessThanOrEqualTo(StorageClient.readMaxSends));
    expect(read.detail, contains('fragment 40 never arrived'));
  });

  test('the range policy is stated in constants a reviewer can read', () {
    expect(StorageClient.readAttempts, 3);
    expect(StorageClient.readMaxSends, 12);
    expect(
      StorageClient.readRetryBackoff.map((d) => d.inMilliseconds).toList(),
      [200, 600],
    );
    expect(ReadFailure.values.map((f) => f.label), [
      'queue timeout',
      'fragment hole',
      'stop missing',
      'no link',
      'no reply',
      'short body',
      'refused',
    ]);
  });
}
