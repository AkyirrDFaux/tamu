import 'package:material_ui/material_ui.dart';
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
    ValueChanged<ScriptReadableLine>? onLineTap,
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
              onLineTap: onLineTap,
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

  group('following the editor', () {
    /// The mark the gutter puts on the line the cursor is inside, scoped to that row: a bare
    /// `find.text('here')` would pass even if the mark sat on another line.
    Finder markOn(int firstInstruction) => find.descendant(
      of: find.byKey(ValueKey('readable-line-$firstInstruction')),
      matching: find.text('here'),
    );

    testWidgets('the line covering the cursor is marked, and a tap reports it', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      final tapped = <ScriptReadableLine>[];
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        compiled: compiledFor(
          image,
          names: loopNames,
          lines: const {0: 1, 4: 2, 8: 3},
        ),
        // The editor's cursor is inside `count = count + 1` (#4..7), not on its first
        // instruction: the whole span is what the mark has to cover.
        activeInstruction: 5,
        onLineTap: tapped.add,
      );
      expect(tester.takeException(), isNull);
      expect(markOn(4), findsOneWidget);
      expect(markOn(0), findsNothing);
      expect(markOn(8), findsNothing);

      await tester.tap(find.byKey(const ValueKey('readable-follow-4')));
      await tester.pump();
      expect(tapped, hasLength(1));
      // The editor's line for the tap: the statement's own instruction, with the source line
      // it came from.
      expect(tapped.single.firstInstruction, 4);
      expect(tapped.single.lastInstruction, 7);
      expect(tapped.single.sourceLine, 2);

      // The Raw toggle still works over a source-mapped view, and its rows are gone with the
      // lines it replaces.
      await tester.tap(find.byKey(const ValueKey('readable-toggle-raw')));
      await tester.pump();
      expect(find.byKey(const ValueKey('readable-follow-4')), findsNothing);
      expect(find.byKey(const ValueKey('bytecode-wide')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('readable-toggle-readable')));
      await tester.pump();
      expect(find.byKey(const ValueKey('readable-follow-4')), findsOneWidget);
    });

    testWidgets('the stacked layout follows a tap too', (tester) async {
      final image = frozenCorpusImage('loop_yield');
      final tapped = <ScriptReadableLine>[];
      await pumpView(
        tester,
        size: const Size(360, 640),
        image: image,
        compiled: compiledFor(
          image,
          names: loopNames,
          lines: const {0: 1, 4: 2, 8: 3},
        ),
        activeInstruction: 5,
        onLineTap: tapped.add,
      );
      expect(find.byKey(const ValueKey('readable-stacked')), findsOneWidget);
      expect(markOn(4), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('readable-follow-4')));
      await tester.pump();
      expect(tapped.single.firstInstruction, 4);
    });

    testWidgets('a named view draws the lines but nothing follows', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      var taps = 0;
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        // Names, but no source map: the mode is `named`, so a tap has no editor line to land on.
        compiled: compiledFor(image, names: loopNames),
        activeInstruction: 5,
        onLineTap: (_) => taps++,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Readable · named'), findsOneWidget);
      expect(find.text('count = count + 1'), findsOneWidget);
      // The mark is not a follow direction: it still lands on the cursor's line.
      expect(markOn(4), findsOneWidget);
      expect(find.byKey(const ValueKey('readable-follow-4')), findsNothing);
      await tester.tap(find.text('count = count + 1'));
      await tester.pump();
      expect(taps, 0);
    });

    testWidgets('a raw only view has no reconstructed lines to tap', (
      tester,
    ) async {
      final image = frozenCorpusImage('loop_yield');
      var taps = 0;
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: image,
        // A source for some other body: the hash does not verify, so nothing is reconstructed.
        compiled: ScriptCompiledSource(bodyHash: scriptBodyHash(image) ^ 0x1),
        activeInstruction: 5,
        onLineTap: (_) => taps++,
      );
      expect(tester.takeException(), isNull);
      expect(find.text('Readable · raw only'), findsOneWidget);
      expect(find.byKey(const ValueKey('readable-wide')), findsNothing);
      expect(find.text('count = count + 1'), findsNothing);
      expect(find.text('yield · next pass'), findsNothing);
      expect(find.byKey(const ValueKey('readable-follow-4')), findsNothing);
      expect(find.byKey(const ValueKey('bytecode-wide')), findsOneWidget);
      expect(taps, 0);
    });
  });
}
