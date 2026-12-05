import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_ast.dart';
import 'package:tamuapp/core/script_correction.dart';
import 'package:tamuapp/core/script_diagnostics.dart';
import 'package:tamuapp/core/script_lexer.dart';
import 'package:tamuapp/core/script_scope.dart';
import 'package:tamuapp/core/script_write.dart';

const _setup = ScriptSetup(
  blocks: [
    ScriptSetupBlock(
      name: 'Panel',
      fields: [
        ScriptSetupField(name: 'Frame', type: ScriptType.number()),
        ScriptSetupField(
          name: 'Sample',
          type: ScriptType.vector(2),
          keys: [ScriptType.number(), ScriptType.number()],
        ),
      ],
    ),
  ],
);

/// The one correction [text] offers under [name] - and a failure when it offers none.
ScriptCorrection _only(
  String text,
  String name, {
  ScriptSetup setup = _setup,
}) {
  final offers = scriptCorrections(text, setup: setup)
      .where((correction) => correction.name == name)
      .toList();
  expect(
    offers,
    hasLength(1),
    reason:
        'expected one $name in\n$text\nand got: '
        '${scriptCorrections(text, setup: setup).join('\n')}',
  );
  return offers.single;
}

void main() {
  group('one correction per rule, with the reason it gives', () {
    test('`=` where `:=` belongs: the line links a field, not stores a value', () {
      const text = 'number x = 0\nlux = @Panel.Frame\n';
      final correction = _only(text, ScriptCorrectionNames.linkNotStore);
      expect(correction.replacement, ':=');
      expect(text.substring(correction.start, correction.end), '=');
      expect(
        correction.applied(text),
        'number x = 0\nlux := @Panel.Frame\n',
      );
      expect(correction.reason, contains('`=` stores a value'));
      expect(correction.reason, contains('`:=`'));
      expect(correction.reason, contains('links the name to the block field'));
      // The reason is for a reader: no compiler name leaks into the sentence.
      expect(correction.reason, isNot(contains('SCRIPT_')));
    });

    test('`:=` where `=` belongs: the right side is a value, not a field', () {
      const text = 'index total = 0\ntotal := 3\n';
      final correction = _only(text, ScriptCorrectionNames.storeNotLink);
      expect(correction.replacement, '=');
      expect(text.substring(correction.start, correction.end), ':=');
      expect(correction.applied(text), 'index total = 0\ntotal = 3\n');
      expect(correction.reason, contains('`:=` links a name to a block field'));
      expect(correction.reason, contains('`=` is the form that stores a value'));
    });

    test('`and` becomes `&&`, with the symbol rule as the reason', () {
      const text = 'bool a = true and false\n';
      final correction = _only(text, ScriptCorrectionNames.wordOperator);
      expect(correction.replacement, '&&');
      expect(text.substring(correction.start, correction.end), 'and');
      expect(correction.applied(text), 'bool a = true && false\n');
      expect(correction.reason, contains('no word forms'));
      expect(correction.reason, contains('`&&`'));
    });

    test('`or` becomes `||` and `not` becomes `!`', () {
      final or = _only('bool a = false or true\n', ScriptCorrectionNames.wordOperator);
      expect(or.replacement, '||');
      final not = _only(
        'bool a = true\nbool b = not a\n',
        ScriptCorrectionNames.wordOperator,
      );
      expect(not.replacement, '!');
      expect(not.applied('bool a = true\nbool b = not a\n'),
          'bool a = true\nbool b = ! a\n');
    });

    test('a fraction where an index is required takes the member form', () {
      const text = 'index i = 2.5\n';
      final correction = _only(text, ScriptCorrectionNames.indexWhole);
      expect(correction.replacement, '2');
      expect(text.substring(correction.start, correction.end), '2.5');
      expect(correction.applied(text), 'index i = 2\n');
      expect(correction.reason, contains('an index is a whole count'));
      expect(correction.reason, contains('.floor()'));
      // The corrected text is a program the compiler accepts - the rewrite is not a guess.
      final compile = compileScriptDocument(correction.applied(text));
      expect(compile.ok, isTrue, reason: compile.refusalText);
    });

    test('a number-valued name where an index is required takes the member form', () {
      const text = 'number n = 1.5\nindex i = n\n';
      final correction = _only(text, ScriptCorrectionNames.indexWhole);
      expect(correction.replacement, 'n.floor()');
      expect(correction.applied(text), 'number n = 1.5\nindex i = n.floor()\n');
      final compile = compileScriptDocument(correction.applied(text));
      expect(compile.ok, isTrue, reason: compile.refusalText);
    });

    test('an out-of-range literal index is a refusal with the bound, not a rewrite', () {
      const text = 'vector<3> v = [1, 2, 3]\nnumber e = v[3]\n';
      final correction = _only(text, ScriptCorrectionNames.indexRange);
      expect(correction.applies, isFalse);
      expect(correction.replacement, isNull);
      // Nothing to rewrite: applying it leaves the document alone.
      expect(correction.applied(text), text);
      expect(correction.reason, contains('the subscript 3'));
      expect(correction.reason, contains('vector<3>'));
      expect(correction.reason, contains('the last index is 2'));
      // And the compiler says the same thing: the offer and the refusal agree.
      final compile = compileScriptDocument(text);
      expect(compile.ok, isFalse);
      expect(
        compile.errors.map((error) => error.name),
        contains(ScriptDiagnostics.indexRange),
      );
      expect(
        compile.errors.firstWhere((error) => error.name == ScriptDiagnostics.indexRange)
            .message,
        contains('outside `vector<3>`'),
      );
    });

    test('a matrix column past its bound is refused with the column count', () {
      const text = 'matrix<2, 2> m = [[1, 2], [3, 4]]\nnumber e = m[0, 2]\n';
      final correction = _only(text, ScriptCorrectionNames.indexRange);
      expect(correction.applies, isFalse);
      expect(correction.reason, contains('the column 2'));
      expect(correction.reason, contains('the last index is 1'));
    });

    test('a fractional subscript takes its whole part, and the result compiles', () {
      const text = 'vector<3> v = [1, 2, 3]\nnumber s = v[1.5]\n';
      final correction = _only(text, ScriptCorrectionNames.indexWhole);
      expect(correction.replacement, '1');
      expect(text.substring(correction.start, correction.end), '1.5');
      expect(
        correction.applied(text),
        'vector<3> v = [1, 2, 3]\nnumber s = v[1]\n',
      );
      expect(correction.reason, contains('an index is a whole count'));
      expect(correction.reason, contains('1.5 is a fraction'));
      expect(correction.reason, contains('.floor()'));
      // The rewrite is not a guess: the compiler accepts the document it produces.
      final compile = compileScriptDocument(correction.applied(text));
      expect(compile.ok, isTrue, reason: compile.refusalText);
    });

    test('a fractional subscript past the bound is refused with the bound, not rewritten', () {
      const text = 'vector<3> v = [1, 2, 3]\nnumber s = v[3.5]\n';
      final correction = _only(text, ScriptCorrectionNames.indexRange);
      expect(correction.applies, isFalse);
      expect(correction.replacement, isNull);
      expect(correction.reason, contains('a fraction'));
      expect(correction.reason, contains('the last index is 2'));
    });

    test('a name one keystroke from a declared one is suggested, never replaced', () {
      const text = 'number count = 0\ncount = cuont + 1\n';
      final correction = _only(text, ScriptCorrectionNames.nearName);
      expect(correction.replacement, 'count');
      expect(correction.reason, contains('declares no `cuont`'));
      expect(correction.reason, contains('`count` is one keystroke away'));
      expect(correction.reason, contains('suggested'));
    });

    test('a name one keystroke from two declared ones is not suggested at all', () {
      const text = 'number count = 0\nnumber mount = 0\nnumber x = fount + 1\n';
      final offers = scriptCorrections(text)
          .where((correction) => correction.name == ScriptCorrectionNames.nearName);
      expect(offers, isEmpty);
    });
  });

  group('the offers are offers', () {
    test('every correction is a range in the document and nothing is changed behind the caller',
        () {
      const text =
          'number count = 0\ncount = cuont + 1\nlux = @Panel.Frame\nbool a = true and not false\n';
      final corrections = scriptCorrections(text, setup: _setup);
      expect(corrections, isNotEmpty);
      for (final correction in corrections) {
        expect(correction.start, greaterThanOrEqualTo(0));
        expect(correction.end, greaterThan(correction.start));
        expect(correction.end, lessThanOrEqualTo(text.length));
        expect(correction.line, greaterThan(0));
        expect(correction.column, greaterThan(0));
        expect(correction.reason, isNotEmpty);
        expect(correction.reason, isNot(contains('SCRIPT_')));
      }
      // Applying is an explicit act: the same function called twice returns the same text.
      expect(scriptCorrections(text, setup: _setup).length, corrections.length);
    });

    test('a correction replaces one token, never a line', () {
      const text = 'number count = 0\ncount = cuont + 1\n';
      final correction = _only(text, ScriptCorrectionNames.nearName);
      expect(
        correction.end - correction.start,
        'cuont'.length,
        reason: 'the range is the written name and nothing else',
      );
    });

    test('the offers come back in source order', () {
      const text = 'bool a = true and not false\nlux = @Panel.Frame\n';
      final corrections = scriptCorrections(text, setup: _setup);
      final starts = [for (final correction in corrections) correction.start];
      final sorted = [...starts]..sort();
      expect(starts, sorted);
    });

    test('a correct document invites no correction', () {
      const text =
          'const number gain = 2\nnumber total = 0\nlux := @Panel.Frame\n'
          'total = gain * 2\nif (total > 0):\n\ttotal = total - 1\n';
      expect(scriptCorrections(text, setup: _setup), isEmpty);
    });
  });

  // The lexer's `decimal` kind also spells a fraction, and `scriptIntValue` throws on one. The
  // editor calls these functions on every caret move from an unguarded listener, so a fractional
  // length or subscript must answer with a result - never an exception.
  group('a fractional length or subscript never ends the front end', () {
    const documents = [
      'vector<1.5> v = [1, 2]\nnumber s = v[0]\n',
      'matrix<2, 1.5> m = [[1, 2], [3, 4]]\nnumber e = m[0, 0]\n',
      'vector<1. v = [1, 2]\nnumber s = v[0]\n',
      'vector<3> v = [1, 2, 3]\nnumber s = v[1.5]\n',
      'vector<3> v = [1, 2, 3]\nnumber s = v[3.5]\n',
    ];

    test('scriptCorrections answers each document with a list', () {
      for (final text in documents) {
        expect(
          () => scriptCorrections(text, setup: _setup),
          returnsNormally,
          reason: text,
        );
        expect(scriptCorrections(text, setup: _setup), isA<List<ScriptCorrection>>());
      }
    });

    test('scriptTypeAt reads a fractional length as no type at all', () {
      final vector = lexScript('vector<1.5> v = [1, 2]\n');
      expect(scriptTypeAt(vector.lines.first.tokens, 0), isNull);
      final matrix = lexScript('matrix<2, 1.5> m = [[1, 2], [3, 4]]\n');
      expect(scriptTypeAt(matrix.lines.first.tokens, 0), isNull);
      // The whole-number form is still a type: the guard narrows nothing legal.
      final whole = lexScript('vector<2> v = [1, 2]\n');
      expect(scriptTypeAt(whole.lines.first.tokens, 0)?.type, const ScriptType.vector(2));
    });
  });

  // The same readers also run on a literal past `int`'s range: `int.parse` throws there too, and
  // the lexer spells such a literal as a plain `decimal` (`99999999999999999999`). A caret inside
  // it must answer, not end the pane; the correction refuses the index by name with the bound.
  group('a literal too large for int never ends the front end', () {
    const documents = [
      'vector<99999999999999999999> v = [1, 2]\nnumber s = v[0]\n',
      'matrix<99999999999999999999, 2> m = [[1, 2]]\nnumber e = m[0, 0]\n',
      'matrix<2, 99999999999999999999> m = [[1, 2]]\nnumber e = m[0, 0]\n',
      'vector<3> v = [1, 2, 3]\nnumber s = v[99999999999999999999]\n',
      'vector<3> v = [1, 2, 3]\nnumber s = v[99999999999999999999.5]\n',
    ];

    test('scriptCorrections answers each document with a list', () {
      for (final text in documents) {
        expect(
          () => scriptCorrections(text, setup: _setup),
          returnsNormally,
          reason: text,
        );
        expect(scriptCorrections(text, setup: _setup), isA<List<ScriptCorrection>>());
      }
    });

    test('an oversized subscript is refused with the bound and nothing is written', () {
      const text = 'vector<3> v = [1, 2, 3]\nnumber s = v[99999999999999999999]\n';
      final correction = _only(text, ScriptCorrectionNames.indexRange);
      expect(correction.applies, isFalse);
      expect(correction.replacement, isNull);
      expect(correction.reason, contains('the last index is 2'));
    });

    test('a fraction whose whole part is past int is refused, not narrowed', () {
      const text = 'vector<3> v = [1, 2, 3]\nnumber s = v[99999999999999999999.5]\n';
      final correction = _only(text, ScriptCorrectionNames.indexRange);
      expect(correction.applies, isFalse);
      expect(correction.replacement, isNull);
      expect(correction.reason, contains('a fraction'));
      expect(correction.reason, contains('the last index is 2'));
    });

    test('scriptTypeAt reads an oversized length as no type, and keeps whole ones', () {
      final vector = lexScript('vector<99999999999999999999> v = [1, 2]\n');
      expect(scriptTypeAt(vector.lines.first.tokens, 0), isNull);
      final matrix = lexScript('matrix<2, 99999999999999999999> m = [[1, 2]]\n');
      expect(scriptTypeAt(matrix.lines.first.tokens, 0), isNull);
      // The whole-number form is still a type: the guard narrows nothing legal.
      final whole = lexScript('vector<2> v = [1, 2]\n');
      expect(scriptTypeAt(whole.lines.first.tokens, 0)?.type, const ScriptType.vector(2));
    });
  });
}
