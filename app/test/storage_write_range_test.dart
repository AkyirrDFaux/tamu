/// The bounded WRITE of the storage range form (card t_9443bce6).
///
/// The device half is firmware `b6560cf` (Docs/Services/Storage.md "File Ranges and Streams"):
/// CID 6 takes an OPEN packet - `[Name 8][Offset u32][Length u32]`, FLAG_START, NO fragment
/// information - and then fragments that carry `[frag info 4][content]` and NO name: the stream
/// is the open's TRID and its cursor is the open's Offset. Every fragment after the first must be
/// the next sequence, any fragment past the declared Length is REFUSED (not clipped), and a
/// re-sent sequence is acknowledged again without being written twice.
///
/// [rangeForm] on the device model below is that device. It also models the two shapes' gate from
/// `Storage.h` case 6: a packet with FLAG_START and FLAG_FRAG at once is refused rather than
/// guessed at - which is why the app's fragment packets must not carry FLAG_START (the whole-file
/// writer went out with it before this card, and the device refused every fragment).
///
/// A device that does not STATE [Capability.storageRange] has no open packet at all: a bounded
/// write must be refused on this side and nothing sent, because its only stream opens at byte 0
/// and runs to the file's own end.
library;

import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/diagnostics.dart';
import 'package:tamuapp/core/fragment_reassembler.dart' show FragmentChunk;
import 'package:tamuapp/core/protocol.dart' show ServiceType;
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart' show Capability, uint32FromBytes;

import 'support/fake_channel.dart';
import 'support/fake_bus.dart';

int _u32(List<int> bytes, int at) => uint32FromBytes(bytes, at);

/// A node's storage service over the range form: an opened write stream, and reads of the files
/// whose bytes it holds.
class _RangeNode extends FakeTolerantChannel {
  _RangeNode(Map<String, List<int>> files)
    : files = {
        for (final entry in files.entries) entry.key: List<int>.of(entry.value),
      };

  /// The node's files, name -> its bytes.
  final Map<String, List<int>> files;

  /// Every CID-6 packet in the order it arrived, with the two flags that decide its shape.
  final List<({bool fragment, bool startFrame, List<int> payload})> packets = [];

  /// The fragment index whose reply is lost once (the packet IS delivered, its ack is not).
  int? loseAckFor;

  /// The fragment index the node refuses.
  int? refuseFragment;

  /// The fragment index that is answered with FLAG_FAIL on its first packet only.
  int? refuseOnce;

  bool _lost = false;
  bool _refused = false;

  String? _openName;
  int _cursor = 0;
  int _end = 0;
  int? _seq;

  bool get streamOpen => _openName != null;

  @override
  Future<PacketResponse> requestWithFlags(
    int targetId,
    ServiceType service,
    int functionCid, {
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 2),
    bool requestFrag = false,
    bool startFrame = true,
    int? transactionId,
  }) {
    if (functionCid == 6) {
      packets.add((
        fragment: requestFrag,
        startFrame: startFrame,
        payload: payload,
      ));
    }
    return answer(
      targetId,
      service,
      functionCid,
      payload: payload,
      timeout: timeout,
    );
  }

  @override
  Future<PacketResponse> answer(
    int targetId,
    ServiceType service,
    int functionCid, {
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (service != ServiceType.storage) return busRefused;
    if (functionCid == 5) return _read(payload);
    if (functionCid != 6) return busRefused;
    final packet = packets.last;
    // Storage.h case 6: FLAG_START is the open ONLY without fragment information, and a fragment
    // is FLAG_FRAG without FLAG_START. A packet that is both is refused, not interpreted.
    if (packet.startFrame && packet.fragment) return busRefused;
    if (!packet.fragment) return _open(payload);
    return _fragment(payload);
  }

  PacketResponse _open(List<int> payload) {
    if (payload.length < 16) return busRefused;
    if (streamOpen) return busRefused; // an unfinished stream refuses the next open
    final name = StorageClient.unpadName(payload);
    final file = files[name];
    if (file == null) return busRefused;
    final start = _u32(payload, 8);
    final length = _u32(payload, 12);
    if (start > file.length) return busRefused;
    final end = length == 0 || length > file.length - start
        ? file.length
        : start + length;
    _openName = name;
    _cursor = start;
    _end = end;
    _seq = null;
    return busAccepted;
  }

  PacketResponse _fragment(List<int> payload) {
    if (payload.length < 4 || !streamOpen) return busRefused;
    final index = payload[0] | (payload[1] << 8);
    final content = payload.sublist(4);
    if (refuseFragment == index) return busRefused;
    if (refuseOnce == index && !_refused) {
      _refused = true;
      return busRefused;
    }
    if (content.length > StorageClient.fragmentContentMax) return busRefused;
    // A re-sent sequence is a lost acknowledgement: answer the same sequence, write nothing.
    if (_seq != null && index == _seq) return _ack(index);
    if (_seq != null && index != ((_seq! + 1) & 0xFFFF)) return busRefused;
    // Content past the open's declared end is refused, not clipped (Storage.h).
    if (content.length > (_cursor < _end ? _end - _cursor : 0)) return busRefused;
    files[_openName!]!.setAll(_cursor, content);
    _cursor += content.length;
    _seq = index;
    if (_cursor >= _end) _openName = null; // the declared range is complete
    if (loseAckFor == index && !_lost) {
      _lost = true;
      throw StateError('the acknowledgement was lost');
    }
    return _ack(index);
  }

  PacketResponse _ack(int index) => PacketResponse(
    payload: [index & 0xFF, (index >> 8) & 0xFF],
    success: true,
    fail: false,
  );

  /// CID 5: the whole-file form (name only, with the name echoed in every fragment) or the range
  /// form (16 B, no echo), numbered by the FILE's own fragments.
  PacketResponse _read(List<int> payload) {
    final name = StorageClient.unpadName(payload);
    final file = files[name];
    if (file == null) return busRefused;
    final range = payload.length >= 16;
    final offset = range ? _u32(payload, 8) : 0;
    final length = range ? _u32(payload, 12) : 0;
    if (offset >= file.length) return busRefused;
    final end = !range || length == 0
        ? file.length
        : math.min(file.length, offset + length);
    final total = (file.length + StorageClient.fragmentContentMax - 1) ~/
        StorageClient.fragmentContentMax;
    final first = offset ~/ StorageClient.fragmentContentMax;
    final chunks = <FragmentChunk>[];
    final body = <int>[];
    for (var i = first; i * StorageClient.fragmentContentMax < end; i++) {
      final at = i * StorageClient.fragmentContentMax;
      final stop = math.min(at + StorageClient.fragmentContentMax, end);
      chunks.add(
        FragmentChunk(i, [
          if (!range) ...StorageClient.padName(name),
          ...file.sublist(at, stop),
        ]),
      );
      body.addAll(chunks.last.body);
    }
    return PacketResponse(
      payload: body,
      success: true,
      fail: false,
      chunks: chunks,
      stopped: true,
      total: total,
      startIndex: first,
    );
  }
}

List<String> _logsSince(int index) =>
    [for (final e in AppDiagnostics.events.skip(index)) e.message];

/// The bytes a device holds at [from, to).
List<int> _slice(List<int> bytes, int from, int to) => bytes.sublist(from, to);

void main() {
  const fileLength = 512;
  // Flash only programs 1s to 0s, so a bounded write is sound in place only when the new bytes
  // CLEAR bits: the file starts erased (0xFF) and the range writes real values.
  final original = List<int>.filled(fileLength, 0xFF);
  final written = [for (var i = 0; i < 100; i++) (i * 3 + 7) & 0xFF];

  test('a bounded 100-byte write at byte 128 touches no byte outside it', () async {
    final node = _RangeNode({'CFG_001': original});
    installRequestChannel(node);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;
    final client = StorageClient(
      deviceId: 1,
      capabilities: Capability.storageRange,
    );

    final result = await client.writeFileRange('CFG_001', 128, written);

    expect(result.ok, isTrue, reason: '$result');
    expect(result.length, 100);
    expect(result.fragments, 2, reason: '100 B is 64 + 36, two fragments');
    expect(result.sends, 3, reason: 'the open, then two fragments');

    // The open names the range and nothing else: FLAG_START, no fragment information.
    final open = node.packets.first;
    expect(open.startFrame, isTrue);
    expect(open.fragment, isFalse);
    expect(open.payload, hasLength(16));
    expect(_u32(open.payload, 8), 128, reason: 'the open names the offset');
    expect(_u32(open.payload, 12), 100, reason: 'the open names the length');

    // Every fragment is FLAG_FRAG and NOT FLAG_START, carries no name, and the two carry exactly
    // the declared range - so no packet this write sent could reach a byte outside it.
    final fragments = node.packets.skip(1).toList();
    expect(fragments, hasLength(2));
    var content = 0;
    for (final fragment in fragments) {
      expect(fragment.fragment, isTrue);
      expect(fragment.startFrame, isFalse, reason: 'both flags is two shapes at once');
      expect(fragment.payload.length - 4, lessThanOrEqualTo(64));
      expect(
        fragment.payload.sublist(4).length,
        lessThanOrEqualTo(StorageClient.fragmentContentMax),
      );
      content += fragment.payload.length - 4;
    }
    expect(content, 100, reason: 'the range, and not one byte more');

    // The read-back: the written range is the new bytes, and both sides of it are untouched.
    final read = await client.readFileWhole('CFG_001', size: fileLength);
    expect(read.ok, isTrue, reason: read.detail);
    expect(read.bytes, hasLength(fileLength), reason: 'the write changed no length');
    expect(
      _slice(read.bytes!, 0, 128),
      _slice(original, 0, 128),
      reason: 'every byte BEFORE the range is unchanged',
    );
    expect(_slice(read.bytes!, 128, 228), written, reason: 'the range landed');
    expect(
      _slice(read.bytes!, 228, fileLength),
      _slice(original, 228, fileLength),
      reason: 'every byte AFTER the range is unchanged',
    );
    print(
      'read-back: $fileLength B file, length unchanged; bytes 0..128 and 228..$fileLength '
      'byte-identical to the file before the write; bytes 128..228 are the 100 B written',
    );

    final log = _logsSince(from);
    expect(
      log.any((line) => line.contains('opened byte 128 length 100')),
      isTrue,
    );
    // The exact lines the card's handoff quotes.
    print('write log: ${log.firstWhere((l) => l.contains('opened byte 128'))}');
    print(
      'write log: ${log.firstWhere((l) => l.contains('range byte 128..228'))}',
    );
  });

  test('a fragment whose acknowledgement is lost is re-sent, and the range lands', () async {
    // The FIRST of the two fragments: a lost ack on the last one would leave no fragment after it
    // to prove the stream continued, and the device closes an opened stream at its declared end.
    final node = _RangeNode({'CFG_001': original})..loseAckFor = 2;
    installRequestChannel(node);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;
    final client = StorageClient(
      deviceId: 1,
      capabilities: Capability.storageRange,
    );

    final result = await client.writeFileRange('CFG_001', 128, written);

    expect(result.ok, isTrue, reason: '$result');
    expect(result.sends, 4, reason: 'open, fragment 2, fragment 2 again, fragment 3');
    expect(
      node.packets.where((p) => p.fragment).map((p) => p.payload[0]).toList(),
      [2, 2, 3],
      reason: 'the SAME fragment is sent twice, never the next one early',
    );
    final log = _logsSince(from);
    expect(
      log.any((line) => line.contains('re-sending fragment 2 at byte 128')),
      isTrue,
      reason: 'the re-send names the fragment and the byte it belongs at',
    );
    final read = await client.readFileWhole('CFG_001', size: fileLength);
    expect(read.ok, isTrue);
    expect(_slice(read.bytes!, 128, 228), written);
    expect(_slice(read.bytes!, 228, fileLength), _slice(original, 228, fileLength));
    print('retry log: ${log.firstWhere((l) => l.contains('re-sending fragment 2'))}');
  });

  test('a fragment the device refuses names the byte it failed at, and the rest is drained '
      'inside the range', () async {
    final node = _RangeNode({'CFG_001': original})..refuseFragment = 3;
    installRequestChannel(node);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;
    final client = StorageClient(
      deviceId: 1,
      capabilities: Capability.storageRange,
    );

    final result = await client.writeFileRange('CFG_001', 128, written);

    expect(result.ok, isFalse);
    expect(result.failure, WriteFailure.partial);
    expect(result.detail, contains('fragment 3 of 3 at byte 192'));
    expect(result.detail, contains('refused'));
    expect(result.detail, contains('64 byte(s) of the range were written before it'));
    expect(
      result.detail,
      contains('stopped at the refused of the next one'),
      reason: 'the drain says WHY it did not finish the range',
    );
    // The bound still holds: the first fragment landed, the second did not, and nothing outside
    // the range was written by either.
    final bytes = node.files['CFG_001']!;
    expect(_slice(bytes, 128, 192), written.sublist(0, 64));
    expect(_slice(bytes, 192, 228), _slice(original, 192, 228));
    expect(_slice(bytes, 0, 128), _slice(original, 0, 128));
    expect(_slice(bytes, 228, fileLength), _slice(original, 228, fileLength));
    print('partial detail: ${result.detail}');
    print(
      'partial log: ${_logsSince(from).firstWhere((l) => l.contains('drained '))}',
    );
  });

  test('a device that states no range form is refused, and nothing is sent', () async {
    final node = _RangeNode({'CFG_001': original});
    installRequestChannel(node);
    addTearDown(() => installRequestChannel(null));
    final from = AppDiagnostics.events.length;
    final client = StorageClient(deviceId: 1, capabilities: 0);

    final result = await client.writeFileRange('CFG_001', 128, written);

    expect(result.ok, isFalse);
    expect(result.failure, WriteFailure.noRangeForm);
    expect(result.detail, contains('does not state the storage range form'));
    expect(node.packets, isEmpty, reason: 'no open packet can be sent there');
    final log = _logsSince(from);
    expect(log, hasLength(1), reason: 'the absence is said once, not once per packet');
    print('no-range-form write: ${log.single}');
  });

  test('an offset past the end of the file is the device\'s refusal, not a silent skip', () async {
    final node = _RangeNode({'CFG_001': original});
    installRequestChannel(node);
    addTearDown(() => installRequestChannel(null));
    final client = StorageClient(
      deviceId: 1,
      capabilities: Capability.storageRange,
    );

    final result = await client.writeFileRange('CFG_001', 600, written);

    expect(result.ok, isFalse);
    expect(result.failure, WriteFailure.refused);
    expect(result.sends, 1, reason: 'the open was sent and refused; no fragment followed');
    expect(node.packets, hasLength(1));
    expect(node.files['CFG_001'], original, reason: 'not one byte changed');
  });

  test('an empty range is not sent: Length 0 means "to the end of the file"', () async {
    final node = _RangeNode({'CFG_001': original});
    installRequestChannel(node);
    addTearDown(() => installRequestChannel(null));
    final client = StorageClient(
      deviceId: 1,
      capabilities: Capability.storageRange,
    );

    final result = await client.writeFileRange('CFG_001', 128, const []);

    expect(result.ok, isFalse);
    expect(result.failure, WriteFailure.refused);
    expect(result.detail, contains('Length 0'));
    expect(node.packets, isEmpty);
  });
}
