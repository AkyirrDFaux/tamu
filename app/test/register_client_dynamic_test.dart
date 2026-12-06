import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart';
import 'package:tamuapp/core/dynamic_names.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';

import 'support/byte_fixtures.dart';

/// Pins the dynamic-memory command request shape AND the app's ownership of a block's NAME.
///
/// The register no longer holds a name (firmware card t_4d44fe39): `Create Dynamic` carries the
/// global `Index (uint16)` and nothing else, `Set Name` (CID 0x13) is not sent at all, and a name
/// lives in the block's `.DN_<hex2>` file, which this app reads and writes.
class _CapturingRegisterClient extends RegisterClient {
  _CapturingRegisterClient() : super(deviceId: 1);

  final calls = <({int cid, List<int> payload})>[];
  final responses = <int, PacketResponse>{};

  /// The reply BODY of a read CID (`requestRead`/`request`), which carries no flags.
  final reads = <int, List<int>>{};

  @override
  Future<PacketResponse?> requestWithFlags(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) async {
    calls.add((cid: cid, payload: List<int>.from(payload)));
    return responses[cid] ??
        const PacketResponse(payload: [], success: true, fail: false);
  }

  @override
  Future<List<int>?> request(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) async {
    calls.add((cid: cid, payload: List<int>.from(payload)));
    return reads[cid];
  }
}

/// The device's files, served to the naming path: what a `.DT_` read returns, and what a `.DN_`
/// write put there.
class _FakeStorage extends StorageClient {
  _FakeStorage() : super(deviceId: 1);

  final files = <String, List<int>>{};
  final writes = <String>[];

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
    final key = normalizeFileName(name);
    writes.add(key);
    files[key] = List<int>.from(bytes);
    return true;
  }

  @override
  Future<bool> deleteFile(String name) async {
    files.remove(normalizeFileName(name));
    return true;
  }
}

void main() {
  late _FakeStorage storage;

  setUp(() {
    storage = _FakeStorage();
    RegisterClient.storageFor = (id) => storage;
    DynamicNameCache.instance.forgetDevice(1);
  });

  tearDown(() {
    RegisterClient.storageFor = (id) => StorageClient(deviceId: id);
  });

  test('create carries Index (uint16) little-endian and NOT a name', () async {
    final c = _CapturingRegisterClient();

    final assigned = await c.createDynamicBlock('Box', index: 0x1234);
    // No BlockIndex echo: the host already picked the index.
    expect(assigned, 0x1234);

    final call = c.calls.single;
    expect(call.cid, DynamicCid.create);
    expect(call.payload, [0x34, 0x12]); // Index(2) only - the firmware reads no name
    // The name is the app's: it is held until a save can write it beside its table.
    expect(DynamicNameCache.instance.blockName(1, 0x1234), 'Box');
  });

  test('create with a small index still writes the full uint16', () async {
    final c = _CapturingRegisterClient();
    await c.createDynamicBlock('N', index: 0x00AB);
    expect(c.calls.single.payload, [0xAB, 0x00]);
  });

  test('create returns null when the device fails the command', () async {
    final c = _CapturingRegisterClient();
    c.responses[DynamicCid.create] = const PacketResponse(
      payload: [],
      success: false,
      fail: true,
    );
    expect(await c.createDynamicBlock('Box', index: 0x1234), isNull);
  });

  test('delete carries Index (uint16) little-endian', () async {
    final c = _CapturingRegisterClient();

    expect(await c.deleteDynamic(block: 0x1234), isTrue);
    expect(c.calls.first.cid, DynamicCid.delete);
    expect(c.calls.first.payload, [0x34, 0x12]);
  });

  test('delete reports failure through the FLAG_FAIL reply', () async {
    final c = _CapturingRegisterClient();
    c.responses[DynamicCid.delete] = const PacketResponse(
      payload: [],
      success: false,
      fail: true,
    );
    expect(await c.deleteDynamic(block: 0x1234), isFalse);
  });

  test("delete removes the block's name file", () async {
    final c = _CapturingRegisterClient();
    storage.files['.DN_34'] = dynamicNames(0x1234, ['Box']);

    expect(await c.deleteDynamic(block: 0x1234), isTrue);
    expect(storage.files.containsKey('.DN_34'), isFalse);
    expect(DynamicNameCache.instance.blockName(1, 0x1234), isNull);
  });

  test(
    'a rename writes .DN_ for the table on the device and sends no CID 0x13',
    () async {
      final entries = [
        ((0 << 8) | 0, DataType.number.value, 4, ValueFlags.persistent),
        ((1 << 8) | 0, DataType.number.value, 4, ValueFlags.persistent),
      ];
      storage.files['.DT_34'] = dynamicTable(entries);
      final hash = Bootloader.crc32(dynamicTableEntries(entries));

      final c = _CapturingRegisterClient();
      final block = DynBlock(
        index: 0x34,
        meta: ValueInfo(type: dynamicTypeBase),
        name: '',
      );
      expect(await c.writeDynamicBlockMeta(block, 'Renamed', null), isTrue);

      // Not one register request: the name is a FILE.
      expect(c.calls, isEmpty);
      final written = storage.files['.DN_34']!;
      // ignore: avoid_print
      print('--- .DN_34 (${written.length} B, table hash 0x${_hex32(hash)}): '
          '${_hex(written)}');
      expect(written.sublist(0, 4), u32(hash));
      expect(written.length, 4 + 3 * 16); // the block + two table entries
      expect(String.fromCharCodes(written.sublist(4, 11)), 'Renamed');

      // Read back: the name comes from the file, tied to the table's own hash.
      final read = await readDynamicBlockNames(
        deviceId: 1,
        globalIndex: 0x34,
        storage: storage,
      );
      expect(read.fault, isNull);
      expect(read.names!.blockName, 'Renamed');
      // The rows the file names none of stay blank - no label is invented.
      expect(read.names!.nameOf(0, 0), isEmpty);
      expect(read.names!.nameOf(1, 0), isEmpty);
    },
  );

  test('a rename of a block with no table yet is held for the next save', () async {
    final c = _CapturingRegisterClient();
    final block = DynBlock(
      index: 0x34,
      meta: ValueInfo(type: dynamicTypeBase),
      name: '',
    );
    // No `.DT_` on the device: Save All is what writes it.
    expect(await c.writeDynamicBlockMeta(block, 'Held', null), isTrue);
    expect(storage.files.containsKey('.DN_34'), isFalse);
    expect(DynamicNameCache.instance.blockName(1, 0x34), 'Held');
    expect(c.calls, isEmpty);
  });

  test('Save All writes the .DN_ beside the table it just wrote', () async {
    final entries = [
      ((0 << 8) | 0, DataType.number.value, 4, ValueFlags.persistent),
    ];
    final c = _CapturingRegisterClient();
    // One dynamic block in the bank: type 0x3F0, highest instance 0 (the banked 8.8 entry).
    c.reads[RegisterCid.enumerateBlocks] = [0x00, 0xF0];
    // The block's meta read (field 0xFF): 4 bytes of BlockInfo echo, then its ValueInfo.
    c.reads[RegisterCid.read] = [
      0, 0, 0, 0,
      ...ValueInfo(type: dynamicTypeBase, size: 1).toBytes(),
    ];
    // The save writes the table; the app then writes the name file beside it.
    storage.files['.DT_00'] = dynamicTable(entries);
    await c.createDynamicBlock('Subscriptions', index: 0);

    expect(await c.saveAll(), isTrue);
    expect(c.lastNameNotes, isEmpty);
    final written = storage.files['.DN_00'];
    expect(written, isNotNull);
    expect(
      uint32FromBytes(written!, 0),
      Bootloader.crc32(dynamicTableEntries(entries)),
    );
    expect(String.fromCharCodes(written.sublist(4, 17)), 'Subscriptions');
  });

  test('a stale .DN_ is never applied: numbers only, and the reason is named', () async {
    final entries = [
      ((0 << 8) | 0, DataType.number.value, 4, ValueFlags.persistent),
    ];
    storage.files['.DT_00'] = dynamicTable(entries);
    // A name file written for a DIFFERENT revision of the table.
    storage.files['.DN_00'] = dynamicNames(0x11223344, [
      'Subscriptions',
      'Temperature',
    ]);

    final read = await readDynamicBlockNames(
      deviceId: 1,
      globalIndex: 0,
      storage: storage,
    );
    // ignore: avoid_print
    print('--- stale .DN_00: ${read.fault}');
    expect(read.names, isNull);
    expect(read.fault, contains('was written for table 0x11223344'));
    expect(read.fault, contains('this table is'));
  });
}

String _hex(List<int> bytes) =>
    [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join(' ');

String _hex32(int v) =>
    (v & 0xFFFFFFFF).toRadixString(16).toUpperCase().padLeft(8, '0');
