/// A dynamic block's NAMES: the app's `.DN_<hex2>` file, its reader and its writer.
///
/// The name used to live in the block's `.DT_` table, and the firmware answered it through the
/// Dynamic service (`Get Name`/`Set Name`, CIDs 0x12/0x13). Both are gone (firmware card
/// t_4d44fe39): `MemoryDynamic.h` keeps no name in RAM and never opens this file, the register's
/// meta read answers an empty name slot, and `Create Dynamic` takes only the block's index. The
/// owner's design (2026-12-06): *"drop the name field from the dynamic block table, and instead
/// create an optional .DN_XX file with names for the block, fields and keys .... it's never
/// loaded into ram, it's only for the app to read"*.
///
/// The file (`firmware/src/Core/Functions/MemoryDynamic.h` "The three files"):
///
///   tableHash  u32   the CRC-32 of the TABLE's entry bytes - the same hash `.DT_` and `.DV_`
///                    carry, so the three can be told apart by revision
///   names      (entryCount + 1) * 16 B, positional and NUL-padded, in table order: [0] the
///              block's name, [i + 1] the name of table entry i
///
/// There is no version word: the hash IS the version. A `.DN_` whose hash is not its table's is
/// another revision's, and applying it would put one block's names on another's rows - so it is
/// never applied. The reader returns the reason instead, and the caller addresses by number.
///
/// A name here is a STORED name, not a label: an unnamed row is left blank (the register view
/// still prints `Field 7` as a label, and the script language writes `@Block.7`), and a name that
/// happens to read `Field 0` is still the stored name, because the file states it.
library;

import 'dart:typed_data';

import 'bootloader.dart';
import 'device_backup.dart';
import 'storage_client.dart';
import 'types.dart';

/// `.DT_<hex2>`: the table (firmware). Its existence is the block's.
String dynamicTableFileName(int globalIndex) => '.DT_${_dynamicHex(globalIndex)}';

/// `.DV_<hex2>`: the persistent value space (firmware).
String dynamicValuesFileName(int globalIndex) => '.DV_${_dynamicHex(globalIndex)}';

/// `.DN_<hex2>`: the names (this file - the app's).
String dynamicNamesFileName(int globalIndex) => '.DN_${_dynamicHex(globalIndex)}';

/// The block's global index (0..255, hex, two digits) as the firmware names its files.
String _dynamicHex(int globalIndex) =>
    (globalIndex & 0xFF).toRadixString(16).toUpperCase().padLeft(2, '0');

/// One block's names, tied to the table revision they were written for.
///
/// [entryNames] is positional in the table's own order, so a name reaches a row only through the
/// table it was written for - there is no second map that could drift.
class DynamicBlockNames {
  final int tableHash;
  final String blockName;
  final List<String> entryNames;
  final DynamicTable table;

  const DynamicBlockNames({
    required this.tableHash,
    required this.blockName,
    required this.entryNames,
    required this.table,
  });

  /// The stored name of one table row, or '' when the file leaves it blank.
  String nameOf(int field, int key) {
    for (var i = 0; i < table.entries.length; i++) {
      final e = table.entries[i];
      if (e.field == field && e.key == key) {
        return i < entryNames.length ? entryNames[i] : '';
      }
    }
    return '';
  }

  /// True when the file names the block itself (an empty file names nothing).
  bool get hasBlockName => blockName.isNotEmpty;
}

/// What reading a block's name file produced: the names when the file belongs to the table that
/// is on the device, and otherwise WHY it could not be applied.
///
/// [fault] is null when there is simply nothing to apply - no table yet, or no `.DN_` file - which
/// is not a fault: a block the app has not named yet is addressed by number, exactly as one whose
/// table revision changed is.
class DynamicNameRead {
  final DynamicBlockNames? names;
  final DynamicTable? table;
  final String? fault;

  const DynamicNameRead({this.names, this.table, this.fault});

  bool get named => names != null;
}

/// Reads one block's table and name file.
///
/// The table is read here (not taken from a register walk) because the hash the name file is
/// checked against is a digest of the table's ENTRY BYTES, offsets included - a fact only the
/// `.DT_` file carries. [table] lets a caller that already has the decoded table skip that read.
Future<DynamicNameRead> readDynamicBlockNames({
  required int deviceId,
  required int globalIndex,
  StorageClient? storage,
  DynamicTable? table,
}) async {
  final store = storage ?? StorageClient(deviceId: deviceId);
  DynamicTable? decoded = table;
  if (decoded == null) {
    final read = await store.readFileWhole(dynamicTableFileName(globalIndex));
    if (read.absent) return const DynamicNameRead();
    if (!read.ok) {
      return DynamicNameRead(
        fault:
            'the block table ${dynamicTableFileName(globalIndex)} could not be '
            'read (${read.detail}), so the block has no name from the device',
      );
    }
    decoded = decodeDynamicTable(read.bytes!);
    if (decoded == null) {
      return DynamicNameRead(
        fault:
            'the block table ${dynamicTableFileName(globalIndex)} is not a table '
            'of the current format, so the block has no name from the device',
      );
    }
  }

  final nameRead = await store.readFileWhole(
    dynamicNamesFileName(globalIndex),
  );
  if (nameRead.absent) return DynamicNameRead(table: decoded);
  if (!nameRead.ok) {
    return DynamicNameRead(
      table: decoded,
      fault:
          'the name file ${dynamicNamesFileName(globalIndex)} could not be read '
          '(${nameRead.detail}), so the block and its rows are addressed by '
          'number',
    );
  }
  final decodedNames = _decodeDynamicNames(
    nameRead.bytes!,
    tableHash: decoded.tableHash,
    entryCount: decoded.entries.length,
  );
  if (decodedNames.fault != null) {
    return DynamicNameRead(
      table: decoded,
      fault:
          '${dynamicNamesFileName(globalIndex)} ${decodedNames.fault} - the '
          'block and its rows are addressed by number',
    );
  }
  return DynamicNameRead(
    table: decoded,
    names: DynamicBlockNames(
      tableHash: decoded.tableHash,
      blockName: decodedNames.blockName!,
      entryNames: decodedNames.entryNames!,
      table: decoded,
    ),
  );
}

/// The two halves of a decoded name file, or the reason it cannot be applied.
class _DecodedNames {
  final String? blockName;
  final List<String>? entryNames;
  final String? fault;

  const _DecodedNames({
    this.blockName,
    this.entryNames,
    this.fault,
  });
}

/// Decodes a name file's bytes against the table it must name.
///
/// The bytes must be exactly `(entryCount + 1) * 16` after the four-byte hash, and the hash must
/// be the table's: anything else is another table revision's file (`fault` names both hashes) or
/// not this format at all.
_DecodedNames _decodeDynamicNames(
  List<int> bytes, {
  required int tableHash,
  required int entryCount,
}) {
  final wanted = dynamicNamesHeaderSize + (entryCount + 1) * dynamicNameLength;
  if (bytes.length < dynamicNamesHeaderSize) {
    return const _DecodedNames(
      fault: 'is shorter than its table hash, so it is not a name file',
    );
  }
  final stored = uint32FromBytes(bytes, 0);
  if (stored != tableHash) {
    return _DecodedNames(
      fault:
          'was written for table 0x${_hex32(stored)} and this table is '
          '0x${_hex32(tableHash)}, so it names another revision',
    );
  }
  if (bytes.length != wanted) {
    return _DecodedNames(
      fault:
          'holds ${bytes.length - dynamicNamesHeaderSize} name byte(s) where '
          'this table needs ${entryCount + 1} x $dynamicNameLength, so it names '
          'a table of another shape',
    );
  }
  final names = <String>[];
  var at = dynamicNamesHeaderSize;
  for (var i = 0; i <= entryCount; i++) {
    names.add(decodePaddedName(bytes.sublist(at, at + dynamicNameLength)));
    at += dynamicNameLength;
  }
  return _DecodedNames(
    blockName: names.first,
    entryNames: names.sublist(1),
  );
}

/// `0x0000ABCD`: the hash as a report writes it.
String _hex32(int value) =>
    (value & 0xFFFFFFFF).toRadixString(16).toUpperCase().padLeft(8, '0');

/// One 16-byte name: NUL-terminated, trailing spaces trimmed.
String decodePaddedName(List<int> bytes) {
  final nul = bytes.indexOf(0);
  final end = nul >= 0 ? nul : bytes.length;
  return String.fromCharCodes(bytes.sublist(0, end)).trimRight();
}

/// One name in the file's own encoding: ASCII, NUL-padded to [dynamicNameLength].
List<int> encodePaddedName(String name) {
  final out = <int>[...name.codeUnits.take(dynamicNameLength)];
  while (out.length < dynamicNameLength) {
    out.add(0x00);
  }
  return out;
}

/// The whole `.DN_` file for [tableHash] and [names] ("[0] the block, then one per table entry").
Uint8List encodeDynamicNames(int tableHash, List<String> names) {
  final out = <int>[
    ...uint32ToBytes(tableHash),
    for (final name in names) ...encodePaddedName(name),
  ];
  return Uint8List.fromList(out);
}

/// What writing a block's names produced.
///
/// [held] is not a failure: a block whose table the device has not written yet (a block created
/// since the last Save All, which is what writes `.DT_`) keeps its name in
/// [DynamicNameCache] until the next save can put it beside a table.
class DynamicNameWrite {
  final bool written;
  final bool held;
  final String? detail;

  const DynamicNameWrite({
    required this.written,
    this.held = false,
    this.detail,
  });
}

/// Writes one block's `.DN_` file - the whole file, for the table that is on the device now.
///
/// The hash written is the CRC-32 of the table's own entry bytes, recomputed from the file and
/// checked against the hash the file states: a table whose header disagrees with its entries is
/// corrupt, and no name file is written for it. That is what makes `.DN_` and `.DT_` unable to
/// disagree - the name file is a statement about one table revision, computed from that table.
///
/// [entryNames] gives the names by address, because the table's ORDER is the device's and only
/// the table knows it. A row the map does not name keeps the name the existing file gave it, so a
/// rename of one row never blanks the others.
Future<DynamicNameWrite> writeDynamicBlockNames({
  required int deviceId,
  required int globalIndex,
  required String blockName,
  Map<(int, int), String> entryNames = const {},
  StorageClient? storage,
}) async {
  final store = storage ?? StorageClient(deviceId: deviceId);
  final tableRead = await store.readFileWhole(
    dynamicTableFileName(globalIndex),
  );
  if (tableRead.absent) {
    return DynamicNameWrite(
      written: false,
      held: true,
      detail:
          'the block has no table on the device yet (${dynamicTableFileName(globalIndex)}): '
          'Save All writes it, and the name is written with it',
    );
  }
  if (!tableRead.ok) {
    return DynamicNameWrite(
      written: false,
      detail:
          'the block table ${dynamicTableFileName(globalIndex)} could not be read '
          '(${tableRead.detail}), so no name file was written',
    );
  }
  final table = decodeDynamicTable(tableRead.bytes!);
  if (table == null) {
    return DynamicNameWrite(
      written: false,
      detail:
          'the block table ${dynamicTableFileName(globalIndex)} is not a table of '
          'the current format, so no name file was written',
    );
  }
  final computed = Bootloader.crc32(table.entryBytes);
  if (computed != table.tableHash) {
    return DynamicNameWrite(
      written: false,
      detail:
          'the block table ${dynamicTableFileName(globalIndex)} states hash '
          '0x${_hex32(table.tableHash)} but its entry bytes hash to '
          '0x${_hex32(computed)}, so the table is corrupt and no name file was '
          'written',
    );
  }

  // The names already on the device, when they belong to THIS table revision: a row this write
  // does not name keeps its name.
  final previous = await readDynamicBlockNames(
    deviceId: deviceId,
    globalIndex: globalIndex,
    storage: store,
    table: table,
  );

  final names = <String>[blockName];
  for (final entry in table.entries) {
    final given = entryNames[(entry.field, entry.key)];
    if (given != null) {
      names.add(given);
      continue;
    }
    names.add(previous.names?.nameOf(entry.field, entry.key) ?? '');
  }
  final ok = await store.writeFile(
    dynamicNamesFileName(globalIndex),
    encodeDynamicNames(table.tableHash, names),
  );
  return DynamicNameWrite(
    written: ok,
    detail: ok
        ? null
        : 'the name file ${dynamicNamesFileName(globalIndex)} did not land on '
              'the device',
  );
}

/// Removes a block's name file (the block is being deleted; the firmware removes its own two on
/// the save that frees the slot).
Future<bool> deleteDynamicBlockNames({
  required int deviceId,
  required int globalIndex,
  StorageClient? storage,
}) async {
  final store = storage ?? StorageClient(deviceId: deviceId);
  DynamicNameCache.instance.forget(deviceId, globalIndex);
  return store.deleteFile(dynamicNamesFileName(globalIndex));
}

/// The names the app knows but has not written to a `.DN_` file yet.
///
/// A block is created, and its rows are added, while the device keeps the table in RAM: the
/// `.DT_` file - and with it the revision a name file must be written for - exists only after a
/// Save All. So the name a user types at create or rename is held here until a save can write it
/// beside its table; it is never written to the register, which has no name to write.
class DynamicNameCache {
  DynamicNameCache._();

  static final DynamicNameCache instance = DynamicNameCache._();

  final Map<int, Map<int, String>> _blocks = {};
  final Map<int, Map<int, Map<(int, int), String>>> _entries = {};

  /// The name the app holds for a block, or null when it holds none.
  String? blockName(int deviceId, int globalIndex) =>
      _blocks[deviceId]?[globalIndex];

  /// The row names the app holds for a block, by (field, key).
  Map<(int, int), String> entryNames(int deviceId, int globalIndex) =>
      _entries[deviceId]?[globalIndex] ?? const {};

  /// True when the app holds a name for the block that no save has written yet.
  bool holds(int deviceId, int globalIndex) =>
      _blocks[deviceId]?.containsKey(globalIndex) ?? false;

  void rememberBlock(int deviceId, int globalIndex, String name) {
    (_blocks[deviceId] ??= {})[globalIndex] = name;
  }

  void rememberEntry(
    int deviceId,
    int globalIndex,
    int field,
    int key,
    String name,
  ) {
    final byBlock = _entries[deviceId] ??= {};
    (byBlock[globalIndex] ??= {})[(field, key)] = name;
  }

  void forget(int deviceId, int globalIndex) {
    _blocks[deviceId]?.remove(globalIndex);
    _entries[deviceId]?.remove(globalIndex);
  }

  /// Forgets every name held for a device (a full recall re-reads the device's own files).
  void forgetDevice(int deviceId) {
    _blocks.remove(deviceId);
    _entries.remove(deviceId);
  }
}
