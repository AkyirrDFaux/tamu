import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/ui/script_bytecode_view.dart';
import 'package:tamuapp/ui/theme.dart';

import 'support/script_corpus.dart';

/// The raw bytecode view: it renders the image the disassembler decoded (a real 25-instruction
/// image, not a mock row list), filters by category, marks the instruction a fault names, and
/// fits both a landscape window and a portrait one.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Pumps the view at [size], inside the scroll view a page gives it.
  Future<void> pumpView(
    WidgetTester tester, {
    required Size size,
    List<int>? image,
    int? faultInstruction,
    String? faultLabel,
    ScriptBytecodeLayout? layout,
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
            child: ScriptBytecodeView(
              image: image ?? scriptCorpusImage(),
              faultInstruction: faultInstruction,
              faultLabel: faultLabel,
              layout: layout,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  group('landscape / wide', () {
    testWidgets('renders every row of the image, not a mock list', (
      tester,
    ) async {
      await pumpView(tester, size: const Size(800, 360));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('bytecode-wide')), findsOneWidget);
      // The image's own facts.
      expect(find.text('25 instructions'), findsOneWidget);
      expect(find.text('${scriptCorpusImage().length} B'), findsOneWidget);
      // Rows built from the image's bytes: index, hex, mnemonic, parameter.
      expect(find.text('00 c4 03 00'), findsOneWidget);
      expect(find.text('PushImm'), findsOneWidget);
      expect(find.text('imm 3'), findsOneWidget);
      expect(find.text('cell 12'), findsOneWidget);
      expect(find.text('-> 22'), findsOneWidget);
      // Call (index 19) names the body at instruction 24 - the same instruction the
      // unconditional `-> 22` above is not; `Return` carries no parameter at all.
      expect(find.text('-> 24'), findsOneWidget);
      // The n-ary op and the vector op both carry their count.
      expect(find.text('Add'), findsOneWidget);
      expect(find.text('AddV'), findsOneWidget);
      expect(find.text('count 3'), findsNWidgets(2));
      expect(find.text('count 2'), findsOneWidget);
      // The note column carries the instruction table's meaning.
      expect(
        find.text('Element-wise Q16.16 addition of two vectors of n elements.'),
        findsOneWidget,
      );
      expect(find.text('stack: 2n → n'), findsOneWidget);
    });

    testWidgets('the category filter keeps only that category', (tester) async {
      await pumpView(tester, size: const Size(800, 360));
      expect(find.text('AddV'), findsOneWidget);
      await tester.tap(find.text('Flow 4'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('AddV'), findsNothing);
      expect(find.text('Halt'), findsOneWidget);
      expect(find.text('Call'), findsOneWidget);
      // Back to every row.
      await tester.tap(find.text('All 25'));
      await tester.pump();
      expect(find.text('AddV'), findsOneWidget);
    });

    testWidgets('the instruction a fault names is marked', (tester) async {
      await pumpView(
        tester,
        size: const Size(800, 360),
        faultInstruction: 22,
        faultLabel: 'SCRIPT_ERR_BOUNDS',
      );
      expect(
        find.text('Fault at instruction 22 · SCRIPT_ERR_BOUNDS'),
        findsOneWidget,
      );
      expect(find.text('fault'), findsOneWidget);
    });
  });

  group('portrait / narrow', () {
    testWidgets('the same rows are drawn as one block per instruction', (
      tester,
    ) async {
      await pumpView(tester, size: const Size(360, 640));
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('bytecode-stacked')), findsOneWidget);
      expect(find.byKey(const ValueKey('bytecode-wide')), findsNothing);
      expect(find.text('#12'), findsOneWidget);
      // 36 (code offset) + 12 * 4 = 84 = 0x54.
      expect(find.text('0x000054'), findsOneWidget);
      expect(find.text('AddV'), findsOneWidget);
      expect(find.text('count 3'), findsNWidgets(2));
      expect(
        find.text('Jumps to the target when the popped cell is 0.'),
        findsOneWidget,
      );
    });

    testWidgets('the fault mark survives the narrow layout', (tester) async {
      await pumpView(
        tester,
        size: const Size(360, 640),
        faultInstruction: 22,
        faultLabel: 'SCRIPT_ERR_BOUNDS',
      );
      expect(tester.takeException(), isNull);
      expect(find.text('fault'), findsOneWidget);
      expect(
        find.text('Fault at instruction 22 · SCRIPT_ERR_BOUNDS'),
        findsOneWidget,
      );
    });
  });

  group('a file that is not this format', () {
    testWidgets('says why, and still shows the bytes', (tester) async {
      // A previous-format file: Properties bit 3 is clear, so there is no v3 body to decode.
      await pumpView(
        tester,
        size: const Size(800, 360),
        image: List<int>.filled(64, 0),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('No bytecode to decode'), findsOneWidget);
      expect(
        find.textContaining('previous instruction format'),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('bytecode-wide')), findsNothing);
    });
  });
}
