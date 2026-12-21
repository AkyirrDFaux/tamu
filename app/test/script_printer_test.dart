/// The printer's tests (`Docs/Services/Script Language.md`).
///
/// The round trip is asserted structurally rather than as a byte comparison: [shape] is a
/// canonical digest of one tree that ignores the line and column every node carries (a reprinted
/// tree has different ones) and a literal's spelling (the printer states a value, so `0xFF` and
/// `1.50` come back as `255` and `1.5`). `shape(parse(print(ast))) == shape(ast)` is therefore the
/// card's `parse(print(ast)) == ast` over the parser's whole valid corpus, and the printed text is
/// additionally asserted to be a fixpoint of `print(parse(text))`.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_printer.dart';

import 'support/script_frontend_corpus.dart';

/// A canonical digest of one tree: node kinds, structure, names, operators and values, with the
/// line and column dropped and every number reduced to the Q16.16 word it names.
String shape(Object? node) {
  if (node == null) return 'null';
  if (node is List) return '[${node.map(shape).join(',')}]';
  if (node is ScriptType) return node.text;
  if (node is ScriptProgram) {
    return 'program(${shape(node.declarations)};${shape(node.statements)})';
  }
  if (node is ScriptAliasDecl) {
    return 'alias(${node.name},${node.field.text})';
  }
  if (node is ScriptFieldStore) {
    return 'fieldStore(${node.field.text},${shape(node.value)})';
  }
  if (node is ScriptConstDecl) {
    return 'const(${node.type.text},${node.name},${shape(node.value)})';
  }
  if (node is ScriptVarDecl) {
    return 'var(${node.type.text},${node.name},${shape(node.initializer)})';
  }
  if (node is ScriptStructField) return 'field(${node.type.text},${node.name})';
  if (node is ScriptStructDecl) {
    return 'struct(${node.name},${shape(node.fields)})';
  }
  if (node is ScriptParam) return 'param(${node.type.text},${node.name})';
  if (node is ScriptFunctionDecl) {
    return 'fn(${node.name},${shape(node.results)},${shape(node.parameters)},'
        '${shape(node.body)})';
  }
  if (node is ScriptIfBranch) {
    return 'branch(${shape(node.condition)};${shape(node.body)})';
  }
  if (node is ScriptIf) {
    return 'if(${shape(node.branches)};${shape(node.elseBody)})';
  }
  if (node is ScriptWhile) {
    return 'while(${shape(node.condition)};${shape(node.body)})';
  }
  if (node is ScriptForIndex) {
    return 'forIndex(${node.counter},${shape(node.start)},'
        '${shape(node.condition)},${shape(node.stepTarget)},'
        '${shape(node.stepValue)},${shape(node.body)})';
  }
  if (node is ScriptForSelector) {
    return 'forSelector(${node.elementType.text},${node.element},${node.index},'
        '${shape(node.source)},${shape(node.body)})';
  }
  if (node is ScriptBreak) return 'break';
  if (node is ScriptReturn) return 'return(${shape(node.values)})';
  if (node is ScriptYield) return 'yield';
  if (node is ScriptEnd) return 'end';
  if (node is ScriptAssign) {
    return 'assign(${shape(node.target)},${shape(node.value)})';
  }
  if (node is ScriptResultAssign) {
    return 'resultAssign(${shape(node.targets)},${shape(node.call)})';
  }
  if (node is ScriptCallStmt) return 'callStmt(${shape(node.call)})';
  if (node is ScriptDiscard) return 'discard';
  if (node is ScriptLvalue) {
    return 'lvalue(${node.name.text},${node.index},${node.secondIndex})';
  }
  if (node is ScriptLiteral) {
    if (node.kind == ScriptLiteralKind.boolean) {
      return 'literal(${node.boolean})';
    }
    return 'literal(${(node.number! * 65536).round()})';
  }
  if (node is ScriptBracket) return 'bracket(${shape(node.elements)})';
  if (node is ScriptFieldInit) {
    return 'fieldInit(${node.name},${shape(node.value)})';
  }
  if (node is ScriptStructLiteral) {
    return 'structLiteral(${shape(node.fields)})';
  }
  if (node is ScriptNameRef) return 'name(${node.text})';
  if (node is ScriptCall) {
    return 'call(${node.callee.text};${shape(node.arguments)})';
  }
  if (node is ScriptIndex) {
    return 'index(${shape(node.target)},${node.index})';
  }
  if (node is ScriptUnary) {
    return 'unary(${node.op.name},${shape(node.operand)})';
  }
  if (node is ScriptBinary) {
    return 'binary(${node.op.name},${shape(node.left)},${shape(node.right)})';
  }
  throw StateError('shape has no case for $node');
}

/// The document's own two examples, which must print back byte for byte
/// (`Docs/Services/Script Language.md:198-225`).
const String _docLoopExample =
    'index n = 4\n'
    'number total = 0\n'
    'for (index i = 0, i < n, i = i + 1):\n'
    '\ttotal = total + i * n\n';

const String _docBranchExample =
    'value := @Block.Field\n'
    'band := @Block.Out\n'
    'if (value < 10):\n'
    '\tband = 1\n'
    'else if (value < 20):\n'
    '\tband = 2\n'
    'else:\n'
    '\tband = 3\n';

ScriptProgram parseValid(String text) {
  final result = parseScriptText(text);
  expect(result.diagnostics, isEmpty, reason: result.report);
  expect(result.ok, isTrue);
  return result.program!;
}

/// A source that parses to a tree, warnings allowed: an undecidable loop warns and still compiles
/// (`Script Language.md:186`).
ScriptProgram parseClean(String text) {
  final result = parseScriptText(text);
  expect(result.errors, isEmpty, reason: result.report);
  expect(result.program, isNotNull, reason: result.report);
  return result.program!;
}

void main() {
  group('the valid corpus round-trips', () {
    test('the corpus is not empty', () {
      expect(scriptValidCorpus, isNotEmpty);
    });

    for (final snippet in scriptValidCorpus) {
      test(snippet.name, () {
        final ast = parseValid(snippet.text);
        final printed = printScript(ast);
        final again = parseScriptText(printed);
        expect(
          again.diagnostics,
          isEmpty,
          reason: '${snippet.name} printed text must parse clean:\n$printed',
        );
        expect(again.program, isNotNull, reason: printed);
        expect(
          shape(again.program),
          shape(ast),
          reason: 'parse(print(ast)) must be ast:\n$printed',
        );
        expect(
          printScript(again.program!),
          printed,
          reason: 'printing twice must change nothing',
        );
      });
    }
  });

  group('the printed text follows the language', () {
    test(
      'one statement or declaration to a line, one tab a level, no terminator',
      () {
        for (final snippet in scriptValidCorpus) {
          final printed = printScript(parseValid(snippet.text));
          final lines = printed.split('\n');
          expect(lines.last, isEmpty, reason: 'the text ends with a newline');
          for (final line in lines.take(lines.length - 1)) {
            expect(
              line,
              matches(RegExp(r'^\t*[^\t ].*$')),
              reason: 'the leading run is tabs only: "$line"',
            );
            expect(line, isNot(contains(';')), reason: 'no semicolon: "$line"');
            // A brace appears only in a struct literal (`Script Language.md:132`); everywhere
            // else a block is indentation.
            if (line.contains('{') || line.contains('}')) {
              expect(
                line,
                matches(RegExp(r'^\t*[^\{\}]*= \{[^\{\}]*\}$')),
                reason: 'braces only in a struct literal: "$line"',
              );
            }
          }
        }
      },
    );

    test('the document\'s loop example prints byte for byte', () {
      // The example's bound is `index n = 4`, which the analysis does not read as a literal, so it
      // warns about the trip count and still compiles (`Script Language.md:186`).
      expect(printScript(parseClean(_docLoopExample)), _docLoopExample);
    });

    test('the document\'s branch example prints byte for byte', () {
      expect(printScript(parseValid(_docBranchExample)), _docBranchExample);
    });

    test('a condition keeps its parentheses, even `(true)`', () {
      const text =
          'number n = 0\nif (true):\n\tn = 1\nwhile (n < 2):\n\tn = n + 1\n';
      final printed = printScript(parseClean(text));
      expect(printed, contains('if (true):'));
      expect(printed, contains('while (n < 2):'));
    });

    test('a bracketed literal prints `[...]`, in the order the tree holds', () {
      const text =
          'struct Sample:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          '\n'
          'Sample s = [1, 2]\n'
          'vector<3> v = [1, 2, 3]\n';
      final printed = printScript(parseValid(text));
      expect(printed, contains('Sample s = [1, 2]'));
      expect(printed, contains('vector<3> v = [1, 2, 3]'));
      expect(printed, isNot(contains('{')));
    });

    test('a struct and a function print their bodies one tab deeper', () {
      const source =
          'struct Sample:\n'
          '\tnumber x\n'
          '\n'
          '(number r) fn one(number a):\n'
          '\treturn a\n';
      // The blank line between the two sections is not in the tree, so it is not printed
      // (`Script Language.md:4` makes it free); every other line is the document's own shape.
      expect(
        printScript(parseValid(source)),
        'struct Sample:\n'
        '\tnumber x\n'
        '(number r) fn one(number a):\n'
        '\treturn a\n',
      );
    });
  });

  group('numbers print in the shortest exact form', () {
    test('trailing zeros go, and a hex literal prints in decimal', () {
      const text =
          'const number HALF = 1.50\n'
          'const number THIRD = 0.500\n'
          'const number HIGH = 65535\n'
          'const number MASK = 0xFF\n'
          'const number NEG = -3\n';
      expect(
        printScript(parseValid(text)),
        'const number HALF = 1.5\n'
        'const number THIRD = 0.5\n'
        'const number HIGH = 65535\n'
        'const number MASK = 255\n'
        'const number NEG = -3\n',
      );
    });

    test('an exact fraction keeps every digit it needs', () {
      const text = 'const number FINE = 0.1999969482421875\n';
      expect(printScript(parseValid(text)), text);
    });

    test('the shortest text re-reads as the same Q16.16 word', () {
      const text = 'const number FINE = 0.1999969482421875\n';
      final value =
          ((parseValid(text).declarations.single as ScriptConstDecl).value
                  as ScriptLiteral)
              .number!;
      expect((value * 65536).round(), 13107);
    });

    test('a value with no exact Q16.16 form is refused, not rounded', () {
      final program = parseValid('number tenth = 0.1\n');
      expect(
        () => printScript(program),
        throwsA(
          isA<ScriptPrintRefusal>()
              .having(
                (refusal) => refusal.name,
                'name',
                scriptPrintInexactNumber,
              )
              .having((refusal) => refusal.line, 'line', 1)
              .having((refusal) => refusal.message, 'message', contains('0.1')),
        ),
      );
    });
  });

  group('parentheses follow precedence', () {
    test('kept where the tree needs them, dropped where it does not', () {
      const text =
          'number a = 1\n'
          'number b = 2\n'
          'number c = 3\n'
          'number r = (a + b) * c\n'
          'number s = a + (b * c)\n'
          'number t = (a)\n'
          'number u = a - (b - c)\n'
          'bool v = !(a == c)\n';
      final printed = printScript(parseValid(text));
      expect(printed, contains('number r = (a + b) * c'));
      expect(printed, contains('number s = a + b * c'));
      expect(printed, contains('number t = a\n'));
      expect(printed, contains('number u = a - (b - c)'));
      expect(printed, contains('bool v = !(a == c)'));
    });

    test('a doubled negation prints with its pair, never as `--`', () {
      const text = 'number a = 1\nnumber r = -(-a)\n';
      final printed = printScript(parseValid(text));
      expect(printed, contains('number r = -(-a)'));
      expect(printed, isNot(contains('--')));
    });
  });

  test('the printer keeps @r0.8.2 as written', () {
    const text =
        'unknown sway = 0\n'
        '@r0.8.2 = sway\n'
        'sway = @r0.8.2\n';
    final printed = printScript(parseValid(text));
    expect(printed, text);
    expect(printed, contains('@r0.8.2 = sway'));
    expect(printed, contains('sway = @r0.8.2'));
  });
}
