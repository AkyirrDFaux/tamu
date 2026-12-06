/// The compiler's optimisation passes, one exact instruction sequence at a time.
///
/// Every test here states the sequence it changes and the sequence it must leave alone. The
/// arithmetic assertions are the VM's own (`ScriptInterp.h`): a Q16.16 `Multiply` of 2 and 3 is 0,
/// not 6, and an integer `Add` of 2 and 3 is 5. A fold that used the host's notion of "2 * 3"
/// instead would pass a naive test and change behaviour on the device.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_emitter.dart';
import 'package:tamuapp/core/script_optimizer.dart';

/// One instruction as a viewer prints it: mnemonic and parameter.
ScriptSourceInstruction _i(String mnemonic, [int parameter = 0]) =>
    ScriptSourceInstruction.named(mnemonic, parameter);

List<String> _listing(List<ScriptSourceInstruction> code) => [
  for (final instruction in code)
    '${instruction.label} ${instruction.parameter}',
];

List<String> _optimised(
  List<ScriptSourceInstruction> code, {
  List<int> fieldCells = const [],
  List<int>? data,
  Set<int> targets = const {},
  Set<String> passes = ScriptOptPass.all,
}) => _listing(
  optimizeScriptStream(
    code,
    fieldCells: fieldCells,
    data: data,
    targets: targets,
    passes: passes,
  ).instructions,
);

void main() {
  group('constant folding', () {
    test('an integer add of two literals folds to its sum', () {
      expect(
        _optimised([_i('PushImm', 2), _i('PushImm', 3), _i('Add', 2)]),
        ['PushImm 5'],
      );
    });

    test('a Q16.16 multiply folds to the VM product, not the host product', () {
      // (2 * 3) >> 16 = 0: the VM multiplies fixed point, so the compiler must too.
      expect(
        _optimised([_i('PushImm', 2), _i('PushImm', 3), _i('Multiply', 2)]),
        ['PushImm 0'],
      );
      // (32767 * 32767) >> 16 = 16383, which still fits the immediate.
      expect(
        _optimised([_i('PushImm', 0x7FFF), _i('PushImm', 0x7FFF), _i('Multiply', 2)]),
        ['PushImm 16383'],
      );
    });

    test('a wide result is pooled in the data section rather than truncated', () {
      final data = <int>[196608, 131072]; // 3.0 and 2.0
      final opt = optimizeScriptStream(
        [_i('PushConst', 0), _i('PushConst', 1), _i('Multiply', 2)],
        data: data,
      );
      // (3.0 * 2.0) = 6.0 = 0x60000, which no 16-bit immediate states: the fold pools it once.
      expect(data, [196608, 131072, 393216]);
      expect(_listing(opt.instructions), ['PushConst 2']);
    });

    test('subtract folds left to right from the deepest operand', () {
      expect(
        _optimised([_i('PushImm', 10), _i('PushImm', 3), _i('PushImm', 2), _i('Subtract', 3)]),
        ['PushImm 5'],
      );
    });

    test('a n-ary fold consumes its whole count', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('PushImm', 2),
          _i('PushImm', 3),
          _i('PushImm', 4),
          _i('Add', 4),
        ]),
        ['PushImm 10'],
      );
    });

    test('a fold exposes another and the chain continues', () {
      // 1 + 2 * 3: the multiply folds to the VM's (2 * 3) >> 16 = 0, then the add to 1.
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('PushImm', 2),
          _i('PushImm', 3),
          _i('Multiply', 2),
          _i('Add', 2),
        ]),
        ['PushImm 1'],
      );
    });

    test('a constant folds through the data section', () {
      final data = <int>[65536]; // 1.0
      expect(
        _optimised(
          [_i('PushConst', 0), _i('PushImm', 0x4000), _i('Multiply', 2)],
          data: data,
        ),
        ['PushImm 16384'],
      );
      expect(data, [65536]);
    });

    test('a comparison of two literals folds to 0 or 1', () {
      expect(
        _optimised([_i('PushImm', 3), _i('PushImm', 5), _i('Less')]),
        ['PushImm 1'],
      );
      expect(
        _optimised([_i('PushImm', 3), _i('PushImm', 5), _i('GreaterOrEqual')]),
        ['PushImm 0'],
      );
    });

    test('Limit folds its three operands', () {
      expect(
        _optimised([_i('PushImm', 50), _i('PushImm', 0), _i('PushImm', 10), _i('Limit')]),
        ['PushImm 10'],
      );
    });

    test('Negate wraps at 32 bits, as the VM does', () {
      // -(-32768) = 32768 which does not fit the immediate: it is pooled.
      final data = <int>[];
      expect(
        _optimised([_i('PushImm', 0x8000), _i('Negate')], data: data),
        ['PushConst 0'],
      );
      expect(data, [32768]);
    });
  });

  group('constant propagation', () {
    test('a const whose word the immediate states becomes that immediate', () {
      final data = <int>[1000];
      expect(
        _optimised([_i('PushConst', 0), _i('Store', 0)], data: data),
        ['PushImm 1000', 'Store 0'],
      );
    });

    test('a negative word keeps its value through the sign extension', () {
      final data = <int>[-3];
      expect(_optimised([_i('PushConst', 0)], data: data), ['PushImm 65533']);
    });

    test('a Q16.16 whole number stays a data word: no immediate states it', () {
      // 1.0 is 65,536, and the immediate sign-extends - replacing it would push a different cell.
      final data = <int>[65536];
      expect(_optimised([_i('PushConst', 0)], data: data), ['PushConst 0']);
    });

    test('a BlockInfo address stays a data word', () {
      final data = <int>[0xFC000000];
      expect(_optimised([_i('PushConst', 0)], data: data), ['PushConst 0']);
    });

    test('a const beside a literal folds once it is an immediate', () {
      final data = <int>[6];
      expect(
        _optimised(
          [_i('PushConst', 0), _i('PushImm', 4), _i('Add', 2)],
          data: data,
        ),
        ['PushImm 10'],
      );
    });
  });

  group('strength reduction', () {
    test('x + 0 collapses to x', () {
      expect(
        _optimised([_i('Push', 3), _i('PushImm', 0), _i('Add', 2), _i('Store', 4)]),
        ['Push 3', 'Store 4'],
      );
    });

    test('x - 0 collapses to x', () {
      expect(
        _optimised([_i('Push', 3), _i('PushImm', 0), _i('Subtract', 2)]),
        ['Push 3'],
      );
    });

    test('x * 0 collapses to the zero, and the operand push goes with it', () {
      expect(
        _optimised([_i('Push', 3), _i('PushImm', 0), _i('Multiply', 2)]),
        ['PushImm 0'],
      );
    });

    test('x * 0 keeps an operand that can fault, and therefore keeps the multiply', () {
      // `IntToNumber` faults TYPE beyond +-32767, so it must stay; and since the multiply is the
      // only instruction that pops the value it produced, the whole shape stays.
      expect(
        _optimised([
          _i('Push', 3),
          _i('IntToNumber'),
          _i('PushImm', 0),
          _i('Multiply', 2),
        ]),
        ['Push 3', 'IntToNumber 0', 'PushImm 0', 'Multiply 2'],
      );
    });

    test('x * 1.0 and x / 1.0 collapse to x', () {
      final data = <int>[65536]; // 1.0 in Q16.16
      expect(
        _optimised([_i('Push', 3), _i('PushConst', 0), _i('Multiply', 2)], data: data),
        ['Push 3'],
      );
      expect(
        _optimised([_i('Push', 3), _i('PushConst', 0), _i('Divide', 2)], data: data),
        ['Push 3'],
      );
    });

    test('multiplying by the INTEGER 1 is not the identity and is left alone', () {
      // `(x * 1) >> 16` is 0, so `PushImm 1` before a Multiply must never be dropped.
      expect(
        _optimised([_i('Push', 3), _i('PushImm', 1), _i('Multiply', 2)]),
        ['Push 3', 'PushImm 1', 'Multiply 2'],
      );
    });

    test('x / 2 is still a division: the ISA has no shift and the truncation matters', () {
      final data = <int>[131072]; // 2.0
      expect(
        _optimised([_i('Push', 3), _i('PushConst', 0), _i('Divide', 2)], data: data),
        ['Push 3', 'PushConst 0', 'Divide 2'],
      );
    });
  });

  group('peephole', () {
    test('a jump to a jump is retargeted', () {
      // `Jump 3` lands on `Jump 0`: the hop is removed, and the loop it forms is what the
      // reachability pass then keeps (0 and 1), so the retarget is what is left to see.
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('Jump', 3),
          _i('Halt'),
          _i('Jump', 0),
          _i('Halt'),
        ]),
        ['PushImm 1', 'Jump 0'],
      );
    });

    test('a jump to the next instruction is deleted', () {
      expect(
        _optimised([_i('PushImm', 1), _i('Jump', 2), _i('Store', 0)]),
        ['PushImm 1', 'Store 0'],
      );
    });

    test('a branch over nothing becomes a pop', () {
      expect(
        _optimised([_i('Push', 3), _i('If', 2), _i('Store', 0)]),
        ['Push 3', 'Drop 0', 'Store 0'],
      );
    });

    test('Store c followed by Push c is removed when c is named nowhere else', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('Store', 0),
          _i('Push', 0),
          _i('Store', 2),
          _i('Halt'),
        ]),
        ['PushImm 1', 'Store 2', 'Halt 0'],
      );
    });

    test('a cell named anywhere else keeps its store', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('Store', 0),
          _i('Push', 0),
          _i('Push', 0),
          _i('Add', 2),
        ]),
        ['PushImm 1', 'Store 0', 'Push 0', 'Push 0', 'Add 2'],
      );
    });

    test('a store through an alias is a WriteField and is never removed', () {
      // `WriteField` has an effect (it writes the device's field), so no pass here touches it.
      expect(
        _optimised([_i('PushImm', 1), _i('WriteField', 0x0101)], fieldCells: const [0, 1]),
        ['PushImm 1', 'WriteField 257'],
      );
    });
  });

  group('dead store elimination', () {
    test('a store overwritten before any read goes with its value', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('Store', 0),
          _i('PushImm', 2),
          _i('Store', 0),
          _i('Halt'),
        ]),
        ['PushImm 2', 'Store 0', 'Halt 0'],
      );
    });

    test('a dead store right after the body entry still goes', () {
      // Instruction 0 is the body's entry, so it is a branch target - but an arrival there would
      // push a value and drop it again, which is nothing, so the pair may still be removed and
      // the entry simply becomes the next instruction.
      expect(
        _optimised(
          [
            _i('PushImm', 1),
            _i('Store', 0),
            _i('PushImm', 2),
            _i('Store', 0),
            _i('Halt'),
          ],
          targets: {0},
        ),
        ['PushImm 2', 'Store 0', 'Halt 0'],
      );
    });

    test('a store a branch lands on is kept as a pop when only it is a target', () {
      // Only the store at 1 is marked. The walk back over its value reaches the push at 0, but the
      // store itself must stay: an arrival at 1 pops a value from a stack this pass knows nothing
      // about, so removing the store would leave that arrival popping nothing. It stays a `Drop`.
      expect(
        _optimised(
          [
            _i('PushImm', 1),
            _i('Store', 0),
            _i('PushImm', 2),
            _i('Store', 0),
            _i('Halt'),
          ],
          targets: {1},
        ),
        ['PushImm 1', 'Drop 0', 'PushImm 2', 'Store 0', 'Halt 0'],
      );
    });

    test('a store a branch lands on is kept, as a pop', () {
      // Instruction 1 is a target: an arrival there pops a value, so the store cannot disappear -
      // it becomes a `Drop`, and its (dead) value's push stays with it.
      expect(
        _optimised(
          [
            _i('PushImm', 1),
            _i('Store', 0),
            _i('PushImm', 2),
            _i('Store', 0),
            _i('Halt'),
          ],
          targets: {0, 1},
        ),
        ['PushImm 1', 'Drop 0', 'PushImm 2', 'Store 0', 'Halt 0'],
      );
    });

    test('a branch landing on a store still kills the store it overwrites', () {
      // Instruction 3 is a target; a branch that lands on it overwrites cell 0 without reading
      // it, so the store at 1 is dead on every path.
      expect(
        _optimised(
          [
            _i('PushImm', 1),
            _i('Store', 0),
            _i('PushImm', 2),
            _i('Store', 0),
            _i('Halt'),
          ],
          targets: {0, 3},
        ),
        ['PushImm 2', 'Store 0', 'Halt 0'],
      );
    });

    test('a read between the two stores keeps both', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('Store', 0),
          _i('Push', 0),
          _i('Drop'),
          _i('PushImm', 2),
          _i('Store', 0),
        ]),
        ['PushImm 1', 'Store 0', 'Push 0', 'Drop 0', 'PushImm 2', 'Store 0'],
      );
    });

    test('a value that can fault is kept even when the store is dead', () {
      // IntToNumber faults TYPE beyond +-32767, so the expression stays; only the store becomes
      // a pop.
      expect(
        _optimised([
          _i('Push', 3),
          _i('IntToNumber'),
          _i('Store', 0),
          _i('PushImm', 2),
          _i('Store', 0),
        ]),
        ['Push 3', 'IntToNumber 0', 'Drop 0', 'PushImm 2', 'Store 0'],
      );
    });

    test('a block write is never a dead store', () {
      // Two writes to one field: the first is overwritten as a value, but each write has an
      // effect on the device (and can fire its trigger), so neither is dropped.
      expect(
        _optimised(
          [
            _i('PushImm', 1),
            _i('WriteField', 0x0101),
            _i('PushImm', 2),
            _i('WriteField', 0x0101),
          ],
          fieldCells: const [0, 1],
        ),
        ['PushImm 1', 'WriteField 257', 'PushImm 2', 'WriteField 257'],
      );
    });
  });

  group('common subexpression elimination', () {
    const cse = {ScriptOptPass.cse};

    List<String> only(
      List<ScriptSourceInstruction> code, {
      List<int>? data,
      List<int> fieldCells = const [],
      Set<int> targets = const {},
    }) => _listing(
      optimizeScriptStream(
        code,
        data: data,
        fieldCells: fieldCells,
        targets: targets,
        passes: cse,
      ).instructions,
    );

    test('a PushConst the pass cannot resolve is left alone, not made a zero-arg node', () {
      // Without `data` there is no word to read, so `_leafKey` cannot name the push. It is still a
      // LEAF: modelling it as a node with no operands is what threw `Bad state: No element` at
      // `args.first`. The stream must come back untouched instead.
      final code = [
        _i('PushConst', 0),
        _i('PushImm', 1),
        _i('Add', 2),
        _i('Store', 0),
        _i('Halt'),
      ];
      expect(_listing(optimizeScriptStream(code, passes: cse).instructions), [
        'PushConst 0',
        'PushImm 1',
        'Add 2',
        'Store 0',
        'Halt 0',
      ]);
      // The same call WITH the data section resolves the push: one expression, no reuse, so the
      // listing is what it is today - unchanged.
      expect(only(code, data: [3]), [
        'PushConst 0',
        'PushImm 1',
        'Add 2',
        'Store 0',
        'Halt 0',
      ]);
      // And the pass is not disabled: a second identical expression still reads the cell the
      // first one stored.
      expect(
        only([
          _i('PushConst', 0),
          _i('PushImm', 1),
          _i('Add', 2),
          _i('Store', 1),
          _i('PushConst', 0),
          _i('PushImm', 1),
          _i('Add', 2),
          _i('Store', 2),
          _i('Halt'),
        ], data: [3]),
        [
          'PushConst 0',
          'PushImm 1',
          'Add 2',
          'Store 1',
          'Push 1',
          'Store 2',
          'Halt 0',
        ],
      );
    });

    test('a pure expression computed twice reads the cell the first one stored', () {
      final data = <int>[3];
      expect(
        only([
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 1),
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 2),
          _i('Halt'),
        ], data: data),
        [
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 1',
          'Push 1',
          'Store 2',
          'Halt 0',
        ],
      );
    });

    test('an expression that reads the cell it stores into is not reused', () {
      // `a = a + 1; b = a + 1`: the second sum needs the value `a` held BEFORE the first store,
      // so the new value in `a` is not the first sum's value again - both sums are evaluated.
      final data = <int>[65536]; // 1.0
      expect(
        only([
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 0),
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 1),
          _i('Halt'),
        ], data: data),
        [
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 0',
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 1',
          'Halt 0',
        ],
      );
    });

    test('a cell the expression reads that is written between the two keeps both', () {
      final data = <int>[3];
      expect(
        only([
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 1),
          _i('PushImm', 9),
          _i('Store', 0),
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 2),
        ], data: data),
        [
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 1',
          'PushImm 9',
          'Store 0',
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 2',
        ],
      );
    });

    test('a cell that held the value but was overwritten is not read', () {
      final data = <int>[3];
      expect(
        only([
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 1),
          _i('PushImm', 9),
          _i('Store', 1),
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 2),
        ], data: data),
        [
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 1',
          'PushImm 9',
          'Store 1',
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 2',
        ],
      );
    });

    test('a branch target between the two ends the block', () {
      final data = <int>[3];
      expect(
        only([
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 1),
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 2),
        ], data: data, targets: {0, 4}),
        [
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 1',
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 2',
        ],
      );
    });

    test('a field write between the two ends the block', () {
      final data = <int>[3];
      expect(
        only([
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 1),
          _i('ReadField', 0x0101),
          _i('Store', 3),
          _i('Push', 0),
          _i('PushConst', 0),
          _i('Add', 2),
          _i('Store', 2),
        ], data: data, fieldCells: const [0, 0, 0, 1]),
        [
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 1',
          'ReadField 257',
          'Store 3',
          'Push 0',
          'PushConst 0',
          'Add 2',
          'Store 2',
        ],
      );
    });
  });

  group('loops', () {
    test('a while over a constant false disappears with its body', () {
      // A top-tested loop: the condition, `While exit`, the body, one `Yield`, the back edge.
      // With a zero condition the `While` always jumps, so the body is unreachable and the whole
      // loop is gone - the program is just its `Halt`.
      expect(
        _optimised([
          _i('PushImm', 0),
          _i('While', 5),
          _i('PushImm', 1),
          _i('Store', 0),
          _i('Jump', 0),
          _i('Halt'),
        ]),
        ['Halt 0'],
      );
    });

    test('a while over a true condition keeps its body', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('While', 5),
          _i('PushImm', 1),
          _i('Store', 0),
          _i('Jump', 0),
          _i('Halt'),
        ]),
        ['PushImm 1', 'While 5', 'PushImm 1', 'Store 0', 'Jump 0', 'Halt 0'],
      );
    });
  });

  group('unreachable code', () {
    test('a statement after a Return is removed', () {
      expect(
        _optimised([
          _i('PushImm', 1),
          _i('Return'),
          _i('PushImm', 5),
          _i('Store', 0),
        ]),
        ['PushImm 1', 'Return 0'],
      );
    });

    test('a statement after a Halt is removed', () {
      expect(
        _optimised([_i('Halt'), _i('Delay', 250)]),
        ['Halt 0'],
      );
    });

    test('a branch still reaches its target, so the target stays', () {
      expect(
        _optimised([
          _i('Push', 0),
          _i('If', 3),
          _i('Halt'),
          _i('Delay', 250),
        ]),
        ['Push 0', 'If 3', 'Halt 0', 'Delay 250'],
      );
    });

    test('a body is walked from its own entry, and never falls into the next', () {
      // Body 0 halts at 1; instructions 2.. are a second body entered by a Call, so they must
      // not be pruned as unreachable (nothing in body 0 leads to them).
      final opt = optimizeScriptStream(
        [
          _i('Call', 3),
          _i('Halt'),
          _i('Halt'),
          _i('PushImm', 7),
          _i('Return'),
          _i('PushImm', 9),
        ],
        bodies: const [0, 3],
        targets: const {0, 3},
      );
      // Body 0 is `Call 3; Halt`, so the `Halt` at 2 is unreachable AND the second body is walked
      // from its own entry: 3 and 4 stay, and 5 (after its Return) does not.
      expect(
        _listing(opt.instructions),
        ['Call 3', 'Halt 0', 'PushImm 7', 'Return 0'],
      );
    });
  });

  group('nothing that could fault is folded', () {
    test('a division by zero stays a division', () {
      expect(
        _optimised([_i('PushImm', 5), _i('PushImm', 0), _i('Divide', 2)]),
        ['PushImm 5', 'PushImm 0', 'Divide 2'],
      );
    });

    test('a modulo by zero stays a modulo', () {
      expect(
        _optimised([_i('PushImm', 5), _i('PushImm', 0), _i('Modulo')]),
        ['PushImm 5', 'PushImm 0', 'Modulo 0'],
      );
    });

    test('a Q16.16 product outside the cell stays a multiply', () {
      // (32768 << 16) * (32768 << 16) >> 16 overflows the cell: the VM faults TYPE, so must this.
      final data = <int>[0x40000000, 0x40000000];
      expect(
        _optimised([_i('PushConst', 0), _i('PushConst', 1), _i('Multiply', 2)], data: data),
        ['PushConst 0', 'PushConst 1', 'Multiply 2'],
      );
    });

    test('Absolute of INT32_MIN stays an instruction', () {
      final data = <int>[-2147483648];
      expect(
        _optimised([_i('PushConst', 0), _i('Absolute')], data: data),
        ['PushConst 0', 'Absolute 0'],
      );
    });

    test('a division whose quotient leaves the cell stays a division', () {
      // (INT32_MAX << 16) / 1 does not fit the cell.
      final data = <int>[2147483647];
      expect(
        _optimised([_i('PushConst', 0), _i('PushImm', 0x10000), _i('Divide', 2)], data: data),
        ['PushConst 0', 'PushImm 65536', 'Divide 2'],
      );
    });
  });

  group('the stream is put back together', () {
    test('a branch target is never folded across or removed', () {
      // Index 1 is a target: the first push is outside the window, so nothing folds.
      expect(
        _optimised(
          [_i('PushImm', 2), _i('PushImm', 3), _i('Add', 2)],
          targets: {1},
        ),
        ['PushImm 2', 'PushImm 3', 'Add 2'],
      );
    });

    test('a removed instruction maps to the next survivor', () {
      final opt = optimizeScriptStream(
        [
          _i('PushImm', 2),
          _i('PushImm', 3),
          _i('Add', 2),
          _i('Store', 7),
        ],
      );
      expect(_listing(opt.instructions), ['PushImm 5', 'Store 7']);
      // The folded value takes the first operand's place; old 1 and 2 were removed, so they map
      // to the next survivor (the `Store`) and old 3 is now instruction 1.
      expect(opt.indexOf.take(4).toList(), [0, 1, 1, 1]);
      expect(opt.removed, 2);
      expect(opt.counts[ScriptOptPass.fold], 2);
    });

    test('when the optimiser is off the stream is what the compile emitted', () {
      // The pass set is empty: not one row is touched, so a before/after measurement is honest.
      final code = [_i('PushImm', 2), _i('PushImm', 3), _i('Add', 2)];
      expect(_optimised(code, passes: const {}), _listing(code));
    });
  });
}
