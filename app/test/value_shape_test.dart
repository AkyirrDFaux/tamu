/// The shape is in the value type (owner, 2026-12-06; card t_91738f8e).
///
/// The wire encoding the app reads and writes:
///
///   0x0100 | n               vector, n elements (1..255)
///   0x0200 | (r-1) << 4 | c-1  matrix, rows and cols 1..16 (0x02FF is 16x16)
///   0x1000 / 0x1001 / 0x1002   the dictionary markers (was 0x100/0x101/0x102)
///
/// and a matrix FIELD is exactly its cells: a 2x3 is 24 B, not 28, because the 4-byte
/// height/width prefix is gone from the wire.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup_value.dart';
import 'package:tamuapp/core/device_backup.dart';
import 'package:tamuapp/core/render_dict.dart';
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_value_types.dart';
import 'package:tamuapp/core/types.dart';

import 'support/byte_fixtures.dart';

List<int> _cells(List<double> values) => [
  for (final v in values) ...numberToBytes(v),
];

void main() {
  group('the code is the shape', () {
    test('a vector of 4 is 0x0104, and a 16x16 matrix is 0x02FF', () {
      final vector = vectorTypeCode(4);
      final matrix = matrixTypeCode(16, 16);
      // ignore: avoid_print
      print('--- vector<4> is 0x${vector.toRadixString(16).toUpperCase()} '
          '(${valueTypeLabel(vector)}), matrix<16,16> is '
          '0x${matrix.toRadixString(16).toUpperCase()} (${valueTypeLabel(matrix)})');
      expect(vector, 0x0104);
      expect(matrix, 0x02FF);
      expect(valueShapeOfType(vector)!.elements, 4);
      final square = valueShapeOfType(matrix)!;
      expect((square.rows, square.cols), (16, 16));

      // A 2x3 matrix is `0x0212`, the code the firmware's own case pins.
      final twoThree = matrixTypeCode(2, 3);
      expect(twoThree, 0x0212);
      expect(valueTypeLabel(twoThree), '0x0212 (matrix 2x3)');

      // The code as it sits on the wire: the ValueInfo type field is little-endian, two bytes.
      final vectorWire = ValueInfo(type: vector, size: 16).toBytes();
      final matrixWire = ValueInfo(type: matrix, size: 1024).toBytes();
      String hex(List<int> b) =>
          b.map((v) => v.toRadixString(16).toUpperCase().padLeft(2, '0')).join(' ');
      // ignore: avoid_print
      print('--- wire: vector<4> Size 16 -> {${hex(vectorWire)}} '
          '(type 0x${ValueInfo.fromBytes(vectorWire).type.toRadixString(16).padLeft(4, '0')}), '
          'matrix<16,16> Size 1024 -> {${hex(matrixWire)}}');
      expect(vectorWire.sublist(0, 2), [0x04, 0x01]);
      expect(matrixWire.sublist(0, 2), [0xFF, 0x02]);
      expect(ValueInfo.fromBytes(vectorWire).shape!.label, 'vector 4');
      final back = ValueInfo.fromBytes(matrixWire).shape!;
      expect((back.rows, back.cols, back.sizeBytes), (16, 16, 1024));
    });

    test('a dictionary marker moved to 0x1000-0x1002 and stays one type', () {
      expect(DataType.unknownKeyed.value, 0x1000);
      expect(DataType.geometry.value, 0x1001);
      expect(DataType.texture.value, 0x1002);
      expect(geometryDictType, 0x1001);
      expect(textureDictType, 0x1002);
      expect(DataType.fromValue(0x1001), DataType.geometry);
      expect(DataType.fromValue(0x0212), DataType.matrix);
      expect(DataType.fromValue(0x0104), DataType.vector);
      expect(isDictionaryMarkerType(DataType.fromValue(0x1001)), isTrue);
    });

    test('a 2x3 matrix field is 24 B, and reads back as rows 2 cols 3', () {
      const type = 0x0212;
      final cells = _cells([1.5, 2.5, 3.5, 4.5, 5.5, 6.5]);
      final meta = ValueInfo(type: type, size: cells.length);
      // ignore: avoid_print
      print('--- 2x3 field: type 0x${type.toRadixString(16).toUpperCase()}, '
          'Size ${meta.size} -> ${meta.shape!.label}, refuse: ${meta.shapeRefusal}');
      expect(cells.length, 24);
      expect(meta.shapeRefusal, isNull);
      expect(meta.shape!.rows, 2);
      expect(meta.shape!.cols, 3);

      // The semantic archive value keeps the shape, and the bytes come back identical.
      final semantic = encodeSemantic(DataType.matrix, cells, typeCode: type);
      expect((semantic as Map)['rows'], 2);
      expect(semantic['cols'], 3);
      expect(
        decodeSemantic(DataType.matrix, semantic, typeCode: type),
        cells,
      );
      // The archive alone can state the code, too (`rows`/`cols` in its value).
      expect(semanticMatrixTypeCode(semantic), type);
      expect(decodeSemantic(DataType.matrix, semantic), cells);
    });

    test('a Size that disagrees with the shape is refused naming both', () {
      final refusals = <String>[
        valueShapeRefusal(0x0212, 20)!,
        valueShapeRefusal(0x0104, 12)!,
        valueShapeRefusal(0x0100, 16)!,
      ];
      for (final line in refusals) {
        // ignore: avoid_print
        print('--- refused: $line');
      }
      expect(refusals[0], contains('0x0212 (matrix 2x3)'));
      expect(refusals[0], contains('24 B'));
      expect(refusals[0], contains('Size 20'));
      expect(refusals[1], contains('0x0104 (vector 4)'));
      expect(refusals[1], contains('Size 12'));
      // The bare family base states no shape at all - also a refusal, not a 0-element vector.
      expect(refusals[2], contains('names no shape'));
      expect(valueShapeRefusal(0x0212, 24), isNull);
      expect(valueShapeRefusal(DataType.number.value, 4), isNull);
      // A shape whose cells cannot fit the one-byte Size is a bad shape, not a mismatch.
      expect(valueShapeRefusal(matrixTypeCode(16, 16), 1024), contains('Size cannot state'));
    });
  });

  group('an image written before the encoding is rewritten on the way in', () {
    test('a legacy vector becomes 0x0100 | n and keeps its cells', () {
      final migrated = migrateLegacyValue(legacyVectorValueType, _cells([
        1,
        2,
        3,
        4,
      ]))!;
      // ignore: avoid_print
      print('--- legacy 0x07 16 B -> 0x${migrated.type.toRadixString(16).toUpperCase()} '
          '(${valueTypeLabel(migrated.type)}), ${migrated.bytes.length} B');
      expect(migrated.type, 0x0104);
      expect(migrated.bytes.length, 16);
    });

    test('a legacy 28-byte 2x3 matrix becomes 0x0212 and 24 B', () {
      final legacy = <int>[2, 0, 3, 0, ..._cells([1, 2, 3, 4, 5, 6])];
      final migrated = migrateLegacyValue(legacyMatrixValueType, legacy)!;
      // ignore: avoid_print
      print('--- legacy 0x08 ${legacy.length} B -> '
          '0x${migrated.type.toRadixString(16).toUpperCase()} '
          '(${valueTypeLabel(migrated.type)}), ${migrated.bytes.length} B');
      expect(migrated.type, 0x0212);
      expect(migrated.bytes, _cells([1, 2, 3, 4, 5, 6]));
      expect(migrated.bytes.length, 24);
    });

    test('a legacy marker becomes its 0x10xx code, and a broken row is refused', () {
      expect(migrateLegacyValue(0x101, const [])!.type, 0x1001);
      expect(migrateLegacyValue(0x102, const [])!.type, 0x1002);
      expect(migrateLegacyValue(0x100, const [])!.type, 0x1000);
      expect(
        () => migrateLegacyValue(0x08, const [1, 0, 1, 0, 0, 0]),
        throwsFormatException,
      );
    });

    test('a .DT_/.DV_ pair written with 0x08/28 B decodes to 0x0212/24 B', () {
      final legacyValue = <int>[2, 0, 3, 0, ..._cells([1, 2, 3, 4, 5, 6])];
      final files = dynamicBlockFiles(
        [
          (0x0300, legacyMatrixValueType, legacyValue.length, ValueFlags.persistent),
        ],
        legacyValue,
      );
      final table = decodeDynamicTable(files.table)!;
      final entries = decodeDynamicValues(0, table, files.values);
      expect(entries, hasLength(1));
      // ignore: avoid_print
      print('--- .DT_ entry: type 0x${entries.single.meta.type.toRadixString(16).toUpperCase()} '
          '(${entries.single.meta.typeLabel}), ${entries.single.value.length} B');
      expect(entries.single.meta.type, 0x0212);
      expect(entries.single.value.length, 24);
    });

    test('a .DT_ entry of a legacy vector takes its count from the row size', () {
      final files = dynamicBlockFiles(
        [
          (0x0200, legacyVectorValueType, 16, ValueFlags.persistent),
        ],
        _cells([1, 2, 3, 4]),
      );
      final table = decodeDynamicTable(files.table)!;
      expect(table.entries.single.type, 0x0104);
    });
  });

  group('the language states the same codes', () {
    test('vector<n> and matrix<r, c> map to their wire codes', () {
      expect(scriptValueTypeCode(const ScriptType.vector(4)), 0x0104);
      expect(scriptValueTypeCode(const ScriptType.matrix(2, 3)), 0x0212);
      expect(scriptValueTypeCode(const ScriptType.matrix(16, 16)), 0x02FF);
      expect(scriptValueTypeCode(const ScriptType.number()), DataType.number.value);
      expect(scriptValueTypeCode(const ScriptType.named('Point')), isNull);
      // A shape the wire cannot state has no code rather than a masked one.
      expect(scriptValueTypeCode(const ScriptType.vector(256)), isNull);
      expect(scriptValueTypeCode(const ScriptType.matrix(17, 3)), isNull);
    });

    test('a shape outside 1..255 / 16x16 is refused by name at parse', () {
      final vector = parseScriptText('const vector<256> v = 0.0\n');
      expect(vector.ok, isFalse);
      // ignore: avoid_print
      print('--- vector<256> refused: ${vector.errors.first.text}');
      expect(vector.errors.first.text, contains('1..255'));

      final matrix = parseScriptText('const matrix<17, 3> m = 0.0\n');
      expect(matrix.ok, isFalse);
      // ignore: avoid_print
      print('--- matrix<17, 3> refused: ${matrix.errors.first.text}');
      expect(matrix.errors.first.text, contains('1..16'));

      final zero = parseScriptText('const vector<0> v = 0.0\n');
      expect(zero.ok, isFalse);
    });
  });
}
