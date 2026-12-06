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
/// 0      2    BlockId       dynamic block's global index (0..255), the index .DT_/.DV_/.DN_ name
/// 2      2    recordLength  the WHOLE record including these first four bytes
/// 4      1    field         the value's field index inside that block
/// 5      1    key           the value's key inside that field
/// 6      2    valueType     DataType of the value this control presents   \
/// 8      1    valueSize     its length in bytes                            | ValueInfo, for
/// 9      1    valueFlags    its ValueFlags bits                            / checking
/// 10     1    uiType        the input kind (ScriptUiType)
/// 11     ...  payload       the kind's own limits, in the order the kind defines them
/// ```
///
/// The two address bytes sit after `recordLength` because a record has to name the value it
/// presents before its ValueInfo can be checked, and because `recordLength` is defined as the
/// whole record including the two fields in front of it. Everything after `uiType` is the kind's
/// own payload:
///
/// | kind     | payload                                                        |
/// |----------|----------------------------------------------------------------|
/// | auto     | none                                                           |
/// | number   | min i32, max i32, step i32 (16.16 signed fixed point)          |
/// | slider   | min i32, max i32, step i32 (16.16 signed fixed point)          |
/// | toggle   | none                                                           |
/// | button   | none                                                           |
/// | dropdown | count u8, then per option: length u8 + that many UTF-8 bytes   |
/// | swatch   | none                                                           |
///
/// A record is self-delimiting: a reader skips `recordLength` bytes, so a newer writer may append
/// fields to a record (a longer number payload, a longer dropdown tail) without breaking this
/// reader. A `recordLength` below [diRecordHeaderSize] or past the end of the file makes the rest
/// of the file unreadable, and that is reported rather than guessed at.
///
/// ## Checking, not guessing
///
/// Every record is checked against the live device before a control is drawn ([planDi]):
///
///  * a `blockId` past the dynamic registry, or a block the device does not carry, is refused;
///  * a block that is present but not a dynamic block is refused;
///  * a value missing from the block is refused;
///  * a ValueInfo whose type or size disagrees with the live value is refused - a stale file must
///    not draw a slider over a value that has since become a colour;
///  * a `uiType` that is not legal for the live value's type is refused.
///
/// Every refusal names the block (and the block's name, when the device reports one), what the file
/// expected and what the device has. A refused record is never drawn.
library;

import 'dart:convert' show utf8;

import 'script_file.dart' show ScriptUiType, uiStylesForType;
import 'types.dart';

/// The one wire file name: `.DI` padded with SPACES to the 8-character name.
///
/// The Storage service sends exactly these eight bytes ([StorageClient.padName] pads with NULs, so
/// the name is spelled out in full here and passes through unchanged).
const String diFileName = '.DI     ';

/// The record header: `BlockId`, `recordLength`, `field`, `key`, `ValueInfo`, `uiType`.
const int diRecordHeaderSize = 11;

/// The number/slider payload: min, max and step, each 16.16 signed.
const int diLimitsSize = 12;

/// The highest dynamic global index (the banked range is 0..255).
const int diMaxBlockId = 255;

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


/// One control's record, decoded.
class DiRecord {
  /// The dynamic block's global index (0..255).
  final int blockId;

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
    required this.blockId,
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

  /// The block name when the device reports one, else `Block <id>`.
  String blockLabel(String name) => name.isEmpty ? 'Block $blockId' : name;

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
            'the file ends inside a record header: $remaining byte(s) left at '
            'byte $offset, where a BlockId and a record length (4 bytes) belong',
          ),
        );
        break;
      }
      final blockId = u16FromBytes(bytes, offset);
      final recordLength = u16FromBytes(bytes, offset + 2);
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
      final field = bytes[offset + 4];
      final key = bytes[offset + 5];
      final valueInfo = ValueInfo.fromBytes(bytes, offset + 6, key);
      final uiType = bytes[offset + 10];
      final payload = offset + diRecordHeaderSize;
      if (uiType < ScriptUiType.auto || uiType > ScriptUiType.swatch) {
        issues.add(
          DiIssue(
            offset,
            'the record at byte $offset (block $blockId) names input kind '
            '$uiType, which this app does not know; the record was skipped',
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
              '$blockId) carries ${end - payload} byte(s) of limits; min, max and '
              'step are $diLimitsSize',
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
              'the dropdown record at byte $offset (block $blockId) declares an '
              'option list that runs past the record ($recordLength bytes)',
            ),
          );
          offset = end;
          continue;
        }
        options = built;
      }

      records.add(
        DiRecord(
          blockId: blockId,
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
        blockId: r.blockId,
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
  /// four bytes in front of the payload.
  static List<int> encodeRecord({
    required int blockId,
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
      blockId & 0xFF,
      (blockId >> 8) & 0xFF,
      length & 0xFF,
      (length >> 8) & 0xFF,
      field & 0xFF,
      key & 0xFF,
      valueInfo.type & 0xFF,
      (valueInfo.type >> 8) & 0xFF,
      valueInfo.size & 0xFF,
      valueInfo.flags & 0xFF,
      uiType & 0xFF,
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

  const DiDeviceBlock({
    required this.index,
    required this.type,
    this.name = '',
    this.meta = const ValueInfo(type: 0),
  });

  /// True only for a live banked dynamic block: a tombstone (`None`) or any static type is not one.
  bool get isDynamic =>
      type != BlockType.none.value && isDynamicType(type);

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

  String get label => record.addressLabel(block.name);

  DataType get dataType => live.meta.dataType;
}

/// A record the device refused, with the sentence the user is shown.
class DiRefusal {
  final int offset;
  final int blockId;
  final String text;

  const DiRefusal({
    required this.offset,
    required this.blockId,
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
/// [blocks] is every block the device reported; only the live banked dynamic ones can carry a
/// control, and an index that names a present non-dynamic block is refused by name instead of
/// being silently dropped. [values] is keyed by [diValueKey].
DiPlan planDi(
  DiFile file, {
  required List<DiDeviceBlock> blocks,
  required Map<int, DiLiveValue> values,
}) {
  final dynamic = <int, DiDeviceBlock>{};
  final anyBlock = <int, DiDeviceBlock>{};
  for (final block in blocks) {
    anyBlock.putIfAbsent(block.index, () => block);
    if (block.isDynamic) dynamic.putIfAbsent(block.index, () => block);
  }

  final controls = <DiControl>[];
  final refusals = <DiRefusal>[];
  for (final record in file.records) {
    DiRefusal refuse(String text) => DiRefusal(
      offset: record.offset,
      blockId: record.blockId,
      text: text,
    );

    if (record.blockId > diMaxBlockId) {
      refusals.add(
        refuse(
          'block ${record.blockId} (record at byte ${record.offset}): beyond the '
          'dynamic registry (0..$diMaxBlockId) - refused, no control is drawn',
        ),
      );
      continue;
    }
    final block = dynamic[record.blockId];
    if (block == null) {
      final other = anyBlock[record.blockId];
      if (other != null) {
        refusals.add(
          refuse(
            '${record.blockLabel(other.name)} (block ${record.blockId}, record '
            'at byte ${record.offset}): the file expects a dynamic block, but the '
            'device reports ${other.typeLabel} (type 0x'
            '${other.type.toRadixString(16).toUpperCase()}) at that index - refused',
          ),
        );
      } else {
        refusals.add(
          refuse(
            'block ${record.blockId} (record at byte ${record.offset}): the '
            'device carries no block at that dynamic index - refused',
          ),
        );
      }
      continue;
    }

    final live = values[diValueKey(record.blockId, record.field, record.key)];
    if (live == null) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block ${record.blockId}, record '
          'at byte ${record.offset}): the device has no value at field '
          '${record.field} key ${record.key} - refused',
        ),
      );
      continue;
    }

    final expected = record.valueInfo;
    final actual = live.meta;
    if (expected.type != actual.type || expected.size != actual.size) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block ${record.blockId}, record '
          'at byte ${record.offset}): the file expects '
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
          '${record.addressLabel(block.name)} (block ${record.blockId}, record '
          'at byte ${record.offset}): ${record.kindLabel} cannot present '
          '${actual.dataType.word}; the legal kinds are '
          '${legal.map(ScriptUiType.label).join(', ')} - the control is not drawn',
        ),
      );
      continue;
    }

    if (record.uiType == ScriptUiType.slider && record.max <= record.min) {
      refusals.add(
        refuse(
          '${record.addressLabel(block.name)} (block ${record.blockId}, record '
          'at byte ${record.offset}): the slider has no range (min '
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
