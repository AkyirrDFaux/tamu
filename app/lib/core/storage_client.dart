/// Storage service client (Docs/Services/Storage.md): file table access and
/// file create/delete/resize/rename/read/write.
library;

import 'dart:async';
import 'dart:typed_data';

import 'device_capabilities.dart';
import 'diagnostics.dart';
import 'protocol.dart';
import 'request_channel.dart';
import 'request_gate.dart';
import 'service_request.dart';
import 'types.dart';

/// The single file-name normalizer: strips only the 8-byte wire padding (trailing
/// spaces or, from older renames, NULs), never interior characters, so a stored name
/// such as `A B` survives intact.
String normalizeFileName(String name) {
  var end = name.length;
  while (end > 0) {
    final c = name.codeUnitAt(end - 1);
    if (c == 0x20 || c == 0x00) {
      end--;
    } else {
      break;
    }
  }
  return name.substring(0, end);
}

/// One file table record (FileRecord: Offset u32 | Filesize u32 | Name 8 bytes).
class FileRecord {
  /// The record's position among the records the parse RETURNED, so a dropped
  /// invalidated record does not consume an index and the first returned record is 0.
  final int index;

  /// The record's own 16-byte slot in the table (0 = the table's own entry), which is
  /// what a table view numbers its rows with. It does NOT renumber when a record is
  /// dropped, so a listing can show the gap an invalidated record left behind.
  final int slot;

  final int offset;
  final int size;
  final String name;

  /// The table zeroed this record's offset: a rename, delete or table move superseded it.
  /// Only produced with `includeInvalidated` - see [StorageClient.parseFileTable].
  final bool invalidated;

  FileRecord({
    required this.index,
    required this.slot,
    required this.offset,
    required this.size,
    required this.name,
    this.invalidated = false,
  });

  bool get isFiletable => slot == 0;
}

/// One file reply placed by fragment index (see [StorageClient.placeFragments]).
class PlacedFile {
  /// The file's bytes, from offset 0 up to the first missing fragment.
  final List<int> bytes;

  /// How many fragments the prefix covers (1 for a single-packet reply).
  final int fragmentsUsed;

  /// How many gaps the reply had after the prefix - the bytes that are NOT in [bytes].
  final int holes;

  /// The fragment index the placed run began at: 0 for a whole-file reply, the range's own index
  /// for a read that resumed at an offset.
  final int startIndex;

  /// The file's whole fragment count as the reply declared it (0 for a single-packet reply).
  final int total;

  const PlacedFile({
    required this.bytes,
    required this.fragmentsUsed,
    required this.holes,
    this.startIndex = 0,
    this.total = 0,
  });
}

/// Why a whole-file read produced no bytes.
///
/// The three cases are NOT the same thing and must never be collapsed into one (Akyirr,
/// 2026-11-05: "the app must process it correctly no matter what ... never present a failure as
/// data"). A page that renders [absent] as an error nags about a device that simply holds no such
/// file; a page that renders [partial] or [failed] as an empty list claims the device holds
/// nothing, which is worse than an error because it reads as device state.
enum FileReadFault {
  /// The device answered FAIL for the name, with no bytes at all: it holds no such file. This is
  /// DATA - an empty listing - so the read is NOT re-requested. The firmware's answer to a read of
  /// a name its file table does not carry (`Core/Services/Storage.h`, `BeginRead`).
  absent('the device holds no such file'),

  /// The file exists but the reply lost a fragment or its STOP frame, or came up short of the
  /// record's size. The bytes that arrived are never decoded as if they were the file.
  partial('the reply was incomplete'),

  /// Nothing usable came back: no link, no answer, or an answer this read could not use.
  failed('the read failed');

  const FileReadFault(this.label);

  /// The one wording a log line and a page both use for this case.
  final String label;
}

/// Why a read produced no bytes, named so that each case gets its own answer.
///
/// These are not interchangeable even though every one of them ends a read. A **queue timeout**
/// means not one frame went out - the device was never asked, so nothing about the device is
/// known and re-sending only spends the queue bound again. A **fragment hole** means the device
/// answered and the link dropped part of the answer: asking again from the first missing byte is
/// the right move, and asking for the whole file again is what used to make one lost fragment
/// cost the entire body. A **missing STOP** means every fragment of the range arrived and only
/// the terminator did not, so the answer is to ask for the LAST fragment, not the missing middle.
/// A **no link** read never reached a device at all (unplugged, out of range).
enum ReadFailure {
  /// The link never gave the read a turn (`RequestQueueTimeout`): nothing was sent, so the
  /// device was never asked. Answer: let the link drain, or find what is holding every slot.
  queueTimeout('queue timeout'),

  /// The request went out and the reply arrived with a fragment missing: the device sent the
  /// range and the link dropped part of it. Answer: re-request from the first missing byte.
  fragmentHole('fragment hole'),

  /// Every fragment of the reply arrived but the stream ended without its STOP frame. Answer:
  /// ask for the last fragment again - the bytes are in hand, the terminator is not.
  stopMissing('stop missing'),

  /// There is no link to the device: it was unplugged, went out of range, or never answered one.
  /// Answer: reconnect; re-sending would only wait for the same absence.
  noLink('no link'),

  /// The request was sent and nothing came back within its deadline.
  noReply('no reply'),

  /// The reply was gap-free and STOP-terminated, yet shorter than the file the table records.
  /// Nothing a fragment offset can recover: the device holds less than the record says.
  shortBody('short body'),

  /// The device answered FAIL - for a resume offset at or past the end of the file, a refusal of
  /// the offset rather than a lost read.
  refused('refused');

  const ReadFailure(this.label);

  /// The word a log line and a page use for this kind.
  final String label;
}

/// Why a bounded WRITE (an opened CID-6 stream) did not land, named so each case gets its own
/// answer - for the same reason [ReadFailure] exists.
enum WriteFailure {
  /// The device does not state [Capability.storageRange], so it has no OPEN packet: its only write
  /// stream starts at byte 0 and runs to the file's own end. A bounded write cannot name its range
  /// there, so nothing is sent. The whole-file writer ([StorageClient.writeFile]) is that path.
  noRangeForm('no range form'),

  /// There is no link to the device (unplugged, out of range). Not retried.
  noLink('no link'),

  /// The link never gave a packet a turn: nothing was sent, so the device was never asked.
  queueTimeout('queue timeout'),

  /// A packet was sent and nothing came back within its deadline. A fragment is idempotent at the
  /// device (a re-sent sequence is acknowledged again, not written twice), so this one is retried.
  noReply('no reply'),

  /// The device answered FLAG_FAIL: the file is missing, the offset is past its end, another
  /// stream is still unfinished, or the fragment was out of order.
  refused('refused'),

  /// The device acknowledged a sequence this write had not reached, so it is at a different byte
  /// of the stream and continuing would write the rest at the wrong offset.
  unacked('unacknowledged'),

  /// The range was opened and only part of it was written before a fragment failed; whatever was
  /// written stays inside the range (that bound holds on the device), but the range is neither the
  /// old bytes nor the new ones.
  partial('partially written');

  const WriteFailure(this.label);

  /// The word a log line and a page use for this kind.
  final String label;
}

/// One bounded write's outcome: the range it named and how far it got.
class FileWriteResult {
  /// The file as asked for (unpadded).
  final String name;

  /// The content byte the range began at.
  final int offset;

  /// How many bytes the open packet declared, and therefore the whole of what this write may
  /// touch. Zero for a refusal that never reached the device.
  final int length;

  /// Null when the range was written.
  final WriteFailure? failure;

  /// One sentence: what failed and where, or null when the range landed. A page shows this
  /// instead of claiming a write that only half happened.
  final String? detail;

  /// How many fragments the range took.
  final int fragments;

  /// How many CID-6 packets were sent (the open included).
  final int sends;

  const FileWriteResult({
    required this.name,
    required this.offset,
    required this.length,
    this.failure,
    this.detail,
    this.fragments = 0,
    this.sends = 0,
  });

  bool get ok => failure == null;

  @override
  String toString() => ok
      ? 'FileWriteResult("$name", $length byte(s) at $offset, $sends send(s))'
      : 'FileWriteResult("$name", $length byte(s) at $offset, '
            '${failure!.name}: $detail)';
}

/// One whole-file read: the bytes when the device sent them whole, otherwise WHY not.
///
/// The single result type every page reads through - the Storage list, the Scripts page's
/// available list, the Register page's Backup view and the script editor - so "what does an empty
/// answer mean" is answered in one place instead of once per page.
class FileRead {
  /// The file name as asked for (unpadded).
  final String name;

  /// The whole file, or null when [fault] says why not.
  final List<int>? bytes;

  /// Null only when [bytes] is set.
  final FileReadFault? fault;

  /// Which failure it was, named (see [ReadFailure]). Null when the read produced bytes, or for
  /// the device's own "no such file" answer - that is data, not a failure.
  final ReadFailure? failure;

  /// One sentence a page can show: what failed, naming the file and - for a [FileReadFault.partial]
  /// reply - the fragment index that never arrived. Null when the read is whole.
  final String? detail;

  /// How many sends the bounded re-request policy used (1 = whole first time, 0 = never sent).
  final int attempts;

  const FileRead({
    required this.name,
    this.bytes,
    this.fault,
    this.failure,
    this.detail,
    this.attempts = 0,
  });

  /// The device sent the whole file.
  bool get ok => bytes != null;

  /// The device holds no file by this name - a legitimate empty result, not a failure.
  bool get absent => fault == FileReadFault.absent;

  /// The file exists but the reply arrived incomplete; it was reported once and never decoded.
  bool get partial => fault == FileReadFault.partial;

  /// Nothing usable came back (no link, no answer, a refusal this read cannot read as "absent").
  bool get failed => fault == FileReadFault.failed;

  @override
  String toString() => ok
      ? 'FileRead("$name", ${bytes!.length} byte(s), attempt $attempts)'
      : 'FileRead("$name", ${fault!.name}: $detail)';
}

/// The file table, read through the same policy as [FileRead]: the records when the `.TABLE` file
/// arrived whole, otherwise which of the three cases it was - an absent table (a device with no
/// filesystem is an empty directory) or a read that failed / came back partial.
class FileTableRead {
  /// Every live record, or null when [fault] says why not.
  final List<FileRecord>? records;
  final FileReadFault? fault;

  /// Which failure it was, named (see [ReadFailure]); null when the records arrived or the table
  /// is legitimately absent.
  final ReadFailure? failure;

  /// One sentence a page can show (which file, which fragment if the reply was short).
  final String? detail;

  /// How many sends the bounded re-request policy used.
  final int attempts;

  const FileTableRead({
    this.records,
    this.fault,
    this.failure,
    this.detail,
    this.attempts = 0,
  });

  bool get ok => records != null;
  bool get absent => fault == FileReadFault.absent;
  bool get partial => fault == FileReadFault.partial;
  bool get failed => fault == FileReadFault.failed;

  /// The records, or an empty list for a legitimately absent table. A failed or partial read
  /// returns an empty list here only if the caller ignored [fault] - the named getter is the
  /// honest one.
  List<FileRecord> get recordsOrEmpty => records ?? const <FileRecord>[];
}

/// How far one opened write range got: the failure (null when the range landed), the sentence that
/// says where it stopped, and the counts a log line quotes.
typedef _WriteRun = ({
  WriteFailure? failure,
  String? detail,
  int fragments,
  int sends,
});

class StorageClient {
  final int deviceId;

  /// The target's capability bits when the caller already has them (a test, a sweep that just
  /// read the identity). Null means "ask the app's device database" through
  /// `deviceCapabilitiesOf` - the database is Flutter-bound and this library is not, so the one
  /// fact crosses that seam (`core/device_capabilities.dart`). The sweep that fills it runs on
  /// connect, so a live device is known before any file is read.
  final int? _statedCapabilities;

  StorageClient({required this.deviceId, int? capabilities})
    : _statedCapabilities = capabilities;

  /// The device's capability bits (firmware `Enums.h`), or 0 when the device is not known yet.
  int get capabilities =>
      _statedCapabilities ?? deviceCapabilitiesOf(deviceId);

  /// True when the device STATES the storage range form (Docs/Services/Storage.md: "A device
  /// states whether it carries this form in its capabilities"). A requester that does not find
  /// that statement must read from offset 0 with the whole-file request, never assume the range
  /// form - an older device would read our `Offset`/`Length` as nothing and stream from 0.
  bool get hasStorageRange => capabilities & Capability.storageRange != 0;

  /// The first failure of this client's requests since the caller last cleared it, so a caller that
  /// must report WHY a file write did not land can say what the device answered (see
  /// [RequestTrace]).
  final RequestTrace trace = RequestTrace();

  Future<List<int>?> _request(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
    bool requestFrag = false,
    bool startFrame = true,
  }) => serviceRequest(
    deviceId,
    ServiceType.storage,
    cid,
    payload: payload,
    timeout: timeout,
    // Mutating ops (create/resize/delete) trigger flash erases on slow nodes and can
    // legitimately exceed the default transaction timeout.
    defaultTimeout: const Duration(seconds: 6),
    requestFrag: requestFrag,
    startFrame: startFrame,
    tag: 'storage',
    trace: trace,
  );

  /// The firmware answers status commands with the packet success/fail flags instead of a
  /// payload, so the outcome is in the frame rather than the bytes.
  Future<bool> _status(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
    bool requestFrag = false,
  }) async {
    final link = requestChannel;
    if (link == null) {
      AppDiagnostics.log('storage', 'no link');
      trace.record(
        RequestFault(
          kind: RequestFaultKind.noLink,
          deviceId: deviceId,
          service: ServiceType.storage,
          cid: cid,
        ),
      );
      return false;
    }
    try {
      final response = await link.requestWithFlags(
        deviceId,
        ServiceType.storage,
        cid,
        payload: payload,
        timeout: timeout ?? const Duration(seconds: 6),
        requestFrag: requestFrag,
      );
      // A FAIL is the device saying no to this command; the flag is the only status it sends.
      if (response.fail) {
        trace.refused(
          deviceId,
          service: ServiceType.storage,
          cid: cid,
          payload: response.payload,
        );
      }
      return response.success;
    } on RequestQueueTimeout catch (error) {
      // The link held every slot for the whole queue bound, so this command was never sent. That
      // is not a device verdict: the device was never asked (see [RequestQueueTimeout]).
      AppDiagnostics.log(
        'storage',
        'request $cid not sent - the link is busy: $error',
      );
      trace.record(
        RequestFault(
          kind: RequestFaultKind.busy,
          deviceId: deviceId,
          service: ServiceType.storage,
          cid: cid,
          detail: '$error',
        ),
      );
      return false;
    } catch (error) {
      AppDiagnostics.log('storage', 'request failed: $error');
      trace.record(
        RequestFault(
          kind: RequestFaultKind.noReply,
          deviceId: deviceId,
          service: ServiceType.storage,
          cid: cid,
          detail: '$error',
        ),
      );
      return false;
    }
  }

  static const nameLength = 8;

  /// The documented "maximum 64 byte stream fragment" content cap (Docs/Services/Storage.md).
  static const fragmentContentMax = 64;

  /// Pads/truncates a file name to the wire format (8 bytes, null padded).
  static Uint8List padName(String name) {
    final bytes = Uint8List(nameLength)..fillRange(0, nameLength, 0x00);
    final raw = name.codeUnits;
    for (var i = 0; i < nameLength && i < raw.length; i++) {
      bytes[i] = raw[i] & 0xFF;
    }
    return bytes;
  }

  static String unpadName(List<int> bytes) =>
      normalizeFileName(String.fromCharCodes(bytes.take(nameLength)));

  /// Strips the per-fragment name echo from a reassembled CID-5 stream (B12). Every fragment
  /// is [name (8)][content, at most fragmentContentMax] and the reassembly layer already
  /// removed the 4-byte frag info, so the groups are walked from the front (each fragment but
  /// the last is full).
  static List<int> stripFragmentNames(List<int> reply) {
    final out = <int>[];
    var pos = 0;
    while (pos + nameLength <= reply.length) {
      pos += nameLength; // drop this fragment's name echo
      final end = (pos + fragmentContentMax > reply.length)
          ? reply.length
          : pos + fragmentContentMax;
      out.addAll(reply.sublist(pos, end));
      pos = end;
    }
    return out;
  }

  /// Reads the file table by reading the ".TABLE  " file directly (CID 5), through the shared
  /// whole-file reader, and returns the records or the reason there are none.
  ///
  /// The file table is self-describing: the first entry points to itself with its size.
  ///
  /// The read is sent tolerantly ([TolerantRequestChannel.requestTolerant]) so a reply that lost
  /// fragments still ARRIVES - the core answers this file as a 16 kB stream of 256 fragments and
  /// over BLE its transmit ring drops whole frames (measured on the rig: 218-223 of 256 and no
  /// STOP frame). A partial stream is never decoded here: [readFileTableResult] sees the gap, logs
  /// the hole's index and RE-REQUESTS the whole file (see [_readWhole], [readAttempts] sends in
  /// total). A truncated table parsed from a prefix would show 32 of N files as if it were the
  /// device's directory, which is worse than an error (Akyirr, 2026-11-04: "the app must process
  /// it correctly no matter what").
  ///
  /// Three outcomes, kept apart: [FileTableRead.records] (whole), [FileTableRead.absent] (the
  /// device holds no `.TABLE` file, which is an empty filesystem and renders as an empty list), and
  /// [FileTableRead.failed] / [FileTableRead.partial] (an error with the reason in
  /// [FileTableRead.detail], never an empty list). [FileTableRead.failure] names which failure it
  /// was, so a queue timeout and a lost fragment are not reported as the same thing.
  Future<FileTableRead> readFileTableResult({
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    const tableName = '.TABLE  ';
    final read = await _readWhole(
      tableName,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
    if (read.kind == FileReadFault.absent) {
      final detail =
          'The device holds no file table: it reports an empty filesystem.';
      AppDiagnostics.log(
        'storage',
        'file table: ${FileReadFault.absent.label} '
            '($lastReadAttempts send(s), not retried)',
      );
      return FileTableRead(
        fault: FileReadFault.absent,
        detail: detail,
        attempts: lastReadAttempts,
      );
    }
    if (read.fault != null) {
      final failure = read.failure ?? ReadFailure.noReply;
      _recordReadFault(read, cid: 5, detail: read.fault!);
      lastReadError =
          'The device could not send its file table (${failure.label}): ${read.fault}. '
          'It was asked $lastReadAttempts time(s). '
          'Try again, or move closer if the link is Bluetooth.';
      AppDiagnostics.log(
        'storage',
        'file table: FAILED (${read.kind?.label ?? FileReadFault.failed.label}, '
            '${failure.label}) - ${lastReadError!}',
      );
      return FileTableRead(
        fault: read.kind ?? FileReadFault.failed,
        failure: failure,
        detail: lastReadError,
        attempts: lastReadAttempts,
      );
    }
    final contents = read.placed!.bytes;
    final records = parseFileTable(contents);
    AppDiagnostics.log(
      'storage',
      'file table: ${records.length} record(s) from '
          '${read.placed!.fragmentsUsed} fragment(s), '
          '${contents.length} byte(s), attempt $lastReadAttempts/$readAttempts',
    );
    return FileTableRead(records: records, attempts: lastReadAttempts);
  }

  /// The records, or null for BOTH an absent table and a failed read.
  ///
  /// Kept for the callers whose answer to "no table" and "unreadable table" is the same abort
  /// (the restore's snapshot sweeps, the CLI tools). A PAGE must use [readFileTableResult]:
  /// rendering a failed read as "there is nothing here" is the defect this card fixed.
  Future<List<FileRecord>?> readFileTable() async =>
      (await readFileTableResult()).records;

  /// Storage CID 5 for one file name, from content byte [fromOffset].
  ///
  /// Two shapes on the wire, both from Docs/Services/Storage.md ("File Ranges and Streams"):
  ///
  ///   * 8 B, `[Name]` - the older whole-file read. Offset 0, length to the end, and the reply
  ///     keeps the 8-byte name echo. This is what a device that does not state
  ///     [Capability.storageRange] is sent, and what a first read of any file is sent.
  ///   * 16 B, `[Name][Offset u32][Length u32]` - the range form, sent only to a device that
  ///     states the capability. The caller names the bytes still NEEDED ([remaining]), so the
  ///     request asks for exactly the tail it does not hold: not the whole file, and not "the rest
  ///     of the file" when the file table already says how long the tail is. The reply carries NO
  ///     name: the stream's fragments are `[frag info][content]`, indexed by the FILE's own
  ///     fragment numbering, so a resume's first fragment is e.g. 40 of 73 and merges by index.
  ///
  /// [rangeForm] is the caller's statement that this device carries the 16-byte form; it is false
  /// for a whole-file request even on a capable device, so a first read stays byte-identical to
  /// what every device already serves.
  ///
  /// The app's connection implements [TolerantRequestChannel], which is what lets a 16 kB reply
  /// arrive at all when the link drops fragments, and it hands back the packet's SUCCESS/FAIL
  /// flags - the device answers a name its file table does not carry with FLAG_FAIL and no
  /// payload, which is how [FileReadFault.absent] is told from a failed read.
  ///
  /// Any other channel gets the plain request, whose reply is one unfragmented payload (or
  /// throws, which the retry loop treats as a failed attempt). That form carries no flags, so an
  /// EMPTY reply is read as the same answer: the device has no bytes for this name. (The app's
  /// live link never takes this path; it is the CLI tools and the test fakes.)
  Future<PacketResponse> _readFileReply(
    RequestChannel channel,
    String name, {
    int fromOffset = 0,
    int remaining = 0,
    bool rangeForm = false,
    void Function(int received, int total)? onProgress,
  }) async {
    final request = <int>[
      ...padName(name),
      if (rangeForm && fromOffset > 0) ...[
        ...uint32ToBytes(fromOffset),
        // The bytes still needed, not the whole tail: the recovery is named by one range, and a
        // request that asks for "the rest of the file" would re-send fragments already in hand.
        ...uint32ToBytes(remaining),
      ],
    ];
    // A long reply is a fragment stream: when the channel can say how many fragments the device
    // declared and how many have arrived, publish that while the reply is still being reassembled
    // (a 16 kB `.TABLE` is 256 fragments over BLE). Only this read's own reply counts - the
    // channel is shared with the roster pings and the subscribe traffic around it.
    StreamSubscription<ReplyStreamProgress>? progress;
    if (onProgress != null && channel is ProgressReportingChannel) {
      progress = (channel as ProgressReportingChannel).streamProgress.listen((
        event,
      ) {
        if (event.deviceId != deviceId) return;
        if (event.service != ServiceType.storage || event.cid != 5) return;
        onProgress(event.received, event.total);
      });
    }
    try {
      if (channel is TolerantRequestChannel) {
        return await channel.requestTolerant(
          deviceId,
          ServiceType.storage,
          5,
          payload: request,
          timeout: const Duration(seconds: 10),
        );
      }
      final payload = await channel.request(
        deviceId,
        ServiceType.storage,
        5,
        payload: request,
        timeout: const Duration(seconds: 10),
      );
      if (payload.isEmpty) {
        return const PacketResponse(payload: [], success: false, fail: true);
      }
      return PacketResponse(payload: payload, success: true, fail: false);
    } finally {
      await progress?.cancel();
    }
  }

  /// How many times ONE RANGE of a whole-file read is sent before it is given up on: the first
  /// send plus two re-sends, [readRetryBackoff] apart.
  ///
  /// A range, not a file. Storage CID 5 takes a content offset (firmware `559a340`), so a
  /// re-request is no longer the whole file: it starts at the first byte this read has not
  /// received, and every attempt that brings NEW fragments starts a new range with a fresh
  /// budget. That is what keeps one lost fragment in a 4639 B body (a 145-fragment file, 73
  /// fragments now that a fragment is 64 bytes of content) from costing all 145 bytes of it,
  /// while a range that keeps coming back with the same hole is still bounded.
  static const int readAttempts = 3;

  /// The most sends one whole-file read may make in total, however many ranges it walks.
  ///
  /// [readAttempts] bounds a RANGE; this bounds the read. A file whose fragments keep being
  /// dropped would otherwise spend three sends per fragment - 219 sends for a 4639 B body - and
  /// a page would sit on the spinner for minutes.
  static const int readMaxSends = 12;

  /// The pause before each re-send of the same range; [readAttempts] - 1 entries. Short, because
  /// the failure it recovers from is a lost frame on a link that is otherwise up.
  static const List<Duration> readRetryBackoff = [
    Duration(milliseconds: 200),
    Duration(milliseconds: 600),
  ];

  /// Reads one file whole, with the recovery policy.
  ///
  /// The read walks the file in RANGES. Every attempt asks from the first content byte not yet
  /// in hand ([_readFileReply]'s `fromOffset`), and the bytes it brings are merged by the file's
  /// own fragment index, so a hole anywhere in the file costs that fragment and not the file.
  /// Which kind the attempt ended in decides what happens next ([ReadFailure]):
  ///
  ///   * `fragmentHole` - the reply carried the range but the link lost a fragment. Re-request
  ///     from that fragment's first byte.
  ///   * `stopMissing` - every fragment of the range arrived and the STOP frame did not. Ask for
  ///     the file's LAST fragment again: the bytes are in hand, the terminator is not.
  ///   * `noReply` - the send threw and nothing was placed. Re-send the same range.
  ///   * `noLink` - the link is gone (unplugged mid-read). Reported as its own kind, not as a
  ///     device that did not answer; the link's state is checked, not guessed.
  ///   * `queueTimeout` - the link never gave the read a turn, so nothing was sent. The read ends
  ///     here: re-sending spends the whole queue bound again for a queue that is still held.
  ///   * `shortBody` / `refused` - gap-free but shorter than the record, or the device refused the
  ///     resume offset. Nothing a fragment offset recovers; reported.
  ///
  /// An old firmware (or a bus-only node) has no offset form: it ignores the 4 bytes after the
  /// name and streams from fragment 0, which the reply's own first index shows. That is answered
  /// by ONE whole-file re-request - never a loop of them - and the log says so.
  ///
  /// Nothing here waits forever: every attempt is bounded by the request timeout, a stream that
  /// stops is closed by the stream watchdog, [readAttempts] bounds a range, [readMaxSends] bounds
  /// the read.
  Future<
    ({
      PacketResponse? reply,
      PlacedFile? placed,
      String? fault,
      FileReadFault? kind,
      ReadFailure? failure,
      bool busy,
    })
  >
  _readWhole(
    String name, {
    int? size,
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    lastReadAttempts = 0;
    lastReadError = null;
    lastReadFailure = null;
    final channel = requestChannel;
    // A read that cannot go out is not retried: there is no link, and three timeouts would only
    // make the screen wait longer for the same sentence. (A link that DROPS mid-read is a failed
    // attempt like any other - the request throws, and the kind is read from the link's state.)
    if (channel == null || !channel.isConnected) {
      lastReadFailure = ReadFailure.noLink;
      return (
        reply: null,
        placed: null,
        fault: 'there is no link to the device',
        kind: FileReadFault.failed,
        failure: ReadFailure.noLink,
        busy: false,
      );
    }
    final assembly = _ReadAssembly();
    // Whether this device carries the 16-byte range form at all, read ONCE per read: a device's
    // capabilities do not change mid-read, and a read that flipped form halfway would be a bug.
    final rangeForm = hasStorageRange;
    if (!rangeForm) _noteNoRangeForm();
    PacketResponse? reply;
    String? fault;
    FileReadFault? kind;
    ReadFailure? failure;
    var sends = 0;
    var rangeStart = 0;
    var rangeAttempts = 0;
    var fallbackUsed = false;
    var wholeFallback = false;
    var wholeAttempt = false;

    while (true) {
      // A cancelled read sends nothing further: the page has stopped waiting and the user asked it
      // to stop, so only the attempt already in flight can still land.
      if (isCancelled?.call() ?? false) {
        return (
          reply: reply,
          placed: null,
          fault: 'the read was cancelled',
          kind: FileReadFault.failed,
          failure: null,
          busy: false,
        );
      }
      var offset = assembly.resumeOffset;
      if (offset == null) {
        // Nothing left to ask for. Either the file is whole, or it is gap-free but shorter than
        // the record says - which no offset can recover.
        if (!assembly.isWhole(size)) {
          fault =
              'only ${assembly.bytes.length} of $size byte(s) arrived '
              '(${assembly.fragments} gap-free fragment(s))';
          kind = FileReadFault.partial;
          failure = ReadFailure.shortBody;
        }
        break;
      }
      if (wholeFallback) {
        // The one whole-file re-request an old firmware gets.
        offset = 0;
        wholeFallback = false;
        wholeAttempt = true;
      } else if (!rangeForm && offset > 0) {
        // The device does not state the range form, so a request that carries an offset is not
        // one it knows: its only read is the whole file. The card's rule is ONE such re-request -
        // and it is said out loud, because this read just paid for the whole file to recover a
        // fragment. If that re-request is short too, the wholeAttempt branch below reports it
        // (one re-request, never a loop of them).
        AppDiagnostics.log(
          'storage',
          'read "$name": the device does not state the range form '
              '(capabilities 0x${capabilities.toRadixString(16)}), so byte $offset '
              'cannot be resumed from - re-requesting the whole file once',
        );
        offset = 0;
        wholeAttempt = true;
      }
      if (offset != rangeStart) {
        // A new range: its own budget, per the policy above.
        rangeStart = offset;
        rangeAttempts = 0;
      }
      if (rangeAttempts >= readAttempts || sends >= readMaxSends) {
        // The budget for this range is spent. A reply that was whole for its own range but left
        // the file short is still a hole: name where the read could not get past.
        if (fault == null) {
          final hole = assembly.firstMissing;
          fault =
              'the read could not get past byte $offset - ${assembly.summary()}'
              '${hole == null ? '' : '; fragment $hole never arrived'}';
          kind = FileReadFault.partial;
          failure = hole == null
              ? ReadFailure.stopMissing
              : ReadFailure.fragmentHole;
        }
        AppDiagnostics.log(
          'storage',
          'read "$name": giving up at byte $offset after $rangeAttempts of '
              '$readAttempts send(s) for this range ($sends send(s) in total) - '
              '${failure?.label ?? 'no usable reply'}: $fault',
        );
        break;
      }
      if (rangeAttempts > 0) {
        final index = rangeAttempts - 1 < readRetryBackoff.length
            ? rangeAttempts - 1
            : readRetryBackoff.length - 1;
        await Future<void>.delayed(readRetryBackoff[index]);
        if (isCancelled?.call() ?? false) {
          return (
            reply: reply,
            placed: null,
            fault: 'the read was cancelled',
            kind: FileReadFault.failed,
            failure: null,
            busy: false,
          );
        }
      }
      rangeAttempts++;
      sends++;
      lastReadAttempts = sends;
      reply = null;
      fault = null;
      kind = null;
      failure = null;
      if (sends > 1) {
        // The line this policy exists for: which byte the re-request starts at, never 0 while a
        // hole is open - and the range it names is the bytes still needed, not the whole tail.
        AppDiagnostics.log(
          'storage',
          'read "$name": re-requesting from byte $offset, '
              'length ${_remainingBytes(offset, size)} '
              '(fragment ${offset ~/ fragmentContentMax} of the file) after '
              '${assembly.summary()}',
        );
      }
      // True for the send that carries the one whole-file re-request an old firmware gets, so its
      // reply can be judged as that and not as another range.
      final wholeReplyAttempt = wholeAttempt;
      wholeAttempt = false;
      try {
        reply = await _readFileReply(
          channel,
          name,
          fromOffset: offset,
          remaining: _remainingBytes(offset, size),
          rangeForm: rangeForm,
          onProgress: onProgress,
        );
      } on RequestQueueTimeout catch (error) {
        // The link never gave this read a turn, so the device was never asked. Re-sending costs
        // the whole queue bound again (5 s) for a queue that is still held by whatever was ahead
        // of it, so the read ends here and says which of the two things happened: a busy link,
        // not a device that did not answer.
        AppDiagnostics.log(
          'storage',
          'read "$name": queue timeout at byte $offset - nothing was sent: $error',
        );
        lastReadFailure = ReadFailure.queueTimeout;
        return (
          reply: null,
          placed: null,
          fault:
              'the link was busy holding other requests (${error.inFlight} of '
              '${error.limit} slots taken, nothing came free in '
              '${error.waited.inMilliseconds} ms), so this read was never sent',
          kind: FileReadFault.failed,
          failure: ReadFailure.queueTimeout,
          busy: true,
        );
      } catch (error) {
        // The send threw. A link that is GONE is its own kind and is NOT retried: an unplugged
        // device will not come back inside the backoff, so three sends would only add a second of
        // waiting to the same sentence. A link that is still up and simply did not answer is
        // retried like any other failed attempt.
        final up = channel.isConnected;
        if (!up) {
          lastReadFailure = ReadFailure.noLink;
          fault = 'the device is no longer on the link ($error)';
          AppDiagnostics.log(
            'storage',
            'read "$name": the link went away at byte $offset '
                '(${ReadFailure.noLink.label}) - not retried: $error',
          );
          return (
            reply: reply,
            placed: null,
            fault: fault,
            kind: FileReadFault.failed,
            failure: ReadFailure.noLink,
            busy: false,
          );
        }
        failure = ReadFailure.noReply;
        fault = 'the device did not answer ($error)';
        kind = FileReadFault.failed;
        AppDiagnostics.log(
          'storage',
          'read "$name": the request for byte $offset failed '
              '(${failure.label}) - $fault',
        );
        continue;
      }
      final r = reply;
      final rangeReply = r.chunks.isNotEmpty;
      final gap = r.gap;
      // The range form's fragments carry no name; the older whole-file form echoes it in every
      // fragment. The reply itself says which it is (see [_replyEchoesName]).
      final askedRange = rangeForm && offset > 0;
      final echoes = _replyEchoesName(
        r,
        rangeAsked: askedRange,
        answeredFromZero: askedRange && rangeReply && r.chunks.first.index == 0,
      );
      if (rangeReply || r.payload.isNotEmpty) {
        assembly.add(r, echo: echoes, askedFrom: offset ~/ fragmentContentMax);
      }
      // A range reply may have closed the file outright - most obviously when the device ignored
      // the offset and streamed the whole file. Then nothing is reported and nothing is retried:
      // the bytes in hand are the file, whatever the request asked for.
      final finished = assembly.resumeOffset == null && assembly.isWhole(size);

      // An old firmware has no offset form: it ignores the 4 bytes after the name and streams the
      // whole file from fragment 0. The reply's own first index says so - a range reply to a
      // non-zero offset can never legitimately begin at the file's first fragment.
      if (!finished && offset > 0 && rangeReply && r.chunks.first.index == 0) {
        final asked = offset ~/ fragmentContentMax;
        if (fallbackUsed) {
          fault =
              'the device answered the request for byte $offset from fragment 0 '
              'again - it does not carry the range form it states'
              '${gap == null ? '' : '; ${gap.message}'}';
          kind = FileReadFault.partial;
          failure = ReadFailure.fragmentHole;
          AppDiagnostics.log('storage', 'read "$name": $fault');
          break;
        }
        fallbackUsed = true;
        wholeFallback = true;
        AppDiagnostics.log(
          'storage',
          'read "$name": the device answered the request for byte $offset '
              '(fragment $asked) from fragment 0 - it has no offset form; '
              're-requesting the whole file once',
        );
        continue;
      }

      if (finished) {
        // Whole: the loop's next turn finds nothing left to ask for.
      } else if (gap != null && gap.received == 0) {
        // A reply that carried NOT ONE fragment is a HEAD that was cut, not a hole in a stream:
        // nothing of the answer arrived, so asking again is the same question once the link has
        // had time to move. It shares the range's budget, like any other send.
        fault = gap.message;
        kind = FileReadFault.failed;
        failure = ReadFailure.noReply;
      } else if (gap != null) {
        // Sent, and part of it lost. The bytes that arrived are already placed by index, so the
        // next send starts at the first fragment still missing (or at the last fragment, when
        // only the STOP frame is owed).
        fault = gap.message;
        kind = FileReadFault.partial;
        failure = gap.missing.isNotEmpty
            ? ReadFailure.fragmentHole
            : ReadFailure.stopMissing;
      } else if (!r.ok && !rangeReply && r.payload.isEmpty) {
        if (offset == 0) {
          // The device's answer for a name its file table does not carry: FLAG_FAIL with no
          // payload and no fragment (firmware `Core/Services/Storage.h`, `BeginRead`). That is
          // DATA, not a lost read: the file is absent, the same answer three times over, and the
          // page renders an empty listing instead of an error.
          AppDiagnostics.log(
            'storage',
            'read "$name": ${FileReadFault.absent.label} - the device answered FAIL with no '
                'bytes (1 send, not retried)',
          );
          return (
            reply: r,
            placed: null,
            fault: null,
            kind: FileReadFault.absent,
            failure: null,
            busy: false,
          );
        }
        // A resume offset at or past the file's size is refused the same way. That is a short
        // body, never "the device holds no such file": the first send proved it has the file.
        fault =
            'the device refused to resume at byte $offset (FAIL, no bytes); '
            '${assembly.bytes.length} byte(s) are in hand';
        kind = FileReadFault.partial;
        failure = ReadFailure.refused;
      } else if (r.fail && rangeReply) {
        // A flash read that fails mid-stream still ends the stream with FLAG_FAIL under this
        // request's TRID: the fragments that did arrive are placed, and what is missing is a
        // hole like any other.
        final hole = assembly.firstMissing;
        fault = hole == null
            ? 'the device failed the read after '
                  '${assembly.fragments} of ${assembly.total} fragment(s)'
            : 'the device failed the read mid-stream: '
                  '${gap?.message ?? 'the stream ended without its STOP frame'}';
        kind = FileReadFault.partial;
        failure = hole == null
            ? ReadFailure.stopMissing
            : ReadFailure.fragmentHole;
      }
      if (wholeReplyAttempt && fault != null) {
        // The whole-file re-request an old firmware is given, and it still did not arrive whole.
        // The card's rule is one: a device with no offset form is reported, not re-read again.
        fault =
            'the device has no offset form and the whole-file re-request did not '
            'arrive whole either: $fault';
        AppDiagnostics.log(
          'storage',
          'read "$name": no offset form, and the one whole-file re-request '
              'failed too - ${failure?.label}: $fault',
        );
        break;
      }
      // Anything else is a whole reply for this range: the loop's next turn resumes at the hole,
      // or finishes the file.
    }
    if (fault == null && assembly.isWhole(size)) {
      final placed = assembly.placed(size: size);
      AppDiagnostics.log(
        'storage',
        'read "$name": complete after $sends send(s) - ${_fragmentSummary(reply!)}, '
            '${assembly.fragments} of ${assembly.total} fragment(s) in hand, '
            '${placed.bytes.length} byte(s)',
      );
      return (
        reply: reply,
        placed: placed,
        fault: null,
        kind: null,
        failure: null,
        busy: false,
      );
    }
    if (fault == null) {
      // Defensive: every break out of the loop either finishes the file or sets a fault, so this
      // is the shape a future edit would produce if it forgot one.
      fault = 'the read stopped with ${assembly.summary()}';
      kind = FileReadFault.partial;
      failure = ReadFailure.fragmentHole;
    }
    lastReadFailure = failure;
    return (
      reply: reply,
      placed: null,
      fault: fault,
      kind: kind,
      failure: failure,
      busy: false,
    );
  }

  /// Whether a CID-5 reply's fragment bodies carry the 8-byte name echo.
  ///
  /// The older whole-file form echoes the name in every fragment; the range form
  /// (Docs/Services/Storage.md "File Ranges and Streams") carries `[frag info][content]` with no
  /// name. The reply is judged on its own bytes first - an echo fragment is at most a stride of
  /// content plus 8, so a body longer than a stride can be nothing else - and only a reply that
  /// could be either is judged by the request that produced it.
  static bool _replyEchoesName(
    PacketResponse reply, {
    required bool rangeAsked,
    required bool answeredFromZero,
  }) {
    if (reply.chunks.any((c) => c.body.length > fragmentContentMax)) return true;
    if (!rangeAsked) return true; // the older whole-file form always echoes
    if (answeredFromZero) return true; // the offset was ignored: that is the older form
    return false;
  }

  /// `256 of 256 fragments, STOP received, 16384 byte(s)` - the shape a rig log quotes, so a
  /// run's fragment counts can be read against the reply they belong to.
  static String _fragmentSummary(PacketResponse reply) {
    final bytes = reply.payload.length;
    if (reply.chunks.isEmpty) return 'single packet, $bytes byte(s)';
    return '${reply.chunks.length} of ${reply.total} fragments, '
        'STOP received, $bytes byte(s)';
  }

  /// The bytes a resume from [offset] still needs: the file table's size when it knows one, and
  /// 0 - the range form's own "to the end of the file" - when it does not. Never a guess: an
  /// unknown size names the tail rather than a length taken from nothing.
  static int _remainingBytes(int offset, int? size) =>
      (size != null && size > offset) ? size - offset : 0;

  /// Says ONE line for a device that does not state the storage range form, so a log reader knows
  /// why a lost fragment costs the whole file. Once per client, not once per range: a 73-fragment
  /// read would otherwise repeat the same sentence on every resume.
  void _noteNoRangeForm() {
    if (_saidNoRangeForm) return;
    _saidNoRangeForm = true;
    AppDiagnostics.log(
      'storage',
      'dev ${idToString(deviceId)} does not state the storage range form '
      '(capabilities 0x${capabilities.toRadixString(16)}): a lost fragment costs the '
      'whole file, read from byte 0',
    );
  }

  /// Records why a read ended without data, on the client's [trace] (the restore report's reason).
  ///
  /// A read that never got a slot on the link ([RequestQueueTimeout]) is [RequestFaultKind.busy],
  /// not [RequestFaultKind.noReply]: not one frame went out, so the device was never asked. The
  /// read's own sentence already says so (`_readWhole`); this keeps the recorded KIND agreeing
  /// with it, which is what `restoreCodeText` renders.
  void _recordReadFault(
    ({
      PacketResponse? reply,
      PlacedFile? placed,
      String? fault,
      FileReadFault? kind,
      ReadFailure? failure,
      bool busy,
    })
    read, {
    required int cid,
    required String detail,
  }) {
    if (read.reply == null) {
      trace.record(
        RequestFault(
          kind: read.busy ? RequestFaultKind.busy : RequestFaultKind.noReply,
          deviceId: deviceId,
          service: ServiceType.storage,
          cid: cid,
          detail: detail,
        ),
      );
      return;
    }
    trace.unusable(
      deviceId,
      service: ServiceType.storage,
      cid: cid,
      payload: read.reply!.payload,
      detail: detail,
    );
  }

  /// The file bytes a fragmented reply carries, placed by fragment index.
  ///
  /// Each fragment is `[name echo (8)][content, at most [fragmentContentMax]]` after the 4-byte
  /// fragmentation info, and fragment `i` covers content bytes
  /// `[i * fragmentContentMax, i * fragmentContentMax + length)`. Placing by index is what makes
  /// a reply with a lost fragment measurable: the bytes after the hole keep their offsets instead
  /// of shifting left by the lost fragment's length. [bytes] stops at the first hole, so nothing
  /// is ever parsed across one; [hole index][holes] is left for the caller's log, and a whole-file
  /// read treats a non-empty [PlacedFile.holes] or a short body as a failure to be re-requested.
  PlacedFile? placeFragments(PacketResponse response) {
    final chunks = response.chunks;
    if (chunks.isEmpty) {
      // A single-packet reply: no fragmentation info, no name echo to strip.
      return PlacedFile(
        bytes: stripFragmentNames(response.payload),
        fragmentsUsed: 1,
        holes: 0,
      );
    }
    final byIndex = <int, List<int>>{};
    for (final chunk in chunks) {
      if (chunk.body.length < nameLength) continue;
      byIndex[chunk.index] = chunk.body.sublist(nameLength);
    }
    if (byIndex.isEmpty) return null;
    final out = <int>[];
    final start = byIndex.keys.reduce((a, b) => a < b ? a : b);
    var index = start;
    while (byIndex.containsKey(index)) {
      out.addAll(byIndex[index]!);
      index++;
    }
    // Every received fragment past the first gap starts a new run; the run count minus one is
    // the number of holes that were cut off.
    var runs = 0;
    var previous = -2;
    for (final i in byIndex.keys.toList()..sort()) {
      if (i > index && i != previous + 1) runs++;
      previous = i;
    }
    return PlacedFile(
      bytes: out,
      fragmentsUsed: index - start,
      holes: runs,
      startIndex: start,
      total: response.total,
    );
  }

  /// How many times the last whole-file read was sent (1 = it arrived whole first time).
  int lastReadAttempts = 0;

  /// Which kind the last whole-file read failed with, when it did (see [ReadFailure]): a queue
  /// timeout, a lost fragment, a missing STOP frame and an unplugged device need different
  /// answers, and this is where a page or a log line reads which one happened. Null when the read
  /// produced bytes or the device answered "no such file".
  ReadFailure? lastReadFailure;

  /// Why the last whole-file read did not produce a complete file, in one sentence a page can
  /// show - null when it did. A truncated reply is never rendered as data: the read resumes at the
  /// first missing byte, and only when the range budget ([readAttempts] sends) or the read's own
  /// bound ([readMaxSends]) is spent does this get a value - after which [lastReadFailure] names
  /// the kind.
  String? lastReadError;

  /// Whether this client has already said, once, that the device it reads does not state the
  /// storage range form (see [_noteNoRangeForm]).
  bool _saidNoRangeForm = false;

  /// Parses 16-byte file-table records. Unwritten entries are all 0xFF and terminate the
  /// table. A record with offset 0 is a superseded/invalidated entry (rename/delete/table
  /// moves zero the 4-byte offset but leave the size), so it is skipped - on every device,
  /// since all targets run the full multi-file filesystem now.
  ///
  /// [includeInvalidated] is the ONE way a caller asks for those superseded records too, and
  /// it is the only place the rule "is an invalidated record a row?" is decided: the Storage
  /// view's file-table page asks for them (it folds them away under a collapsible section so
  /// the view agrees with the file list instead of drowning in stale records), and every other
  /// caller takes the default and keeps the live rows only. An invalidated record comes back
  /// with [FileRecord.invalidated] set, `offset` 0, and the size and name bytes the table still
  /// holds; rendering them as "invalidated" is the page's choice, not this parser's.
  static List<FileRecord> parseFileTable(
    List<int> contents, {
    bool includeInvalidated = false,
  }) {
    final records = <FileRecord>[];
    for (var offset = 0; offset + 16 <= contents.length; offset += 16) {
      final recOffset = uint32FromBytes(contents, offset);
      final size = uint32FromBytes(contents, offset + 4);
      if (recOffset == 0xFFFFFFFF && size == 0xFFFFFFFF) break;
      final invalidated = recOffset == 0;
      if (invalidated && !includeInvalidated) continue;
      records.add(
        FileRecord(
          index: records.length,
          slot: offset ~/ 16,
          offset: recOffset,
          size: size,
          name: unpadName(contents.sublist(offset + 8)),
          invalidated: invalidated,
        ),
      );
    }
    return records;
  }

  /// Creates a file per docs 03.01 CID1
  Future<bool> createFile(String name, int size) async {
    final payload = <int>[...padName(name), ...uint32ToBytes(size)];
    return _status(1, payload: payload);
  }

  Future<bool> deleteFile(String name) async {
    return _status(2, payload: padName(name));
  }

  Future<bool> renameFile(String oldName, String newName) async {
    final payload = <int>[...padName(oldName), ...padName(newName)];
    return _status(4, payload: payload);
  }

  /// Resizes a file per Docs 03.03 CID3.
  ///
  /// On a block filesystem this is the CHEAP half of a length change: the record is appended
  /// against the file's existing data area (`StorageBlockFS.h` `ResizeFile`), where a
  /// delete+create allocates (and erases) a fresh area for the same bytes. Shrinking always
  /// works; growing only works when the free run behind the file can be extended in place, and
  /// both refuse a zero size (B11).
  ///
  /// **Deliberately UNCALLED - the reason, so nobody "finishes" this.** The owner's ruling
  /// (2026-11-12) was to route a file's length change through this command, and the saving it
  /// describes is real: measured on the real `StorageBlockFS.h` in the DAS geometry (host probe
  /// `app/.dart_tool/hermes/write_path_probe.cpp`), a length change costs **+1** record this way
  /// against **+2** the staged way. What it cannot do is carry the CONTENT. A resize only moves
  /// the record; the new bytes still have to land in the file's data area, and the CID-6 stream
  /// writes straight through `StorageFlash.Write` with nothing erased in front of it
  /// (`firmware/src/Core/Services/Storage.h`, the fragment case: `WriteActive`, `WriteName`,
  /// `WriteSeq`, `WriteOff` - no erase on `Frag.Current == 0`). Flash only programs 1s to 0s
  /// ("the target must be freshly erased", `firmware/src/Devices/DAS_v0.1/Storage.h`), so the
  /// bytes left on the device are `new & old` while the resize and every fragment answer success.
  /// Same probe, same store: `resize answered success` then
  /// `content: CORRUPT first bad byte 0: want 7E got 6C; on-flash == want&previous: YES`.
  ///
  /// Only `CreateFile` erases an area, and `ResizeFile` erases just the newly added tail pages, so
  /// [writeFile] stages every write (see there). Making this usable needs a firmware capability
  /// the app cannot invent: erase-the-file's-area / replace-in-place. Recorded as a finding for
  /// the owner in `Issues.md`, not worked around here.
  Future<bool> resizeFile(String name, int size) async {
    final payload = <int>[...padName(name), ...uint32ToBytes(size)];
    return _status(3, payload: payload);
  }

  /// Formats the whole filesystem per docs 03.00 CID0 (wipes every file).
  Future<bool> format() async {
    return _status(0);
  }

  /// Reads the whole file per docs 03.05 CID5 and says what happened.
  ///
  /// This is the ONE whole-file read every page goes through. A file is only usable when EVERY
  /// byte arrived: unlike a short status reply, a layout or a script file with a hole in the middle
  /// cannot be decoded. Which case the attempt ended in then decides what happens next (see
  /// [_readWhole]): a reply that lost a fragment, lost its STOP frame or came up short of [size]
  /// arrived INCOMPLETE and is reported after ONE send, while an attempt that produced nothing
  /// usable (the request threw, the reply carried no file bytes) is re-sent, [readAttempts] sends
  /// in all, [readRetryBackoff] apart. The result keeps the three cases apart - whole bytes, an
  /// ABSENT file (the device answered FAIL: a legitimate empty result), or a failed/partial read
  /// with the reason in [FileRead.detail] - and a partial body is never returned as data.
  Future<FileRead> readFileWhole(
    String name, {
    int? size,
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final read = await _readWhole(
      name,
      size: size,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
    if (read.kind == FileReadFault.absent) {
      return FileRead(
        name: name,
        fault: FileReadFault.absent,
        detail: 'The device holds no file "$name".',
        attempts: lastReadAttempts,
      );
    }
    if (read.fault != null) {
      final failure = read.failure ?? ReadFailure.noReply;
      _recordReadFault(read, cid: 5, detail: read.fault!);
      lastReadError =
          'Could not read "$name" (${failure.label}): ${read.fault}. '
          'It was asked $lastReadAttempts time(s); try again.';
      AppDiagnostics.log(
        'storage',
        'read "$name": FAILED (${read.kind?.label ?? FileReadFault.failed.label}, '
            '${failure.label}) - ${lastReadError!}',
      );
      return FileRead(
        name: name,
        fault: read.kind ?? FileReadFault.failed,
        failure: failure,
        detail: lastReadError,
        attempts: lastReadAttempts,
      );
    }
    var contents = read.placed!.bytes;
    if (size != null && contents.length > size) {
      contents = contents.sublist(0, size);
    }
    return FileRead(name: name, bytes: contents, attempts: lastReadAttempts);
  }

  /// The whole file's bytes, or null for BOTH an absent file and a failed read.
  ///
  /// Kept for callers whose answer to "absent" and "unreadable" is the same abort (a write that
  /// must not proceed, a download that reports "failed"). A surface that shows the three cases
  /// differently uses [readFileWhole] and reads [FileRead.fault].
  Future<List<int>?> readFile(String name, {int? size}) async =>
      (await readFileWhole(name, size: size)).bytes;

  /// Writes a whole file per docs 03.06 CID6. Stream fragments are capped at 64
  /// content bytes (docs: "maximum 64 byte stream fragment"); every fragment carries
  /// the 4-byte frag info so the device can detect out-of-order delivery.
  ///
  /// One path, and it is STAGED: the content goes into a temporary file, which is renamed over the
  /// target once the write succeeded, so a failed create or write cannot destroy the original.
  /// It costs the device's file table **two appended records** per write (create + rename), and
  /// on a DAS **an invalidated (0x00) hole is never reused**
  /// (`firmware/src/Core/Functions/StorageBlockFS.h`), so this is the cost that fills an 8-record
  /// table until a Save All is refused.
  ///
  /// The owner's ruling (2026-11-12) was to spend ONE record by changing the length with
  /// [resizeFile] (Storage CID 3) and writing into the existing file. That was implemented,
  /// measured and reverted: a resize moves the record but the bytes still have to land in the
  /// file's own, already-programmed area, and flash only programs 1s to 0s - so the write answers
  /// success and leaves `new & old` on the device. The evidence and the firmware gap it needs
  /// (an erase-the-file's-area / replace-in-place command) are recorded on [resizeFile].
  ///
  /// The stream itself is the OLDER shape - `[frag info][name][content]`, whose fragment 0 opens
  /// the stream at byte 0 (B12). That is deliberate (card t_9443bce6): it is what every firmware
  /// serves, and it leaves the device with no opened stream to be stuck in. An OPENED stream
  /// (`[Name][Offset][Length]` + name-less fragments) that is abandoned mid-range blocks the
  /// device's next open until its range completes, and the firmware has no abort for it - so the
  /// opened form is used only where the range itself is the point, by [writeFileRange].
  Future<bool> writeFile(String name, List<int> bytes) =>
      _stageAndSwap(name, bytes);

  /// How many times ONE fragment of an opened write is sent before the write is given up on: a
  /// fragment is idempotent at the device (a re-sent sequence is acknowledged again and not
  /// written a second time), so a lost acknowledgement costs one re-send, not the range.
  static const int writeFragmentAttempts = 3;

  /// The pause before a write fragment's re-send. Short: the failure it recovers from is a lost
  /// acknowledgement on a link that is otherwise up.
  static const Duration writeRetryBackoff = Duration(milliseconds: 200);

  /// Writes [bytes] into [name] at content byte [offset], and touches no byte outside that range.
  ///
  /// This is the RANGE form of a write (Docs/Services/Storage.md, "File Ranges and Streams"): the
  /// first packet OPENS the stream and is `[Name 8][Offset u32][Length u32]` with no fragment
  /// information and no content, and every packet after it is a fragment `[frag info][content]`
  /// with NO name - the stream is the open's TRID. `Length` is `bytes.length`, so the range is
  /// named once and the device refuses (FLAG_FAIL, logged) any fragment that would carry content
  /// past it: the bound is enforced on both ends, not merely intended on this one.
  ///
  /// Only a device that states [Capability.storageRange] can be asked. The older form has no open
  /// packet - its fragment 0 opens the stream at byte 0 and runs to the file's own end - so a
  /// bounded write there is refused with [WriteFailure.noRangeForm] and NOTHING is sent; the
  /// whole-file rewrite is [writeFile].
  ///
  /// Two limits this does not hide:
  ///
  ///   * Flash only programs 1s to 0s, and a CID-6 fragment is written straight over the file's
  ///     live area with nothing erased in front of it (see [resizeFile]). A bounded write is
  ///     therefore only sound when the new bytes CLEAR bits the old bytes hold - which is what a
  ///     format's in-place field update does. Different bytes need the file rewritten through
  ///     [writeFile].
  ///   * A stream that was opened and lost its link cannot be aborted from this side (the firmware
  ///     has no command for it), so an unfinished open blocks the next open until its range is
  ///     complete. While the link is up, a failed fragment DRAINS the rest of its own range to
  ///     release the stream; what it wrote stays inside the range it named, and [FileWriteResult]
  ///     says how far it got instead of claiming nothing happened.
  Future<FileWriteResult> writeFileRange(
    String name,
    int offset,
    List<int> bytes,
  ) async {
    if (offset < 0) {
      return FileWriteResult(
        name: name,
        offset: offset,
        length: bytes.length,
        failure: WriteFailure.refused,
        detail: 'a range cannot begin before byte 0',
      );
    }
    if (bytes.isEmpty) {
      return FileWriteResult(
        name: name,
        offset: offset,
        length: 0,
        failure: WriteFailure.refused,
        detail:
            'a range of no bytes names nothing: the open packet reads Length 0 as '
            '"to the end of the file", so an empty bounded write cannot be stated',
      );
    }
    if (!hasStorageRange) {
      // One line: this refusal is the answer to the caller's request, so it is said per call
      // (the read path's once-per-client note is about a lost fragment costing the whole file,
      // which is a different sentence and would double this one).
      final detail =
          'the device does not state the storage range form '
          '(capabilities 0x${capabilities.toRadixString(16)}), so it has no open packet: '
          'a bounded write cannot name its range (rewrite the file with writeFile instead)';
      AppDiagnostics.log('storage', 'write "$name": $detail');
      return FileWriteResult(
        name: name,
        offset: offset,
        length: bytes.length,
        failure: WriteFailure.noRangeForm,
        detail: detail,
      );
    }
    final open = await _openWrite(name, offset, bytes.length);
    if (open.failure != null) {
      return FileWriteResult(
        name: name,
        offset: offset,
        length: bytes.length,
        failure: open.failure,
        detail: open.detail,
        sends: 1,
      );
    }
    final run = await _writeOpenedRange(name, offset, bytes);
    final result = FileWriteResult(
      name: name,
      offset: offset,
      length: bytes.length,
      failure: run.failure,
      detail: run.detail,
      fragments: run.fragments,
      sends: run.sends + 1,
    );
    if (result.ok) {
      AppDiagnostics.log(
        'storage',
        'write "$name": range byte $offset..${offset + bytes.length} '
        '(${bytes.length} B) written in ${run.fragments} fragment(s): the open named the '
        'length, so nothing outside it was touched',
      );
    }
    return result;
  }

  /// Sends the OPEN packet of an opened write: `[Name 8][Offset u32][Length u32]`, no fragment
  /// information and no content.
  ///
  /// The packet's flags come from the link's own request builder: `PacketFrame.single` sets
  /// FLAG_START and FLAG_REQACK on a single request and FLAG_FRAG only when the caller asks for a
  /// fragment - which is exactly the firmware's test for an open (`FLAG_START` set, `FLAG_FRAG`
  /// clear). The device acknowledges the open with FLAG_SUCCESS, and refuses it with FLAG_FAIL
  /// when the file is missing, the offset is past its end, or another stream is unfinished.
  Future<({WriteFailure? failure, String? detail})> _openWrite(
    String name,
    int offset,
    int length,
  ) async {
    final packet = await _writePacket(
      [...padName(name), ...uint32ToBytes(offset), ...uint32ToBytes(length)],
      fragment: false,
    );
    if (packet.failure != null) {
      AppDiagnostics.log(
        'storage',
        'write "$name": open of byte $offset length $length failed '
        '(${packet.failure!.label}): ${packet.detail}',
      );
      return (failure: packet.failure, detail: packet.detail);
    }
    AppDiagnostics.log(
      'storage',
      'write "$name": opened byte $offset length $length (FLAG_START, no fragment '
      'info, no content)',
    );
    return (failure: null, detail: null);
  }

  /// One CID-6 packet: the open ([fragment] false) or a fragment of an opened stream.
  ///
  /// The SUCCESS/FAIL flag is what discriminates a verdict from a lost frame: FLAG_FAIL is
  /// [WriteFailure.refused] and is not retried, while a packet that never came back is
  /// [WriteFailure.noReply] (or [WriteFailure.noLink] when the link itself went away).
  ///
  /// The OPEN keeps FLAG_START (the link's builder sets it on every single packet) and the
  /// FRAGMENT leaves it off ([PacketFrame.single]'s `startFrame`): firmware `b6560cf` reads
  /// FLAG_START with no fragment information as the open and refuses a packet that is both,
  /// so a fragment must be FLAG_FRAG and not FLAG_START.
  Future<({PacketResponse? reply, WriteFailure? failure, String? detail})>
  _writePacket(List<int> payload, {required bool fragment}) async {
    final link = requestChannel;
    if (link == null) {
      return (
        reply: null,
        failure: WriteFailure.noLink,
        detail: 'there is no link to the device',
      );
    }
    try {
      final reply = await link.requestWithFlags(
        deviceId,
        ServiceType.storage,
        6,
        payload: payload,
        timeout: const Duration(seconds: 6),
        requestFrag: fragment,
        startFrame: !fragment,
      );
      if (reply.fail) {
        trace.refused(
          deviceId,
          service: ServiceType.storage,
          cid: 6,
          payload: reply.payload,
        );
        return (
          reply: reply,
          failure: WriteFailure.refused,
          detail:
              'the device refused the ${fragment ? 'fragment' : 'open'} '
              '(FLAG_FAIL)',
        );
      }
      return (reply: reply, failure: null, detail: null);
    } on RequestQueueTimeout catch (error) {
      return (
        reply: null,
        failure: WriteFailure.queueTimeout,
        detail:
            'the link was busy holding other requests (${error.inFlight} of '
            '${error.limit} slots taken), so this packet was never sent',
      );
    } catch (error) {
      if (!link.isConnected) {
        return (
          reply: null,
          failure: WriteFailure.noLink,
          detail: 'the device is no longer on the link ($error)',
        );
      }
      return (
        reply: null,
        failure: WriteFailure.noReply,
        detail: 'the device did not answer ($error)',
      );
    }
  }

  /// The fragments of an opened range, numbered by the FILE's own fragment index so a fragment
  /// index means the same bytes here as in a read.
  Future<_WriteRun> _writeOpenedRange(
    String name,
    int offset,
    List<int> bytes,
  ) async {
    final first = offset ~/ fragmentContentMax;
    final fragments = (bytes.length + fragmentContentMax - 1) ~/ fragmentContentMax;
    var sends = 0;
    var written = 0;
    WriteFailure? failed;
    String? failedDetail;
    var failedIndex = 0;
    for (var i = 0; i * fragmentContentMax < bytes.length; i++) {
      final at = i * fragmentContentMax;
      final end = (at + fragmentContentMax > bytes.length)
          ? bytes.length
          : at + fragmentContentMax;
      final index = first + i;
      final payload = <int>[
        ...writeFragInfo(index, 0xFFFF),
        ...bytes.sublist(at, end),
      ];
      WriteFailure? failure;
      String? detail;
      for (var attempt = 0; attempt < writeFragmentAttempts; attempt++) {
        if (attempt > 0) {
          await Future<void>.delayed(writeRetryBackoff);
          AppDiagnostics.log(
            'storage',
            'write "$name": re-sending fragment $index at byte ${offset + at} '
            '(${failure?.label})',
          );
        }
        final packet = await _writePacket(payload, fragment: true);
        sends++;
        failure = packet.failure;
        detail = packet.detail;
        if (failure == null) {
          final body = packet.reply!.payload;
          if (body.length < 2) {
            final said =
                'the device answered fragment $index with ${body.length} '
                'byte(s), not the u16 sequence it accepted';
            trace.unusable(
              deviceId,
              service: ServiceType.storage,
              cid: 6,
              payload: body,
              detail: said,
            );
            failure = WriteFailure.refused;
            detail = said;
          } else {
            final acked = body[0] | (body[1] << 8);
            if (acked != index) {
              final said =
                  'the device acknowledged fragment $acked, not the $index it was '
                  'sent: it is at a different byte of the stream';
              trace.unusable(
                deviceId,
                service: ServiceType.storage,
                cid: 6,
                payload: body,
                detail: said,
              );
              failure = WriteFailure.unacked;
              detail = said;
            }
          }
        }
        if (failure == null) break;
        // A packet that never came back is a lost acknowledgement on a link that is up, so the
        // SAME fragment is re-sent: the device acknowledges a re-sent sequence and writes nothing
        // twice. Every other kind is a verdict about the stream and is not retried.
        if (failure != WriteFailure.noReply) break;
      }
      if (failure != null) {
        // What the caller needs first is whether the range landed: bytes it named DID reach the
        // file when [written] is non-zero, so the kind is `partial` and the detail keeps the
        // kind that stopped the range.
        failed = written > 0 ? WriteFailure.partial : failure;
        failedIndex = i;
        failedDetail =
            'fragment $index of ${first + fragments - 1} at byte '
            '${offset + at} failed (${failure.label}): $detail'
            '${written > 0 ? '; $written byte(s) of the range were written before it' : ''}';
        break;
      }
      written = end;
    }
    if (failed == null) {
      return (
        failure: null,
        detail: null,
        fragments: fragments,
        sends: sends,
      );
    }
    // Release the device's opened stream: an unfinished open refuses the next open, and this side
    // has no abort for it. The remaining fragments belong to the range this write already named,
    // so draining cannot touch a byte outside it.
    final drained = await _drainOpenedRange(
      name,
      bytes,
      firstIndex: first,
      fromFragment: failedIndex,
      offset: offset,
    );
    return (
      failure: failed,
      detail:
          '$failedDetail; ${drained.acked} of the ${drained.remaining} remaining '
          'fragment(s) of the range were sent to release the stream'
          '${drained.stopped == null ? '' : ' - it stopped at the ${drained.stopped!.label} '
                    'of the next one, so the device keeps this stream open until it is complete'}',
      fragments: fragments,
      sends: sends + drained.sends,
    );
  }

  /// Sends the rest of an opened range after a fragment failed, so the device's stream reaches the
  /// length its open declared and the NEXT open is accepted. One attempt per fragment: this is
  /// housekeeping, not a second write attempt, and every fragment it sends is inside the range.
  ///
  /// [acked] is how many fragments the device accepted before it stopped, and [stopped] is the
  /// kind that stopped it (null when the range was drained to its end). The two are reported
  /// rather than collapsed: "nothing sent because the link went away" and "the device refused the
  /// next fragment" leave the same opened stream behind but are different facts.
  Future<({int remaining, int acked, int sends, WriteFailure? stopped})>
  _drainOpenedRange(
    String name,
    List<int> bytes, {
    required int firstIndex,
    required int fromFragment,
    required int offset,
  }) async {
    var sends = 0;
    var acked = 0;
    WriteFailure? stopped;
    for (var i = fromFragment; i * fragmentContentMax < bytes.length; i++) {
      final at = i * fragmentContentMax;
      final end = (at + fragmentContentMax > bytes.length)
          ? bytes.length
          : at + fragmentContentMax;
      final packet = await _writePacket(<int>[
        ...writeFragInfo(firstIndex + i, 0xFFFF),
        ...bytes.sublist(at, end),
      ], fragment: true);
      sends++;
      if (packet.failure != null) {
        stopped = packet.failure;
        break;
      }
      acked++;
    }
    final remaining =
        ((bytes.length + fragmentContentMax - 1) ~/ fragmentContentMax) - fromFragment;
    AppDiagnostics.log(
      'storage',
      'write "$name": drained $acked of $remaining remaining fragment(s) of the range at '
      'byte $offset to release the opened stream'
      '${stopped == null ? '' : ' - stopped at ${stopped.label}'}',
    );
    return (remaining: remaining, acked: acked, sends: sends, stopped: stopped);
  }

  /// Stage under a temporary name, write, then rename over the target only once the content is
  /// safely staged, so a failed create/write cannot destroy the original.
  Future<bool> _stageAndSwap(String name, List<int> bytes) async {
    final temp = _tempName(name);
    await deleteFile(temp); // clear a stale temp from a previous failed write
    if (!await createFile(temp, bytes.length)) return false;
    if (!await _writeFragments(temp, bytes)) {
      await deleteFile(temp);
      return false;
    }
    // Replace only once the new content is safely staged. Try the rename first: the device
    // replaces an existing name atomically, so a failure leaves the original file untouched.
    // Only when that is refused - a device with no spare table record cannot rename onto an
    // existing name - is the name freed first, which is the one case where a failure here can
    // cost the original.
    if (await renameFile(temp, name)) return true;
    await deleteFile(name);
    if (!await renameFile(temp, name)) {
      await deleteFile(temp);
      return false;
    }
    return true;
  }

  /// The CID-6 fragment stream; every fragment carries the file name (B12).
  Future<bool> _writeFragments(String name, List<int> bytes) async {
    const dataMax = fragmentContentMax;
    var next = 0;
    var offset = 0;
    while (offset < bytes.length) {
      final end = (offset + dataMax > bytes.length)
          ? bytes.length
          : offset + dataMax;
      final payload = <int>[
        ...writeFragInfo(next, 0xFFFF),
        ...padName(name), // every fragment carries the name
        ...bytes.sublist(offset, end),
      ];
      final reply = await _request(
        6,
        payload: payload,
        requestFrag: true,
        // A fragment of a write stream carries FLAG_FRAG and NOT FLAG_START: the device reads
        // FLAG_START as "this packet OPENS the stream" (Storage.h case 6, the gate before the
        // switch). The app's single-packet builder sets START on every request by default, so
        // without this a whole-file write would be refused as two shapes at once.
        startFrame: false,
      );
      if (reply == null || reply.length < 2) {
        if (reply != null) {
          trace.unusable(
            deviceId,
            service: ServiceType.storage,
            cid: 6,
            payload: reply,
            detail:
                'a write fragment is answered with the u16 sequence it '
                'accepted; this reply has ${reply.length} byte(s)',
          );
        }
        return false;
      }
      final lastSeq = reply[0] | (reply[1] << 8);
      if (lastSeq == 0xFFFF) {
        // The device's own "I have no writable target for this fragment" answer.
        trace.unusable(
          deviceId,
          service: ServiceType.storage,
          cid: 6,
          payload: reply,
          detail:
              'the device answered 0xFFFF: no writable target for the '
              'fragment',
        );
        return false;
      }
      next = lastSeq + 1;
      offset = end;
    }
    return true;
  }

  /// A staging name that fits the 8-byte wire field and is unlikely to collide.
  static String _tempName(String name) {
    final base = name.length <= 7 ? name : name.substring(0, 7);
    return '~$base';
  }
}

/// The bytes one file read has in hand, merged across attempts by the file's own fragment index.
///
/// A storage read is answered over RANGES now (firmware `559a340`): a reply may begin at fragment
/// 40 of 73 and carry only the fragments from there, and the next attempt continues wherever the
/// hole is. Fragment `i` always carries content bytes `[i*64, (i+1)*64)` whatever offset the
/// request asked for, so the parts merge by index; the lowest index not in hand is both the hole
/// and the byte a resume must start from.
///
/// The assembled bytes are only ever handed to a caller when [isWhole]: a body with a hole in it
/// is a list of zeros where the hole was, never a file.
class _ReadAssembly {
  static const int stride = StorageClient.fragmentContentMax;
  static const int nameLength = StorageClient.nameLength;

  /// The content bytes placed so far. Short or holey until the read is whole - never returned.
  final List<int> bytes = <int>[];

  final Set<int> _have = <int>{};

  /// The file's whole fragment count as the device declared it (0 before the first reply).
  int total = 0;

  bool _stopSeen = false;

  /// How many of the file's fragments are in hand.
  int get fragments => _have.length;

  /// The lowest fragment index this read has not received, or null when it has them all.
  int? get firstMissing {
    for (var i = 0; i < total; i++) {
      if (!_have.contains(i)) return i;
    }
    return null;
  }

  /// Where the next request must start, or null when there is nothing left to ask for.
  ///
  /// A hole is its first missing fragment's first byte; a range whose fragments all arrived but
  /// whose STOP frame did not is the file's LAST fragment; a file with every fragment and its
  /// STOP is done.
  int? get resumeOffset {
    if (total == 0) return 0; // nothing has arrived yet: ask from the start
    final hole = firstMissing;
    if (hole != null) return hole * stride;
    return _stopSeen ? null : (total - 1) * stride;
  }

  /// True when the file's bytes are all in hand AND the reply that closed the last one ended on
  /// its STOP frame. [size], when the file table knows it, is the record's own check: a gap-free
  /// reply can still be shorter than the file the table describes.
  bool isWhole(int? size) =>
      total > 0 &&
      _have.length >= total &&
      _stopSeen &&
      (size == null || bytes.length >= size);

  /// Places every fragment the reply carried, by its own index. A single-packet reply carries no
  /// fragmentation info at all, so it is the whole body from byte 0.
  ///
  /// [echo] says the fragment bodies carry the 8-byte name in front of their content (the older
  /// whole-file form); the range form's fragments are content only. [askedFrom] is the fragment
  /// index the request asked from, which is where a single-packet range reply's content belongs
  /// when the reply carries no index of its own.
  void add(PacketResponse reply, {bool echo = true, int askedFrom = 0}) {
    if (reply.chunks.isEmpty) {
      // A single-packet reply carries no fragmentation info at all, so it is one whole body: the
      // older form's fragments each carry the name in front of their content, the range form's do
      // not - the same distinction the chunked path makes. A range reply still says where it
      // belongs ([PacketResponse.startIndex]), and a body that starts at fragment 40 of 73 is not
      // a file the assembled set can call whole.
      final index = echo
          ? 0
          : (reply.startIndex != 0 ? reply.startIndex : askedFrom);
      if (total <= index) total = index + 1;
      _place(
        index,
        echo ? StorageClient.stripFragmentNames(reply.payload) : reply.payload,
      );
      if (reply.stopped) _stopSeen = true;
      return;
    }
    if (reply.total > total) total = reply.total;
    for (final chunk in reply.chunks) {
      if (echo) {
        // A body shorter than the echo is a torn fragment, not a fragment of short content.
        if (chunk.body.length < nameLength) continue;
        _place(chunk.index, chunk.body.sublist(nameLength));
      } else {
        _place(chunk.index, chunk.body);
      }
    }
    // Only a STOP that closes the FILE's last fragment finishes it; a STOP on fragment 62 of 73
    // is a stream that ended early and is reported, not accepted.
    if (reply.stopped && reply.chunks.last.index >= total - 1) _stopSeen = true;
  }

  void _place(int index, List<int> content) {
    final at = index * stride;
    final end = at + content.length;
    // A growable int list cannot grow through `length =` (the padding is a null a non-nullable
    // element type cannot hold), and 0 is a byte a hole may legitimately hold later - `_have` is
    // what says whether an index is really in hand.
    if (bytes.length < end) {
      bytes.addAll(List<int>.filled(end - bytes.length, 0));
    }
    bytes.setAll(at, content);
    _have.add(index);
  }

  /// `41 of 73 fragment(s), 2624 byte(s), first hole at fragment 40 (byte 2560)` - the shape a log
  /// line quotes, so a resume can be read against the replies it came from.
  String summary() {
    if (total == 0) return 'nothing received yet';
    final hole = firstMissing;
    if (hole != null) {
      return '$fragments of $total fragment(s), ${bytes.length} byte(s), '
          'first hole at fragment $hole (byte ${hole * stride})';
    }
    return '$fragments of $total fragment(s), ${bytes.length} byte(s), '
        '${_stopSeen ? 'STOP received' : 'no STOP frame yet'}';
  }

  /// The read's result once [isWhole] holds.
  PlacedFile placed({int? size}) {
    var content = bytes;
    if (size != null && content.length > size) content = content.sublist(0, size);
    return PlacedFile(
      bytes: content,
      fragmentsUsed: _have.length,
      holes: total - _have.length,
      startIndex: 0,
      total: total,
    );
  }
}
