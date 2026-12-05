/// The compiler's optimisations, measured on real programs: a technique's instruction counts
/// before and after, and the exact stream it produces for the case it exists for.
///
/// The measurement is the instruction count of the emitted body, which is what the device's
/// `InstructionCount` and its dispatch budget are spent on. `optimize: false` compiles the same
/// source through the same pipeline with the passes off, so a row's two numbers differ by exactly
/// what the passes did - not by a second compile path.
///
/// The xmas script is the real-world case: its body is the device's own "Darkness switch", read off
/// the core and frozen under `test/fixtures/xmas/`.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/types.dart';

import 'support/xmas_darkness.dart';

/// One measured program: its name and its source.
class _Case {
  const _Case(this.name, this.text);

  final String name;
  final String text;
}

/// The body as the image's own reader states it: one `Mnemonic operand` line per instruction.
List<String> _body(ScriptCompiled compiled) => [
  for (final instruction in ScriptDisassembler.disassemble(
    compiled.image,
  ).instructions)
    '${instruction.mnemonic} ${instruction.parameterText}'.trimRight(),
];

/// The body on one line, for an exact-stream assertion.
String _listing(ScriptCompiled compiled) => _body(compiled).join(' | ');

ScriptCompiled _compile(String text, {required bool optimize}) {
  final compile = compileScriptText(text, optimize: optimize);
  expect(
    compile.errors,
    isEmpty,
    reason: compile.diagnostics.map((d) => d.text).join('\n'),
  );
  return compile.compiled!;
}

/// Measures [text] both ways, prints the row, and returns (optimised, plain).
(ScriptCompiled, ScriptCompiled) _measure(String name, String text) {
  final plain = _compile(text, optimize: false);
  final optimised = _compile(text, optimize: true);
  // ignore: avoid_print
  print(
    '${name.padRight(22)} '
    '${plain.report.instructionCount.toString().padLeft(3)} -> '
    '${optimised.report.instructionCount.toString().padLeft(3)} instructions, '
    '${plain.image.length.toString().padLeft(4)} -> '
    '${optimised.image.length.toString().padLeft(4)} B, '
    'cells ${plain.report.cellCount} -> ${optimised.report.cellCount}, '
    'stack ${plain.report.stackDepth} -> ${optimised.report.stackDepth}, '
    'data ${plain.report.dataWords} -> ${optimised.report.dataWords}',
  );
  expect(
    optimised.report.instructionCount,
    lessThanOrEqualTo(plain.report.instructionCount),
    reason: 'no pass may add an instruction',
  );
  return (optimised, plain);
}

const List<_Case> _cases = [
  _Case('literal add', 'index y\nnumber z = 0\nz = y + (40 + 2)\n'),
  _Case(
    'constant chain',
    'const number MAX = 1000\n'
        'const number HALF = 2\n'
        'number x\n'
        'number y\n'
        'y = x + MAX * HALF\n',
  ),
  _Case('a const reference', 'const index MAX = 1000\nindex y\ny = MAX\n'),
  _Case(
    'limit with a const',
    'const number MAX = 1000\n'
        'number x\n'
        'number y\n'
        'y = limit(x, 0, MAX)\n',
  ),
  _Case('x / 2', 'index x\nindex y\ny = x / 2\n'),
  _Case('x * 4', 'index x\nindex y\ny = x * 4\n'),
  _Case('x + 0', 'index x\nindex y\ny = x + 0\n'),
  _Case('x * 1', 'index x\nindex y\ny = x * 1\n'),
  _Case('x * 0', 'index x\nindex y\ny = x * 0\n'),
  _Case('a number x * 0', 'number x\nnumber y\nx = 1\ny = x * 0\n'),
  _Case('store then push', 'index a\nindex b\nindex c\na = b + 1\nc = a\n'),
  _Case('dead store', 'index a\na = 1\na = 2\na = 3\n'),
  _Case('while over a false fact', 'index a\nwhile (1 == 0):\n\ta = a + 1\n'),
  _Case(
    'dead after return',
    '(number r) fn f(number a):\n'
        '\treturn a + 1\n'
        '\ta = 5\n'
        '\n'
        'number x\nx = f(2)\n',
  ),
  _Case(
    'a value reused in a block',
    'number a\n'
        'number b\n'
        'number c\n'
        'b = a + 3\n'
        'c = a + 3\n',
  ),
];

void main() {
  test('the measured table', () {
    for (final c in _cases) {
      _measure(c.name, c.text);
    }
  });

  test('the xmas Darkness switch, compiled both ways', () {
    // The device's own 20-line script, read off the core and frozen: the real-world case.
    final draft = xmasDarknessDraft();
    const fields = {0: DataType.number, 1: DataType.number};
    final plain = compileScript(draft, fieldTypes: fields, optimize: false);
    final optimised = compileScript(draft, fieldTypes: fields, optimize: true);
    // ignore: avoid_print
    print(
      '${'xmas SCR_000'.padRight(22)} '
      '${plain.report.instructionCount.toString().padLeft(3)} -> '
      '${optimised.report.instructionCount.toString().padLeft(3)} instructions, '
      '${plain.image.length.toString().padLeft(4)} -> '
      '${optimised.image.length.toString().padLeft(4)} B, '
      'cells ${plain.report.cellCount} -> ${optimised.report.cellCount}, '
      'stack ${plain.report.stackDepth} -> ${optimised.report.stackDepth}, '
      'data ${plain.report.dataWords} -> ${optimised.report.dataWords}',
    );
    expect(plain.report.instructionCount, greaterThan(0));
    expect(optimised.report.instructionCount, greaterThan(0));
  });

  group('peephole', () {
    test('a value stored and then read back costs nothing when the cell is dead', () {
      final (optimised, plain) = _measure(
        'store then push',
        'index a\nindex b\nindex c\na = b + 1\nc = a\n',
      );
      expect(optimised.report.instructionCount, lessThan(plain.report.instructionCount));
      // The store into `a` and the push back of `a` are gone: the value the sum left on the
      // stack is stored straight into `c`.
      expect(_body(optimised).where((line) => line == 'Store cell 0'), isEmpty);
    });

    test('the same dead shape through an alias is not removed', () {
      const fields = {
        'Panel.Lamp': ScriptFieldBinding(
          target: 0x01800000,
          name: 'Lamp',
          type: 0x06, // Number
          size: 4,
        ),
      };
      // Two stores of a literal to the SAME field, the first overwritten before anything reads
      // it: a cell's dead store would be dropped, but a field write has an effect on the device
      // (the field is written twice, and a trigger'd field would fire twice), so neither goes.
      const text = 'lamp := @Panel.Lamp\nlamp = 1\nlamp = 2\n';
      final plain = compileScriptText(text, fields: fields, optimize: false).compiled!;
      final optimised = compileScriptText(text, fields: fields).compiled!;
      expect(
        _body(optimised).where((line) => line.startsWith('WriteField link')).length,
        2,
        reason: 'both field writes are effects',
      );
      expect(
        optimised.report.instructionCount,
        plain.report.instructionCount,
        reason: 'an alias write is where the dead-store shape stops',
      );
    });
  });

  group('strength reduction', () {
    test('x + 0 and x * 1 lose their identity operand', () {
      for (final entry in {
        'x + 0': ('index x\nindex y\ny = x + 0\n', 'Push cell 0'),
        'x * 1': ('index x\nindex y\ny = x * 1\n', 'Push cell 0'),
      }.entries) {
        final (optimised, plain) = _measure(entry.key, entry.value.$1);
        expect(
          optimised.report.instructionCount,
          lessThan(plain.report.instructionCount),
          reason: entry.key,
        );
      }
    });

    test('a multiplication of a number by zero is the zero', () {
      // `x = 1` first, so the operand's push is not the body's first instruction: a branch may
      // land on the first instruction, and this rewrite removes the operand's push.
      final (optimised, plain) = _measure(
        'a number x * 0',
        'number x\nnumber y\nx = 1\ny = x * 0\n',
      );
      expect(optimised.report.instructionCount, lessThan(plain.report.instructionCount));
      expect(_body(optimised), contains('PushImm imm 0'));
      expect(_body(optimised), isNot(contains('Multiply count 2')));
    });

    test('an INDEX multiplied by zero keeps its conversion, and so keeps the multiply', () {
      // `IntToNumber` can fault (it refuses a value beyond +-32767), so the operand cannot be
      // dropped - and without dropping it the multiply cannot go either.
      final (optimised, plain) = _measure('x * 0', 'index x\nindex y\ny = x * 0\n');
      expect(
        optimised.report.instructionCount,
        plain.report.instructionCount,
        reason: 'the conversion is the reason there is nothing to save here',
      );
      expect(_body(optimised), contains('Multiply count 2'));
    });

    test('a division by two is NOT reduced: no shift exists and the rounding matters', () {
      final (optimised, plain) = _measure('x / 2', 'index x\nindex y\ny = x / 2\n');
      expect(_listing(optimised), _listing(plain));
      expect(_listing(optimised), contains('Divide count 2'));
    });
  });

  group('common subexpression elimination', () {
    test('a value computed twice in one block is computed once', () {
      final (optimised, plain) = _measure(
        'a value reused in a block',
        'number a\nnumber b\nnumber c\nb = a + 3\nc = a + 3\n',
      );
      expect(optimised.report.instructionCount, lessThan(plain.report.instructionCount));
      expect(
        _body(optimised).where((line) => line.startsWith('Add count')).length,
        1,
        reason: 'the sum is evaluated once',
      );
      // With the cell the sum was stored into dead afterwards, the peephole then drops that
      // store and its reload: what is left is the sum once, its store, and the halt.
      expect(_body(optimised), [
        'Push cell 0',
        'PushConst const 0',
        'Add count 2',
        'Store cell 2',
        'Halt',
      ]);
    });

    test('an expression that reads the cell it stores into is evaluated twice', () {
      // `a = a + 1; b = a + 1`: the second sum needs the OLD `a`, so the value the first store
      // left in `a` is not the sum's value. Nothing is reused and the stream is the plain one:
      // both sums are in it, and `b` gets `a_new + 1`, not `a_new`.
      final (optimised, plain) = _measure(
        'a = a + 1; b = a + 1',
        'number a\nnumber b\na = a + 1\nb = a + 1\n',
      );
      expect(
        _listing(optimised),
        'Push cell 0 | PushConst const 0 | Add count 2 | Store cell 0 | '
        'Push cell 0 | PushConst const 0 | Add count 2 | Store cell 1 | Halt',
      );
      expect(_listing(optimised), _listing(plain));
      expect(
        _body(optimised).where((line) => line == 'Add count 2').length,
        2,
        reason: 'the sum is evaluated twice, as written',
      );
    });
  });

  group('loops', () {
    test('a while whose condition is a constant false costs nothing', () {
      final (optimised, plain) = _measure(
        'while over a false fact',
        'index a\nwhile (1 == 0):\n\ta = a + 1\n',
      );
      // `1 == 0` folds to zero, the zero condition makes the loop a jump, and the body it never
      // reaches is unreachable: what is left is the `Halt`.
      expect(optimised.report.instructionCount, 1);
      expect(_body(optimised), ['Halt']);
      expect(plain.report.instructionCount, greaterThan(1));
    });
  });

  group('unreachable code', () {
    test('a statement after a Return costs nothing', () {
      final (optimised, plain) = _measure(
        'dead after return',
        '(number r) fn f(number a):\n'
            '\treturn a + 1\n'
            '\ta = 5\n'
            '\n'
            'number x\nx = f(2)\n',
      );
      expect(
        optimised.report.instructionCount,
        lessThan(plain.report.instructionCount),
      );
      // The `a = 5` store is gone: it follows the body's Return and no path reaches it.
      expect(_body(optimised).any((line) => line.startsWith('Store cell 1')), isFalse);
    });
  });

  group('constant propagation', () {
    test('a const used as a value states the value in the body', () {
      final (optimised, plain) = _measure(
        'a const reference',
        'const index MAX = 1000\nindex y\ny = MAX\n',
      );
      // The const is a data word in the lowering and an immediate after the pass: same one
      // instruction, same value, and the body now states 1000 instead of pointing at it.
      expect(_listing(plain), contains('PushConst const'));
      expect(_listing(optimised), contains('PushImm imm 1000'));
      expect(
        optimised.report.instructionCount,
        plain.report.instructionCount,
        reason: 'propagation replaces a push, it does not remove one',
      );
    });
  });

  group('constant folding', () {
    test('a literal sum is computed in the compile, not on the device', () {
      final (optimised, plain) = _measure(
        'literal add',
        'index y\nnumber z = 0\nz = y + (40 + 2)\n',
      );
      expect(
        _listing(plain),
        'PushImm imm 0 | Store cell 1 | Push cell 0 | IntToNumber | PushConst const 0 | '
        'PushConst const 1 | Add count 2 | Add count 2 | Store cell 1 | Halt',
      );
      // `number z = 0` is dead as well - `z` is overwritten by the sum before anything reads
      // it - so the initialisation is gone and the body is the sum and its store.
      expect(
        _listing(optimised),
        'Push cell 0 | IntToNumber | PushConst const 2 | Add count 2 | Store cell 1 | Halt',
      );
    });

    test('2 * DUSK with DUSK a const is one value', () {
      final (optimised, plain) = _measure(
        '2 * DUSK',
        'const index DUSK = 2\nindex x\nindex y\ny = x * 2 * DUSK\n',
      );
      // The second multiply's two operands are both known once `DUSK` is read: the chain spends
      // one instruction less and the device multiplies once, not twice.
      expect(
        optimised.report.instructionCount,
        lessThan(plain.report.instructionCount),
      );
    });

    test('a division by a literal is never folded away or turned into a shift', () {
      final (optimised, plain) = _measure('x / 2', 'index x\nindex y\ny = x / 2\n');
      // The ISA states no shift instruction, and `x / 2` is not exact for a negative x, so the
      // division stays a division: same count, same instructions.
      expect(_listing(optimised), _listing(plain));
      expect(_listing(optimised), contains('Divide count 2'));
    });

    test('a multiply by a power of two is still a multiply', () {
      final (optimised, plain) = _measure('x * 4', 'index x\nindex y\ny = x * 4\n');
      expect(_listing(optimised), _listing(plain));
      expect(_listing(optimised), contains('Multiply count 2'));
    });
  });
}
