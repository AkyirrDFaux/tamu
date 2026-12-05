/// The lexical pass (`Docs/Services/Script Language.md` "Lexical").
///
/// The layout rules are the ones the document states in words: one tab per level, a space in the
/// leading run refused, a comment to the end of its line, a blank line free; and a number literal's
/// two constraints, no leading zero and a point with a digit on both sides.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_frontend.dart';

ScriptLexResult lex(String text) => lexScript(text);

void main() {
  group('layout', () {
    test('one tab is one level, and the depth is counted', () {
      final result = lex(
        'if (true):\n'
        '\tnumber a = 1\n'
        '\tif (true):\n'
        '\t\tnumber b = 2\n',
      );
      expect(result.diagnostics, isEmpty);
      expect(result.lines.map((line) => line.depth), [0, 1, 1, 2]);
      expect(result.lines.map((line) => line.number), [1, 2, 3, 4]);
    });

    test('a blank line and a comment-only line are free', () {
      final result = lex(
        '// a whole line\n'
        '\n'
        'number n = 1\n'
        '\t// an indented comment\n'
        '\n',
      );
      expect(result.diagnostics, isEmpty);
      expect(result.lines, hasLength(1));
      expect(result.lines.single.number, 3);
    });

    test('a trailing comment ends at its line, and does not eat the next', () {
      final result = lex('number n = 1 // one\nnumber m = 2\n');
      expect(result.diagnostics, isEmpty);
      expect(result.lines, hasLength(2));
      expect(result.lines.first.tokens.map((token) => token.text), [
        'number',
        'n',
        '=',
        '1',
      ]);
      expect(result.lines.last.tokens.first.text, 'number');
    });

    test('a space in the leading run is refused at its column', () {
      final result = lex('number n = 1\n  number m = 2\n');
      final diagnostic = result.diagnostics.single;
      expect(diagnostic.name, ScriptDiagnostics.spaceIndent);
      expect(diagnostic.line, 2);
      expect(diagnostic.column, 1);
      expect(result.lines, hasLength(1));
    });

    test('a tab and a space mixed at one level is refused at the space', () {
      final result = lex('if (true):\n\t number a = 1\n');
      final diagnostic = result.diagnostics.single;
      expect(diagnostic.name, ScriptDiagnostics.spaceIndent);
      expect(diagnostic.line, 2);
      expect(diagnostic.column, 2);
    });

    test('a carriage return ends the line without becoming a token', () {
      final result = lex('number n = 1\r\nnumber m = 2\r\n');
      expect(result.diagnostics, isEmpty);
      expect(result.lines, hasLength(2));
    });

    test('a character the language does not have is refused', () {
      final result = lex('number n = 1 # 2\n');
      final diagnostic = result.diagnostics.single;
      expect(diagnostic.name, ScriptDiagnostics.unexpectedCharacter);
      expect(diagnostic.column, 14);
    });
  });

  group('tokens', () {
    test('the two-character symbols are single tokens', () {
      final result = lex(
        'sync number gain := Block.Gain\n'
        'bool a = 1 <= 2\n'
        'bool b = 1 >= 2\n'
        'bool c = 1 != 2\n'
        'bool d = 1 == 2\n'
        'bool e = true && false || true\n',
      );
      expect(result.diagnostics, isEmpty);
      final symbols = [
        for (final line in result.lines)
          for (final token in line.tokens)
            if (token.kind == ScriptTokenKind.symbol) token.text,
      ];
      expect(symbols, containsAll([':=', '<=', '>=', '!=', '==', '&&', '||']));
    });

    test('a name is a letter or `_`, then letters, digits or `_`', () {
      final result = lex('number _x2 = 1\n');
      expect(result.diagnostics, isEmpty);
      expect(result.lines.single.tokens.map((token) => token.text), [
        'number',
        '_x2',
        '=',
        '1',
      ]);
    });
  });

  group('numbers', () {
    test('a decimal, a hex and a fraction are single tokens', () {
      final result = lex('number a = 12\nnumber b = 0xFF\nnumber c = 1.5\n');
      expect(result.diagnostics, isEmpty);
      final kinds = result.lines
          .map((line) => line.tokens.last.kind)
          .toList();
      expect(kinds, [
        ScriptTokenKind.decimal,
        ScriptTokenKind.hex,
        ScriptTokenKind.decimal,
      ]);
      expect(result.lines[1].tokens.last.text, '0xFF');
      expect(result.lines[2].tokens.last.text, '1.5');
    });

    test('a decimal has no leading zero', () {
      final result = lex('number a = 007\n');
      final diagnostic = result.diagnostics.single;
      expect(diagnostic.name, ScriptDiagnostics.malformedNumber);
      expect(diagnostic.column, 12);
    });

    test('a point takes a digit on both sides', () {
      for (final text in ['number a = 1.\n', 'number a = .5\n']) {
        final result = lex(text);
        expect(result.diagnostics.single.name, ScriptDiagnostics.malformedNumber);
        expect(result.diagnostics.single.column, 12, reason: text);
      }
    });

    test('`0x` needs a hex digit after it', () {
      final result = lex('number a = 0x\n');
      expect(result.diagnostics.single.name, ScriptDiagnostics.malformedNumber);
    });
  });

  group('values', () {
    test('a decimal, hex and fraction read back as numbers', () {
      final result = lex('number a = 12\nnumber b = 0xFF\nnumber c = 1.5\n');
      expect(scriptNumberValue(result.lines[0].tokens.last), 12);
      expect(scriptNumberValue(result.lines[1].tokens.last), 255);
      expect(scriptNumberValue(result.lines[2].tokens.last), 1.5);
      expect(scriptIntValue(result.lines[1].tokens.last), 255);
    });

    test('the type a name spells, and a name that is no type', () {
      expect(scriptTypeNamed('number', const {}), const ScriptType.number());
      expect(scriptTypeNamed('vector', const {}), isNull);
      expect(scriptTypeNamed('Sample', const {'Sample'}), ScriptType.named('Sample'));
      expect(scriptTypeNamed('Widget', const {'Sample'}), isNull);
    });
  });
}
