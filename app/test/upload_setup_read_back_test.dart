/// The upload tool's read-back names every difference and says which class it is.
///
/// The rig run of 2026-11-06 printed `0 failed write(s), 6 read-back mismatch(es)` and named none
/// of them (card t_d02e2f2d). The six were the PROVIDER half of the core's subscription rows: that
/// table is RAM-only on the node, no archive carries it and no restore writes it, so a read-back
/// taken right after a restore cannot see it - and the count read as six failed writes.
///
/// These tests drive the comparison itself (`readBackMismatches` over a plan built in memory, no
/// rig) and pin the three things the card asks for: each line carries device, table, key, expected
/// and actual; each is classified; and only a difference the restore should have settled fails the
/// run.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/script_client.dart';
import 'package:tamuapp/core/types.dart';

import '../tool/upload_setup.dart';

import 'support/device_fixtures.dart';

/// `0.1`, the core: the requester that owns the subscription rows.
const int _coreId = 1;

/// `0.2`, the node the subscription reads from.
const int _providerNode = 2;

/// The node's `Resistive measurement` block, where a subscription's source register lives.
const int _providerType = 8;

/// The core's `PWM output` block, where a subscription's target register lives.
const int _targetType = 0x04;

void main() {
  group('upload_setup read-back', () {
    test(
      'a provider entry the restore never writes is named, and does not fail the run',
      () {
        // The archive names the provider at the address it was CAPTURED under (net 39); the rig
        // runs net 14 and the live row stores 14.2. The identity of a requester row is its
        // provider's NODE plus its two registers, so the row still matches - and the provider half
        // is the only difference left.
        final plan = _plan();
        final mismatches = readBackMismatches(plan, [
          _snapshot(
            _coreId,
            requesters: [_heldRow(trid: 0x1000)],
            providers: const [],
          ),
          _snapshot(_providerNode, providers: const []),
        ]);

        expect(mismatches, hasLength(1));
        final mismatch = mismatches.single;
        expect(mismatch.kind, ReadBackClass.runtime);
        expect(
          mismatch.fails,
          isFalse,
          reason:
              'no restore writes the provider half (Docs/Services/Subscriptions.md "Provider": '
              '"active until cancelled; the information is not persistent on this side"), so a '
              'read-back taken right after one cannot see it',
        );
        // One line carries everything the owner needs to act on it.
        expect(mismatch.line, contains('0.1 "Tamu"'));
        expect(mismatch.line, contains('subscriptions/provider'));
        expect(mismatch.line, contains('entry 0x1000'));
        expect(mismatch.line, contains('expected a provider entry for 0x1000'));
        expect(mismatch.line, contains('Resistive measurement[0]/field 3[0]'));
        expect(
          mismatch.line,
          contains('on 0.2 "Sensors A", installed by the requester'),
        );
        expect(
          mismatch.line,
          contains('actual 0.2 "Sensors A" holds no entry'),
        );
        expect(mismatch.line, contains(ReadBackClass.runtime.label));
      },
    );

    test(
      'the note explains the whole table once, and only when every difference is that class',
      () {
        final runtimeOnly = readBackMismatches(_plan(), [
          _snapshot(
            _coreId,
            requesters: [_heldRow(trid: 0x1000), _heldRow(trid: 0x1001)],
            providers: const [],
          ),
          _snapshot(_providerNode, providers: const []),
        ]);
        expect(runtimeOnly, hasLength(2));

        final note = runtimeDifferenceNote(runtimeOnly);
        expect(note, isNotNull);
        expect(note, contains('PROVIDER half'));
        expect(note, contains('Docs/Services/Subscriptions.md'));
        expect(
          note,
          contains('The requester table'),
          reason:
              'the note has to say which half DID read back, or it reads as a shrug',
        );

        expect(
          runtimeDifferenceNote(const []),
          isNull,
          reason: 'nothing to explain when the read-back agrees',
        );
        expect(
          runtimeDifferenceNote([
            ...runtimeOnly,
            _mismatchOf(ReadBackClass.notApplied),
          ]),
          isNull,
          reason:
              'a real difference must not be excused by a note about runtime state - it is '
              'named on its own line and fails the run',
        );
      },
    );

    test('a requester row the device does not hold is a real failed write', () {
      final mismatches = readBackMismatches(_plan(), [
        _snapshot(_coreId, requesters: const [], providers: const []),
        _snapshot(_providerNode, providers: const []),
      ]);

      final requester = mismatches.where(
        (m) => m.where == 'subscriptions/requester',
      );
      expect(requester, hasLength(1));
      final mismatch = requester.single;
      expect(mismatch.kind, ReadBackClass.notApplied);
      expect(mismatch.fails, isTrue);
      expect(mismatch.line, contains('Periodic'));
      expect(
        mismatch.line,
        contains('Resistive measurement[0]/Measured Value[0]'),
      );
      expect(mismatch.line, contains('actual the table holds no entry'));
      expect(runtimeDifferenceNote(mismatches), isNull);
    });

    test(
      'a requester table that did not answer is unreadable, not an empty table',
      () {
        // The defect behind the count: `getRequesterSubscriptions` folds a failed read into `[]`,
        // so a lost reply and an empty table produced the same words.
        final mismatches = readBackMismatches(_plan(), [
          _snapshot(_coreId, requesters: null, providers: const []),
          _snapshot(_providerNode, providers: const []),
        ]);

        final requester = mismatches.firstWhere(
          (m) => m.where == 'subscriptions/requester',
        );
        expect(requester.kind, ReadBackClass.unreadable);
        expect(requester.fails, isTrue);
        expect(requester.actual, contains('did not answer (3 sends)'));
      },
    );

    test(
      'a requester row that holds different timing is a real failed write',
      () {
        final mismatches = readBackMismatches(_plan(), [
          _snapshot(
            _coreId,
            requesters: [_heldRow(trid: 0x1000, periodMs: 500)],
            providers: const [],
          ),
          _snapshot(_providerNode, providers: const []),
        ]);

        final requester = mismatches.firstWhere(
          (m) => m.where == 'subscriptions/requester',
        );
        expect(requester.kind, ReadBackClass.notApplied);
        expect(requester.actual, contains('500 ms period'));
        expect(requester.expected, contains('1000'));
      },
    );

    test('a provider this run did not read is "not read", not "missing"', () {
      // `--device 0.1` selects the core only: the provider node is not a target, so its table was
      // never read. Saying "holds no entry" about a table nobody looked at is the same lie the
      // folding getter told.
      final mismatches = readBackMismatches(_plan(), [
        _snapshot(
          _coreId,
          requesters: [_heldRow(trid: 0x1000)],
          providers: const [],
        ),
      ]);

      final mismatch = mismatches.firstWhere(
        (m) => m.where == 'subscriptions/provider',
      );
      expect(mismatch.actual, contains('not read'));
      expect(mismatch.kind, ReadBackClass.runtime);
      expect(mismatch.fails, isFalse);
    });

    test('a provider table that did not answer fails the run', () {
      final mismatches = readBackMismatches(_plan(), [
        _snapshot(
          _coreId,
          requesters: [_heldRow(trid: 0x1000)],
          providers: const [],
        ),
        _snapshot(_providerNode, providers: null),
      ]);

      final mismatch = mismatches.firstWhere(
        (m) => m.where == 'subscriptions/provider',
      );
      expect(mismatch.kind, ReadBackClass.unreadable);
      expect(mismatch.fails, isTrue);
      expect(mismatch.actual, contains('did not answer (3 sends)'));
    });

    test('a script in error and a missing dynamic block are named too', () {
      final mismatches = readBackMismatches(_plan(), [
        _snapshot(
          _coreId,
          requesters: [_heldRow(trid: 0x1000)],
          providers: const [],
          scriptStates: const [(slot: 4, state: 4, error: true)],
        ),
        _snapshot(_providerNode, providers: const []),
      ]);

      final script = mismatches.firstWhere((m) => m.where == 'scripts/slot 4');
      expect(script.kind, ReadBackClass.notApplied);
      expect(
        script.line,
        contains('expected a script that runs without an error'),
      );
      expect(script.line, contains('actual the slot is in error (state 4)'));
      // The line the tool prints for a script that REALLY faulted, quoted by the run:
      print('FAULTED SCRIPT -> ${script.line}');
      expect(script.fails, isTrue);
    });

    // The owner's report of 2026-12-06: an upload that had CREATED both of the xmas setup's
    // dynamic blocks printed two of these and counted `1 failed`:
    //
    //   MISMATCH 0.1 ... dynamic/Subscriptions block: expected the archive's block
    //   "Subscriptions", actual the device's dynamic block list does not name it [not applied]
    //
    // The block was there. Its NAME had left the register (firmware t_4d44fe39): a dynamic block's
    // name is the app's .DN_<hex2> file, so the check compared an empty slot. It is matched by its
    // ADDRESS now, and a name is a separate fact that cannot fail a run.
    group('a dynamic block is matched by its address, never by its name', () {
      test('a block at the archive\'s address with no .DN_ name is not a failed write', () {
        final mismatches = readBackMismatches(_dynamicPlan(), [
          _snapshot(
            _coreId,
            blocks: [_dynBlock(index: 0, name: '')],
          ),
        ]);

        final block = mismatches.singleWhere(
          (m) => m.where.startsWith('dynamic/'),
        );
        expect(
          block.kind,
          ReadBackClass.naming,
          reason:
              'the block IS there: the name is the app\'s .DN_ file, and no restore '
              'writes a name as part of a block\'s create',
        );
        expect(block.fails, isFalse);
        expect(block.line, contains('the block is there'));
        expect(block.line, contains('names it nothing'));
        expect(
          block.line,
          contains(ReadBackClass.naming.label),
          reason: 'the word `not applied` is what made a correct setup read as broken',
        );
      });

      test('a block at the archive\'s address under another name is named, not failed', () {
        final mismatches = readBackMismatches(_dynamicPlan(), [
          _snapshot(
            _coreId,
            blocks: [_dynBlock(index: 0, name: 'Snowflake')],
          ),
        ]);

        final block = mismatches.singleWhere(
          (m) => m.where.startsWith('dynamic/'),
        );
        expect(block.kind, ReadBackClass.naming);
        expect(block.fails, isFalse);
        expect(block.line, contains('names it "Snowflake"'));
      });

      test('a block that is really absent is still not applied', () {
        final mismatches = readBackMismatches(_dynamicPlan(), [
          _snapshot(_coreId, blocks: const []),
        ]);

        final block = mismatches.singleWhere(
          (m) => m.where.startsWith('dynamic/'),
        );
        expect(block.kind, ReadBackClass.notApplied);
        expect(block.fails, isTrue);
        expect(block.line, contains('the device holds no dynamic block at'));
        expect(block.line, contains('Dynamic[0]'));
        // The line the tool prints for a block that REALLY is not there, quoted by the run:
        print('MISSING BLOCK -> ${block.line}');
      });

      test('a block of another type at that address is not the archive\'s block', () {
        final mismatches = readBackMismatches(_dynamicPlan(), [
          _snapshot(
            _coreId,
            // Bank 1's index 0 is global 64, so this one sits at index 64 and leaves index 0
            // empty - the case a raw index comparison has to catch.
            blocks: [_dynBlock(index: 64, name: 'Subscriptions')],
          ),
        ]);

        final block = mismatches.singleWhere(
          (m) => m.where.startsWith('dynamic/'),
        );
        expect(block.kind, ReadBackClass.notApplied);
        expect(block.fails, isTrue);
        expect(block.line, contains('Dynamic[0]'));
      });

      test('a dynamic block list that did not answer is unreadable, once', () {
        final mismatches = readBackMismatches(_dynamicPlan(), [
          _snapshot(_coreId, blocks: null),
        ]);

        final block = mismatches.singleWhere(
          (m) => m.where.startsWith('dynamic/'),
        );
        expect(
          block.kind,
          ReadBackClass.unreadable,
          reason:
              'a read that did not answer cannot say a block is missing - it says '
              'nobody looked',
        );
        expect(block.fails, isTrue);
        expect(block.actual, contains('did not answer (3 sends)'));
      });

      test('the name note says why a name is not a write, and never excuses a failure', () {
        final naming = readBackMismatches(_dynamicPlan(), [
          _snapshot(_coreId, blocks: [_dynBlock(index: 0, name: '')]),
        ]);
        final note = namingDifferenceNote(naming);
        expect(note, isNotNull);
        expect(note, contains('.DN_<hex2>'));
        expect(note, contains('finds a block by its ADDRESS'));

        expect(
          namingDifferenceNote([
            ...naming,
            _mismatchOf(ReadBackClass.notApplied),
          ]),
          isNull,
          reason: 'a real difference must not be excused by a note',
        );
        expect(
          readBackNotes(naming).any((n) => n.contains('NAME')),
          isTrue,
          reason: 'readBackNotes is what the tool prints',
        );
      });
    });
  });

  // A DAS advertises Node|SubscriptionProvide (0x300) and runs no Script service, so the 12 slot
  // reads `_readBack` used to send it were 12 unanswered forwards, each paid for with the link's
  // 3 s timeout: 72 per restore over 3 nodes x 2 passes, 22 % of its forwarded traffic and ~3.6 min
  // of wall time (Issues.md E79, attributed on t_e7518382). The loop now asks nothing of a device
  // whose capabilities lack the bit.
  group(
    'upload_setup read-back: the script slot loop is gated on Capability.scripts',
    () {
      /// The set a DAS advertises: `0x300`, Node|SubscriptionProvide, no script role.
      const dasCaps = Capability.node | Capability.subscriptionProvide;

      test(
        'a device without Capability.scripts is asked for no slot at all',
        () async {
          final asked = <int>[];
          final states = await readBackScriptSlots(
            capabilities: dasCaps,
            readState: (slot) async {
              asked.add(slot);
              return const ScriptReport(state: 1, depth: 0, line: 0);
            },
          );

          expect(
            asked,
            isEmpty,
            reason:
                'every slot read is a forwarded request the device cannot answer, so the gate has to '
                'stop the loop before the first send - not filter its empty answers afterwards',
          );
          expect(states, isEmpty);
          expect(
            readBackScriptsLine(capabilities: dasCaps, states: states),
            'scripts=(no script service: the device cannot run scripts)',
            reason:
                'an empty bracket would read as "no scripts loaded" - the line has to name the '
                'capability, the way the requester and provider lines do',
          );
          expect(dasCaps & Capability.scripts, 0);
        },
      );

      test(
        'a device with the bit still has all 12 slots read, and the line lists them',
        () async {
          const caps = Capability.core | Capability.scripts;
          final asked = <int>[];
          final states = await readBackScriptSlots(
            capabilities: caps,
            readState: (slot) async {
              asked.add(slot);
              // Slot 3 does not answer: a read that did not answer is skipped, not invented.
              if (slot == 3) return null;
              return ScriptReport(
                state: slot == 4 ? 4 : 1,
                depth: 0,
                line: 0,
                instruction: slot == 4 ? 0x0105 : 0,
              );
            },
          );

          expect(
            asked,
            List<int>.generate(12, (i) => i),
            reason:
                'the gate skips a device that cannot run scripts, nothing else',
          );
          expect(states, hasLength(11));
          expect(states.map((s) => s.slot), isNot(contains(3)));

          final line = readBackScriptsLine(capabilities: caps, states: states);
          expect(line, startsWith('scripts=['));
          expect(line, contains('0:state=1'));
          expect(line, contains('4:state=4 ERR'));
          expect(line, isNot(contains('no script service')));
        },
      );

      test(
        'a device that can run scripts and answers nothing is an empty table',
        () async {
          // The other half of "the line names which case it is": a script-capable device whose 12
          // reads all went unanswered is not a device that cannot run scripts.
          const caps = Capability.core | Capability.scripts;
          final states = await readBackScriptSlots(
            capabilities: caps,
            readState: (slot) async => null,
          );
          expect(states, isEmpty);
          expect(
            readBackScriptsLine(capabilities: caps, states: states),
            'scripts=[]',
          );
        },
      );
    },
  );
}

/// A one-device archive (the core) with one requester subscription, and the rig it restores onto.
RestorePlan _plan() {
  final archive = BackupDevice(
    type: 'Tamu v2.0A',
    typeId: 1,
    id: _coreId,
    name: 'Tamu',
    blocks: [
      BackupBlock(
        type: 'PWM output',
        typeIndex: _targetType,
        instance: 0,
        name: 'Fan',
        isDynamic: false,
        entries: [
          BackupEntry(
            field: 'Field 0',
            fieldIndex: 0,
            key: 'Key 0',
            keyIndex: 0,
            type: 'Number',
            flags: const [],
            value: 0.0,
            size: 4,
          ),
        ],
      ),
    ],
    requesterSubscriptions: [
      BackupRequesterSubscription(
        // Net 39: the net the archive was CAPTURED under, not the one the rig runs.
        provider: '39.2',
        trigger: 'Periodic',
        periodMs: 1000,
        minTimeMs: 100,
        deadzone: 0,
        source: const BackupBlockRef(
          block: 'Resistive measurement',
          typeIndex: _providerType,
          instance: 0,
          field: 'Measured Value',
          fieldIndex: 3,
          key: 'Key 0',
          keyIndex: 0,
        ),
        target: const BackupBlockRef(
          block: 'PWM output',
          typeIndex: _targetType,
          instance: 0,
          field: 'Field 0',
          fieldIndex: 0,
          key: 'Key 0',
          keyIndex: 0,
        ),
      ),
    ],
  );
  final core = LiveDevice(
    id: _coreId,
    name: 'Tamu',
    capabilities:
        Capability.core |
        Capability.subscriptionRequest |
        Capability.subscriptionProvide,
    blocks: [
      LiveBlock(
        type: _targetType,
        instance: 0,
        name: 'Fan',
        isDynamic: false,
        entries: [
          LiveEntry(
            field: 0,
            key: 0,
            fieldName: 'Field 0',
            keyName: 'Key 0',
            meta: ValueInfo(type: DataType.number.value, size: 4),
          ),
        ],
      ),
    ],
  );
  final provider = providerDevice(
    id: _providerNode,
    name: 'Sensors A',
    capabilities: Capability.node | Capability.subscriptionProvide,
  );
  final item = RestoreItem(
    kind: RestoreKind.subscription,
    device: archive,
    subscription: archive.requesterSubscriptions.single,
  );
  final plan = RestorePlan(
    devices: [archive],
    liveDevices: [core, provider],
    items: [item],
    deviceTargets: {archive.id: core},
    blockTargets: const {},
  );
  plan.resolve();
  return plan;
}

/// One live requester row: the archive's subscription, as the rig holds it - provider address
/// carrying the rig's net (14), not the archive's (39).
RequesterSubscription _heldRow({required int trid, int periodMs = 1000}) =>
    RequesterSubscription(
      index: 0,
      providerAddr: (14 << 10) | _providerNode,
      trid: trid,
      sourceReg: (_providerType << 22) | (0 << 16) | (3 << 8),
      targetReg: (_targetType << 22) | (0 << 16) | (0 << 8),
      trigger: TriggerType.periodic,
      periodMs: periodMs,
      minTimeMs: 100,
    );

ReadBackSnapshot _snapshot(
  int deviceId, {
  List<DynBlock>? blocks = const [],
  List<RequesterSubscription>? requesters = const [],
  List<ProviderSubscription>? providers = const [],
  List<({int slot, int state, bool error})> scriptStates = const [],
}) => ReadBackSnapshot(
  deviceId: deviceId,
  blocks: blocks,
  requesters: requesters,
  providers: providers,
  scriptStates: scriptStates,
);

ReadBackMismatch _mismatchOf(ReadBackClass kind) => ReadBackMismatch(
  device: '0.1 "Tamu"',
  where: 'dynamic/Fan',
  key: 'block',
  expected: 'the archive\'s block',
  actual: 'the device does not name it',
  kind: kind,
);

/// A one-device archive that carries ONE dynamic block - the xmas setup's `Subscriptions`, at the
/// dynamic bank's first index - and the core it restores onto. No subscription and no script, so a
/// read-back of it says only what the dynamic check says.
RestorePlan _dynamicPlan() {
  final archive = BackupDevice(
    type: 'Tamu v2.0A',
    typeId: 1,
    id: _coreId,
    name: 'Tamu',
    blocks: [
      BackupBlock(
        type: 'Dynamic',
        typeIndex: dynamicTypeBase,
        instance: 0,
        name: 'Subscriptions',
        isDynamic: true,
        entries: const [],
      ),
    ],
  );
  final core = LiveDevice(
    id: _coreId,
    name: 'Tamu',
    capabilities: Capability.core,
    blocks: const [],
  );
  final plan = RestorePlan(
    devices: [archive],
    liveDevices: [core],
    items: const [],
    deviceTargets: {archive.id: core},
    blockTargets: const {},
  );
  plan.resolve();
  return plan;
}

/// One live dynamic block, as `readDynamicBlocks` reports it: the GLOBAL index, its meta, and the
/// name its `.DN_<hex2>` file states (empty when the file names none).
DynBlock _dynBlock({required int index, required String name}) => DynBlock(
  index: index,
  meta: ValueInfo(type: dynamicTypeForIndex(index), size: 1),
  name: name,
);
