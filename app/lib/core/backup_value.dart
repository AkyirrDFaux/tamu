/// Semantic value codec for the backup format (Docs/App/Backup.md).
///
/// "The storage format is semantic (types, keys, enums, etc. are described in
/// words), numbers are not used unless it's the literal value or index."
///
/// Pure functions: raw wire bytes <-> semantic JSON. Used by the archive model
/// (`backup_format.dart`) and the capture/restore I/O (`backup.dart`).
library;

import 'dart:typed_data';

import 'block_registry.dart';
import 'hex_bytes.dart';
import 'render_dict.dart';
import 'types.dart';

// ---------------------------------------------------------------------------
// Flags
// ---------------------------------------------------------------------------

/// Passive value flags described in words (Docs/Services/Register.md).
List<String> flagWords(int flags) {
  return [
    if (flags & ValueFlags.readOnly != 0) 'Read Only',
    if (flags & ValueFlags.persistent != 0) 'Persistent',
    if (flags & ValueFlags.trigger != 0) 'Trigger',
  ];
}

/// Rebuilds the passive flag bits from their words.
int flagsFromWords(List<String> words) {
  var flags = 0;
  for (final w in words) {
    switch (w) {
      case 'Read Only':
        flags |= ValueFlags.readOnly;
      case 'Persistent':
        flags |= ValueFlags.persistent;
      case 'Trigger':
        flags |= ValueFlags.trigger;
    }
  }
  return flags;
}

/// Semantic kind of a device file, derived from its 8-char name
/// (Docs/App/Service views/Storage.md: "formats the files based on the file name").
/// True when [name] is the requester-subscription table's file.
///
/// Its contents are captured and restored semantically (`RestoreKind.subscription`), so the file
/// itself is never archived or written back - the device regenerates its own `.SUBREQ` on save.
bool isSubscriptionTable(String name) {
  final upper = name.replaceAll('\x00', '').trim().toUpperCase();
  return upper == '.SUBREQ' || upper == 'SUBREQ';
}

/// True when [name] is one of the device's own persistence files.
///
/// A dotted name is the device's private persistent state, never user data, so it is never carried
/// as a raw file: the firmware writes the static persistent mirror (`.SV`), the SNDB (`.SNREG`) and
/// each dynamic block's `.DT_xx` table / `.DV_xx` values itself, and rebuilds the filesystem's own
/// `.TABLE` on demand. The restore rebuilds this state semantically, so archiving a raw copy would
/// let a foreign device's persistent space be written over a target.
bool isDevicePersistence(String name) {
  final upper = name.replaceAll('\x00', '').trim().toUpperCase();
  return upper == '.SV' ||
      upper == '.SNREG' ||
      upper == '.TABLE' ||
      upper.startsWith('.DT_') ||
      upper.startsWith('.DV_');
}

String backupFileKind(String name) {
  final upper = name.replaceAll('\x00', '').trim().toUpperCase();
  if (upper.startsWith('SCR_')) return 'Script';
  if (upper == '.SNREG') return 'Serial registry';
  if (upper == '.SV' || upper == '.SUBREQ' || upper == 'SUBREQ') {
    return 'Registry backup';
  }
  if (upper.startsWith('.DV_') || upper.startsWith('.DT_')) {
    return 'Registry backup';
  }
  if (upper.startsWith('LAY') || upper.endsWith('.LAY')) return 'LED layout';
  if (upper.endsWith('.TXT') || upper.endsWith('.LOG')) return 'Text';
  return 'Binary';
}

/// True when a file of [kind] has a semantic form in the backup model, so its bytes are decoded
/// into that form and the file is rebuilt on restore (`Docs/App/Backup.md`: "a file that has a
/// semantic form never also travels as raw bytes").
///
/// A `SCR_XXX` script is stored as the semantic script and an LED layout as the semantic map; both
/// are read and dropped from `files[]` whatever the "include device files" choice says, because
/// they are semantic data rather than a raw device file. A file of such a kind whose image fails to
/// parse has no semantic form after all and keeps its bytes.
bool hasSemanticForm(String kind) => kind == 'Script' || kind == 'LED layout';

// ---------------------------------------------------------------------------
// Semantic value codec
// ---------------------------------------------------------------------------

/// Lower-case hex of [bytes] (the upper-case encoder is `serialNumberToHex` in types.dart).
String hexBytes(List<int> bytes) => serialNumberToHex(bytes).toLowerCase();

// The decoder of those strings is `parseHexBytes` in hex_bytes.dart: one parser for the app, strict
// in the editors and lenient (with a counted warning) on the archive-import path below.

/// Encodes raw wire [bytes] of [type] into a semantic JSON value. Enum and
/// device-type values become their name; numbers stay literal; unknown types fall
/// back to a `{hex: ...}` map so nothing is lost.
///
/// [typeCode] is the row's FULL wire type code when the caller has it: a container's shape lives
/// there (`0x0212` is 2x3), and `type` is only its family. A matrix without one states no shape and
/// keeps its bytes as hex rather than guessing.
Object? encodeSemantic(
  DataType type,
  List<int> bytes, {
  FieldInfo? info,
  int? typeCode,
}) {
  switch (type) {
    case DataType.none:
      return null;
    case DataType.bool_:
      return bytes.isNotEmpty && bytes[0] != 0;
    case DataType.number:
      return bytes.length >= 4 ? numberFromBytes(bytes) : bytesToInt(bytes);
    case DataType.integer:
      if (bytes.isEmpty) return null;
      return bytes.length < 4 ? bytesToInt(bytes) : int32FromBytes(bytes);
    case DataType.uint32:
      if (bytes.isEmpty) return null;
      return bytes.length < 4 ? bytesToInt(bytes) : uint32FromBytes(bytes);
    case DataType.enum_:
      if (bytes.isEmpty) return null;
      final raw = bytes.length < 4
          ? bytesToInt(bytes)!
          : uint32FromBytes(bytes);
      return info?.enumValues?[raw] ?? raw;
    case DataType.devType:
      if (bytes.length < 2) return null;
      return DeviceType.fromValue(bytes[0] | (bytes[1] << 8)).label;
    case DataType.sn:
      return bytes.length >= 14
          ? serialNumberToHex(bytes.sublist(0, 14))
          : hexBytes(bytes);
    case DataType.id:
      if (bytes.length >= 2) return idToString(bytes[0] | (bytes[1] << 8));
      return bytes.isEmpty ? null : bytes[0];
    case DataType.text:
    case DataType.name:
    case DataType.char:
    case DataType.filename:
      return decodePaddedString(bytes);
    case DataType.vector:
      if (bytes.length < 4) return hexBytes(bytes);
      final n = bytes.length ~/ 4;
      return [for (var i = 0; i < n; i++) numberFromBytes(bytes, i * 4)];
    case DataType.matrix:
      // A matrix is exactly its cells: rows and columns come from the TYPE CODE (`0x0212`), never
      // from a height/width prefix - the wire dropped that prefix on 2026-12-06, so a 2x3 is 24 B.
      final shape = valueShapeOfType(typeCode ?? type.value);
      if (shape == null || shape.sizeBytes > bytes.length) {
        return {'hex': hexBytes(bytes)};
      }
      return {
        'rows': shape.rows,
        'cols': shape.cols,
        'values': [
          for (var r = 0; r < shape.rows; r++)
            [
              for (var c = 0; c < shape.cols; c++)
                numberFromBytes(bytes, (r * shape.cols + c) * 4),
            ],
        ],
      };
    case DataType.colour:
      if (bytes.length < 4) return hexBytes(bytes);
      return {'r': bytes[0], 'g': bytes[1], 'b': bytes[2], 'a': bytes[3]};
    case DataType.unknownKeyed:
    case DataType.geometry:
    case DataType.texture:
      return encodeDictionary(type.value, bytes);
    case DataType.blockInfo:
      if (bytes.length < 4) return hexBytes(bytes);
      final bi = uint32FromBytes(bytes);
      final type = (bi >> 22) & 0x3FF;
      return {
        'block': blockTypeLabel(type),
        // The semantic form carries the GLOBAL index of a banked block, not the wire's 6-bit
        // local instance: the decoder rebuilds the bank type from it (decodeSemantic's blockInfo
        // arm). A global index >= 64 used to round-trip into bank 0.
        'instance': globalIndexFor(type, (bi >> 16) & 0x3F),
        'field': (bi >> 8) & 0xFF,
        'key': bi & 0xFF,
      };
    case DataType.undefined:
      return {'hex': hexBytes(bytes)};
  }
}

/// Decodes a semantic JSON [value] back into raw wire bytes for [type]. Returns
/// null when the value is missing or incompatible with the requested type/size.
///
/// [warnings] is the archive-import side of the hex ruling (see `hex_bytes.dart`): a hex string
/// whose digit count is odd still decodes - a restore must not start refusing an archive it imports
/// today - and every dropped digit is appended here, attributed to the row by whoever reads it.
List<int>? decodeSemantic(
  DataType type,
  Object? value, {
  FieldInfo? info,
  int? size,
  int? typeCode,
  List<HexTruncation>? warnings,
}) {
  switch (type) {
    case DataType.none:
      return const <int>[];
    case DataType.bool_:
      return [value == true ? 1 : 0];
    case DataType.number:
      return value is num ? numberToBytes(value.toDouble()) : null;
    case DataType.integer:
      return value is num ? intToBytes(value.toInt(), size ?? 4) : null;
    case DataType.uint32:
      return value is num ? uint32ToBytes(value.toInt()) : null;
    case DataType.enum_:
      final raw = _enumRaw(value, info);
      return raw == null ? null : intToBytes(raw, size ?? 4);
    case DataType.devType:
      final raw = _deviceTypeRaw(value);
      return raw == null ? null : [raw & 0xFF, (raw >> 8) & 0xFF];
    case DataType.sn:
      if (value is! String) return null;
      final parse = parseHexBytes(value, strict: false);
      warnings?.addAll(parse.warnings);
      final sn = parse.bytes!;
      return sn.length >= 14 ? sn.sublist(0, 14) : null;
    case DataType.id:
      return _idBytes(value, size);
    case DataType.text:
    case DataType.name:
    case DataType.char:
    case DataType.filename:
      if (value is! String) return null;
      var out = value.codeUnits;
      if (size != null) {
        // Mirror the firmware's fixed-width character field (B10): truncate an over-long
        // string and NUL-pad a short one, so the result is exactly `size` bytes.
        if (out.length > size) {
          out = out.sublist(0, size);
        } else if (out.length < size) {
          out = [...out, ...List<int>.filled(size - out.length, 0x00)];
        }
      }
      return out;
    case DataType.vector:
      if (value is! List) return null;
      final out = BytesBuilder();
      for (final v in value) {
        if (v is! num) return null;
        out.add(numberToBytes(v.toDouble()));
      }
      return out.toBytes();
    case DataType.matrix:
      return _matrixBytes(
        value,
        valueShapeOfType(typeCode ?? semanticMatrixTypeCode(value) ?? -1),
      );
    case DataType.colour:
      if (value is Map) {
        final r = value['r'], g = value['g'], b = value['b'], a = value['a'];
        if (r is num && g is num && b is num && a is num) {
          return [r.toInt(), g.toInt(), b.toInt(), a.toInt()];
        }
      }
      return null;
    case DataType.unknownKeyed:
    case DataType.geometry:
    case DataType.texture:
      return decodeDictionary(type.value, value, warnings: warnings);
    case DataType.blockInfo:
      if (value is! Map) return null;
      final type = _blockTypeRaw(value['block']);
      final inst = value['instance'],
          field = value['field'],
          key = value['key'];
      if (type == null || inst is! num || field is! num || key is! num) {
        return null;
      }
      // A banked block's semantic word is the service marker (`BlockType.dynamic`/`script`),
      // which is not a wire type: the wire needs the bank the global index selects, or the
      // firmware's block-range check rejects the address outright.
      final global = inst.toInt();
      final wire = type == BlockType.dynamic.value
          ? dynamicTypeForIndex(global)
          : type == BlockType.script.value
          ? scriptTypeForIndex(global)
          : type;
      return uint32ToBytes(
        makeBlockInfo(wire, global, field.toInt(), key.toInt()),
      );
    case DataType.undefined:
      if (value is Map && value['hex'] is String) {
        final parse = parseHexBytes(value['hex'] as String, strict: false);
        warnings?.addAll(parse.warnings);
        return parse.bytes;
      }
      return null;
  }
}

int? _enumRaw(Object? value, FieldInfo? info) =>
    _rawFromWord(value, info?.enumValues);

int? _deviceTypeRaw(Object? value) =>
    _rawFromWord(value, {for (final t in DeviceType.values) t.value: t.label});

/// Resolves a block-type word (or number) back to its raw value, with the System block
/// (0x00) resolved explicitly (its word is "System", not the "None" tombstone).
int? _blockTypeRaw(Object? value) {
  if (value is String && value == 'System') return systemBlockTypeValue;
  return _rawFromWord(value, {
    for (final t in BlockType.values) t.value: t.label,
  });
}

/// Shared prologue of the word -> raw-value lookups used when applying a semantic backup:
/// a number passes through, a string is matched against the [options] label->value table and
/// otherwise parsed as a number.
int? _rawFromWord(Object? value, Map<int, String>? options) {
  if (value is num) return value.toInt();
  if (value is String) {
    if (options != null) {
      for (final entry in options.entries) {
        if (entry.value == value) return entry.key;
      }
    }
    return int.tryParse(value);
  }
  return null;
}

List<int>? _idBytes(Object? value, int? size) {
  if (value is num) return intToBytes(value.toInt(), size ?? 2);
  if (value is String) {
    final id = idFromString(value);
    return id == null ? null : [id & 0xFF, (id >> 8) & 0xFF];
  }
  return null;
}

/// The type code a matrix's semantic value states (`rows` x `cols` in the archive), or null when
/// the value states none or a shape no code can hold.
///
/// This is the archive-import half of "the shape is in the type": an archive written before the
/// encoding carries a matrix's shape in its VALUE (`{"rows": 2, "cols": 3, "values": ...}`), and
/// the wire carries it in the TYPE CODE, so importing derives one from the other.
int? semanticMatrixTypeCode(Object? value) {
  if (value is! Map) return null;
  final rows = value['rows'], cols = value['cols'];
  if (rows is! num || cols is! num) return null;
  final r = rows.toInt(), c = cols.toInt();
  if (r < 1 || r > 16 || c < 1 || c > 16) return null;
  return matrixTypeCode(r, c);
}

/// The wire type code an archived row declares, or null when its own fields cannot state one.
///
/// [typeWord] is the archive's semantic type word, [size] the row's declared byte length and
/// [value] its semantic value. A scalar is its own code; a vector's shape is `size / 4`; a
/// matrix's shape is the one its semantic value states. Null means "the archive does not say",
/// and a caller falls back to the live row's type rather than inventing a shape.
int? archiveEntryTypeCode(String typeWord, int size, Object? value) {
  final type = dataTypeFromWord(typeWord);
  if (type == null) return null;
  if (type == DataType.vector) {
    final n = size ~/ 4;
    if (n >= 1 && n <= 255 && n * 4 == size) return vectorTypeCode(n);
    return null;
  }
  if (type == DataType.matrix) return semanticMatrixTypeCode(value);
  return type.value;
}

/// A matrix's cells, row-major, with NO prefix: the shape is in the row's type code, so [shape]
/// says how many cells there are and the semantic value must state that same grid.
List<int>? _matrixBytes(Object? value, ValueShape? shape) {
  if (value is! Map || shape == null) return null;
  final h = value['rows'], w = value['cols'], rows = value['values'];
  if (h is! num || w is! num || rows is! List) return null;
  final hh = h.toInt(), ww = w.toInt();
  if (hh != shape.rows || ww != shape.cols) return null;
  if (rows.length != hh) return null;
  final out = BytesBuilder();
  for (final row in rows) {
    if (row is! List || row.length != ww) return null;
    for (final cell in row) {
      if (cell is! num) return null;
      out.add(numberToBytes(cell.toDouble()));
    }
  }
  return out.toBytes();
}

// ---------------------------------------------------------------------------
// Dictionaries (LED display geometry/texture)
// ---------------------------------------------------------------------------

/// Encodes a keyed-dictionary field value into a list of semantic entries.
List<Map<String, dynamic>> encodeDictionary(int dictType, List<int> bytes) {
  final entries = parseKeyedDict(bytes);
  if (entries == null) return [];
  return [
    for (final e in entries)
      {
        'key': renderDictKeyName(dictType, e.key),
        'keyIndex': e.key,
        'type': dataTypeWord(e.meta.dataType),
        'flags': flagWords(e.meta.flags),
        // The archive states a container entry's byte length, because its type WORD is only the
        // family: on import the shape is rebuilt from this size (a vector) or from the semantic
        // value itself (a matrix), and the row is written with a whole type code.
        'size': e.value.length,
        'value': encodeSemantic(
          e.meta.dataType,
          e.value,
          info: renderKeyFieldInfo(dictType, e.key),
          typeCode: e.meta.type,
        ),
      },
  ];
}

/// Rebuilds a keyed-dictionary field value from its semantic entries.
///
/// [warnings] is threaded on like `decodeSemantic`'s: an entry of a hex-carrying type (`Serial
/// number`, `Undefined`) reports a dropped digit through the same list.
List<int>? decodeDictionary(
  int dictType,
  Object? value, {
  List<HexTruncation>? warnings,
}) {
  if (value is! List) return null;
  final entries = <KeyedEntry>[];
  for (final raw in value) {
    if (raw is! Map) return null;
    final key = _dictKeyIndex(dictType, raw);
    final type = dataTypeFromWord(raw['type'] as String? ?? '');
    if (key == null || type == null) return null;
    // A container's shape is in the TYPE CODE. Inside an archive it is stated by the entry's own
    // semantic value, so the row this rebuilds carries the code the new encoding needs.
    final entryCode = archiveEntryTypeCode(
      raw['type'] as String? ?? '',
      (raw['size'] as num?)?.toInt() ?? 0,
      raw['value'],
    );
    final bytes = decodeSemantic(
      type,
      raw['value'],
      info: renderKeyFieldInfo(dictType, key),
      typeCode: entryCode,
      warnings: warnings,
    );
    if (bytes == null) return null;
    final code = entryCode ?? _containerCodeFromBytes(type, bytes) ?? type.value;
    entries.add(
      KeyedEntry(
        key: key,
        meta: ValueInfo(
          type: code,
          flags: flagsFromWords((raw['flags'] as List?)?.cast<String>() ?? []),
          key: key,
          size: bytes.length,
        ),
        value: bytes,
      ),
    );
  }
  return buildKeyedDict(entries);
}

/// The type code a container's already-decoded bytes state on their own: a vector's element count
/// is its byte length, and a matrix has no prefix to read one from (its shape came from the archive
/// value or the live row), so only the vector case answers.
int? _containerCodeFromBytes(DataType type, List<int> bytes) {
  if (type != DataType.vector || bytes.isEmpty || bytes.length % 4 != 0) {
    return null;
  }
  final n = bytes.length ~/ 4;
  return n <= 255 ? vectorTypeCode(n) : null;
}

int? _dictKeyIndex(int dictType, Map raw) {
  final keyIndex = raw['keyIndex'];
  if (keyIndex is num) return keyIndex.toInt();
  final name = raw['key'];
  if (name is String) {
    for (var k = 0; k < 32; k++) {
      if (renderDictKeyName(dictType, k) == name) return k;
    }
  }
  return null;
}
