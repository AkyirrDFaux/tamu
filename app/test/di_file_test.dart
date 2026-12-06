import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/di_file.dart';
import 'package:tamuapp/core/script_file.dart' show ScriptUiType;
import 'package:tamuapp/core/storage_client.dart' show StorageClient;
import 'package:tamuapp/core/types.dart';

/// The `.DI` record layout, and the checks a record has to pass before it draws a control.
///
/// The bytes are quoted in the first group on purpose: that is the card's "record layout, with one
/// worked record of each kind", and the assertions are the layout itself, not a round trip through
/// the same encoder.
String _hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join(' ');

ValueInfo _meta(DataType type, int size, {int flags = 0}) =>
    ValueInfo(type: type.value, size: size, flags: flags);

/// The `BlockIndex` word of a dynamic block's global index: `type << 6 | instance`.
int _word(int index) => diBlockWord(dynamicTypeForIndex(index), index & 0x3F);

DiRecord _record(
  int blockWord,
  int field,
  int key,
  int uiType,
  ValueInfo valueInfo, {
  double min = 0,
  double max = 0,
  double step = 0,
  List<String> options = const [],
}) => DiRecord(
  blockWord: blockWord,
  field: field,
  key: key,
  uiType: uiType,
  valueInfo: valueInfo,
  min: min,
  max: max,
  step: step,
  options: options,
);

DiLiveValue _live(DataType type, int size, List<int> value, {int flags = 0}) =>
    DiLiveValue(meta: _meta(type, size, flags: flags), value: value);

DiDeviceBlock _dynamic(int index, String name) => DiDeviceBlock(
  index: index,
  type: dynamicTypeForIndex(index),
  name: name,
  meta: ValueInfo(type: dynamicTypeForIndex(index), size: 8),
);

void main() {
  group('the record layout, worked out as bytes', () {
    test('one record per kind, in the card order', () {
      // A Number with limits: min 0, max 100, step 0.5 (16.16 fixed point).
      final number = DiFile.encodeRecord(
        blockWord: _word(0x12), // type 0x3F0 << 6 | instance 0x12 = 0xFC12
        field: 3,
        key: 1,
        uiType: ScriptUiType.number,
        valueInfo: _meta(DataType.number, 4, flags: ValueFlags.persistent),
        min: 0,
        max: 100,
        step: 0.5,
      );
      expect(number, [
        0x12, 0xFC, // BlockIndex.block: type 0x3F0 (10 bits) << 6 | instance 0x12
        0x03, // BlockIndex.field 3
        0x01, // BlockIndex.key 1
        0x06, 0x00, // ValueInfo.Type 0x0006 = Number
        0x04, // ValueInfo.Size 4
        0x02, // ValueInfo.Flags Persistent
        0x18, 0x00, // Length 24 = 12 header + 12 limits
        0x01, 0x00, // Type 1 = number (u16)
        0x00, 0x00, 0x00, 0x00, // min   0.0    = 0x00000000
        0x00, 0x00, 0x64, 0x00, // max   100.0  = 0x00640000
        0x00, 0x80, 0x00, 0x00, // step  0.5    = 0x00008000
      ]);

      // A Toggle: no remainder, so the record is the 12-byte header alone.
      final toggle = DiFile.encodeRecord(
        blockWord: _word(0),
        field: 4,
        key: 0,
        uiType: ScriptUiType.toggle,
        valueInfo: _meta(DataType.bool_, 1),
      );
      expect(toggle, [
        0x00, 0xFC, // BlockIndex.block: block 0
        0x04, // field 4
        0x00, // key 0
        0x04, 0x00, // ValueInfo.Type 0x0004 = Bool
        0x01, // Size 1
        0x00, // Flags
        0x0c, 0x00, // Length 12
        0x03, 0x00, // Type 3 = toggle
      ]);

      // A Dropdown: count 2, then each option as length + UTF-8.
      final dropdown = DiFile.encodeRecord(
        blockWord: _word(1),
        field: 2,
        key: 1,
        uiType: ScriptUiType.dropdown,
        valueInfo: _meta(DataType.enum_, 1, flags: ValueFlags.persistent),
        options: const ['Circle', 'Box'],
      );
      expect(dropdown, [
        0x01, 0xFC, // BlockIndex.block: block 1
        0x02, 0x01, // field 2, key 1
        0x0c, 0x00, // ValueInfo.Type 0x000C = Enum
        0x01, 0x02, // Size 1, Flags Persistent
        0x18, 0x00, // Length 24 = 12 + 1 + (1 + 6) + (1 + 3)
        0x05, 0x00, // Type 5 = dropdown
        0x02, // 2 options
        0x06, 0x43, 0x69, 0x72, 0x63, 0x6c, 0x65, // "Circle"
        0x03, 0x42, 0x6f, 0x78, // "Box"
      ]);

      // A Swatch: the colour itself lives in the register, so the record carries no remainder.
      final swatch = DiFile.encodeRecord(
        blockWord: _word(1),
        field: 1,
        key: 4,
        uiType: ScriptUiType.swatch,
        valueInfo: _meta(DataType.colour, 4, flags: ValueFlags.persistent),
      );
      expect(swatch, [
        0x01, 0xFC, 0x01, 0x04, // BlockIndex
        0x09, 0x00, 0x04, 0x02, // ValueInfo: Colour, 4, Persistent
        0x0c, 0x00, // Length 12
        0x06, 0x00, // Type 6 = swatch
      ]);

      print('Number   ${_hex(number)}');
      print('Toggle   ${_hex(toggle)}');
      print('Dropdown ${_hex(dropdown)}');
      print('Swatch   ${_hex(swatch)}');
    });

    test('the BlockIndex word is type << 6 | instance, and unpacks both ways', () {
      // 0x3F0 instance 18 is dynamic index 18; 0x3F1 instance 0 is dynamic index 64.
      expect(_word(18), 0xFC12);
      expect(diBlockWordType(0xFC12), 0x3F0);
      expect(diBlockWordInstance(0xFC12), 18);
      expect(diRecordBlockIndex(0xFC12), 18);
      expect(_word(64), 0xFC40);
      expect(diRecordBlockIndex(0xFC40), 64);
      expect(_word(255), 0xFCFF);
      expect(diRecordBlockIndex(0xFCFF), 255);
      // A static block's word is not a dynamic index at all: Button (0x09) instance 5.
      final button = diBlockWord(0x09, 5);
      expect(button, 0x0245);
      expect(diRecordBlockIndex(button), isNull);
      // The word makes the same BlockInfo a script binding carries: type<<22|inst<<16|f<<8|k.
      final record = _record(
        _word(18),
        3,
        1,
        ScriptUiType.toggle,
        _meta(DataType.bool_, 1),
      );
      expect(record.blockInfo, (0x3F0 << 22) | (18 << 16) | (3 << 8) | 1);
    });
  });

  group('the file name', () {
    test('is .DI padded with SPACES to the eight-character wire name', () {
      expect(diFileName.length, 8);
      expect(
        StorageClient.padName(diFileName),
        [0x2E, 0x44, 0x49, 0x20, 0x20, 0x20, 0x20, 0x20],
        reason: '".DI" then five spaces, sent verbatim',
      );
    });
  });

  group('decode', () {
    test('round-trips every kind the encoder writes, back into the same list', () {
      final file = DiFile([
        _record(
          _word(18),
          3,
          1,
          ScriptUiType.number,
          _meta(DataType.number, 4),
          min: -10,
          max: 100,
          step: 0.5,
        ),
        _record(_word(0), 4, 0, ScriptUiType.toggle, _meta(DataType.bool_, 1)),
        _record(
          _word(1),
          2,
          1,
          ScriptUiType.dropdown,
          _meta(DataType.enum_, 1),
          options: const ['Circle', 'Box'],
        ),
        _record(_word(1), 1, 4, ScriptUiType.swatch, _meta(DataType.colour, 4)),
        _record(_word(2), 0, 0, ScriptUiType.auto, _meta(DataType.number, 4)),
      ], const []);

      final decoded = DiFile.decode(file.encode());
      expect(decoded.issues, isEmpty);
      expect(decoded.records.length, 5);
      for (var i = 0; i < file.records.length; i++) {
        expect(decoded.records[i].blockWord, file.records[i].blockWord);
        expect(decoded.records[i].field, file.records[i].field);
        expect(decoded.records[i].key, file.records[i].key);
        expect(decoded.records[i].uiType, file.records[i].uiType);
      }
      expect(decoded.records[0].min, -10);
      expect(decoded.records[0].max, 100);
      expect(decoded.records[0].step, 0.5);
      expect(decoded.records[2].options, ['Circle', 'Box']);
      expect(decoded.records[3].valueInfo.type, DataType.colour.value);
      expect(decoded.records[4].uiType, ScriptUiType.auto);
      // The stream's addresses are the same values, read back: index, field, key.
      expect(
        [for (final r in decoded.records) '${r.blockIndex}.${r.field}.${r.key}'],
        ['18.3.1', '0.4.0', '1.2.1', '1.1.4', '2.0.0'],
      );
    });

    test('an empty file is no records and no complaints', () {
      final file = DiFile.decode(const []);
      expect(file.records, isEmpty);
      expect(file.issues, isEmpty);
      expect(file.isEmpty, isTrue);
    });

    test('a file ending inside the BlockIndex is reported at its offset', () {
      final file = DiFile.decode(const [0x01, 0x00]);
      expect(file.records, isEmpty);
      expect(file.issues.single.text, contains('ends inside a BlockIndex'));
      expect(file.issues.single.offset, 0);
    });

    test('a file ending inside the header is reported as such', () {
      final file = DiFile.decode(const [0x01, 0xFC, 0x01, 0x00, 0x04, 0x00]);
      expect(file.records, isEmpty);
      expect(file.issues.single.text, contains('ends inside a record header'));
      expect(file.issues.single.text, contains('6 byte(s) left'));
    });

    test('a record length below the header stops the file', () {
      final file = DiFile.decode(const [
        0x01, 0xFC, 0x00, 0x00, // BlockIndex
        0x04, 0x00, 0x01, 0x00, // ValueInfo: Bool, 1, no flags
        0x05, 0x00, // Length 5
        0x03, 0x00, // Type toggle
      ]);
      expect(file.records, isEmpty);
      expect(file.issues.single.text, contains('declares 5 byte(s)'));
    });

    test('a record length past the end stops the file', () {
      final file = DiFile.decode(const [
        0x01, 0xFC, 0x00, 0x00, //
        0x04, 0x00, 0x01, 0x00,
        0x40, 0x00, // Length 64
        0x03, 0x00,
      ]);
      expect(file.issues.single.text, contains('declares 64 byte(s)'));
    });

    test('an unknown kind is skipped by its record length, not by guessing', () {
      final bytes = [
        ...DiFile.encodeRecord(
          blockWord: _word(1),
          field: 0,
          key: 0,
          uiType: ScriptUiType.toggle,
          valueInfo: _meta(DataType.bool_, 1),
        ),
        0x02, 0xFC, 0x00, 0x00, // BlockIndex
        0x04, 0x00, 0x01, 0x00, // ValueInfo: Bool, 1
        0x0c, 0x00, // Length 12
        0x09, 0x00, // Type 9: an input kind this reader does not know
      ];
      final file = DiFile.decode(bytes);
      expect(file.issues.single.text, contains('input kind 9'));
      expect(file.records.single.blockIndex, 1);
    });

    test('a dropdown whose options run past the record is reported', () {
      final bytes = DiFile.encodeRecord(
        blockWord: _word(1),
        field: 2,
        key: 1,
        uiType: ScriptUiType.dropdown,
        valueInfo: _meta(DataType.enum_, 1),
        options: const ['Circle'],
      );
      // Claim one more option than the record has bytes for, keeping its length.
      bytes[12] = 2;
      final file = DiFile.decode(bytes);
      expect(file.records, isEmpty);
      expect(
        file.issues.single.text,
        contains('option list that runs past the record'),
      );
    });

    test('a number record with no limits is reported', () {
      final bytes = [
        ...DiFile.encodeRecord(
          blockWord: _word(1),
          field: 0,
          key: 0,
          uiType: ScriptUiType.number,
          valueInfo: _meta(DataType.number, 4),
          max: 10,
        ),
      ]..removeRange(14, 24);
      // Keep the declared length honest about the shortened record.
      bytes[8] = 14;
      final file = DiFile.decode(bytes);
      expect(file.records, isEmpty);
      expect(file.issues.single.text, contains('min, max and step are 12'));
    });
  });

  group('plan: a record is checked against the live device', () {
    test('a matching record becomes a control', () {
      final record = _record(
        _word(1),
        1,
        4,
        ScriptUiType.swatch,
        _meta(DataType.colour, 4),
      );
      final plan = planDi(
        DiFile([record], const []),
        blocks: [_dynamic(1, 'Left Eye')],
        values: {
          diValueKey(1, 1, 4): _live(DataType.colour, 4, const [1, 2, 3, 4]),
        },
      );
      expect(plan.refusals, isEmpty);
      final control = plan.controls.single;
      expect(control.label, 'Left Eye.f1.k4');
      expect(control.blockInfo, record.blockInfo);
      expect(
        diControlSummary(control),
        'Left Eye.f1.k4 - Swatch - Colour, 4 bytes',
      );
    });

    test('a ValueInfo mismatch is refused, naming both sides', () {
      final plan = planDi(
        DiFile([
          _record(
            _word(1),
            1,
            4,
            ScriptUiType.slider,
            _meta(DataType.number, 4),
            max: 1,
          ),
        ], const []),
        blocks: [_dynamic(1, 'Left Eye')],
        // The value is now a colour: a stale file must not draw a slider over it.
        values: {
          diValueKey(1, 1, 4): _live(DataType.colour, 4, const [1, 2, 3, 4]),
        },
      );
      expect(plan.controls, isEmpty);
      final text = plan.refusals.single.text;
      expect(text, contains('Left Eye.f1.k4'));
      expect(text, contains('the file expects Number, 4 bytes'));
      expect(text, contains('the device has Colour, 4 bytes'));
      expect(text, contains('the control is not drawn'));
      print('mismatch: $text');
    });

    test('a BlockIndex that is not a dynamic block is refused by name', () {
      final plan = planDi(
        DiFile([
          _record(
            diBlockWord(0x09, 5), // Button instance 5
            0,
            0,
            ScriptUiType.toggle,
            _meta(DataType.bool_, 1),
          ),
        ], const []),
        blocks: const [],
        values: {diValueKey(5, 0, 0): _live(DataType.bool_, 1, const [1])},
      );
      expect(plan.controls, isEmpty);
      final text = plan.refusals.single.text;
      expect(text, contains('Button 5.f0.k0'));
      expect(
        text,
        contains('Button (type 0x09, instance 5) is not a dynamic block'),
      );
      expect(text, contains('0x3F0-0x3F3'));
      print('non-dynamic: $text');
    });

    test('a script block type is refused as non-dynamic too', () {
      final plan = planDi(
        DiFile([
          _record(
            diBlockWord(0x3F4, 0), // the first script bank
            0,
            0,
            ScriptUiType.toggle,
            _meta(DataType.bool_, 1),
          ),
        ], const []),
        blocks: const [],
        values: const {},
      );
      expect(
        plan.refusals.single.text,
        contains('Script (type 0x3F4, instance 0)'),
      );
    });

    test('a block the device does not carry is refused', () {
      final plan = planDi(
        DiFile([
          _record(_word(9), 0, 0, ScriptUiType.toggle, _meta(DataType.bool_, 1)),
        ], const []),
        blocks: const [],
        values: const {},
      );
      expect(plan.refusals.single.text, contains('carries no dynamic block'));
      expect(plan.refusals.single.text, contains('block 9'));
    });

    test('a value the block does not hold is refused', () {
      final plan = planDi(
        DiFile([
          _record(_word(1), 7, 3, ScriptUiType.toggle, _meta(DataType.bool_, 1)),
        ], const []),
        blocks: [_dynamic(1, 'Left Eye')],
        values: const {},
      );
      expect(plan.refusals.single.text, contains('no value at field 7 key 3'));
    });

    test('a kind that cannot present the live type is refused, listing the legal kinds', () {
      final plan = planDi(
        DiFile([
          _record(
            _word(1),
            1,
            4,
            ScriptUiType.toggle,
            _meta(DataType.colour, 4),
          ),
        ], const []),
        blocks: [_dynamic(1, 'Left Eye')],
        values: {
          diValueKey(1, 1, 4): _live(DataType.colour, 4, const [1, 2, 3, 4]),
        },
      );
      final text = plan.refusals.single.text;
      expect(text, contains('Toggle cannot present Colour'));
      expect(text, contains('Auto, Swatch'));
      print('illegal kind: $text');
    });

    test('a slider with no range is refused rather than drawn', () {
      final plan = planDi(
        DiFile([
          _record(
            _word(0),
            0,
            0,
            ScriptUiType.slider,
            _meta(DataType.number, 4),
            min: 5,
            max: 5,
          ),
        ], const []),
        blocks: [_dynamic(0, 'Subscriptions')],
        values: {
          diValueKey(0, 0, 0): _live(DataType.number, 4, const [0, 0, 0, 0]),
        },
      );
      expect(plan.refusals.single.text, contains('the slider has no range'));
    });
  });

  group('value codecs', () {
    test('a Number is 16.16 and an Index/Uint32 is whole', () {
      expect(diDecodeNumber(DataType.number, numberToBytes(1.5)), 1.5);
      expect(diEncodeNumber(DataType.number, 1.5), [0, 0x80, 0x01, 0x00]);
      expect(diDecodeNumber(DataType.integer, intToBytes(-3, 4)), -3);
      expect(diEncodeNumber(DataType.integer, -3), [0xFD, 0xFF, 0xFF, 0xFF]);
      expect(
        diDecodeNumber(DataType.uint32, uint32ToBytes(0x01020304)),
        0x01020304,
      );
    });

    test('a colour keeps R, G, B, A in bytes 0..3 and prints as ARGB', () {
      final bytes = diColourBytes(0x80FF8000);
      expect(bytes, [0xFF, 0x80, 0x00, 0x80]);
      expect(diColourValue(bytes), 0x80FF8000);
    });
  });
}
