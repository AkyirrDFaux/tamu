/// Where a call may sit inside a `switch`, through the one door every write uses -
/// `compileScriptDocument` (`lib/core/script_write.dart`).
///
/// The text compile lays a body out from the call graph the front end collects
/// (`_ProgramFrontEnd._collectCalls`, which scans statements and hands expressions to `_scanCalls`),
/// so every statement that can hold a call has to be walked there: a callee the walk misses is laid
/// out nowhere and `_Compiler._resolve` reads `_laidOut` out of range, which reaches the caller as a
/// `RangeError` rather than an image or a named refusal. A `switch` is
/// `switch "(" expression ")" ":" case+` (`Script Language.md:42,146`) whose arms hold statements
/// (`:158-160`), so the selector and every `case`/`default` body are call sites. A `case` line
/// carries a literal, never an expression (`:43,158`), so there is no third site.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart'
    show ScriptCompileFault, ScriptCompileRefused, compileScriptProgram;
import 'package:tamuapp/core/script_frontend.dart' show lexScript, parseScriptLines;
import 'package:tamuapp/core/script_write.dart';

ScriptDocumentCompile compile(String text) =>
    // The unoptimised lowering: these cases pin the stream the LOWERING writes.
    compileScriptDocument(text, optimize: false);

/// The compile's `Mnemonic parameter` listing, for a test that proves the lowering.
List<String> stream(ScriptDocumentCompile compile) => [
  for (final instruction in compile.compiled!.instructions)
    '${instruction.label} ${instruction.parameter}',
];

/// The laid-out function bodies as `name@entry`.
List<String> bodies(ScriptDocumentCompile compile) => [
  for (final function in compile.compiled!.functions)
    '${function.name}@${function.entry}',
];

/// One local function returning 1 - the smallest callee a switch can name.
const String one = '(number r) fn one():\n\treturn 1\n';

void main() {
  group('a call inside a switch', () {
    // The arm body is the statement list between `case 0:` and the next case (`:158`), so it is
    // walked exactly like a block's: `one` is an edge and its body follows main at instruction 12,
    // which is what `Call 12` names.
    test('a case body in the main program lowers, and `one` is laid out', () {
      final result = compile(
        '$one'
        'number mode = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tnumber q = one()\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 0', // mode := 0, cell 0
        'Store 0',
        'Push 0', // the selector, evaluated into its own cell
        'Store 1',
        'Push 1', // compare with the case's literal
        'PushImm 0',
        'Equal 0',
        'If 11', // no match: skip the arm
        'Call 12', // one()
        'Store 2', // q
        'Jump 11', // the arm ends here; no fall-through (`:160`)
        'Halt 0',
        'PushConst 0', // one's body: 1 in Q16.16 is pooled
        'Return 0',
      ]);
      expect(bodies(result), ['one@12']);
      expect(result.report!.frames, hasLength(2));
    });

    // `default` carries no value, so it has nothing to compare and its body runs after the cases
    // (`:158-160`) - the selector is still evaluated and stored once.
    test('a default body in the main program lowers', () {
      final result = compile(
        '$one'
        'number mode = 0\n'
        'switch (mode):\n'
        '\tdefault:\n'
        '\t\tnumber q = one()\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 0',
        'Store 0',
        'Push 0',
        'Store 1',
        'Call 7',
        'Store 2',
        'Halt 0',
        'PushConst 0',
        'Return 0',
      ]);
      expect(bodies(result), ['one@7']);
    });

    // A function's own body is a call site of that body, so the arm has to be walked per body and
    // not only from the main program: `f`'s frame is 1 cell (the selector) and `one` is laid out
    // first, at instruction 4, because `f` names it.
    test('a case body inside a function lowers, and `one` is laid out', () {
      final result = compile(
        '$one'
        '(number r) fn f(number mode):\n'
        '\tswitch (mode):\n'
        '\t\tcase 0:\n'
        '\t\t\treturn one()\n'
        '\t\tdefault:\n'
        '\t\t\treturn 0\n'
        'number n = f(0)\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 1', // f's frame base: the PullN index, pushed before the argument
        'PushImm 0', // f(0): the argument, then the call
        'Call 7',
        'Store 0', // n
        'Halt 0',
        'PushConst 0', // one's body
        'Return 0',
        'PullN 1', // mode into the frame
        'Push 1', // the selector
        'Store 2', // its own cell
        'Push 2',
        'PushImm 0', // case 0
        'Equal 0',
        'If 17', // no match: the default body
        'Call 5', // one()
        'Return 0',
        'Jump 19', // the arm ends here; no fall-through
        'PushImm 0', // default: return 0
        'Return 0',
      ]);
      expect(bodies(result), ['one@5', 'f@7']);
    });

    // The selector is evaluated once and stored, however many cases compare it (`:160`): one
    // `Call 12` at the top of main, then a `Push` of the stored cell per case.
    test('a call in the selector lowers, and runs once', () {
      final result = compile(
        '$one'
        'switch (one()):\n'
        '\tcase 0:\n'
        '\t\tnumber q = 2\n'
        '\tdefault:\n'
        '\t\tnumber q = 3\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'Call 12', // the selector, once
        'Store 0',
        'Push 0',
        'PushImm 0',
        'Equal 0',
        'If 9',
        'PushConst 0', // 2 in Q16.16 is pooled
        'Store 1',
        'Jump 11',
        'PushConst 1', // 3
        'Store 2',
        'Halt 0',
        'PushConst 2',
        'Return 0',
      ]);
      expect(bodies(result), ['one@12']);
      expect(stream(result).where((line) => line.startsWith('Call ')), ['Call 12']);
    });

    // The promise the front end makes: a callee in an arm that names no declared function is a
    // refusal with its line, never an exception out of the compile.
    test('an arm naming no declared function refuses with its line', () {
      final result = compile(
        '$one'
        'number mode = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tnumber q = nope()\n',
      );
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_COMPILE_NO_FUNCTION');
      expect(result.errors.single.line, 6);
      expect(result.refusalText, contains('neither a declared function nor a builtin'));
    });

    // A cycle through an arm is an edge like any other, so the call graph sees it: recursion is
    // refused by name, not as the "not proved before its caller" state the missing edge produced.
    // The analysis names it first - its own list walks an arm's body too now (card t_1cbec59f) -
    // and the compile's graph refuses the same tree when the checks are skipped, so a regression
    // in `_collectCalls` cannot hide behind the analysis's earlier refusal.
    test('a call cycle through a switch arm is a recursion refusal', () {
      const String text =
          '(number r) fn f(number mode):\n'
          '\tswitch (mode):\n'
          '\t\tcase 0:\n'
          '\t\t\treturn f(mode)\n'
          '\t\tdefault:\n'
          '\t\t\treturn 0\n'
          'number n = f(0)\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_COMPILE_RECURSION');
      expect(result.errors.single.line, 1);
      expect(result.errors.single.message, contains('f -> f'));

      // The same tree with the checks skipped: the edges `_collectCalls` built still carry the
      // arm's call, so the compile itself refuses the cycle.
      final lexed = lexScript(text);
      final tree = parseScriptLines(lines: lexed.lines, structNames: const {});
      expect(
        tree.program,
        isNotNull,
        reason: tree.diagnostics.map((diagnostic) => diagnostic.text).join('\n'),
      );
      expect(
        () => compileScriptProgram(tree.program!),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((refusal) => refusal.fault, 'fault', ScriptCompileFault.recursion)
              .having((refusal) => refusal.problem, 'problem', contains('f -> f')),
        ),
      );
    });
  });
}
