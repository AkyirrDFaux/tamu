/// The lowering pass's own suite: n-ary arithmetic over consecutive cells, element-wise vector
/// arithmetic, vector `and`/`or` as one scalar word per element, the conversion words each
/// instruction's representation forces, and the shapes the pass refuses.
///
/// The contract is `Docs/Services/Script.md` ("Instruction Set", "Emitted by the App") and the
/// data formats in `Docs/Data Formats.md` (a `Vector` is an array of `Number`).
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/types.dart';

ScriptDraftValue _value(String name, DataType type, {int? size}) =>
    ScriptDraftValue(name: name, type: type, size: size);

ScriptSymbol _var(int i) => ScriptSymbol.variable(i);
ScriptSymbol _op(int v) => ScriptSymbol.predefine(preMathOp, v);

ScriptLine _set(ScriptSymbol dest, List<ScriptSymbol> expression) => ScriptLine(
  destinations: [dest],
  instruction: ScriptSymbol.instruction(catMath, 0),
  operands: expression,
);

ScriptLine _halt() => ScriptLine(
  destinations: const [],
  instruction: ScriptSymbol.instruction(catFlow, 6),
);

ScriptDraft _draft({
  List<ScriptDraftValue> variables = const [],
  required List<ScriptLine> lines,
}) => ScriptDraft(variables: List.of(variables), lines: List.of(lines));

List<String> _labels(ScriptCompiled c) =>
    [for (final i in c.instructions) i.label];

void main() {
  group('n-ary arithmetic', () {
    test('a chain of four adds is one Add whose parameter is the count', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.number),
            _value('b', DataType.number),
            _value('c', DataType.number),
            _value('d', DataType.number),
            _value('sum', DataType.number),
          ],
          lines: [
            _set(_var(4), [
              _var(0), _op(0), _var(1), _op(0), _var(2), _op(0), _var(3),
            ]),
            _halt(),
          ],
        ),
      );
      final adds = compiled.instructions.where((i) => i.label == 'Add').toList();
      expect(adds, hasLength(1), reason: 'one word for the whole chain');
      expect(adds.single.parameter, 4);
      // The four operands are pushed in source order, first operand deepest, then the fold.
      final at = compiled.instructions.indexOf(adds.single);
      expect(
        compiled.instructions.sublist(at - 4, at).map((i) => i.parameter),
        [0, 1, 2, 3],
        reason: 'consecutive cells, the first operand the deepest',
      );
      expect(compiled.instructions[at + 1].label, 'Store');
      expect(compiled.instructions[at + 1].parameter, 4);
    });

    test('Subtract keeps the source order, so the fold starts at the first operand',
        () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.number),
            _value('b', DataType.number),
            _value('c', DataType.number),
            _value('diff', DataType.number),
          ],
          lines: [
            _set(_var(3), [_var(0), _op(1), _var(1), _op(1), _var(2)]),
            _halt(),
          ],
        ),
      );
      final sub = compiled.instructions.singleWhere(
        (i) => i.label == 'Subtract',
      );
      expect(sub.parameter, 3);
      final at = compiled.instructions.indexOf(sub);
      expect(
        compiled.instructions.sublist(at - 3, at).map((i) => i.parameter),
        [0, 1, 2],
        reason: 'a - b - c folds left to right from the deepest cell',
      );
    });

    test('an integer add stays an integer: Add is integer addition on the cells',
        () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('i', DataType.integer),
            _value('j', DataType.integer),
            _value('k', DataType.integer),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(0), _var(1)]),
            _halt(),
          ],
        ),
      );
      expect(
        _labels(compiled),
        isNot(contains('IntToNumber')),
        reason: 'Add and Subtract do not read a representation (Script.md:119-120)',
      );
      expect(
        _labels(compiled),
        isNot(contains('NumberToInt')),
        reason: 'the sum of two Index cells is an Index',
      );
    });
  });

  group('element-wise vector arithmetic', () {
    test('a vector add is one AddV of the element count over consecutive cells',
        () {
      // A Vector is an array of Number (Docs/Data Formats.md:12); 8 bytes is 2 cells.
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.vector, size: 8),
            _value('b', DataType.vector, size: 8),
            _value('c', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(0), _var(1)]),
            _halt(),
          ],
        ),
      );
      final addv = compiled.instructions.singleWhere((i) => i.label == 'AddV');
      expect(addv.parameter, 2);
      final at = compiled.instructions.indexOf(addv);
      expect(
        compiled.instructions.sublist(at - 4, at).map((i) => i.parameter),
        [0, 1, 2, 3],
        reason: 'element 0 of each operand deepest, then element 1',
      );
      // The result's element 0 lands in the destination's first cell.
      expect(compiled.instructions[at + 1].parameter, 5);
      expect(compiled.instructions[at + 2].parameter, 4);
      expect(compiled.report.stackDepth, 4);
    });

    test('a scalar broadcast into a vector product is converted to Q16.16', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('v', DataType.vector, size: 8),
            _value('k', DataType.integer),
            _value('out', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(2), _var(1)]),
            _halt(),
          ],
        ),
      );
      final labels = _labels(compiled);
      expect(labels, contains('MulV'));
      expect(
        labels.where((l) => l == 'IntToNumber'),
        hasLength(2),
        reason: 'the Index is a Number at each of the two elements',
      );
    });
    test('a container copy pushes both addresses as literals', () {
      // `Copy` pops the source index under the destination index (`Script.md:175`), so a copy is
      // `PushImm` twice: `Push` would push the cell's VALUE (`:171`) and copy from that address.
      // A pad cell in front puts the source off cell 0, which is where the mistake shows.
      final compiled = compileScript(
        _draft(
          variables: [
            _value('pad', DataType.number),
            _value('a', DataType.vector, size: 8),
            _value('b', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(1)]),
            _halt(),
          ],
        ),
      );
      final copy = compiled.instructions.singleWhere((i) => i.label == 'Copy');
      final at = compiled.instructions.indexOf(copy);
      expect(
        compiled.instructions
            .sublist(at - 2, at)
            .map((i) => '${i.label} ${i.parameter}'),
        ['PushImm 1', 'PushImm 3'],
        reason: 'the source address 1 and the destination address 3, both literals',
      );
      expect(copy.parameter, 2);
    });
  });

  group('element-wise logic', () {
    test('a vector and is one scalar And per element, with ToBool on each element',
        () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.vector, size: 8),
            _value('b', DataType.vector, size: 8),
            _value('c', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(6), _var(1)]),
            _halt(),
          ],
        ),
      );
      final ands = compiled.instructions.where((i) => i.label == 'And').toList();
      expect(ands, hasLength(2), reason: 'one And per element of the vector');
      expect(ands.every((i) => i.parameter == 2), isTrue);
      expect(
        _labels(compiled),
        isNot(contains('AndV')),
        reason: 'And and Or stay scalar: no vector logical operation exists '
            '(Script.md:185)',
      );
      // Each element: two operands, each coerced to 0 or 1 before the fold.
      final first = compiled.instructions.indexOf(ands.first);
      expect(
        compiled.instructions.sublist(first - 4, first).map((i) => i.label),
        ['Push', 'ToBool', 'Push', 'ToBool'],
      );
      final stores = compiled.instructions.where((i) => i.label == 'Store').toList();
      expect(stores.map((i) => i.parameter), [4, 5]);
    });

    test('a vector or over a scalar broadcast keeps the scalar length out of it',
        () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.vector, size: 8),
            _value('flag', DataType.bool_),
            _value('c', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(7), _var(1)]),
            _halt(),
          ],
        ),
      );
      final ors = compiled.instructions.where((i) => i.label == 'Or').toList();
      expect(ors, hasLength(2));
      // The Bool is pushed for each element and needs no conversion of its own.
      expect(
        _labels(compiled).where((l) => l == 'ToBool'),
        hasLength(2),
        reason: 'only the vector element is a Number to coerce',
      );
    });
  });

  group('conversion insertion', () {
    test('an integer product is Q16.16 inside and an Index on the way out', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('i', DataType.integer),
            _value('j', DataType.integer),
            _value('k', DataType.integer),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(2), _var(1)]),
            _halt(),
          ],
        ),
      );
      final labels = _labels(compiled);
      final start = labels.indexOf('Push');
      expect(labels.sublist(start, start + 7), [
        'Push',
        'IntToNumber',
        'Push',
        'IntToNumber',
        'Multiply',
        'NumberToInt',
        'Store',
      ], reason: 'Multiply reads Q16.16 (Script.md:121), so both Index cells '
          'are converted in and the product is converted back to an Index');
    });

    test('a mixed product converts only the integer operand', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('x', DataType.number),
            _value('n', DataType.integer),
            _value('y', DataType.number),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(2), _var(1)]),
            _halt(),
          ],
        ),
      );
      final labels = _labels(compiled);
      expect(labels.where((l) => l == 'IntToNumber'), hasLength(1));
      expect(labels, isNot(contains('NumberToInt')));
    });

    test('a remainder divides integers and returns an Index', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('x', DataType.number),
            _value('n', DataType.integer),
            _value('r', DataType.number),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(4), _var(1)]),
            _halt(),
          ],
        ),
      );
      final labels = _labels(compiled);
      // Modulo is an integer remainder (Script.md:113): the Number is truncated for it, and the
      // Index it returns becomes a Number again for the destination.
      final start = labels.indexOf('Push');
      expect(labels.sublist(start, start + 6), [
        'Push',
        'NumberToInt',
        'Push',
        'Modulo',
        'IntToNumber',
        'Store',
      ]);
    });

    test('an integer compared with a Number is compared as a Number', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('x', DataType.number),
            _value('n', DataType.integer),
            _value('r', DataType.bool_),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(14), _var(1)]),
            _halt(),
          ],
        ),
      );
      expect(_labels(compiled), contains('IntToNumber'));
      expect(_labels(compiled), contains('Less'));
    });
  });

  group('refusals', () {
    test('vector operands of different lengths are refused with the line and both counts',
        () {
      expect(
        () => compileScript(
          _draft(
            variables: [
              _value('a', DataType.vector, size: 8), // 2 cells
              _value('b', DataType.vector, size: 12), // 3 cells
              _value('c', DataType.vector, size: 12),
            ],
            lines: [
              _set(_var(2), [_var(0), _op(0), _var(1)]),
              _halt(),
            ],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.malformedSource)
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('line 0'))
              .having((e) => e.problem, 'problem', contains('"b"'))
              .having((e) => e.problem, 'problem', contains('3 element(s)'))
              .having((e) => e.problem, 'problem', contains('"a" carries 2')),
        ),
      );
    });

    test('a vector operand declared without a length is refused, not guessed', () {
      expect(
        () => compileScript(
          _draft(
            variables: [
              _value('a', DataType.vector, size: 0),
              _value('b', DataType.vector, size: 0),
              _value('c', DataType.vector, size: 0),
            ],
            lines: [
              _set(_var(2), [_var(0), _op(0), _var(1)]),
              _halt(),
            ],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.malformedSource)
              .having((e) => e.item, 'item', 0)
              .having(
                (e) => e.problem,
                'problem',
                contains('declared without a length'),
              ),
        ),
      );
    });

    test('a vector result that does not fill its destination is refused', () {
      expect(
        () => compileScript(
          _draft(
            variables: [
              _value('a', DataType.vector, size: 8),
              _value('b', DataType.vector, size: 8),
              _value('c', DataType.vector, size: 16),
            ],
            lines: [
              _set(_var(2), [_var(0), _op(0), _var(1)]),
              _halt(),
            ],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.malformedSource)
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"c" holds 4'))
              .having((e) => e.problem, 'problem', contains('produces 2')),
        ),
      );
    });

    test('logic over a container outside a Set is refused by name', () {
      expect(
        () => compileScript(
          _draft(
            variables: [
              _value('a', DataType.vector, size: 8),
              _value('b', DataType.vector, size: 8),
            ],
            lines: [
              ScriptLine(
                destinations: const [],
                instruction: ScriptSymbol.instruction(catFlow, 1),
                operands: [_var(0), _op(6), _var(1)],
              ),
              ScriptLine(destinations: const [], instruction: ScriptSymbol.instruction(catFlow, 2)),
              _halt(),
            ],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.malformedSource)
              .having((e) => e.item, 'item', 0)
              .having(
                (e) => e.problem,
                'problem',
                contains('over a container'),
              ),
        ),
      );
    });
  });
}
