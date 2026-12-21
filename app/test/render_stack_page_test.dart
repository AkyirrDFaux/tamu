/// The render pages (`lib/ui/render_buffers_page.dart` and `lib/ui/render_buffer_page.dart`),
/// driven as widgets over a modelled device.
///
/// The render wire is the REAL client over `RenderDevice` (`test/support/render_device.dart`), so a
/// test that says "one write" measures the request the device model saw, and a refusal is the
/// 5-byte `FLAG_FAIL` the model sends. The register rows and the layout files are faked at the
/// client seam: a display block's four fields and a `LAY_` file are the only other inputs the
/// pages have, and the register's own wire is not what this card is about.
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
import 'package:tamuapp/ui/render_buffer_layout.dart';
import 'package:tamuapp/ui/render_buffer_page.dart';
import 'package:tamuapp/ui/render_buffers_page.dart';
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
  Future<List<({int type, int maxInstance})>?> enumerateBlockTypes() async {
    if (displays.isEmpty) return const [];
    return [
      (
        type: BlockType.vysiDisplay.value,
        maxInstance: displays
            .map((display) => display.instance)
            .reduce((a, b) => a > b ? a : b),
      ),
    ];
  }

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
/// does not exist, or a buffer it will not allocate.
class _RefusingDevice extends RenderDevice {
  _RefusingDevice({this.refusePull = false, this.refuseCreate = false});

  final bool refusePull;
  final bool refuseCreate;

  @override
  Future<PacketResponse> renderReply(int cid, List<int> payload) async {
    if (refusePull && cid == RenderCid.pull) {
      renderRequests.add((cid: cid, payload: [...payload]));
      return renderRefused(RenderReason.handleUnknown, handle: 999);
    }
    if (refuseCreate && cid == RenderCid.create) {
      renderRequests.add((cid: cid, payload: [...payload]));
      return renderRefused(RenderReason.noBufferFree, arg: payload[0]);
    }
    return super.renderReply(cid, payload);
  }
}

/// Pumps the buffers page over a device model and settles its reads.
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
      key: UniqueKey(),
      theme: buildTheme(),
      home: RenderBuffersPage(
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

/// Pumps short frames: the pages' reads are real async, the push has a route transition, and
/// `pumpAndSettle` never settles a page that has a refresh action.
Future<void> _settle(WidgetTester tester) async {
  for (var frame = 0; frame < 40; frame++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// Opens buffer 0 from the buffers list: its own page is pushed.
Future<void> _openBufferZero(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('render-buffer-0')));
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ---- the buffers page and its split --------------------------------------------------------

  testWidgets(
    'opening the render service shows the buffer list, and tapping a buffer pushes its own page',
    (tester) async {
      await _pump(
        tester,
        displays: const [_Display(instance: 0, buffer: 0)],
        buffers: {0: renderPageStack()},
      );
      expect(tester.takeException(), isNull);
      // The list is what the device reports: index, length, count, file, display.
      expect(find.text('BUFFERS'), findsOneWidget);
      expect(find.text('Buffer 0'), findsOneWidget);
      expect(find.text('80 byte(s)'), findsOneWidget);
      expect(find.text('6 instruction(s)'), findsOneWidget);
      expect(find.text('.RD_00'), findsOneWidget);
      expect(find.text('drawn by LED Display'), findsOneWidget);
      // The stack is not expanded inline: no instruction entry and no buffer page yet.
      expect(find.byType(RenderBufferPage), findsNothing);
      expect(find.byKey(const ValueKey('instruction-16')), findsNothing);
      expect(find.byKey(const ValueKey('render-preview')), findsNothing);

      // Tapping the buffer pushes its own page: a route with the stack.
      await _openBufferZero(tester);
      expect(tester.takeException(), isNull);
      expect(find.byType(RenderBufferPage), findsOneWidget);
      expect(find.byKey(const ValueKey('instruction-16')), findsOneWidget);
      expect(find.text('Transform · handle 32'), findsOneWidget);
      // The buffers list is the page underneath, not the page on screen.
      expect(find.text('BUFFERS'), findsNothing);
    },
  );

  testWidgets(
    'a device with no buffers offers Create, and create 0 shows the empty buffer the device answers',
    (tester) async {
      final bus = await _pump(
        tester,
        displays: const [_Display(instance: 0, buffer: -1)],
        buffers: const {},
      );
      expect(tester.takeException(), isNull);
      expect(find.text('0 buffer(s) the device holds; a buffer is addressed by '
          'index, the same number a display block names.'), findsOneWidget);
      expect(
        find.textContaining('The device lists no render buffer.'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('render-empty-create')), findsOneWidget);
      expect(find.text('Buffer 0'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('render-empty-create')));
      await _settle(tester);
      // Create 0 reached the device, and the list is what List now answers.
      expect(
        bus.renderRequests
            .where((request) => request.cid == RenderCid.create)
            .map((request) => request.payload)
            .toList(),
        [
          [0],
        ],
      );
      expect(find.text('Buffer 0'), findsOneWidget);
      expect(find.text('0 byte(s)'), findsOneWidget);
      expect(find.text('0 instruction(s)'), findsOneWidget);
      expect(find.textContaining('The device lists no render buffer.'), findsNothing);

      // Opening the newly created buffer shows the empty stack the device answered.
      await _openBufferZero(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('The buffer holds no instruction.'), findsOneWidget);
      expect(find.text('.RD_00 · 0 byte(s) · 0 instruction(s)'), findsOneWidget);
      expect(find.byKey(const ValueKey('render-push')), findsOneWidget);
    },
  );

  testWidgets(
    'a refused Create is shown in the device\'s own words and the list is unchanged',
    (tester) async {
      final bus = await _pump(
        tester,
        device: _RefusingDevice(refuseCreate: true),
        displays: const [_Display(instance: 0, buffer: 0)],
        buffers: {0: renderPageStack()},
      );
      // The app bar Create allocates the first free index (1), and the device refuses it.
      await tester.tap(find.byKey(const ValueKey('render-create')));
      await _settle(tester);
      expect(
        bus.renderRequests
            .where((request) => request.cid == RenderCid.create)
            .single
            .payload,
        [1],
      );
      // The device's own sentence, verbatim, in the page's notice.
      expect(
        find.text(
          'refused: no buffer is free (4 buffers exist and index 1 is not one '
          'of them)',
        ),
        findsOneWidget,
      );
      // The list never changed speculatively: buffer 1 is not there, buffer 0 still is.
      expect(find.text('Buffer 1'), findsNothing);
      expect(find.byKey(const ValueKey('render-buffer-1')), findsNothing);
      expect(find.text('Buffer 0'), findsOneWidget);
    },
  );

  testWidgets('Delete removes the buffer from the list', (tester) async {
    final bus = await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack(), 1: renderPageStack()},
    );
    expect(find.text('Buffer 1'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('render-delete-1')));
    await _settle(tester);
    expect(
      bus.renderRequests
          .where((request) => request.cid == RenderCid.delete)
          .single
          .payload,
      [1],
    );
    expect(find.text('Buffer 1'), findsNothing);
    expect(find.byKey(const ValueKey('render-buffer-1')), findsNothing);
    expect(bus.buffers.containsKey(1), isFalse);
    expect(find.text('Buffer 0'), findsOneWidget);
  });

  // ---- the buffer page: entries and their operations -----------------------------------------

  testWidgets(
    'the page decodes a stack into handles, opcode names and operands with '
    'meaning',
    (tester) async {
      await _pump(
        tester,
        displays: const [_Display(instance: 0, buffer: 0)],
        buffers: {0: renderPageStack()},
      );
      await _openBufferZero(tester);
      expect(tester.takeException(), isNull);
      // Each instruction is its handle and its opcode name...
      expect(find.text('ResetMask · handle 16'), findsOneWidget);
      expect(find.text('Transform · handle 32'), findsOneWidget);
      expect(find.text('Rect · handle 48'), findsOneWidget);
      expect(find.text('Fill · handle 64'), findsOneWidget);
      // ...the secondary line written out: byte, opcode code, operand word count...
      expect(find.text('byte 4 · opcode 0x01 · 6 words'), findsOneWidget);
      expect(find.text('byte 32 · opcode 0x11 · 4 words'), findsOneWidget);
      // ...and one pair per operand, named by the opcode rather than by its word index.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('operand-32-2')),
          matching: find.text('tx'),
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
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('operand-48-2')),
          matching: find.text('width'),
        ),
        findsOneWidget,
      );
      // The repeated `word N` chip suffix is gone from the entry.
      expect(find.text('word 1'), findsNothing);
      expect(find.text('word 3'), findsNothing);
      // The buffer's file and counts are stated on its page.
      expect(find.text('INSTRUCTIONS'), findsOneWidget);
      expect(find.textContaining('.RD_00 · 80 byte(s)'), findsOneWidget);
      expect(find.text('Buffer 0'), findsOneWidget); // the page's own title
    },
  );

  testWidgets('each instruction entry carries its operations on the right side '
      '(edit word, push behind, pull)', (tester) async {
    final bus = await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    expect(tester.takeException(), isNull);

    // One wide entry per instruction, in handle order, taking the stack pane's width.
    final stackRect = tester.getRect(
      find.byKey(RenderBufferLayout.stackPaneKey),
    );
    final entryRect = tester.getRect(
      find.byKey(const ValueKey('instruction-32')),
    );
    expect(
      entryRect.width,
      greaterThanOrEqualTo(stackRect.width - Insets.page.horizontal),
      reason: 'an entry takes the stack pane width',
    );
    final above = tester.getRect(find.byKey(const ValueKey('instruction-16')));
    final below = tester.getRect(find.byKey(const ValueKey('instruction-32')));
    expect(below.top, greaterThanOrEqualTo(above.bottom));

    // Every operation is a button on the RIGHT side of the instruction's own entry.
    for (final handle in [16, 32, 48, 64, 80, 96]) {
      final entry = find.byKey(ValueKey('instruction-$handle'));
      for (final prefix in ['edit', 'push', 'pull']) {
        final button = find.byKey(ValueKey('$prefix-$handle'));
        expect(
          find.descendant(of: entry, matching: button),
          findsOneWidget,
          reason: '$prefix-$handle lives on its own entry',
        );
        if (prefix == 'edit' && handle == 16) continue; // ResetMask has no operand
        final rect = tester.getRect(button);
        expect(
          rect.center.dx,
          greaterThan(tester.getRect(entry).center.dx),
          reason: '$prefix-$handle is on the right side',
        );
      }
    }

    // Edit word: open the dialog from Transform's entry, write its first word.
    await tester.tap(find.byKey(const ValueKey('edit-32')));
    await tester.pump();
    expect(find.byKey(const ValueKey('render-word-pick')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('render-word-field')), '1');
    await tester.tap(find.text('Write word'));
    await _settle(tester);
    final writes = bus.renderRequests
        .where((request) => request.cid == RenderCid.write)
        .toList();
    expect(writes.length, 1, reason: 'one operand word, one write');
    expect(writes.single.payload[0], 0);

    // Push behind: the dialog opens from the entry with this handle already behind.
    await tester.tap(find.byKey(const ValueKey('push-32')));
    await _settle(tester);
    expect(find.text('Push an instruction behind handle 32'), findsOneWidget);
    await tester.tap(find.text('Push'));
    await _settle(tester);
    expect(bus.pushes.single.behind, 32);
    expect(find.text('Nop · handle 112'), findsOneWidget);

    // Pull: the button on handle 16's own entry pulls that handle.
    await tester.tap(find.byKey(const ValueKey('pull-16')));
    await _settle(tester);
    expect(
      bus.renderRequests
          .where((request) => request.cid == RenderCid.pull)
          .single
          .payload,
      [0, 16, 0],
    );
    expect(find.byKey(const ValueKey('instruction-16')), findsNothing);
  });

  testWidgets('a Transform entry shows its six words as two rows of three cells', (
    tester,
  ) async {
    await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    expect(tester.takeException(), isNull);
    final row0 = find.byKey(const ValueKey('matrix-32-0'));
    final row1 = find.byKey(const ValueKey('matrix-32-1'));
    expect(row0, findsOneWidget);
    expect(row1, findsOneWidget);
    // Row 1 holds m00, m01, tx; row 2 holds m10, m11, ty.
    for (final word in [0, 1, 2]) {
      expect(
        find.descendant(
          of: row0,
          matching: find.byKey(ValueKey('operand-32-$word')),
        ),
        findsOneWidget,
      );
    }
    for (final word in [3, 4, 5]) {
      expect(
        find.descendant(
          of: row1,
          matching: find.byKey(ValueKey('operand-32-$word')),
        ),
        findsOneWidget,
      );
    }
    expect(
      find.descendant(of: row0, matching: find.text('m00')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row0, matching: find.text('tx')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row1, matching: find.text('m11')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row1, matching: find.text('ty')),
      findsOneWidget,
    );
    // The cells of a row share a top edge; the second row sits below the first.
    final m00 = tester.getTopLeft(find.byKey(const ValueKey('operand-32-0')));
    final m01 = tester.getTopLeft(find.byKey(const ValueKey('operand-32-1')));
    final tx = tester.getTopLeft(find.byKey(const ValueKey('operand-32-2')));
    final m10 = tester.getTopLeft(find.byKey(const ValueKey('operand-32-3')));
    expect(m01.dy, m00.dy);
    expect(tx.dy, m00.dy);
    expect(m10.dy, greaterThan(m00.dy));
  });

  testWidgets('the edit dialog names the word by its name and its 0-based index and byte', (
    tester,
  ) async {
    await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    await _openBufferZero(tester);
    // Rect's width is word 2 (0-based) of 4, at byte 44 of the buffer.
    await tester.tap(find.byKey(const ValueKey('operand-48-2')));
    await tester.pump();
    expect(
      find.textContaining('width - word 2 of 4, at byte 44.'),
      findsOneWidget,
    );
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey('render-word-field')),
    );
    expect(field.decoration?.labelText, 'width');
    expect(
      find.textContaining('`@r<index>.<handle>.<word>`'),
      findsOneWidget,
    );
    // The picker reads `name = value` with the new names.
    final picker = tester.widget<DropdownButton<int>>(
      find.byKey(const ValueKey('render-word-pick')),
    );
    expect(
      [
        for (final item in picker.items!)
          (item.child as Text).data,
      ],
      ['mode = Replace', 'edge = 0', 'width = 4', 'height = 4'],
    );
  });

  testWidgets('the refresh button carries the autorefresh menu, and an interval re-reads the buffer', (
    tester,
  ) async {
    final bus = await _pump(
      tester,
      displays: const [_Display(instance: 0, buffer: 0)],
      buffers: {0: renderPageStack()},
    );
    // The buffers list keeps today's behaviour: it has no autorefresh refresh action.
    expect(find.byTooltip('Refresh (hold for autorefresh)'), findsNothing);

    await _openBufferZero(tester);
    expect(tester.takeException(), isNull);
    final refresh = find.byTooltip('Refresh (hold for autorefresh)');
    expect(refresh, findsOneWidget);
    int reads() =>
        bus.renderRequests.where((r) => r.cid == RenderCid.read).length;

    // Long-press opens the standard autorefresh menu.
    await tester.longPress(refresh);
    await tester.pumpAndSettle();
    expect(find.text('Autorefresh'), findsOneWidget);
    for (final label in ['Off', '0.5 s', '1 s', '2 s', '5 s', '10 s']) {
      expect(find.text(label), findsOneWidget);
    }

    // Picking 2 s starts the timer; each tick re-reads the buffer.
    await tester.tap(find.text('2 s'));
    await tester.pumpAndSettle();
    final before = reads();
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    final afterFirstTick = reads();
    expect(afterFirstTick, greaterThan(before));
    await tester.pump(const Duration(seconds: 2));
    await _settle(tester);
    expect(reads(), greaterThan(afterFirstTick));

    // Off stops it: no further reads.
    final beforeOff = reads();
    await tester.longPress(refresh);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Off'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    await _settle(tester);
    expect(reads(), beforeOff);
  });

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
    // The word, and not the number it stands for: `0` is nowhere in the mode chip.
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
    // The swatch is a painted box in the operand's own chip, in the colour's channels.
    final boxes = tester.widgetList<Container>(
      find.descendant(of: row, matching: find.byType(Container)),
    );
    final swatch = boxes.where((box) {
      final decoration = box.decoration;
      return decoration is BoxDecoration &&
          decoration.color == const Color(0xFFDC2828);
    });
    expect(swatch, isNotEmpty);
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
    await tester.tap(find.byKey(const ValueKey('push-32')));
    await _settle(tester);
    await tester.enterText(
      find.byKey(const ValueKey('render-push-behind')),
      '16',
    );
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
    expect(find.text('Nop · handle 112'), findsOneWidget);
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
    expect(find.byKey(const ValueKey('render-empty-create')), findsNothing);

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

  // ---- the compound preview and its placement ------------------------------------------------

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

  testWidgets(
    'the preview sits beside the stack on a wide screen and in the upper portion on a tall one, '
    'where it toggles',
    (tester) async {
      // WIDE: landscape puts the preview beside the stack, both panes visible at once.
      await _pump(
        tester,
        size: const Size(900, 600),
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
      expect(tester.takeException(), isNull);
      expect(find.byKey(RenderBufferLayout.besideKey), findsOneWidget);
      expect(find.byKey(RenderBufferLayout.aboveKey), findsNothing);
      expect(find.byKey(RenderBufferLayout.toggleKey), findsNothing);
      final wideStack = tester.getRect(
        find.byKey(RenderBufferLayout.stackPaneKey),
      );
      final widePreview = tester.getRect(
        find.byKey(RenderBufferLayout.previewPaneKey),
      );
      expect(
        widePreview.left,
        greaterThanOrEqualTo(wideStack.right - 0.5),
        reason: 'verdict: side-by-side (preview left ${widePreview.left}, '
            'stack right ${wideStack.right})',
      );
      expect((widePreview.top - wideStack.top).abs(), lessThan(1.0));
      expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
      // ignore: avoid_print
      print(
        'MEASURE layout 900x600 (wide): verdict=side-by-side '
        'stack=${wideStack.width.toStringAsFixed(0)}x'
        '${wideStack.height.toStringAsFixed(0)} '
        'preview=${widePreview.width.toStringAsFixed(0)}x'
        '${widePreview.height.toStringAsFixed(0)} '
        'stackRight=${wideStack.right.toStringAsFixed(0)} '
        'previewLeft=${widePreview.left.toStringAsFixed(0)} toggle=absent',
      );

      // TALL: portrait puts the preview in the upper portion, toggleable.
      await _pump(
        tester,
        size: const Size(360, 640),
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
      expect(tester.takeException(), isNull);
      expect(find.byKey(RenderBufferLayout.aboveKey), findsOneWidget);
      expect(find.byKey(RenderBufferLayout.besideKey), findsNothing);
      expect(find.byKey(RenderBufferLayout.toggleKey), findsOneWidget);
      final tallPreview = tester.getRect(
        find.byKey(RenderBufferLayout.previewPaneKey),
      );
      final tallStack = tester.getRect(
        find.byKey(RenderBufferLayout.stackPaneKey),
      );
      expect(
        tallPreview.bottom,
        lessThanOrEqualTo(tallStack.top + 0.5),
        reason: 'verdict: upper portion (preview bottom ${tallPreview.bottom}, '
            'stack top ${tallStack.top})',
      );
      expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
      final stackHeightExpanded = tallStack.height;
      // ignore: avoid_print
      print(
        'MEASURE layout 360x640 (tall): verdict=upper-toggleable '
        'preview=${tallPreview.width.toStringAsFixed(0)}x'
        '${tallPreview.height.toStringAsFixed(0)} '
        'previewBottom=${tallPreview.bottom.toStringAsFixed(0)} '
        'stackTop=${tallStack.top.toStringAsFixed(0)} '
        'stackHeight=${stackHeightExpanded.toStringAsFixed(0)} '
        'toggle=present',
      );

      // Collapsing hands the preview's height back to the stack.
      await tester.tap(find.byKey(RenderBufferLayout.toggleKey));
      await tester.pump();
      expect(find.byKey(const ValueKey('render-preview')), findsNothing);
      expect(find.byKey(RenderBufferLayout.previewPaneKey), findsNothing);
      expect(find.byKey(const ValueKey('instruction-16')), findsOneWidget);
      final stackHeightCollapsed = tester
          .getRect(find.byKey(RenderBufferLayout.stackPaneKey))
          .height;
      expect(
        stackHeightCollapsed,
        greaterThan(stackHeightExpanded),
        reason: 'collapsed preview gives its height to the stack',
      );
      // ignore: avoid_print
      print(
        'MEASURE layout 360x640 (tall): toggled collapsed '
        'stackHeight=${stackHeightCollapsed.toStringAsFixed(0)} '
        '(was ${stackHeightExpanded.toStringAsFixed(0)}), preview absent',
      );
      expect(tester.takeException(), isNull);

      // Expanding again brings the picture back.
      await tester.tap(find.byKey(RenderBufferLayout.toggleKey));
      await tester.pump();
      expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
    },
  );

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
