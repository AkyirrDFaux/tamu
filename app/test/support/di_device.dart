/// A dynamic-memory device for the `.DI` tests: blocks, keyed rows, and an optional `.DI` file.
///
/// It answers the four requests the controls page makes - the Storage read of `.DI`, a dynamic
/// block's meta/name, a value read (Register CID 2) and a value write (Register CID 3) - so the
/// page and the protocol layer are exercised together instead of against a hand-fed plan.
///
/// [DiTestDevice.fromArchive] builds one from a real captured setup (the archive is the device's
/// image: its dynamic blocks, their rows and their values), which is what the "control list from a
/// real device image" evidence is measured on.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/backup_value.dart';
import 'package:tamuapp/core/di_file.dart';
import 'package:tamuapp/core/fragment_reassembler.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_file.dart' show ScriptUiType;
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';

import 'byte_fixtures.dart';
import 'fake_channel.dart';

/// The global index [asked] names when it is this kind of dynamic file (`.DT_`/`.DN_`), else null.
int? _dynamicFileIndex(String asked, String prefix) {
  if (!asked.toUpperCase().startsWith(prefix)) return null;
  final hex = asked.substring(prefix.length);
  if (hex.isEmpty) return null;
  return int.tryParse(hex, radix: 16);
}

/// The `.DI` authored for the akyirr setup image (`test/fixtures/di/akyirr_tamu_v2.0A.json`): five
/// controls over rows the image really holds, one STALE record (a Number over a row the image holds
/// as an Enum) and one record naming a dynamic block the image does not carry.
///
/// Both the planning evidence and the page evidence use this one file, so "the controls this setup
/// produces" is one list.
List<int> akyirrControlFile() => <int>[
  // 1 "Left Eye" f1 k4: the eye's colour.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(1),
    field: 1,
    key: 4,
    uiType: ScriptUiType.swatch,
    valueInfo: ValueInfo(
      type: DataType.colour.value,
      size: 4,
      flags: ValueFlags.persistent,
    ),
  ),
  // 1 "Left Eye" f2 k1: the shape, an enum.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(1),
    field: 2,
    key: 1,
    uiType: ScriptUiType.dropdown,
    valueInfo: ValueInfo(
      type: DataType.enum_.value,
      size: 1,
      flags: ValueFlags.persistent,
    ),
    options: const ['Circle', 'Box', 'Cross'],
  ),
  // 0 "Subscriptions" f0 k0: a number with limits.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(0),
    field: 0,
    key: 0,
    uiType: ScriptUiType.slider,
    valueInfo: ValueInfo(type: DataType.number.value, size: 4),
    min: 0,
    max: 100,
    step: 1,
  ),
  // 0 "Subscriptions" f4 k0: a bool.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(0),
    field: 4,
    key: 0,
    uiType: ScriptUiType.toggle,
    valueInfo: ValueInfo(type: DataType.bool_.value, size: 1),
  ),
  // 2 "Right Eye" f1 k4: the other eye's colour.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(2),
    field: 1,
    key: 4,
    uiType: ScriptUiType.swatch,
    valueInfo: ValueInfo(
      type: DataType.colour.value,
      size: 4,
      flags: ValueFlags.persistent,
    ),
  ),
  // STALE: the image holds block 2 field 2 key 2 as an Enum of 1 byte, not a Number of 4.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(2),
    field: 2,
    key: 2,
    uiType: ScriptUiType.slider,
    valueInfo: ValueInfo(type: DataType.number.value, size: 4),
    min: 0,
    max: 1,
  ),
  // ABSENT: there is no dynamic block 9 in this image.
  ...DiFile.encodeRecord(
    blockWord: _blockWord(9),
    field: 0,
    key: 0,
    uiType: ScriptUiType.toggle,
    valueInfo: ValueInfo(type: DataType.bool_.value, size: 1),
  ),
  // NOT DYNAMIC: type 0x09 (Button) instance 5. A `.DI` record addresses a dynamic block only, so
  // this one is refused from the file itself - the device is never asked about it.
  ...DiFile.encodeRecord(
    blockWord: diBlockWord(0x09, 5),
    field: 0,
    key: 0,
    uiType: ScriptUiType.toggle,
    valueInfo: ValueInfo(type: DataType.bool_.value, size: 1),
  ),
];

/// The `BlockIndex` word of a dynamic block's global index: `type << 6 | instance`.
int _blockWord(int index) =>
    diBlockWord(dynamicTypeForIndex(index), index & 0x3F);

/// One keyed row of a fixture block.
class DiFixtureRow {
  final ValueInfo meta;
  final List<int> value;

  const DiFixtureRow({required this.meta, required this.value});
}

/// One dynamic block in the fixture device.
class DiFixtureBlock {
  final int index;
  final String name;
  final Map<int, DiFixtureRow> rows;

  /// The rows' names as the block's `.DN_<hex2>` file states them, keyed by [diValueKey]: the
  /// file is positional in the table's order, so a fake that generates it names each entry by the
  /// address that entry carries.
  final Map<int, String> rowNames;

  /// A `.DN_` file served EXACTLY as given, instead of one generated from [rowNames] - the way a
  /// test models a file written for another table revision.
  final List<int>? namesBytes;

  const DiFixtureBlock({
    required this.index,
    required this.name,
    required this.rows,
    this.rowNames = const <int, String>{},
    this.namesBytes,
  });
}

/// The device the `.DI` page reads from.
class DiTestDevice extends FakeTolerantChannel {
  DiTestDevice({List<DiFixtureBlock> blocks = const [], this.di})
    : blocks = {for (final b in blocks) b.index: b};

  /// The fixture blocks, by global dynamic index.
  final Map<int, DiFixtureBlock> blocks;

  /// The `.DI` file's bytes, or null for a device that holds none.
  List<int>? di;

  /// Every accepted write, in order: the address, the ValueInfo and the bytes, plus the raw CID-3
  /// payload so an evidence run can quote the register frame itself.
  final List<
    ({
      int block,
      int field,
      int key,
      ValueInfo meta,
      List<int> value,
      List<int> payload,
    })
  >
  writes = [];

  /// Builds the device from a captured setup archive: its dynamic blocks are the device's, and a
  /// row's bytes are the archive's own semantic value decoded back to the wire.
  factory DiTestDevice.fromArchive(String path, {List<int>? di}) {
    final json =
        jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
    final archive = BackupDevice.fromJson(json);
    final blocks = <DiFixtureBlock>[];
    for (final block in archive.blocks) {
      if (!block.isDynamic) continue;
      final rows = <int, DiFixtureRow>{};
      for (final entry in block.entries) {
        final type = dataTypeFromWord(entry.type);
        if (type == null) continue;
        final bytes = decodeSemantic(type, entry.value, size: entry.size) ??
            const <int>[];
        rows[diValueKey(block.instance, entry.fieldIndex, entry.keyIndex)] =
            DiFixtureRow(
              meta: ValueInfo(
                type: type.value,
                size: entry.size,
                flags: flagsFromWords(entry.flags),
              ),
              value: bytes,
            );
      }
      blocks.add(
        DiFixtureBlock(index: block.instance, name: block.name, rows: rows),
      );
    }
    return DiTestDevice(blocks: blocks, di: di);
  }

  /// The `.DT_` bytes this device serves for the block at [index] - the table a `.DN_` file's hash
  /// is checked against.
  List<int>? tableOf(int index) {
    final block = blocks[index];
    return block == null ? null : _tableOf(block);
  }

  /// The block's metadata: the banked type, with the field count in `size`.
  ValueInfo metaOf(DiFixtureBlock block) {
    var fields = 0;
    for (final key in block.rows.keys) {
      fields = math.max(fields, ((key >> 8) & 0xFF) + 1);
    }
    return ValueInfo(type: dynamicTypeForIndex(block.index), size: fields);
  }

  /// The block's `.DT_` bytes in the hashed format: its rows sorted by (field, key), the entry
  /// carrying each row's own ValueInfo. Null when the block holds no row (no table to state).
  List<int>? _tableOf(DiFixtureBlock block) {
    if (block.rows.isEmpty) return null;
    final keys = block.rows.keys.toList()..sort();
    return dynamicTable([
      for (final key in keys)
        (
          key & 0xFFFF,
          block.rows[key]!.meta.type,
          block.rows[key]!.meta.size,
          block.rows[key]!.meta.flags,
        ),
    ]);
  }

  /// One whole file, in the fragment stream a CID-5 read returns.
  PacketResponse _fileReply(String name, List<int> bytes) {
    final chunks = <FragmentChunk>[];
    for (var off = 0; off < bytes.length; off += 64) {
      chunks.add(
        FragmentChunk(chunks.length, [
          ...StorageClient.padName(name),
          ...bytes.sublist(off, math.min(off + 64, bytes.length)),
        ]),
      );
    }
    return PacketResponse(
      payload: [for (final c in chunks) ...c.body],
      success: true,
      fail: false,
      chunks: chunks,
      missing: const [],
      stopped: true,
      total: chunks.length,
    );
  }

  @override
  Future<PacketResponse> answer(
    int targetId,
    ServiceType service,
    int functionCid, {
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (service == ServiceType.storage && functionCid == 5) {
      final asked = StorageClient.unpadName(payload);
      // A dynamic block's NAME lives in its `.DN_` file and is checked against the hash of its
      // `.DT_` table (firmware card t_4d44fe39), so the device this page reads serves both.
      final nameFile = _dynamicFileIndex(asked, '.DN_');
      if (nameFile != null) {
        final block = blocks[nameFile];
        final table = block == null ? null : _tableOf(block);
        if (block == null || table == null) {
          return const PacketResponse(payload: [], success: true, fail: true);
        }
        if (block.namesBytes != null) return _fileReply(asked, block.namesBytes!);
        // Positional in the table's order, which [_tableOf] sorts by (field, key).
        final keys = block.rows.keys.toList()..sort();
        return _fileReply(
          asked,
          dynamicNames(uint32FromBytes(table, 2), [
            block.name,
            for (final key in keys) block.rowNames[key] ?? '',
          ]),
        );
      }
      final tableFile = _dynamicFileIndex(asked, '.DT_');
      if (tableFile != null) {
        final block = blocks[tableFile];
        final table = block == null ? null : _tableOf(block);
        if (table == null) {
          return const PacketResponse(payload: [], success: true, fail: true);
        }
        return _fileReply(asked, table);
      }
      if (asked.toUpperCase() == diFileName.trim().toUpperCase()) {
        final bytes = di;
        if (bytes == null) {
          // The device's answer for a name its table does not carry: FAIL, no bytes.
          return const PacketResponse(payload: [], success: false, fail: true);
        }
        final chunks = <FragmentChunk>[];
        for (var off = 0; off < bytes.length; off += 64) {
          chunks.add(
            FragmentChunk(chunks.length, [
              ...StorageClient.padName(diFileName),
              ...bytes.sublist(off, math.min(off + 64, bytes.length)),
            ]),
          );
        }
        return PacketResponse(
          payload: [for (final c in chunks) ...c.body],
          success: true,
          fail: false,
          chunks: chunks,
          missing: const [],
          stopped: true,
          total: chunks.length,
        );
      }
    }
    if (service == ServiceType.register && functionCid == RegisterCid.read) {
      final bi = uint32FromBytes(payload);
      final global = globalIndexFor(blockInfoType(bi), blockInfoInstance(bi));
      final field = blockInfoField(bi);
      final key = blockInfoKey(bi);
      final block = blocks[global];
      if (block == null) {
        return const PacketResponse(payload: [], success: false, fail: true);
      }
      if (field == 0xFF) {
        final meta = metaOf(block);
        return wholeReply([
          ...uint32ToBytes(bi),
          ...meta.toBytes(),
        ]);
      }
      final row = block.rows[diValueKey(global, field, key)];
      if (row == null) {
        return const PacketResponse(payload: [], success: false, fail: true);
      }
      return wholeReply([
        ...uint32ToBytes(bi),
        ...row.meta.toBytes(),
        ...row.value,
      ]);
    }
    if (service == ServiceType.register && functionCid == DynamicCid.getName) {
      final global = u16FromBytes(payload);
      final block = blocks[global];
      if (block == null) {
        return const PacketResponse(payload: [], success: false, fail: true);
      }
      final name = List<int>.filled(16, 0x00);
      final chars = block.name.codeUnits;
      for (var i = 0; i < chars.length && i < 16; i++) {
        name[i] = chars[i];
      }
      return wholeReply(name);
    }
    if (service == ServiceType.register && functionCid == RegisterCid.write) {
      final bi = uint32FromBytes(payload);
      final global = globalIndexFor(blockInfoType(bi), blockInfoInstance(bi));
      final field = blockInfoField(bi);
      final key = blockInfoKey(bi);
      final meta = ValueInfo.fromBytes(payload, 4, key);
      final value = payload.sublist(8, 8 + meta.size);
      final block = blocks[global];
      if (block == null) {
        return const PacketResponse(payload: [], success: false, fail: true);
      }
      block.rows[diValueKey(global, field, key)] = DiFixtureRow(
        meta: ValueInfo(
          type: meta.type,
          size: meta.size,
          flags: meta.flags,
          key: key,
        ),
        value: value,
      );
      writes.add((
        block: global,
        field: field,
        key: key,
        meta: meta,
        value: value,
        payload: List<int>.from(payload),
      ));
      return wholeReply([
        ...uint32ToBytes(bi),
        ...meta.toBytes(),
        ...value,
      ]);
    }
    return const PacketResponse(payload: [], success: true, fail: false);
  }
}
