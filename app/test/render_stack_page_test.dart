/// The render page (`lib/ui/render_stack_page.dart`), driven as a widget over a modelled device.
///
/// The render wire is the REAL client over `RenderDevice` (`test/support/render_device.dart`), so a
/// test that says "one write" measures the request the device model saw, and a refusal is the
/// 5-byte `FLAG_FAIL` the model sends. The register rows and the layout files are faked at the
/// client seam: a display block's four fields and a `LAY_` file are the only other inputs the page
/// has, and the register's own wire is not what this card is about.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/device_db.dart';
import 'package:tamuapp/core/render_client.dart';
import 'package:tamuapp/core/render_stack.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/device_view_page.dart';
import 'package:tamuapp/ui/render_stack_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/block_reads.dart';
import 'support/layout_gate.dart';
import 'support/render_device.dart';
import 'support/render_fixtures.dart';

/// One LED Display block as the register answers it.
class _Display {
  final int instance;
  final int buffer;
  final List<int> offsetWords;
  final String layout;

  const _Display({
    required this.instance,
    required this.buffer,
    this.offsetWords = const [65536, 0, 0, 0, 65536, 0],
    this.layout = 'LAY_1',
  });
}

/// A Register client that serves the display blocks: four fields, the firmware's order.
class _FakeRegister extends RegisterClient {
  _FakeRegister({required super.deviceId, required this.displays});

  final List<_Display> displays;

  @override
  Future<List<({int type, int maxInstance})>?> enumerateBlockTypes() async => [
    (
      type: BlockType.vysiDisplay.value,
      maxInstance: displays
          .map((display) => display.instance)
          .reduce((a, b) => a > b ? a : b),
    ),
  ];

  @override
  Future<({ValueInfo meta, List<int> value})?> readBlockField(
    int blockType,
    int instance,
    int field,
    int key,
  ) async {
    _Display? display;
    for (final candidate in displays) {
      if (candidate.instance == instance) display = candidate;
    }
    if (display == null) return null;
    const persistent = ValueFlags.persistent;
    return switch (field) {
      0 => fieldBytes(DataType.number.value, numberToBytes(100), flags: persistent),
      1 => fieldBytes(
        matrixTypeCode(2, 3),
        [for (final word in display.offsetWords) ...uint32ToBytes(word)],
        flags: persistent,
      ),
      2 => fieldBytes(
        DataType.integer.value,
        uint32ToBytes(display.buffer),
        flags: persistent,
      ),
      3 => fieldBytes(
        DataType.filename.value,
        paddedText(display.layout, 8),
        flags: persistent,
      ),
      _ => null,
    };
  }
}

/// A Storage client holding the layout files.
class _FakeStorage extends StorageClient {
  _FakeStorage(this.files) : super(deviceId: 1);

  final Map<String, List<int>> files;

  @override
  Future<FileRead> readFileWhole(
    String name, {
    int? size,
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final bytes = files[name];
    if (bytes == null) return FileRead(name: name, fault: FileReadFault.absent);
    return FileRead(name: name, bytes: bytes);
  }
}

/// The device model, with one verb made to refuse - which is how a device states a handle that
/// does not exist.
class _RefusingDevice extends RenderDevice {
  _RefusingDevice({required this.refusePull});

  final bool refusePull;

  @override
  Future<PacketResponse> renderReply(int cid, List<int> payload) async {
    if (refusePull && cid == RenderCid.pull) {
      renderRequests.add((cid: cid, payload: [...payload]));
      return renderRefused(RenderReason.handleUnknown, handle: 999);
    }
    return super.renderReply(cid, payload);
  }
}

/// Pumps the page over a device model and settles its reads.
Future<RenderDevice> _pump(
  WidgetTester tester, {
  required List<_Display> displays,
  required Map<int, List<int>> buffers,
  Map<String, List<int>>? files,
  bool hasRenderService = true,
  RenderDevice? device,
  Size size = const Size(900, 3200),
}) async {
  useWindow(tester, size);
  final bus = device ?? RenderDevice();
  for (final entry in buffers.entries) {
    bus.storeBuffer(entry.key, entry.value);
  }
  installRequestChannel(bus);
  addTearDown(() => installRequestChannel(null));
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(),
      home: RenderStackPage(
        deviceId: 1,
        hasRenderService: hasRenderService,
        isConnected: () => true,
        renderFactory: (_) => RenderClient(
          deviceId: 1,
          capabilities: hasRenderService ? Capability.render : 0,
        ),
        registerFactory: (_) => _FakeRegister(deviceId: 1, displays: displays),
        storageFactory: (_) =>
            _FakeStorage(files ?? {'LAY_1': renderLayoutBytes(11, 10)}),
      ),
    ),
  );
  await _settle(tester);
  return bus;
}

/// Pumps short frames: the page's reads are real async, and `pumpAndSettle` never settles a page
/// that has a refresh action.
Future<void> _settle(WidgetTester tester) async {
  for (var frame = 0; frame < 14; frame++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// Opens buffer 0 from the buffers list.
Future<void> _openBufferZero(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('render-buffer-0')));
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'the page decodes a stack into handles, opcode names and operands with '
    'meaning',
    (tester) async {
      await _pump(
        tester,
        displays: const [_Display(instance: 0, buffer: 0)],
        buffers: {0: renderPageStack()},
      );
      expect(tester.takeException(), isNull);
      // The buffers list marks the buffer as drawn, by the display's own name.
      expect(find.text('drawn by LED Display'), findsOneWidget);
      expect(find.text('no display uses this buffer'), findsNothing);

      await _openBufferZero(tester);
      expect(tester.takeException(), isNull);
      // Each instruction is its handle and its opcode name...
      expect(find.text('handle 16 · ResetMask'), findsOneWidget);
      expect(find.text('handle 32 · Transform'), findsOneWidget);
      expect(find.text('handle 48 · Rect'), findsOneWidget);
      expect(find.text('handle 64 · Fill'), findsOneWidget);
      // ...and one line per operand, with the meaning rather than the packed word.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('operand-32-2')),
          matching: find.text('translation x'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('operand-32-2')),
          matching: find.text('2'),
        ),
        findsOneWidget,
      );
      // The file the index maps to is stated beside the buffer. `SectionLabel` upper-cases.
      expect(find.text('OPEN BUFFER'), findsOneWidget);
      expect(find.textContaining('.RD_00 · 80 byte(s)'), findsOneWidget);
    },
  );

  testWidgets('a mask\'s mode is shown as its word, not as its number', (
    tester,
  ) async {
    await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    final row = find.byKey(const ValueKey('operand-48-0'));
    expect(
      find.descendant(of: row, matching: find.text('Replace')),
      findsOneWidget,
    );
    // The word, and not the number it stands for: `0` is nowhere in the mode row.
    expect(find.descendant(of: row, matching: find.text('0')), findsNothing);
    expect(find.descendant(of: row, matching: find.text('mode')), findsOneWidget);
  });

  testWidgets('a colour operand is shown as a swatch with its channels', (
    tester,
  ) async {
    await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    final row = find.byKey(const ValueKey('operand-64-0'));
    expect(
      find.descendant(of: row, matching: find.text('R 220, G 40, B 40, A 255')),
      findsOneWidget,
    );
    // The swatch is a painted box in the operand's own row, in the colour's channels.
    final swatch = tester.widgetList<Container>(
      find.descendant(of: row, matching: find.byType(Container)),
    );
    expect(swatch, isNotEmpty);
    expect(
      (swatch.first.decoration! as BoxDecoration).color,
      const Color(0xFFDC2828),
    );
  });

  testWidgets('an edit sends one write for one word, and the reply updates the '
      'row', (tester) async {
    final bus = await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    // Rect's `w` was 4; write 7.
    await tester.tap(find.byKey(const ValueKey('operand-48-2')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('render-word-field')), '7');
    await tester.tap(find.text('Write word'));
    await _settle(tester);

    // ONE write reached the device, for ONE word, at Rect's third operand word.
    final writes = bus.renderRequests
        .where((request) => request.cid == RenderCid.write)
        .toList();
    expect(writes.length, 1, reason: 'one word, one write');
    expect(writes.single.payload[1] | (writes.single.payload[2] << 8), 44);
    expect(writes.single.payload[3] | (writes.single.payload[4] << 8), 4);
    // The device holds the new word at Rect's third operand word (byte 44).
    final word =
        bus.buffers[0]![44] |
        (bus.buffers[0]![45] << 8) |
        (bus.buffers[0]![46] << 16) |
        (bus.buffers[0]![47] << 24);
    expect(word, fixedWord(7));
    // ...and the row shows what the device answered, not what was typed.
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('operand-48-2')),
        matching: find.text('7'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a device refusal is shown verbatim, with its handle and offset', (
    tester,
  ) async {
    await _pump(
      tester,
      device: _RefusingDevice(refusePull: true),
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    await tester.tap(find.byKey(const ValueKey('pull-16')));
    await _settle(tester);
    // The device's own sentence, not "failed": its reason word, its handle and the buffer.
    expect(
      find.text('refused: handle 999 does not exist in buffer 0'),
      findsOneWidget,
    );
  });

  testWidgets('push behind a handle shows the new handle the device answered', (
    tester,
  ) async {
    final bus = await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    await tester.tap(find.byKey(const ValueKey('render-push')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('render-push-behind')), '16');
    await tester.tap(find.text('Push'));
    await _settle(tester);

    expect(bus.pushes.single.behind, 16);
    expect(bus.pushes.single.handle, 112, reason: 'the model allocates 96 + 16');
    expect(
      find.text(
        'pushed Nop behind handle 16 - the device answered handle 112',
      ),
      findsOneWidget,
    );
    // And the new instruction is in the list, at the handle the device answered.
    expect(find.text('handle 112 · Nop'), findsOneWidget);
  });

  testWidgets('a buffer that fails to decode says which instruction and why', (
    tester,
  ) async {
    await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {
        0: [...renderInstruction(RenderOp.resetMask, 16, const []), 0x99, 0, 32, 0],
      },
    );
    await _openBufferZero(tester);
    expect(
      find.text(
        'UnknownOpcode at instruction 1 (byte 4): the opcode 0x99 is not one '
        'the render service describes',
      ),
      findsOneWidget,
    );
    expect(find.text('The buffer is refused by the decoder'), findsOneWidget);
  });

  testWidgets('a device without the render service says so once and does not '
      'offer the page', (tester) async {
    await _pump(
      tester,
      displays: const [],
      buffers: const {},
      hasRenderService: false,
    );
    expect(find.text(renderServiceAbsenceText), findsOneWidget);
    expect(find.text('No render service'), findsOneWidget);

    // The Device view offers no Render tile for a device that does not state the service.
    useWindow(tester, const Size(900, 1600));
    installRequestChannel(RenderDevice());
    addTearDown(() => installRequestChannel(null));
    final db = DeviceDatabase.forTest()..linkIsUpOverride = false;
    db.seedDeviceForTest(
      DeviceEntry(id: 2)
        ..name = 'DAS Alpha'
        ..type = DeviceType.dualAnalogSensor
        ..capabilities = Capability.appInterface | Capability.scripts,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: DeviceViewPage(deviceId: 2, database: db, isConnected: () => true),
      ),
    );
    await _settle(tester);
    expect(find.text('Render'), findsNothing);
    expect(find.text('Scripts'), findsOneWidget);
  });

  testWidgets('three displays on one buffer draw one compound preview, and each '
      'placement uses its own Offset', (tester) async {
    await _pump(
      tester,
      displays: const [
        _Display(instance: 0, buffer: 0),
        _Display(
          instance: 1,
          buffer: 0,
          offsetWords: [65536, 0, 11 * 65536, 0, 65536, 0],
        ),
        _Display(
          instance: 2,
          buffer: 0,
          offsetWords: [65536, 0, 0, 0, 65536, 10 * 65536],
        ),
      ],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    // One picture, not one panel per display.
    expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
    expect(find.textContaining('22 x 20 cells'), findsOneWidget);
    expect(find.textContaining('3 display(s)'), findsOneWidget);
    // Each placement is its own Offset's.
    expect(find.textContaining('Offset (0, 0)'), findsOneWidget);
    expect(find.textContaining('Offset (11, 0)'), findsOneWidget);
    expect(find.textContaining('Offset (0, 10)'), findsOneWidget);
  });

  testWidgets('a preview whose layout disagrees with the buffer\'s size is '
      'refused by name and contributes nothing', (tester) async {
    await _pump(
      tester,
      displays: const [
        _Display(instance: 0, buffer: 0),
        _Display(
          instance: 1,
          buffer: 0,
          offsetWords: [65536, 0, 11 * 65536, 0, 65536, 0],
        ),
        _Display(
          instance: 2,
          buffer: 0,
          layout: 'LAY_4',
          offsetWords: [65536, 0, 22 * 65536, 0, 65536, 0],
        ),
      ],
      buffers: {0: renderPageStack()},
      files: {
        'LAY_1': renderLayoutBytes(11, 10),
        'LAY_4': renderLayoutBytes(4, 4),
      },
    );
    await _openBufferZero(tester);
    expect(find.text('Refused displays'), findsOneWidget);
    expect(
      find.text(
        'LED Display 2 is refused: its layout is 4x4 and the buffer is 11x10 '
        'pixels',
      ),
      findsOneWidget,
    );
    // Two panels contribute; the picture is their union, not the refused one's.
    expect(find.textContaining('2 display(s)'), findsOneWidget);
    expect(find.textContaining('22 x 10 cells'), findsOneWidget);
  });

  testWidgets('a buffer no display names says so once', (tester) async {
    await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: -1)],
      buffers: {0: renderPageStack()},
    );
    // The list marks it as unused, once.
    expect(find.text('no display uses this buffer'), findsOneWidget);
    await _openBufferZero(tester);
    expect(
      find.text('No display names buffer 0, so nothing draws it.'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('render-preview')), findsNothing);
  });

  testWidgets('the page lays out on a phone held either way', (tester) async {
    for (final size in bothOrientations) {
      await _pump(
        tester,
        size: size,
        displays: const [
          _Display(instance: 0, buffer: 0),
          _Display(
            instance: 1,
            buffer: 0,
            offsetWords: [65536, 0, 11 * 65536, 0, 65536, 0],
          ),
        ],
        buffers: {0: renderPageStack()},
      );
      await _openBufferZero(tester);
      expect(
        tester.takeException(),
        isNull,
        reason: 'the page overflows at ${sizeName(size)}',
      );
    }
  });
}
