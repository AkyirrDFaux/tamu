/// Render service client (Docs/Services/Render.md "Service", firmware
/// `Core/Services/Render.h`).
///
/// The nine operations of the doc's table, addressed by **buffer index** - the same number a
/// display block's `Render Buffer Index` names, so a client never has to know which block draws
/// which buffer. Every verb answers with the device's own words: a refusal arrives as
/// `[reason u8][arg u16][handle u16]` under `FLAG_FAIL` (firmware `RenderService::Fail`), and
/// [RenderRefusal] names it, keeping "no buffer is free" apart from "the instruction is not
/// there" without a string.
///
/// **A read is one packet's payload per request.** The request is 5 bytes whatever it asks for,
/// but `RenderReadReplyMax` is `MAX_PAYLOAD_SIZE` (116) and a longer read is refused by name, so a
/// whole buffer is fetched in as many `Read` requests as its length needs - each asking from the
/// first byte not yet in hand. A short answer resumes rather than failing.
///
/// **A write is ONE operation carried by fragments.** The renderer never sees a partial write: the
/// store stages the range and applies it when the last byte has arrived, so `write` sends
/// `[index][offset][length][fragment][content]` packets of at most `RenderWriteContentMax` bytes.
library;

import 'dart:typed_data';

import 'diagnostics.dart';
import 'device_capabilities.dart';
import 'protocol.dart';
import 'render_file.dart';
import 'request_channel.dart';
import 'service_request.dart';
import 'types.dart';

/// The operations, in the doc's table order, which is also their CID (firmware `RenderCid`).
class RenderCid {
  static const list = 0;
  static const read = 1;
  static const write = 2;
  static const push = 3;
  static const pull = 4;
  static const create = 5;
  static const delete = 6;
  static const save = 7;
  static const load = 8;
}

/// One request is one packet's payload (firmware `RenderRequestMax = MAX_PAYLOAD_SIZE`): the
/// service states no budget of its own.
const int renderRequestMax = maxPayloadSize;

/// A write's own header - `[index u8][offset u16][length u16][fragment u8]` - so one packet
/// carries this much content.
const int renderWriteHeader = 6;
const int renderWriteContentMax = renderRequestMax - renderWriteHeader;

/// A push's addressing - `[index u8][behind u16]` - leaves this much for the instruction.
const int renderPushHeader = 3;
const int renderPushContentMax = renderRequestMax - renderPushHeader;

/// Read, Pull and instruction minimum sizes, and a refusal's own wire shape.
const int renderReadRequest = 5;
const int renderPullRequest = 3;
const int renderInstructionMin = 4;
const int renderRefusalPayload = 5;

/// What a reply's own payload can carry back for one read (`RenderReadReplyMax`).
const int renderReadReplyMax = maxPayloadSize;

/// How many sends ONE range of a read may spend before it is given up on: the first send plus two
/// re-sends, each after a short pause. A range is a byte offset, not a buffer, so a hole costs its
/// own chunk and not the buffer.
const int renderReadRangeAttempts = 3;

/// The pause before each re-send of a read range. Short: the failure it recovers from is a lost
/// packet on a link that is otherwise up.
const Duration renderReadRetryBackoff = Duration(milliseconds: 200);

/// The one sentence a device that does not state the render service gets, with the consequence.
///
/// A capability is a statement, not a guess (`Docs/Services/Storage.md`: "A device states whether
/// it carries this form in its capabilities"): a device whose `cap` word lacks the bit has no
/// render service to ask, and saying so once is the whole answer - the stack's absence is then a
/// fact about the device, never an empty list that reads as "there are no buffers".
const String renderServiceAbsenceText =
    'This device does not state the render service, so a display\'s stack '
    'cannot be inspected or edited.';

/// The sentence for [capabilities], or null when the device states the render service.
String? renderServiceAbsence(int capabilities) =>
    capabilities & Capability.render == 0 ? renderServiceAbsenceText : null;

/// The refusal reasons, in the firmware's own order (`RenderStoreRefusal`, RenderStore.h).
class RenderReason {
  static const none = 0;
  static const indexUnknown = 1;
  static const noBufferFree = 2;
  static const pastBuffer = 3;
  static const offsetPastOperands = 4;
  static const gapWrite = 5;
  static const notWordAligned = 6;
  static const handleUnknown = 7;
  static const pushTooLarge = 8;
  static const instructionTooLong = 9;
  static const instructionShape = 10;
  static const writeOpen = 11;
  static const writeMismatch = 12;
  static const writeOutOfOrder = 13;
  static const fragmentTooLong = 14;
  static const readTooLong = 15;
  static const fileMissing = 16;
  static const fileShort = 17;
  static const fileFailed = 18;
  static const handleExhausted = 19;
  static const requestShort = 20;
  static const requestLong = 21;
  static const decode = 22;

  /// The reason's name, as `RenderStoreRefusal` spells it, so a log line and a screen agree with
  /// the firmware's own term.
  static String name(int code) => switch (code) {
    none => 'None',
    indexUnknown => 'IndexUnknown',
    noBufferFree => 'NoBufferFree',
    pastBuffer => 'PastBuffer',
    offsetPastOperands => 'OffsetPastOperands',
    gapWrite => 'GapWrite',
    notWordAligned => 'NotWordAligned',
    handleUnknown => 'HandleUnknown',
    pushTooLarge => 'PushTooLarge',
    instructionTooLong => 'InstructionTooLong',
    instructionShape => 'InstructionShape',
    writeOpen => 'WriteOpen',
    writeMismatch => 'WriteMismatch',
    writeOutOfOrder => 'WriteOutOfOrder',
    fragmentTooLong => 'FragmentTooLong',
    readTooLong => 'ReadTooLong',
    fileMissing => 'FileMissing',
    fileShort => 'FileShort',
    fileFailed => 'FileFailed',
    handleExhausted => 'HandleExhausted',
    requestShort => 'RequestShort',
    requestLong => 'RequestLong',
    decode => 'Decode',
    _ => 'Reason $code',
  };
}

/// One refusal, read the way the device states it.
///
/// The wire carries THREE numbers - `reason`, `arg` and `handle` - so the sentence uses those and
/// the addressing of the request that was refused ([index], [offset], [length]): the two numbers
/// the firmware prints that do not travel (`Offset`, `Bytes`) are supplied by the request itself,
/// never invented. `arg` means what the firmware's message says it means for that reason (the
/// buffer's length, the free bytes, the packet's payload, the decoder's own reason), so the text
/// names the same thing the device's log line does.
class RenderRefusal {
  final int reason;
  final int arg;
  final int handle;

  /// The buffer, offset and length the refused request addressed. The client fills these in; they
  /// are the request's own numbers, which is how an offset reaches the sentence at all.
  final int index;
  final int offset;
  final int length;

  /// How many bytes the refused request carried - what `RequestShort` and `RequestLong` name,
  /// distinct from [length], the RANGE a read or a write asked for.
  final int requestBytes;

  const RenderRefusal({
    required this.reason,
    this.arg = 0,
    this.handle = 0,
    this.index = 0,
    this.offset = 0,
    this.length = 0,
    this.requestBytes = 0,
  });

  /// Reads the 5-byte wire form, or null when the answer does not carry one.
  static RenderRefusal? from(
    List<int> payload, {
    int index = 0,
    int offset = 0,
    int length = 0,
    int requestBytes = 0,
  }) {
    if (payload.length < renderRefusalPayload) return null;
    return RenderRefusal(
      reason: payload[0],
      arg: payload[1] | (payload[2] << 8),
      handle: payload[3] | (payload[4] << 8),
      index: index,
      offset: offset,
      length: length,
      requestBytes: requestBytes,
    );
  }

  /// The reason's name, e.g. `HandleUnknown`.
  String get name => RenderReason.name(reason);

  /// What the device said, in one line: the reason's own words with the numbers the wire (and the
  /// refused request) carry.
  String get text {
    final prefix = 'refused: ';
    return '$prefix${_sentence()}';
  }

  String _sentence() => switch (reason) {
    RenderReason.indexUnknown =>
      'index $index does not exist (no buffer is allocated there)',
    RenderReason.noBufferFree =>
      'no buffer is free ($renderMaxBuffers buffers exist and index $index is '
          'not one of them)',
    RenderReason.pastBuffer =>
      'the range runs past the buffer (offset $offset + $length bytes, the '
          'buffer is $arg bytes)',
    RenderReason.offsetPastOperands =>
      'a word offset past an instruction\'s operands (offset $offset, '
          'instruction $handle has $arg operand words)',
    RenderReason.gapWrite =>
      'a write starts past the end of the buffer (offset $offset, the buffer '
          'is $arg bytes)',
    RenderReason.notWordAligned =>
      'an offset or length is not a whole number of words (offset $offset, '
          '$length bytes)',
    RenderReason.handleUnknown =>
      'handle $handle does not exist in buffer $index',
    RenderReason.pushTooLarge =>
      'the push would exceed the buffer ($length bytes to add, $arg free)',
    RenderReason.instructionTooLong =>
      'the instruction does not fit one packet (${length - renderPushHeader} '
          'bytes, one packet carries $arg)',
    RenderReason.instructionShape =>
      'the instruction is not a whole number of words '
          '(${length - renderPushHeader} bytes)',
    RenderReason.writeOpen =>
      'a write is already open on buffer $arg (this one names $index)',
    RenderReason.writeMismatch =>
      'the fragment disagrees with the open write (offset $offset + $length '
          'bytes, buffer $index)',
    RenderReason.writeOutOfOrder =>
      'fragment ${arg >> 8} arrived out of order (want ${arg & 0xFF})',
    RenderReason.fragmentTooLong =>
      'the fragment is longer than the write has left ($arg bytes over)',
    RenderReason.readTooLong =>
      'the read is longer than one packet ($length bytes, one packet carries '
          '$arg)',
    RenderReason.fileMissing => 'the file ${renderFileName(index)} is not there',
    RenderReason.fileShort =>
      'the file ${renderFileName(index)} is shorter than its own header',
    RenderReason.fileFailed =>
      'the file ${renderFileName(index)} could not be written or read',
    RenderReason.handleExhausted =>
      'the handle space is exhausted ($arg instructions cannot be renumbered)',
    RenderReason.requestShort =>
      'the request is shorter than the operation\'s header ($requestBytes '
          'bytes, it wants $arg)',
    RenderReason.requestLong =>
      'the request is longer than one packet ($requestBytes bytes, one packet '
          'carries $arg)',
    RenderReason.decode =>
      'the decoder refused the buffer (${_decodeReason(arg)}, reason $arg)',
    _ => '${RenderReason.name(reason)} (reason $reason, arg $arg, '
        'handle $handle, offset $offset)',
  };

  /// The decoder's own reasons (`RenderRefusal`, Render/RenderDefs.h), carried as `arg` when the
  /// store refuses a buffer it could not decode.
  static String _decodeReason(int code) => switch (code) {
    1 => 'the declared length disagrees with the bytes present',
    2 => 'the buffer is longer than RenderMaxBytes',
    3 => 'an opcode is unknown',
    4 => 'an operand count disagrees with its opcode',
    5 => 'an instruction would run past the declared length',
    6 => 'two instructions share a handle',
    7 => 'an instruction carries handle 0',
    8 => 'a mask edge is wider than RenderMaxEdge',
    9 => 'the table does not hold the buffer',
    _ => 'the decoder stated no reason',
  };

  /// One line for a log, naming the request it refused.
  @override
  String toString() => '$text (buffer $index, offset $offset, $name)';
}

/// One service answer.
///
/// Three outcomes stay apart, the same way they do for a file read: [carriedOut] (the device did
/// it), [refusal] (the device refused it, in its own words) and [fault] (the app could not ask -
/// no link, no render service, an answer with nothing usable in it).
class RenderReply {
  /// True when a reply arrived.
  final bool answered;

  /// What the device refused it with, or null.
  final RenderRefusal? refusal;

  /// The app's own statement of why nothing was asked or the answer is unusable.
  final String? fault;

  /// The reply's payload - the buffer list, the bytes of a read, a push's new handle.
  final List<int> payload;

  const RenderReply({
    required this.answered,
    this.refusal,
    this.fault,
    this.payload = const [],
  });

  const RenderReply.unanswered() : this(answered: false);

  const RenderReply.absent(String fault) : this(answered: false, fault: fault);

  /// The device carried the operation out.
  bool get carriedOut => answered && refusal == null && fault == null;

  /// True when the device refused it - kept apart from a fault, so a caller never renders the
  /// app's own reason as the device's words.
  bool get refused => refusal != null;

  /// What the buffers list states: `[index u8][length u16][count u16]` per buffer, ascending.
  List<RenderBufferInfo> get buffers {
    final out = <RenderBufferInfo>[];
    for (var at = 0; at + 5 <= payload.length; at += 5) {
      out.add(
        RenderBufferInfo(
          index: payload[at],
          length: payload[at + 1] | (payload[at + 2] << 8),
          instructions: payload[at + 3] | (payload[at + 4] << 8),
        ),
      );
    }
    return out;
  }

  /// A push's new handle, or null when the answer carries none.
  int? get newHandle =>
      payload.length >= 2 ? payload[0] | (payload[1] << 8) : null;

  /// Why the operation did not land, in one line: the device's words when it refused, the app's
  /// own reason otherwise, null when it was carried out.
  String? get failureDetail => refusal?.text ?? fault;
}

/// One buffer as `List` answers it (`Docs/Services/Render.md`: "index, length, count per buffer").
class RenderBufferInfo {
  final int index;
  final int length;
  final int instructions;

  const RenderBufferInfo({
    required this.index,
    required this.length,
    required this.instructions,
  });

  /// The `.RD_XX` file this buffer saves to and loads from.
  String get fileName => renderFileName(index);

  @override
  String toString() =>
      'buffer $index: $length byte(s), $instructions instruction(s)';
}

/// A whole buffer fetched, and how many requests it took.
class RenderBufferRead {
  /// The bytes, gap-free and exactly the length asked for - or null when the read did not finish.
  final Uint8List? bytes;

  /// The device's refusal, when it refused one of the reads.
  final RenderRefusal? refusal;

  /// The app's own statement of why the read stopped short.
  final String? fault;

  /// How many `Read` requests the buffer cost.
  final int requests;

  /// The buffer's length the read was after.
  final int length;

  const RenderBufferRead({
    this.bytes,
    this.refusal,
    this.fault,
    this.requests = 0,
    this.length = 0,
  });

  bool get ok => bytes != null;

  /// Why the buffer is not in hand, in one line.
  String? get failureDetail => refusal?.text ?? fault;
}

/// What [RenderClient.restoreBuffer] did.
class RenderRestore {
  final int index;
  final int length;
  final RenderRefusal? refusal;
  final String? fault;
  final int requests;

  const RenderRestore({
    required this.index,
    this.length = 0,
    this.refusal,
    this.fault,
    this.requests = 0,
  });

  bool get ok => refusal == null && fault == null;

  String? get failureDetail => refusal?.text ?? fault;
}

class RenderClient {
  final int deviceId;

  /// The target's capability bits when the caller already has them (a test, a restore that just
  /// read the identity). Null means "ask the app's device database" through
  /// `deviceCapabilitiesOf`, the Flutter-free seam the database installs itself on
  /// (`core/device_capabilities.dart`) - like [StorageClient].
  final int? _statedCapabilities;

  RenderClient({required this.deviceId, int? capabilities})
    : _statedCapabilities = capabilities;

  /// The device's capability bits (firmware `Enums.h`), or 0 when the device is not known yet.
  int get capabilities =>
      _statedCapabilities ?? deviceCapabilitiesOf(deviceId);

  /// True when the device STATES the render service. A device that does not is never asked: its
  /// answer to a render request is not a refusal, it never had the service.
  bool get hasRenderService => capabilities & Capability.render != 0;

  /// The sentence for a device without the render service, or null.
  String? get absence => renderServiceAbsence(capabilities);

  /// The first failure of this client's requests since the caller last cleared it, so a caller
  /// that must report WHY a write or a load did not land can say what the device answered.
  final RequestTrace trace = RequestTrace();

  bool _notedAbsence = false;

  /// Says the capability sentence ONCE for this client, so a page or a restore that asks for
  /// several things does not repeat it per request.
  void _noteAbsence() {
    if (_notedAbsence) return;
    _notedAbsence = true;
    AppDiagnostics.log(
      'render',
      'dev ${idToString(deviceId)}: $renderServiceAbsenceText '
          '(capabilities 0x${capabilities.toRadixString(16)})',
    );
  }

  /// Sends one render request and reads the answer the service defines: FLAG_FAIL with the
  /// 5-byte refusal, or the operation's own payload.
  Future<RenderReply> _send(
    int cid, {
    List<int> payload = const [],
    int index = 0,
    int offset = 0,
    int length = 0,
  }) async {
    if (!hasRenderService) {
      _noteAbsence();
      return const RenderReply.absent(renderServiceAbsenceText);
    }
    final response = await serviceRequestWithFlags(
      deviceId,
      ServiceType.render,
      cid,
      payload: payload,
      tag: 'render',
      trace: trace,
    );
    if (response == null) return const RenderReply.unanswered();
    if (response.fail) {
      final refusal = RenderRefusal.from(
        response.payload,
        index: index,
        offset: offset,
        length: length,
        requestBytes: payload.length,
      );
      if (refusal == null) {
        return RenderReply(
          answered: true,
          fault:
              'the device refused it and the refusal\'s own words did not '
              'arrive (FLAG_FAIL, ${response.payload.length} byte(s))',
          payload: response.payload,
        );
      }
      AppDiagnostics.log('render', 'dev ${idToString(deviceId)} cid=$cid $refusal');
      return RenderReply(
        answered: true,
        refusal: refusal,
        payload: response.payload,
      );
    }
    return RenderReply(answered: true, payload: response.payload);
  }

  // ---- the nine operations, in the doc's table order ----

  /// CID 0: which buffers exist - index, length and instruction count per buffer.
  Future<RenderReply> list() async {
    final reply = await _send(RenderCid.list);
    // `[index u8][length u16][count u16]` per buffer, whichever buffers exist: a payload that is
    // not a whole number of those rows is an answer the app cannot read, and says so instead of
    // dropping the remainder as if it were nothing.
    if (!reply.carriedOut || reply.payload.length % 5 == 0) return reply;
    return RenderReply(
      answered: true,
      fault:
          'the list answered ${reply.payload.length} byte(s), which is not a '
          'whole number of 5-byte rows',
      payload: reply.payload,
    );
  }

  /// CID 1, one request: up to [length] bytes of buffer [index] from [offset].
  ///
  /// The device answers one packet's payload at most, so a longer `length` is refused by name
  /// (`ReadTooLong`); a WHOLE buffer is [readWhole], which asks in as many requests as it needs.
  Future<RenderReply> read(
    int index, {
    int offset = 0,
    int length = renderReadReplyMax,
  }) => _send(
    RenderCid.read,
    payload: [
      index & 0xFF,
      offset & 0xFF,
      (offset >> 8) & 0xFF,
      length & 0xFF,
      (length >> 8) & 0xFF,
    ],
    index: index,
    offset: offset,
    length: length,
  );

  /// CID 1, as many times as the buffer's length needs.
  ///
  /// Each request asks from the first byte not yet in hand, for at most [renderReadReplyMax]
  /// bytes, and a SHORT answer resumes there instead of failing the read: a chunk that arrived in
  /// part is a chunk that arrived. A range that brings no new bytes is re-sent
  /// [renderReadRangeAttempts] times, [renderReadRetryBackoff] apart, and then the read stops
  /// naming the byte it could not get past.
  ///
  /// [length] is the buffer's length - what `List` answered for it. When it is null, `List` is
  /// asked first, so a caller that does not hold the length pays one request for it rather than
  /// reading the wrong number of bytes.
  Future<RenderBufferRead> readWhole(int index, {int? length, int offset = 0}) async {
    var total = length;
    if (total == null) {
      final listed = await list();
      if (!listed.carriedOut) {
        return RenderBufferRead(
          refusal: listed.refusal,
          fault: listed.fault,
          requests: 1,
        );
      }
      final entry = listed.buffers.where((b) => b.index == index).firstOrNull;
      if (entry == null) {
        return RenderBufferRead(
          fault: 'index $index does not exist (no buffer is allocated there)',
          requests: 1,
        );
      }
      total = entry.length;
    }
    if (offset < 0 || offset > total) {
      return RenderBufferRead(
        fault:
            'the read starts outside the buffer (offset $offset, the buffer is '
            '$total bytes)',
        length: total,
      );
    }
    final out = Uint8List(total - offset);
    var got = 0;
    var requests = 0;
    var rangeAttempts = 0;
    var sends = 0;
    // Two sends per chunk the length needs, plus the two a lost chunk may cost: derived from the
    // buffer, never a fixed count that a long buffer cannot fit in.
    final maxSends = (out.length / renderReadReplyMax).ceil() * 2 + 2;
    RenderRefusal? refusal;
    String? fault;
    while (got < out.length) {
      final at = offset + got;
      final ask = (out.length - got) > renderReadReplyMax
          ? renderReadReplyMax
          : out.length - got;
      if (rangeAttempts >= renderReadRangeAttempts || sends >= maxSends) {
        fault =
            'the read could not get past byte $at after $rangeAttempts '
            'send(s) ($got of ${out.length} byte(s) arrived)';
        break;
      }
      if (rangeAttempts > 0) await Future<void>.delayed(renderReadRetryBackoff);
      rangeAttempts++;
      sends++;
      requests++;
      final reply = await read(index, offset: at, length: ask);
      if (reply.refused) {
        refusal = reply.refusal;
        break;
      }
      if (!reply.carriedOut) {
        // No answer at all is a lost request like any other: re-sent, bounded by this range's
        // own budget, and the fault it leaves behind is replaced by the next answer.
        fault = reply.fault ?? 'the read of $ask byte(s) at offset $at got no answer';
        continue;
      }
      final content = reply.payload;
      if (content.isEmpty) {
        fault = 'the read of $ask byte(s) at offset $at was answered with nothing';
        continue;
      }
      if (content.length > ask) {
        fault =
            'the read of $ask byte(s) at offset $at answered '
            '${content.length} byte(s)';
        break;
      }
      out.setRange(got, got + content.length, content);
      got += content.length;
      // A SHORT answer resumes here: new bytes mean a new range, with its own budget.
      rangeAttempts = 0;
      fault = null;
    }
    if (refusal != null || fault != null || got != out.length) {
      return RenderBufferRead(
        refusal: refusal,
        fault: fault ?? 'only $got of ${out.length} byte(s) arrived',
        requests: requests,
        length: total,
      );
    }
    return RenderBufferRead(bytes: out, requests: requests, length: total);
  }

  /// CID 2: writes [bytes] at [offset] as ONE operation, carried by as many fragments as the
  /// content needs. The device applies it when the last byte of the range has arrived.
  Future<RenderReply> write(
    int index, {
    int offset = 0,
    required List<int> bytes,
  }) async {
    if (bytes.isEmpty) {
      // Never sent: the store would decode the staged copy at the buffer's LENGTH, and the part
      // of the range this write did not carry would be whatever the scratch buffer held.
      return const RenderReply(
        answered: false,
        fault: 'a write of no bytes cannot be applied as a range',
      );
    }
    final length = bytes.length;
    var fragment = 0;
    RenderReply? last;
    for (var at = 0; at < length; at += renderWriteContentMax) {
      final end = at + renderWriteContentMax > length
          ? length
          : at + renderWriteContentMax;
      last = await _send(
        RenderCid.write,
        payload: [
          index & 0xFF,
          offset & 0xFF,
          (offset >> 8) & 0xFF,
          length & 0xFF,
          (length >> 8) & 0xFF,
          fragment & 0xFF,
          ...bytes.sublist(at, end),
        ],
        index: index,
        offset: offset,
        length: length,
      );
      if (!last.carriedOut) return last;
      fragment++;
    }
    return last ?? const RenderReply.unanswered();
  }

  /// CID 3: inserts [instruction] behind [behind] (behind 0 to place it first) and answers the
  /// handle the device allocated, which the reply's [RenderReply.newHandle] carries.
  ///
  /// One packet carries one instruction (`RenderPushContentMax` = 113 bytes). A wider instruction
  /// is refused by the app with the device's own words - the packet cannot carry it, so the
  /// request would never be sendable rather than refused - and never split across packets: the
  /// service has no second envelope for it.
  Future<RenderReply> push(
    int index, {
    int behind = 0,
    required List<int> instruction,
  }) async {
    final request = renderPushHeader + instruction.length;
    if (instruction.length > renderPushContentMax) {
      _noteAbsentPacket();
      return RenderReply(
        answered: false,
        fault:
            'refused: the instruction does not fit one packet '
            '(${instruction.length} bytes, one packet carries '
            '$renderPushContentMax)',
      );
    }
    return _send(
      RenderCid.push,
      payload: [
        index & 0xFF,
        behind & 0xFF,
        (behind >> 8) & 0xFF,
        ...instruction,
      ],
      index: index,
      length: request,
    );
  }

  /// CID 4: removes the instruction with [handle].
  Future<RenderReply> pull(int index, int handle) => _send(
    RenderCid.pull,
    payload: [index & 0xFF, handle & 0xFF, (handle >> 8) & 0xFF],
    index: index,
    length: renderPullRequest,
  );

  /// CID 5: empties the stack and allocates the buffer.
  Future<RenderReply> create(int index) =>
      _send(RenderCid.create, payload: [index & 0xFF], index: index, length: 1);

  /// CID 6: frees the buffer; the display draws nothing.
  Future<RenderReply> delete(int index) =>
      _send(RenderCid.delete, payload: [index & 0xFF], index: index, length: 1);

  /// CID 7: writes `.RD_XX`, `XX` the index in hex.
  Future<RenderReply> save(int index) =>
      _send(RenderCid.save, payload: [index & 0xFF], index: index, length: 1);

  /// CID 8: reads `.RD_XX` and replaces the stack.
  Future<RenderReply> load(int index) =>
      _send(RenderCid.load, payload: [index & 0xFF], index: index, length: 1);

  // ---- a buffer as its file ----

  /// Writes an archive's `.RD_XX` (or any `length u16 | buffer` image) onto buffer [index].
  ///
  /// Three steps and no fourth: `Create` allocates the buffer, the bytes go in as ONE write, and
  /// `Save` writes `.RD_XX` so the stack survives a power cut - which is what makes a FRESH device
  /// draw the same picture as the one the archive came from. The file's own length header must
  /// agree with the bytes present ([decodeRenderFile]), because a `Save` that wrote a header
  /// disagreeing with its bytes would produce a stack the next `Load` refuses.
  Future<RenderRestore> restoreBuffer(int index, List<int> fileBytes) async {
    final file = decodeRenderFile(fileBytes);
    if (!file.ok) {
      return RenderRestore(index: index, fault: file.fault);
    }
    var requests = 0;
    final created = await create(index);
    requests++;
    if (!created.carriedOut) {
      return RenderRestore(
        index: index,
        refusal: created.refusal,
        fault: created.fault,
        requests: requests,
      );
    }
    final buffer = file.buffer!;
    if (buffer.isNotEmpty) {
      final written = await write(index, bytes: buffer);
      requests += (buffer.length / renderWriteContentMax).ceil();
      if (!written.carriedOut) {
        return RenderRestore(
          index: index,
          refusal: written.refusal,
          fault: written.fault,
          requests: requests,
        );
      }
    }
    final saved = await save(index);
    requests++;
    if (!saved.carriedOut) {
      return RenderRestore(
        index: index,
        refusal: saved.refusal,
        fault: saved.fault,
        requests: requests,
      );
    }
    return RenderRestore(index: index, length: buffer.length, requests: requests);
  }

  void _noteAbsentPacket() => AppDiagnostics.log(
    'render',
    'dev ${idToString(deviceId)}: an instruction wider than one packet cannot '
        'be pushed ($renderPushContentMax byte(s) per request)',
  );
}
