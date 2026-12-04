import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_readable.dart';
import 'package:tamuapp/ui/script_readable_view.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/script_corpus_images.dart';

/// The readable view as a page shows it: the reconstructed lines, the mode it is in, the raw
/// table one toggle away, and the layout each orientation gets.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// The app's compiled source for [image], with [names] as its struct view.
  ScriptCompiledSource compiledFor(
    List<int> image, {
    List<ScriptDescriptionEntry> names = const [],
    Map<int, int> lines = const {},
  }) => ScriptCompiledSource(
    bodyHash: scriptBodyHash(image),
    source: const ['loop:', '  count = count + 1', '  yield'],
    lineOfInstruction: lines,
    names: names,
  );

  const loopNames = <ScriptDescriptionEntry>[
    ScriptDescriptionEntry(
      kind: ScriptDescriptionKind.cell,
      index: 0,
      name: 'count',
    ),
    ScriptDescriptionEntry(
      kind: ScriptDescriptionKind.cell,
      index: 1,
      name: 'limit',
    ),
  ];

  Future<void> pumpView(
    WidgetTester tester, {
    required Size size,
    required List<int> image,
    ScriptCompiledSource? compiled,
    int? faultInstruction,
    String? faultLabel,
    int? activeInstruction,
    ScriptReadableLayout? layout,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: Insets.page,
            child: ScriptReadableView(
              image: image,
              compiled: compiled,
              faultInstruction: faultInstruction,
              faultLabel: faultLabel,
              activeInstruction: activeInstruction,
              layout: layout,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  group('landscape / wide', () {
    testWidgets('draws the reconstructed lines, not the instruction rows', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        compiled: compiledFor(
          image,
          names: loopNames,
          lines: const {0: 1, 4: 2, 8: 3},
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('readable-wide')), findsOneWidget);
      expect(find.text('Readable · source-mapped'), findsOneWidget);
      expect(
        find.text('while count < limit is 0 → exit #10, repeat #0'),
        findsOneWidget,
      );
      expect(find.text('count = count + 1'), findsOneWidget);
      expect(find.text('yield · next pass'), findsOneWidget);
      // The source line each reconstructed line came from.
      expect(find.text('L2'), findsOneWidget);
      // The raw mnemonics are not on this page until the reader asks for them.
      expect(find.byKey(const ValueKey('bytecode-wide')), findsNothing);
      expect(find.text('Push'), findsNothing);
    });

    testWidgets('the raw table is one toggle away', (tester) async {
      final image = frozenCorpusImage('loop_yield');
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        compiled: compiledFor(image, names: loopNames),
      );
      await tester.tap(find.byKey(const ValueKey('readable-toggle-raw')));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('bytecode-wide')), findsOneWidget);
      expect(find.text('Push'), findsWidgets);
      // And back to the readable lines.
      await tester.tap(find.byKey(const ValueKey('readable-toggle-readable')));
      await tester.pump();
      expect(find.byKey(const ValueKey('readable-wide')), findsOneWidget);
    });

    testWidgets('a hash mismatch shows the raw table and says why', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        compiled: ScriptCompiledSource(bodyHash: scriptBodyHash(image) ^ 0x1),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Readable · raw only'), findsOneWidget);
      expect(
        find.textContaining('no description block'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('bytecode-wide')), findsOneWidget);
      expect(find.byKey(const ValueKey('readable-wide')), findsNothing);
      // No toggle: there is nothing readable to switch between.
      expect(
        find.byKey(const ValueKey('readable-toggle-raw')),
        findsNothing,
      );
    });
  });

  group('portrait / narrow', () {
    testWidgets('the same lines are drawn with the gutter above them', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      await pumpView(
        tester,
        size: const Size(360, 640),
        image: image,
        compiled: compiledFor(image, names: loopNames),
      );
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('readable-stacked')), findsOneWidget);
      expect(find.byKey(const ValueKey('readable-wide')), findsNothing);
      expect(
        find.text('while count < limit is 0 → exit #10, repeat #0'),
        findsOneWidget,
      );
    });
  });

  group('marks', () {
    testWidgets('the line a fault names is marked, and the editor line follows', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        compiled: compiledFor(image, names: loopNames),
        faultInstruction: 3,
        faultLabel: 'SCRIPT_ERR_BOUNDS',
        activeInstruction: 8,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('fault'), findsOneWidget);
      expect(find.text('here'), findsOneWidget);
    });
  });
}
