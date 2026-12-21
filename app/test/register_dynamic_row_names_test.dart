/// The Register screen's dynamic rows, named by the block's own `.DN_<hex2>` file.
///
/// The device here is the xmas rig's `Controls` block as it really holds it: its `.DT_02` table and
/// its `.DN_02` names, copied byte for byte into `test/fixtures/xmas/` (see `support/xmas_controls`).
/// The register reads are faked; the NAME read is not - the page calls
/// `RegisterClient.readDynamicNameFile`, which is `readDynamicBlockNames` over the same file bytes a
/// device answers, so this suite fails if the screen stops reading the file (which is what it did:
/// the row label was the literal `'Field $fieldIndex'` and no `.DN_` read was ever issued).
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/register_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/byte_fixtures.dart' show dynamicNames;
import 'support/xmas_controls.dart';

/// The device's FILES, served to the real reader.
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

/// The register half of the xmas device: the dynamic bank up to index 2 (0 and 1 are tombstones,
/// which is what the bank holds where nothing lives), and the three rows `.DT_02` describes.
///
/// The NAME is not answered here at all - the register has none (firmware card t_4d44fe39) - so a
/// block title and a row label can only come from the `.DN_` read.
class _NamesRegisterClient extends RegisterClient {
  _NamesRegisterClient({required super.deviceId});

  @override
  Future<List<({int type, int maxInstance})>?> enumerateBlockTypes() async => [
    (type: dynamicTypeForIndex(xmasControlsIndex), maxInstance: xmasControlsIndex),
  ];

  @override
  Future<({ValueInfo meta, String name})?> readBlockMeta(
    int blockType,
    int instance,
  ) async {
    if (blockType == systemBlockTypeValue) {
      return (meta: const ValueInfo(type: 0, size: 9), name: 'System');
    }
    if (instance != xmasControlsIndex) {
      // `BlockType.none` - the tombstone the bank holds where no block lives.
      return (meta: const ValueInfo(type: 0x00), name: '');
    }
    return (
      meta: ValueInfo(
        type: dynamicTypeForIndex(xmasControlsIndex),
        size: xmasRowEntries().length,
      ),
      name: '',
    );
  }

  @override
  Future<List<int>?> enumerateFieldKeys(int blockType, int instance) async =>
      [
        for (var i = 0; i < xmasRowEntries().length; i++) (i << 8) | 0,
      ];

  @override
  Future<({ValueInfo meta, List<int> value})?> readBlockField(
    int blockType,
    int instance,
    int field,
    int key,
  ) async {
    final entries = xmasRowEntries();
    if (field >= entries.length || key != 0) return null;
    final entry = entries[field];
    return (
      meta: ValueInfo(type: entry.$2, flags: entry.$4, size: entry.$3, key: key),
      value: xmasRowValues[field],
    );
  }

  @override
  Future<StaticFieldLayout> readStaticFieldLayout() async => const {};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeStorage storage;
  late StorageClient Function(int deviceId) previousStorage;

  setUp(() {
    storage = _FakeStorage();
    previousStorage = RegisterClient.storageFor;
    RegisterClient.storageFor = (id) => storage;
  });

  tearDown(() => RegisterClient.storageFor = previousStorage);

  Future<void> pumpRegister(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: RegisterPage(
          deviceId: 1,
          isConnected: () => true,
          clientFactory: (_) => _NamesRegisterClient(deviceId: 1),
        ),
      ),
    );
    await tester.pump(); // the initial topology read
    await tester.pump();
    expect(tester.takeException(), isNull, reason: 'the page threw');
  }

  testWidgets('the register shows the block and row names the device carries', (
    tester,
  ) async {
    storage.files['.DT_02'] = xmasTable02();
    storage.files['.DN_02'] = xmasNames02();
    await pumpRegister(tester);

    // The block's own name - `.DN_02` entry 0 - titles its card.
    expect(find.text(xmasBlockName), findsOneWidget);
    await tester.tap(find.text(xmasBlockName));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);

    // Every row is titled by the name the file gives it, in the table's order.
    for (final name in xmasRowNames) {
      expect(find.text(name), findsOneWidget, reason: 'row "$name"');
      // ignore: avoid_print
      print('shown: $xmasBlockName / $name');
    }
    // The fallback is not used for a row the device names.
    for (var field = 0; field < xmasRowNames.length; field++) {
      expect(find.text('Field $field'), findsNothing, reason: 'field $field');
    }
    expect(find.textContaining('Names not applied'), findsNothing);

    await tester.pumpWidget(const SizedBox()); // dispose the auto-refresh timer
  });

  testWidgets('a .DN_ for another revision falls back to the address, as a note', (
    tester,
  ) async {
    storage.files['.DT_02'] = xmasTable02();
    // The same names, written for a table this device does not have.
    storage.files['.DN_02'] = dynamicNames(0x11111111, [
      xmasBlockName,
      ...xmasRowNames,
    ]);
    await pumpRegister(tester);

    // Nothing from that file is applied: the block is printed by type and index...
    expect(find.text('Dynamic #2'), findsOneWidget);
    await tester.tap(find.text('Dynamic #2'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);

    // ...its rows by field number...
    for (var field = 0; field < xmasRowNames.length; field++) {
      expect(find.text('Field $field'), findsOneWidget, reason: 'field $field');
    }
    for (final name in xmasRowNames) {
      expect(find.text(name), findsNothing, reason: name);
    }
    // ...and the reason is a NOTE beside the rows, not an error state.
    expect(
      find.textContaining(
        'Names not applied: .DN_02 was written for table 0x11111111 and this '
        'table is 0x93BA3DA5',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('The device did not respond'), findsNothing);
    expect(find.textContaining('is incomplete'), findsNothing);

    await tester.pumpWidget(const SizedBox()); // dispose the auto-refresh timer
  });
}
