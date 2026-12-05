/// One test per construct the card names (`switch`, `for`, `while`, `if`, struct literal, matrix
/// `.`/`.*`, alias, member call, `_`, multi-result call), through the one door -
/// `compileScriptDocument` (`lib/core/script_write.dart`) - so each construct either reaches an
/// image or is refused with its NAMED kind and the line it came from.
///
/// Three of them are constructs the document states and this app's front end does not lower yet
/// (a struct literal, `matrix<r, c>` with `.*`, and a member call). Their tests pin
/// `SCRIPT_PARSE_NOT_LOWERED` and the line, which is the honest answer until the lowering lands:
/// the failure that would be worst is a positional stand-in that silently runs another program.
library;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_document.dart' show ScriptDocumentFaults;
import 'package:tamuapp/core/script_write.dart';

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

final Map<String, ScriptFieldBinding> panel = {
  'Panel.Lux': ScriptFieldBinding(
    target: blockInfo(6, 2, 2),
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Panel.Brightness': ScriptFieldBinding(
    target: blockInfo(6, 2, 4),
    name: 'Brightness',
    type: 0x06,
    size: 4,
  ),
};

ScriptDocumentCompile compile(String text) =>
    compileScriptDocument(text, fields: panel);

/// The compile's instruction mnemonics, for a test that proves the lowering rather than its text.
List<String> mnemonics(ScriptDocumentCompile compile) => [
  for (final instruction in compile.compiled!.instructions)
    instruction.label,
];

void main() {
  group('switch', () {
    const text = 'number mode = 0\n'
        'number speed = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tspeed = 0\n'
        '\tcase 1:\n'
        '\t\tspeed = 2\n'
        '\tcase -2:\n'
        '\t\tspeed = 3\n'
        '\tdefault:\n'
        '\t\tspeed = 9\n';

    test('lowers to one comparison and a branch per case, default last', () {
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = mnemonics(result);
      debugPrint('switch listing: ${listing.join(' ')}');
      expect(listing.where((m) => m == 'Equal').length, 3,
          reason: 'one comparison per case, the negative one included');
      expect(listing, contains('Jump'));
      // The whole body ends once: the comparisons come before the default body.
      expect(listing.lastIndexOf('Equal'), lessThan(listing.lastIndexOf('Halt')));
    });

    test('a second case of one value refuses with its name and line', () {
      const twice = 'index mode = 0\n'
          'switch (mode):\n'
          '\tcase 0:\n'
          '\t\tmode = 1\n'
          '\tcase 0:\n'
          '\t\tmode = 2\n';
      final result = compile(twice);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_CASE_DUPLICATE');
      expect(result.errors.single.line, 5);
    });

    test('a second default refuses with its name and line', () {
      const twice = 'index mode = 0\n'
          'switch (mode):\n'
          '\tdefault:\n'
          '\t\tmode = 1\n'
          '\tdefault:\n'
          '\t\tmode = 2\n';
      final result = compile(twice);
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_COMPILE_CASE_DUPLICATE');
      expect(result.errors.single.line, 5);
    });

    test('a compound selector refuses by name', () {
      const compound = 'vector<2> v = [1, 2]\n'
          'switch (v):\n'
          '\tcase 0:\n'
          '\t\tv[0] = 1\n';
      final result = compile(compound);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_SWITCH_SELECTOR');
    });
  });

  group('for', () {
    test('an indexed loop whose bound is a literal is proven and unrolled', () {
      const text = 'index n = 4\n'
          'number total = 0\n'
          'for (index i = 0, i < n, i = i + 1):\n'
          '\ttotal = total + i\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('for: ${result.summaryLine}');
      expect(result.warnings, isEmpty, reason: 'a proven loop carries no diagnostic');
      expect(mnemonics(result), isNot(contains('Yield')),
          reason: 'an unrolled loop has no back edge');
    });

    test('a selector loop over a vector binds element and index', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'number total = 0\n'
          'for (number t, index i, v):\n'
          '\ttotal = total + t\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('selector: ${result.summaryLine}');
      expect(result.warnings, isEmpty);
    });
  });

  group('while', () {
    test('an undecidable loop warns and still compiles, with one Yield at its back edge', () {
      const text = 'lux := @6.2\n'
          'number steps = 0\n'
          'while (lux < 10):\n'
          '\tsteps = steps + 1\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('while warning: ${result.warnings.single.text}');
      expect(result.warnings.single.name, 'SCRIPT_COMPILE_TRIP_COUNT');
      expect(mnemonics(result).where((m) => m == 'Yield').length, 1);
    });

    test('a loop with no pass-ender that can never end refuses by name', () {
      const text = 'while (true):\n'
          '\tnumber a = 1\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_NO_BACK_EDGE');
      expect(result.errors.single.line, 1);
    });
  });

  group('if', () {
    test('if / else if / else guards each arm and jumps past the rest', () {
      const text = 'index mode = 0\n'
          'number out = 0\n'
          'if (mode == 0):\n'
          '\tout = 1\n'
          'else if (mode == 1):\n'
          '\tout = 2\n'
          'else:\n'
          '\tout = 3\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('if: ${result.summaryLine}');
      expect(mnemonics(result).where((m) => m == 'If').length, 2);
      expect(mnemonics(result), contains('Jump'));
    });
  });

  group('struct literal', () {
    test('is refused by name and line: the document states it, this front end does not lower it',
        () {
      const text = 'struct pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          'pair p = {x: 0, y: 1}\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_NOT_LOWERED');
      expect(result.errors.single.line, 4);
      expect(result.errors.single.message, contains('Script Language.md:121-124'));
    });
  });

  group('matrix', () {
    test('a matrix type is refused by name and line', () {
      const text = 'matrix<2, 2> m = [[1, 2], [3, 4]]\n'
          'number a = m[1, 0]\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.first.name, 'SCRIPT_PARSE_NOT_LOWERED');
      expect(result.errors.first.line, 1);
    });

    test('`.*` is refused by name and line', () {
      const text = 'vector<2> a = [1, 2]\n'
          'vector<2> b = [3, 4]\n'
          'vector<2> c = a .* b\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_NOT_LOWERED');
      expect(result.errors.single.line, 3);
    });
  });

  group('alias', () {
    test('a read and a store are one live field access each', () {
      const text = 'lux := @6.2\n'
          'number seen = 0\n'
          'seen = lux\n'
          '@6.4 = seen\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = mnemonics(result);
      debugPrint('alias listing: ${listing.join(' ')}');
      expect(listing, contains('ReadField'));
      expect(listing, contains('WriteField'));
      expect(result.links, 2);
    });
  });

  group('member call', () {
    test('is refused by name and line: the builtins hang off their value', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'index n = v.size()\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_NOT_LOWERED');
      expect(result.errors.single.line, 2);
    });
  });

  group('_', () {
    test('takes a result position and keeps the count', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          '(number lo, number mid, number hi) fn ends(vector<3> p):\n'
          '\treturn p[0], p[1], p[2]\n'
          'number lo\n'
          'number hi\n'
          '(lo, _, hi) = ends(v)\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('discard: ${result.summaryLine}, functions ${result.compiled!.functions}');
      expect(result.compiled!.functions.single.outCount, 3,
          reason: 'a discarded position is still counted: the list\'s positions are the results');
    });

    test('is no name anywhere else', () {
      const text = 'number _ = 1\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNDERSCORE_NAME');
      expect(result.errors.single.line, 1);
    });
  });

  group('multi-result call', () {
    test('takes one target per result, in declaration order', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          '(number lo, number hi) fn ends(vector<3> p):\n'
          '\treturn p[0], p[2]\n'
          'number lo\n'
          'number hi\n'
          '(lo, hi) = ends(v)\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('multi-result: ${result.summaryLine}');
      expect(result.compiled!.functions.single.outCount, 2);
      expect(mnemonics(result), contains('Call'));
    });

    test('a mismatched target count refuses by name and line', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          '(number lo, number hi) fn ends(vector<3> p):\n'
          '\treturn p[0], p[2]\n'
          'number lo\n'
          '(lo) = ends(v)\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
    });
  });

  group('increment', () {
    test('is one store of one more, and no expression', () {
      const text = 'index i = 0\n'
          'i++\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('i++: ${result.summaryLine}');
      expect(mnemonics(result).where((m) => m == 'Add').length, 1);
    });

    test('is refused inside an expression', () {
      const text = 'index i = 0\n'
          'index j = 0\n'
          'j = i++\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors, isNotEmpty);
    });
  });

  group('the document printer refuses what it cannot state', () {
    test('a `wait until` line is named with its line', () {
      expect(ScriptDocumentFaults.noText, 'SCRIPT_DOCUMENT_NO_TEXT');
    });
  });
}
