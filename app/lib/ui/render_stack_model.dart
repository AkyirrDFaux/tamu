/// The render page's own state: which buffers exist, which display blocks draw them, one buffer's
/// instructions, and what one edit did.
///
/// Every read goes through the client from `t_cb99286d` (`core/render_client.dart`) - this layer
/// performs no wire work of its own - and a refusal keeps the device's sentence: [notice] carries
/// [RenderRefusal.text], never "failed".
library;

import 'dart:typed_data';

import '../core/render_client.dart';
import '../core/render_file.dart';
import '../core/render_layout.dart';
import '../core/render_preview.dart';
import '../core/render_raster.dart';
import '../core/render_stack.dart';
import '../core/register_client.dart';
import '../core/storage_client.dart';
import '../core/types.dart';

/// One LED Display block, as the register's own rows state it.
class RenderDisplayRow {
  /// The block's instance number, so a row keeps the register's order.
  final int instance;

  /// The block's own name (`LED Display 0`), from the register's block table.
  final String name;

  /// Field 2: the buffer this display draws, or -1 for none.
  final int bufferIndex;

  /// Field 1: the `Offset` matrix, which is where every execution of this display begins.
  final RenderAffine offset;

  /// Field 3: the layout's storage file, as the field states it (trailing padding removed).
  final String layoutName;

  /// The layout, once read: its size, or why it is not a layout.
  final RenderLayoutRead? layout;

  const RenderDisplayRow({
    required this.instance,
    required this.name,
    required this.bufferIndex,
    required this.offset,
    required this.layoutName,
    this.layout,
  });

  bool get drawsSomething => bufferIndex >= 0;

  bool get namesBuffer => bufferIndex >= 0;

  int get width => layout?.width ?? 0;

  int get height => layout?.height ?? 0;

  /// `8x8`, or the layout's fault.
  String get layoutText => layout?.sizeText ?? '-';

  /// The placement this display's pixels get: the offset applied to its own origin.
  ({double x, double y}) get placement => offset.apply(0, 0);

  /// The preview's view of this row.
  RenderPreviewDisplay toPreviewDisplay() => RenderPreviewDisplay(
    name: name,
    instance: instance,
    bufferIndex: bufferIndex,
    offset: offset,
    width: width,
    height: height,
    layoutFault: layout?.ok == false
        ? layout!.fault ?? 'the layout did not decode'
        : null,
    layoutName: layoutName,
  );
}

/// One buffer's decoded state, as the page shows it.
class RenderBufferView {
  final int index;
  final int length;
  final int instructions;
  final Uint8List? bytes;
  final RenderStack? stack;

  /// Why the buffer could not be read as a stack, in the decoder's own words.
  final String? fault;

  /// Why the read itself did not finish - the device's refusal or the app's own reason.
  final String? readFault;

  const RenderBufferView({
    required this.index,
    this.length = 0,
    this.instructions = 0,
    this.bytes,
    this.stack,
    this.fault,
    this.readFault,
  });

  bool get ok => stack != null && fault == null && readFault == null;

  String get fileName => renderFileName(index);
}

/// The page's model: the buffers list, the displays, the open buffer, and the edits.
class RenderStackModel {
  RenderStackModel({
    required this.render,
    required this.register,
    required this.storage,
  });

  final RenderClient render;
  final RegisterClient register;
  final StorageClient storage;

  /// True while [load] is in flight.
  bool loading = false;

  /// Why nothing could be listed, in the device's words when it refused.
  String? error;

  /// True when the device does not state the render service: no buffers exist for it, and no
  /// request was sent - the absence is a fact about the device, not an empty list.
  bool absent = false;

  /// What `List` answered, in the doc's order.
  List<RenderBufferInfo> buffers = const [];

  /// The LED Display blocks, in register order.
  List<RenderDisplayRow> displays = const [];

  /// The open buffer, or null.
  RenderBufferView? open;

  /// The compound preview of every display that draws the open buffer.
  RenderPreview? preview;

  /// The last thing an edit did, in one line - the device's own words when it refused.
  String? notice;

  /// True when [notice] is a refusal, so a page can colour it as one.
  bool noticeIsRefusal = false;

  /// The displays that name [index], in block order.
  List<RenderDisplayRow> displaysFor(int index) =>
      [for (final row in displays) if (row.bufferIndex == index) row];

  /// The display names that draw [index], or an empty list.
  String displayNamesFor(int index) {
    final names = [for (final row in displaysFor(index)) row.name];
    return names.join(', ');
  }

  /// True when no display names [index]: the buffers list marks it.
  bool unused(int index) => displaysFor(index).isEmpty;

  /// Reads the buffers list and the display blocks. A page calls this on open and on refresh.
  Future<void> load() async {
    loading = true;
    error = null;
    absent = false;
    buffers = const [];
    displays = const [];
    try {
      if (!render.hasRenderService) {
        absent = true;
        return;
      }
      final listed = await render.list();
      if (listed.refused || !listed.carriedOut) {
        error = listed.failureDetail ?? 'the device did not answer the buffers list';
        return;
      }
      buffers = listed.buffers;
      displays = await _readDisplays();
      if (open != null && buffers.every((b) => b.index != open!.index)) {
        open = null;
        preview = null;
      }
    } finally {
      loading = false;
    }
  }

  /// The index a `Create` allocates: the first of `0..renderMaxBuffers-1` the last List did not
  /// name, or null when every buffer is in use. Nothing is invented - the page sends this index
  /// and shows whatever the device answers.
  int? get nextFreeIndex {
    final used = {for (final buffer in buffers) buffer.index};
    for (var index = 0; index < renderMaxBuffers; index++) {
      if (!used.contains(index)) return index;
    }
    return null;
  }

  /// `Create` buffer [index], then re-reads List so the page shows what the device reports.
  ///
  /// The list is never changed before the reply: a refused Create leaves it as it was, with the
  /// device's own sentence in [notice].
  Future<RenderReply?> createBuffer(int index) async {
    notice = null;
    noticeIsRefusal = false;
    final reply = await render.create(index);
    if (!reply.carriedOut) {
      notice = _failureOf(reply);
      noticeIsRefusal = true;
      return reply;
    }
    final listed = await render.list();
    if (listed.carriedOut) {
      buffers = listed.buffers;
    } else {
      notice = listed.failureDetail ?? 'the device did not answer the buffers list';
      noticeIsRefusal = true;
      return reply;
    }
    notice = 'created buffer $index';
    noticeIsRefusal = false;
    return reply;
  }

  /// `Delete` buffer [index], then re-reads List so the buffer leaves the list because the device
  /// no longer reports it.
  ///
  /// A refusal keeps the list as it was and states the device's own sentence in [notice].
  Future<RenderReply?> deleteBuffer(int index) async {
    notice = null;
    noticeIsRefusal = false;
    final reply = await render.delete(index);
    if (!reply.carriedOut) {
      notice = _failureOf(reply);
      noticeIsRefusal = true;
      return reply;
    }
    final listed = await render.list();
    if (listed.carriedOut) {
      buffers = listed.buffers;
    } else {
      notice = listed.failureDetail ?? 'the device did not answer the buffers list';
      noticeIsRefusal = true;
      return reply;
    }
    notice = 'deleted buffer $index';
    noticeIsRefusal = false;
    return reply;
  }

  /// Reads the LED Display blocks' own rows: the offset, the buffer index and the layout name.
  Future<List<RenderDisplayRow>> _readDisplays() async {
    final types = await register.enumerateBlockTypes();
    if (types == null) return const [];
    final entries = types
        .where((t) => t.type == BlockType.vysiDisplay.value)
        .toList();
    if (entries.isEmpty) return const [];
    final rows = <RenderDisplayRow>[];
    for (final entry in entries) {
      for (var instance = 0; instance <= entry.maxInstance; instance++) {
        final offsetRow = await register.readBlockField(
          entry.type,
          instance,
          1,
          0xFF,
        );
        final indexRow = await register.readBlockField(
          entry.type,
          instance,
          2,
          0xFF,
        );
        final nameRow = await register.readBlockField(
          entry.type,
          instance,
          3,
          0xFF,
        );
        if (offsetRow == null && indexRow == null) continue;
        final offset = offsetRow == null
            ? RenderAffine.identity
            : RenderAffine.ofCells([
                for (var cell = 0; cell < 6; cell++)
                  numberFromBytes(offsetRow.value, cell * 4),
              ]);
        final bufferIndex = indexRow == null
            ? -1
            : int32FromBytes(indexRow.value);
        final layoutName = nameRow == null
            ? ''
            : _text(nameRow.value);
        final layout = layoutName.isEmpty
            ? const RenderLayoutRead(
                name: '',
                fault: 'the display names no layout file',
              )
            : await _readLayout(layoutName);
        rows.add(
          RenderDisplayRow(
            instance: instance,
            name: instance == 0 ? 'LED Display' : 'LED Display $instance',
            bufferIndex: bufferIndex,
            offset: offset,
            layoutName: layoutName,
            layout: layout,
          ),
        );
      }
    }
    return rows;
  }

  Future<RenderLayoutRead> _readLayout(String name) async {
    final read = await storage.readFileWhole(name);
    if (read.bytes != null) return decodeRenderLayout(name, read.bytes);
    if (read.absent) {
      return RenderLayoutRead(name: name, fault: 'the layout file is not there');
    }
    return RenderLayoutRead(
      name: name,
      fault: read.detail ?? 'the layout file could not be read',
    );
  }

  /// Opens [index]: reads the whole buffer, decodes it, and builds the compound preview.
  ///
  /// The length comes from a FRESH `List`: a push or a pull changes it, and a read of the length
  /// this page last saw would stop short of the instruction that was just added.
  Future<void> openBuffer(int index) async {
    notice = null;
    noticeIsRefusal = false;
    final listed = await render.list();
    if (listed.carriedOut) buffers = listed.buffers;
    final entry = buffers.where((b) => b.index == index).firstOrNull;
    final read = await render.readWhole(index, length: entry?.length);
    if (!read.ok) {
      open = RenderBufferView(
        index: index,
        length: entry?.length ?? 0,
        instructions: entry?.instructions ?? 0,
        readFault: read.failureDetail,
      );
      preview = null;
      return;
    }
    _setBuffer(index, read.bytes!, entry);
  }

  /// Decodes [bytes] as buffer [index]'s stack and rebuilds the preview.
  void _setBuffer(
    int index,
    Uint8List bytes,
    RenderBufferInfo? listed,
  ) {
    final stack = RenderStack.decode(bytes);
    final view = RenderBufferView(
      index: index,
      length: bytes.length,
      instructions: stack.instructions.length,
      bytes: bytes,
      stack: stack,
      fault: stack.fault?.sentence,
    );
    open = view;
    preview = stack.ok
        ? buildRenderPreview(
            stack: stack,
            bufferIndex: index,
            displays: [for (final row in displays) row.toPreviewDisplay()],
          )
        : null;
    if (listed != null && listed.instructions != stack.instructions.length) {
      // A buffer whose decode disagrees with the count `List` stated is still shown as decoded -
      // the bytes are the truth - but the page must not lose the fact that the two differ.
      notice = 'the device said ${listed.instructions} instruction(s), the '
          'buffer decodes to ${stack.instructions.length}';
      noticeIsRefusal = false;
    }
  }

  /// Writes ONE operand word of [instruction] and re-reads it, so the row shows what the device
  /// holds rather than what was sent.
  ///
  /// This is the same operation a script's `0x9000-0x9300` opcodes perform: a write by buffer
  /// index, at the offset of one word, applied as a whole. That is why the app and a script agree
  /// about what "the control" is - both name the word the same way.
  Future<RenderReply?> writeWord(
    RenderInstruction instruction,
    int wordIndex,
    int value,
  ) async {
    final view = open;
    if (view == null) return null;
    if (wordIndex < 0 || wordIndex >= instruction.words.length) {
      notice = 'word $wordIndex is not one ${instruction.op.name} carries '
          '(${instruction.words.length} operand word(s))';
      noticeIsRefusal = true;
      return null;
    }
    final at = instruction.wordOffset(wordIndex);
    final reply = await render.write(
      view.index,
      offset: at,
      bytes: uint32ToBytes(value),
    );
    if (!reply.carriedOut) {
      notice = _failureOf(reply);
      noticeIsRefusal = true;
      return reply;
    }
    // Read the word back: the row then shows what the device holds, which is what "the reply
    // updates the row" means.
    final readBack = await render.read(view.index, offset: at, length: 4);
    final bytes = view.bytes == null ? null : Uint8List.fromList(view.bytes!);
    if (bytes != null && readBack.carriedOut && readBack.payload.length == 4) {
      bytes.setRange(at, at + 4, readBack.payload);
      _setBuffer(view.index, bytes, null);
    } else {
      await openBuffer(view.index);
    }
    notice =
        'wrote ${instruction.op.name}\'s '
        '${instruction.operands.length > wordIndex ? instruction.operands[wordIndex].label : 'word $wordIndex'} '
        '- one write at byte $at';
    noticeIsRefusal = false;
    return reply;
  }

  /// Pushes an instruction behind [behind] (0 places it first) and shows the handle the device
  /// answered.
  Future<RenderReply?> push({
    required int behind,
    required RenderOp op,
    required List<int> words,
  }) async {
    final view = open;
    if (view == null) return null;
    final instruction = <int>[
      op.code,
      words.length,
      0,
      0,
      for (final word in words) ...uint32ToBytes(word),
    ];
    final reply = await render.push(
      view.index,
      behind: behind,
      instruction: instruction,
    );
    if (!reply.carriedOut) {
      notice = _failureOf(reply);
      noticeIsRefusal = true;
      return reply;
    }
    final handle = reply.newHandle;
    final message = handle == null
        ? 'pushed behind handle $behind; the device answered no handle'
        : 'pushed ${op.name} behind handle $behind - the device answered '
              'handle $handle';
    // The reload clears a stale notice, so the answer is stated AFTER it.
    await openBuffer(view.index);
    notice = message;
    noticeIsRefusal = handle == null;
    return reply;
  }

  /// Removes the instruction with [handle].
  Future<RenderReply?> pull(int handle) async {
    final view = open;
    if (view == null) return null;
    final reply = await render.pull(view.index, handle);
    if (!reply.carriedOut) {
      notice = _failureOf(reply);
      noticeIsRefusal = true;
      return reply;
    }
    // The reload clears a stale notice, so the answer is stated after it.
    await openBuffer(view.index);
    notice = 'pulled handle $handle';
    noticeIsRefusal = false;
    return reply;
  }

  /// `Save`: writes the buffer's `.RD_XX`.
  Future<RenderReply?> saveBuffer() async {
    final view = open;
    if (view == null) return null;
    final reply = await render.save(view.index);
    notice = reply.carriedOut
        ? 'saved buffer ${view.index} to ${view.fileName}'
        : _failureOf(reply);
    noticeIsRefusal = !reply.carriedOut;
    return reply;
  }

  /// `Load`: reads the buffer's `.RD_XX` back over the stack, then re-reads the buffer so the
  /// instruction view shows what arrived.
  Future<RenderReply?> loadBuffer() async {
    final view = open;
    if (view == null) return null;
    final reply = await render.load(view.index);
    if (!reply.carriedOut) {
      notice = _failureOf(reply);
      noticeIsRefusal = true;
      return reply;
    }
    // The reload clears a stale notice, so the answer is stated after it.
    await openBuffer(view.index);
    notice = 'loaded ${view.fileName} over buffer ${view.index}';
    noticeIsRefusal = false;
    return reply;
  }
}

/// A reply's failure as one line, never null: an unanswered request is the app's own statement.
String _failureOf(RenderReply reply) =>
    reply.failureDetail ?? 'the device did not answer';

/// A fixed-width `Filename` field as text: NUL padding dropped, trailing spaces removed.
String _text(List<int> bytes) {
  final chars = <int>[];
  for (final byte in bytes) {
    if (byte == 0) break;
    chars.add(byte);
  }
  return String.fromCharCodes(chars).trimRight();
}
