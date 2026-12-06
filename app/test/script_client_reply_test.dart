/// The Script service answers its management verbs with a CODE, not with the packet's SUCCESS flag
/// (`Docs/Services/Script.md`, "Management Commands (050x)": CID 1 sends `Refusal code (uint8), Item
/// (uint16)`, CIDs 2, 4, 6 and 7 a `Result code (uint8)`, and 0 means the request was carried out).
///
/// A carried-out answer therefore arrives with NEITHER packet flag - the firmware renders it through
/// `SendResponse`, whose status defaults to 0 - and `PacketResponse.ok` (`success && !fail`) reads
/// no flags as a failure. So every carried-out load, unload and start on a healthy core was
/// reported false with `trace.fault == null` (card t_48d638ad), the archive reload aborted on the
/// "refused" unload and the bring-up counted a loaded script as one that would not load.
///
/// These cases pin the reading the client must apply, one per reply kind a device can send: code 0
/// (carried out), a refusal code with its item, FLAG_FAIL, an answer carrying no code, and no answer
/// at all. The transcripts are printed on purpose: the card asks for what each verb returned for
/// each reply kind, and a count in a test's name is not that.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_client.dart';
import 'package:tamuapp/core/script_emitter.dart' show ScriptRefusalCode;
import 'package:tamuapp/core/types.dart';

import 'support/fake_bus.dart';

/// The reply the firmware sends when it carried a management command out: code 0, no packet flag
/// at all (`SendResponse`'s status defaults to 0), so `success` and `fail` are both false.
PacketResponse carriedOut({bool carriesItem = false}) =>
    PacketResponse(payload: carriesItem ? const [0, 0, 0] : const [0], success: false, fail: false);

/// The reply the firmware sends for a refusal CODE: CID 1's code and item, or CIDs 2/4/6/7's code.
PacketResponse refusedWith(int code, {int item = 0}) => PacketResponse(
  payload: item == 0 && code <= 0xFF ? [code] : [code, item & 0xFF, item >> 8],
  success: false,
  fail: false,
);

/// A script device that answers each management CID with the reply a test scripts for it.
class _ScriptDevice extends FakeBus {
  /// The reply per CID (1, 2, 4, 6, 7).
  final Map<int, PacketResponse> replies = {};

  /// When true the request goes out and nothing comes back in time - the channel's own failure.
  bool silent = false;

  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async {
    if (silent) throw StateError('the frame was never acknowledged');
    return replies[functionCid] ?? carriedOut(carriesItem: functionCid == 1);
  }
}

void main() {
  late _ScriptDevice channel;
  late ScriptClient client;
  RequestChannel? previous;

  setUp(() {
    previous = requestChannel;
    channel = _ScriptDevice();
    installRequestChannel(channel);
    client = ScriptClient(deviceId: idFromString('39.1')!);
  });

  tearDown(() => installRequestChannel(previous));

  test('a carried-out answer is code 0 with no flag, and every verb reads it as a success', () async {
    // The exact shape a healthy core sends: the code byte, and no SUCCESS/FAIL flag.
    channel.replies[1] = carriedOut(carriesItem: true);
    channel.replies[2] = carriedOut();
    channel.replies[4] = carriedOut();
    channel.replies[6] = carriedOut();
    channel.replies[7] = carriedOut();

    final results = <(String, bool)>[
      ('load SCR_000 -> slot 0', await client.load(0, 0)),
      ('loadLowestFree SCR_000', await client.loadLowestFree(0)),
      ('unload slot 0', await client.unload(0)),
      ('setAction(start) slot 0', await client.setAction(0, ScriptAction.start)),
      ('setAction(stop) slot 0', await client.setAction(0, ScriptAction.stop)),
      ('moveToInstruction slot 0', await client.moveToInstruction(0, 12)),
      ('writeVariable slot 0', await client.writeVariable(0, 1, const [0, 0, 0, 1])),
    ];
    // Printed on purpose: the card asks what each verb returns for this reply kind.
    for (final (verb, ok) in results) {
      // ignore: avoid_print
      print('carried out (code 0, no flag): $verb -> $ok');
    }

    expect([for (final (_, ok) in results) ok], everyElement(isTrue));
    expect(
      channel.sent.map((r) => r.cid),
      [1, 1, 2, 4, 4, 6, 7],
      reason: 'each verb sent its own CID, and none was skipped',
    );
    expect(
      client.trace.fault,
      isNull,
      reason: 'a carried-out verb is not a fault of any kind',
    );
  });

  test('a refusal code is a failure that carries that code, not a swallowed one', () async {
    // Load into a slot that already holds a script: SCRIPT_REFUSE_OCCUPIED, item 3.
    channel.replies[1] = refusedWith(4, item: 3);
    expect(await client.load(3, 3), isFalse);
    var fault = client.trace.fault!;
    // ignore: avoid_print
    print('refusal: load -> false, ${fault.kind.word}, detail "${fault.detail}", '
        'bytes ${fault.payload}');
    expect(fault.kind, RequestFaultKind.codeRefused);
    expect(fault.payload, [4, 3, 0], reason: 'the code and item as they arrived');
    expect(fault.detail, 'SCRIPT_REFUSE_OCCUPIED (4), item 3');
    // The archive reload quotes this: a code-carrying refusal must not be rendered as FLAG_FAIL.
    final text = restoreCodeText(fault: fault);
    expect(text, contains('refused in the reply (code 0x040300)'), reason: text);
    expect(text, contains('SCRIPT_REFUSE_OCCUPIED (4), item 3'), reason: text);
    expect(text, isNot(contains('FLAG_FAIL')), reason: text);

    // Unload a slot that holds nothing: SCRIPT_REFUSE_ID.
    client.trace.clear();
    channel.replies[2] = refusedWith(ScriptRefusalCode.id);
    expect(await client.unload(9), isFalse);
    fault = client.trace.fault!;
    // ignore: avoid_print
    print('refusal: unload -> false, ${fault.kind.word}, detail "${fault.detail}"');
    expect(fault.kind, RequestFaultKind.codeRefused);
    expect(fault.detail, 'SCRIPT_REFUSE_ID (1)');

    // Start an argument the slot cannot take: SCRIPT_REFUSE_OPERAND.
    client.trace.clear();
    channel.replies[4] = refusedWith(ScriptRefusalCode.operand);
    expect(await client.setAction(0, ScriptAction.stop), isFalse);
    fault = client.trace.fault!;
    // ignore: avoid_print
    print('refusal: setAction -> false, ${fault.kind.word}, detail "${fault.detail}"');
    expect(fault.kind, RequestFaultKind.codeRefused);
    expect(fault.detail, 'SCRIPT_REFUSE_OPERAND (8)');
  });

  test('FLAG_FAIL is a failure, and it is not read as a result code', () async {
    channel.replies[2] = busRefused;
    expect(await client.unload(0), isFalse);
    final fault = client.trace.fault!;
    // ignore: avoid_print
    print('FLAG_FAIL: unload -> false, ${fault.kind.word}, '
        'code text "${restoreCodeText(fault: fault)}"');
    expect(fault.kind, RequestFaultKind.refused);
    expect(
      restoreCodeText(fault: fault),
      startsWith('FAIL (FLAG_FAIL 0x40'),
      reason: 'a hard refusal stays a hard refusal',
    );
  });

  test('an answer carrying no code is a failure, not a carried-out verb', () async {
    // Not a shape the Script service defines: the answer to these CIDs always carries a code.
    channel.replies[4] = busAccepted;
    expect(await client.setAction(0, ScriptAction.start), isFalse);
    final fault = client.trace.fault!;
    // ignore: avoid_print
    print('empty answer: setAction -> false, ${fault.kind.word}, "${fault.detail}"');
    expect(fault.kind, RequestFaultKind.unusable);
  });

  test('no reply is a failure, and the trace says the device did not answer', () async {
    channel.silent = true;
    expect(await client.setAction(0, ScriptAction.start), isFalse);
    final fault = client.trace.fault!;
    // ignore: avoid_print
    print('no reply: setAction -> false, ${fault.kind.word}');
    expect(fault.kind, RequestFaultKind.noReply);
  });

  test('no link is a failure, and it is the request layer\'s verdict', () async {
    installRequestChannel(null);
    expect(await client.unload(0), isFalse);
    final fault = client.trace.fault!;
    // ignore: avoid_print
    print('no link: unload -> false, ${fault.kind.word}');
    expect(fault.kind, RequestFaultKind.noLink);
  });

  test('the generic packet ok is untouched: no flag is still not ok', () {
    // The fix is Script-specific. Every other service keeps `ok = success && !fail`, which is what
    // this reply - perfectly successful for the Script service - reads as.
    expect(carriedOut().ok, isFalse);
    expect(const PacketResponse(payload: [0], success: true, fail: false).ok, isTrue);
    expect(busRefused.ok, isFalse);
  });
}
