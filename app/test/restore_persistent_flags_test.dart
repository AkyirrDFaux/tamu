// Card t_1b437277: a restore keeps the Persistent flags the ARCHIVE declares on a dynamic row.
//
// Measured on the rig (2026-12-21): after restoring `xmas_setup.zip`, the device's `.DT_02` read
// entries f0/f1/f2 `flags=0x0`, `.DV_02` was gone and `.DT_02` hashed 0x877ee4c8 - where before
// the upload the same three rows carried 0x2 and `.DV_02` was 13 B. The live register rows already
// read flags 0 before the restore: the earlier value probes wrote a `ValueInfo` with flags 0, and
// a CID 3 write replaces the row's whole descriptor (`DynamicBlockDescriptor::SetEntry`,
// `firmware/src/Core/Functions/MemoryBlocks.h`: `Info = Desc`; `RebuildSpaces` moves the value out
// of the persistent space when the bit differs) - the firmware is doing what the wire says
// (`Docs/Services/Register.md`: "Flags have to be set intentionally"), so the CLIENT must send the
// flags. The app's own value paths do (`writeDynamicField` reuses the live row's `meta.flags`);
// the restore entry write was the one that took the damaged live flags back from the read. The
// same rule applies to the row's type (`entryWriteType`) and now to its flags (`entryWriteFlags`).
//
// The fake below models the firmware half that matters: a write stores the descriptor it was sent
// (`flags` included), and Save All writes `.DV_02` only when a row is Persistent - deleting a
// stale file when none is (`SaveDynamicBlockFiles`, `Core/Functions/MemoryDynamic.h`).

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';

import 'support/byte_fixtures.dart';
import 'support/fake_bus.dart';
import 'support/xmas_controls.dart';

/// The xmas `Controls` block (global dynamic index 2) over the request surface the restore uses.
///
/// Writes store the `ValueInfo` they carry, as `MemoryBlocks.h` `SetEntry` does. [files] is the
/// device's storage: Save All writes `.DV_02` from the persistent rows (and removes it when none
/// is, as `SaveDynamicBlockFiles` does).
class _ControlsDevice extends FakeBus {
  _ControlsDevice({int flags = ValueFlags.persistent}) {
    for (var i = 0; i < xmasRowValues.length; i++) {
      final entry = xmasRowEntries()[i];
      final field = entry.$1 >> 8;
      final key = entry.$1 & 0xFF;
      rows['$global:$field:$key'] = (
        type: entry.$2,
        value: List<int>.of(xmasRowValues[i]),
        flags: flags,
      );
    }
  }

  static const int global = xmasControlsIndex;

  /// `'global:field:key'` -> the row the device holds.
  final rows = <String, ({int type, List<int> value, int flags})>{};

  /// The files Save All has written (only `.DV_02` is modelled here).
  final files = <String, List<int>>{};

  static String _rowKey(int field, int key) => '$global:$field:$key';

  List<(int, int)> _addresses() {
    final out = <(int, int)>[];
    for (final k in rows.keys) {
      final parts = k.split(':').map(int.parse).toList();
      out.add((parts[1], parts[2]));
    }
    out.sort(
      (a, b) => a.$1 == b.$1 ? a.$2.compareTo(b.$2) : a.$1.compareTo(b.$1),
    );
    return out;
  }

  List<(int, int, int, int)> _tableEntries() => [
    for (final (field, key) in _addresses())
      (
        (field << 8) | key,
        rows[_rowKey(field, key)]!.type,
        rows[_rowKey(field, key)]!.value.length,
        rows[_rowKey(field, key)]!.flags,
      ),
  ];

  /// The `.DV_02` Save All would write now: the table hash header plus the persistent rows
  /// compacted at their own alignment, or null when no row is Persistent (firmware deletes a
  /// stale `.DV_` then).
  List<int>? get dv02 {
    final entries = _tableEntries();
    final persistent = [
      for (var i = 0; i < entries.length; i++)
        if (entries[i].$4 & ValueFlags.persistent != 0) i,
    ];
    if (persistent.isEmpty) return null;
    final table = dynamicTable(entries);
    final hash =
        table[2] | (table[3] << 8) | (table[4] << 16) | (table[5] << 24);
    final space = <int>[];
    for (final i in persistent) {
      final row = rows[_rowKey(entries[i].$1 >> 8, entries[i].$1 & 0xFF)]!;
      final align = row.value.length > 4 ? 4 : row.value.length;
      if (align > 0) {
        while (space.length % align != 0) {
          space.add(0);
        }
      }
      space.addAll(row.value);
    }
    return dynamicValues(hash, space);
  }

  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async {
    if (service == ServiceType.register) {
      switch (functionCid) {
        case RegisterCid.write:
          return _write(payload);
        case RegisterCid.enumerateBlocks:
          // The banked enumerate entry for global index 2 (bank 0, instance 2).
          final word = (0xF0 << 8) | (global & 0x3F);
          return PacketResponse(
            payload: [word & 0xFF, (word >> 8) & 0xFF],
            success: true,
            fail: false,
          );
        case RegisterCid.enumerateFields:
          final words = <int>[
            for (final (field, key) in _addresses()) (field << 8) | key,
          ];
          return PacketResponse(
            payload: [
              for (final w in words) ...[w & 0xFF, (w >> 8) & 0xFF],
            ],
            success: true,
            fail: false,
          );
        case RegisterCid.read:
          return _read(payload);
        case RegisterCid.saveAll:
          final dv = dv02;
          if (dv == null) {
            files.remove('.DV_02');
          } else {
            files['.DV_02'] = dv;
          }
          return busAccepted;
        case RegisterCid.recallAll:
        case DynamicCid.create:
        case DynamicCid.delete:
        case DynamicCid.setName:
          return busAccepted;
      }
      return busAccepted;
    }
    if (service == ServiceType.script && functionCid == 0) {
      // No script slot loaded: the sweeps find nothing to unload.
      return PacketResponse(
        payload: List<int>.filled(16, 0xFF),
        success: true,
        fail: false,
      );
    }
    if (service == ServiceType.storage && functionCid == 5) {
      final name = StorageClient.unpadName(payload.sublist(0, 8));
      if (name == '.TABLE') {
        return PacketResponse(
          payload: [
            ...StorageClient.padName('.TABLE'),
            0x40,
            0,
            0,
            0,
            0x10,
            0,
            0,
            0,
            ...StorageClient.padName('.TABLE'),
          ],
          success: true,
          fail: false,
        );
      }
      return busRefused;
    }
    return busAccepted;
  }

  PacketResponse _read(List<int> payload) {
    final bi =
        payload[0] |
        (payload[1] << 8) |
        (payload[2] << 16) |
        (payload[3] << 24);
    final field = blockInfoField(bi);
    final key = blockInfoKey(bi);
    if (field == 0xFF) {
      // Block meta: the banked type, then the field count in Size.
      final type = dynamicTypeForIndex(global);
      return PacketResponse(
        payload: [
          0,
          0,
          0,
          0,
          type & 0xFF,
          (type >> 8) & 0xFF,
          rows.length & 0xFF,
          0,
        ],
        success: true,
        fail: false,
      );
    }
    final row = rows[_rowKey(field, key)];
    if (row == null) return busRefused;
    return PacketResponse(
      payload: [
        ...payload.sublist(0, 4),
        row.type & 0xFF,
        (row.type >> 8) & 0xFF,
        row.value.length & 0xFF,
        row.flags,
        ...row.value,
      ],
      success: true,
      fail: false,
    );
  }

  PacketResponse _write(List<int> payload) {
    final bi =
        payload[0] |
        (payload[1] << 8) |
        (payload[2] << 16) |
        (payload[3] << 24);
    final field = blockInfoField(bi);
    final key = blockInfoKey(bi);
    final meta = ValueInfo.fromBytes(payload, 4);
    final value = payload.sublist(8);
    final address = _rowKey(field, key);
    if (meta.dataType == DataType.none) {
      rows.remove(address);
      return PacketResponse(payload: payload, success: true, fail: false);
    }
    if (value.isEmpty) {
      final marker = isDictionaryMarkerType(DataType.fromValue(meta.type));
      final held = rows[address];
      if (!marker || (held != null && held.value.isNotEmpty)) return busRefused;
      rows[address] = (
        type: meta.type,
        value: const <int>[],
        flags: meta.flags,
      );
      return PacketResponse(payload: payload, success: true, fail: false);
    }
    // `SetEntry`: the stored row's whole descriptor (type, length AND flags) is the write's,
    // and `RebuildSpaces` moves it between the persistent and volatile spaces.
    rows[address] = (type: meta.type, value: value, flags: meta.flags);
    return PacketResponse(payload: payload, success: true, fail: false);
  }
}

/// `Controls` as `xmas_setup.zip` carries it: Sway/Speed/Run all declare `Persistent`.
BackupBlock _controlsArchiveBlock() => BackupBlock(
  type: 'Dynamic',
  typeIndex: dynamicTypeForIndex(xmasControlsIndex),
  instance: xmasControlsIndex,
  name: xmasBlockName,
  isDynamic: true,
  entries: [
    BackupEntry(
      field: 'Sway',
      fieldIndex: 0,
      key: 'Key 0',
      keyIndex: 0,
      type: 'Number',
      flags: const ['Persistent'],
      value: 9.0,
      size: 4,
    ),
    BackupEntry(
      field: 'Speed',
      fieldIndex: 1,
      key: 'Key 0',
      keyIndex: 0,
      type: 'Number',
      flags: const ['Persistent'],
      value: 300.0,
      size: 4,
    ),
    BackupEntry(
      field: 'Run',
      fieldIndex: 2,
      key: 'Key 0',
      keyIndex: 0,
      type: 'Bool',
      flags: const ['Persistent'],
      value: true,
      size: 1,
    ),
  ],
);

BackupDevice _archive() => BackupDevice(
  type: 'Tamu v2.0A',
  typeId: 1,
  id: 1,
  name: 'Tamu',
  serial: 'E4B063C8207000000000000000',
  blocks: [_controlsArchiveBlock()],
);

/// The same block as the live walk read it on the rig: every row's meta carries [flags], which
/// the probe writes had left at 0 while the values on the device still matched the archive.
LiveBlock _controlsLiveBlock({int flags = 0}) => LiveBlock(
  type: dynamicTypeForIndex(xmasControlsIndex),
  instance: xmasControlsIndex,
  name: xmasBlockName,
  isDynamic: true,
  entries: [
    LiveEntry(
      field: 0,
      key: 0,
      fieldName: 'Sway',
      keyName: 'Key 0',
      meta: ValueInfo(type: DataType.number.value, size: 4, flags: flags),
      value: List<int>.of(xmasRowValues[0]),
    ),
    LiveEntry(
      field: 1,
      key: 0,
      fieldName: 'Speed',
      keyName: 'Key 0',
      meta: ValueInfo(type: DataType.number.value, size: 4, flags: flags),
      value: List<int>.of(xmasRowValues[1]),
    ),
    LiveEntry(
      field: 2,
      key: 0,
      fieldName: 'Run',
      keyName: 'Key 0',
      meta: ValueInfo(type: DataType.bool_.value, size: 1, flags: flags),
      value: List<int>.of(xmasRowValues[2]),
    ),
  ],
);

RestorePlan _plan(LiveBlock liveBlock) => planFromSnapshot(
  devices: [_archive()],
  live: [
    LiveDevice(
      id: 1,
      name: 'Tamu',
      serial: 'E4B063C8207000000000000000',
      capabilities: Capability.core,
      blocks: [liveBlock],
    ),
  ],
  inventories: {
    1: const LiveInventory(
      fileNames: {},
      loadedSlots: {},
      requesters: [],
      sndb: [],
    ),
  },
);

void _install(_ControlsDevice device) {
  installRequestChannel(device);
  addTearDown(() => installRequestChannel(null));
}

List<BusRequest> _writes(_ControlsDevice device) => device.sent
    .where(
      (c) => c.service == ServiceType.register && c.cid == RegisterCid.write,
    )
    .toList();

DynBlock _controlsBlock() => DynBlock(
  index: xmasControlsIndex,
  meta: ValueInfo(type: dynamicTypeForIndex(xmasControlsIndex)),
  name: xmasBlockName,
);

void main() {
  tearDown(RestoreSession.clear);

  test(
    'restore writes the archive declared Persistent flags onto rows that read 0, and Save All '
    'rebuilds .DV_02',
    () async {
      final device = _ControlsDevice(flags: 0);
      _install(device);
      final plan = _plan(_controlsLiveBlock(flags: 0));
      expect(plan.items, hasLength(3));
      // The live snapshot really is the damaged state: every row reads flags 0.
      expect(
        plan.items.every((i) => i.targetEntry!.meta.flags == 0),
        isTrue,
      );

      final report = await applyRestorePlan(plan);

      expect(report.failed, 0, reason: report.text);
      expect(report.written, 3);

      // Every write sent carries the ARCHIVE's flags 0x2, not the live row's 0.
      final writes = _writes(device);
      expect(writes, hasLength(3));
      for (final write in writes) {
        final meta = ValueInfo.fromBytes(write.payload, 4);
        expect(meta.flags, ValueFlags.persistent);
        expect(meta.flags, 0x2);
      }

      // The device now stores Persistent rows and Save All rebuilt `.DV_02`: the table's own
      // hash header (A5 3D BA 93, the xmas fixture's) followed by the three values - 13 bytes,
      // the length the rig held before the upload.
      for (final row in device.rows.values) {
        expect(row.flags, ValueFlags.persistent);
      }
      final dv = device.files['.DV_02'];
      expect(dv, isNotNull);
      expect(dv, hasLength(13));
      expect(dv!.sublist(0, 4), xmasTable02().sublist(2, 6));
      expect(dv.sublist(4), [
        ...xmasRowValues[0],
        ...xmasRowValues[1],
        ...xmasRowValues[2],
      ]);
    },
  );

  test(
    'a CID-3 value write carries the flags it is sent: flags 0 clears Persistent and Save All '
    'drops .DV_02',
    () async {
      // This is what the earlier probes did (`test/tamu_proto.py` `write_field(..., flags=0)`):
      // the write's ValueInfo replaces the row's descriptor, so the Persistent bit is lost. The
      // firmware documents that the flags are the client's to set intentionally
      // (Docs/Services/Register.md); every internal firmware writer copies the live descriptor
      // (`ScriptExec.h` `ValueInfo Wm = Rm;`, `ScriptDevice.h` `Fr.Descriptor`) - the raw flagless
      // write is the defect, and the app client is where the flags must come from.
      final device = _ControlsDevice(flags: ValueFlags.persistent);
      _install(device);
      final client = RegisterClient(deviceId: 1);
      final block = _controlsBlock();
      // Start from the good shape so the Save All that follows cannot be blamed on anything else.
      await client.saveAll();
      expect(device.files['.DV_02'], hasLength(13));

      for (var field = 0; field < 3; field++) {
        final type = field == 2 ? DataType.bool_ : DataType.number;
        final written = await client.writeDynamicEntry(
          block,
          field,
          0,
          ValueInfo(type: type.value, flags: 0),
          xmasRowValues[field],
        );
        expect(written, isNotNull);
        expect(device.rows['$xmasControlsIndex:$field:0']!.flags, 0);
      }

      await client.saveAll();
      // No row is Persistent any more, so `SaveDynamicBlockFiles` deletes the stale file.
      expect(device.files['.DV_02'], isNull);
    },
  );

  test("the app's value-write path keeps the live row's Persistent flag", () async {
    // The ordinary edit path (`RegisterClient.writeDynamicField`, used by register_page_edit and
    // di_controls through `meta.flags`) sends the row's existing flags, so a plain value write
    // from the app does NOT clear the flag once the row reads 0x2 again.
    final device = _ControlsDevice(flags: ValueFlags.persistent);
    _install(device);
    final client = RegisterClient(deviceId: 1);
    final block = _controlsBlock();
    final live = await client.readDynamicField(block, 0, 0);
    expect(live, isNotNull);
    expect(live!.meta.flags, ValueFlags.persistent);

    final written = await client.writeDynamicField(
      block,
      live,
      xmasRowValues[0],
    );
    expect(written, isNotNull);
    expect(device.rows['$xmasControlsIndex:0:0']!.flags, ValueFlags.persistent);
    await client.saveAll();
    expect(device.files['.DV_02'], hasLength(13));
  });

  test('entryWriteFlags: dynamic rows take the archive flags, static rows the live flags', () {
    final entry = _controlsArchiveBlock().entries.first;
    final persistentLive = _controlsLiveBlock(
      flags: ValueFlags.persistent,
    ).entries.first;
    final clearedLive = _controlsLiveBlock(flags: 0).entries.first;
    expect(entryWriteFlags(true, entry, clearedLive), ValueFlags.persistent);
    expect(entryWriteFlags(true, entry, persistentLive), ValueFlags.persistent);
    expect(entryWriteFlags(false, entry, clearedLive), 0);
    expect(
      entryWriteFlags(false, entry, persistentLive),
      ValueFlags.persistent,
    );
  });
}
