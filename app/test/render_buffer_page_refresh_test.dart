/// The render buffer page's first load and its refresh: only a buffer with nothing on screen
/// yet draws the full-page loading state, and an autorefresh tick keeps the stack and the
/// preview while the wait shows in the app bar.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/register_client.dart';
import 'package:tamuapp/core/render_client.dart';
import 'package:tamuapp/core/render_stack.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/storage_client.dart';
import 'package:tamuapp/core/types.dart';
import 'package:tamuapp/ui/render_buffer_page.dart';
import 'package:tamuapp/ui/render_stack_model.dart';
import 'package:tamuapp/ui/theme.dart';
import 'package:tamuapp/ui/widgets.dart';

import 'support/block_reads.dart';
import 'support/layout_gate.dart';
import 'support/render_device.dart';
import 'support/render_fixtures.dart';

/// One LED Display block as the register answers it.
class _Display {
  final int instance;
  final int buffer;

  const _Display({required this.instance, required this.buffer});
}

/// A Register client that serves the display block's three fields.
class _FakeRegister extends RegisterClient {
  _FakeRegister({required this.displays}) : super(deviceId: 1);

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
      1 => fieldBytes(
        matrixTypeCode(2, 3),
        [
          for (final word in translateWords(1, 1)) ...uint32ToBytes(word),
        ],
        flags: persistent,
      ),
      2 => fieldBytes(
        DataType.integer.value,
        uint32ToBytes(display.buffer),
        flags: persistent,
      ),
      3 => fieldBytes(
        DataType.filename.value,
        paddedText('LAY_1', 8),
        flags: persistent,
      ),
      _ => null,
    };
  }
}

/// A Storage client holding the layout file.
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

/// A render device whose `List` / `Read` answers can be held in flight, so a test can observe
/// the page while a read is pending.
class _GatedRenderDevice extends RenderDevice {
  bool paused = false;
  final List<Completer<void>> _waiting = [];

  @override
  Future<PacketResponse> renderReply(int cid, List<int> payload) async {
    if (paused && (cid == RenderCid.list || cid == RenderCid.read)) {
      final gate = Completer<void>();
      _waiting.add(gate);
      await gate.future;
    }
    return super.renderReply(cid, payload);
  }

  void resume() {
    paused = false;
    for (final gate in _waiting) {
      if (!gate.isCompleted) gate.complete();
    }
    _waiting.clear();
  }
}

/// Pumps short frames: the reads are real async, and `pumpAndSettle` never settles a page that
/// has a refresh action.
Future<void> _settle(WidgetTester tester) async {
  for (var frame = 0; frame < 40; frame++) {
    await tester.pump(const Duration(milliseconds: 20));
  }
}

/// Wires [device] as the request channel and sets the window every page test pumps at.
void _wire(WidgetTester tester, _GatedRenderDevice device) {
  useWindow(tester, const Size(900, 3200));
  installRequestChannel(device);
  addTearDown(() => installRequestChannel(null));
}

/// The model as the buffers page hands it to the buffer page: `load()` already read the list
/// and the display rows; nothing is open yet.
RenderStackModel _model() => RenderStackModel(
  render: RenderClient(deviceId: 1, capabilities: Capability.render),
  register: _FakeRegister(displays: const [_Display(instance: 0, buffer: 0)]),
  storage: _FakeStorage({'LAY_1': renderLayoutBytes(11, 10)}),
);

Future<void> _pumpPage(WidgetTester tester, RenderStackModel model) async {
  await tester.pumpWidget(
    MaterialApp(
      key: UniqueKey(),
      theme: buildTheme(),
      home: RenderBufferPage(model: model, index: 0),
    ),
  );
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'the initial open, with nothing to keep, draws the loading state and then the stack',
    (tester) async {
      final device = _GatedRenderDevice();
      device.storeBuffer(0, renderPageStack());
      _wire(tester, device);
      final model = _model();
      await model.load();
      expect(model.open, isNull);
      expect(model.displays, isNotEmpty);

      device.paused = true;
      await _pumpPage(tester, model);

      // Nothing is on screen yet, so the first read is the full-page loading state.
      expect(find.text('Reading buffer 0'), findsOneWidget);
      final state = tester.widget<StateMessage>(find.byType(StateMessage));
      expect(state.kind, StateKind.loading);
      expect(find.byKey(const ValueKey('instruction-16')), findsNothing);
      expect(find.byKey(const ValueKey('render-preview')), findsNothing);

      device.resume();
      await _settle(tester);
      expect(find.byType(StateMessage), findsNothing);
      expect(find.text('Reading buffer 0'), findsNothing);
      expect(find.byKey(const ValueKey('instruction-16')), findsOneWidget);
      expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
    },
  );

  testWidgets(
    'an autorefresh tick keeps the stack and the preview while the app bar shows the wait',
    (tester) async {
      final device = _GatedRenderDevice();
      device.storeBuffer(0, renderPageStack());
      _wire(tester, device);
      final model = _model();
      await model.load();
      await _pumpPage(tester, model);
      expect(find.byKey(const ValueKey('instruction-16')), findsOneWidget);
      expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
      expect(find.byType(StateMessage), findsNothing);

      // Hold the next read in flight and change the device's data for it to bring back.
      device.paused = true;
      device.storeBuffer(0, [
        ...renderPageStack(),
        ...renderInstruction(RenderOp.nop, 112, const []),
      ]);

      final refresh = find.byTooltip('Refresh (hold for autorefresh)');
      await tester.longPress(refresh);
      await tester.pumpAndSettle();
      await tester.tap(find.text('2 s'));
      await tester.pumpAndSettle();

      // The tick starts a read; while it is pending the page keeps what it shows.
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(find.byType(StateMessage), findsNothing);
      expect(find.text('Reading buffer 0'), findsNothing);
      expect(find.byKey(const ValueKey('instruction-16')), findsOneWidget);
      expect(find.text('Transform · handle 32'), findsOneWidget);
      expect(find.byKey(const ValueKey('render-preview')), findsOneWidget);
      expect(find.text('Nop · handle 112'), findsNothing);
      // The wait is the app bar's own progress spinner, and the actions stay disabled.
      expect(
        find.descendant(
          of: find.byType(PageAppBar),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IconButton>(find.byKey(const ValueKey('render-save')))
            .onPressed,
        isNull,
      );

      // Once the read completes, the new instruction is what the page shows.
      device.resume();
      await _settle(tester);
      expect(find.byType(StateMessage), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const ValueKey('instruction-16')), findsOneWidget);
      expect(find.text('Nop · handle 112'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(find.byKey(const ValueKey('render-save')))
            .onPressed,
        isNotNull,
      );

      // Stop autorefresh so the page's timer does not outlive the test.
      await tester.longPress(refresh);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Off'));
      await tester.pumpAndSettle();
    },
  );
}
