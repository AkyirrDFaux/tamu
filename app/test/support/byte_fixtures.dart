/// The little-endian integer encoders and the `.DT_`/`.DV_`/`.DN_` builders the backup fixtures
/// share.
///
/// The device's dynamic block table (`.DT_`) was hand-built in three suites -
/// `device_backup_test` as a helper with the offsets computed, `file_viewers_test` and
/// `membackup_view_test` as inline literals with the offsets typed out - and the two
/// `u16`/`u32` encoders under them were pasted into five. A copy that drifted would model a
/// different table than the decoder under test parses, so the layout lives here once.
///
/// The layout is the HASHED one (firmware card t_4d44fe39): `entryCount u16 | tableHash u32`,
/// then one `FieldKey u16 | MemoryOffset u16 | ValueInfo u32` per entry. There is no name in the
/// table any more - a block's names are its own `.DN_` file, which [dynamicNames] builds.
library;

import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/types.dart';

/// [v] as the two little-endian bytes the wire carries.
List<int> u16(int v) => [v & 0xFF, (v >> 8) & 0xFF];

/// [v] as the four little-endian bytes the wire carries.
List<int> u32(int v) => [
  v & 0xFF,
  (v >> 8) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 24) & 0xFF,
];

/// The entry bytes of a `.DT_` table: `FieldKey u16 | MemoryOffset u16 | ValueInfo u32` per
/// entry, in the order given.
///
/// Each entry is `(fieldKey, type, size, flags)`. The offset is the entry's position in its own
/// value space: persistent entries count from the persistent space, volatile ones from the
/// volatile space, which is what the firmware's `Memory.h` layout does.
List<int> dynamicTableEntries(
  List<(int fieldKey, int type, int size, int flags)> entries,
) {
  final out = <int>[];
  var persistentOffset = 0;
  var volatileOffset = 0;
  for (final entry in entries) {
    final (fieldKey, type, size, flags) = entry;
    final persistent = flags & ValueFlags.persistent != 0;
    final offset = persistent ? persistentOffset : volatileOffset;
    if (persistent) {
      persistentOffset += size;
    } else {
      volatileOffset += size;
    }
    out.addAll([...u16(fieldKey), ...u16(offset), ...u16(type), size, flags]);
  }
  return out;
}

/// A `.DT_` table: `entryCount u16 | tableHash u32`, then the entries.
///
/// [tableHash] defaults to the CRC-32 of the entry bytes - the hash the firmware itself writes,
/// which is what a `.DN_` must carry. Pass one explicitly to model a table whose header
/// disagrees with its entries, or a name file written for a different revision.
List<int> dynamicTable(
  List<(int fieldKey, int type, int size, int flags)> entries, {
  int? tableHash,
}) {
  final body = dynamicTableEntries(entries);
  return [
    ...u16(entries.length),
    ...u32(tableHash ?? Bootloader.crc32(body)),
    ...body,
  ];
}

/// A `.DV_` value space: the table's hash header, then [space].
List<int> dynamicValues(int tableHash, List<int> space) => [
  ...u32(tableHash),
  ...space,
];

/// A `.DN_` name file: the table's hash, then the block's name and one per table entry, each
/// NUL-padded to 16 bytes.
List<int> dynamicNames(int tableHash, List<String> names) {
  final out = <int>[...u32(tableHash)];
  for (final name in names) {
    final bytes = name.codeUnits.take(16).toList();
    while (bytes.length < 16) {
      bytes.add(0x00);
    }
    out.addAll(bytes);
  }
  return out;
}

/// One dynamic block's pair of files, the hashes agreeing: its `.DT_` table and its `.DV_` value
/// space (`space` is the persistent value bytes).
({List<int> table, List<int> values}) dynamicBlockFiles(
  List<(int fieldKey, int type, int size, int flags)> entries,
  List<int> space,
) {
  final table = dynamicTable(entries);
  return (
    table: table,
    values: dynamicValues(uint32FromBytes(table, 2), space),
  );
}
