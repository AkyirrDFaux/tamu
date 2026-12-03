/// Bootloader client, protocol v2 (Docs/Services/Bootloader.md, `c3aabab`).
///
/// One upload is five steps, in this order, and every one of them is bounded:
///
/// 1. **Identify** - the app size, the flash page size and the device name. A bootloader that
///    does not report a plausible page size is a pre-v2 bootloader, which this client refuses
///    rather than guessing at - see [Bootloader.pageSizePlausible]. A bootloader that does not
///    answer is simply not in bootloader mode and the run ends with [FlashFault.noAnswer].
/// 2. **Ask "is it already right?" - one CRC over the image's own length.** The device digests
///    `[0, image length)` from its flash, so a match IS the answer and the run is over: no page is
///    read, nothing is erased, nothing is written and no tail is touched. This comes BEFORE the
///    compare pass on purpose - the exchange costs ~60 ms on the DAS while reading the image back
///    costs 11.35 s, and a no-change update used to pay 22.0 s measured only to learn it had
///    nothing to do (`t_6fb8d344`). A node that cannot answer a CRC (a core older than the reason
///    table) leaves the identity unknown and the compare pass decides.
/// 3. **Compare per page** - read each page of the image in 32-byte chunks and compare. Only the
///    pages that differ are erased and written, which is where the reliability comes from: loss
///    is per transaction, so a page that already matches is one the run never has to re-send.
///    The payload stays 32 bytes (owner, 2026-12-03: the protocol is frozen), so the diff is
///    cheaper only in how many reads it issues - never per byte. A page stops being read at its
///    first differing chunk.
/// 4. **Verify, two measures** - the CRC and the read-back, both over the IMAGE's own length. The
///    CRC request carries that length (Docs/Services/Bootloader.md "CRC request"), so the device
///    digests `[0, image length)` and the expected value is the host's CRC of the image alone. They
///    are reported separately and neither wins a disagreement: the CRC depends on the node's own CRC
///    code being right, the read-back does not, so "CRC matches, read-back differs" is its own named
///    outcome ([FlashVerifyOutcome.crcAgreesReadBackDiffers]) and so is the other way round.
///    **The read-back covers the chunks this run wrote**, not the whole image: the CRC already
///    vouches for every byte it did not touch, and a full 13.8 KB read-back costs 11.35 s on the
///    DAS. The one exception is a node that cannot answer a CRC at all - there the read-back is the
///    only measure and it covers the whole image, because nothing else vouches for it.
/// 5. **Correct, up to five rounds** - the pages the read-back flagged are erased and rewritten,
///    then both measures run again over the chunks that round wrote. A clean read-back rewrites
///    nothing. A sixth failure ends the upload naming the offsets that disagree
///    ([FlashFault.verifyMismatch]).
///
/// ## The master adapts its own window; the wire stays one command at a time
///
/// The throughput of this bus is never known in advance, so the run measures it: every request's
/// latency feeds an EWMA, and the number of READ requests kept in flight grows one step at a time
/// while acks come back clean and drops back to one on the first retry or timeout
/// ([CommandWindow]). Two hard bounds hold that in place, and neither is discovered at runtime:
///
/// * **RSBus carries one request in flight per node.** The core refuses a second passthrough with
///   `0x01`, so a window of two there is not "faster", it is a 250 ms busy backoff per command:
///   [PassthroughTransport.wireDepth] is 1.
/// * **The node's USART receive ring is 260 B = two whole frames.** Feeding a third frame ahead of
///   the node's service overruns it, so no transport may claim more than 2
///   ([DirectUsbTransport.wireDepth], which is the core's own USB bootloader). Anything deeper is
///   a queue on the core, not room on this wire.
///
/// Only reads are pipelined - they have no side effect, so a duplicate or an out-of-order answer
/// costs a re-read and never a rewound page. Erases, writes and CRC exchanges are issued one at a
/// time on every transport. Every command the ladder carries is idempotent (a write never erases,
/// an erase is page-aligned), which is what lets a retry be unconditional at all; the DAS's staged
/// page write is the one exception and is handled as one (see [_writePage]).
///
/// ## A page is written the way the device programs it
///
/// The DAS page is 64 bytes and its bootloader (since `a5d4562`) programs it in ONE step when the
/// second 32-byte chunk arrives: it holds the page-start chunk, refuses a second half it never
/// staged, and never commits a held first half. So a page being written on that geometry sends BOTH
/// halves, an all-0xFF one included - programming 0xFF over an erased slot is a no-op - and only a
/// page blank in both halves is skipped, staying erased. The core's 4 KB sector programs chunk by
/// chunk, so its blank chunks stay unsent (a 741 KB image would otherwise send every one of them).
/// The rule is keyed on the identified page size being twice the 32-byte payload, never on a device
/// name: what the write has to do follows from how the page is programmed. See [_writePage].
///
/// Because the DAS programs a page once, **a re-sent write chunk is not idempotent there**: a lost
/// ack leaves a held half that the re-send cannot join, and the node answers `PageFailed`. The
/// recovery is to re-send the PAGE - erase it, then both halves - which is what [_writePage] does,
/// once per page and within a run-wide budget. A 4 KB sector that failed a chunk re-sends just the
/// chunk, which is idempotent there.
///
/// ## An erase the page does not need is not issued
///
/// Before erasing a page the run knows something about it already: the compare pass read it. When
/// the first chunk it read is blank the page may be erased flash that simply never held this image,
/// so the remaining chunks are read to decide. A page that reads blank everywhere is written
/// without an erase - programming over erased flash is exactly what the erase would have made
/// possible. The trade, stated so it is a choice and not a surprise: on a virgin install the check
/// turns one erase into one extra read per page, about 1:1 on both measured geometries (25.0 ms
/// erase vs 25.3 ms read on the DAS, 38.3 vs ~38 on the core); on an update of a programmed device
/// the first chunk is not blank, so nothing is read and the erase is issued as before.
///
/// ## The tail past the image is the run's business no more
///
/// The upload does NOT blank the pages between the image's end and the app space's end, and it does
/// not verify them: the CRC's range ends where the image does, and so does the read-back. This is
/// the owner's trade (2026-12-03), taken to delete a whole-space blank from every install - on the
/// core that was 461 sectors, 17.60 s of pure policy, for bytes nothing ever reads. Its consequence,
/// stated so it is not mistaken for an oversight: **a shrinking image can leave stale bytes past its
/// own end**. Nothing executes them and nothing reads them, and the CRC no longer vouches for them -
/// only `[0, image length)` is proven. A device that keeps state at the top of its app space (the
/// DAS keeps its 512-byte storage there) is no longer asked to erase it, so the read-first-and-model
/// path that existed for a refused tail page has nothing left to do.
///
/// The old behaviour is what the pre-2026-12-03 devices expect, so an upload needs a bootloader that
/// takes the CRC request's length: the two ends ship together (protocol v2, spec `Docs/Services/
/// Bootloader.md`).
///
/// ## One request at a time, and why a busy answer cannot livelock
///
/// The core relays ONE passthrough request at a time and refuses a second with reason `0x01`
/// (Docs/Services/Bootloader.md "Core Bootloader Passthrough Commands"). The client sends its
/// requests sequentially and retries `0x01` on a backoff of 250 ms, doubling to a 2 s cap, at most
/// six times per request - 250 + 500 + 1000 + 2000 + 2000 = 5.75 s at worst, after which the
/// request fails as [FlashFault.busy]. It cannot livelock because the wait is bounded twice over:
/// a fixed number of attempts per request, and the run's own deadline, which is checked between
/// every request. The 250 ms first step is the settle measured on the bench: an outstanding
/// passthrough settles within a few milliseconds of its reply, and 250 ms is past every one seen.
/// No delay is inserted between ordinary requests - the read-back of the whole DAS space (448
/// chunk reads) completes in 5.9 s, so back-to-back requests are what the core is built for.
///
/// ## The other three reasons are NOT retries
///
/// `0x02` malformed is a bug in this client (the core could not even encode the request): it stops
/// the run as [FlashFault.malformed] instead of hammering the same frame. `0x03` means the request
/// went out and the node never answered: the node is not in bootloader mode or is not there, and
/// re-sending into that is exactly the hammering the reason exists to prevent, so the run stops as
/// [FlashFault.nodeSilent]. On a staged-page device that abort is also the only correct answer this
/// client can give: the bootloader programs a page once, so a re-sent chunk is refused, and a write
/// ack lost on the wire can only be recovered by erasing the page and sending BOTH halves again -
/// that retry policy is the writer redesign's, not this run's. `0x04` is the node's own refusal (a
/// misaligned erase, a write into a page that was not erased): it is the node's semantics and maps
/// to [FlashFault.nodeRefused] - or to the "this page cannot be blanked" path of step 3 - never to
/// a retry. A FAIL with no reason byte at all comes from a core older than the reason table and is
/// named as its own fault ([FlashFault.unreportedRefusal]) rather than folded into any of the four.
///
/// A timeout of the APP's own request (no packet came back from the core at all) is a fifth,
/// different silence and is retried: it says nothing about the node.
///
/// ## The upload deadline
///
/// [BootloaderClient.flashDeadline] is 10 minutes, checked between every request in [flash]. The
/// arithmetic: a full read-back of the DAS space (448 chunk reads) is 5.9 s, and verification runs
/// at most six times (the initial one plus one after each of the five correction rounds) - ~36 s;
/// the delta write pass is at most 448 chunk writes and 224 erases (~10 s), and five correction
/// rounds repairing the whole image at worst add ~50 s. That is ~100 s over USB; a BLE link costs
/// ~3.5x per request, so the same worst case is ~350 s. Ten minutes covers it with margin, and it
/// is a backstop rather than the liveness mechanism: every request is already bounded by its own
/// window and attempt count.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'bootloader.dart';
import 'connection.dart';
import 'firmware_package.dart';
import 'protocol.dart';
import 'request_channel.dart';
import 'transport.dart';
import 'types.dart';

/// Which stage of [BootloaderClient.flash] is running.
enum FlashPhase {
  /// The identity CRC: one exchange that may end the run before anything is read or written.
  checking,

  comparing,
  writing,
  verifying,
  correcting,
  done,
}

/// A progress snapshot emitted by [BootloaderClient.flash].
class FlashProgress {
  final FlashPhase phase;

  /// Steps finished in this phase: pages while comparing, chunks while verifying (and the single
  /// identity exchange while checking).
  final int completed;
  final int total;

  /// Chunks the current read-back has found different from what should be there.
  final int mismatches;

  const FlashProgress({
    required this.phase,
    required this.completed,
    required this.total,
    this.mismatches = 0,
  });

  double get fraction => total == 0 ? 1.0 : completed / total;
}

/// What the two measures of one verification said.
///
/// The CRC is one exchange whose value depends on the device's own CRC code being right; the
/// read-back does not depend on it. A disagreement is its own named outcome - never resolved by
/// preferring either side.
enum FlashVerifyOutcome {
  /// The CRC matched and every chunk read back identical.
  confirmed,

  /// The CRC matched and the read-back found chunks that differ: the node's CRC and its own bytes
  /// disagree, so one of the two is lying.
  crcAgreesReadBackDiffers,

  /// The CRC did not match and every chunk read back identical: the CRC (or the value it was
  /// compared with) is wrong, the bytes are not.
  crcDiffersReadBackAgrees,

  /// Both measures say the space is wrong.
  bothDiffer,

  /// The node did not answer the CRC request, so the read-back is the only measure
  /// ([FlashVerifyResult.note] says so). A pre-v2 bootloader has no CRC command.
  readBackOnly;

  /// True when the outcome names a space the measures agree on. Use [FlashVerifyResult.clean]:
  /// with no CRC the read-back has to have found nothing as well.
  bool get agrees =>
      this == FlashVerifyOutcome.confirmed ||
      this == FlashVerifyOutcome.readBackOnly;

  String get label => switch (this) {
    FlashVerifyOutcome.confirmed => 'CRC and read-back agree',
    FlashVerifyOutcome.crcAgreesReadBackDiffers =>
      'CRC matches, read-back differs',
    FlashVerifyOutcome.crcDiffersReadBackAgrees =>
      'CRC differs, read-back matches',
    FlashVerifyOutcome.bothDiffer => 'CRC and read-back both differ',
    FlashVerifyOutcome.readBackOnly => 'read-back only (no CRC from the node)',
  };
}

/// The two measures of one verification: the CRC, the read-back, and what they said.
class FlashVerifyResult {
  /// What the two measures said (see [FlashVerifyOutcome]).
  final FlashVerifyOutcome outcome;

  /// The CRC the node answered with, or null when it has no CRC command.
  final int? crc;

  /// The value the CRC was compared against: the client's CRC32 of the model space (the image,
  /// its tail, and any region the device refuses to blank).
  final int expectedCrc;

  /// Read-back passes over the space: 1 whenever the pass ran.
  final int readBacks;

  /// Chunk reads issued.
  final int reads;

  /// Every chunk the read-back found different, when any. Null when the pass found none.
  final FlashVerifyReport? differences;

  /// Chunks a correction round rewrote and then found identical (only ever set by
  /// [BootloaderClient.flash], which is the only caller that writes).
  final int corrected;

  const FlashVerifyResult({
    required this.outcome,
    this.crc,
    required this.expectedCrc,
    required this.readBacks,
    required this.reads,
    this.differences,
    this.corrected = 0,
  });

  /// True when the device holds the space the image describes: both measures agreed, or - with no
  /// CRC from the node - the read-back pass found nothing.
  bool get clean =>
      outcome == FlashVerifyOutcome.confirmed ||
      (outcome == FlashVerifyOutcome.readBackOnly && differing == 0);

  /// True when the node answered the CRC request at all.
  bool get hasCrc => crc != null;

  /// True when the CRC agreed with the expected value.
  bool get crcOk => crc != null && crc == expectedCrc;

  int get differing => differences?.count ?? 0;

  /// `0x0b43b1b7 (expected 0x083a7d36)` - the pair a CRC disagreement is reported with.
  String get crcPair => hasCrc
      ? '${_hex32(crc!)} (expected ${_hex32(expectedCrc)})'
      : 'none (the node did not answer a CRC request)';

  /// The two measures, each on its own terms - the shape both the log line and the report use.
  String get note {
    final crcPart = hasCrc
        ? 'CRC ${_hex32(crc!)} vs ${_hex32(expectedCrc)} - '
              '${crcOk ? 'match' : 'MISMATCH'}'
        : 'CRC none (the node did not answer a CRC request)';
    final readPart = readBacks == 0 && differing == 0
        ? 'no read-back needed (the identity CRC had already settled it)'
        : differing == 0
        ? 'read-back $reads chunks, all identical'
        : 'read-back ${differences!.summary}';
    final correctedPart = corrected > 0
        ? '; a correction round rewrote $corrected chunk(s)'
        : '';
    return '$crcPart; $readPart$correctedPart';
  }
}

/// The in-flight window the master paces itself with, and the evidence it settled on.
///
/// The bus's throughput is never known in advance, so the window is not configured: every request's
/// latency feeds an exponential moving average ([latency]), the depth grows by one after [growth]
/// clean batches, and the first retry or timeout drops it back to one. The depth can never exceed
/// [limit], which is the transport's own wire bound - the RSBus contract and the node's 260-byte
/// (two-frame) receive ring (see the library doc).
class CommandWindow {
  /// The transport's wire bound: 1 where the relay admits one request at a time, at most 2 where the
  /// node's ring can hold two frames.
  final int limit;

  /// Clean batches a depth step needs, so one good frame does not raise it and one bad one does not
  /// have to lower it.
  final int growth;

  /// Weight of a new sample in [latency].
  final double alpha;

  int _depth = 1;
  int _clean = 0;
  Duration? _ewma;

  /// How many times a retry or a timeout dropped the window back to one.
  int backOffs = 0;

  CommandWindow({this.limit = 1, this.growth = 16, this.alpha = 0.25});

  /// The number of requests the run may keep in flight right now.
  int get depth => _depth;

  /// The moving average of one request's latency, or null before the first sample.
  Duration? get latency => _ewma;

  /// One request's measured round trip.
  void observe(Duration sample) {
    final previous = _ewma;
    _ewma = previous == null
        ? sample
        : Duration(
            microseconds:
                (sample.inMicroseconds * alpha +
                        previous.inMicroseconds * (1 - alpha))
                    .round(),
          );
  }

  /// Counts one clean batch; raises [depth] by one when [growth] of them have arrived.
  void grow() {
    if (_depth >= limit) return;
    if (++_clean < growth) return;
    _clean = 0;
    _depth = math.min(_depth + 1, limit);
  }

  /// A retry or a timeout: back to one, and count it. The run never gets slower than sequential
  /// because of a guess this controller made.
  void backOff() {
    backOffs++;
    _clean = 0;
    _depth = 1;
  }
}

/// What the run cost and where its window settled - the numbers a handoff quotes.
///
/// The timings are wall-clock, measured around each command as the client issues it (so a request
/// that was retried counts its retries), and the counts are commands that actually went out.
class FlashStats {
  const FlashStats({
    this.elapsed = Duration.zero,
    this.identifyTime = Duration.zero,
    this.readTime = Duration.zero,
    this.eraseTime = Duration.zero,
    this.writeTime = Duration.zero,
    this.crcTime = Duration.zero,
    this.reads = 0,
    this.erases = 0,
    this.writes = 0,
    this.crcs = 0,
    this.erasesSkipped = 0,
    this.writeRetries = 0,
    this.linkRetries = 0,
    this.busyRetries = 0,
    this.window = 1,
    this.windowLimit = 1,
  });

  /// The whole run, identify included.
  final Duration elapsed;
  final Duration identifyTime;
  final Duration readTime;
  final Duration eraseTime;
  final Duration writeTime;
  final Duration crcTime;

  /// 32-byte reads issued (a page probe and a read-back chunk are both one).
  final int reads;

  /// Erase commands issued; pages found already blank are in [erasesSkipped], not here.
  final int erases;
  final int writes;
  final int crcs;

  /// Pages the blank check spared an erase.
  final int erasesSkipped;

  /// Pages (DAS) or chunks (core) re-sent after a refused or lost write.
  final int writeRetries;

  /// Requests re-sent because the core did not answer, and because it answered `0x01` busy.
  final int linkRetries;
  final int busyRetries;

  /// The in-flight depth the window settled on, and the transport's bound.
  final int window;
  final int windowLimit;

  int get retries => writeRetries + linkRetries + busyRetries;

  /// `12.34 s total: CRC 0.06 s x2, read 11.35 s x448, erase 5.41 s x216, write 25.95 s x432;
  /// window 1 of 1 in flight, no retries` - one line, for a log entry or a handoff.
  String get summary {
    final blank = erasesSkipped > 0
        ? ' ($erasesSkipped page(s) already blank, not erased)'
        : '';
    final retried = StringBuffer();
    if (writeRetries > 0) retried.write(' ($writeRetries write)');
    if (linkRetries > 0) retried.write(' ($linkRetries link)');
    if (busyRetries > 0) retried.write(' ($busyRetries busy)');
    final retryText = retries == 0
        ? 'no retries'
        : '$retries retr${retries == 1 ? 'y' : 'ies'}${retried.toString()}';
    return '${_seconds(elapsed)} s total: '
        'CRC ${_seconds(crcTime)} s x$crcs, '
        'read ${_seconds(readTime)} s x$reads, '
        'erase ${_seconds(eraseTime)} s x$erases$blank, '
        'write ${_seconds(writeTime)} s x$writes; '
        'window $window of $windowLimit in flight, $retryText';
  }
}

/// The outcome of [BootloaderClient.flash] or [BootloaderClient.flashPackage].
class FlashResult {
  /// The two measures, as they stood when the run finished.
  final FlashVerifyResult verify;

  /// Image pages that were compared against the device.
  final int pagesCompared;

  /// Image pages that already held what the image wants: never erased, never written.
  final int pagesKept;

  /// Image pages erased and written - the initial delta pass plus every correction round.
  final int pagesWritten;

  /// Always 0: the run no longer blanks a tail. Kept so a caller that reads the count (a log line,
  /// a page) does not have to special-case the protocol revision that removed the pass.
  final int pagesBlanked;

  /// Always 0, with [pagesBlanked]: nothing past the image is erased or verified any more, so no
  /// page can be "protected" from a blank that does not happen.
  final int pagesProtected;

  /// 32-byte chunks written over the whole run.
  final int chunksWritten;

  /// Chunks of a rewritten page that were already blank after its erase, so they were not sent.
  ///
  /// A page whose geometry says the DEVICE programs it whole (see [_writePage]) is sent whole, so
  /// the only chunks counted here are those of a page that was blank in every chunk, and the chunks
  /// of a 4 KB sector that the image does not need.
  final int chunksSkipped;

  /// Correction rounds run (0 when the first verification was clean, and 0 when the identity CRC
  /// settled the run before anything was read or written).
  final int correctionRounds;

  /// Verification rounds run: 1 plus [correctionRounds], or 0 when the identity CRC matched.
  final int rounds;

  /// True when the identity CRC matched: the device already held this image, so nothing was read,
  /// erased or written and [rounds] is 0.
  final bool alreadyCurrent;

  /// What the run cost and where its window settled.
  final FlashStats stats;

  /// The package version from the manifest (when flashed via [flashPackage]).
  final String? version;

  /// The build commit from the manifest (when flashed via [flashPackage]).
  final String? buildCommit;

  /// The target the package was built for (when flashed via [flashPackage]).
  final String? target;

  const FlashResult({
    required this.verify,
    required this.pagesCompared,
    required this.pagesKept,
    required this.pagesWritten,
    required this.pagesBlanked,
    required this.pagesProtected,
    required this.chunksWritten,
    required this.chunksSkipped,
    required this.correctionRounds,
    required this.rounds,
    this.alreadyCurrent = false,
    this.stats = const FlashStats(),
    this.version,
    this.buildCommit,
    this.target,
  });

  int get reads => verify.reads;

  /// Chunks a correction round rewrote over the whole run.
  int get corrections => verify.corrected;

  FlashVerifyOutcome get outcome => verify.outcome;

  bool get clean => verify.clean;

  /// The counts a handoff quotes, in one line.
  String get counts => alreadyCurrent
      ? 'the device already held this image: 0 page(s) read, erased or written'
      : '${pagesCompared - pagesKept} of $pagesCompared image page(s) rewritten, '
            '$pagesKept kept, $chunksWritten chunk(s) written, '
            '$rounds verification round(s)';

  /// One line stating how the image was confirmed, for a log or a page.
  String get note => '${verify.note}; $counts';

  /// The run's own numbers, for a log line a handoff can quote.
  String get statsLine => stats.summary;
}

String _hex32(int value) =>
    '0x${value.toUnsigned(32).toRadixString(16).padLeft(8, '0')}';

/// `12.34` - microseconds to seconds, two decimals, for a timing line.
String _seconds(Duration value) =>
    (value.inMicroseconds / 1000000).toStringAsFixed(2);

/// A device's identity: the size of its app space, its erase page size, and its name.
class BootloaderIdentity {
  /// The app-space size in bytes (the identify response's offset slot).
  final int appSize;

  /// The flash erase page size in bytes (the identify response's page field).
  final int pageSize;

  /// The device name (the identify response's 28-byte, null-padded field).
  final String name;

  const BootloaderIdentity({
    required this.appSize,
    required this.pageSize,
    required this.name,
  });

  /// Pages the app space spans (rounded up: an app space need not divide evenly).
  int get pages => (appSize + pageSize - 1) ~/ pageSize;

  @override
  String toString() => '$name ($appSize B app space, $pageSize B pages)';
}

/// The outcome of one low-level write attempt.
class WriteAck {
  /// True when the device reported this chunk written.
  final bool accepted;

  /// The offset the device's write response carried: this chunk when it landed, the page with
  /// bit 0 set when the page could not be written, or a stale offset when nothing was touched.
  final int? acked;

  const WriteAck(this.accepted, {this.acked});

  /// True when the answer names a PAGE, i.e. the page could not be written (a write into a page
  /// that was never erased).
  bool get pageFailed => acked != null && Bootloader.ackFailed(acked!);
}

/// Why a passthrough request failed (Docs/Services/Bootloader.md, the reason table).
///
/// The five are kept apart because the client does something different with each: only [busy] and
/// [linkLost] are retried, [nodeRefused] is the node's own semantics, and [malformed] is a bug in
/// this client.
enum PassthroughReason {
  /// `0x01` - the core refused it: another passthrough request is outstanding.
  busy(0x01),

  /// `0x02` - the core refused it: the request is malformed (payload too short, unknown CID).
  malformed(0x02),

  /// `0x03` - the request went out and the node never answered before the 1 s deadline.
  nodeSilent(0x03),

  /// `0x04` - the node answered with a failure frame of its own.
  nodeRefused(0x04),

  /// A FAIL with no reason byte: a core older than the reason table. Never folded into the four.
  unreported(0),

  /// No reply from the core at all - the app's own request timed out. Distinct from [nodeSilent]:
  /// this one says nothing about the node, so it is retried.
  linkLost(-1);

  const PassthroughReason(this.code);

  /// The byte the core sends for this reason; null for the two that no byte describes.
  final int code;

  String get label => switch (this) {
    PassthroughReason.busy => 'refused, another request is outstanding',
    PassthroughReason.malformed => 'refused, the request is malformed',
    PassthroughReason.nodeSilent => 'the node did not answer',
    PassthroughReason.nodeRefused => 'the node refused it',
    PassthroughReason.unreported =>
      'refused with no reason (the core predates the reason byte)',
    PassthroughReason.linkLost => 'the core did not answer the request',
  };

  /// The reason a one-byte failure payload carries, or [unreported] for a byte outside the table.
  static PassthroughReason fromCode(int code) => switch (code) {
    0x01 => PassthroughReason.busy,
    0x02 => PassthroughReason.malformed,
    0x03 => PassthroughReason.nodeSilent,
    0x04 => PassthroughReason.nodeRefused,
    _ => PassthroughReason.unreported,
  };
}

/// One failed request, with the reason the core gave (or the absence of one).
class PassthroughFailure implements Exception {
  final PassthroughReason reason;

  /// What was being asked, so a message names the request and not just the verdict.
  final String what;

  /// The reason byte as received, when one arrived.
  final int? code;

  const PassthroughFailure(this.reason, this.what, {this.code});

  String get message => '${reason.label} ($what)';

  @override
  String toString() => message;
}

/// Low-level bootloader channel. One call is one attempt (no retries here); a failure is thrown
/// as [PassthroughFailure] so the client can tell the four reasons and the link's own silence
/// apart. [BootloaderClient] owns the retry policy and the pacing.
abstract class BootloaderTransport {
  /// How many requests this wire can hold before the node's service: the master never keeps more
  /// than this in flight. One by default - the RSBus contract carries one request in flight per
  /// node, and the core refuses a second passthrough with `0x01`. A transport whose node reads its
  /// frames from a ring that holds two whole frames may say 2, and no transport may say more (see
  /// the library doc: a third frame overruns a 260-byte ring).
  int get wireDepth => 1;

  /// Asks the device to identify itself. Null when the node did not answer at all - the answer a
  /// node that is not in bootloader mode gives - and thrown for every other failure.
  Future<BootloaderIdentity?> identify(Duration timeout);

  /// Puts the addressed node into bootloader mode by sending Device service CID 4.
  /// Returns true if the device acknowledged and entered bootloader mode.
  Future<bool> enterBootloader(Duration timeout);

  /// Reads 32 bytes at [offset].
  Future<Uint8List> readChunk(int offset, Duration timeout);

  /// Blanks the [Bootloader] page at [offset] and returns the page the device acknowledged.
  Future<int> erasePage(int offset, Duration timeout);

  /// Writes one 32-byte chunk at [offset].
  Future<WriteAck> writeChunk(int offset, List<int> data, Duration timeout);

  /// Asks for the CRC32 of `[0, length)` of the app region (the length is the request's body).
  /// A refusal (the device will not answer that length) is thrown as a
  /// [PassthroughFailure] with [PassthroughReason.nodeRefused], never returned as a value.
  Future<int> crc(int length, Duration timeout);

  /// Asks the node to jump to its application (no arguments). The node answers with an ack
  /// and then leaves the bootloader. Returns true when the ack was received.
  Future<bool> jump(Duration timeout);
}

/// Core passthrough command IDs (Docs/Services/Bootloader.md "Core Bootloader Passthrough
/// Commands (002x)"). They follow the bootloader command order - identify, read, erase, write, CRC,
/// jump - so a CID and its frame always carry the same rank.
const int coreBootIdentify = 0x20;
const int coreBootRead = 0x21;
const int coreBootErase = 0x22;
const int coreBootWrite = 0x23;
const int coreBootCrc = 0x24;
const int coreBootJump = 0x25;
const int coreBootEnterBootloader = 0x04;

/// The core's `0020`-`0024` passthrough: the core relays each raw bootloader frame onto its RSBus,
/// so the app reaches whatever node is in bootloader mode without knowing its address.
///
/// The core owns the frame encoding, the 1 s reply deadline, and the failure reasons; this
/// transport turns its answers into [WriteAck]s, page numbers and CRCs, and its refusals into
/// [PassthroughFailure]s.
class PassthroughTransport implements BootloaderTransport {
  /// The core that relays our raw frames onto its RSBus.
  final int coreId;

  PassthroughTransport({this.coreId = 1});

  /// The relay carries one request in flight: the core refuses a second passthrough with `0x01`
  /// while one is outstanding, so a deeper window here would be a backoff per command, not speed.
  @override
  int get wireDepth => 1;

  ConnectionManager get _link => ConnectionManager.instance;

  /// The reply to one passthrough request, with a FAIL classified by its reason byte.
  Future<PacketResponse> _ask(
    String what,
    int cid, {
    List<int> payload = const [],
    required Duration timeout,
  }) async {
    final PacketResponse reply;
    try {
      reply = await _link.requestWithFlags(
        coreId,
        ServiceType.device,
        cid,
        payload: payload,
        timeout: timeout,
      );
    } on TransportException {
      throw PassthroughFailure(PassthroughReason.linkLost, what);
    }
    if (!reply.ok) throw _classify(what, reply);
    return reply;
  }

  /// What a FAIL reply says: a one-byte reason, the node's own ack (4 bytes), or neither.
  static PassthroughFailure _classify(String what, PacketResponse reply) {
    final payload = reply.payload;
    if (payload.length == 1) {
      return PassthroughFailure(
        PassthroughReason.fromCode(payload[0]),
        what,
        code: payload[0],
      );
    }
    // A four-byte failure body is the node's own ack, which the core passes on with FAIL: for a
    // write that is the page it could not program, for an erase the page with bit 0 set.
    if (payload.length == 4) {
      return PassthroughFailure(PassthroughReason.nodeRefused, what);
    }
    return PassthroughFailure(PassthroughReason.unreported, what);
  }

  @override
  Future<BootloaderIdentity?> identify(Duration timeout) async {
    final PacketResponse reply;
    try {
      reply = await _ask('identify', coreBootIdentify, timeout: timeout);
    } on PassthroughFailure catch (failure) {
      if (failure.reason == PassthroughReason.nodeSilent) return null;
      rethrow;
    }
    // The core forwards the node's identify body verbatim: app size (4), page size (4), name (28).
    if (reply.payload.length < 4 + 4) {
      throw const PassthroughFailure(
        PassthroughReason.unreported,
        'identify: the reply carried no page size',
      );
    }
    final appSize = uint32FromBytes(reply.payload, 0);
    final pageSize = uint32FromBytes(reply.payload, 4);
    final nameBytes = reply.payload.sublist(8);
    var n = nameBytes.length;
    while (n > 0 && nameBytes[n - 1] == 0) {
      n--;
    }
    return BootloaderIdentity(
      appSize: appSize,
      pageSize: pageSize,
      name: String.fromCharCodes(nameBytes.sublist(0, n)),
    );
  }

  @override
  Future<Uint8List> readChunk(int offset, Duration timeout) async {
    final reply = await _ask(
      'read 0x${offset.toRadixString(16)}',
      coreBootRead,
      payload: uint32ToBytes(offset),
      timeout: timeout,
    );
    if (reply.payload.length < 4 + Bootloader.payloadSize) {
      throw PassthroughFailure(
        PassthroughReason.unreported,
        'read 0x${offset.toRadixString(16)}: the reply was '
        '${reply.payload.length} bytes, not 36',
      );
    }
    return Uint8List.fromList(
      reply.payload.sublist(4, 4 + Bootloader.payloadSize),
    );
  }

  @override
  Future<int> erasePage(int offset, Duration timeout) async {
    final reply = await _ask(
      'erase 0x${offset.toRadixString(16)}',
      coreBootErase,
      payload: uint32ToBytes(offset),
      timeout: timeout,
    );
    if (reply.payload.length < 4) {
      throw PassthroughFailure(
        PassthroughReason.unreported,
        'erase 0x${offset.toRadixString(16)}: the reply carried no page',
      );
    }
    final page = uint32FromBytes(reply.payload, 0);
    if (Bootloader.ackFailed(page)) {
      throw PassthroughFailure(
        PassthroughReason.nodeRefused,
        'erase 0x${offset.toRadixString(16)}',
        code: PassthroughReason.nodeRefused.code,
      );
    }
    return page;
  }

  @override
  Future<WriteAck> writeChunk(
    int offset,
    List<int> data,
    Duration timeout,
  ) async {
    final reply = await _ask(
      'write 0x${offset.toRadixString(16)}',
      coreBootWrite,
      payload: [...uint32ToBytes(offset), ...data],
      timeout: timeout,
    );
    final acked = reply.payload.length >= 4
        ? uint32FromBytes(reply.payload, 0)
        : null;
    // The core sets SUCCESS only when the node's ack names the chunk it was asked to write, so
    // `ok` is the verdict; the offset is kept for a message that says what the node answered.
    return WriteAck(true, acked: acked);
  }

  @override
  Future<int> crc(int length, Duration timeout) async {
    final reply = await _ask(
      'CRC of $length B',
      coreBootCrc,
      payload: uint32ToBytes(length),
      timeout: timeout,
    );
    if (reply.payload.length < 4) {
      throw const PassthroughFailure(
        PassthroughReason.unreported,
        'CRC: the reply carried no value',
      );
    }
    final answer = uint32FromBytes(reply.payload, 0);
    // The node answers a length it will not digest with that length | 1 (the protocol's failure
    // flag). It is not a value: refuse it by name instead of comparing it against the image.
    if (Bootloader.crcRefused(answer, length)) {
      throw PassthroughFailure(
        PassthroughReason.nodeRefused,
        'CRC of $length B: the device refused that length',
      );
    }
    return answer;
  }

  @override
  Future<bool> jump(Duration timeout) async {
    final reply = await _ask('jump', coreBootJump, timeout: timeout);
    // The core forwards the node's jump ack (4 bytes, offset ignored). SUCCESS means the ack arrived.
    return reply.payload.length >= 4;
  }

  @override
  Future<bool> enterBootloader(Duration timeout) async {
    final reply = await _ask('enter bootloader', coreBootEnterBootloader, timeout: timeout);
    // The node answers with ack (0x0E) and then enters bootloader mode.
    return reply.ok;
  }
}

/// The core's own USB bootloader: the raw frames go straight to the USB Serial/JTAG port with no
/// relay, so this transport encodes the requests and parses the answers itself. Each request's
/// response frame is matched on its command, and additionally on the offset it echoes where the
/// frame has one (a late answer from a previous transaction is dropped rather than returned).
class DirectUsbTransport implements BootloaderTransport {
  final UsbTransport usb;

  DirectUsbTransport(this.usb);

  /// The core's own USB bootloader reads its frames from a ring that holds two whole frames, so two
  /// reads may be in flight; a third would overrun it (see [BootloaderTransport.wireDepth]).
  @override
  int get wireDepth => 2;

  @override
  Future<BootloaderIdentity?> identify(Duration timeout) async {
    final reply = await _requestFrame(
      Bootloader.encodeIdentifyRequest(),
      command: Bootloader.cmdIdentifyResponse,
      size: Bootloader.identifyResponseSize,
      timeout: timeout,
      what: 'identify',
    );
    if (reply == null) return null;
    return BootloaderIdentity(
      appSize: Bootloader.appSize(reply),
      pageSize: Bootloader.pageSize(reply),
      name: Bootloader.name(reply),
    );
  }

  @override
  Future<Uint8List> readChunk(int offset, Duration timeout) async {
    final reply = await _requestFrame(
      Bootloader.encodeReadRequest(offset),
      command: Bootloader.cmdReadResponse,
      size: Bootloader.dataSize,
      matchOffset: offset,
      timeout: timeout,
      what: 'read 0x${offset.toRadixString(16)}',
    );
    if (reply == null) {
      throw PassthroughFailure(
        PassthroughReason.nodeSilent,
        'read 0x${offset.toRadixString(16)}',
      );
    }
    return Uint8List.fromList(
      reply.sublist(
        Bootloader.headerSize,
        Bootloader.headerSize + Bootloader.payloadSize,
      ),
    );
  }

  @override
  Future<int> erasePage(int offset, Duration timeout) async {
    final reply = await _requestFrame(
      Bootloader.encodeEraseRequest(offset),
      command: Bootloader.cmdEraseResponse,
      size: Bootloader.readRequestSize,
      timeout: timeout,
      what: 'erase 0x${offset.toRadixString(16)}',
    );
    if (reply == null) {
      throw PassthroughFailure(
        PassthroughReason.nodeSilent,
        'erase 0x${offset.toRadixString(16)}',
      );
    }
    final page = Bootloader.offset(reply);
    if (Bootloader.ackFailed(page)) {
      throw PassthroughFailure(
        PassthroughReason.nodeRefused,
        'erase 0x${offset.toRadixString(16)}',
      );
    }
    return page;
  }

  @override
  Future<WriteAck> writeChunk(
    int offset,
    List<int> data,
    Duration timeout,
  ) async {
    final reply = await _requestFrame(
      Bootloader.encodeWrite(offset, data),
      command: Bootloader.cmdWriteResponse,
      size: Bootloader.readRequestSize,
      timeout: timeout,
      what: 'write 0x${offset.toRadixString(16)}',
    );
    if (reply == null) {
      throw PassthroughFailure(
        PassthroughReason.nodeSilent,
        'write 0x${offset.toRadixString(16)}',
      );
    }
    final acked = Bootloader.offset(reply);
    if (acked == offset) return WriteAck(true, acked: acked);
    // The ack names a page (bit 0 set) when the page could not be written, and otherwise keeps the
    // last offset it did write - "success only if the offset matches the request".
    return WriteAck(false, acked: acked);
  }

  @override
  Future<int> crc(int length, Duration timeout) async {
    final reply = await _requestFrame(
      Bootloader.encodeCrcRequest(length),
      command: Bootloader.cmdCrcResponse,
      size: Bootloader.crcResponseSize,
      timeout: timeout,
      what: 'CRC of $length B',
    );
    if (reply == null) {
      throw PassthroughFailure(
        PassthroughReason.nodeSilent,
        'CRC of $length B',
      );
    }
    final answer = Bootloader.crc(reply);
    if (Bootloader.crcRefused(answer, length)) {
      throw PassthroughFailure(
        PassthroughReason.nodeRefused,
        'CRC of $length B: the device refused that length',
      );
    }
    return answer;
  }

  @override
  Future<bool> jump(Duration timeout) async {
    final reply = await _requestFrame(
      Bootloader.encodeJumpRequest(),
      command: Bootloader.cmdJumpResponse,
      size: Bootloader.readRequestSize,
      timeout: timeout,
      what: 'jump',
    );
    return reply != null;
  }

  @override
  Future<bool> enterBootloader(Duration timeout) async {
    final frame = Bootloader.encodeBootloaderEntryRequest();
    final reply = await _requestFrame(
      frame,
      command: Bootloader.cmdBootloaderEntryResponse,
      size: Bootloader.readRequestSize,
      timeout: timeout,
      what: 'enter bootloader',
    );
    return reply != null;
  }

  /// Writes [request] and waits for its response frame: a valid frame of [command] and [size],
  /// matched additionally on [matchOffset] when given. Returns null on timeout.
  Future<Uint8List?> _requestFrame(
    List<int> request, {
    required int command,
    required int size,
    required String what,
    int? matchOffset,
    required Duration timeout,
  }) async {
    final buffer = <int>[];
    final completer = Completer<Uint8List?>();
    final sub = usb.linkBytes.listen((chunk) {
      if (completer.isCompleted) return;
      buffer.addAll(chunk);
      while (buffer.isNotEmpty) {
        if (buffer[0] != Bootloader.start) {
          buffer.removeAt(0);
          continue;
        }
        if (buffer.length < size) break;
        final frame = buffer.sublist(0, size);
        if (Bootloader.decode(frame) == command &&
            (matchOffset == null || Bootloader.offset(frame) == matchOffset)) {
          buffer.removeRange(0, size);
          completer.complete(Uint8List.fromList(frame));
          return;
        }
        buffer.removeAt(0);
      }
    });
    try {
      usb.writeRaw(request);
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      return null;
    } finally {
      await sub.cancel();
    }
  }
}

/// Why a flash run stopped before the device's image was confirmed as the one that was sent.
///
/// The faults are kept apart because their remedies differ: a silent node and a refused write both
/// need a power cycle, a refused erase may mean the page is not blankable at all, a malformed
/// request is this client's bug, and a busy core is a link someone else is using.
enum FlashFault {
  /// The node answered nothing to identify (the core's reason `0x03`, or no frame at all over
  /// direct USB): it is not in bootloader mode or it is not there.
  noAnswer,

  /// The identify body carried no usable page size: a pre-v2 bootloader, which this client refuses
  /// rather than guessing at. Nothing was sent beyond the identify.
  oldBootloader,

  /// The core refused a request as malformed (`0x02`): a bug in this client, not in the node.
  malformed,

  /// Every bounded retry was refused because another passthrough request was outstanding
  /// (`0x01`). Something else is using the core's relay.
  busy,

  /// A FAIL with no reason byte: a core older than the reason table, so the failure cannot be
  /// classified. Never reported as one of the four it might have been.
  unreportedRefusal,

  /// The node stopped answering (`0x03`, or a request that never came back over direct USB).
  nodeSilent,

  /// The core did not answer the app's own request. The node may well be fine.
  coreSilent,

  /// The node refused an operation (`0x04`): a misaligned erase, a write into a page that was not
  /// erased, or an address outside the space.
  nodeRefused,

  /// Five correction rounds ran and the space still does not read back.
  verifyMismatch,

  /// The caller's `isCancelled` said stop.
  cancelled,

  /// The run outlived its `deadline`.
  deadline;

  /// A short name for the failure class.
  String get label => switch (this) {
    FlashFault.noAnswer => 'no answer',
    FlashFault.oldBootloader => 'old bootloader',
    FlashFault.malformed => 'malformed request',
    FlashFault.busy => 'the relay stayed busy',
    FlashFault.unreportedRefusal => 'refused without a reason',
    FlashFault.nodeSilent => 'node silent',
    FlashFault.coreSilent => 'core silent',
    FlashFault.nodeRefused => 'node refused',
    FlashFault.verifyMismatch => 'image does not read back',
    FlashFault.cancelled => 'cancelled',
    FlashFault.deadline => 'out of time',
  };

  /// What the user has to do about it.
  ///
  /// A bootloader never jumps to the app by itself and no packet can reset a node, so a device
  /// left in bootloader mode needs a power cycle from a human.
  String get remedy => switch (this) {
    FlashFault.noAnswer || FlashFault.nodeSilent =>
      'Power-cycle the node: it is still in its bootloader and nothing the app sends can reset '
          'it. Then hold its button while powering it on and retry.',
    FlashFault.oldBootloader =>
      'Update the bootloader first: this client speaks protocol v2 and refuses to guess at the '
          'older encoding. Nothing was written.',
    FlashFault.malformed =>
      'This is a bug in the app, not in the device: the core could not encode the request. '
          'Nothing was written past that point; report the request named above.',
    FlashFault.busy =>
      'Something else is using the core\'s bootloader relay (another upload, a script, another '
          'app). Wait for it to finish and retry.',
    FlashFault.unreportedRefusal =>
      'The core answered a failure with no reason byte, so the app cannot tell a busy relay from '
          'a dead node. Update the core firmware, which now always carries a reason, and retry.',
    FlashFault.coreSilent =>
      'The core stopped answering the app. Check the link (USB/BLE), then retry: the node holds '
          'whatever was written so far, which is safe to overwrite.',
    FlashFault.nodeRefused =>
      'Power-cycle the node: it is still in its bootloader, and no packet can reset it. A refused '
          'erase or write means the page was not blank when the write arrived; retrying from the '
          'start of the upload erases it again.',
    FlashFault.verifyMismatch =>
      'Power-cycle the node: it is still in its bootloader, and no packet can reset it. If the '
          'same offsets fail again, the node\'s flash or its read path is at fault rather than the '
          'image.',
    FlashFault.cancelled =>
      'The node holds a partial image and is still in its bootloader; it is safe to write over. '
          'Retry when ready.',
    FlashFault.deadline =>
      'The node holds a partial image. Check the link, then retry: a partial image is safe to '
          'overwrite.',
  };
}

/// One chunk a read-back returned different from what should be there.
class FlashMismatch {
  const FlashMismatch(
    this.offset, {
    this.at,
    this.expected,
    this.actual,
    this.length,
  });

  /// The chunk's offset in the app space.
  final int offset;

  /// The first byte that differs: its position in the chunk, the byte wanted and the byte read
  /// back. Null when the read came back a different length than a chunk.
  final int? at;
  final int? expected;
  final int? actual;

  /// The length the read came back with, when it was not a whole chunk.
  final int? length;

  /// `0x3400 (byte 3: wanted 0x00, read 0x4e)`, or `0x3400` when the read had another length.
  String get description {
    final byte = at, want = expected, read = actual;
    if (byte == null || want == null || read == null) {
      return '0x${offset.toRadixString(16)}';
    }
    return '0x${offset.toRadixString(16)} '
        '(byte $byte: wanted ${_hex8(want)}, read ${_hex8(read)})';
  }

  static String _hex8(int b) => '0x${b.toRadixString(16).padLeft(2, '0')}';
}

/// What the read-back pass found: how many chunks differ from the model, and which.
class FlashVerifyReport {
  /// How many offsets [summary] names.
  static const int named = 8;

  /// The app space's chunk count, so the summary can say how much of it was looked at.
  ///
  /// A read-back covers only the chunks the round wrote (the CRC vouches for the rest), so this is
  /// the number the pass actually looked at, not the image's whole chunk count.
  final int total;

  /// Every differing chunk, in offset order.
  final List<FlashMismatch> all;

  /// The erase page size, so the report can say which pages a correction has to rewrite.
  final int pageSize;

  const FlashVerifyReport({
    required this.total,
    required this.all,
    this.pageSize = Bootloader.payloadSize,
  });

  int get count => all.length;

  /// The pages the differing chunks fall in, ascending - what a correction round rewrites.
  List<int> get pages {
    final set = <int>{};
    for (final m in all) {
      set.add(m.offset - m.offset % pageSize);
    }
    final list = set.toList()..sort();
    return list;
  }

  /// The first [named] offsets, in offset order.
  List<FlashMismatch> get first => all.take(named).toList();

  /// The first difference, in offset order.
  FlashMismatch? get firstDifference => all.isEmpty ? null : all.first;

  /// `2 of 448 chunks differ in 1 page (0x3400); first: 0x3400 (byte 3: wanted 0x00, read
  /// 0x4e)` - the sentence a page shows and a handoff quotes.
  String get summary {
    final shown = first.map((m) => m.description).join(', ');
    final rest = count > named ? ' (+${count - named} more)' : '';
    final where = pageSize > Bootloader.payloadSize
        ? ' in ${pages.length} page(s) (${pages.take(named).map((p) => '0x${p.toRadixString(16)}').join(', ')})'
        : '';
    return '$count of $total chunks differ$where; first: $shown$rest';
  }
}

/// A flash run that stopped without confirming the image: the user cancelled it, its deadline
/// passed, the node went silent, the core refused, or the space does not read back.
///
/// Thrown rather than returned because every one of these leaves the device with a partial image
/// and nothing to confirm.
class FlashAborted implements Exception {
  const FlashAborted(
    this.reason, {
    required this.fault,
    this.chunk,
    this.total,
    this.mismatches,
  });

  /// What stopped the run, in one sentence a person can act on.
  final String reason;

  /// Which failure class stopped it; [remedy] follows from it.
  final FlashFault fault;

  /// The app-space chunk being handled when it stopped, when there was one.
  final int? chunk;

  /// The app space's chunk count, when it was known.
  final int? total;

  /// What the read-back found, when a mismatch stopped the run.
  final FlashVerifyReport? mismatches;

  /// What the user has to do about it.
  String get remedy => fault.remedy;

  /// The offsets that disagree, when the run stopped on a mismatch.
  String get offsets => mismatches?.summary ?? '';

  /// `chunk 812 of 13512: the node stopped answering (...)` - the page prefixes its own
  /// `Update stopped (...)` line, so this does not repeat it.
  String get message => chunk == null
      ? reason
      : 'chunk $chunk${total == null ? '' : ' of $total'}: $reason';

  @override
  String toString() => message;
}

/// Flashes a device's main binary with protocol v2: identify, an identity CRC, a per-page delta
/// write, then two measures and up to five correction rounds. See the library doc.
class BootloaderClient {
  /// The low-level channel (passthrough by default, so [coreId] selects the relay core).
  final BootloaderTransport transport;

  /// Window for one request. The core answers within 1 s of a passthrough request (its own
  /// deadline), plus the app's link, so 4 s leaves the core's verdict time to arrive; a bigger
  /// window is grown on a link-level retry.
  final Duration requestTimeout;

  /// Growth applied to the window on a link-level retry.
  final double timeoutGrowth;

  /// Retries for a request the CORE did not answer at all (the app's link). Never used for the
  /// four reasons the core itself reports.
  final int linkAttempts;

  /// The first busy-backoff step: the settle measured between requests on the bench.
  final Duration busyBackoff;

  /// The cap the busy backoff doubles up to.
  final Duration busyBackoffCap;

  /// Attempts per request while the core answers `0x01` (busy).
  final int busyAttempts;

  /// Correction rounds an upload may run before it fails naming the offsets.
  final int correctionRounds;

  /// How long one [flash] run may take as a whole - see the library doc for the arithmetic.
  /// Enforced in [flash], between every request.
  static const Duration flashDeadline = Duration(minutes: 10);

  BootloaderClient({
    int coreId = 1,
    BootloaderTransport? transport,
    this.requestTimeout = const Duration(seconds: 4),
    this.timeoutGrowth = 1.5,
    this.linkAttempts = 3,
    this.busyBackoff = const Duration(milliseconds: 250),
    this.busyBackoffCap = const Duration(seconds: 2),
    this.busyAttempts = 6,
    this.correctionRounds = 5,
  }) : transport = transport ?? PassthroughTransport(coreId: coreId);

  /// The run's own counters and its window, replaced by every [flash]. Null outside a run, so a
  /// probe's single request records nothing and allocates nothing.
  _Run? _run;

  Duration _grow(Duration timeout) {
    final grown = (timeout.inMicroseconds * timeoutGrowth).round();
    return Duration(microseconds: grown.clamp(1000, 30000000));
  }

  /// Runs one request under the retry policy: `0x01` waits and retries, a request the core never
  /// answered retries with a wider window, and every other failure is final.
  ///
  /// A retry is also the signal the window listens for: it drops back to one command in flight, so
  /// the run never stays wide after the first sign that the wire is not keeping up.
  Future<T> _exchange<T>(
    String what,
    Future<T> Function(Duration timeout) call,
  ) async {
    var timeout = requestTimeout;
    var wait = busyBackoff;
    var busy = 0;
    var lost = 0;
    while (true) {
      try {
        return await call(timeout);
      } on PassthroughFailure catch (failure) {
        final run = _run;
        switch (failure.reason) {
          case PassthroughReason.busy:
            busy++;
            if (run != null) {
              run.busyRetries++;
              run.window.backOff();
            }
            if (busy >= busyAttempts) rethrow;
            await Future<void>.delayed(wait);
            wait = Duration(
              microseconds: math.min(
                wait.inMicroseconds * 2,
                busyBackoffCap.inMicroseconds,
              ),
            );
          case PassthroughReason.linkLost:
            lost++;
            if (run != null) {
              run.linkRetries++;
              run.window.backOff();
            }
            if (lost >= linkAttempts) rethrow;
            await Future<void>.delayed(wait);
            timeout = _grow(timeout);
          case PassthroughReason.malformed:
          case PassthroughReason.nodeSilent:
          case PassthroughReason.nodeRefused:
          case PassthroughReason.unreported:
            rethrow;
        }
      }
    }
  }

  /// The fault a failure maps to, for the ones that end a run.
  static FlashFault _faultOf(PassthroughReason reason) => switch (reason) {
    PassthroughReason.busy => FlashFault.busy,
    PassthroughReason.malformed => FlashFault.malformed,
    PassthroughReason.nodeSilent => FlashFault.nodeSilent,
    PassthroughReason.nodeRefused => FlashFault.nodeRefused,
    PassthroughReason.unreported => FlashFault.unreportedRefusal,
    PassthroughReason.linkLost => FlashFault.coreSilent,
  };

  /// The identify body's geometry, or a refusal: a bootloader that reports no plausible page size
  /// is a pre-v2 one and nothing else is sent to it.
  static BootloaderIdentity _checked(BootloaderIdentity id) {
    if (!Bootloader.pageSizePlausible(id.pageSize) ||
        id.appSize <= 0 ||
        id.appSize % id.pageSize != 0) {
      throw FlashAborted(
        'the bootloader reports an app space of ${id.appSize} B and a page size of '
        '${id.pageSize} B, which is not a usable geometry - it is a pre-v2 bootloader '
        '(the page size is where the old protocol kept its 32-byte name), so nothing was '
        'written',
        fault: FlashFault.oldBootloader,
      );
    }
    return id;
  }

  /// Asks the device to identify itself. Null when the node did not answer (the core's `0x03`),
  /// so a page can show "no bootloader reply" for a node that is simply not in bootloader mode;
  /// throws [FlashAborted] when the answer is a pre-v2 bootloader.
  Future<BootloaderIdentity?> identify() async {
    final BootloaderIdentity? id;
    try {
      id = await _exchange('identify', transport.identify);
    } on PassthroughFailure catch (failure) {
      if (failure.reason == PassthroughReason.nodeSilent ||
          failure.reason == PassthroughReason.linkLost) {
        return null;
      }
      throw FlashAborted(failure.message, fault: _faultOf(failure.reason));
    }
    return id == null ? null : _checked(id);
  }

  /// Reads one 32-byte chunk, with the request policy applied.
  Future<Uint8List> readChunk(int offset) async {
    final clock = Stopwatch()..start();
    try {
      return await _exchange('read 0x${offset.toRadixString(16)}', (t) {
        return transport.readChunk(offset, t);
      });
    } finally {
      _run?.recordRead(clock.elapsed);
    }
  }

  /// Blanks one page, with the request policy applied.
  Future<int> erasePage(int offset) async {
    final clock = Stopwatch()..start();
    try {
      return await _exchange('erase 0x${offset.toRadixString(16)}', (t) {
        return transport.erasePage(offset, t);
      });
    } finally {
      _run?.recordErase(clock.elapsed);
    }
  }

  /// Writes one 32-byte chunk and says whether the device confirmed it.
  Future<WriteAck> writeChunk(int offset, List<int> data) async {
    final clock = Stopwatch()..start();
    try {
      return await _exchange('write 0x${offset.toRadixString(16)}', (t) {
        return transport.writeChunk(offset, Bootloader.padPayload(data), t);
      });
    } finally {
      _run?.recordWrite(clock.elapsed);
    }
  }

  /// The CRC of `[0, length)` of the app region.
  Future<int> crc(int length) async {
    final clock = Stopwatch()..start();
    try {
      return await _exchange('CRC of $length B', (t) {
        return transport.crc(length, t);
      });
    } finally {
      _run?.recordCrc(clock.elapsed);
    }
  }

  /// Flashes [image] and verifies it with two measures.
  ///
  /// [maxImageSize] refuses an image the device's app space cannot hold before anything is sent;
  /// [expectedCrc] is optional and must equal the host's CRC of the image (a caller that computed
  /// it independently - the two must agree, or the value is a stale one and the run is refused
  /// rather than compared against it). It is the same number the device answers for `[0,
  /// image.length)`. [deadline] bounds the run as a whole and
  /// [isCancelled] is the user's way out; both are checked between requests.
  Future<FlashResult> flash(
    Uint8List image, {
    int? maxImageSize,
    int? expectedCrc,
    void Function(FlashProgress progress)? onProgress,
    Duration deadline = flashDeadline,
    bool Function()? isCancelled,
  }) async {
    if (maxImageSize != null && image.length > maxImageSize) {
      throw ArgumentError(
        'image is ${image.length} bytes; the device app space is $maxImageSize',
      );
    }
    if (image.isEmpty) {
      throw ArgumentError('image is empty: there is nothing to upload');
    }
    try {
      return await _flash(
        image,
        expectedCrc: expectedCrc,
        deadline: deadline,
        isCancelled: isCancelled,
        onProgress: onProgress,
      );
    } on PassthroughFailure catch (failure) {
      throw FlashAborted(failure.message, fault: _faultOf(failure.reason));
    }
  }

  /// Flashes a `.fw.zip` package: verifies its manifest, extracts the image, and runs the
  /// flash sequence. Returns a [FlashResult] that includes the manifest's [version],
  /// [buildCommit] and [target] for the progress UI.
  ///
  /// The package bytes are checked by [verifyFirmwarePackage] against [expectedTarget] (the
  /// route's target: [routeTarget]). A package that fails any check throws [PackageRefused]
  /// with every failed check's sentence - nothing is written. A bare image (not a `.fw.zip`)
  /// is refused by name.
  ///
  /// On success the image from the manifest is flashed with the same sequence as [flash]:
  /// identify, the identity CRC, the delta write, two measures, up to five correction rounds.
  ///
  /// The run's CRC covers `[0, image length)` - the image and nothing else - so the manifest's
  /// `crc32` IS that value and is passed as the expected CRC: the digest the manifest recorded and
  /// the digest the device answers are now the same number, and a package that disagrees with
  /// itself is refused before anything is written. `crc32_padded` is still checked by
  /// [verifyFirmwarePackage] (it pins the image's own 32-byte chunk padding, which the write path
  /// sends), but the run does not compare the device against it: nothing past the image's length is
  /// measured.
  Future<FlashResult> flashPackage(
    Uint8List packageBytes, {
    required String expectedTarget,
    String name = '',
    void Function(FlashProgress progress)? onProgress,
    Duration deadline = flashDeadline,
    bool Function()? isCancelled,
  }) async {
    // Verify the package and extract the manifest info.
    final package = verifyFirmwarePackage(
      bytes: packageBytes,
      expectedTarget: expectedTarget,
      name: name,
    );

    // Flash the image from the package. The manifest's `crc32` is over exactly the bytes the run's
    // CRC request covers, so it is handed over as the expected value (see above).
    // maxImageSize is omitted - the flash run checks against the device's app space after
    // identify.
    final result = await flash(
      package.image,
      expectedCrc: package.crc32,
      deadline: deadline,
      isCancelled: isCancelled,
      onProgress: onProgress,
    );

    // Return a new FlashResult that includes the manifest metadata.
    return FlashResult(
      verify: result.verify,
      pagesCompared: result.pagesCompared,
      pagesKept: result.pagesKept,
      pagesWritten: result.pagesWritten,
      pagesBlanked: result.pagesBlanked,
      pagesProtected: result.pagesProtected,
      chunksWritten: result.chunksWritten,
      chunksSkipped: result.chunksSkipped,
      correctionRounds: result.correctionRounds,
      rounds: result.rounds,
      alreadyCurrent: result.alreadyCurrent,
      stats: result.stats,
      version: package.version,
      buildCommit: package.buildCommit,
      target: package.target,
    );
  }

  Future<FlashResult> _flash(
    Uint8List image, {
    int? expectedCrc,
    required Duration deadline,
    bool Function()? isCancelled,
    void Function(FlashProgress progress)? onProgress,
  }) async {
    final started = DateTime.now();
    final run = _Run(window: CommandWindow(limit: transport.wireDepth));
    _run = run;
    run.total.start();
    var reads = 0;

    void checkRun(String phase) {
      if (isCancelled?.call() ?? false) {
        throw FlashAborted(
          'you cancelled it while $phase',
          fault: FlashFault.cancelled,
        );
      }
      if (DateTime.now().difference(started) > deadline) {
        throw FlashAborted(
          'it passed its ${deadline.inMinutes} minute deadline while $phase',
          fault: FlashFault.deadline,
        );
      }
    }

    // 1. Identify: nothing is sent to a device that does not answer, and nothing at all to one
    //    that speaks the pre-v2 encoding.
    checkRun('identifying');
    BootloaderIdentity? identity;
    final identifyClock = Stopwatch()..start();
    try {
      identity = await _exchange('identify', transport.identify);
    } on PassthroughFailure catch (failure) {
      throw FlashAborted(
        'identify failed: ${failure.message}',
        fault: _faultOf(failure.reason),
      );
    } finally {
      run.identifyTime += identifyClock.elapsed;
    }
    if (identity == null) {
      throw const FlashAborted(
        'the node did not answer identify: it is not in bootloader mode, or it is not there',
        fault: FlashFault.noAnswer,
      );
    }
    final id = _checked(identity);
    final pageSize = id.pageSize;
    final appSize = id.appSize;
    if (image.length > appSize) {
      throw ArgumentError(
        'image is ${image.length} bytes; ${id.name} has an app space of $appSize',
      );
    }
    // The image's own pages end at a whole page.
    final imageEnd = Bootloader.paddedLength(image.length);
    if (imageEnd > appSize) {
      throw ArgumentError(
        'image is ${image.length} bytes, which needs ${imageEnd - appSize} bytes more than '
        'the $appSize byte app space to fill its last page',
      );
    }

    // The model the run writes: the image, padded with 0xFF to whole chunks (that is what a chunk
    // write puts in the image's last, partial chunk). The tail past `imageEnd` is NOT modelled any
    // more - nothing reads it, nothing blanks it, and the CRC does not cover it (see the library
    // doc: a shrinking image can leave stale bytes there).
    final space = Uint8List(imageEnd)..fillRange(0, imageEnd, 0xFF);
    space.setRange(0, image.length, image);

    // The range both measures cover: the image's own length, byte for byte. Not the padded length:
    // the chunk padding is 0xFF by construction and vouching for it would vouch for bytes the
    // caller never supplied.
    final covered = image.length;

    // The CRC the device has to answer: the host's CRC of the image, over the same length the
    // request carries. It is also the identity check below, so it is computed before anything is
    // sent but the identify.
    final expected = Bootloader.crc32(image);
    if (expectedCrc != null && expectedCrc != expected) {
      throw ArgumentError(
        'the caller\'s expected CRC ${_hex32(expectedCrc)} is not this image\'s '
        '${_hex32(expected)} - the value does not describe the ${image.length} byte image',
      );
    }

    // The pages the image spans - a page need not divide the image's end (a 4 KB sector and a
    // 741 KB core image), so this rounds up: `imageEnd ~/ pageSize` under-reported the core's
    // comparison by one page.
    final pages = (imageEnd + pageSize - 1) ~/ pageSize;

    // 2. The identity check, before a single page is read: one CRC over the image's own length.
    //    A match is the whole answer - the device holds what is being installed - and the run ends
    //    here with nothing read, erased or written. It is what keeps a no-change update at ~60 ms
    //    instead of the 22.0 s a compare pass costs on the DAS (`t_6fb8d344`).
    onProgress?.call(
      const FlashProgress(phase: FlashPhase.checking, completed: 0, total: 1),
    );
    int? identityCrc;
    try {
      identityCrc = await crc(covered);
    } on PassthroughFailure catch (failure) {
      // A core older than the reason table answers a FAIL with no reason byte. That is the one CRC
      // failure the run tolerates: with no digest the compare pass decides, and the read-back is
      // then the only measure. A node that REFUSES the length stops the run by name (the two ends
      // disagree about the protocol), and so does every other failure.
      if (failure.reason != PassthroughReason.unreported) rethrow;
    }
    onProgress?.call(
      const FlashProgress(phase: FlashPhase.checking, completed: 1, total: 1),
    );
    if (identityCrc == expected) {
      run.total.stop();
      onProgress?.call(
        FlashProgress(phase: FlashPhase.done, completed: pages, total: pages),
      );
      return FlashResult(
        verify: FlashVerifyResult(
          outcome: FlashVerifyOutcome.confirmed,
          crc: identityCrc,
          expectedCrc: expected,
          readBacks: 0,
          reads: 0,
        ),
        pagesCompared: pages,
        pagesKept: pages,
        pagesWritten: 0,
        pagesBlanked: 0,
        pagesProtected: 0,
        chunksWritten: 0,
        chunksSkipped: 0,
        correctionRounds: 0,
        rounds: 0,
        alreadyCurrent: true,
        stats: run.stats(),
      );
    }

    // 3. Compare, page by page: only the pages that differ are written at all. The reads are
    //    batched across pages at the same chunk position, so a window of two hides one request's
    //    turnaround without reading a chunk the diff would not have read anyway. A page stops at
    //    its first differing chunk; what it read is kept as its blankness, which is what the erase
    //    decision uses below.
    final differing = <int>[];
    final readBlank = <int, List<bool>>{};
    final matching = List<bool>.filled(pages, true);
    final needed = List<int>.generate(pages, (page) {
      final start = page * pageSize;
      final end = math.min(start + pageSize, covered);
      if (end <= start) return 0;
      return (end - start + Bootloader.payloadSize - 1) ~/ Bootloader.payloadSize;
    });
    final chunksPerPage = math.max(1, pageSize ~/ Bootloader.payloadSize);
    for (var level = 0; level < chunksPerPage; level++) {
      checkRun('comparing');
      final offsets = <int>[];
      final owners = <int>[];
      for (var page = 0; page < pages; page++) {
        if (!matching[page] || level >= needed[page]) continue;
        offsets.add(page * pageSize + level * Bootloader.payloadSize);
        owners.add(page);
      }
      if (offsets.isEmpty) continue;
      final answers = <int, Uint8List>{};
      await _readMany(
        offsets,
        phase: 'comparing',
        countRead: () => reads++,
        checkRun: checkRun,
        onData: (offset, data) => answers[offset] = data,
      );
      for (var i = 0; i < owners.length; i++) {
        final page = owners[i];
        final at = offsets[i];
        final data = answers[at]!;
        final want = math.min(Bootloader.payloadSize, covered - at);
        final whole = data.length == Bootloader.payloadSize;
        // Keyed by the page's first byte, which is what [differing] and the read-back report hold
        // and what [_writePage] is called with - one keying, so the erase decision reuses these.
        (readBlank[page * pageSize] ??= <bool>[]).add(whole && _allErased(data));
        if (_firstDifference(data, space, at, want) != null) {
          matching[page] = false;
          differing.add(page * pageSize);
        }
      }
      // A page is decided once it differs, or once its last chunk has been compared.
      var decided = 0;
      for (var page = 0; page < pages; page++) {
        if (!matching[page] || level + 1 >= needed[page]) decided++;
      }
      onProgress?.call(
        FlashProgress(
          phase: FlashPhase.comparing,
          completed: decided,
          total: pages,
        ),
      );
    }
    differing.sort();
    final kept = pages - differing.length;

    // 4. Write the pages that differ, erasing only those (and only when the page is not already
    //    blank). There is no tail pass after this: the pages past the image are left as they are
    //    (owner's ruling, 2026-12-03 - see the library doc).
    var chunksWritten = 0;
    var chunksSkipped = 0;
    var pagesWritten = 0;
    final writtenChunks = <int>[];
    for (var i = 0; i < differing.length; i++) {
      checkRun('writing');
      await _writePage(
        differing[i],
        pageSize,
        space,
        readBlank: readBlank[differing[i]] ?? const <bool>[],
        onChunk: (written, skipped) {
          chunksWritten += written;
          chunksSkipped += skipped;
        },
        onWrote: writtenChunks.add,
      );
      pagesWritten++;
      onProgress?.call(
        FlashProgress(
          phase: FlashPhase.writing,
          completed: i + 1,
          total: differing.length,
        ),
      );
    }

    // 5. Two measures, then up to five correction rounds on the pages the read-back names. The
    //    read-back covers the chunks this run wrote: the CRC already vouches for the rest.
    var rounds = 0;
    var corrections = 0;
    late FlashVerifyResult verify;
    if (differing.isEmpty) {
      // Nothing differs, so nothing was written. With no CRC from the node the compare pass read
      // the whole image back and is the measure; with a CRC that disagreed, the node's digest and
      // its own bytes contradict each other and no rewrite can settle that - the run reports both
      // and does not pick a side.
      final finding = FlashVerifyResult(
        outcome: identityCrc == null
            ? FlashVerifyOutcome.readBackOnly
            : FlashVerifyOutcome.bothDiffer,
        crc: identityCrc,
        expectedCrc: expected,
        readBacks: identityCrc == null ? 1 : 0,
        reads: reads,
        differences: null,
      );
      if (!finding.clean) {
        throw FlashAborted(
          '${finding.outcome.label}: ${finding.note}',
          fault: FlashFault.verifyMismatch,
        );
      }
      verify = finding;
    } else {
      verify = await _measure(
        space,
        covered: covered,
        pageSize: pageSize,
        expected: expected,
        readBack: writtenChunks,
        countRead: () => reads++,
        checkRun: checkRun,
        onProgress: onProgress,
      );
      rounds = 1;
      while (!verify.clean) {
        final report = verify.differences;
        if (report == null || report.count == 0) {
          // The measures disagree but not one byte differs: nothing a rewrite could settle. Report
          // both and stop - the run does not pick a side.
          throw FlashAborted(
            '${verify.outcome.label}: ${verify.note}',
            fault: FlashFault.verifyMismatch,
          );
        }
        if (rounds > correctionRounds) {
          throw FlashAborted(
            'five correction rounds and the image still does not read back: '
            '${report.summary} (${verify.outcome.label}: ${verify.note})',
            fault: FlashFault.verifyMismatch,
            mismatches: report,
          );
        }
        // Correct exactly the pages the read-back flagged. Every page it can name is inside the
        // image, which the device will erase and rewrite - there is no protected tail any more.
        final targets = report.pages;
        writtenChunks.clear();
        for (var i = 0; i < targets.length; i++) {
          checkRun('correcting');
          await _writePage(
            targets[i],
            pageSize,
            space,
            // The page holds image bytes (it was just written), so there is nothing to learn from
            // reading it: it needs the erase.
            readBlank: const <bool>[false],
            onChunk: (written, skipped) {
              chunksWritten += written;
              chunksSkipped += skipped;
              corrections += written;
            },
            onWrote: writtenChunks.add,
          );
          pagesWritten++;
          onProgress?.call(
            FlashProgress(
              phase: FlashPhase.correcting,
              completed: i + 1,
              total: targets.length,
              mismatches: report.count,
            ),
          );
        }
        verify = await _measure(
          space,
          covered: covered,
          pageSize: pageSize,
          expected: expected,
          readBack: writtenChunks,
          countRead: () => reads++,
          checkRun: checkRun,
          onProgress: onProgress,
        );
        rounds++;
      }
    }

    run.total.stop();
    onProgress?.call(
      FlashProgress(
        phase: FlashPhase.done,
        completed: imageEnd ~/ Bootloader.payloadSize,
        total: imageEnd ~/ Bootloader.payloadSize,
      ),
    );
    return FlashResult(
      verify: FlashVerifyResult(
        outcome: verify.outcome,
        crc: verify.crc,
        expectedCrc: expected,
        readBacks: verify.readBacks,
        reads: reads,
        differences: verify.differences,
        corrected: corrections,
      ),
      pagesCompared: pages,
      pagesKept: kept,
      pagesWritten: pagesWritten,
      pagesBlanked: 0,
      pagesProtected: 0,
      chunksWritten: chunksWritten,
      chunksSkipped: chunksSkipped,
      correctionRounds: rounds == 0 ? 0 : rounds - 1,
      rounds: rounds,
      stats: run.stats(),
    );
  }

  /// Verifies the device's image against [image] WITHOUT writing a byte.
  ///
  /// Both measures cover `[0, image.length)` - the range the CRC request names - and nothing past
  /// it: the tail is whatever the device holds, and this pass neither reads nor vouches for it.
  Future<FlashVerifyResult> verify(Uint8List image) async {
    _run = _Run(window: CommandWindow(limit: transport.wireDepth));
    final BootloaderIdentity? identity;
    try {
      identity = await _exchange('identify', transport.identify);
    } on PassthroughFailure catch (failure) {
      throw FlashAborted(
        'identify failed: ${failure.message}',
        fault: _faultOf(failure.reason),
      );
    }
    if (identity == null) {
      throw const FlashAborted(
        'the node did not answer identify: it is not in bootloader mode, or it is not there',
        fault: FlashFault.noAnswer,
      );
    }
    final id = _checked(identity);
    final imageEnd = Bootloader.paddedLength(image.length);
    if (imageEnd > id.appSize) {
      throw ArgumentError(
        'image is ${image.length} bytes; ${id.name} has an app space of ${id.appSize}',
      );
    }
    final space = Uint8List(imageEnd)..fillRange(0, imageEnd, 0xFF);
    space.setRange(0, image.length, image);
    var reads = 0;
    final result = await _measure(
      space,
      covered: image.length,
      pageSize: id.pageSize,
      expected: Bootloader.crc32(image),
      countRead: () => reads++,
    );

    return FlashVerifyResult(
      outcome: result.outcome,
      crc: result.crc,
      expectedCrc: result.expectedCrc,
      readBacks: result.readBacks,
      reads: reads,
      differences: result.differences,
    );
  }

  /// Jumps the device from bootloader mode back to its application.
  /// Returns true when the jump ack was received.
  Future<bool> jump() => _exchange('jump', transport.jump);

  /// Puts the addressed node into bootloader mode by sending Device service CID 4.
  /// Returns true if the device acknowledged and entered bootloader mode.
  Future<bool> enterBootloader() => _exchange('enter bootloader', transport.enterBootloader);

  // --- the two measures ------------------------------------------------------

  /// One verification of [space], of which only the first [covered] bytes count: the CRC over that
  /// range, then a read-back of [readBack] - the chunks this round wrote - or of the whole range
  /// when it is null or when the node answered no CRC at all. Read-only.
  Future<FlashVerifyResult> _measure(
    Uint8List space, {
    required int covered,
    required int pageSize,
    required int expected,
    List<int>? readBack,
    required void Function() countRead,
    void Function(String phase)? checkRun,
    void Function(FlashProgress progress)? onProgress,
  }) async {
    checkRun?.call('verifying');
    onProgress?.call(
      FlashProgress(phase: FlashPhase.verifying, completed: 0, total: 2),
    );

    // (a) The CRC: one exchange over `[0, covered)`, the range the request names. A core older than
    //     the reason table answers a FAIL with no reason byte (`unreported`), which leaves the
    //     read-back as the only measure; every other failure - including the device REFUSING the
    //     length - ends the run, because a refusal means the two ends disagree about the protocol.
    int? crc;
    try {
      crc = await this.crc(covered);
    } on PassthroughFailure catch (failure) {
      if (failure.reason != PassthroughReason.unreported) rethrow;
    }
    onProgress?.call(
      FlashProgress(phase: FlashPhase.verifying, completed: 1, total: 2),
    );

    // The chunks to read back, in offset order. [readBack] is what this round wrote - the CRC
    // vouches for everything else. With NO CRC the read-back is the only measure, so it covers the
    // whole image: a narrowed pass would leave bytes vouched for by nobody.
    final offsets = crc == null
        ? _chunkOffsets(covered)
        : (readBack ?? _chunkOffsets(covered));
    final total = offsets.length;

    // (b) The read-back, whatever the CRC said: a CRC that matches while a byte differs is a
    //     finding, not something to skip the pass over.
    final found = <FlashMismatch>[];
    await _readMany(
      offsets,
      countRead: countRead,
      checkRun: checkRun,
      onData: (offset, data) {
        // The image's own bytes only: a chunk past `covered` is this upload's 0xFF padding, which
        // the CRC does not cover either.
        final left = covered - offset;
        if (left <= 0) return;
        final length = left < Bootloader.payloadSize
            ? left
            : Bootloader.payloadSize;
        final byteAt = _firstDifference(data, space, offset, length);
        if (byteAt == null) return;
        found.add(
          byteAt < 0
              ? FlashMismatch(offset, length: data.length)
              : FlashMismatch(
                  offset,
                  at: byteAt,
                  expected: space[offset + byteAt],
                  actual: data[byteAt],
                ),
        );
      },
      onDone: (done) => onProgress?.call(
        FlashProgress(
          phase: FlashPhase.verifying,
          completed: done,
          total: total,
          mismatches: found.length,
        ),
      ),
    );

    final differences = found.isEmpty
        ? null
        : FlashVerifyReport(total: total, all: found, pageSize: pageSize);
    final FlashVerifyOutcome outcome;
    if (crc == null) {
      outcome = FlashVerifyOutcome.readBackOnly;
    } else if (crc == expected) {
      outcome = found.isEmpty
          ? FlashVerifyOutcome.confirmed
          : FlashVerifyOutcome.crcAgreesReadBackDiffers;
    } else {
      outcome = found.isEmpty
          ? FlashVerifyOutcome.crcDiffersReadBackAgrees
          : FlashVerifyOutcome.bothDiffer;
    }
    return FlashVerifyResult(
      outcome: outcome,
      crc: crc,
      expectedCrc: expected,
      readBacks: 1,
      reads: total,
      differences: differences,
    );
  }

  /// Reads [offsets] in order, keeping up to the window's depth in flight, and hands each answer to
  /// [onData] as it arrives (still in `offsets` order).
  ///
  /// Sequential when the window is one - which is what the passthrough transport's wire depth says,
  /// so the DAS path is byte-for-byte the run it always was. A batch that fails is abandoned whole
  /// (every answer in it is dropped), the window drops back to one, and the request policy's own
  /// retry decides whether the run goes on - reads have no side effect, so a re-read is free of
  /// consequences beyond its latency.
  Future<void> _readMany(
    List<int> offsets, {
    required void Function(int offset, Uint8List data) onData,
    void Function()? countRead,
    void Function(String phase)? checkRun,
    void Function(int done)? onDone,
    String phase = 'reading',
  }) async {
    final window = _run?.window ?? CommandWindow();
    var done = 0;
    var i = 0;
    while (i < offsets.length) {
      checkRun?.call(phase);
      final step = math.min(window.depth, offsets.length - i);
      if (step <= 1) {
        final data = await readChunk(offsets[i]);
        countRead?.call();
        onData(offsets[i], data);
        onDone?.call(++done);
        i++;
        window.grow();
        continue;
      }
      final pending = <Future<Uint8List>>[
        for (var k = 0; k < step; k++) readChunk(offsets[i + k]),
      ];
      final answers = <Uint8List>[];
      Object? failure;
      StackTrace? failureStack;
      for (final future in pending) {
        try {
          answers.add(await future);
        } catch (error, stack) {
          failure ??= error;
          failureStack ??= stack;
        }
      }
      if (failure != null) {
        // The request policy already retried what it retries; this hands the caller the same
        // failure it would have seen on a sequential run, with its own stack.
        window.backOff();
        Error.throwWithStackTrace(failure, failureStack ?? StackTrace.current);
      }
      for (var k = 0; k < step; k++) {
        countRead?.call();
        onData(offsets[i + k], answers[k]);
        onDone?.call(++done);
      }
      i += step;
      window.grow();
    }
  }

  /// The chunk offsets of a covered range: one per 32-byte payload, ascending.
  static List<int> _chunkOffsets(int covered) => <int>[
    for (var at = 0; at < covered; at += Bootloader.payloadSize) at,
  ];

  /// Erases the page at [page] - unless it already reads blank - and writes the chunks of [space]
  /// that page needs. The page's chunks go out in offset order; a page with nothing to program is
  /// skipped whole and stays erased.
  ///
  /// **The erase is skipped when the page already reads blank.** [readBlank] is what the compare
  /// pass read of this page's chunks, in order, so the chunks it already read are not read again;
  /// only the ones it did not are, and only when the first one read was blank (a page whose first
  /// chunk holds bytes is certainly not erased). Programming over erased flash is exactly what the
  /// erase would have made possible, so the erase is dead work. See the library doc for the trade.
  ///
  /// **A page that fails to program is re-sent once.** On the DAS (a page of `2 x payloadSize`,
  /// programmed once when its second chunk arrives) a lost ack leaves a held half that nothing can
  /// join, so the recovery is erase + BOTH halves; on a 4 KB sector, programmed chunk by chunk,
  /// re-sending the page's chunks is idempotent and no erase is needed. The run allows a bounded
  /// number of these ([_Run.writeRetryBudget]) and aborts the cycle by name after that - a page is
  /// never skipped.
  ///
  /// The whole-page rule is keyed on the geometry from identify, never on a device name: what the
  /// write has to do follows from how the page is programmed, not from which part it is.
  Future<void> _writePage(
    int page,
    int pageSize,
    Uint8List space, {
    required List<bool> readBlank,
    required void Function(int written, int skipped) onChunk,
    required void Function(int offset) onWrote,
  }) async {
    // Whether the device commits this page only when its last chunk arrives.
    final programmesWhole = pageSize == 2 * Bootloader.payloadSize;
    // The chunks this page writes, in offset order. A whole-page device is sent all of them even
    // where the model ends first (the image's last page): the erase blanked those bytes and a 0xFF
    // write leaves them blank. A per-chunk device stops at the model's end, because chunks past it
    // are not the upload's - they stay as the sector holds them.
    final offsets = <int>[];
    for (var off = 0; off < pageSize; off += Bootloader.payloadSize) {
      final at = page + off;
      if (at >= space.length && !programmesWhole) break;
      offsets.add(at);
    }
    var written = 0;
    var skipped = 0;

    Future<void> program() async {
      final chunks = offsets.map((at) => _chunkOf(space, at)).toList();
      // A page with nothing to program is skipped entirely: it is blank already.
      final pageBlank = chunks.every(_allErased);
      for (var i = 0; i < offsets.length; i++) {
        final chunk = chunks[i];
        // Both halves of a whole-page device's page go out, blank or not; a per-chunk device's
        // blank chunk does not.
        if (pageBlank || (!programmesWhole && _allErased(chunk))) {
          skipped++;
          continue;
        }
        final ack = await writeChunk(offsets[i], chunk);
        if (!ack.accepted) {
          // One failure type for both geometries: the node refused the chunk (on the DAS that is
          // "the half you sent joined nothing", which a re-sent page settles).
          throw PassthroughFailure(
            PassthroughReason.nodeRefused,
            'write 0x${offsets[i].toRadixString(16)}'
            '${ack.pageFailed ? ' (the page is not blank)' : ''}',
            code: PassthroughReason.nodeRefused.code,
          );
        }
        written++;
        onWrote(offsets[i]);
      }
    }

    if (await _pageReadsBlank(page, pageSize, readBlank)) {
      final run = _run;
      if (run != null) run.erasesSkipped++;
    } else {
      final acked = await erasePage(page);
      if (acked != page) {
        throw FlashAborted(
          'the node acknowledged an erase of 0x${acked.toRadixString(16)} for the page '
          '0x${page.toRadixString(16)}',
          fault: FlashFault.nodeRefused,
        );
      }
    }

    try {
      await program();
    } on PassthroughFailure catch (failure) {
      if (failure.reason != PassthroughReason.nodeRefused ||
          !(_run?.spendWriteRetry() ?? false)) {
        rethrow;
      }
      // A re-send is only safe once the window is sequential again: a half-sent page must not
      // share the wire with the request that failed.
      _run?.window.backOff();
      if (programmesWhole) {
        final acked = await erasePage(page);
        if (acked != page) {
          throw FlashAborted(
            'the node acknowledged an erase of 0x${acked.toRadixString(16)} for the page '
            '0x${page.toRadixString(16)} while re-sending it',
            fault: FlashFault.nodeRefused,
          );
        }
      }
      await program();
    }
    onChunk(written, skipped);
  }

  /// Whether the page at [page] reads blank everywhere, given the blankness the compare pass
  /// already knows ([known], in chunk order). Only the chunks it did not read are read here, and
  /// only until one of them is not blank.
  Future<bool> _pageReadsBlank(
    int page,
    int pageSize,
    List<bool> known,
  ) async {
    final chunks = math.max(1, pageSize ~/ Bootloader.payloadSize);
    for (var i = 0; i < chunks; i++) {
      if (i < known.length) {
        if (!known[i]) return false;
        continue;
      }
      final data = await readChunk(page + i * Bootloader.payloadSize);
      if (data.length != Bootloader.payloadSize || !_allErased(data)) {
        return false;
      }
    }
    return true;
  }

  /// A whole payload chunk's worth of [space] starting at [at], 0xFF past the model's end - what
  /// the erase leaves in a page's tail when the image stops before the page does.
  static List<int> _chunkOf(Uint8List space, int at) {
    final out = Uint8List(Bootloader.payloadSize)
      ..fillRange(0, Bootloader.payloadSize, 0xFF);
    final n = math.min(Bootloader.payloadSize, space.length - at);
    if (n > 0) out.setRange(0, n, space.sublist(at, at + n));
    return out;
  }

  static bool _allErased(List<int> bytes) {
    for (final b in bytes) {
      if (b != 0xFF) return false;
    }
    return true;
  }

  /// The first byte of [data] that differs from [want] at [offset] over [length] bytes, or -1 when
  /// the device answered fewer than [length] bytes (a short read), or null when they are identical.
  ///
  /// [length] is how much of the chunk belongs to the covered range: the image's last chunk is
  /// compared as far as the image goes, so a 32-byte answer is normal there and only a shorter one
  /// is a short read.
  static int? _firstDifference(
    List<int> data,
    List<int> want,
    int offset,
    int length,
  ) {
    if (data.length < length || offset + length > want.length) return -1;
    for (var i = 0; i < length; i++) {
      if (data[i] != want[offset + i]) return i;
    }
    return null;
  }
}

/// One flash run's counters, its timings and its window.
///
/// Created by [BootloaderClient._flash] and dropped with the run, so two uploads through the same
/// client never add their numbers together. Outside a run the client records nothing - a probe's
/// single request allocates no counters.
class _Run {
  _Run({required this.window});

  final CommandWindow window;
  final Stopwatch total = Stopwatch();
  Duration identifyTime = Duration.zero;
  Duration readTime = Duration.zero;
  Duration eraseTime = Duration.zero;
  Duration writeTime = Duration.zero;
  Duration crcTime = Duration.zero;

  int reads = 0;
  int erases = 0;
  int writes = 0;
  int crcs = 0;
  int erasesSkipped = 0;
  int writeRetries = 0;
  int linkRetries = 0;
  int busyRetries = 0;

  /// Page re-sends one run may spend before a refused write is final.
  static const int writeRetryBudget = 3;
  int _writeRetriesSpent = 0;

  /// Claims one page re-send, or says the run's budget is spent.
  bool spendWriteRetry() {
    if (_writeRetriesSpent >= writeRetryBudget) return false;
    _writeRetriesSpent++;
    writeRetries++;
    return true;
  }

  void recordRead(Duration elapsed) {
    readTime += elapsed;
    reads++;
    window.observe(elapsed);
  }

  void recordErase(Duration elapsed) {
    eraseTime += elapsed;
    erases++;
  }

  void recordWrite(Duration elapsed) {
    writeTime += elapsed;
    writes++;
  }

  void recordCrc(Duration elapsed) {
    crcTime += elapsed;
    crcs++;
  }

  FlashStats stats() => FlashStats(
    elapsed: total.elapsed,
    identifyTime: identifyTime,
    readTime: readTime,
    eraseTime: eraseTime,
    writeTime: writeTime,
    crcTime: crcTime,
    reads: reads,
    erases: erases,
    writes: writes,
    crcs: crcs,
    erasesSkipped: erasesSkipped,
    writeRetries: writeRetries,
    linkRetries: linkRetries,
    busyRetries: busyRetries,
    window: window.depth,
    windowLimit: window.limit,
  );
}
