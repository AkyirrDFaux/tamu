/// The document's one path (`lib/core/script_write.dart`, `lib/core/script_document.dart`): the
/// text is what gets compiled, and a picker edit is a way of writing the same text.
///
/// The card's acceptance, in this file:
///
///  * a script written as text and the same script assembled through the picker model give the same
///    sha256 - both quoted (and the printed text is the hand-written text, so the two sources are
///    literally one document);
///  * a broken script refuses with its named kind and the line it came from - quoted;
///  * the one entry point returns the image with the report it asks for: instructions, cells, stack
///    depth, data words and links.
///
/// `sha256Hex` is the test's own (`test/support/sha256.dart`); two known vectors are pinned first,
/// because a hash that is wrong would make every equality below meaningless.
library;

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_document.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_file.dart' show ScriptFunction;
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/sha256.dart';

/// The device metadata the compile resolves a `@Block.Field` against (`Script Language.md:104`):
/// one scalar field. `@6.2.2` is this entry (type 6, instance 2, field 2).
const Map<String, ScriptFieldBinding> panel = {
  'Panel.Lux': ScriptFieldBinding(
    target: 0x01820200, // type 6, instance 2, field 2, key 0
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Panel.Brightness': ScriptFieldBinding(
    target: 0x01820400, // type 6, instance 2, field 4
    name: 'Brightness',
    type: 0x06,
    size: 4,
  ),
};

// -- the picker's model, spelled the way the editor builds it --------------------------------

ScriptSymbol _op(int op) => ScriptSymbol.predefine(preMathOp, op);
ScriptSymbol _num(int q88) => ScriptSymbol.predefine(preNumber, q88);
ScriptSymbol _var(int i) => ScriptSymbol.variable(i);

ScriptLine _set(List<ScriptSymbol> to, List<ScriptSymbol> expr) => ScriptLine(
  destinations: to,
  instruction: ScriptSymbol.instruction(catMath, 0),
  operands: expr,
);

ScriptLine _flow(int op, [List<ScriptSymbol> operands = const []]) =>
    ScriptLine(instruction: ScriptSymbol.instruction(catFlow, op), operands: operands);

ScriptLine _service(int op, List<ScriptSymbol> operands,
        {List<ScriptSymbol> destinations = const []}) =>
    ScriptLine(
      destinations: destinations,
      instruction: ScriptSymbol.instruction(catService, op),
      operands: operands,
    );

/// The picker's program: `lux := @Panel.Lux`, a counter, a `while` that stores a brightness into
/// the field, and `end`.
///
/// Every line here is what an editor click produces: an input bound to a field, a variable, a
/// `Set` carrying its infix operand stream, a `While`/`End block` pair, and a `Register write`
/// naming its field constant.
ScriptDraft pickerDraft() =>
    ScriptDraft(
      inputs: [
        ScriptDraftValue(
          name: 'lux',
          type: DataType.number,
          binding: panel['Panel.Lux'],
        ),
      ],
      variables: [ScriptDraftValue(name: 'steps', type: DataType.number)],
      constants: [
        ScriptDraftValue(
          name: 'PANEL_BRIGHT',
          type: DataType.blockInfo,
          value: Uint8List.fromList(const [0x00, 0x04, 0x82, 0x01]),
        ),
      ],
      lines: [
        // steps = 0
        _set([_var(0)], [_num(0)]),
        // while (lux < 10): steps = (steps + 1)
        _flow(1, [ScriptSymbol.input(0), _op(14), _num(10 * 256)]),
        _set([_var(0)], [_var(0), _op(0), _num(1 * 256)]),
        _flow(2),
        // @Panel.Brightness = (lux * 10)
        _service(2, [ScriptSymbol.constant(0), ScriptSymbol.input(0), _op(2), _num(10 * 256)]),
        _flow(6),
      ],
    );

/// The same program, hand-written in the language (`Script Language.md`).
///
/// The numeric address states the instance too (`type.instance.field`): a block type and a field
/// with no instance between them is the older `@type.field`, which the parser refuses.
const String handWrittenText = 'lux := @6.2.2\n'
    'number steps\n'
    'steps = 0\n'
    'while (lux < 10):\n'
    '\tsteps = (steps + 1)\n'
    '@6.2.4 = (lux * 10)\n'
    'end\n';

void main() {
  group('the hash the comparisons use', () {
    test('matches the two published vectors', () {
      expect(
        sha256Hex(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        sha256Hex('abc'.codeUnits),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
      debugPrint('sha256(""):  ${sha256Hex(const [])}');
      debugPrint('sha256("abc"): ${sha256Hex("abc".codeUnits)}');
    });
  });

  group('one document, two ways of writing it', () {
    test('the picker draft prints as the hand-written text', () {
      final printed = printScriptDraft(pickerDraft());
      debugPrint('--- the text the picker\'s document is ---');
      for (final line in printed.trimRight().split('\n')) {
        debugPrint('| $line');
      }
      expect(printed, handWrittenText);
    });

    test('text and picker give the same sha256', () {
      final fromText = compileScriptDocument(handWrittenText, fields: panel);
      final fromPicker = compileScriptDocument(
        printScriptDraft(pickerDraft()),
        fields: panel,
      );

      expect(fromText.ok, isTrue, reason: fromText.refusalText);
      expect(fromPicker.ok, isTrue, reason: fromPicker.refusalText);

      final textHash = sha256Hex(fromText.image!);
      final pickerHash = sha256Hex(fromPicker.image!);
      debugPrint('text   sha256: $textHash (${fromText.image!.length} B)');
      debugPrint('picker sha256: $pickerHash (${fromPicker.image!.length} B)');
      expect(pickerHash, textHash);
      expect(fromPicker.image, equals(fromText.image));
    });

    test('the entry point reports instructions, cells, stack, data and links', () {
      final compile = compileScriptDocument(handWrittenText, fields: panel);
      expect(compile.ok, isTrue, reason: compile.refusalText);
      final report = compile.report!;
      debugPrint('report: ${compile.summaryLine}');
      expect(report.instructionCount, greaterThan(0));
      expect(report.cellCount, 1, reason: 'one variable; an alias occupies no cell');
      expect(report.stackDepth, greaterThanOrEqualTo(1));
      expect(report.stackDepth, lessThanOrEqualTo(scriptStackCells));
      expect(report.dataWords, greaterThan(0));
      expect(compile.links, 2, reason: 'the alias and the inline store name two fields');
      expect(compile.summaryLine, contains('InstructionCount'));
      expect(compile.summaryLine, contains('links 2'));
    });

    test('a warning still writes, and the list carries it', () {
      final compile = compileScriptDocument(handWrittenText, fields: panel);
      expect(compile.ok, isTrue);
      debugPrint(
        'warnings: ${compile.warnings.map((w) => w.text).join(' | ')}',
      );
      expect(compile.warnings, isNotEmpty);
    });
  });

  group('a refusal names its kind and its line', () {
    test('a broken statement refuses with SCRIPT_PARSE_UNEXPECTED_TOKEN and line 3', () {
      const broken = 'number steps = 0\n'
          'steps = 1\n'
          'steps = = 2\n';
      final compile = compileScriptDocument(broken, fields: panel);
      expect(compile.ok, isFalse);
      debugPrint('refusal: ${compile.refusalText}');
      expect(compile.refusalText, startsWith('SCRIPT_PARSE_UNEXPECTED_TOKEN (3:'));
      expect(compile.image, isNull);
    });

    test('a field the metadata does not hold refuses by name, with the line', () {
      const text = 'number a = 0\n@9.0.1 = 1\n';
      final compile = compileScriptDocument(text, fields: panel);
      expect(compile.ok, isFalse);
      debugPrint('refusal: ${compile.refusalText}');
      expect(compile.refusalText, contains('SCRIPT_COMPILE_NO_BINDING'));
      expect(compile.refusalText, contains('line 2'));
    });

    test('an instruction the language has no statement for refuses by name', () {
      final draft = ScriptDraft(
        variables: [ScriptDraftValue(name: 'a', type: DataType.number)],
        lines: [
          // Wait until: the picker offers it, the language has no form for it.
          ScriptLine(
            instruction: ScriptSymbol.instruction(catTime, 3),
            operands: [_var(0)],
          ),
        ],
      );
      expect(
        () => printScriptDraft(draft),
        throwsA(
          isA<ScriptDocumentRefusal>()
              .having((e) => e.name, 'name', ScriptDocumentFaults.noText)
              .having((e) => e.line, 'line', 1),
        ),
      );
    });

    test('an input with no field refuses by name: the language binds, it does not declare', () {
      final draft = ScriptDraft(
        inputs: [ScriptDraftValue(name: 'lux', type: DataType.number)],
      );
      expect(
        () => printScriptDraft(draft),
        throwsA(
          isA<ScriptDocumentRefusal>().having(
            (e) => e.name,
            'name',
            ScriptDocumentFaults.unbound,
          ),
        ),
      );
    });

    test('an operator the language cannot spell refuses by name', () {
      final draft = ScriptDraft(
        variables: [ScriptDraftValue(name: 'a', type: DataType.number)],
        lines: [
          // a = a % 2
          _set([_var(0)], [_var(0), _op(4), _num(2 * 256)]),
        ],
      );
      expect(
        () => printScriptDraft(draft),
        throwsA(
          isA<ScriptDocumentRefusal>().having(
            (e) => e.name,
            'name',
            ScriptDocumentFaults.noOperator,
          ),
        ),
      );
    });

    test('a field copied into a variable has no statement: the language reads through an alias',
        () {
      final draft = ScriptDraft(
        variables: [ScriptDraftValue(name: 'lux', type: DataType.number)],
        constants: [
          ScriptDraftValue(
            name: 'PANEL_LUX',
            type: DataType.blockInfo,
            value: Uint8List.fromList(const [0x00, 0x02, 0x82, 0x01]),
          ),
        ],
        lines: [
          _service(1, [ScriptSymbol.constant(0)], destinations: [_var(0)]),
        ],
      );
      expect(
        () => printScriptDraft(draft),
        throwsA(
          isA<ScriptDocumentRefusal>()
              .having((e) => e.name, 'name', ScriptDocumentFaults.noText)
              .having((e) => e.line, 'line', 1),
        ),
      );
    });

    test('a function body refuses by name: its signature is not in the draft', () {
      final draft = ScriptDraft(
        functions: [ScriptFunction(name: 'tick')..body.add(_flow(6))],
      );
      expect(
        () => printScriptDraft(draft),
        throwsA(
          isA<ScriptDocumentRefusal>().having(
            (e) => e.name,
            'name',
            ScriptDocumentFaults.noSignature,
          ),
        ),
      );
    });
  });

  group('the write only runs on a compiled body', () {
    test('a refused text calls the writer zero times', () async {
      final writes = <Uint8List>[];
      final result = await writeScriptText(
        'number a = 0\na = = 1\n',
        fields: panel,
        write: (image) async {
          writes.add(image);
          return true;
        },
      );
      debugPrint('refused write: ${result.refusalText}');
      expect(result.written, isFalse);
      expect(result.ok, isFalse);
      expect(writes, isEmpty);
    });

    test('a compiled text hands the image to the writer once', () async {
      final writes = <Uint8List>[];
      final result = await writeScriptText(
        handWrittenText,
        fields: panel,
        write: (image) async {
          writes.add(image);
          return true;
        },
      );
      expect(result.ok, isTrue);
      expect(result.written, isTrue);
      expect(writes, hasLength(1));
      expect(writes.single, equals(result.image));
      debugPrint('written: ${writes.single.length} B, sha256 ${sha256Hex(writes.single)}');
    });
  });
}
