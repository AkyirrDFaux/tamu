/// The screenshot of the editor showing a body it holds no source for.
///
/// A golden rather than a desktop capture, because the worker has no display: this renders the
/// real page through the real theme over a fake device that serves the real xmas body, and writes
/// the image. Two host fonts are loaded first (the page asks for a monospace family by name, the
/// surrounding copy for a proportional one), because the test font draws every glyph as a box.
///
/// The row test (`script_body_only_page_test.dart`) is the gate; this is the picture for the eye.
/// Regenerate with: `flutter test --update-goldens test/script_body_only_golden_test.dart`
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/ui/script_editor_page.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/script_body_device.dart';

Future<void> _loadFont(String path, String family) async {
  final file = File(path);
  expect(
    file.existsSync(),
    isTrue,
    reason: 'the screenshot needs a real font on this host: $path',
  );
  await ui.loadFontFromList(file.readAsBytesSync(), fontFamily: family);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the read-only body of a script this phone did not write', (
    tester,
  ) async {
    await _loadFont('/usr/share/fonts/TTF/DejaVuSansMono.ttf', 'monospace');
    await _loadFont('/usr/share/fonts/TTF/DejaVuSans.ttf', 'ScriptShotSans');

    final xmas = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
    installRequestChannel(ScriptBodyDevice('SCR_001', xmas));
    addTearDown(() => installRequestChannel(null));

    await tester.binding.setSurfaceSize(const Size(900, 1500));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final theme = buildTheme();
    await tester.pumpWidget(
      MaterialApp(
        theme: theme.copyWith(
          textTheme: theme.textTheme.apply(fontFamily: 'ScriptShotSans'),
        ),
        home: RepaintBoundary(
          key: const Key('body-only-shot'),
          child: const ScriptEditorPage(
            deviceId: 1,
            fileId: 1,
            name: 'SCR_001',
            loaded: false,
          ),
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    await expectLater(
      find.byKey(const Key('body-only-shot')),
      matchesGoldenFile('goldens/script_body_only.png'),
    );
  });
}
