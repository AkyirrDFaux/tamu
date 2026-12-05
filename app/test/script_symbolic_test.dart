/// The symbolic view's contract, byte for byte.
///
/// The acceptance the card states is a TABLE: one row per control, each with the exact document
/// the edit must leave behind (a whole string, not a fragment), plus the refusals with their own
/// words, the round trip's sha256, and the undo step. Every expectation below is a complete
/// document so a passing row proves the rest of the file was not touched.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_symbolic.dart';

/// The document the table edits: the owner's alignment and blank lines are part of the evidence,
/// so a reformat would fail every row.
const String source =
    '// The ramp.\n'
    'const number LIMIT = 10\n'
    'number level = 0\n'
    'lux := @Display.Brightness\n'
    '\n'
    'if (level > LIMIT):\n'
    '\tlevel = level + 1\n'
    'else:\n'
    '\tlevel = 0\n'
    '\n'
    '@Display.Brightness = level\n';

/// A document with two statements in one block, for the nested reorder row.
const String nested =
    'const number LIMIT = 3\n'
    'number a = 1\n'
    'number b = 2\n'
    '\n'
    'if (a < LIMIT):\n'
    '\ta = a + 1\n'
    '\tb = b + 1\n';

/// One row of the acceptance table: the control, the document it runs on, and the exact document
/// afterwards - or, for a refused row, the reason it must give.
class SymbolicCase {
  const SymbolicCase({
    required this.control,
    required this.note,
    required this.run,
    this.document = source,
    this.expected,
    this.refusal,
  });

  final String control;
  final String note;
  final ScriptSymbolicResult Function(ScriptSymbolicDocument document) run;
  final String document;

  /// The whole document the edit must leave, or null for a refused row.
  final String? expected;

  /// The exact sentence a refused row must give.
  final String? refusal;
}

final List<SymbolicCase> table = [
  SymbolicCase(
    control: 'literal',
    note: 'the const `10` becomes `20`; only those two digits change',
    run: (document) => symbolicSetLiteral(document, document.atoms[0], '20'),
    expected:
        '// The ramp.\n'
        'const number LIMIT = 20\n'
        'number level = 0\n'
        'lux := @Display.Brightness\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n'
        '\n'
        '@Display.Brightness = level\n',
  ),
  SymbolicCase(
    control: 'field choice',
    note: 'the alias links another field; the `@` stays where it is',
    run: (document) => symbolicSetField(document, document.atoms[2], 'Display.Level'),
    expected:
        '// The ramp.\n'
        'const number LIMIT = 10\n'
        'number level = 0\n'
        'lux := @Display.Level\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n'
        '\n'
        '@Display.Brightness = level\n',
  ),
  SymbolicCase(
    control: 'statement insert',
    note: 'a statement after the whole if/else row, at the document\'s own top-level indent',
    run: (document) =>
        symbolicInsertAfter(document, document.rows[3], 'level = level + 2'),
    expected:
        '// The ramp.\n'
        'const number LIMIT = 10\n'
        'number level = 0\n'
        'lux := @Display.Brightness\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n'
        'level = level + 2\n'
        '\n'
        '@Display.Brightness = level\n',
  ),
  SymbolicCase(
    control: 'statement insert (in a block)',
    note: 'the anchor is one tab deep, so the inserted line is one tab deep',
    run: (document) =>
        symbolicInsertAfter(document, document.rows[4], 'level = level + 2'),
    expected:
        '// The ramp.\n'
        'const number LIMIT = 10\n'
        'number level = 0\n'
        'lux := @Display.Brightness\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        '\tlevel = level + 2\n'
        'else:\n'
        '\tlevel = 0\n'
        '\n'
        '@Display.Brightness = level\n',
  ),
  SymbolicCase(
    control: 'statement delete',
    note: 'the trailing store and nothing else goes; the blank line above it stays',
    run: (document) => symbolicDeleteRow(document, document.rows[6]),
    expected:
        '// The ramp.\n'
        'const number LIMIT = 10\n'
        'number level = 0\n'
        'lux := @Display.Brightness\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n'
        '\n',
  ),
  SymbolicCase(
    control: 'reorder',
    note: 'the store trades places with the whole if/else row above it',
    run: (document) => symbolicMoveRow(document, document.rows[6], -1),
    expected:
        '// The ramp.\n'
        'const number LIMIT = 10\n'
        'number level = 0\n'
        'lux := @Display.Brightness\n'
        '\n'
        '@Display.Brightness = level\n'
        '\n'
        'if (level > LIMIT):\n'
        '\tlevel = level + 1\n'
        'else:\n'
        '\tlevel = 0\n',
  ),
  SymbolicCase(
    control: 'reorder (in a block)',
    note: 'two statements of one body trade places, each keeping its own indent',
    document: nested,
    run: (document) => symbolicMoveRow(document, document.rows[5], -1),
    expected:
        'const number LIMIT = 3\n'
        'number a = 1\n'
        'number b = 2\n'
        '\n'
        'if (a < LIMIT):\n'
        '\tb = b + 1\n'
        '\ta = a + 1\n',
  ),
];

void main() {
  group('the table', () {
    for (final row in table) {
      test('${row.control} - ${row.note}', () {
        final document = ScriptSymbolicDocument.parse(row.document);
        expect(
          document.ok,
          isTrue,
          reason: 'the fixture must parse: ${document.refusal}',
        );
        final result = row.run(document);
        expect(
          result.refusal,
          isNull,
          reason: 'the control refused: ${result.refusal}',
        );
        final edit = result.edit!;
        expect(edit.apply(row.document), row.expected);
        expect(row.expected, isNotNull);
        // The rest of the file is byte-identical: the edit's range is trimmed to what differs.
        expect(
          row.document.substring(0, edit.start),
          row.expected!.substring(0, edit.start),
          reason: 'bytes before the edit changed',
        );
        expect(
          row.document.substring(edit.end),
          row.expected!.substring(edit.end + edit.delta),
          reason: 'bytes after the edit changed',
        );
        // And the symbolic view re-reads the text it just produced.
        final after = ScriptSymbolicDocument.parse(row.expected!);
        expect(after.ok, isTrue);
        expect(after.reassembled, row.expected);
      });
    }
  });

  group('a literal edit touches its own characters', () {
    test('span and replacement are exactly the digits', () {
      final document = ScriptSymbolicDocument.parse(source);
      final result = symbolicSetLiteral(document, document.atoms[0], '20');
      final edit = result.edit!;
      expect(edit.control, 'literal');
      expect(source.substring(edit.start, edit.end), '10');
      expect(edit.replacement, '20');
      expect(edit.summary, 'literal `10` -> `20`');
    });

    test('a hex literal keeps its shape', () {
      const text = 'const colour RED = 0xFF\n';
      final document = ScriptSymbolicDocument.parse(text);
      final result = symbolicSetLiteral(document, document.atoms[0], '0x10');
      expect(result.refusal, isNull);
      expect(result.edit!.apply(text), 'const colour RED = 0x10\n');
      expect(text.substring(result.edit!.start, result.edit!.end), '0xFF');
    });

    test('a boolean literal is written true or false', () {
      const text = 'bool on = true\n';
      final document = ScriptSymbolicDocument.parse(text);
      final broken = symbolicSetLiteral(document, document.atoms[0], '0x');
      expect(broken.refusal, contains('does not parse'));
      final off = symbolicSetLiteral(document, document.atoms[0], 'false');
      expect(off.edit!.apply(text), 'bool on = false\n');
    });

    test('a literal keeps its kind', () {
      const text = 'number n = 2\n';
      final document = ScriptSymbolicDocument.parse(text);
      final result = symbolicSetLiteral(document, document.atoms[0], '0x10');
      expect(result.edit, isNull);
      expect(
        result.refusal,
        'The literal is a decimal literal, and `0x10` is a hex literal: an edit rewrites the '
        'digits of the literal, it does not change its kind.',
      );
    });
  });

  group('a refused edit says why', () {
    test('refuses a delete that would empty a block, with the parser\'s own name', () {
      final document = ScriptSymbolicDocument.parse(source);
      // `level = 0` is the else body's only statement.
      final result = symbolicDeleteRow(document, document.rows[5]);
      expect(result.edit, isNull);
      expect(
        result.refusal,
        'The edit leaves a document that does not parse, so it is refused: '
        'SCRIPT_PARSE_INDENT (8:5): a block header opens a block, so the next line is one tab '
        'deeper (Script Language.md:4-5,28)',
      );
    });

    test('refuses a reorder with no neighbour above', () {
      final document = ScriptSymbolicDocument.parse(source);
      final result = symbolicMoveRow(document, document.rows[0], -1);
      expect(result.edit, isNull);
      expect(
        result.refusal,
        '`const number LIMIT = 10` is the first row of its block, so there is no row above it '
        'to trade places with.',
      );
    });

    test('refuses an insert that carries its own indentation', () {
      final document = ScriptSymbolicDocument.parse(source);
      final result = symbolicInsertAfter(document, document.rows[1], '\tlevel = 5');
      expect(result.edit, isNull);
      expect(
        result.refusal,
        'A statement line carries no indentation of its own: one tab is one level '
        '(Script Language.md:4), and the document\'s own indent is inserted with the line.',
      );
    });

    test('refuses an insert that is not a statement', () {
      final document = ScriptSymbolicDocument.parse(source);
      final result = symbolicInsertAfter(document, document.rows[1], 'if (level >');
      expect(result.edit, isNull);
      expect(result.refusal, contains('does not parse'));
      expect(result.refusal, contains('SCRIPT_PARSE_'));
    });

    test('a document that does not parse has no symbolic edit at all', () {
      final document = ScriptSymbolicDocument.parse('const number = 3\n');
      expect(document.ok, isFalse);
      expect(document.rows, isEmpty);
      expect(document.refusal, startsWith('SCRIPT_PARSE_'));
    });
  });

  group('the round trip', () {
    test('text -> symbolic -> text is the same bytes, sha256 quoted', () {
      final document = ScriptSymbolicDocument.parse(source);
      expect(document.ok, isTrue);
      // The projection's own walk reassembles every byte: each row's lines verbatim plus every
      // line no row covers (the comment, the blank lines, the `else:` line).
      final after = symbolicRoundTrip(document);
      expect(after, source);

      final dir = Directory('.dart_tool/hermes/symbolic_roundtrip')
        ..createSync(recursive: true);
      final before = File('${dir.path}/before.txt')
        ..writeAsStringSync(source);
      final result = File('${dir.path}/after.txt')..writeAsStringSync(after);
      final hashes = Process.runSync('sha256sum', [before.path, result.path]);
      final lines = (hashes.stdout as String)
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .toList();
      expect(lines, hasLength(2));
      final digests = lines.map((line) => line.split(RegExp(r'\s+')).first).toSet();
      expect(
        digests,
        hasLength(1),
        reason: 'the two documents are not the same bytes: $lines',
      );
      // ignore: avoid_print
      print('sha256(before) == sha256(after) = ${digests.single}');
    });
  });

  group('undo is one history', () {
    test('a symbolic edit is one step and undoes to the exact document', () {
      final document = ScriptSymbolicDocument.parse(source);
      final result = symbolicSetLiteral(document, document.atoms[0], '20');
      final edited = result.edit!.apply(source);

      final history = ScriptDocumentHistory(initial: source);
      history.record(edited);
      expect(history.position, 1);
      expect(history.document, edited);
      expect(history.canUndo, isTrue);

      expect(history.undo(), source);
      expect(history.document, source);
      expect(history.canUndo, isFalse);
      expect(history.canRedo, isTrue);
      expect(history.redo(), edited);
    });

    test('recording the same document twice is not two steps', () {
      final history = ScriptDocumentHistory(initial: source);
      history.record(source);
      expect(history.length, 1);
      expect(history.canUndo, isFalse);
    });

    test('typing then a symbolic edit walks back through both, newest first', () {
      final history = ScriptDocumentHistory(initial: source);
      final typed = '$source\n';
      history.record(typed);
      final document = ScriptSymbolicDocument.parse(typed);
      final symbolically = symbolicSetLiteral(document, document.atoms[0], '11')
          .edit!
          .apply(typed);
      history.record(symbolically);
      expect(history.length, 3);
      expect(history.undo(), typed);
      expect(history.undo(), source);
      expect(history.redo(), typed);
      expect(history.redo(), symbolically);
    });

    test('recording after an undo drops the redos', () {
      final history = ScriptDocumentHistory(initial: 'a');
      history.record('b');
      history.record('c');
      history.undo();
      history.record('d');
      expect(history.document, 'd');
      expect(history.canRedo, isFalse);
      expect(history.undo(), 'b');
    });

    test('the oldest documents are dropped past the limit', () {
      final history = ScriptDocumentHistory(initial: 'a', limit: 3);
      history.record('b');
      history.record('c');
      history.record('d');
      expect(history.length, 3);
      expect(history.document, 'd');
      expect(history.undo(), 'c');
      expect(history.undo(), 'b');
      expect(history.canUndo, isFalse);
    });
  });

  group('the caret survives an edit', () {
    const edit = ScriptTextEdit(
      start: 10,
      end: 12,
      replacement: 'two',
      control: 'literal',
      summary: 'test',
    );

    test('before the edit it stays', () => expect(scriptShiftOffset(4, edit), 4));
    test(
      'after the edit it moves by the delta',
      () => expect(scriptShiftOffset(20, edit), 21),
    );
    test(
      'inside the edit it lands at the end of the replacement',
      () => expect(scriptShiftOffset(11, edit), 13),
    );
  });

  group('the projection', () {
    test('rows carry the lines they own and nest by block', () {
      final document = ScriptSymbolicDocument.parse(source);
      expect(
        document.rows.map((row) => '${row.kind.label} ${row.lineStart}-${row.lineEnd}'),
        [
          'const 2-2',
          'var 3-3',
          'alias 4-4',
          'if 6-9',
          'set 7-7',
          'set 9-9',
          'store 11-11',
        ],
      );
      // The `if` covers both arms, so its row is the one that owns lines 6..9.
      final ifRow = document.rows[3];
      expect(ifRow.children.map((row) => row.lineStart), [7, 9]);
      expect(ifRow.label, 'if (level > LIMIT):');
      expect(
        document.rows[4].indent,
        '\t',
        reason: 'the body line is one tab deep in the document itself',
      );
    });

    test('every literal and field reference is an atom with its own span', () {
      final document = ScriptSymbolicDocument.parse(source);
      expect(
        document.atoms.map((atom) => '${atom.kind.name} ${atom.text}'),
        [
          'literal 10',
          'literal 0',
          'field @Display.Brightness',
          'literal 1',
          'literal 0',
          'field @Display.Brightness',
        ],
      );
      for (final atom in document.atoms) {
        expect(source.substring(atom.start, atom.end), atom.text);
      }
    });

    test('a synthesised token is not an editable atom', () {
      // `i++` is one store whose literal `1` the parser made up at the `++`; the text has no `1`
      // there, so it must not become a control that rewrites the operator.
      const text = 'index i = 0\ni++\n';
      final document = ScriptSymbolicDocument.parse(text);
      expect(document.ok, isTrue, reason: document.refusal);
      expect(
        document.atoms.map((atom) => atom.text),
        isNot(contains('1\t')),
      );
      for (final atom in document.atoms) {
        expect(text.substring(atom.start, atom.end), atom.text);
      }
    });
  });
}
