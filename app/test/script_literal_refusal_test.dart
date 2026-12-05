/// A fractional or oversized literal at a whole-number position, through the one door every write
/// uses - `compileScriptDocument` (`lib/core/script_write.dart`).
///
/// `Script Language.md:117` and `:176`: "A subscript's index is a number written in the text rather
/// than a computed value, because a vector element and a matrix element are compile-time cells",
/// and a `vector<n>` length / `matrix<r, c>` shape is a cell count (`:26`, `:125-128`). Both
/// positions hold a whole number an `int` can carry, and the lexer's `decimal` kind spells two
/// shapes that are not one: a fraction (`1.5`) and a literal past `int`
/// (`99999999999999999999`). `scriptIntValue` runs `int.parse` on the token's text, so each of the
/// four shapes below used to leave the compile gate as a `FormatException` - a crash in the editor
/// rather than a refusal - though `compileScriptDocument` promises it "never throws for a refused
/// text". They are pinned one test per shape: no throw, `ok == false`, and a refusal that quotes
/// the offending literal back.
library;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_write.dart';

ScriptDocumentCompile compile(String text) => compileScriptDocument(text);

void main() {
  group('a literal that is no whole number', () {
    test('a fractional subscript is refused, not thrown', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'number s = v[1.5]\n';
      final result = compile(text);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.ok, isFalse);
      expect(result.errors.first.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.first.line, 2);
      expect(result.errors.first.column, 14);
      expect(result.refusalText, contains('`1.5`'));
    });

    test('a subscript past `int` is refused, not thrown', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'number s = v[99999999999999999999]\n';
      final result = compile(text);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.ok, isFalse);
      expect(result.errors.first.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.first.line, 2);
      expect(result.errors.first.column, 14);
      expect(result.refusalText, contains('`99999999999999999999`'));
    });

    test('a fractional `vector<n>` length is refused, not thrown', () {
      const text = 'vector<1.5> v = [1, 2]\n'
          'number s = v[0]\n';
      final result = compile(text);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.ok, isFalse);
      expect(result.errors.first.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.first.line, 1);
      expect(result.errors.first.column, 8);
      expect(result.refusalText, contains('`1.5`'));
    });

    test('a fractional `matrix<r, c>` column count is refused, not thrown', () {
      const text = 'matrix<2, 1.5> m = [[1, 2]]\n'
          'number e = m[0, 0]\n';
      final result = compile(text);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.ok, isFalse);
      expect(result.errors.first.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.first.line, 1);
      expect(result.errors.first.column, 11);
      expect(result.refusalText, contains('`1.5`'));
    });

    // A subscript also takes a hex literal (`v[0x1]`), which the parser accepted before this
    // change and still does: the reader above is about the fraction and the overflow, not about
    // narrowing the grammar. Both index positions are proven, since the column reads the same way.
    test('a hex subscript still reads in both index positions', () {
      final vector = compile('vector<3> v = [1, 2, 3]\n'
          'number s = v[0x1]\n');
      debugPrint('hex vector: ok=${vector.ok} ${vector.summaryLine}');
      expect(vector.ok, isTrue);
      final matrix = compile('matrix<2, 2> m = [[1, 2], [3, 4]]\n'
          'number e = m[1, 0x1]\n');
      debugPrint('hex matrix: ok=${matrix.ok} ${matrix.summaryLine}');
      expect(matrix.ok, isTrue);
    });
  });
}
