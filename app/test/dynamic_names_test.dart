import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/dynamic_names.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';

import 'support/byte_fixtures.dart';
import 'support/xmas_controls.dart';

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

  @override
  Future<bool> writeFile(String name, List<int> bytes) async {
    files[normalizeFileName(name)] = List<int>.from(bytes);
    return true;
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

  group("the bytes the xmas rig carries name its block and its rows", () {
    test('the captured .DT_02 and .DN_02 read as Controls / Sway / Speed / Run', () async {
      // The device's own files, byte for byte: a 30-byte table whose header is
      // `03 00 | A5 3D BA 93`, and a 68-byte name file written for that hash.
      final table = xmasTable02();
      expect(table.length, 30);
      expect(table.sublist(0, 6), [0x03, 0x00, 0xA5, 0x3D, 0xBA, 0x93]);
      expect(xmasNames02().length, 68);
      expect(uint32FromBytes(xmasNames02(), 0), 0x93BA3DA5);
      // A fake device that GENERATES the table from the rows states serves these exact bytes, so
      // the page tests below read the device's table and not a lookalike.
      expect(dynamicTable(xmasRowEntries()), table);

      storage.files['.DT_02'] = table;
      storage.files['.DN_02'] = xmasNames02();
      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: xmasControlsIndex,
        storage: storage,
      );
      expect(read.fault, isNull);
      expect(read.table!.tableHash, 0x93BA3DA5);
      expect(read.names!.hasBlockName, isTrue);
      expect(read.names!.blockName, xmasBlockName);
      final named = [
        for (final entry in read.table!.entries)
          read.names!.nameOf(entry.field, entry.key),
      ];
      expect(named, xmasRowNames);
      // ignore: avoid_print
      print(
        'named ${read.table!.entries.length} row(s): '
        '${read.names!.blockName} / ${named.join(' / ')} '
        '(tableHash 0x93BA3DA5, ${xmasNames02().length} B)',
      );
    });

    test('a .DN_ for another revision still names nothing, as a note', () async {
      storage.files['.DT_02'] = xmasTable02();
      // The same four names, written for a table that is not the one on the device.
      storage.files['.DN_02'] = dynamicNames(0x11111111, [
        xmasBlockName,
        ...xmasRowNames,
      ]);
      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: xmasControlsIndex,
        storage: storage,
      );
      expect(read.names, isNull);
      expect(
        read.fault,
        '.DN_02 was written for table 0x11111111 and this table is '
        '0x93BA3DA5, so it names another revision - the block and its rows are '
        'addressed by number',
      );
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
              // The walk states no name for a row the block's `.DN_` file leaves unnamed
              // (`backup.dart` `walkDeviceBlocks`); `Field 0` is the label a view prints, never a
              // name the compile sees.
              fieldName: '',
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
              field: 'Temperature',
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

    const text = 'v := @Subscriptions.Temperature\nnumber x\nx = v\n';

    test("the archive's names make @Subscriptions.Temperature resolve", () {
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

    test('a Field 5 label in an archive entry is not a name: @X.Field_5 refuses, @X.5 compiles', () {
      // A dynamic block whose `.DN_` file names nothing, archived by a capture: the entry states
      // the LABEL `Field 5` for the row (`visitedFieldLabel`), which an older archive has no other
      // way to say. The label must not come back out of the handover as a stored name.
      const blockType = 0x06; // Number
      final target = LiveDevice(
        id: 1,
        name: 'Tamu',
        blocks: [
          LiveBlock(
            type: dynamicTypeForIndex(0),
            instance: 0,
            name: 'Subscriptions',
            isDynamic: true,
            entries: [
              LiveEntry(
                field: 5,
                key: 0,
                fieldName: '',
                keyName: 'Key 0',
                meta: const ValueInfo(
                  type: blockType,
                  size: 4,
                  flags: ValueFlags.persistent,
                ),
                value: numberToBytes(0),
              ),
            ],
          ),
        ],
      );
      final captured = BackupDevice(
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
                field: 'Field 5',
                fieldIndex: 5,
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
      final fields = scriptFieldsForLive(target, names: captured);

      final byLabel = compileScriptDocument(
        '@Subscriptions.Field_5 = 9.0\n',
        fields: fields,
      );
      // ignore: avoid_print
      print('--- @Subscriptions.Field_5: ${byLabel.refusal?.text}');
      expect(byLabel.ok, isFalse);
      expect(byLabel.refusal?.name, ScriptCompileFault.unresolvedBinding.name);
      expect(byLabel.refusal!.message, contains('"Field_5"'));

      // The number is how that row is written, and it lands on the row's own address.
      final byNumber = compileScriptText(
        '@Subscriptions.5 = 9.0\n',
        fields: fields,
        optimize: false,
      );
      expect(byNumber.ok, isTrue, reason: byNumber.diagnostics.join('\n'));
      expect(
        byNumber.compiled!.source.bindings.single.target,
        makeBlockInfo(dynamicTypeForIndex(0), 0, 5, 0),
      );
    });
  });

  group('a restore writes no display label into a .DN_ file', () {
    tearDown(() => DynamicNameCache.instance.forgetDevice(1));

    test(
      'restore_does_not_persist_display_label_for_unnamed_dynamic_row',
      () async {
        const deviceId = 1;
        final global =
            ((dynamicTypeForIndex(0) - dynamicTypeBase) << 6) | 0;
        DynamicNameCache.instance.forgetDevice(deviceId);

        // The capture: a dynamic row the block's `.DN_` file leaves unnamed. The walk states no
        // name for it; the archive keeps the label a reader prints, because that is all an
        // archive from before the address form can say about the row.
        final captured = backupBlockFromVisited(
          VisitedBlock(
            type: dynamicTypeForIndex(0),
            instance: 0,
            name: 'Subscriptions',
            isDynamic: true,
            fields: [
              VisitedField(
                field: 5,
                key: 0,
                fieldName: '',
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
        );
        final row = captured.entries.single;
        expect(
          row.field,
          'Field 5',
          reason: "the archive's own entry string is unchanged (back-compat)",
        );
        expect(
          deviceRowName(row.field),
          isEmpty,
          reason: 'a label is not a name the device is given',
        );

        // The handover exactly as `prepareDynamicBlocks` runs it.
        rememberRestoredRowNames(deviceId, global, captured);
        final held = DynamicNameCache.instance.entryNames(deviceId, global);
        expect(
          held,
          isEmpty,
          reason: 'no display label is held for the save to write',
        );

        // What `saveDynamicNames` then puts in the file: the table Save All wrote, and the names
        // the cache holds (none for this row).
        final table = dynamicTable([
          (
            (5 << 8) | 0,
            DataType.number.value,
            4,
            ValueFlags.persistent,
          ),
        ]);
        storage.files[dynamicTableFileName(global)] = table;
        final write = await writeDynamicBlockNames(
          deviceId: deviceId,
          globalIndex: global,
          blockName: captured.name,
          entryNames: held,
          storage: storage,
        );
        expect(write.written, isTrue, reason: write.detail ?? '');

        final written = await readDynamicBlockNames(
          deviceId: deviceId,
          globalIndex: global,
          storage: storage,
        );
        // ignore: avoid_print
        print(
          '--- ${dynamicNamesFileName(global)}: block "${written.names!.blockName}", '
          'row (5,0) "${written.names!.nameOf(5, 0)}"',
        );
        expect(written.names!.blockName, 'Subscriptions');
        expect(written.names!.nameOf(5, 0), isEmpty);
      },
    );
  });
}
