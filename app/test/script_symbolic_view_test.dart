/// The symbolic view's controls, through the real widget: one tap per control lands as the text
/// edit the core layer proves, at both screen orientations, and the text pane keeps its scroll and
/// caret when the document changes under it.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_symbolic.dart';
import 'package:tamuapp/ui/script_symbolic_view.dart';
import 'package:tamuapp/ui/script_text_editor.dart';
import 'package:tamuapp/ui/theme.dart';

const String source =
    'const number LIMIT = 10\n'
    'number level = 0\n'
    'lux := @Display.Brightness\n'
    '\n'
    'if (level > LIMIT):\n'
    '\tlevel = level + 1\n'
    'else:\n'
    '\tlevel = 0\n'
    '\n'
    'level = 3\n';

/// Pumps the view on a surface of [size] and returns what the controls applied.
Future<List<ScriptTextEdit>> _pump(
  WidgetTester tester, {
  String document = source,
  Size size = const Size(800, 700),
  double maxHeight = 600,
  ScrollController? scrollController,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final applied = <ScriptTextEdit>[];
  await tester.pumpWidget(
    MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: SingleChildScrollView(
          child: ScriptSymbolicView(
            document: ScriptSymbolicDocument.parse(document),
            scrollController: scrollController,
            maxHeight: maxHeight,
            onApplied: applied.add,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return applied;
}

void main() {
  group('the rows fit both orientations', () {
    for (final size in const [Size(360, 640), Size(800, 360)]) {
      testWidgets('${size.width.toInt()}x${size.height.toInt()}: no overflow',
          (tester) async {
        // The card's own bound: the rows scroll inside it, so a short screen still shows them.
        await _pump(tester, size: size, maxHeight: 300);
        expect(tester.takeException(), isNull);
        // Every statement of the document is a row, and the first one is on screen.
        expect(find.text('const number LIMIT = 10'), findsOneWidget);
        expect(find.text('set'), findsWidgets);
      });
    }

    testWidgets('a text that does not parse turns the view off with its reason',
        (tester) async {
      await _pump(tester, document: 'const number = 3\n');
      expect(tester.takeException(), isNull);
      expect(
        find.textContaining('The symbolic view is off'),
        findsOneWidget,
      );
      expect(find.textContaining('SCRIPT_PARSE_'), findsOneWidget);
    });
  });

  group('one tap per control becomes one text edit', () {
    testWidgets('a literal rewrites its own characters', (tester) async {
      final applied = await _pump(tester);
      await tester.tap(find.text('10'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '20');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(applied, hasLength(1));
      expect(applied.single.control, 'literal');
      expect(applied.single.replacement, '20');
      expect(
        applied.single.apply(source),
        source.replaceFirst('const number LIMIT = 10', 'const number LIMIT = 20'),
      );
    });

    testWidgets('a field choice rewrites the name after the @', (tester) async {
      final applied = await _pump(tester);
      await tester.tap(find.text('@Display.Brightness').first);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Display.Level');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(applied, hasLength(1));
      expect(applied.single.control, 'field');
      expect(applied.single.replacement, 'Display.Level');
      expect(applied.single.apply(source), isNot(source));
    });

    testWidgets('insert adds the line at the row\'s own indent', (tester) async {
      final applied = await _pump(tester);
      // The then-body's statement: a row one tab deep, so the line it adds is one tab deep too.
      final addInThenBody = find.descendant(
        of: find
            .ancestor(
              of: find.text('level = level + 1'),
              matching: find.byType(InkWell),
            )
            .first,
        matching: find.byTooltip('Insert a statement after this row'),
      );
      await tester.tap(addInThenBody);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'level = level + 2');
      await tester.pump();
      await tester.tap(find.text('Insert'));
      await tester.pumpAndSettle();
      expect(applied, hasLength(1));
      expect(applied.single.control, 'insert');
      expect(applied.single.replacement, '\tlevel = level + 2\n');
      expect(
        applied.single.apply(source),
        contains('\tlevel = level + 1\n\tlevel = level + 2\nelse:'),
      );
    });

    testWidgets('the insert dialog refuses a line that does not parse',
        (tester) async {
      final applied = await _pump(tester);
      await tester.tap(
        find.byTooltip('Insert a statement after this row').first,
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'if (level >');
      await tester.pumpAndSettle();
      expect(find.textContaining('does not parse'), findsOneWidget);
      final insert = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Insert'),
      );
      expect(insert.onPressed, isNull);
      expect(applied, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets('delete removes the row and its lines', (tester) async {
      final applied = await _pump(tester);
      final deleteLast = find.descendant(
        of: find
            .ancestor(of: find.text('level = 3'), matching: find.byType(InkWell))
            .first,
        matching: find.byTooltip('Delete this row and the lines it owns'),
      );
      await tester.tap(deleteLast);
      await tester.pumpAndSettle();
      expect(applied, hasLength(1));
      expect(applied.single.control, 'delete');
      expect(
        applied.single.apply(source),
        'const number LIMIT = 10\n'
        'number level = 0\n'
        'lux := @Display.Brightness\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n'
        '\n',
      );
    });

    testWidgets('the delete of a block\'s only row is off, with the reason',
        (tester) async {
      await _pump(tester);
      // `level = 0` is the else body's only statement.
      final disabled = tester.widgetList<IconButton>(
        find.ancestor(
          of: find.byTooltip(
            'Deleting this row would leave its block with no statement, which the language '
            'refuses: every block holds at least one',
          ),
          matching: find.byType(IconButton),
        ),
      );
      expect(disabled, isNotEmpty);
      expect(disabled.every((button) => button.onPressed == null), isTrue);
    });

    testWidgets('reorder trades a row with its neighbour', (tester) async {
      final applied = await _pump(tester);
      await tester.tap(find.byTooltip('Move this row down, one place').first);
      await tester.pumpAndSettle();
      expect(applied, hasLength(1));
      expect(applied.single.control, 'reorder');
      expect(
        applied.single.apply(source),
        'number level = 0\n'
        'const number LIMIT = 10\n'
        'lux := @Display.Brightness\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n'
        '\n'
        'level = 3\n',
      );
    });
  });

  group('the row list keeps its scroll', () {
    testWidgets('a rebuild does not send the reader back to the first row',
        (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await _pump(tester,
          scrollController: controller,
          size: const Size(400, 300),
          maxHeight: 200);
      expect(controller.hasClients, isTrue);
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      final at = controller.offset;
      expect(at, greaterThan(0));
      // The same controller, a re-built view (the page rebuilds after an edit).
      await _pump(tester,
          scrollController: controller,
          size: const Size(400, 300),
          maxHeight: 200);
      expect(controller.offset, at);
    });
  });

  group('the text pane survives a document change', () {
    testWidgets('the caret keeps its place and the scroll stays where it was',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 300));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final document = List.generate(
        120,
        (index) => 'number level$index = $index',
      ).join('\n');
      final controller = ScriptHighlightingController(text: document)
        ..selection = const TextSelection.collapsed(offset: 60);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 400,
                height: 220,
                child: ScriptTextEditor(controller: controller, maxHeight: 220),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final scrollable = find
          .descendant(
            of: find.byType(TextField),
            matching: find.byType(Scrollable),
          )
          .first;
      final position = tester.state<ScrollableState>(scrollable).position;
      position.jumpTo(240);
      await tester.pumpAndSettle();
      final at = position.pixels;
      expect(at, 240);

      // A symbolic edit above the caret: `number ` inserted at offset 0.
      const edit = ScriptTextEdit(
        start: 0,
        end: 0,
        replacement: '// ramp\n',
        control: 'insert',
        summary: 'test',
      );
      controller.value = TextEditingValue(
        text: edit.apply(document),
        selection: TextSelection.collapsed(
          offset: scriptShiftOffset(60, edit),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.selection.baseOffset, 68);
      expect(position.pixels, at);
    });
  });
}
