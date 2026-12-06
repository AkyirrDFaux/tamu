/// A store written inside a `switch` arm is a store, and a call written in one is a call.
///
/// `Script Language.md:166-168` makes a `case`/`default` body a statement list, so a walk that
/// steps into an `if`/`while`/`for` body has to step into an arm's body too. Two walkers were still
/// missing that case after fd918b3:
///
/// - `_ProgramFrontEnd._scanStoredAliases` decides which alias names the body stores into, and the
///   compile refuses a store into a read-only field by NAME (`Script Language.md:104`). An arm was
///   invisible to it, so `v := @Panel.Locked` + `switch (mode): case 0: v = 1` compiled to a
///   `WriteField` against a read-only field instead of refusing - the defect this file pins.
/// - `_Analyzer._callsInStatement` is the analysis's own call list, feeding the recursion walk
///   (`:178`). A call written only in an arm was invisible to it, so `parseScriptText` reported no
///   cycle while the compile's own graph (`_collectCalls`, 817a741) refused the same text: the
///   editor's Check passed text the write then refused, and with a vaguer sentence.
///
/// The selector is an expression and each arm's value is a literal (`:43`), so the selector is
/// scanned for a call and no arm value is: only the bodies carry a store or a call.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_frontend.dart'
    show ScriptDiagnostics, parseScriptText;
import 'package:tamuapp/core/script_write.dart';

/// The device's metadata the compile is given: one writable field and one the firmware owns.
const Map<String, ScriptFieldBinding> panel = {
  'Panel.Lux': ScriptFieldBinding(
    target: 0x01820200,
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Panel.Locked': ScriptFieldBinding(
    target: 0x01820600,
    name: 'Locked',
    type: 0x06, // Number
    size: 4,
    readOnly: true,
  ),
};

ScriptDocumentCompile compile(String text) =>
    // The unoptimised lowering: these cases pin the stream the LOWERING writes, and the
    // optimiser has its own tests (`script_optimizer_test.dart`).
    compileScriptDocument(text, fields: panel, optimize: false);

/// The compile's `Mnemonic parameter` listing, for a shape that must keep its image.
List<String> stream(ScriptDocumentCompile result) => [
  for (final instruction in result.compiled!.instructions)
    '${instruction.label} ${instruction.parameter}',
];

/// The refusal the alias scan raises for a store into the read-only field, as the compile states it.
const String readOnlyRefusal =
    'SCRIPT_COMPILE_READ_ONLY_BINDING (line 1): the alias "v" is stored into, and '
    '@Panel.Locked is read-only: the write cannot succeed (Script Language.md:104)';

void main() {
  group('a read-only alias stored inside a switch arm', () {
    // The store names a cell the firmware owns, so the write cannot succeed at any line - an arm
    // is not a different place (`:104`, `:158-160`).
    test('is refused with the same line and sentence as the same store in main', () {
      final inMain = compile('v := @Panel.Locked\nv = 1\n');
      final inCase = compile(
        'v := @Panel.Locked\n'
        'index mode = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tv = 1\n'
        '\tdefault:\n'
        '\t\tv = 2\n',
      );

      expect(inMain.ok, isFalse, reason: 'the main-line store is the control');
      expect(inCase.ok, isFalse, reason: 'the arm store must be refused too');
      expect(inCase.refusalText, readOnlyRefusal);
      expect(inCase.refusalText, inMain.refusalText);
      expect(inCase.refusal, isNotNull);
      expect(inCase.refusal!.text, inMain.refusal!.text);
      // Nothing was written.
      expect(inCase.image, isNull);
      expect(inCase.compiled, isNull);
    });

    test('is refused in a `default` arm as well as a `case` arm', () {
      final result = compile(
        'v := @Panel.Locked\n'
        'index mode = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\t@Panel.Lux = 1\n'
        '\tdefault:\n'
        '\t\tv = 2\n',
      );
      expect(result.ok, isFalse);
      expect(result.refusalText, readOnlyRefusal);
    });

    test('is refused however deep in the arm it is written', () {
      final result = compile(
        'v := @Panel.Locked\n'
        'index mode = 0\n'
        'index n = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tif (n > 1):\n'
        '\t\t\tv = n\n'
        '\t\tfor (index i = 0, i < 2, i = i + 1):\n'
        '\t\t\tv = i\n'
        '\tdefault:\n'
        '\t\tv = 0\n',
      );
      expect(result.ok, isFalse);
      expect(result.refusalText, readOnlyRefusal);
    });

    test('never lets an exception escape `compileScriptDocument`', () {
      for (final text in [
        'v := @Panel.Locked\nindex m = 0\nswitch (m):\n\tcase 0:\n\t\tv = 1\n\ndefault',
        'v := @Panel.Locked\nindex m = 0\nswitch (m):\n\tdefault:\n\t\tv = 1\n',
        'v := @Panel.Locked\nswitch (1):\n\tcase 0:\n\t\tv = 1\n',
        'v := @Panel.Locked\nindex m = 0\nswitch (m):\n\tcase 0:\n\t\tv = 1\n\tcase 1:\n\t\tv = 2\n',
      ]) {
        expect(
          () => compile(text),
          returnsNormally,
          reason: 'the arm shape must refuse or compile, never throw:\n$text',
        );
      }
    });
  });

  group('no over-refusal', () {
    // The scan only decides whether a name is stored at all, so a writable field's arm store is
    // laid out exactly as it was before the arm was walked: same listing, same bytes.
    test('a writable alias stored in an arm compiles to the same listing', () {
      final result = compile(
        'w := @Panel.Lux\n'
        'index mode = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tw = 1\n'
        '\tdefault:\n'
        '\t\tw = 2\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 0', // mode := 0, cell 0
        'Store 0',
        'Push 0', // the selector, stored once
        'Store 1',
        'Push 1',
        'PushImm 0', // case 0
        'Equal 0',
        'If 11', // no match: the default arm
        'PushConst 0', // the arm's `w = 1` - still one WriteField
        'WriteField 1',
        'Jump 13',
        'PushConst 1', // default: `w = 2`
        'WriteField 1',
        'Halt 0',
      ]);
    });

    test('a read-only alias only read inside an arm compiles', () {
      final result = compile(
        'v := @Panel.Locked\n'
        'number t = 0\n'
        'index mode = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tt = v\n'
        '\tdefault:\n'
        '\t\tt = 0\n',
      );
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushImm 0', // t := 0
        'Store 0',
        'PushImm 0', // mode := 0
        'Store 1',
        'Push 1',
        'Store 2',
        'Push 2',
        'PushImm 0',
        'Equal 0',
        'If 13',
        'ReadField 1', // the arm reads the field: no write, no refusal
        'Store 0',
        'Jump 15',
        'PushImm 0',
        'Store 0',
        'Halt 0',
      ]);
    });

    // A writable alias stored in main names no arm at all: the scan reads it as it always did.
    test('a writable alias stored in main is unchanged', () {
      final result = compile('w := @Panel.Lux\nw = 3\nw = w + 1\n');
      expect(result.ok, isTrue, reason: result.refusalText);
      expect(stream(result), [
        'PushConst 0', // w = 3: a field store reads the field's own type
        'WriteField 1',
        'ReadField 1',
        'PushConst 1',
        'Add 2',
        'WriteField 1',
        'Halt 0',
      ]);
    });
  });

  group('the analysis\'s own call list', () {
    // `:178`: a frame is never live twice. The compile's graph already refused this
    // (`_collectCalls`, 817a741); the analysis has to name the same cycle, on the same line, or the
    // editor's Check and the write disagree about the same text.
    test('an arm-only call is an edge: the cycle is named like the main-line one', () {
      final inArm = parseScriptText(
        '() fn f(index n):\n'
        '\tswitch (n):\n'
        '\t\tcase 1:\n'
        '\t\t\tf(n - 1)\n'
        '\t\tdefault:\n'
        '\t\t\tdelay(1)\n'
        '\n'
        'f(4)\n',
      );
      final inMain = parseScriptText(
        '() fn f(index n):\n'
        '\tif (n > 1):\n'
        '\t\tf(n - 1)\n'
        '\n'
        'f(4)\n',
      );

      expect(inArm.ok, isFalse, reason: inArm.report);
      expect(inArm.ok, inMain.ok);
      final arm = inArm.errors.single;
      final main = inMain.errors.single;
      expect(arm.name, ScriptDiagnostics.recursion);
      expect(arm.line, main.line);
      expect(arm.column, main.column);
      expect(arm.message, main.message);
      expect(arm.message, contains('f -> f'));
      // And the compile refuses that same text, which it already did through its own graph.
      expect(compile(
        '() fn f(index n):\n'
        '\tswitch (n):\n'
        '\t\tcase 1:\n'
        '\t\t\tf(n - 1)\n'
        '\t\tdefault:\n'
        '\t\t\tdelay(1)\n'
        '\n'
        'f(4)\n',
      ).ok, isFalse);
    });

    test('a call in the selector is an edge too', () {
      final result = parseScriptText(
        '() fn f(index n):\n'
        '\tswitch (f(n)):\n'
        '\t\tcase 1:\n'
        '\t\t\tdelay(1)\n'
        '\t\tdefault:\n'
        '\t\t\tdelay(1)\n'
        '\n'
        'f(4)\n',
      );
      expect(result.ok, isFalse, reason: result.report);
      expect(result.errors.single.name, ScriptDiagnostics.recursion);
      expect(result.errors.single.message, contains('f -> f'));
    });

    // The list only decides recursion, so an arm call that is not recursive must stay clean: two
    // functions, one calling the other from inside an arm, is a legal program.
    test('an arm call that forms no cycle is still accepted', () {
      final compiled = compile(
        '(number r) fn one():\n'
        '\treturn 1\n'
        '\n'
        '(number r) fn pick(index n):\n'
        '\tswitch (n):\n'
        '\t\tcase 0:\n'
        '\t\t\treturn one()\n'
        '\t\tdefault:\n'
        '\t\t\treturn one() + 1\n'
        '\n'
        'number t = pick(0)\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      expect(compiled.errors, isEmpty);
    });
  });
}
