import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/render_client.dart';
import 'package:tamuapp/core/render_file.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/types.dart';

import 'support/render_device.dart';

/// A buffer of [count] `Nop` instructions - 4 bytes each, handles 16, 32, 48 ... - which is a
/// stack the renderer's own walk decodes and whose length is exactly `4 * count`.
List<int> nops(int count) => [
  for (var i = 0; i < count; i++) ...[0x00, 0x00, (16 * (i + 1)) & 0xFF, 0x00],
];

String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

void main() {
  late RenderDevice device;
  late RenderClient client;

  setUp(() {
    device = RenderDevice();
    installRequestChannel(device);
    client = RenderClient(
      deviceId: 1,
      capabilities: Capability.render,
    );
  });

  tearDown(() => installRequestChannel(null));

  /// The read requests the device was sent, as `(offset, length)`.
  List<(int, int)> readRanges() => [
    for (final r in device.renderRequests)
      if (r.cid == RenderCid.read) (r.payload[1] | (r.payload[2] << 8), r.payload[3] | (r.payload[4] << 8)),
  ];

  test('the request bytes and the reply of List, then of one Read', () async {
    final buffer = nops(3); // 12 bytes
    device.storeBuffer(0, buffer);

    final listed = await client.list();
    expect(listed.carriedOut, isTrue);
    expect(listed.buffers, [
      isA<RenderBufferInfo>()
          .having((b) => b.index, 'index', 0)
          .having((b) => b.length, 'length', 12)
          .having((b) => b.instructions, 'instructions', 3),
    ]);
    final listRequest = device.renderRequests.last;
    final listReply = listed.payload;
    // The card's evidence line: what went out and what came back, byte for byte.
    print(
      'List   request: srv=0x${ServiceType.render.value.toRadixString(16)} '
      'cid=${listRequest.cid} payload=[${hex(listRequest.payload)}]',
    );
    print('List   reply  : [${hex(listReply)}] (index 0, length 12, 3 '
        'instructions)');

    final read = await client.read(0, offset: 4, length: 4);
    expect(read.carriedOut, isTrue);
    expect(read.payload, buffer.sublist(4, 8));
    final readRequest = device.renderRequests.last;
    print(
      'Read   request: cid=${readRequest.cid} payload=[${hex(readRequest.payload)}]',
    );
    print('Read   reply  : [${hex(read.payload)}]');
    expect(readRequest.payload, [0, 4, 0, 4, 0]);
  });

  test(
    'a buffer is fetched in as many requests as its length needs, and a short '
    'answer resumes',
    () async {
      final buffer = nops(75); // 300 bytes: 116 + 116 + 68
      expect(buffer.length, 300);
      device.storeBuffer(0, buffer);

      final whole = await client.readWhole(0, length: buffer.length);
      expect(whole.ok, isTrue);
      expect(whole.bytes, buffer);
      expect(whole.requests, 3);
      expect(readRanges(), [(0, 116), (116, 116), (232, 68)]);

      // A device whose first answer is SHORT of what it was asked: the client resumes at the
      // first byte it does not hold instead of calling 100 of 300 bytes a buffer.
      device.renderRequests.clear();
      device.shortAnswers = 1;
      device.shortBy = 16;
      final resumed = await client.readWhole(0, length: buffer.length);
      expect(resumed.ok, isTrue);
      expect(resumed.bytes, buffer);
      expect(resumed.requests, 3);
      expect(readRanges(), [(0, 116), (100, 116), (216, 84)]);
      expect(device.renderRequests.length, 3);

      // A buffer whose length it was not told: one List answers it, so the read still asks for
      // exactly the bytes the buffer holds.
      device.renderRequests.clear();
      device.shortAnswers = 0;
      final learned = await client.readWhole(0);
      expect(learned.ok, isTrue);
      expect(learned.bytes, buffer);
      expect(device.renderRequests.first.cid, RenderCid.list);
      expect(learned.requests, 3);
    },
  );

  test('a write carries one range by fragments, and every packet states it', () async {
    device.storeBuffer(0, nops(80)); // 320 bytes, its length never shrinks
    // A whole number of operand words, as the store insists: 248 bytes.
    final content = [
      for (var i = 0; i < 248; i++) i & 0xFF,
    ];
    final written = await client.write(0, offset: 4, bytes: content);
    expect(written.carriedOut, isTrue);
    final writes = [
      for (final r in device.renderRequests)
        if (r.cid == RenderCid.write) r.payload,
    ];
    // 110 bytes of content per packet: 110 + 110 + 28.
    expect(writes.map((p) => p.length - renderWriteHeader), [110, 110, 28]);
    expect(writes.map((p) => p[5]), [0, 1, 2]);
    for (final p in writes) {
      expect(p[0], 0); // the buffer index
      expect(p[1] | (p[2] << 8), 4); // the offset
      expect(p[3] | (p[4] << 8), 248); // the range's length, in every packet
    }
    // Applied as ONE operation: the range holds the bytes, the rest is what it was.
    expect(device.buffers[0]!.sublist(4, 4 + 248), content);
    expect(device.buffers[0]!.length, 320);
  });

  test(
    'a refusal from the device is shown as the device\'s words, with its handle '
    'and offset',
    () async {
      // A Nop (handle 16) and a Rect (handle 32, five operand words = 24 bytes) - the mask's own
      // instruction, so a word offset inside it has an operand count and a handle to name.
      // `Rect`: opcode 0x11, five operand words (mode, edge, w, h and one spare), handle 32.
      final rect = [
        0x11,
        0x05,
        0x20,
        0x00,
        for (var word = 0; word < 5; word++) ...[word, 0, 0, 0],
      ];
      expect(rect.length, 4 + 5 * 4);
      device.storeBuffer(0, [
        ...nops(1),
        ...rect,
      ]);

      final pulled = await client.pull(0, 999);
      expect(pulled.refused, isTrue);
      expect(pulled.carriedOut, isFalse);
      expect(pulled.refusal!.name, 'HandleUnknown');
      expect(
        pulled.refusal!.text,
        'refused: handle 999 does not exist in buffer 0',
      );
      // The app's own reason is never mixed into the device's words.
      expect(pulled.fault, isNull);

      // Offset 8 is inside that instruction (offset 4 .. 28) and 8 + 24 leaves it: the store
      // names the instruction and its operand words.
      final crossed = await client.write(
        0,
        offset: 8,
        bytes: List<int>.filled(24, 0),
      );
      expect(crossed.refused, isTrue);
      expect(crossed.refusal!.name, 'OffsetPastOperands');
      expect(
        crossed.refusal!.text,
        'refused: a word offset past an instruction\'s operands (offset 8, '
        'instruction 32 has 5 operand words)',
      );
      expect(crossed.refusal!.handle, 32);
      expect(crossed.refusal!.offset, 8);

      // A write that starts past the end of the buffer names the buffer's length.
      final gap = await client.write(0, offset: 100, bytes: [1, 2, 3, 4]);
      expect(gap.refusal!.name, 'GapWrite');
      expect(
        gap.refusal!.text,
        'refused: a write starts past the end of the buffer (offset 100, the '
        'buffer is 28 bytes)',
      );

      // A refusal whose own words did not arrive is NOT invented: the answer is named as an
      // answer without a refusal in it.
      installRequestChannel(_BareFail());
      final bare = await RenderClient(
        deviceId: 1,
        capabilities: Capability.render,
      ).list();
      expect(bare.refused, isFalse);
      expect(bare.carriedOut, isFalse);
      expect(bare.fault, contains('the refusal\'s own words did not arrive'));
    },
  );

  test('push answers the handle the device allocated', () async {
    device.storeBuffer(0, nops(2)); // handles 16 and 32
    final pushed = await client.push(
      0,
      behind: 16,
      instruction: [0x00, 0x00, 0x00, 0x00], // a Nop; the store assigns the handle
    );
    expect(pushed.carriedOut, isTrue);
    expect(pushed.newHandle, 48);
    expect(device.pushes.single.behind, 16);
    // The instruction landed BEHIND handle 16, in handle order.
    expect(
      renderSpans(device.buffers[0]!).map((s) => s.handle),
      [16, 48, 32],
    );
  });

  test('an instruction wider than one packet is refused before it is sent', () async {
    device.storeBuffer(0, nops(2));
    final tooWide = List<int>.filled(renderPushContentMax + 4, 0);
    final pushed = await client.push(0, instruction: tooWide);
    expect(pushed.carriedOut, isFalse);
    expect(
      pushed.fault,
      'refused: the instruction does not fit one packet (117 bytes, one packet '
      'carries 113)',
    );
    expect(device.renderRequests, isEmpty); // nothing was sent for it
  });

  test('save writes .RD_XX and load puts it back', () async {
    final buffer = nops(4);
    device.storeBuffer(1, buffer);
    final saved = await client.save(1);
    expect(saved.carriedOut, isTrue);
    expect(device.savedFile(1), encodeRenderFile(buffer));

    device.storeBuffer(1, nops(1)); // the stack it had, changed
    final loaded = await client.load(1);
    expect(loaded.carriedOut, isTrue);
    expect(device.buffers[1], buffer);
  });

  test('a device that does not state the render service is never asked', () async {
    final absent = RenderClient(
      deviceId: 1,
      capabilities: Capability.core,
    );
    installRequestChannel(device);
    final listed = await absent.list();
    expect(listed.answered, isFalse);
    expect(listed.refused, isFalse);
    expect(listed.fault, renderServiceAbsenceText);
    expect(absent.absence, renderServiceAbsenceText);
    expect(renderServiceAbsence(Capability.render), isNull);
    expect(device.renderRequests, isEmpty);
  });
}

/// A device that answers every render request with `FLAG_FAIL` and no payload at all.
class _BareFail extends RenderDevice {
  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async => const PacketResponse(payload: [], success: false, fail: true);
}
