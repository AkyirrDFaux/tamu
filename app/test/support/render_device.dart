/// The device the render suites talk to, modelled on firmware `Core/Services/Render.h` and
/// `Render/RenderStore.h`.
///
/// A fake that answered "success" to every render request would prove nothing: the client's whole
/// job is the request layouts (a read's `[index][offset][length]`, a write's
/// `[index][offset][length][fragment][content]`), the reply's own shapes (a list's 5-byte rows, a
/// push's handle) and the refusal's 5 bytes under `FLAG_FAIL`. So this models the store: four
/// buffers, the length that ends a buffer, a create/delete pair, a save/load through `.RD_XX`, and
/// the refusals the store states - by reason, with the `arg` and `handle` the firmware puts on the
/// wire.
library;

import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/render_client.dart';
import 'package:tamuapp/core/render_file.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/types.dart';

import 'fake_bus.dart';

/// A render service's refusals, spelled the way the service sends them: `[reason][arg u16]
/// [handle u16]` under `FLAG_FAIL`.
PacketResponse renderRefused(int reason, {int arg = 0, int handle = 0}) =>
    PacketResponse(
      payload: [
        reason,
        arg & 0xFF,
        (arg >> 8) & 0xFF,
        handle & 0xFF,
        (handle >> 8) & 0xFF,
      ],
      success: false,
      fail: true,
    );

/// The instruction spans of [buffer]: `(handle, offset, length)` per live instruction, decoded
/// with the renderer's own walk - a 4-byte header whose second byte is the operand-word count.
List<({int handle, int offset, int length})> renderSpans(List<int> buffer) {
  final out = <({int handle, int offset, int length})>[];
  var at = 0;
  while (at + 4 <= buffer.length) {
    final words = buffer[at + 1];
    final length = 4 + 4 * words;
    if (at + length > buffer.length) break;
    out.add((
      handle: buffer[at + 2] | (buffer[at + 3] << 8),
      offset: at,
      length: length,
    ));
    at += length;
  }
  return out;
}

/// The render half of a device: buffers, their files, and the nine operations.
///
/// Mix it into a [FakeBus] (or into one of the fuller device models) and answer
/// [ServiceType.render] with [renderReply].
mixin RenderServiceModel on FakeBus {
  /// The buffers the device holds: index -> bytes in handle order.
  final Map<int, List<int>> buffers = {};

  /// The `.RD_XX` files its storage holds: name -> `length u16 | buffer`.
  final Map<String, List<int>> renderFiles = {};

  /// Every render request, in order: `(cid, payload)`.
  final List<({int cid, List<int> payload})> renderRequests = [];

  /// How many of the NEXT reads answer fewer bytes than they were asked for, and by how many.
  /// A device whose answer is short (a truncated reply) is the case the client must resume from
  /// instead of calling the buffer whole.
  int shortAnswers = 0;
  int shortBy = 16;

  /// How many of the next reads answer nothing at all, as a lost request does.
  int silentReads = 0;

  /// The pushes the device answered, in order: `(index, behind, instruction, handle)`.
  final List<({int index, int behind, List<int> instruction, int handle})> pushes =
      [];

  /// Puts [bytes] in buffer [index] as an already-stored stack.
  void storeBuffer(int index, List<int> bytes) => buffers[index] = [...bytes];

  /// The `.RD_XX` file a save wrote for [index], or null.
  List<int>? savedFile(int index) => renderFiles[renderFileName(index)];

  Future<PacketResponse> renderReply(int cid, List<int> payload) async {
    renderRequests.add((cid: cid, payload: [...payload]));
    switch (cid) {
      case RenderCid.list:
        final out = <int>[];
        for (final index in buffers.keys.toList()..sort()) {
          final bytes = buffers[index]!;
          final count = renderSpans(bytes).length;
          out
            ..add(index)
            ..add(bytes.length & 0xFF)
            ..add((bytes.length >> 8) & 0xFF)
            ..add(count & 0xFF)
            ..add((count >> 8) & 0xFF);
        }
        return PacketResponse(payload: out, success: true, fail: false);
      case RenderCid.read:
        if (payload.length < renderReadRequest) {
          return renderRefused(
            RenderReason.requestShort,
            arg: renderReadRequest,
          );
        }
        final index = payload[0];
        final offset = payload[1] | (payload[2] << 8);
        final length = payload[3] | (payload[4] << 8);
        if (length > renderReadReplyMax) {
          return renderRefused(
            RenderReason.readTooLong,
            arg: renderReadReplyMax,
          );
        }
        final buffer = buffers[index];
        if (buffer == null) return renderRefused(RenderReason.indexUnknown);
        if (offset + length > buffer.length) {
          return renderRefused(
            RenderReason.pastBuffer,
            arg: buffer.length,
          );
        }
        if (silentReads > 0) {
          silentReads--;
          throw StateError('no reply');
        }
        var content = buffer.sublist(offset, offset + length);
        if (shortAnswers > 0 && length > shortBy) {
          shortAnswers--;
          content = content.sublist(0, length - shortBy);
        }
        return PacketResponse(payload: content, success: true, fail: false);
      case RenderCid.write:
        if (payload.length < renderWriteHeader) {
          return renderRefused(
            RenderReason.requestShort,
            arg: renderWriteHeader,
          );
        }
        final index = payload[0];
        final offset = payload[1] | (payload[2] << 8);
        final length = payload[3] | (payload[4] << 8);
        final buffer = buffers[index];
        if (buffer == null) return renderRefused(RenderReason.indexUnknown);
        // The store's own checks, in its own order (RenderStore.h `BeginWrite`).
        if (offset % 4 != 0 || length % 4 != 0) {
          return renderRefused(RenderReason.notWordAligned);
        }
        if (offset + length > renderMaxBytes) {
          return renderRefused(RenderReason.pastBuffer, arg: renderMaxBytes);
        }
        if (offset > buffer.length) {
          return renderRefused(RenderReason.gapWrite, arg: buffer.length);
        }
        for (final span in renderSpans(buffer)) {
          final end = span.offset + span.length;
          if (offset > span.offset && offset < end && offset + length > end) {
            return renderRefused(
              RenderReason.offsetPastOperands,
              arg: buffer[span.offset + 1],
              handle: span.handle,
            );
          }
        }
        final staged = _staging[index];
        final range = (offset: offset, length: length);
        if (staged == null) {
          _staging[index] = (range: range, content: <int>[]);
        } else if (staged.range != range) {
          return renderRefused(RenderReason.writeMismatch);
        }
        final running = _staging[index]!;
        running.content.addAll(payload.sublist(renderWriteHeader));
        if (running.content.length < length) {
          return PacketResponse(payload: const [], success: true, fail: false);
        }
        // Applied as ONE operation: the whole range, and the buffer's length never shrinks.
        final wanted = offset + length;
        final newLength = wanted > buffer.length ? wanted : buffer.length;
        final merged = List<int>.filled(newLength, 0);
        final head = buffer.length < merged.length ? buffer.length : merged.length;
        merged.setRange(0, head, buffer);
        merged.setRange(offset, offset + length, running.content);
        buffers[index] = merged;
        _staging.remove(index);
        return PacketResponse(payload: const [], success: true, fail: false);
      case RenderCid.push:
        final index = payload[0];
        final behind = payload[1] | (payload[2] << 8);
        final instruction = payload.sublist(renderPushHeader);
        final buffer = buffers[index];
        if (buffer == null) return renderRefused(RenderReason.indexUnknown);
        if (instruction.length < renderInstructionMin ||
            instruction.length % 4 != 0) {
          return renderRefused(
            RenderReason.instructionShape,
            arg: instruction.length,
          );
        }
        final spans = renderSpans(buffer);
        var at = 0;
        if (behind != 0) {
          final span = spans.where((s) => s.handle == behind).firstOrNull;
          if (span == null) {
            return renderRefused(RenderReason.handleUnknown, handle: behind);
          }
          at = span.offset + span.length;
        }
        final handle = spans.isEmpty
            ? renderHandleStep
            : (spans.map((s) => s.handle).reduce((a, b) => a > b ? a : b) +
                  renderHandleStep);
        final inserted = [...instruction];
        inserted[2] = handle & 0xFF;
        inserted[3] = (handle >> 8) & 0xFF;
        buffers[index] = [
          ...buffer.sublist(0, at),
          ...inserted,
          ...buffer.sublist(at),
        ];
        pushes.add((
          index: index,
          behind: behind,
          instruction: instruction,
          handle: handle,
        ));
        return PacketResponse(
          payload: [handle & 0xFF, (handle >> 8) & 0xFF],
          success: true,
          fail: false,
        );
      case RenderCid.pull:
        final index = payload[0];
        final handle = payload[1] | (payload[2] << 8);
        final buffer = buffers[index];
        if (buffer == null) return renderRefused(RenderReason.indexUnknown);
        final span = renderSpans(buffer).where((s) => s.handle == handle).firstOrNull;
        if (span == null) {
          return renderRefused(RenderReason.handleUnknown, handle: handle);
        }
        buffers[index] = [
          ...buffer.sublist(0, span.offset),
          ...buffer.sublist(span.offset + span.length),
        ];
        return PacketResponse(payload: const [], success: true, fail: false);
      case RenderCid.create:
        final index = payload[0];
        if (index >= renderMaxBuffers) {
          return renderRefused(RenderReason.noBufferFree, arg: index);
        }
        buffers[index] = [];
        _staging.remove(index);
        return PacketResponse(payload: const [], success: true, fail: false);
      case RenderCid.delete:
        final index = payload[0];
        if (buffers.remove(index) == null) {
          return renderRefused(RenderReason.indexUnknown);
        }
        _staging.remove(index);
        return PacketResponse(payload: const [], success: true, fail: false);
      case RenderCid.save:
        final index = payload[0];
        final buffer = buffers[index];
        if (buffer == null) return renderRefused(RenderReason.indexUnknown);
        renderFiles[renderFileName(index)] = encodeRenderFile(buffer);
        return PacketResponse(payload: const [], success: true, fail: false);
      case RenderCid.load:
        final index = payload[0];
        if (!buffers.containsKey(index)) {
          return renderRefused(RenderReason.indexUnknown);
        }
        final file = renderFiles[renderFileName(index)];
        if (file == null) {
          return renderRefused(RenderReason.fileMissing);
        }
        final read = decodeRenderFile(file);
        if (!read.ok) return renderRefused(RenderReason.fileShort);
        buffers[index] = [...read.buffer!];
        return PacketResponse(payload: const [], success: true, fail: false);
    }
    return renderRefused(RenderReason.requestShort);
  }

  /// The write being staged per buffer, as the store keeps one.
  final Map<
    int,
    ({({int offset, int length}) range, List<int> content})
  >
  _staging = {};
}

/// A bus that answers the render service and nothing else.
class RenderDevice extends FakeBus with RenderServiceModel {
  RenderDevice({this.capabilities = Capability.render | Capability.core});

  /// The `cap` word the device reports. [renderServiceAbsence] reads it.
  final int capabilities;

  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async {
    if (service == ServiceType.render) {
      return renderReply(functionCid, payload);
    }
    return busAccepted;
  }
}
