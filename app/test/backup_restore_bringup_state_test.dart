import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_file.dart';
import 'package:tamuapp/core/types.dart';

import 'support/restore_core.dart';
import 'support/restore_script_fixtures.dart';

/// What a slot's own record decides after a load whose reply was not an ack (card t_e48f60d7).
///
/// The xmas rig answered its unload and both loads without a packet flag while it performed them
/// (2026-12-05), so `ScriptClient.load` reported false for a load that landed. The bring-up phase
/// used to stop at that reply and report `script N would not load` for every one of them, turning a
/// clean upload into "3 failed". These cases pin the rule that replaced it: the slot map and the
/// slot's state record decide, and Waiting is a state a loaded script is IN, not a failure.

BackupDevice _device() => scriptArchive(id: idFromString('39.1')!);

LiveDevice _live({int id = 0x2711}) => scriptTarget(id: id);

BackupScript _script(
  int slot,
  String name, {
  List<String> properties = const [],
}) => bareScript(slot, name, properties: properties);

RestoreItem _item(BackupDevice device, BackupScript script) => RestoreItem(
  kind: RestoreKind.script,
  device: device,
  script: script,
  selected: true,
);

RestorePlan _plan(List<RestoreItem> items, LiveDevice live) {
  final device = _device();
  final plan = RestorePlan(
    devices: [device],
    liveDevices: [live],
    items: items,
    deviceTargets: {device.id: live},
    blockTargets: const {},
  );
  plan.resolve();
  return plan;
}

/// The reply a load can arrive with and still be no answer at all: it came back, but it carries
/// neither a packet flag nor a result code. `ScriptClient.load` reports that as a load that did not
/// happen, while the device may have performed it - the case this file exists to settle.
const _aReplyWithNothingInIt = PacketResponse(
  payload: [],
  success: false,
  fail: false,
);

/// The core's script service answering a load that way.
///
/// [lands] says whether the device performed the load anyway (the xmas case); [occupant] names a
/// file the slot holds afterwards instead of the one that was loaded, the way a refused load into a
/// slot whose old image never left would leave it. Everything else - the slot map, the state
/// record, the writes, the sweep - is the shared device model.
class _NonAckLoadCore extends RestoreCore {
  _NonAckLoadCore({super.loaded, this.lands = true, this.occupant})
    : super(answersScriptState: true);

  final bool lands;
  final int? occupant;

  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async {
    if (service == ServiceType.script && functionCid == 1) {
      final fileId = payload[0] | (payload[1] << 8);
      if (lands) loaded[payload[2]] = occupant ?? fileId;
      return _aReplyWithNothingInIt;
    }
    return super.flagged(targetId, service, functionCid, payload);
  }
}

void main() {
  late RequestChannel? previous;
  late _NonAckLoadCore core;

  void install({
    Map<int, int> loaded = const {},
    bool lands = true,
    int? occupant,
  }) {
    previous = requestChannel;
    core = _NonAckLoadCore(loaded: loaded, lands: lands, occupant: occupant);
    installRequestChannel(core);
  }

  tearDown(() => installRequestChannel(previous));

  test('a waiting script and a running script both load when the reply carries no ack', () async {
    install();
    // A device resting on the state the xmas upload left behind: nothing loaded, and the two
    // scripts park on their inputs (slot 0) or run (slot 1) as soon as they are loaded.
    core.states.addAll({0: ScriptState.waiting, 1: ScriptState.running});
    final live = _live();
    final device = _device();
    final plan = _plan([
      _item(
        device,
        _script(0, 'Darkness switch', properties: ['Load on boot', 'Run on load']),
      ),
      _item(
        device,
        _script(1, 'Chase', properties: ['Load on boot', 'Run on load']),
      ),
    ], live);

    final result = await applyRestorePlan(plan);

    // The upload's verdict: no failed item, so the run ends at exit 0 instead of exit 4.
    expect(result.failed, 0, reason: result.failures.toString());
    expect(result.failures, isEmpty);
    expect(result.written, 2);
    // Both loads were read back, and each line says what the slot is doing - Waiting included.
    expect(result.scriptBringUp.map((r) => r.line), [
      'slot 0 (SCR_000 "Darkness switch"): loaded, state=3 Waiting (read back: the '
          "load's reply was not an ack)",
      'slot 1 (SCR_001 "Chase"): loaded, state=1 Running (read back: the load\'s reply was '
          'not an ack)',
    ]);
    // Neither slot is started: a script that is running or parked on its input is already doing
    // its job, and a start would send it back to its first instruction.
    expect(core.actions, isEmpty);
  });

  test('a load that really did not land still fails, and names the slot', () async {
    install(lands: false);
    final live = _live();
    final plan = _plan([
      _item(_device(), _script(2, 'Selector', properties: ['Load on boot'])),
    ], live);

    final result = await applyRestorePlan(plan);

    expect(result.failed, 1, reason: result.failures.toString());
    expect(
      result.failures.single,
      contains('script 2 would not load, and the slot holds nothing'),
    );
    // The slot map was read and answered, which is what turned the missing ack into an answer
    // about the slot rather than a guess.
    expect(result.scriptBringUp, isEmpty);
    expect(core.loads, [2]);
  });

  test('a slot left holding another file names that file', () async {
    install(occupant: 5);
    final live = _live();
    final plan = _plan([
      _item(_device(), _script(2, 'Selector', properties: ['Load on boot'])),
    ], live);

    final result = await applyRestorePlan(plan);

    expect(result.failed, 1, reason: result.failures.toString());
    expect(
      result.failures.single,
      contains('script 2 would not load, and the slot holds SCR_005'),
    );
    expect(result.scriptBringUp, isEmpty);
  });

  test('a slot that holds the file in a fault state is not loaded', () async {
    install();
    core.states[2] = ScriptState.error; // the load landed, and the script faulted
    final live = _live();
    final plan = _plan([
      _item(_device(), _script(2, 'Selector', properties: ['Load on boot'])),
    ], live);

    final result = await applyRestorePlan(plan);

    // The missing ack is not what fails here - the slot's own record is, and it is quoted.
    expect(result.failed, 1, reason: result.failures.toString());
    expect(
      result.failures.single,
      contains('the slot holds SCR_002 and reports Error (5)'),
    );
    expect(result.scriptBringUp, isEmpty);
  });
}
