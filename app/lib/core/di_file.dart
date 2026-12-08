/// The `.DI` device-input-UI file: one record per control over a DYNAMIC block value.
///
/// The firmware never reads this file. It is the app's own description of the controls a device's
/// dynamic blocks should show, and the app is the only reader and writer. A control written from
/// one of these records goes straight to the block value's register address (Register CID 3) -
/// there is no script input row and no intermediate copy.
///
/// ## File
///
/// One file for the whole device, named `.DI` padded with SPACES to the 8-character wire name
/// ([diFileName]). The file is OPTIONAL: a device without one shows no controls and nothing is
/// wrong.
///
/// ## Record layout (all fields little-endian)
///
/// ```
/// offset size field
/// 0      2    BlockIndex.block   block word: type (10 bits) << 6 | instance (6 bits)
/// 2      1    BlockIndex.field   the value's field index inside that block
/// 3      1    BlockIndex.key     the value's key inside that field
/// 4      2    ValueInfo.Type     DataType of the value this control presents   \
/// 6      1    ValueInfo.Size     its length in bytes                            | for checking
/// 7      1    ValueInfo.Flags    its ValueFlags bits                           /
/// 8      2    Length             the WHOLE record including this 10-byte header so far
/// 10     2    Type               the UI kind (ScriptUiType)
/// 12     ...  remainder          whatever that kind defines, in the kind's own order
/// ```
///
/// `BlockIndex` is the same address a script's Binding Record carries (`Script.md` "Binding
/// Record"): type 10 bits, instance 6, then field 8 and key 8. Only a dynamic block can be named:
/// its wire types are 0x3F0-0x3F3, 64 instances each, so the word `type << 6 | instance` is the
/// block's dynamic global index ([diRecordBlockIndex]).
///
/// The order and widths are the record the owner settled on (`BlockIndex 4B, ValueInfo 4B, Length
/// 2B, Type 2B, remainder`). Everything after `Type` is the kind's own payload:
///
/// | kind     | remainder                                                       |
/// |----------|-----------------------------------------------------------------|
/// | auto     | none                                                            |
/// | number   | min i32, max i32, step i32 (16.16 signed fixed point)           |
/// | slider   | min i32, max i32, step i32 (16.16 signed fixed point)           |
/// | toggle   | none                                                            |
/// | button   | none                                                            |
/// | dropdown | count u8, then per option: length u8 + that many UTF-8 bytes    |
/// | swatch   | none                                                            |
///
/// A record is self-delimiting: a reader skips `Length` bytes, so a newer writer may append
/// fields to a record (a longer number payload, a longer dropdown tail) without breaking this
/// reader. A `Length` below [diRecordHeaderSize] or past the end of the file makes the rest of the
/// file unreadable, and that is reported rather than guessed at.
///
/// ## Checking, not guessing
///
/// Every record is checked against the live device before a control is drawn ([planDi]):
///
///  * a `BlockIndex` whose type is not one of the four dynamic bank types is refused by name;
///  * a dynamic index the device does not carry is refused;
///  * a value missing from the block is refused;
///  * a ValueInfo whose type or size disagrees with the live value is refused - a stale file must
///    not draw a slider over a value that has since become a colour;
///  * a `Type` that is not legal for the live value's type is refused.
///
/// Every refusal names the block (and the block's name, when the device reports one), what the file
/// expected and what the device has. A refused record is never drawn.
library;

import 'dart:convert' show utf8;

import 'dynamic_names.dart';
import 'script_file.dart' show ScriptUiType, uiStylesForType;
import 'types.dart';

/// The one wire file name: `.DI` padded with SPACES to the 8-character name.
///
/// The Storage service sends exactly these eight bytes ([StorageClient.padName] pads with NULs, so
/// the name is spelled out in full here and passes through unchanged).
const String diFileName = '.DI     ';

/// The record header: `BlockIndex` (4), `ValueInfo` (4), `Length` (2), `Type` (2).
const int diRecordHeaderSize = 12;

/// The number/slider payload: min, max and step, each 16.16 signed.
const int diLimitsSize = 12;

// ---------------------------------------------------------------------------
// The BlockIndex word
// ---------------------------------------------------------------------------

/// The `BlockIndex` block word: type 10 bits, instance 6 (`type << 6 | instance`).
int diBlockWord(int type, int instance) =>
    ((type & 0x3FF) << 6) | (instance & 0x3F);

/// The block type in a `BlockIndex` block word.
int diBlockWordType(int word) => (word >> 6) & 0x3FF;

/// The instance in a `BlockIndex` block word.
int diBlockWordInstance(int word) => word & 0x3F;

/// The dynamic global index a `BlockIndex` names, or null when its type is not a dynamic bank.
///
/// `0x3F0` instance 0 is index 0, `0x3F0` instance 63 is 63, `0x3F1` instance 0 is 64, and so on
/// ([globalIndexFor], `types.dart`), which is exactly the word's own value for a dynamic type.
int? diRecordBlockIndex(int blockWord) {
  final type = diBlockWordType(blockWord);
  if (!isDynamicType(type)) return null;
  return globalIndexFor(type, diBlockWordInstance(blockWord));
}

/// A block type's label for a refusal, including the two app-only markers.
String diBlockTypeName(int type) {
  if (type == systemBlockTypeValue) return 'System';
  if (isScriptType(type)) return 'Script';
  if (isDynamicType(type)) return 'Dynamic';
  if (type == BlockType.script.value || type == BlockType.dynamic.value) {
    return 'an app-only marker';
  }
  if (type == BlockType.none.value) return 'None';
  return BlockType.fromValue(type).label;
}

/// The value address a record presents, packed for map keys: `block << 16 | field << 8 | key`.
int diValueKey(int block, int field, int key) =>
    ((block & 0xFF) << 16) | ((field & 0xFF) << 8) | (key & 0xFF);

/// A numeric value read from its wire bytes, in the representation of [type].
///
/// `Number` is 16.16 signed fixed point, `Index`/`Uint32` are whole numbers. The two halves - this
/// and [diEncodeNumber] - are one rule, so a value read by a slider and written back is the same
/// value.
double diDecodeNumber(DataType type, List<int> bytes) {
  if (bytes.isEmpty) return 0;
  if (type == DataType.integer && bytes.length >= 4) return int32FromBytes(bytes).toDouble();
  if (type == DataType.uint32 && bytes.length >= 4) {
    return uint32FromBytes(bytes).toDouble();
  }
  return bytes.length >= 4 ? numberFromBytes(bytes) : bytes.first.toDouble();
}

/// A numeric value as the wire bytes of [type] (4 bytes for every numeric type).
List<int> diEncodeNumber(DataType type, double value) {
  if (type == DataType.integer) return intToBytes(value.round(), 4);
  if (type == DataType.uint32) return uint32ToBytes(value.round());
  return numberToBytes(value);
}

/// A colour's ARGB word from its 4 wire bytes: the cell stores R, G, B, A in its bytes 0..3.
int diColourValue(List<int> bytes) {
  final b = bytes.length >= 4 ? bytes : [0, 0, 0, 255];
  return ((b[3] & 0xFF) << 24) |
      ((b[0] & 0xFF) << 16) |
      ((b[1] & 0xFF) << 8) |
      (b[2] & 0xFF);
}

/// A colour's wire bytes from its ARGB word - the inverse of [diColourValue].
List<int> diColourBytes(int argb) => [
  (argb >> 16) & 0xFF,
  (argb >> 8) & 0xFF,
  argb & 0xFF,
  (argb >> 24) & 0xFF,
];

/// One line naming a control: `Left Eye.f1.k4 - Swatch - Colour, 4 bytes`.
///
/// The page shows it as the control's subtitle, and it is the row an evidence run quotes as "the
/// control list this setup produced".
String diControlSummary(DiControl control) =>
    '${control.label} - ${control.record.kindLabel} - '
    '${control.dataType.word}, ${diByteCount(control.live.meta.size)}';

/// `1 byte` / `4 bytes`, so a refusal reads as a sentence.
String diByteCount(int size) => '$size byte${size == 1 ? '' : 's'}';

/// `0x3F0` - a type or a block word, in a refusal or a worked record.
String diHex(int value) =>
    '0x${value.toRadixString(16).toUpperCase().padLeft(2, '0')}';

/// One control's record, decoded.
class DiRecord {
  /// The `BlockIndex` block word: type 10 bits, instance 6.
  final int blockWord;

  /// The value's field index inside the block.
  final int field;

  /// The value's key inside that field.
  final int key;

  /// The input kind: one of `ScriptUiType`.
  final int uiType;

  /// The ValueInfo the file declares for the value this control presents. Its type and size are
  /// what the live value is checked against; flags are carried but not compared.
  final ValueInfo valueInfo;

  /// `number`/`slider` limits, in the value's own unit (16.16 fixed point on the wire).
  final double min;

  final double max;
  final double step;

  /// `dropdown` choices, in display order. The stored value stays the plain index.
  final List<String> options;

  /// Byte offset of the record in the file, for a report that has to point at it.
  final int offset;

  const DiRecord({
    required this.blockWord,
    required this.field,
    required this.key,
    required this.uiType,
    required this.valueInfo,
    this.min = 0,
    this.max = 0,
    this.step = 0,
    this.options = const <String>[],
    this.offset = 0,
  });

  /// The block type the `BlockIndex` names.
  int get blockType => diBlockWordType(blockWord);

  /// The block instance (0..63) the `BlockIndex` names.
  int get instance => diBlockWordInstance(blockWord);

  /// True only for one of the four dynamic bank types (0x3F0-0x3F3).
  bool get isDynamic => isDynamicType(blockType);

  /// The dynamic global index this record addresses, or null when its type is not dynamic.
  int? get blockIndex => diRecordBlockIndex(blockWord);

  /// The `BlockInfo` word the address makes: type 10, instance 6, field 8, key 8.
  ///
  /// This is the word a script's Binding Record and its alias records carry, so a `.DI` control
  /// and a script binding are compared by this one value.
  int get blockInfo => (blockWord << 16) | ((field & 0xFF) << 8) | (key & 0xFF);

  /// The block name when the device reports one, else `<type> <instance>`.
  String blockLabel(String name) =>
      name.isEmpty ? '${diBlockTypeName(blockType)} $instance' : name;

  /// `Left Eye.f1.k4` - the value address, with the device's own block name when there is one.
  String addressLabel(String name) => '${blockLabel(name)}.f$field.k$key';

  String get kindLabel => ScriptUiType.label(uiType);

  /// The kind carries min/max/step.
  bool get hasLimits =>
      uiType == ScriptUiType.number || uiType == ScriptUiType.slider;
}

/// A problem in the file itself, at a byte offset - as opposed to a record the device refused.
class DiIssue {
  final int offset;
  final String text;

  const DiIssue(this.offset, this.text);
}

/// A decoded `.DI` file: the records that parsed, and the problems that stopped a later record.
class DiFile {
  final List<DiRecord> records;
  final List<DiIssue> issues;

  const DiFile(this.records, this.issues);

  /// A file with nothing in it: the same answer as no file at all.
  static const empty = DiFile(<DiRecord>[], <DiIssue>[]);

  bool get isEmpty => records.isEmpty && issues.isEmpty;

  /// Decodes [bytes]. A truncated header, a record length that cannot be followed, an unknown
  /// `uiType` and a kind payload that runs past its record are reported in [issues]; the records
  /// around them are still returned, because a record is self-delimiting.
  ///
  /// A record whose `BlockIndex` names a non-dynamic block still decodes: the file is a list of
  /// controls, and refusing that record is [planDi]'s job (with the type's name in the sentence),
  /// not the codec's.
  static DiFile decode(List<int> bytes) {
    final records = <DiRecord>[];
    final issues = <DiIssue>[];
    if (bytes.isEmpty) return DiFile.empty;

    var offset = 0;
    while (offset < bytes.length) {
      final remaining = bytes.length - offset;
      if (remaining < 4) {
        issues.add(
          DiIssue(
            offset,
            'the file ends inside a BlockIndex: $remaining byte(s) left at '
            'byte $offset, where a block word, a field and a key (4 bytes) belong',
          ),
        );
        break;
      }
      final blockWord = u16FromBytes(bytes, offset);
      final field = bytes[offset + 2];
      final key = bytes[offset + 3];
      if (remaining < diRecordHeaderSize) {
        issues.add(
          DiIssue(
            offset,
            'the file ends inside a record header: $remaining byte(s) left at '
            'byte $offset, where BlockIndex, ValueInfo, Length and Type '
            '($diRecordHeaderSize bytes) belong',
          ),
        );
        break;
      }
      final valueInfo = ValueInfo.fromBytes(bytes, offset + 4, key);
      final recordLength = u16FromBytes(bytes, offset + 8);
      if (recordLength < diRecordHeaderSize) {
        issues.add(
          DiIssue(
            offset,
            'the record at byte $offset declares $recordLength byte(s), but every '
            'record is at least $diRecordHeaderSize; the rest of the file could '
            'not be followed',
          ),
        );
        break;
      }
      if (offset + recordLength > bytes.length) {
        issues.add(
          DiIssue(
            offset,
            'the record at byte $offset declares $recordLength byte(s), but the '
            'file ends $remaining byte(s) later',
          ),
        );
        break;
      }
      final end = offset + recordLength;
      final uiType = u16FromBytes(bytes, offset + 10);
      final payload = offset + diRecordHeaderSize;
      if (uiType < ScriptUiType.auto || uiType > ScriptUiType.swatch) {
        issues.add(
          DiIssue(
            offset,
            'the record at byte $offset (block word ${diHex(blockWord)}) names '
            'input kind $uiType, which this app does not know; the record was '
            'skipped',
          ),
        );
        offset = end;
        continue;
      }

      var min = 0.0;
      var max = 0.0;
      var step = 0.0;
      var options = const <String>[];
      if (uiType == ScriptUiType.number || uiType == ScriptUiType.slider) {
        if (end - payload < diLimitsSize) {
          issues.add(
            DiIssue(
              offset,
              'the ${ScriptUiType.label(uiType)} record at byte $offset (block '
              'word ${diHex(blockWord)}) carries ${end - payload} byte(s) of '
              'limits; min, max and step are $diLimitsSize',
            ),
          );
          offset = end;
          continue;
        }
        min = numberFromBytes(bytes, payload);
        max = numberFromBytes(bytes, payload + 4);
        step = numberFromBytes(bytes, payload + 8);
      } else if (uiType == ScriptUiType.dropdown) {
        final built = <String>[];
        var at = payload;
        var bad = false;
        if (at >= end) {
          bad = true;
        } else {
          final count = bytes[at++];
          for (var i = 0; i < count; i++) {
            if (at >= end) {
              bad = true;
              break;
            }
            final length = bytes[at++];
            if (at + length > end) {
              bad = true;
              break;
            }
            built.add(utf8.decode(bytes.sublist(at, at + length)));
            at += length;
          }
        }
        if (bad) {
          issues.add(
            DiIssue(
              offset,
              'the dropdown record at byte $offset (block word '
              '${diHex(blockWord)}) declares an option list that runs past the '
              'record ($recordLength bytes)',
            ),
          );
          offset = end;
          continue;
        }
        options = built;
      }

      records.add(
        DiRecord(
          blockWord: blockWord,
          field: field,
          key: key,
          uiType: uiType,
          valueInfo: valueInfo,
          min: min,
          max: max,
          step: step,
          options: options,
          offset: offset,
        ),
      );
      offset = end;
    }
    return DiFile(records, issues);
  }

  /// Encodes this file's records, in order. The inverse of [decode] for every field this reader
  /// understands.
  List<int> encode() => [
    for (final r in records)
      ...DiFile.encodeRecord(
        blockWord: r.blockWord,
        field: r.field,
        key: r.key,
        uiType: r.uiType,
        valueInfo: r.valueInfo,
        min: r.min,
        max: r.max,
        step: r.step,
        options: r.options,
      ),
  ];

  /// Encodes one record. [recordLength] is computed, never passed: the whole record including the
  /// header.
  static List<int> encodeRecord({
    required int blockWord,
    required int field,
    required int key,
    required int uiType,
    required ValueInfo valueInfo,
    double min = 0,
    double max = 0,
    double step = 0,
    List<String> options = const <String>[],
  }) {
    final payload = <int>[];
    if (uiType == ScriptUiType.number || uiType == ScriptUiType.slider) {
      payload.addAll(numberToBytes(min));
      payload.addAll(numberToBytes(max));
      payload.addAll(numberToBytes(step));
    } else if (uiType == ScriptUiType.dropdown) {
      payload.add(options.length & 0xFF);
      for (final option in options) {
        final text = utf8.encode(option);
        if (text.length > 0xFF) {
          throw ArgumentError.value(option, 'options', 'one option is over 255 bytes');
        }
        payload
          ..add(text.length)
          ..addAll(text);
      }
    }
    final length = diRecordHeaderSize + payload.length;
    return [
      blockWord & 0xFF,
      (blockWord >> 8) & 0xFF,
      field & 0xFF,
      key & 0xFF,
      valueInfo.type & 0xFF,
      (valueInfo.type >> 8) & 0xFF,
      valueInfo.size & 0xFF,
      valueInfo.flags & 0xFF,
      length & 0xFF,
      (length >> 8) & 0xFF,
      uiType & 0xFF,
      (uiType >> 8) & 0xFF,
      ...payload,
    ];
  }
}

/// A block the device reported, addressed the way a `.DI` record addresses one: by its dynamic
/// global index.
class DiDeviceBlock {
  /// The dynamic global index (0..255).
  final int index;

  /// The wire block type the device reported.
  final int type;

  /// The block's name, when the device answers one.
  final String name;

  /// The block's own metadata (`ValueInfo` with the field count in `size`).
  final ValueInfo meta;

  /// The names the block's `.DN_<hex2>` file states, positional in its table's own order, or null
  /// when the device holds no name file for the table on it.
  ///
  /// A `.DI` record addresses a value by (block, field, key), which is a name in the device's own
  /// file and nothing on the wire - so this is where a control gets its title.
  final DynamicBlockNames? names;

  const DiDeviceBlock({
    required this.index,
    required this.type,
    this.name = '',
    this.meta = const ValueInfo(type: 0),
    this.names,
  });

  /// The stored name of one row, or '' when the file does not name it.
  String nameOf(int field, int key) => names?.nameOf(field, key) ?? '';

  /// A block-level label: the device's name, else its type and instance.
  String get label =>
      name.isEmpty ? '${diBlockTypeName(type)} $index' : name;

  /// True only for a live banked dynamic block: a tombstone (`None`) or any static type is not one.
  bool get isDynamic => type != BlockType.none.value && isDynamicType(type);

  String get typeLabel => isDynamicType(type)
      ? 'Dynamic'
      : BlockType.fromValue(type).label;
}

/// One live dynamic value: its ValueInfo and its bytes.
class DiLiveValue {
  final ValueInfo meta;
  final List<int> value;

  const DiLiveValue({required this.meta, required this.value});
}

/// A control that passed every check: a record and the live value it presents.
class DiControl {
  final DiRecord record;
  final DiDeviceBlock block;
  final DiLiveValue live;

  const DiControl({
    required this.record,
    required this.block,
    required this.live,
  });

  /// The block's dynamic global index.
  int get blockIndex => block.index;

  /// The value's address as a `BlockInfo` word - the word a script binding or alias carries.
  int get blockInfo => record.blockInfo;

  String get label => record.addressLabel(block.name);

  /// The name the device's `.DN_<hex2>` file gives this row, or '' when the file leaves it unnamed
  /// (never a label made up here: a name is what the device states).
  String get rowName => block.nameOf(record.field, record.key);

  /// What a control is TITLED by: the row's stored name, and its address when the device names no
  /// row. [label] stays the address either way, because a report has to say which value it means.
  String get title => rowName.isEmpty ? label : rowName;

  DataType get dataType => live.meta.dataType;
}

/// A record the device refused, with the sentence the user is shown.
class DiRefusal {
  final int offset;
  final int blockIndex;
  final String text;

  const DiRefusal({
    required this.offset,
    required this.blockIndex,
    required this.text,
  });
}

/// What a `.DI` file produces against one device: the controls to draw and the refusals to report.
class DiPlan {
  final List<DiControl> controls;
  final List<DiRefusal> refusals;

  const DiPlan(this.controls, this.refusals);
}

/// Checks every record of [file] against the device's blocks and live values, and splits the file
/// into drawable controls and named refusals.
///
/// [blocks] is every dynamic block the device reported, by global index; only a live banked
/// dynamic block can carry a control. [values] is keyed by [diValueKey].
DiPlan planDi(
  DiFile file, {
  required List<DiDeviceBlock> blocks,
  required Map<int, DiLiveValue> values,
}) {
  final dynamic = <int, DiDeviceBlock>{};
  for (final block in blocks) {
    if (block.isDynamic) dynamic.putIfAbsent(block.index, () => block);
  }

  final controls = <DiControl>[];
  final refusals = <DiRefusal>[];
  for (final record in file.records) {
    final blockIndex = record.blockIndex;
    DiRefusal refuse(String text) => DiRefusal(
      offset: record.offset,
      blockIndex: blockIndex ?? 0,
      text: text,
    );

    if (blockIndex == null) {
      refusals.add(
        refuse(
          '${record.addressLabel('')} (block word ${diHex(record.blockWord)}, '
          'record at byte ${record.offset}): ${diBlockTypeName(record.blockType)} '
          '(type ${diHex(record.blockType)}, instance ${record.instance}) is not '
          'a dynamic block (type 0x3F0-0x3F3) - refused, no control is drawn',
        ),
      );
      continue;
    }
    final block = dynamic[blockIndex];
    if (block == null) {
      refusals.add(
        refuse(
          '${record.addressLabel('')} (block $blockIndex, record at byte '
          '${record.offset}): the device carries no dynamic block at that index '
          '- refused',
        ),
      );
      continue;
    }
    if (block.type != record.blockType) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block $blockIndex, record at byte '
          '${record.offset}): the BlockIndex names type '
          '${diHex(record.blockType)}, but the device reports type '
          '${diHex(block.type)} at that index - refused',
        ),
      );
      continue;
    }

    final live = values[diValueKey(blockIndex, record.field, record.key)];
    if (live == null) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block $blockIndex, record at byte '
          '${record.offset}): the device has no value at field ${record.field} '
          'key ${record.key} - refused',
        ),
      );
      continue;
    }

    final expected = record.valueInfo;
    final actual = live.meta;
    if (!_recordMatches(expected, actual)) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block $blockIndex, record at byte '
          '${record.offset}): the file expects '
          '${DataType.fromValue(expected.type).word}, '
          '${diByteCount(expected.size)}; the device has ${actual.dataType.word}, '
          '${diByteCount(actual.size)} - the control is not drawn',
        ),
      );
      continue;
    }

    final legal = uiStylesForType(actual.dataType);
    if (!legal.contains(record.uiType)) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block $blockIndex, record at byte '
          '${record.offset}): ${record.kindLabel} cannot present '
          '${actual.dataType.word}; the legal kinds are '
          '${legal.map(ScriptUiType.label).join(', ')} - the control is not drawn',
        ),
      );
      continue;
    }

    if (record.uiType == ScriptUiType.slider && record.max <= record.min) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block $blockIndex, record at byte '
          '${record.offset}): the slider has no range (min '
          '${record.min.toStringAsFixed(2)}, max '
          '${record.max.toStringAsFixed(2)}) - the control is not drawn',
        ),
      );
      continue;
    }

    controls.add(DiControl(record: record, block: block, live: live));
  }
  return DiPlan(controls, refusals);
}

/// Whether a `.DI` record describes the live row [actual].
///
/// A file written by an OLDER image names a container by its legacy code (`0x07` vector, `0x08`
/// matrix with the 4-byte prefix) and a dictionary by `0x100`-`0x102`. The firmware card's decision
/// is "rewrite once, no alias", so such a record is ACCEPTED against the row that code now is - the
/// legacy code must be the right family and the size must be the one that family has today - rather
/// than refusing a file the owner has to rebuild by hand. Anything else is compared exactly.
bool _recordMatches(ValueInfo expected, ValueInfo actual) {
  if (expected.type == actual.type && expected.size == actual.size) return true;
  switch (expected.type) {
    case legacyVectorValueType:
      return isVectorTypeCode(actual.type) && expected.size == actual.size;
    case legacyMatrixValueType:
      final shape = valueShapeOfType(actual.type);
      // The legacy matrix value carried the 4-byte rows/cols prefix the record's Size counted.
      return shape != null &&
          shape.sizeBytes + 4 == expected.size &&
          shape.sizeBytes == actual.size;
    case legacyUnknownKeyedValueType:
      return actual.type == DataType.unknownKeyed.value;
    case legacyGeometryValueType:
      return actual.type == DataType.geometry.value;
    case legacyTextureValueType:
      return actual.type == DataType.texture.value;
    default:
      return false;
  }
}
