import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_completion.dart';
import 'package:tamuapp/core/script_correction.dart';
import 'package:tamuapp/ui/script_completion_view.dart';
import 'package:tamuapp/ui/theme.dart';

/// The pane as the page builds it: the completion at a caret, and the corrections of its line.
const _result = ScriptCompletionResult(
  site: ScriptCompletionSite.value,
  start: 24,
  end: 27,
  items: [
    ScriptCompletionItem('total', ScriptCompletionKind.value, 'number · line 1'),
    ScriptCompletionItem('a', ScriptCompletionKind.value, 'number · line 2'),
  ],
);

const _correction = ScriptCorrection(
  name: ScriptCorrectionNames.linkNotStore,
  start: 4,
  end: 5,
  line: 2,
  column: 5,
  reason: '`=` stores a value into a name that already exists. `:=` links the name to the '
      'block field on the right.',
  replacement: ':=',
);

const _refusal = ScriptCorrection(
  name: ScriptCorrectionNames.indexRange,
  start: 40,
  end: 41,
  line: 3,
  column: 13,
  reason: 'the subscript 3 is outside `vector<3>`: the last index is 2.',
);

Widget _host(Widget child) => MaterialApp(
  theme: buildTheme(),
  home: Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: child,
    ),
  ),
);

void main() {
  testWidgets('each completion item is a chip, and a tap hands it back', (
    tester,
  ) async {
    ScriptCompletionItem? accepted;
    await tester.pumpWidget(
      _host(
        ScriptCompletionView(
          completion: _result,
          onAccept: (item) => accepted = item,
        ),
      ),
    );
    expect(find.text('total'), findsOneWidget);
    expect(find.text('a'), findsOneWidget);
    await tester.tap(find.text('total'));
    await tester.pump();
    expect(accepted?.label, 'total');
  });

  testWidgets('a correction shows its reason and a button only when it can rewrite', (
    tester,
  ) async {
    ScriptCorrection? applied;
    await tester.pumpWidget(
      _host(
        ScriptCompletionView(
          completion: _result,
          corrections: const [_correction, _refusal],
          onApply: (correction) => applied = correction,
        ),
      ),
    );
    // The reason is on screen, in plain words, for both offers.
    expect(find.textContaining('stores a value into a name'), findsOneWidget);
    expect(find.textContaining('the last index is 2'), findsOneWidget);
    // One apply button: the refusal has nothing to rewrite and so offers none.
    expect(find.text('Use `:=`'), findsOneWidget);
    await tester.tap(find.text('Use `:=`'));
    await tester.pump();
    expect(applied?.name, ScriptCorrectionNames.linkNotStore);
  });

  testWidgets('a note is one sentence, never a code', (tester) async {
    await tester.pumpWidget(
      _host(
        const ScriptCompletionView(
          completion: ScriptCompletionResult(
            site: ScriptCompletionSite.comment,
            start: 3,
            end: 3,
            note: ScriptCompletionNotes.inComment,
          ),
        ),
      ),
    );
    expect(find.textContaining('No completion inside a comment'), findsOneWidget);
    expect(find.textContaining('SCRIPT_COMPLETE'), findsNothing);
  });

  testWidgets('the pane folds into both orientations without an overflow', (
    tester,
  ) async {
    for (final size in const [Size(360, 640), Size(800, 360)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        _host(
          ScriptCompletionView(
            completion: _result,
            corrections: const [_correction, _refusal],
            onAccept: (_) {},
            onApply: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'at $size');
    }
    await tester.binding.setSurfaceSize(null);
  });

  group('the insertion rules are functions, not promises', () {
    test('an insertion replaces the partial word and nothing else', () {
      const text = 'number total = 0\ntotal = tot + 1\n';
      final start = text.lastIndexOf('tot');
      final value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: start + 3),
      );
      const completion = ScriptCompletionResult(
        site: ScriptCompletionSite.value,
        start: 25,
        end: 28,
        items: [ScriptCompletionItem('total', ScriptCompletionKind.value)],
      );
      final next = insertCompletion(value, completion, completion.items.first);
      expect(next.text, 'number total = 0\ntotal = total + 1\n');
      // The caret lands after the inserted name: `total = ` starts at 17 and the word at 25.
      expect(next.selection.baseOffset, 30);
    });

    test('an insertion at the caret writes at the caret', () {
      const text = 'number a = 1\nnumber b = a \n';
      final caret = text.length - 1;
      final value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: caret),
      );
      final completion = ScriptCompletionResult(
        site: ScriptCompletionSite.operator,
        start: caret,
        end: caret,
        items: const [ScriptCompletionItem('+', ScriptCompletionKind.operator)],
      );
      final next = insertCompletion(value, completion, completion.items.first);
      expect(next.text, 'number a = 1\nnumber b = a +\n');
      expect(next.selection.baseOffset, caret + 1);
    });

    test('a correction rewrites its one token, and a refusal rewrites nothing', () {
      const text = 'lux = @Panel.Frame\n';
      final at = text.indexOf('=');
      final value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: 1),
      );
      final correction = ScriptCorrection(
        name: ScriptCorrectionNames.linkNotStore,
        start: at,
        end: at + 1,
        line: 1,
        column: at + 1,
        reason: '`=` stores a value into a name that already exists.',
        replacement: ':=',
      );
      expect(applyCorrection(value, correction).text, 'lux := @Panel.Frame\n');
      expect(applyCorrection(value, _refusal).text, text);
    });
  });
}
