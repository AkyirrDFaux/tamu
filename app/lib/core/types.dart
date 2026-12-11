/// Shared data types (Docs/Data Formats.md) and the common block model used by
/// the memory services (Docs/Services/Register.md).
library;

import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Basic types
// ---------------------------------------------------------------------------

/// Serial number: 14-byte UUID, displayed as 28 hex characters.
String serialNumberToHex(List<int> sn) =>
    sn.map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase()).join();

/// Device ID: 16 bit (6 bit net + 10 bit device) per Data Formats.md and Packet.h.
int idNet(int id) => (id >> 10) & 0x3F;
int idDevice(int id) => id & 0x3FF;

/// The printed form of an address: `net.device`, BOTH fields DECIMAL - `39.3` is net 39, device 3,
/// i.e. the id `39 << 10 | 3`, and never `0x39`.
///
/// Decimal because this string is the archive's own form: a semantic backup is words and plain
/// numbers, and every address an archive carries (`address`, `subscriptions.requester[].provider`,
/// `sndb[].address`) is produced by this function and read back by [idFromString]. ONE radix for
/// the pair is what makes that round trip exact - printing decimal while parsing hex stored an
/// archived `"39.3"` on a device as net `0x39` = 57, so a read-back of the core's own requester row
/// reported `57.3` where the archive said `39.3` (card t_82b4537e). The wire form is not the
/// question: on the wire an address is the 16-bit integer, never text.
String idToString(int id) => '${idNet(id)}.${idDevice(id)}';

/// Parses a "net.device" address printed by [idToString]: BOTH fields DECIMAL, each inside its
/// field's width (net 0..63, device 0..1023). Anything else - a hex field (`1a.2`), a sign, a field
/// wider than its bits - is null, rather than an address silently re-read in another radix or
/// truncated into range.
int? idFromString(String text) {
  final parts = text.split('.');
  if (parts.length != 2) return null;
  final net = int.tryParse(parts[0], radix: 10);
  final dev = int.tryParse(parts[1], radix: 10);
  if (net == null || dev == null) return null;
  if (net < 0 || net > 0x3F || dev < 0 || dev > 0x3FF) return null;
  return (net << 10) | dev;
}

/// Decodes a fixed-width, space/NUL-padded string field (a block name or the System Name):
/// a NUL ends it and trailing spaces are trimmed.
String decodePaddedString(List<int> bytes) {
  final nul = bytes.indexOf(0);
  final end = nul >= 0 ? nul : bytes.length;
  return String.fromCharCodes(bytes.sublist(0, end)).trimRight();
}

/// Rounds [v] up to the next 4-byte boundary (the wire/backup alignment).
int align4(int v) => (v + 3) & ~3;

/// Whether two byte lists are identical - the one byte comparison in the tree (a restore's diff
/// classification, the flashing client's read-back check).
bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Sign-extends a 32 bit little-endian value (Dart ints are 64 bit, so the
/// sign bit must be expanded manually).
int _signExtend32(int raw) => (raw & 0x80000000) != 0 ? raw - 0x100000000 : raw;

/// Number: 16.16 SIGNED fixed point.
double numberFromBytes(List<int> bytes, [int offset = 0]) {
  final raw =
      bytes[offset] |
      (bytes[offset + 1] << 8) |
      (bytes[offset + 2] << 16) |
      (bytes[offset + 3] << 24);
  return _signExtend32(raw) / 65536.0;
}

Uint8List numberToBytes(double value) {
  final raw = (value * 65536.0).round() & 0xFFFFFFFF;
  return Uint8List(4)
    ..[0] = raw & 0xFF
    ..[1] = (raw >> 8) & 0xFF
    ..[2] = (raw >> 16) & 0xFF
    ..[3] = (raw >> 24) & 0xFF;
}

int int32FromBytes(List<int> bytes, [int offset = 0]) => _signExtend32(
  bytes[offset] |
      (bytes[offset + 1] << 8) |
      (bytes[offset + 2] << 16) |
      (bytes[offset + 3] << 24),
);

int u16FromBytes(List<int> bytes, [int offset = 0]) =>
    bytes[offset] | (bytes[offset + 1] << 8);

int uint32FromBytes(List<int> bytes, [int offset = 0]) =>
    bytes[offset] |
    (bytes[offset + 1] << 8) |
    (bytes[offset + 2] << 16) |
    (bytes[offset + 3] << 24);

Uint8List uint32ToBytes(int value) {
  final v = value & 0xFFFFFFFF;
  return Uint8List(4)
    ..[0] = v & 0xFF
    ..[1] = (v >> 8) & 0xFF
    ..[2] = (v >> 16) & 0xFF
    ..[3] = (v >> 24) & 0xFF;
}

/// The System-block software version (`YY:MM:DD:II`: 7 year + 4 month + 5 day + 16 iteration
/// bits) formatted as `year.month.day.iteration`.
String formatSoftwareVersion(List<int> bytes) {
  final v = uint32FromBytes(bytes);
  return '${(v >> 25) & 0x7F}.${(v >> 21) & 0x0F}.${(v >> 16) & 0x1F}.${v & 0xFFFF}';
}

// ---------------------------------------------------------------------------
// BlockInfo (mirror of firmware Core/Services/Register.h MakeBlockInfo)
// ---------------------------------------------------------------------------

/// Packs a BlockInfo into its 32-bit register index: type (10 bit) | instance
/// (6 bit) | field (8 bit) | key (8 bit).
int makeBlockInfo(int type, int inst, int field, int key) =>
    ((type & 0x3FF) << 22) |
    ((inst & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

int blockInfoType(int blockInfo) => (blockInfo >> 22) & 0x3FF;
int blockInfoInstance(int blockInfo) => (blockInfo >> 16) & 0x3F;
int blockInfoField(int blockInfo) => (blockInfo >> 8) & 0xFF;
int blockInfoKey(int blockInfo) => blockInfo & 0xFF;

/// The BlockInfo as 4 little-endian bytes (wire payload prefix).
Uint8List blockInfoBytes(int type, int inst, int field, int key) =>
    uint32ToBytes(makeBlockInfo(type, inst, field, key));

/// Decodes a little-endian byte string of any length into an int (null when empty).
int? bytesToInt(List<int> bytes) {
  if (bytes.isEmpty) return null;
  int value = 0;
  for (var i = 0; i < bytes.length; i++) {
    value |= bytes[i] << (8 * i);
  }
  return value;
}

/// Encodes a value as `size` little-endian bytes.
List<int> intToBytes(int value, int size) {
  final bytes = <int>[];
  for (var i = 0; i < size; i++) {
    bytes.add((value >> (8 * i)) & 0xFF);
  }
  return bytes;
}

// ---------------------------------------------------------------------------
// Enums (mirror Core/Types/Enums.h)
// ---------------------------------------------------------------------------

enum DeviceType {
  unknown(0x00),
  tamuV20A(0x01),
  valuV20(0x02), // Valu v2.0 (CH32V203G8R6), Docs/Devices.md
  dualAnalogSensor(0x03);

  final int value;
  const DeviceType(this.value);

  static DeviceType fromValue(int value) {
    for (final type in DeviceType.values) {
      if (type.value == value) return type;
    }
    return DeviceType.unknown;
  }

  String get label => switch (this) {
    DeviceType.unknown => 'Unknown',
    DeviceType.tamuV20A => 'Tamu v2.0A',
    DeviceType.valuV20 => 'Valu v2.0',
    DeviceType.dualAnalogSensor => 'DAS v0.1',
  };
}

enum DataType {
  none(0x00),
  undefined(0x01),
  sn(0x02),
  id(0x03),
  bool_(0x04),
  integer(0x05), // Index 32-bit signed (firmware DataType::Index)
  number(0x06),
  // A CONTAINER'S SHAPE IS IN ITS TYPE CODE (owner, 2026-12-06), so these two are family bases and
  // not what a live row carries: a vector is `0x0100 | n` and a matrix is
  // `0x0200 | (r-1) << 4 | (c-1)` (`vectorTypeCode`/`matrixTypeCode` are the one place that
  // arithmetic lives; `valueShapeOfType` is the one place it is taken apart). A bare base states no
  // shape, which is a named refusal, never a container of unknown size.
  vector(0x0100),
  matrix(0x0200),
  colour(0x09),
  text(0x0A), // variable-size character array (firmware DataType::Text)
  filename(0x0B),
  enum_(0x0C),
  uint32(0x0E), // Unsigned 32-bit (firmware DataType::Uint32)
  devType(0x0F), // alias to enum (firmware DataType::DevType)
  blockInfo(
    0x10,
  ), // register pointer type|inst|field|key (firmware DataType::BlockInfo)
  char(0x11), // one character, an element of a string (firmware DataType::Char)
  name(0x12), // 16-character reusable name (firmware DataType::Name)
  unknownKeyed(
    0x1000,
  ), // generic dictionary marker (firmware DataType::UnknownKeyed)
  geometry(0x1001), // dictionary marker (firmware DataType::Geometry = 0x1001)
  texture(0x1002); // dictionary marker (firmware DataType::Texture = 0x1002)

  final int value;
  const DataType(this.value);

  /// The [DataType] a wire type code belongs to.
  ///
  /// The match is EXACT first (the scalars and the dictionary markers), then by FAMILY: a live
  /// container carries its shape in the code (0x0104, 0x0212), so it resolves to `vector` /
  /// `matrix` as the family it is - and its shape is read with [valueShapeOfType], never inferred
  /// from the enum. Nothing here masks: a 0x1000 dictionary marker and a 0x0212 matrix are both
  /// distinct 16-bit codes, and a 10-bit mask would fold one into 0x000 and the other into 0x012.
  static DataType fromValue(int value) {
    if (value & 0xFF00 == DataType.vector.value) return DataType.vector;
    if (value & 0xFF00 == DataType.matrix.value) return DataType.matrix;
    for (final type in DataType.values) {
      if (type.value == value) return type;
    }
    return DataType.none;
  }

  /// Canonical, human-readable name (Docs/App/Backup.md: the storage format describes
  /// types "in words"). Used by the semantic backup format.
  String get word => switch (this) {
    DataType.none => 'None',
    DataType.undefined => 'Undefined',
    DataType.sn => 'Serial number',
    DataType.id => 'ID',
    DataType.bool_ => 'Bool',
    DataType.integer => 'Index',
    DataType.number => 'Number',
    DataType.vector => 'Vector',
    DataType.matrix => 'Matrix',
    DataType.colour => 'Colour',
    DataType.text => 'Text',
    DataType.filename => 'Filename',
    DataType.enum_ => 'Enum',
    DataType.uint32 => 'Uint32',
    DataType.devType => 'Device type',
    DataType.blockInfo => 'BlockInfo',
    DataType.char => 'Char',
    DataType.name => 'Name',
    DataType.unknownKeyed => 'Dictionary marker',
    DataType.geometry => 'Geometry dict',
    DataType.texture => 'Texture dict',
  };
}

/// Canonical, human-readable name of a data type.
String dataTypeWord(DataType type) => type.word;

/// Parses a [dataTypeWord] back to its data type (null when unknown).
DataType? dataTypeFromWord(String word) {
  for (final type in DataType.values) {
    if (type.word == word) return type;
  }
  // A setup may spell a variable-length string generically ("String") for both the 16-character
  // Name field and a text field. Every string-shaped type is interchangeable on the way in - the
  // live target's own type decides the encoding (see `resolveEntryBytes`) - so accept it as text
  // rather than refusing the entry as an incompatible value.
  if (word == 'String') return DataType.text;
  return null;
}

/// Whether [type] is a DICTIONARY MARKER type: a keyed dictionary's key 0 declares one of these and
/// "has no value of its own" (`Docs/Data Formats.md` "Dictionaries"; firmware `DataType::Geometry`,
/// `Texture` and `UnknownKeyed`).
///
/// A size-0 row of one of these is the ONE empty write the firmware accepts: it CREATES the row with
/// the declared type and Size 0 (`ValueMarkerCreatable` in `Core/Functions/MemoryTypes.h`), and that
/// marker is the only place the renderer learns what a field's part is (`Blocks/Vysi1Render.h`).
/// Every other empty write is still refused.
bool isDictionaryMarkerType(DataType type) =>
    type == DataType.geometry ||
    type == DataType.texture ||
    type == DataType.unknownKeyed;

// ---------------------------------------------------------------------------
// Shape in the type code (owner, 2026-12-06)
// ---------------------------------------------------------------------------
//
//  0x0000-0x00FF  the scalar and legacy types, unchanged
//  0x0100-0x01FF  vector: 0x0100 | n              n = element count, 1..255
//  0x0200-0x02FF  matrix: 0x0200 | (r-1) << 4 | (c-1)   rows and cols 1..16
//  0x1000-0x10FF  dictionaries: UnknownKeyed 0x1000, Geometry 0x1001, Texture 0x1002
//
// A matrix field is exactly its cells: `r * c * 4` bytes, with no height/width prefix (a 2x3 is
// 24 B, not 28). `Size` stays the byte length and is a CROSS-CHECK against the shape; a
// disagreement is refused by name, naming both, rather than trusted.

/// The wire type code of a vector of [elements] `Number` cells: `0x0100 | n`.
///
/// The ONE place the vector arithmetic lives. An element count outside 1..255 has no code (the
/// field is one byte of the type word), so it is refused here rather than masked into a smaller
/// vector: the language's own refusal names `vector<n>` before this is called, and this is the
/// backstop for a caller that bypassed it.
int vectorTypeCode(int elements) {
  if (elements < 1 || elements > 255) {
    throw ArgumentError.value(
      elements,
      'elements',
      'a vector type code states 1..255 elements',
    );
  }
  return DataType.vector.value | elements;
}

/// The wire type code of a matrix of [rows] x [cols]: `0x0200 | (r-1) << 4 | (c-1)`.
///
/// Rows and columns are each 1..16; `matrixTypeCode(16, 16)` is `0x02FF`. Out of range is refused
/// here rather than masked, for the same reason as [vectorTypeCode].
int matrixTypeCode(int rows, int cols) {
  if (rows < 1 || rows > 16) {
    throw ArgumentError.value(rows, 'rows', 'a matrix type code states 1..16 rows');
  }
  if (cols < 1 || cols > 16) {
    throw ArgumentError.value(cols, 'cols', 'a matrix type code states 1..16 columns');
  }
  return DataType.matrix.value | ((rows - 1) << 4) | (cols - 1);
}

/// Whether [type] is in the vector family (`0x0100-0x01FF`).
bool isVectorTypeCode(int type) => type & 0xFF00 == DataType.vector.value;

/// Whether [type] is in the matrix family (`0x0200-0x02FF`).
bool isMatrixTypeCode(int type) => type & 0xFF00 == DataType.matrix.value;

/// Whether [type] is one of the dictionary markers (`0x1000-0x1002`).
bool isDictionaryTypeCode(int type) =>
    type >= DataType.unknownKeyed.value && type <= DataType.texture.value;

/// A shaped value's dimensions, taken from its TYPE CODE.
class ValueShape {
  const ValueShape({
    required this.elements,
    required this.rows,
    required this.cols,
    required this.matrix,
  });

  /// Cells in the value: n for a vector, `rows * cols` for a matrix.
  final int elements;

  /// 1 for a vector, the row count for a matrix.
  final int rows;

  /// n for a vector, the column count for a matrix.
  final int cols;

  /// Whether the shape came from a matrix code - a 1x3 matrix is a matrix, never a vector.
  final bool matrix;

  /// The byte length the shape states: every cell is one Q16.16 `Number`.
  int get sizeBytes => elements * 4;

  /// The shape as a refusal/report names it: `vector 4`, `matrix 2x3`.
  String get label => matrix ? 'matrix ${rows}x$cols' : 'vector $elements';
}

/// What a type code states about its value's shape.
enum ValueTypeShape {
  /// Not a shaped type: no shape, and no shape to disagree with.
  scalar,

  /// `0x0100 | n`, n >= 1.
  vector,

  /// `0x0200 | (r-1) << 4 | (c-1)`.
  matrix,

  /// A shaped family code that names no shape: the bare vector base `0x0100`. (The bare matrix
  /// base `0x0200` is not one of these - it is a 1x1 matrix, and `Size 4` states it.)
  badShape,
}

/// What [type] states about its value's shape (see [ValueTypeShape]).
ValueTypeShape valueTypeShape(int type) {
  if (isVectorTypeCode(type)) {
    return (type & 0xFF) == 0 ? ValueTypeShape.badShape : ValueTypeShape.vector;
  }
  if (isMatrixTypeCode(type)) return ValueTypeShape.matrix;
  return ValueTypeShape.scalar;
}

/// The shape [type] states, or null when it states none ([ValueTypeShape.scalar] or
/// [ValueTypeShape.badShape]).
ValueShape? valueShapeOfType(int type) {
  switch (valueTypeShape(type)) {
    case ValueTypeShape.vector:
      final n = type & 0xFF;
      return ValueShape(elements: n, rows: 1, cols: n, matrix: false);
    case ValueTypeShape.matrix:
      final rows = ((type >> 4) & 0xF) + 1;
      final cols = (type & 0xF) + 1;
      return ValueShape(
        elements: rows * cols,
        rows: rows,
        cols: cols,
        matrix: true,
      );
    case ValueTypeShape.scalar:
    case ValueTypeShape.badShape:
      return null;
  }
}

/// How a refusal names a type code: `0x0212 (matrix 2x3)`, `0x0104 (vector 4)`, `0x0100`.
String valueTypeLabel(int type) {
  final shape = valueShapeOfType(type);
  final hex = '0x${type.toRadixString(16).toUpperCase().padLeft(4, '0')}';
  return shape == null ? hex : '$hex (${shape.label})';
}

/// Why a row's type and `Size` do not agree, or null when they do.
///
/// This is the cross-check the encoding makes possible: the shape is in the TYPE, and the `Size`
/// is the byte length that must agree with it. A disagreement is refused NAMING BOTH - the type
/// code with its shape, and the size the row declares - because a reader that took either one on
/// faith would read cells that are not there (or miss cells that are). A scalar row has no shape,
/// so it is always consistent; a size-0 row is a dictionary marker or an empty row, and is not a
/// shaped value.
String? valueShapeRefusal(int type, int size) {
  switch (valueTypeShape(type)) {
    case ValueTypeShape.scalar:
      return null;
    case ValueTypeShape.badShape:
      return 'type 0x${type.toRadixString(16).toUpperCase().padLeft(4, '0')} names no shape: '
          'a vector states its element count in the type code, `0x0100 | n` (`0x0104` is a '
          '4-element vector), and the bare base names none';
    case ValueTypeShape.vector:
    case ValueTypeShape.matrix:
      final shape = valueShapeOfType(type)!;
      // `Size` is one byte, so a shape over 63 cells (a 16x16 panel matrix is 1024 B) can never be
      // a FIELD. The code still decodes - `0x02FF` IS 16 rows by 16 columns - but no row can
      // declare it, which is why this is asked of a row and not of the code alone.
      if (shape.sizeBytes > 255) {
        return 'type ${valueTypeLabel(type)} is ${shape.sizeBytes} B, and the one-byte Size '
            'cannot state it: a shaped value is refused when its cells do not fit the size field';
      }
      if (size == shape.sizeBytes) return null;
      return 'type ${valueTypeLabel(type)} is ${shape.sizeBytes} B, and the row declares '
          'Size $size: the shape is in the type, and the Size must agree with it';
  }
}

/// The legacy (pre-2026-12-06) container codes: `0x07` vector, `0x08` matrix (with the 4-byte
/// height/width prefix), and the dictionaries at `0x100`-`0x102`.
const int legacyVectorValueType = 0x07;
const int legacyMatrixValueType = 0x08;
const int legacyGeometryValueType = 0x101;
const int legacyTextureValueType = 0x102;
const int legacyUnknownKeyedValueType = 0x100;

/// Whether [type] is a code an image written before the shape-in-the-type encoding used.
bool isLegacyValueType(int type) =>
    type == legacyVectorValueType ||
    type == legacyMatrixValueType ||
    type == legacyUnknownKeyedValueType ||
    type == legacyGeometryValueType ||
    type == legacyTextureValueType;

/// A row rewritten from a legacy code to the current one.
class MigratedValue {
  const MigratedValue(this.type, this.bytes);
  final int type;
  final List<int> bytes;
}

/// Rewrites a row read from an OLDER image into the shape-in-the-type encoding, or null when
/// [type] is not a legacy code.
///
/// The firmware card's decision is "rewrite once, no alias": the device has no `0x07`/`0x08` code
/// path at all, so the APP is what turns an old `.DT_`/`.DV_`, `.DI` record or v1 draft into the
/// new codes when it reads it - and the next save writes the new form. A legacy vector's shape is
/// its byte length (`n = size / 4`); a legacy matrix's shape is the `u16 rows, u16 cols` prefix its
/// value began with, which is dropped here, so 28 B becomes 24 B. A value that cannot be stated
/// throws [FormatException] naming the row rather than being guessed.
MigratedValue? migrateLegacyValue(int type, List<int> bytes) {
  switch (type) {
    case legacyVectorValueType:
      if (bytes.isEmpty || bytes.length % 4 != 0 || bytes.length > 255 * 4) {
        throw FormatException(
          'the row is a legacy vector (type 0x07) of ${bytes.length} byte(s), which is no whole '
          'number of 4-byte cells, so its element count is not statable',
        );
      }
      return MigratedValue(vectorTypeCode(bytes.length ~/ 4), bytes);
    case legacyMatrixValueType:
      if (bytes.length < 4) {
        throw FormatException(
          'the row is a legacy matrix (type 0x08) of ${bytes.length} byte(s), too short to carry '
          'its u16 rows / u16 columns prefix',
        );
      }
      final rows = bytes[0] | (bytes[1] << 8);
      final cols = bytes[2] | (bytes[3] << 8);
      if (rows < 1 || rows > 16 || cols < 1 || cols > 16) {
        throw FormatException(
          'the row is a legacy matrix (type 0x08) declaring $rows x $cols, and a matrix states '
          '1..16 rows and columns',
        );
      }
      if (bytes.length != 4 + rows * cols * 4) {
        throw FormatException(
          'the row is a legacy matrix (type 0x08) declaring $rows x $cols - '
          '${4 + rows * cols * 4} B with its prefix - and the row carries ${bytes.length} B',
        );
      }
      return MigratedValue(matrixTypeCode(rows, cols), bytes.sublist(4));
    case legacyUnknownKeyedValueType:
      return MigratedValue(DataType.unknownKeyed.value, bytes);
    case legacyGeometryValueType:
      return MigratedValue(DataType.geometry.value, bytes);
    case legacyTextureValueType:
      return MigratedValue(DataType.texture.value, bytes);
    default:
      return null;
  }
}

/// The System block is type 0 instance 0 in the Register service; it shares the numeric
/// value with the dynamic "None" tombstone, so it is not a [BlockType] member (that would
/// duplicate the enum value). Use this constant for system-block comparisons.
const int systemBlockTypeValue = 0x00;

/// Block type label for a raw type value: the canonical SEMANTIC word a backup archive stores
/// and the decoder matches, with the System block and the banked dynamic types resolved
/// explicitly ([BlockType.fromValue] maps 0 to the "None" tombstone and does not know the
/// 0x3F0-0x3F3 banks). For a human-readable name use [blockTypeDisplayName].
String blockTypeLabel(int type) {
  if (type == systemBlockTypeValue) return 'System';
  if (isDynamicType(type)) return 'Dynamic';
  if (isScriptType(type)) return 'Script';
  return BlockType.fromValue(type).label;
}

/// A compact human-readable BlockInfo label: `Type[inst].f<field>.k<key>`.
String blockInfoLabel(int bi) =>
    '${blockTypeLabel(blockInfoType(bi))}[${blockInfoInstance(bi)}]'
    '.f${blockInfoField(bi)}.k${blockInfoKey(bi)}';

/// Whether a Register block slot should be hidden as a dynamic tombstone. Dynamic tombstone
/// slots carry no block (their meta type is the "None" tombstone value), but the System block
/// reports meta type 0x00 too - the same numeric value - so the slot type must be checked as
/// well. `type` is the slot's block type (System = 0x00, dynamic = the 0x3F0-0x3F3 banks).
bool isHiddenRegisterSlot(int type, ValueInfo meta) =>
    type != systemBlockTypeValue && meta.type == BlockType.none.value;

enum BlockType {
  none(0x00), // tombstone: no block here; stable until save compacts
  undefined(0x01), // valid block, type not yet specified
  ledButton(0x03),
  pwm(0x04),
  accGyr(0x05),
  vysiDisplay(0x06),
  deleted(0x07),
  resistiveMeasure(0x08),
  button(0x09),
  led(0x0A),

  /// `BLE Settings` (firmware `Blocks/BleSettings.h`). Only the type is named here: the field
  /// metadata belongs to the BLE Settings app card, so a device carrying the block renders its
  /// fields unnamed until that entry lands.
  bleSettings(0x0B),

  /// `WiFi Settings` (core/wifi_settings.dart). A compile-in firmware option, off by
  /// default, so a device usually reports no block of this type at all.
  wifiSettings(0x0C),
  script(0x3FE), // app marker for the Scripts service (wire range 0x3F4-0x3F7)
  dynamic(0x3FF); // app marker for the Dynamic service (wire range 0x3F0-0x3F3)

  final int value;
  const BlockType(this.value);

  static BlockType fromValue(int value) {
    for (final type in BlockType.values) {
      if (type.value == value) return type;
    }
    return BlockType.undefined;
  }

  String get label => switch (this) {
    BlockType.none => 'None',
    BlockType.undefined => 'Undefined',
    BlockType.ledButton => 'LED/Button',
    BlockType.pwm => 'PWM',
    BlockType.accGyr => 'Acc/Gyr',
    BlockType.vysiDisplay => 'LED Display',
    BlockType.deleted => 'Deleted',
    BlockType.resistiveMeasure => 'Resistive Measure',
    BlockType.button => 'Button',
    BlockType.led => 'LED',
    BlockType.bleSettings => 'BLE Settings',
    BlockType.wifiSettings => 'WiFi Settings',
    BlockType.script => 'Script',
    BlockType.dynamic => 'Dynamic',
  };
}

// ---------------------------------------------------------------------------
// Banked dynamic memory (Docs/Services/Register.md "Block types")
// ---------------------------------------------------------------------------

/// The dynamic memory is four banked block types (0x3F0-0x3F3) of 64 instances each, addressed
/// by one **global** index `0..255`: `bank = index >> 6`, `instance = index & 63`. The storage
/// files carry that global index in hex (`.DT_XX` / `.DV_XX`).
const int dynamicTypeBase = 0x3F0;
const int dynamicTypeCount = 4;

bool isDynamicType(int type) =>
    type >= dynamicTypeBase && type < dynamicTypeBase + dynamicTypeCount;

/// The banked block type that owns global index `global`.
int dynamicTypeForIndex(int global) => dynamicTypeBase + (global >> 6);

/// The BlockInstance (0..63) of global index `global`.
int dynamicInstanceForIndex(int global) => global & 0x3F;

// ---------------------------------------------------------------------------
// Banked script memory (Docs/Services/Register.md "Block types")
// ---------------------------------------------------------------------------

/// Loaded scripts are four banked block types (0x3F4-0x3F7) of 64 instances each, addressed by
/// one **global** index `0..255` (the Script service owns the file↔slot mapping).
const int scriptTypeBase = 0x3F4;
const int scriptTypeCount = 4;

bool isScriptType(int type) =>
    type >= scriptTypeBase && type < scriptTypeBase + scriptTypeCount;

/// The banked block type that owns global script index `global`.
int scriptTypeForIndex(int global) => scriptTypeBase + (global >> 6);

/// The BlockInstance (0..63) of global script index `global`.
int scriptInstanceForIndex(int global) => global & 0x3F;

/// The global index a banked block is addressed by, from its wire address (`type`, `instance`) -
/// the inverse of the bank helpers above. A block outside both banked ranges is not banked and
/// keeps its instance.
int globalIndexFor(int type, int instance) {
  if (isDynamicType(type)) {
    return ((type - dynamicTypeBase) << 6) | (instance & 0x3F);
  }
  if (isScriptType(type)) {
    return ((type - scriptTypeBase) << 6) | (instance & 0x3F);
  }
  return instance;
}

/// True for the block types that live in the firmware's `static_block_registry[]` - the device's
/// static memory, persisted 1:1 in `.SV` (Docs/Services/Register.md "System + Static memory
/// blocks"). The types are stacked in ascending block-type order with their instances contiguous,
/// which is the order this registry must keep.
///
/// The virtual System block (type 0) and the Script (0x3F4-0x3F7) / Dynamic (0x3F0-0x3F3)
/// memories are not static blocks. `RegisterClient.readBlocks()` appends those two *after* the
/// statics, so an unfiltered list happens to match the static layout order - but only by that
/// ordering. Filter with this helper wherever the static registry is built so the mapping cannot
/// silently drift.
bool isStaticRegistryType(int type) =>
    type != systemBlockTypeValue && !isScriptType(type) && !isDynamicType(type);

/// The static-registry `(type, inst)` list a `.SV` layout is computed from: every non-System
/// block, in enumeration order.
List<({int type, int inst})> staticRegistryOf(
  List<({int type, int inst, ValueInfo meta, String name})?>? blocks,
) => [
  for (final b in blocks ?? const [])
    if (b != null && isStaticRegistryType(b.type)) (type: b.type, inst: b.inst),
];

/// A static block type's persistent fields, in field order, as read from the device
/// (Register CID 1 field list + CID 2 per-field ValueInfo). `type` is the wire DataType
/// value. The `.SV` decoder recomputes each field's offset from these sizes + the 32-bit
/// alignment rule, so the app no longer mirrors the firmware's compile-time layout.
typedef StaticFieldLayout = Map<int, List<({int field, int size, int type})>>;

/// The ValueInfo flag bits (Docs/Services/Register.md "ValueInfo Flags", in that table's order).
/// Every flag is **passive**: a read reports them verbatim and a write carries the same
/// specification back.
class ValueFlags {
  static const readOnly = 0x01;
  static const persistent = 0x02;
  static const trigger = 0x04;

  static List<String> describe(int flags) {
    final names = <String>[];
    if (flags & readOnly != 0) names.add('RO');
    if (flags & persistent != 0) names.add('P');
    if (flags & trigger != 0) names.add('TR');
    return names;
  }

  /// The ` · RO · P · TR` suffix a one-line label carries, or an empty string.
  ///
  /// Built from [describe], so a surface that has one line for the flags can never show a
  /// reduced set: `TR` is the flag that explains why a write sometimes behaves differently
  /// (it fires the field's trigger), so nothing that can show it may hide it. The two call
  /// sites are both in `register_page_tiles.dart`'s `_fieldTile`: the plain dynamic field's
  /// subtitle and a dictionary's keyed row's subtitle. Every other surface prints [describe]
  /// itself, as chips (`_blockCard`) or as a value column (`file_viewers.dart`).
  static String suffix(int flags) {
    final names = describe(flags);
    return names.isEmpty ? '' : ' · ${names.join(' · ')}';
  }
}

/// Capability bitfield (matches firmware Enums.h).
class Capability {
  static const core = 1 << 0;
  static const router = 1 << 1;
  static const dynamicMemory = 1 << 3;
  static const scripts = 1 << 4;
  // Bit 5 is obsolete: it named a storage-files capability, but every device has
  // storage files, so the bit carries no meaning.
  static const appInterface = 1 << 6;
  static const subscriptionRequest = 1 << 7;
  static const node = 1 << 8;
  static const subscriptionProvide = 1 << 9;

  /// The device carries the storage RANGE form (Docs/Services/Storage.md "File Ranges and
  /// Streams"): a read names `Name, Offset, Length` in one packet and the reply carries no name.
  /// A device that does not state this bit must be read from offset 0 with the older whole-file
  /// request - the app must never send the range form to it.
  static const storageRange = 1 << 10;

  /// The device carries the render service (Docs/Services/Render.md, firmware
  /// `Core/Services/Render.h`): the nine operations that list, read, write, push, pull, create,
  /// delete, save and load a display's render buffers. A device whose word lacks this bit has no
  /// stack to inspect or edit, and the app says so once instead of showing an empty list
  /// (`render_client.dart` `renderServiceAbsenceText`).
  ///
  /// Appended after the last bit, like [storageRange], so no existing bit moves. **The firmware
  /// does not set it yet** (`firmware/src/Core/Types/Enums.h` stops at `StorageRange` and
  /// `Tamu_v2.0A` advertises no render bit), and no doc assigns it: recorded in `Issues.md`, with
  /// the parent owning both edits.
  static const render = 1 << 11;

  static List<String> describe(int caps) {
    final names = <String>[];
    if (caps & core != 0) names.add('Core');
    if (caps & router != 0) names.add('Router');
    if (caps & dynamicMemory != 0) names.add('DynMem');
    if (caps & scripts != 0) names.add('Scripts');
    if (caps & appInterface != 0) names.add('App');
    if (caps & subscriptionRequest != 0) names.add('SubReq');
    if (caps & subscriptionProvide != 0) names.add('SubProv');
    if (caps & node != 0) names.add('Node');
    if (caps & storageRange != 0) names.add('Range');
    if (caps & render != 0) names.add('Render');
    return names;
  }
}

// ---------------------------------------------------------------------------
// Common structs
// ---------------------------------------------------------------------------

/// The descriptor (Docs/Services/Register.md "Map entry"): `Type(16) | Size(8) | Flags(8)`.
/// One type, on the wire and internally. The key is not part of it - it travels in the
/// request's/reply's BlockInfo, or in a table entry's Field&Key.
class ValueInfo {
  final int type; // the full 16-bit DataType code - the shape is IN it (0x0212 is a 2x3 matrix)
  final int size; // value length in bytes
  final int flags; // ValueFlags bits
  final int key; // carried separately, not on the wire

  const ValueInfo({
    required this.type,
    this.size = 0,
    this.flags = 0,
    this.key = 0,
  });

  DataType get dataType => DataType.fromValue(type);
  BlockType get blockType => BlockType.fromValue(type);

  /// The shape this row's TYPE states (`0x0104` -> a vector of 4, `0x0212` -> a 2x3 matrix), or
  /// null when the type states none (a scalar, or the bare vector base `0x0100`; `0x0200` is a
  /// 1x1 matrix and does state a shape).
  ValueShape? get shape => valueShapeOfType(type);

  /// Why this row's type and [size] disagree, or null when they agree ([valueShapeRefusal]).
  String? get shapeRefusal => valueShapeRefusal(type, size);

  /// The type code with its shape, as a refusal names it: `0x0212 (matrix 2x3)`.
  String get typeLabel => valueTypeLabel(type);

  /// The same type, flags and key, declaring [size] bytes.
  ///
  /// A write declares the value it actually sends, never the field's declared Size: a shorter value
  /// (a trimmed String) under the field's own Size makes the device copy stale payload bytes, and
  /// the firmware pads the value itself.
  ValueInfo withSize(int size) =>
      ValueInfo(type: type, flags: flags, size: size, key: key);

  bool get readOnly => flags & ValueFlags.readOnly != 0;
  bool get persistent => flags & ValueFlags.persistent != 0;

  Uint8List toBytes() => Uint8List(4)
    ..[0] = type & 0xFF
    ..[1] = (type >> 8) & 0xFF
    ..[2] = size
    ..[3] = flags;

  static ValueInfo fromBytes(List<int> bytes, [int offset = 0, int key = 0]) =>
      ValueInfo(
        type: bytes[offset] | (bytes[offset + 1] << 8),
        size: bytes[offset + 2],
        flags: bytes[offset + 3],
        key: key,
      );
}

// ---------------------------------------------------------------------------
// Subscriptions (Docs/Services/Subscriptions.md)
// ---------------------------------------------------------------------------

enum TriggerType {
  none(0),
  periodic(1),
  onChangePeriodic(2),
  onChangeConfirm(3),
  edgeRising(4),
  edgeFalling(5),
  edgeAny(6),
  deltaPeriodic(7);

  final int value;
  const TriggerType(this.value);

  static TriggerType fromValue(int value) {
    for (final t in TriggerType.values) {
      if (t.value == value) return t;
    }
    return TriggerType.none;
  }

  String get label => switch (this) {
    TriggerType.none => 'None',
    TriggerType.periodic => 'Periodic',
    TriggerType.onChangePeriodic => 'On change + period',
    TriggerType.onChangeConfirm => 'On change + confirm',
    TriggerType.edgeRising => 'Edge rising',
    TriggerType.edgeFalling => 'Edge falling',
    TriggerType.edgeAny => 'Edge (any)',
    TriggerType.deltaPeriodic => 'Delta + period',
  };

  /// Edge triggers compare boolean values; the others compare hashes/values.
  bool get isEdge =>
      this == TriggerType.edgeRising ||
      this == TriggerType.edgeFalling ||
      this == TriggerType.edgeAny;

  static TriggerType? fromWord(String word) {
    for (final t in TriggerType.values) {
      if (t.label == word || t.name == word) return t;
    }
    return null;
  }
}

/// Docs/Services/Subscriptions.md "Subscription table": the shared 16-byte describing record
/// (sourceReg u32, trigger u8, minTime u24, period u32, deadzone i32).
class SubscriptionTable {
  final int sourceReg; // BlockInfo at the provider's register
  final TriggerType trigger;
  final int minTimeMs; // uint24 on the wire
  final int periodMs;
  final double deadzone;

  const SubscriptionTable({
    required this.sourceReg,
    required this.trigger,
    required this.minTimeMs,
    required this.periodMs,
    required this.deadzone,
  });

  static SubscriptionTable fromBytes(List<int> bytes, int offset) {
    final sourceReg = uint32FromBytes(bytes, offset);
    offset += 4;
    final trigger = TriggerType.fromValue(bytes[offset++]);
    final minTimeMs =
        bytes[offset] | (bytes[offset + 1] << 8) | (bytes[offset + 2] << 16);
    offset += 3;
    final periodMs = uint32FromBytes(bytes, offset);
    offset += 4;
    final deadzone = numberFromBytes(bytes, offset);
    return SubscriptionTable(
      sourceReg: sourceReg,
      trigger: trigger,
      minTimeMs: minTimeMs,
      periodMs: periodMs,
      deadzone: deadzone,
    );
  }

  List<int> toBytes() {
    final buf = <int>[];
    buf.addAll(uint32ToBytes(sourceReg));
    buf.add(trigger.value);
    buf.addAll([
      minTimeMs & 0xFF,
      (minTimeMs >> 8) & 0xFF,
      (minTimeMs >> 16) & 0xFF,
    ]);
    buf.addAll(uint32ToBytes(periodMs));
    buf.addAll(numberToBytes(deadzone));
    return buf;
  }
}

/// Provider-side subscription entry (Docs "Provider table entry", 32 B wire).
class ProviderSubscription {
  final int index;
  final int requesterAddr;
  final int trid;
  final SubscriptionTable table;
  final int lastSentMs;
  final int hash;
  final int timeout;

  const ProviderSubscription({
    required this.index,
    required this.requesterAddr,
    required this.trid,
    required this.table,
    required this.lastSentMs,
    required this.hash,
    required this.timeout,
  });

  int get sourceReg => table.sourceReg;
  TriggerType get trigger => table.trigger;
  int get periodMs => table.periodMs;
  int get minTimeMs => table.minTimeMs;
  double get deadzone => table.deadzone;

  static ProviderSubscription fromBytes(int index, List<int> bytes) {
    int offset = 0;
    final requesterAddr = u16FromBytes(bytes, offset);
    offset += 2;
    final trid = u16FromBytes(bytes, offset);
    offset += 2;
    final table = SubscriptionTable.fromBytes(bytes, offset);
    offset += 16;
    final lastSentMs = uint32FromBytes(bytes, offset);
    offset += 4;
    final hash = uint32FromBytes(bytes, offset);
    offset += 4;
    final timeout = uint32FromBytes(bytes, offset);
    return ProviderSubscription(
      index: index,
      requesterAddr: requesterAddr,
      trid: trid,
      table: table,
      lastSentMs: lastSentMs,
      hash: hash,
      timeout: timeout,
    );
  }

  /// Wire layout for the provider-change request: the subscription table alone (16 B). The
  /// device takes the TRID from the packet header and the requester's address from the packet's
  /// source, so neither is in the payload. A trigger of None cancels the entry.
  ///
  /// There is no full-entry encoder (the 32 B form ProviderSet 0x21 carries): the app does not
  /// send that command - see [SubscriptionClient]'s note beside `_cidSetProvider`.
  List<int> toChangePayload() => table.toBytes();
}

/// Requester-side subscription entry (Docs "Requester table entry", 32 B wire: providerAddr,
/// TRID, the subscription table, target register, timeout, hash/hashlike).
///
/// The Set command's payload is only the first 28 B ([toCreatePayload]): the device accepts any
/// payload of 28 B or more and zeroes the hash on Set, so the hash is read off a Get reply and
/// never carried in a Set.
class RequesterSubscription {
  final int index;
  final int providerAddr;
  final int trid;
  final SubscriptionTable table;
  final int targetReg; // BlockInfo (local write)
  final int timeout;

  /// The row's Hash/Hashlike (wire offset 28), bookkeeping the device keeps and the app only
  /// reads: for an edge trigger it is the last counter the row saw, for a value trigger the last
  /// value it applied. Always 0 on an entry the app builds for a Set, because the device zeroes it.
  final int hash;

  const RequesterSubscription._({
    required this.index,
    required this.providerAddr,
    required this.trid,
    required this.table,
    required this.targetReg,
    required this.timeout,
    this.hash = 0,
  });

  /// Convenience constructor from the flat fields (the UI/tests build entries this way).
  RequesterSubscription({
    required this.index,
    required this.providerAddr,
    required this.trid,
    required int sourceReg,
    required this.targetReg,
    required TriggerType trigger,
    required int periodMs,
    required int minTimeMs,
    double deadzone = 0,
    this.timeout = 0,
    this.hash = 0,
  }) : table = SubscriptionTable(
         sourceReg: sourceReg,
         trigger: trigger,
         minTimeMs: minTimeMs,
         periodMs: periodMs,
         deadzone: deadzone,
       );

  /// A cancel marker: trigger None tells the device to delete the entry with `trid`.
  factory RequesterSubscription.cancel(int trid) => RequesterSubscription._(
    index: 0,
    providerAddr: 0,
    trid: trid,
    table: const SubscriptionTable(
      sourceReg: 0,
      trigger: TriggerType.none,
      minTimeMs: 0,
      periodMs: 0,
      deadzone: 0,
    ),
    targetReg: 0,
    timeout: 0,
  );

  int get sourceReg => table.sourceReg;
  TriggerType get trigger => table.trigger;
  int get periodMs => table.periodMs;
  int get minTimeMs => table.minTimeMs;
  double get deadzone => table.deadzone;

  static RequesterSubscription fromBytes(int index, List<int> bytes) {
    int offset = 0;
    final providerAddr = u16FromBytes(bytes, offset);
    offset += 2;
    final trid = u16FromBytes(bytes, offset);
    offset += 2;
    final table = SubscriptionTable.fromBytes(bytes, offset);
    offset += 16;
    final targetReg = uint32FromBytes(bytes, offset);
    offset += 4;
    final timeout = uint32FromBytes(bytes, offset);
    offset += 4;
    // The hash fills the entry's last 4 bytes and exists only on the wire's Get form. A Set payload
    // is the 28 B prefix, so an entry decoded from one carries no hash rather than reading past its
    // end.
    var hash = 0;
    if (offset + 4 <= bytes.length) hash = uint32FromBytes(bytes, offset);
    return RequesterSubscription._(
      index: index,
      providerAddr: providerAddr,
      trid: trid,
      table: table,
      targetReg: targetReg,
      timeout: timeout,
      hash: hash,
    );
  }

  /// BlockInfo components of the target (local) register.
  int get blockType => (targetReg >> 22) & 0x3FF;
  int get blockInst => (targetReg >> 16) & 0x3F;
  int get blockField => (targetReg >> 8) & 0xFF;
  int get blockKey => targetReg & 0xFF;

  /// BlockInfo components of the source (provider) register.
  int get blockTypeS => (sourceReg >> 22) & 0x3FF;
  int get blockInstS => (sourceReg >> 16) & 0x3F;
  int get blockFieldS => (sourceReg >> 8) & 0xFF;
  int get blockKeyS => sourceReg & 0xFF;

  /// Wire layout for the 0x11 set request (providerAddr, trid, subscription table, targetReg,
  /// timeout - 28 B). The TRID is also echoed in the packet header. The entry's hash is NOT part
  /// of it: the device accepts any payload of 28 B or more and zeroes the hash on Set.
  List<int> toCreatePayload() {
    final buf = <int>[];
    buf.addAll([providerAddr & 0xFF, (providerAddr >> 8) & 0xFF]);
    buf.addAll([trid & 0xFF, (trid >> 8) & 0xFF]);
    buf.addAll(table.toBytes());
    buf.addAll(uint32ToBytes(targetReg));
    buf.addAll(uint32ToBytes(timeout));
    return buf;
  }

  /// The full 32-byte entry the device streams for *Get requester subscriptions* (CID 0x10):
  /// [toCreatePayload] plus the row's Hash/Hashlike. The mirror of
  /// [ProviderSubscription.toBytes], and the only form that round-trips [hash].
  List<int> toWireBytes() => [...toCreatePayload(), ...uint32ToBytes(hash)];
}
