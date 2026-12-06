/// What the three statement walkers beside `_collectCalls` see inside a `switch` arm.
///
/// `Script Language.md:166-168` makes a `case`/`default` body a statement list, so a walk that
/// steps into an `if`/`while`/`for` body has to step into an arm's body too. The walkers here
/// decide things other than the call graph:
///
/// - `_ProgramFrontEnd._writesName` is the proof behind `_tripCount`, which decides whether a
///   counted `for` may be unrolled. A counter the arm writes is a write the loop's own passes run,
///   so the trip count is not known and the loop keeps its back edge. Before the switch case the
///   proof missed the arm and five copies of the arm's `i = 3` were laid out, each followed by the
///   unrolled step that overwrote it - a miscompile of text that compiled.
/// - `_ProgramFrontEnd._fillLiteralValues` decides which top-level names the compile may read as a
///   literal (a loop's start or step amount). A name the arm stores is not a literal.
/// - `scriptProgramWarnings` re-walks a tree the analysis already ran on; a loop inside an arm is a
///   loop, so it warns there like a loop in a block.
///
/// `case` values are literals (`:43,166`) and the selector is an expression, so neither carries a
/// store: only the bodies are walked for a write.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart' show scriptProgramWarnings;
import 'package:tamuapp/core/script_frontend.dart' show parseScriptText;
import 'package:tamuapp/core/script_write.dart';

ScriptDocumentCompile compile(String text) =>
    // The unoptimised lowering: these cases pin the stream the LOWERING writes.
    compileScriptDocument(text, optimize: false);

/// The compile's `Mnemonic parameter` listing, for a test that proves the lowering.
List<String> stream(ScriptDocumentCompile result) => [
  for (final instruction in result.compiled!.instructions)
    '${instruction.label} ${instruction.parameter}',
];

/// One local function returning 1, so an arm can hold a call without changing the shape under
/// test.
const String one = '(number r) fn one():\n\treturn 1\n';

void main() {
  group('a `for` whose counter a switch arm writes', () {
    // The loop is `i < 5` from 0 by 1, but its body can leave `i` as 3: the arm writes the
    // counter, so the passes are not the constant 0,1,2,3,4 the unroll would lay down. The loop
    // keeps one back edge, the arm runs once per pass, and the step is the text's own `i = i + 1`.
    test('is a real loop, not five unrolled passes', () {
      final result = compile(
        'number t = 0\n'
        'for (index i = 0, i < 5, i = i + 1):\n'
        '\tswitch (i):\n'
        '\t\tcase 0:\n'
        '\t\t\ti = 3\n'
        '\t\tdefault:\n'
        '\t\t\tt = t + 1\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 0', // t := 0, cell 0
        'Store 0',
        'PushImm 0', // i := 0, cell 1 (the counter)
        'Store 1',
        'Push 1', // the condition, `i < 5`
        'PushImm 5',
        'Less 0',
        'While 27', // no trip count: the back edge is at 26
        'Push 1', // the selector, stored once
        'Store 2',
        'Push 2',
        'PushImm 0', // case 0
        'Equal 0',
        'If 17', // no match: the default arm
        'PushImm 3', // the arm's `i = 3` - one copy, not five
        'Store 1',
        'Jump 21', // the arm ends here; no fall-through
        'Push 0', // default: `t = t + 1`
        'PushConst 0',
        'Add 2',
        'Store 0',
        'Push 1', // the text's own step, once
        'PushImm 1',
        'Add 2',
        'Store 1',
        'Yield 0', // the loop's one back edge
        'Jump 4',
        'Halt 0',
      ]);
      expect(stream(result).where((line) => line == 'PushImm 3'), hasLength(1));
      expect(stream(result).where((line) => line == 'Yield 0'), hasLength(1));
    });

    // A `default` arm is a body like a `case`'s (`:168`), so the same proof sees its write.
    test('is a real loop when the write is in a `default` arm', () {
      final result = compile(
        'number t = 0\n'
        'for (index i = 0, i < 4, i = i + 1):\n'
        '\tswitch (i):\n'
        '\t\tcase 0:\n'
        '\t\t\tt = t + 1\n'
        '\t\tdefault:\n'
        '\t\t\ti = 9\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 0',
        'Store 0',
        'PushImm 0',
        'Store 1',
        'Push 1',
        'PushImm 4',
        'Less 0',
        'While 27',
        'Push 1',
        'Store 2',
        'Push 2',
        'PushImm 0',
        'Equal 0',
        'If 19',
        'Push 0', // case 0: `t = t + 1`
        'PushConst 0',
        'Add 2',
        'Store 0',
        'Jump 21',
        'PushImm 9', // default: the arm's `i = 9`, one copy
        'Store 1',
        'Push 1',
        'PushImm 1',
        'Add 2',
        'Store 1',
        'Yield 0',
        'Jump 4',
        'Halt 0',
      ]);
    });

    // No over-refusal, and no over-change: arms that only *read* the counter leave the proof
    // exactly where it was, so the loop is still unrolled, pass by pass, with the counter written
    // as a constant each time (`PushImm 0`, `PushImm 1`, ...).
    test('still unrolls 5 passes when the arms only read the counter', () {
      final result = compile(
        'number t = 0\n'
        'for (index i = 0, i < 5, i = i + 1):\n'
        '\tswitch (i):\n'
        '\t\tcase 0:\n'
        '\t\t\tt = t + 1\n'
        '\t\tdefault:\n'
        '\t\t\tt = t - 1\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      expect(listing, hasLength(88));
      expect(listing.where((line) => line.startsWith('While')), isEmpty);
      expect(listing.where((line) => line == 'Yield 0'), isEmpty);
      // Five unrolled passes: each writes the counter's own constant once.
      expect(
        listing.where((line) => line == 'Store 1'),
        hasLength(5),
      );
      expect(listing.sublist(0, 8), [
        'PushImm 0',
        'Store 0',
        'PushImm 0', // pass 0: i := 0
        'Store 1',
        'Push 1',
        'Store 2',
        'Push 2',
        'PushImm 0',
      ]);
      expect(listing.last, 'Halt 0');
      // And the image is the one HEAD wrote: 388 bytes, byte for byte (the probe compares them).
      expect(result.image, hasLength(388));
    });
  });

  group('a name a switch arm stores', () {
    // `step` is declared `1` and stored `2` inside an arm, so the compile may not read `step` as
    // the loop's step amount: the loop keeps its back edge and evaluates `i + step` at run time.
    test('is not read as a literal step amount', () {
      final result = compile(
        'number step = 1\n'
        'number t = 0\n'
        'switch (t):\n'
        '\tcase 0:\n'
        '\t\tstep = 2\n'
        'for (index i = 0, i < 6, i = i + step):\n'
        '\tt = t + 1\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushConst 0', // step := 1 (the declaration's own literal)
        'Store 0',
        'PushImm 0',
        'Store 1',
        'Push 1', // the switch's selector
        'Store 2',
        'Push 2',
        'PushImm 0',
        'Equal 0',
        'If 13',
        'PushConst 1', // step := 2, inside the arm
        'Store 0',
        'Jump 13',
        'PushImm 0', // i := 0
        'Store 3',
        'Push 3', // `i < 6`
        'PushImm 6',
        'Less 0',
        'While 31', // one back edge: no unroll
        'Push 1', // `t = t + 1`
        'PushConst 0',
        'Add 2',
        'Store 1',
        'Push 3', // the step, read from `step` at run time
        'IntToNumber 0',
        'Push 0',
        'Add 2',
        'NumberToInt 0',
        'Store 3',
        'Yield 0',
        'Jump 15',
        'Halt 0',
      ]);
    });

    // A bound name is read by the analysis too, which already warned about this loop, so the
    // lowering here is what HEAD writes - unchanged, and pinned so a later walker change shows up.
    test('as a loop bound keeps the loop the analysis already kept', () {
      final result = compile(
        'number n = 5\n'
        'number t = 0\n'
        'switch (t):\n'
        '\tcase 0:\n'
        '\t\tn = 2\n'
        'for (index i = 0, i < n, i = i + 1):\n'
        '\tt = t + 1\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushConst 0',
        'Store 0',
        'PushImm 0',
        'Store 1',
        'Push 1',
        'Store 2',
        'Push 2',
        'PushImm 0',
        'Equal 0',
        'If 13',
        'PushConst 1',
        'Store 0',
        'Jump 13',
        'PushImm 0',
        'Store 3',
        'Push 3',
        'IntToNumber 0',
        'Push 0',
        'Less 0',
        'While 30',
        'Push 1',
        'PushConst 2',
        'Add 2',
        'Store 1',
        'Push 3',
        'PushImm 1',
        'Add 2',
        'Store 3',
        'Yield 0',
        'Jump 15',
        'Halt 0',
      ]);
    });
  });

  // `scriptProgramWarnings` is the warning list for a caller that holds a tree rather than the
  // text, so it has to find the same loops the analysis wrote warnings for - including the ones
  // inside an arm.
  test('scriptProgramWarnings walks a loop inside a switch arm', () {
    const text =
        'number t = 0\n'
        'number mode = 1\n'
        'switch (mode):\n'
        '\tcase 1:\n'
        '\t\twhile (t < 3):\n'
        '\t\t\tt = t + 1\n';
    final result = compile(text);
    expect(result.ok, isTrue, reason: result.refusalText);
    expect(result.warnings.map((w) => '${w.name}@${w.line}'), ['SCRIPT_COMPILE_TRIP_COUNT@5']);

    final program = parseScriptText(text).program!;
    final helper = scriptProgramWarnings(program);
    expect(helper.map((w) => '${w.name}@${w.line}'), ['SCRIPT_COMPILE_TRIP_COUNT@5']);
    expect(helper.single.message, contains('the `while` on line 5'));
    // A warning is not a refusal: the arm still lowers, byte for byte as before.
    expect(stream(result), [
      'PushImm 0',
      'Store 0',
      'PushConst 0',
      'Store 1',
      'Push 1',
      'Store 2',
      'Push 2',
      'PushConst 0',
      'Equal 0',
      'If 21',
      'Push 0',
      'PushConst 1',
      'Less 0',
      'While 20',
      'Push 0',
      'PushConst 0',
      'Add 2',
      'Store 0',
      'Yield 0',
      'Jump 10',
      'Jump 21',
      'Halt 0',
    ]);
  });

  // The promise the walkers make together: no shape of switch arm reaches the caller as an
  // exception instead of an image or a named refusal.
  test('no shape of arm content throws out of compileScriptDocument', () {
    const shapes = [
      'number t = 0\nfor (index i = 0, i < 3, i = i + 1):\n\tswitch (i):\n\t\tcase 0:\n\t\t\ti = 1\n',
      'number n = 0\nswitch (n):\n\tdefault:\n\t\twhile (n < 2):\n\t\t\tn = n + 1\n',
      '$one'
          'number t = 0\n'
          'for (index i = 0, i < 4, i = i + 1):\n'
          '\tswitch (i):\n'
          '\t\tcase 0:\n'
          '\t\t\tt = one()\n'
          '\t\tdefault:\n'
          '\t\t\tnumber q = 1\n',
    ];
    for (final text in shapes) {
      final result = compile(text);
      expect(result.ok || result.refusalText.isNotEmpty, isTrue, reason: text);
    }
  });
}
