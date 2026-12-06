/// `unknown` is a TYPE: it says the value's own type is not known, and never guesses one.
///
/// Card `t_e3198576`, on the owner's ruling of 2026-12-06: *"if type is unknown it's acceptable to
/// say so in the variable declaration... example 'unknown p = 0', or 'const unknown = 0x456A' / Try
/// to backpropagate it from the outputs, but if it is uncertain leave the type unknown"*.
///
/// What the language states, and what each group below pins:
///
///  * `unknown` is a scalar type in the same position as `number`, `index`, `bool`, `colour` and
///    `uint32`: `unknown p = 0`, `const unknown K = 0x456A`, a function parameter.
///  * It stores and loads a RAW CELL: no `IntToNumber`, no `NumberToInt`, no `ToBool`, and a
///    declared literal is its own 32-bit word (not Q16.16).
///  * An operation over an `unknown` operand takes the meaning of a typed operand - a `number` on
///    either side makes the arithmetic `number` - and is `unknown` itself when no operand fixes one.
///  * Assigning an `unknown` to a variable, or storing it into a field, of KNOWN type is refused by
///    kind naming both types: the language invents no conversion, and `unknown` is no escape hatch.
///  * `unknown` is one cell, so it cannot appear where a shape is required: `vector<unknown>` and
///    `matrix<unknown, 3>` are refused.
///
/// The decompiler is what this exists for (a recovered declaration whose type cannot be
/// back-propagated is written `unknown`, never guessed) and `script_decompiler_test.dart` states
/// that half.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart'
    show ScriptCompileFault, ScriptCompileRefused, compileScriptProgram;
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_frontend.dart' show parseScriptText;
import 'package:tamuapp/core/script_lexer.dart' show lexScript;
import 'package:tamuapp/core/script_parser.dart' show parseScriptLines;
import 'package:tamuapp/core/script_printer.dart' show printScript;
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/script_vm.dart';

/// The `BlockInfo` word `Script.md:315` states: type 10 bits, instance 6, field 8, key 8.
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

/// `Panel.Lux` as a `number` row (Panel is block type 6, instance 0) and `Panel.Tint` as a
/// `colour`. Built by hand and NOT through `scriptFieldsFromSites`: this card's evidence does not
/// need the device walk, and a hand-built map keeps the test off `backup.dart`'s whole library.
Map<String, ScriptFieldBinding> deviceRows() => {
  'Panel.Lux': ScriptFieldBinding(
    target: blockInfo(0x06, 0, 1),
    name: 'Lux',
    type: DataType.number.value,
    size: 4,
  ),
  'Panel.Tint': ScriptFieldBinding(
    target: blockInfo(0x06, 0, 2),
    name: 'Tint',
    type: DataType.colour.value,
    size: 4,
  ),
};

/// A compile of [text] with the optimiser OFF, so a quoted listing is the lowering itself.
ScriptDocumentCompile compilePlain(String text) => compileScriptDocument(
  text,
  fields: deviceRows(),
  optimize: false,
);

/// The named kind a refused text answers with: the compile's own refusal, or the first parse or
/// check diagnostic.
String faultName(ScriptDocumentCompile compiled) =>
    compiled.refusal?.name ?? compiled.errors.first.name;

/// One instruction per line: `index mnemonic parameter`.
String listing(List<int> image) {
  final d = ScriptDisassembler.disassemble(image);
  return [
    for (final i in d.instructions)
      '${i.index.toString().padLeft(3)} ${i.mnemonic.padRight(12)} ${i.parameterText}',
  ].join('\n');
}

/// A compiled text that MUST be refused, with the refusal printed as the evidence line.
ScriptDocumentCompile refuted(String text, String kind) {
  final compiled = compilePlain(text);
  expect(compiled.ok, isFalse, reason: '`$text` compiled');
  // ignore: avoid_print
  print('--- refused: ${text.trim().replaceAll('\n', ' | ')}');
  // ignore: avoid_print
  print('    ${compiled.refusalText}');
  expect(faultName(compiled), kind);
  return compiled;
}

void main() {
  group('unknown is a declaration type: a raw cell, no conversion', () {
    test('unknown p = 0 is one cell, stored with no conversion', () {
      final compiled = compilePlain('unknown p = 0\n');
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final body = compiled.compiled!;
      final text = listing(body.image);
      // ignore: avoid_print
      print('--- unknown p = 0, ${body.image.length} B\n$text');
      // One cell, written by the one store the declaration's initial value is.
      expect(body.source.localCellCount, 1, reason: text);
      expect(RegExp('Store').allMatches(text).length, 1, reason: text);
      for (final conversion in ['IntToNumber', 'NumberToInt', 'ToBool']) {
        expect(text, isNot(contains(conversion)), reason: text);
      }
    });

    test('a declared literal is its raw word, where number would be Q16.16', () {
      final plain = compilePlain('unknown p = 1\n');
      final number = compilePlain('number n = 1\n');
      expect(plain.ok, isTrue, reason: plain.refusalText);
      expect(number.ok, isTrue, reason: number.refusalText);
      final raw = listing(plain.compiled!.image);
      final q16 = listing(number.compiled!.image);
      // ignore: avoid_print
      print('--- unknown p = 1\n$raw\n--- number n = 1\n$q16');
      // The raw word is 1; the Q16.16 cell is 65,536, past what `PushImm` holds, so `number` pools
      // it as a data word - the type is the difference, and neither carries a conversion.
      expect(raw, contains('PushImm      imm 1\n'), reason: raw);
      expect(ScriptDisassembler.disassemble(plain.compiled!.image).dataWords, isEmpty);
      expect(
        ScriptDisassembler.disassemble(number.compiled!.image).dataWords,
        [65536],
        reason: q16,
      );
    });

    test('const unknown K = 0x456A is its own 32-bit data word', () {
      final compiled = compilePlain('const unknown K = 0x456A\n');
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final body = compiled.compiled!;
      // ignore: avoid_print
      print(
        '--- const unknown K = 0x456A, ${body.image.length} B\n'
        '${listing(body.image)}\n'
        'data words: ${ScriptDisassembler.disassemble(body.image).dataWords}',
      );
      expect(
        ScriptDisassembler.disassemble(body.image).dataWords,
        [0x456A],
        reason: 'the literal is the cell, not 0x456A x 65536',
      );
    });

    test('the cell holds the raw word at run time: 3 + 1 is 4, not 4.0', () {
      final compiled = compilePlain('unknown p = 3\np = p + 1\n');
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final text = listing(compiled.compiled!.image);
      // ignore: avoid_print
      print('--- unknown p = 3; p = p + 1\n$text');
      final result = runScriptImage(compiled.compiled!.image, ticks: 8);
      expect(
        result.faultCode,
        ScriptVmFault.none,
        reason: 'faulted at instruction ${result.faultIp}',
      );
      expect(result.state, ScriptVmState.finished);
      expect(result.cells.single, 4, reason: 'cell 0 = ${result.cells.single}');
    });

    test('a function parameter may be unknown', () {
      final compiled = compilePlain(
        '(unknown r) fn bump(unknown p):\n'
        '\treturn p + 1\n'
        'unknown a = 3\n'
        'unknown b = bump(a)\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      // ignore: avoid_print
      print(
        '--- (unknown r) fn bump(unknown p):\n${listing(compiled.compiled!.image)}',
      );
      final result = runScriptImage(compiled.compiled!.image, ticks: 8);
      expect(
        result.faultCode,
        ScriptVmFault.none,
        reason: 'faulted at instruction ${result.faultIp}',
      );
      expect(result.cells[1], 4, reason: 'cells ${result.cells}');
    });

    test('the other direction takes the word unchanged: unknown p = n', () {
      final compiled = compilePlain('number n = 5\nunknown p = n\n');
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final text = listing(compiled.compiled!.image);
      // ignore: avoid_print
      print('--- number n = 5; unknown p = n\n$text');
      // The number's own Q16.16 word moves into the unknown cell as it stands.
      expect(text, isNot(contains('NumberToInt')), reason: text);
      expect(text, isNot(contains('IntToNumber')), reason: text);
      final result = runScriptImage(compiled.compiled!.image, ticks: 8);
      expect(result.cells[1], 5 * 65536, reason: 'cells ${result.cells}');
    });
  });

  group('unknown -> a known type is refused by kind, naming both', () {
    test('number a = unknownThing refuses, naming unknown and number', () {
      final compiled = refuted(
        'unknown p = 0\nnumber a = p\n',
        'SCRIPT_COMPILE_UNKNOWN_ASSIGN',
      );
      final text = compiled.refusalText;
      expect(text, contains('`unknown`'));
      expect(text, contains('`number`'));
    });

    test('a store of an unknown into a number field refuses the same way', () {
      final compiled = refuted(
        'unknown p = 0\n@Panel.Lux = p\n',
        'SCRIPT_COMPILE_UNKNOWN_ASSIGN',
      );
      final text = compiled.refusalText;
      expect(text, contains('`unknown`'));
      expect(text, contains('`number`'));
    });

    test('a store of an unknown into a colour field refuses too', () {
      final compiled = refuted(
        'unknown p = 0\n@Panel.Tint = p\n',
        'SCRIPT_COMPILE_UNKNOWN_ASSIGN',
      );
      expect(compiled.refusalText, contains('`colour`'));
    });

    test('a typed parameter does not take an unknown argument', () {
      refuted(
        '(number r) fn twice(number v):\n'
        '\treturn v + v\n'
        'unknown p = 3\n'
        'number r = twice(p)\n',
        'SCRIPT_COMPILE_UNKNOWN_ASSIGN',
      );
    });

    test('a fraction has no raw cell, so it is refused rather than rounded', () {
      refuted('unknown p = 1.5\n', 'SCRIPT_COMPILE_UNKNOWN_LITERAL');
    });

    test('the compile refuses too, not only the Check pass', () {
      // The Check pass holds the declared type and refuses `number a = p` here. Save runs the same
      // text through `compileScriptProgram`, so the LOWERING must refuse it as well - a Check that
      // passes must be a Save that compiles, and the other way round.
      final tree = parseScriptLines(
        lines: lexScript('unknown p = 0\nnumber a = p\n').lines,
        structNames: const {},
      );
      expect(tree.program, isNotNull, reason: tree.diagnostics.join('\n'));
      expect(
        () => compileScriptProgram(tree.program!, optimize: false),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (refusal) => refusal.fault,
            'fault',
            ScriptCompileFault.unknownAssign,
          ),
        ),
      );
    });

    test('the lowerer refuses a typed field store of an unknown', () {
      final tree = parseScriptLines(
        lines: lexScript('unknown p = 0\n@Panel.Lux = p\n').lines,
        structNames: const {},
      );
      expect(
        () => compileScriptProgram(
          tree.program!,
          fields: deviceRows(),
          optimize: false,
        ),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (refusal) => refusal.fault.name,
            'fault',
            'SCRIPT_COMPILE_UNKNOWN_ASSIGN',
          ),
        ),
      );
    });
  });

  group('the propagation rule: a typed operand fixes the meaning', () {
    test('one unknown and one number yields number, with no conversion emitted', () {
      final compiled = compilePlain(
        'unknown p = 0\n'
        'number q = 1\n'
        'number r = p + q\n',
      );
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final text = listing(compiled.compiled!.image);
      // ignore: avoid_print
      print('--- unknown p = 0; number q = 1; number r = p + q\n$text');
      expect(RegExp('Add').allMatches(text).length, 1, reason: text);
      for (final conversion in ['IntToNumber', 'NumberToInt', 'ToBool']) {
        expect(text, isNot(contains(conversion)), reason: text);
      }
      final result = runScriptImage(compiled.compiled!.image, ticks: 8);
      expect(result.cells[2], 65536, reason: 'cells ${result.cells}');
    });

    test('two unknown operands stay unknown: a number refuses to take the result', () {
      final typed = compilePlain(
        'unknown p = 0\n'
        'unknown q = 0\n'
        'unknown r = p + q\n',
      );
      expect(typed.ok, isTrue, reason: typed.refusalText);
      // ignore: avoid_print
      print('--- unknown p; unknown q; unknown r = p + q\n${listing(typed.compiled!.image)}');

      final refused = refuted(
        'unknown p = 0\nunknown q = 0\nnumber r = p + q\n',
        'SCRIPT_COMPILE_UNKNOWN_ASSIGN',
      );
      expect(refused.refusalText, contains('`unknown`'));
    });
  });

  group('unknown has no shape', () {
    test('vector<unknown> is refused by kind', () {
      final compiled = refuted('vector<unknown> v\n', 'SCRIPT_PARSE_UNKNOWN_SHAPE');
      expect(compiled.errors.first.message, contains('vector<unknown>'));
    });

    test('matrix<unknown, 3> is refused by kind', () {
      final compiled = refuted('matrix<unknown, 3> m\n', 'SCRIPT_PARSE_UNKNOWN_SHAPE');
      expect(compiled.errors.first.message, contains('matrix<unknown, c>'));
    });

    test('a bracketed literal does not fit one unknown cell', () {
      refuted('unknown p = [1, 2]\n', 'SCRIPT_COMPILE_UNKNOWN_LITERAL');
    });
  });

  group('unknown round-trips through the printer and the decompiler', () {
    test('printScript writes the type back and the text compiles again', () {
      final compiled = compilePlain('unknown p = 3\np = p + 1\n');
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      final body = compiled.compiled!;
      final printed = printScript(parseScriptText('unknown p = 3\np = p + 1\n').program!);
      // ignore: avoid_print
      print('--- printed:\n$printed');
      expect(printed, contains('unknown p = 3'));
      final again = compilePlain(printed);
      expect(again.ok, isTrue, reason: again.refusalText);
      expect(again.compiled!.image, body.image, reason: 'the same text, the same body');
    });
  });
}
