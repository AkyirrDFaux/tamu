import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/dynamic_names.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';

import 'support/byte_fixtures.dart';

/// The device's files, served to the real reader.
class _FakeStorage extends StorageClient {
  _FakeStorage() : super(deviceId: 1);

  final files = <String, List<int>>{};

  @override
  Future<FileRead> readFileWhole(
    String name, {
    int? size,
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final key = normalizeFileName(name);
    final bytes = files[key];
    if (bytes == null) {
      return FileRead(
        name: key,
        fault: FileReadFault.absent,
        detail: 'The device holds no file "$key".',
      );
    }
    return FileRead(name: key, bytes: List<int>.from(bytes));
  }
}

/// The app's `.DN_<hex2>` file: the block's name and each row's, and the two ways it is used -
/// a display name, and the field map a script compiles against.
///
/// A dynamic block's name is NOT in the register any more (firmware card t_4d44fe39): it lives in
/// this file, which is the app's, and the file states which table revision it belongs to through
/// the table's CRC-32. A file for another revision is never applied.
void main() {
  final entries = [
    ((0 << 8) | 0, DataType.number.value, 4, ValueFlags.persistent),
    ((1 << 8) | 0, DataType.bool_.value, 1, ValueFlags.persistent),
  ];
  late _FakeStorage storage;

  setUp(() => storage = _FakeStorage());

  group('the name file', () {
    test('round-trips the block name and one name per table entry', () async {
      final table = dynamicTable(entries);
      final hash = Bootloader.crc32(dynamicTableEntries(entries));
      storage.files['.DT_00'] = table;
      storage.files['.DN_00'] = encodeDynamicNames(hash, [
        'Subscriptions',
        'Temperature',
        '',
      ]);

      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: 0,
        storage: storage,
      );
      expect(read.fault, isNull);
      expect(read.table!.tableHash, hash);
      expect(read.names!.blockName, 'Subscriptions');
      expect(read.names!.nameOf(0, 0), 'Temperature');
      expect(read.names!.nameOf(1, 0), isEmpty);
    });

    test('a name is NUL-padded to its 16-byte field and cut at 16 characters', () {
      final bytes = encodeDynamicNames(0, ['A very long block name']);
      // Exactly 16 characters, no NUL: a full-width name is stored whole.
      expect(bytes.sublist(4), 'A very long bloc'.codeUnits);
    });

    test('a file for another table revision is refused, naming both hashes', () async {
      final table = dynamicTable(entries);
      final hash = Bootloader.crc32(dynamicTableEntries(entries));
      storage.files['.DT_00'] = table;
      storage.files['.DN_00'] = encodeDynamicNames(0x11223344, [
        'Box',
        '',
        '',
      ]);

      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: 0,
        storage: storage,
      );
      expect(read.names, isNull);
      expect(read.fault, contains('was written for table 0x11223344'));
      expect(
        read.fault,
        contains(
          'this table is 0x${(hash).toRadixString(16).toUpperCase().padLeft(8, '0')}',
        ),
      );
    });

    test('a file of another shape (a table with more rows) is refused', () async {
      final table = dynamicTable(entries);
      storage.files['.DT_00'] = table;
      storage.files['.DN_00'] = encodeDynamicNames(uint32FromBytes(table, 2), [
        'Box',
      ]);

      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: 0,
        storage: storage,
      );
      expect(read.names, isNull);
      expect(read.fault, contains('names a table of another shape'));
    });

    test('no name file is not a fault: the block is addressed by number', () async {
      storage.files['.DT_00'] = dynamicTable(entries);
      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: 0,
        storage: storage,
      );
      expect(read.names, isNull);
      expect(read.fault, isNull);
      expect(read.table, isNotNull);
    });
  });

  group('the compile resolves against the archive names the .DN_ will carry', () {
    // The device: one dynamic block at global index 0, its name file naming nothing yet (the
    // register holds no name either, so this is what the first restore sees).
    LiveDevice device() => LiveDevice(
      id: 1,
      name: 'Tamu',
      blocks: [
        LiveBlock(
          type: dynamicTypeForIndex(0),
          instance: 0,
          name: '',
          isDynamic: true,
          entries: [
            LiveEntry(
              field: 0,
              key: 0,
              fieldName: 'Field 0',
              keyName: 'Key 0',
              meta: const ValueInfo(
                type: 0x06, // Number
                size: 4,
                flags: ValueFlags.persistent,
              ),
              value: numberToBytes(0),
            ),
          ],
        ),
      ],
    );

    // The archive block the restore is about to write: its name and row names are what land in
    // `.DN_`.
    BackupDevice archive() => BackupDevice(
      type: 'Tamu v2.0A',
      typeId: 1,
      id: 1,
      name: 'Tamu',
      blocks: [
        BackupBlock(
          type: 'Dynamic',
          typeIndex: dynamicTypeForIndex(0),
          instance: 0,
          name: 'Subscriptions',
          isDynamic: true,
          entries: [
            BackupEntry(
              field: 'Field 0',
              fieldIndex: 0,
              key: 'Key 0',
              keyIndex: 0,
              type: 'Number',
              flags: const ['Persistent'],
              value: 0.0,
              size: 4,
            ),
          ],
        ),
      ],
    );

    const text = 'v := @Subscriptions.Field_0\nnumber x\nx = v\n';

    test("the archive's names make @Subscriptions.Field_0 resolve", () {
      final compiled = compileScriptText(
        text,
        fields: scriptFieldsForLive(device(), names: archive()),
      ).compiled;
      expect(compiled, isNotNull);
      // The row is addressed by the block's own type + instance, field 0 key 0.
      final aliases = ScriptDescription.read(compiled!.image)!.fieldAliases;
      expect(aliases.keys, [makeBlockInfo(dynamicTypeForIndex(0), 0, 0, 0)]);
    });

    test('without them it is the same refusal the xmas restore hit', () {
      expect(
        () => compileScriptText(text, fields: scriptFieldsForLive(device())),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (e) => e.fault,
            'fault',
            ScriptCompileFault.unresolvedBinding,
          ),
        ),
      );
    });
  });
}
