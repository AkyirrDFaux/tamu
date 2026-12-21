/// The screenshot of the symbolic view over its text, as the app draws it.
///
/// A golden rather than a desktop capture, because the worker has no display: this renders the
/// real widgets through the real theme and writes the image. Two host fonts are loaded first (the
/// pane asks for a monospace family by name, the surrounding copy for a proportional one), because
/// the test font draws every glyph as a box.
///
/// Regenerate with: `flutter test --update-goldens test/script_symbolic_view_golden_test.dart`
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_symbolic.dart';
import 'package:tamuapp/ui/script_symbolic_view.dart';
import 'package:tamuapp/ui/script_text_editor.dart';
import 'package:tamuapp/ui/script_widgets.dart';
import 'package:tamuapp/ui/theme.dart';

const String document =
    '// The ramp: four steps up, then back down.\n'
    'const number LIMIT = 3\n'
    'number level = 0\n'
    'lux := @Display.Brightness\n'
    '\n'
    'if (level > LIMIT):\n'
    '\tlevel = level + 1\n'
    'else:\n'
    '\tlevel = 0\n'
    '\n'
    'level = 3\n';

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
  testWidgets('the symbolic rows over the text they project', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _loadFont('/usr/share/fonts/TTF/DejaVuSansMono.ttf', 'monospace');
    await _loadFont('/usr/share/fonts/TTF/DejaVuSans.ttf', 'ScriptShotSans');

    final parsed = ScriptSymbolicDocument.parse(document);
    expect(parsed.ok, isTrue, reason: parsed.refusal);

    await tester.binding.setSurfaceSize(const Size(900, 760));
    final theme = buildTheme();
    await tester.pumpWidget(
      MaterialApp(
        theme: theme.copyWith(
          textTheme: theme.textTheme.apply(fontFamily: 'ScriptShotSans'),
        ),
        home: Scaffold(
          backgroundColor: kSurfaceAlt,
          body: Center(
            child: RepaintBoundary(
              key: const Key('symbolic-shot'),
              child: SizedBox(
                width: 820,
                child: Padding(
                  padding: Insets.cardBody,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const ScriptCardHeading(
                        'Text',
                        icon: Icons.code,
                        count: '206 chars · 11 lines',
                      ),
                      const SizedBox(height: Spacing.sm),
                      ScriptSymbolicView(
                        document: parsed,
                        onApplied: (_) {},
                        maxHeight: 290,
                      ),
                      const SizedBox(height: Spacing.md),
                      ScriptTextEditor(
                        controller: ScriptHighlightingController(
                          text: document,
                        ),
                        maxHeight: 260,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await expectLater(
      find.byKey(const Key('symbolic-shot')),
      matchesGoldenFile('goldens/script_symbolic_view.png'),
    );
  });
}
