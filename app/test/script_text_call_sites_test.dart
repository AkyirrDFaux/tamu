/// Where a call may sit in an expression, through the one door every write uses -
/// `compileScriptDocument` (`lib/core/script_write.dart`).
///
/// The text compile lays a body out from the call graph the front end collects
/// (`_ProgramFrontEnd._scanCalls`), so every expression production that can hold a call has to be
/// an edge there: a callee the scan misses is laid out nowhere and `_Compiler._resolve` reads
/// `_laidOut` out of range, which reaches the caller as a `RangeError` rather than an image or a
/// named refusal. A struct literal's field value is `field-init = IDENT ":" expression`
/// (`Script Language.md:66`), so `{x: one(), y: 2}` is legal text and its callee is a call site.
///
/// `Script Language.md:63-65` bounds the other sites: a member call's subject is `IDENT "." IDENT`
/// and a subscript's index is "a number written in the text rather than a computed value"
/// (`:184`), so a call in either place is refused by the parser, and a bracketed literal holds
/// literals (`:90`), which the lowering refuses by name.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_write.dart';

ScriptDocumentCompile compile(String text) => compileScriptDocument(text);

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

/// A struct with two number fields and one local function returning 1, so a field value can be
/// `one()` - the smallest text that puts a call inside a struct literal.
const String head = 'struct pair:\n'
    '\tnumber x\n'
    '\tnumber y\n'
    '(number r) fn one():\n'
    '\treturn 1\n';

void main() {
  group('a call inside a struct literal field value', () {
    // The declaration initializer: the field's value is an expression, and the lowering stores it
    // one field at a time in the struct's declaration order (`Script Language.md:130-132`).
    test('a declaration initializer lowers, and `one` is laid out', () {
      final result = compile('${head}pair k = {x: one(), y: 2}\n');
      expect(result.ok, isTrue, reason: result.refusalText);
      // The callee's body follows the main program at instruction 5, which is what the `Call`
      // names: `Call 5 | Store 0` is x, `PushConst 0 | Store 1` is y.
      expect(stream(result), [
        'Call 5',
        'Store 0',
        'PushConst 0',
        'Store 1',
        'Halt 0',
        'PushConst 1',
        'Return 0',
      ]);
      expect(bodies(result), ['one@5']);
      expect(result.report!.frames, hasLength(2));
    });

    // The argument position: the literal needs no cell of its own, so the call site pushes the
    // callee's frame base - the index `PullN` reads as the DEEPEST word it pops (`Script.md:174`)
    // - and then each field's value in declaration order above it; the callee's `PullN` lands
    // both cells in its frame.
    test('an argument position lowers, and both functions are laid out', () {
      final result = compile(
        '$head'
        '(number r) fn take(pair p):\n'
        '\treturn p.x\n'
        'number n = take({x: one(), y: 2})\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 1', // take's frame base: the PullN index, deepest
        'Call 6', // x: one() pushes 1
        'PushConst 0', // y: 2 in Q16.16 is pooled
        'Call 8', // take(...)
        'Store 0',
        'Halt 0',
        'PushConst 1', // one's body
        'Return 0',
        'PullN 2', // the base and the literal's two cells into the frame
        'Push 1', // p.x
        'Return 0',
      ]);
      expect(bodies(result), ['one@6', 'take@8']);
    });

    // The order the literal is written in carries no meaning (`Script Language.md:130`): the
    // fields reach the cells in the struct's declaration order, so `x` is stored before `y`'s
    // call runs, though the text writes `y` first.
    test('the fields lower in declaration order, not written order', () {
      final written = compile('${head}pair k = {y: one(), x: 2}\n');
      expect(written.ok, isTrue, reason: written.refusalText);
      expect(stream(written).take(3), ['PushConst 0', 'Store 0', 'Call 5']);
    });

    // A function body's own declaration is a call site of that body, so the edge has to be
    // collected per body and not only from the main program.
    test('a local declaration inside a function lowers', () {
      final result = compile(
        '$head'
        '(number r) fn f():\n'
        '\tpair k = {x: one(), y: 2}\n'
        '\treturn k.x\n'
        'number n = f()\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(bodies(result), ['one@3', 'f@5']);
      expect(stream(result).where((line) => line.startsWith('Call ')), [
        'Call 5',
        'Call 3',
      ]);
    });

    // The promise the front end makes: a field value that names no declared function is a
    // refusal with its line, never an exception out of the compile.
    test('a field value naming no function refuses with its name and line', () {
      final result = compile('${head}pair k = {x: nope(), y: 2}\n');
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_COMPILE_NO_FUNCTION');
      expect(result.errors.single.line, 6);
      expect(result.refusalText, contains('neither a declared function nor a builtin'));
    });
  });

  group('the other places a call can sit outside a statement expression', () {
    // `member-call = IDENT "." IDENT` (`Script Language.md:63`): a call's result is not a name,
    // so `one().floor()` is not legal text.
    test('a call as a member call\'s subject is a parse refusal', () {
      final result = compile('${head}number n = one().floor()\n');
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.single.line, 6);
      expect(result.errors.single.column, 17);
    });

    // `Script Language.md:184`: "A subscript's index is a number written in the text rather than
    // a computed value", so `v[one()]` is refused where it is written.
    test('a call as a subscript\'s index is a parse refusal', () {
      final result = compile('${head}vector<2> v = [1, 2]\nnumber n = v[one()]\n');
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.single.line, 7);
      expect(result.errors.single.column, 14);
      expect(result.errors.single.message, contains('written in the text'));
    });

    // `Script Language.md:90`: a bracketed literal fills a vector's elements, and the lowering
    // reads each element as a literal - so a call there is a named refusal, not a crash.
    test('a call as a bracketed literal\'s element refuses with its name and line', () {
      final result = compile('${head}vector<2> v = [one(), 2]\n');
      expect(result.ok, isFalse);
      expect(result.refusal!.name, 'SCRIPT_COMPILE_MALFORMED');
      expect(result.refusal!.line, 6);
      expect(result.refusal!.message, contains('bracketed literal holds literals'));
    });
  });
}
