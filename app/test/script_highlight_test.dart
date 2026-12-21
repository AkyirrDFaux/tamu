/// The span gate for the script editor's highlighting (`lib/core/script_highlight.dart`).
///
/// The card's acceptance is stated in spans, not pixels: a fixed document holding one of every
/// token kind, and an exact list of `(offset, length, kind)` for it. The list below is pinned by
/// hand against the document's text - every row is a substring at that offset, printed by the
/// test on failure - so a change in the lexer, in the classification or in the document shows up as
/// a row that moved.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_diagnostics.dart';
import 'package:tamuapp/core/script_highlight.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/ui/script_text_editor.dart';
import 'package:tamuapp/ui/theme.dart';

/// One row of the expected span list.
typedef Row = (int offset, int length, ScriptHighlightKind kind);

/// The fixed document: a comment, an alias (`:=`, `@Block.Field`), a `const` with an `index`, a
/// `number` decimal, a hex literal, brackets and operators, a header with `&&` and `true`, one
/// tab-indented statement carrying a trailing comment, and `end`.
const String fixedDocument =
    '// A fixed document: one of every token kind.\n'
    'lux := @Lux.value\n'
    'const index count = 3\n'
    'number speed = 1.5\n'
    'index total = 0x2A\n'
    'speed = (speed * 2) + count\n'
    'if (speed >= 1.5 && true):\n'
    '\tspeed = -speed // one tab is one level\n'
    'end\n';

/// Every span of [fixedDocument], in document order.
const List<Row> fixedSpans = [
  (0, 45, ScriptHighlightKind.comment),
  (46, 3, ScriptHighlightKind.alias), // lux, the name a `:=` links
  (50, 2, ScriptHighlightKind.operator), // :=
  (53, 1, ScriptHighlightKind.punctuation), // @
  (54, 3, ScriptHighlightKind.alias), // Lux - the block of @Lux.value
  (57, 1, ScriptHighlightKind.punctuation), // .
  (58, 5, ScriptHighlightKind.alias), // value - the field of @Lux.value
  (64, 5, ScriptHighlightKind.keyword), // const
  (70, 5, ScriptHighlightKind.typeName), // index
  (76, 5, ScriptHighlightKind.name), // count
  (82, 1, ScriptHighlightKind.operator), // =
  (84, 1, ScriptHighlightKind.integer), // 3
  (86, 6, ScriptHighlightKind.typeName), // number
  (93, 5, ScriptHighlightKind.name), // speed
  (99, 1, ScriptHighlightKind.operator), // =
  (101, 3, ScriptHighlightKind.decimal), // 1.5
  (105, 5, ScriptHighlightKind.typeName), // index
  (111, 5, ScriptHighlightKind.name), // total
  (117, 1, ScriptHighlightKind.operator), // =
  (119, 4, ScriptHighlightKind.hex), // 0x2A
  (124, 5, ScriptHighlightKind.name), // speed
  (130, 1, ScriptHighlightKind.operator), // =
  (132, 1, ScriptHighlightKind.punctuation), // (
  (133, 5, ScriptHighlightKind.name), // speed
  (139, 1, ScriptHighlightKind.operator), // *
  (141, 1, ScriptHighlightKind.integer), // 2
  (142, 1, ScriptHighlightKind.punctuation), // )
  (144, 1, ScriptHighlightKind.operator), // +
  (146, 5, ScriptHighlightKind.name), // count
  (152, 2, ScriptHighlightKind.keyword), // if
  (155, 1, ScriptHighlightKind.punctuation), // (
  (156, 5, ScriptHighlightKind.name), // speed
  (162, 2, ScriptHighlightKind.operator), // >=
  (165, 3, ScriptHighlightKind.decimal), // 1.5
  (169, 2, ScriptHighlightKind.operator), // &&
  (172, 4, ScriptHighlightKind.keyword), // true
  (176, 1, ScriptHighlightKind.punctuation), // )
  (177, 1, ScriptHighlightKind.punctuation), // :
  (179, 1, ScriptHighlightKind.tab), // the leading run of the statement
  (180, 5, ScriptHighlightKind.name), // speed
  (186, 1, ScriptHighlightKind.operator), // =
  (188, 1, ScriptHighlightKind.operator), // -
  (189, 5, ScriptHighlightKind.name), // speed
  (195, 23, ScriptHighlightKind.comment), // // one tab is one level
  (219, 3, ScriptHighlightKind.keyword), // end
];

String _textOf(String document, int offset, int length) =>
    document.substring(offset, offset + length);

void main() {
  test('the fixed document has one of every token kind', () {
    final spans = scriptHighlightSpans(fixedDocument);
    final kinds = {for (final span in spans) span.kind};
    expect(
      kinds,
      ScriptHighlightKind.values.toSet(),
      reason: 'the fixed document must hold one of every kind: $kinds',
    );
  });

  test('every span of the fixed document, with its kind, in order', () {
    final spans = scriptHighlightSpans(fixedDocument);
    final actual = [
      for (final span in spans) (span.offset, span.length, span.kind),
    ];
    // The pinned list, printed as the document's own substrings so a moved row is readable.
    expect(
      actual,
      fixedSpans,
      reason: [
        'actual spans:',
        for (final span in spans)
          '(${span.offset}, ${span.length}, ${span.kind.name}) '
              '"${_textOf(fixedDocument, span.offset, span.length).replaceAll('\t', '\\t')}"',
      ].join('\n'),
    );
    // Each row must be the text it claims to be: an offset that slipped by one is a different
    // substring, which is what a pinned row is for.
    expect(
      [for (final row in fixedSpans) _textOf(fixedDocument, row.$1, row.$2)],
      [
        '// A fixed document: one of every token kind.',
        'lux',
        ':=',
        '@',
        'Lux',
        '.',
        'value',
        'const',
        'index',
        'count',
        '=',
        '3',
        'number',
        'speed',
        '=',
        '1.5',
        'index',
        'total',
        '=',
        '0x2A',
        'speed',
        '=',
        '(',
        'speed',
        '*',
        '2',
        ')',
        '+',
        'count',
        'if',
        '(',
        'speed',
        '>=',
        '1.5',
        '&&',
        'true',
        ')',
        ':',
        '\t',
        'speed',
        '=',
        '-',
        'speed',
        '// one tab is one level',
        'end',
      ],
    );
  });

  test('the spans never overlap and never leave the document', () {
    final spans = scriptHighlightSpans(fixedDocument);
    var previousEnd = 0;
    for (final span in spans) {
      expect(span.offset, greaterThanOrEqualTo(previousEnd));
      expect(span.end, lessThanOrEqualTo(fixedDocument.length));
      previousEnd = span.end;
    }
  });

  test('a name an underscore joins is still one name', () {
    // `Script Language.md:7`: an identifier is a letter or `_`, then letters, digits or `_`; the
    // lexer's own scan decides the span, not a word list here.
    const document = 'index frame_count = 1\n';
    expect(scriptHighlightSpans(document), const [
      ScriptHighlightSpan(offset: 0, length: 5, kind: ScriptHighlightKind.typeName),
      ScriptHighlightSpan(offset: 6, length: 11, kind: ScriptHighlightKind.name),
      ScriptHighlightSpan(offset: 18, length: 1, kind: ScriptHighlightKind.operator),
      ScriptHighlightSpan(offset: 20, length: 1, kind: ScriptHighlightKind.integer),
    ]);
  });

  group('a fault shows its own span and the compiler\'s name', () {
    // One fault, one name: a call to a name nothing declares. The front end is not guessing -
    // `SCRIPT_COMPILE_NO_FUNCTION` is the code `Script Language.md:189` gets in the app.
    const document = 'number a = 1\na = nope(a)\n';

    test('a compile refusal', () {
      final compile = compileScriptDocument(document);
      expect(compile.ok, isFalse);
      final placed = scriptDiagnosticSpans(document, compile.diagnostics);
      expect(placed, hasLength(1));
      final fault = placed.single;
      expect(fault.diagnostic.name, 'SCRIPT_COMPILE_NO_FUNCTION');
      expect(fault.diagnostic.severity, ScriptDiagnosticSeverity.error);
      expect(fault.offset, 17);
      expect(_textOf(document, fault.offset, fault.length), 'nope');
      expect(fault.diagnostic.text, contains('SCRIPT_COMPILE_NO_FUNCTION'));
    });

    test('a parse refusal', () {
      // `=` where a condition belongs is the language's stated mistake (`:44`, `:106`).
      const faulty = 'number a = 1\nif (a = 1):\nend\n';
      final compile = compileScriptDocument(faulty);
      final placed = scriptDiagnosticSpans(faulty, compile.diagnostics);
      final fault = placed.firstWhere(
        (p) => p.diagnostic.name == 'SCRIPT_PARSE_ASSIGN_IN_CONDITION',
      );
      expect(_textOf(faulty, fault.offset, fault.length), '=');
      expect(fault.diagnostic.message, contains('write `==`'));
    });

    test('the underline is the token\'s own span, not a guess at it', () {
      final compile = compileScriptDocument(document);
      final spans = scriptHighlightSpans(document);
      final placed = scriptDiagnosticSpans(
        document,
        compile.diagnostics,
        spans: spans,
      );
      final fault = placed.single;
      final token = spans.firstWhere((s) => s.offset == fault.offset);
      expect(token.length, fault.length);
      expect(token.kind, ScriptHighlightKind.name);
    });

    test('a warning is placed the same way, with its own ink', () {
      const warning = ScriptDiagnostic(
        name: 'SCRIPT_COMPILE_TRIP_COUNT',
        severity: ScriptDiagnosticSeverity.warning,
        line: 1,
        column: 1,
        message: 'the loop\'s trip count cannot be proven',
      );
      final placed = scriptDiagnosticSpans('end\n', [warning]).single;
      expect(placed.diagnostic.name, 'SCRIPT_COMPILE_TRIP_COUNT');
      expect(placed.diagnostic.severity, ScriptDiagnosticSeverity.warning);
      expect(placed.offset, 0);
      expect(placed.length, 3);
    });
  });

  testWidgets('typing and painting never rewrite the document', (tester) async {
    const document =
        '\t a   b\n'
        'Number  Speed = 1.500\n'
        '//  two spaces          survive\n';
    final controller = ScriptHighlightingController(text: document);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(body: ScriptTextEditor(controller: controller)),
      ),
    );
    // Type one character at the end of the first line, the way a keystroke arrives.
    controller.value = controller.value.copyWith(
      selection: const TextSelection.collapsed(offset: 8),
    );
    await tester.enterText(find.byType(TextField), '${document.substring(0, 8)}x${document.substring(8)}');
    expect(controller.value.composing, TextRange.empty);
    await tester.pump();
    expect(controller.text, '${document.substring(0, 8)}x${document.substring(8)}');
  });

  test('500 lines: the per-keystroke work, measured', () {
    // 500 lines of the language, indented with tabs and carrying comments, so the scan does the
    // work a real script does rather than the cheapest possible text.
    final buffer = StringBuffer();
    for (var i = 0; i < 50; i++) {
      buffer
        ..writeln('// block $i: speed and count')
        ..writeln('const index count$i = ${i % 7}')
        ..writeln('number speed$i = $i.5')
        ..writeln('speed$i = (speed$i * 2) + count$i')
        ..writeln('if (speed$i >= 1.0 && true):')
        ..writeln('\tspeed$i = -speed$i // keep it small')
        ..writeln('end')
        ..writeln('speed$i = speed$i + 1')
        ..writeln('speed$i = speed$i - 1')
        ..writeln('speed$i = speed$i * 2')
        ..writeln('speed$i = speed$i / 2');
    }
    final document = buffer.toString();
    final lines = '\n'.allMatches(document).length + 1;
    expect(lines, greaterThanOrEqualTo(500));

    const base = TextStyle(fontSize: 12, fontFamily: 'monospace');
    // What a keystroke builds: the spans, then the span tree the field paints. The compile that
    // fills the diagnostics list is debounced by the page (it runs when typing pauses), so it is
    // not in this number; it is measured below for the record.
    final warm = scriptHighlightSpans(document);
    scriptHighlightedTextSpan(text: document, base: base, spans: warm);

    const iterations = 30;
    final watch = Stopwatch()..start();
    var children = 0;
    for (var i = 0; i < iterations; i++) {
      final spans = scriptHighlightSpans(document);
      final tree = scriptHighlightedTextSpan(
        text: document,
        base: base,
        spans: spans,
      );
      children += tree.children!.length;
    }
    watch.stop();
    final perKeystrokeUs = watch.elapsedMicroseconds / iterations;
    final perKeystrokeMs = perKeystrokeUs / 1000;
    // ignore: avoid_print
    print(
      'MEASURE highlight+build over $lines lines / ${document.length} chars: '
      '${perKeystrokeMs.toStringAsFixed(2)} ms per keystroke '
      '(${children ~/ iterations} runs painted), '
      '$iterations iterations, budget 16.00 ms',
    );
    expect(children, greaterThan(0));
    expect(
      perKeystrokeMs,
      lessThan(16.0),
      reason: 'a keystroke must fit in a 60 fps frame: measured '
          '${perKeystrokeMs.toStringAsFixed(2)} ms',
    );
  });

  test('@r0.8.2 is highlighted as one address, as @Panel.Frame is', () {
    const renderDoc = 'unknown w = @r0.8.2\n';
    final at = renderDoc.indexOf('@r0.8.2');
    final renderSpans = scriptHighlightSpans(renderDoc);
    final address = renderSpans
        .where((span) => span.offset >= at && span.end <= at + 7)
        .toList();
    // ONE span over the whole address, of the address kind (`alias`), and no number-literal or
    // punctuation span inside it: its numbers are addresses, not literals.
    expect(
      [for (final span in address) (span.offset, span.length, span.kind)],
      [(at, 7, ScriptHighlightKind.alias)],
    );
    expect(renderDoc.substring(at, at + 7), '@r0.8.2');

    // A register reference gets the same kind for its names: `@`, `.` punctuation, the block and
    // the field both `alias` - the comparison the test is named for.
    const registerDoc = 'lux := @Panel.Frame\n';
    final registerAt = registerDoc.indexOf('@Panel.Frame');
    final registerSpans = scriptHighlightSpans(
      registerDoc,
    ).where((span) => span.offset >= registerAt && span.end <= registerAt + 12);
    expect(
      [for (final span in registerSpans) span.kind],
      [
        ScriptHighlightKind.punctuation,
        ScriptHighlightKind.alias,
        ScriptHighlightKind.punctuation,
        ScriptHighlightKind.alias,
      ],
    );
    expect(
      registerDoc.substring(registerAt + 1, registerAt + 6),
      'Panel',
    );
    // The render address's kind is the register names' kind.
    expect(
      address.single.kind,
      registerSpans.elementAt(1).kind,
    );
  });
}
