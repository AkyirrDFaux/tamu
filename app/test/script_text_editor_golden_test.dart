/// The screenshot the card asks for: the text pane, as the app draws it.
///
/// A golden rather than a desktop capture, because the worker has no display: this renders the
/// real widget through the real theme and writes the image. The test font would draw every glyph as
/// a box, so two host fonts are loaded first - a monospace one the pane asks for by name and a
/// proportional one for the surrounding copy - which makes the picture readable rather than
/// legible-to-a-machine-only.
///
/// Regenerate with: `flutter test --update-goldens test/script_text_editor_golden_test.dart`
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_highlight.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/ui/script_text_editor.dart';
import 'package:tamuapp/ui/script_widgets.dart';
import 'package:tamuapp/ui/theme.dart';

/// The document in the picture: declarations, a tab-indented loop, a trailing comment, and ONE
/// fault - the leading zero `007`, which the lexer refuses by name (`SCRIPT_PARSE_MALFORMED_NUMBER`).
const String document =
    '// A ramp: four steps up, then back down.\n'
    'const number step = 0.25\n'
    'number level = 0.0\n'
    'index i = 0\n'
    'while (i < 4):\n'
    '\tlevel = level + step // one tab is one level\n'
    '\ti = i + 1\n'
    'end\n'
    'level = level + 007\n';

Future<void> _loadFont(String path, String family) async {
  final file = File(path);
  expect(
    file.existsSync(),
    isTrue,
    reason: 'the screenshot needs a real font on this host: $path',
  );
  final bytes = file.readAsBytesSync();
  await ui.loadFontFromList(bytes, fontFamily: family);
}

void main() {
  testWidgets('the text pane, with a fault underlined', (tester) async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _loadFont('/usr/share/fonts/TTF/DejaVuSansMono.ttf', 'monospace');
    await _loadFont('/usr/share/fonts/TTF/DejaVuSans.ttf', 'ScriptShotSans');

    final compile = compileScriptDocument(document);
    final spans = scriptHighlightSpans(document);
    final placed = scriptDiagnosticSpans(
      document,
      compile.diagnostics,
      spans: spans,
    );
    expect(
      placed.map((p) => p.diagnostic.name),
      contains('SCRIPT_PARSE_MALFORMED_NUMBER'),
    );

    // The surface the shot is taken on: the page's card colour and inset, the pane, and the
    // diagnostics under it - exactly what `_textCard` stacks.
    await tester.binding.setSurfaceSize(const Size(900, 620));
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
              key: const Key('script-shot'),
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
                        count: '123 chars · 9 lines',
                      ),
                      const SizedBox(height: Spacing.sm),
                      ScriptTextEditor(
                        controller: ScriptHighlightingController(
                          text: document,
                          palette: ScriptSyntaxPalette.dark,
                        )
                          ..setDiagnostics(placed, highlight: spans),
                        maxHeight: 300,
                      ),
                      const SizedBox(height: Spacing.md),
                      ScriptDiagnosticsView(diagnostics: placed),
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
      find.byKey(const Key('script-shot')),
      matchesGoldenFile('goldens/script_text_editor.png'),
    );
  });
}
