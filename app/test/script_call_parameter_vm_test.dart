/// A parameter-passing call, run on the host model of the interpreter (`support/script_vm.dart`).
///
/// The lowering's calling convention is `PullN`'s (`Script.md:174`): the call site pushes the
/// callee's frame base FIRST, as the deepest word, and the arguments above it. The callee's
/// prologue is one `PullN`, which reads that base as the index and copies the argument words into
/// consecutive cells from it. Measured before that fix on the firmware's own interpreter, the
/// callee pushed the base *after* the arguments, so `PullN` read the FIRST ARGUMENT as the index
/// and the frame base as its value - `b = f(a), a = 3` faulted OPERAND with the argument (3) used
/// as a cell index at CellCount 3.
///
/// These cases are end-to-end on purpose: they compile from text and RUN the image, so the stack
/// shape, the cell layout and the interpreter's own `PullN` have to agree. The optimiser's own
/// corpus gate could not see this class of defect: both images (passes off and on) faulted the
/// same way, so the differential was satisfied. Every case runs through both.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';

import 'support/script_vm.dart';

/// Q16.16, so a `number` cell reads as the value the text says (`Script.md` drops the point).
int q16(double value) => (value * 65536).round();

/// `cells` printed as the VM reports them, with the Q16.16 reading beside each.
String dump(List<int> cells) => [
  for (var at = 0; at < cells.length; at++)
    '$at:${cells[at]}(${(cells[at] / 65536).toStringAsFixed(4)})',
].join(' ');

/// Compiles [text] with the passes off and on, runs both images with [cells], asserts they agree
/// and match [expectedCells], and returns the dump line for the handoff.
String runBothWays(String label, String text, List<int> cells, List<int> expectedCells) {
  ScriptVmResult? first;
  for (final optimize in [false, true]) {
    final compile = compileScriptText(text, optimize: optimize);
    expect(
      compile.errors,
      isEmpty,
      reason: '$label (optimize: $optimize): '
          '${compile.diagnostics.map((d) => d.text).join('; ')}',
    );
    final result = runScriptImage(compile.compiled!.image, cells: cells, ticks: 8);
    expect(
      result.faultCode,
      ScriptVmFault.none,
      reason: '$label (optimize: $optimize) faulted at instruction ${result.faultIp}; '
          'cells ${dump(result.cells)}',
    );
    expect(result.state, ScriptVmState.finished, reason: '$label did not halt');
    expect(result.stack, isEmpty, reason: '$label left ${result.stack} on the stack');
    expect(
      result.cells,
      expectedCells,
      reason: '$label (optimize: $optimize): ${dump(result.cells)}',
    );
    first ??= result;
  }
  // ignore: avoid_print
  print('$label: cells ${dump(first!.cells)} stack ${first.stack} log ${first.log}');
  return dump(first.cells);
}

void main() {
  group('a call with a parameter returns the right value', () {
    // `number r` is unused; the function's result is what the expression reads. `a` starts at 3.0
    // and `b = f(a) + a` is 5.0 + 3.0: the second term proves the caller's stack survived the call.
    const one = '(number r) fn f(number x):\n'
        '\treturn x + 2\n'
        '\n'
        'number a\n'
        'number b = f(a) + a\n';

    test('`b = f(a) + a` with `f(x) = x + 2`', () {
      final cells = List<int>.filled(4, 0)..[0] = q16(3.0);
      // a = 3.0, b = f(3.0) + 3.0 = 8.0, and cell 2 is f's frame: its `x` holds 3.0, which is what
      // the device's cell read (management CID 5) would answer.
      runBothWays('f(a)+a', one, cells, [q16(3.0), q16(8.0), q16(3.0)]);

      // The stream itself, so the acceptance names the order rather than only its effect: the
      // index (f's frame base, cell 2) is pushed before the argument's value (cell 0).
      final compile = compileScriptText(one, optimize: false);
      final stream = [
        for (final i in compile.compiled!.instructions) '${i.label} ${i.parameter}',
      ];
      expect(stream.take(4), ['PushImm 2', 'Push 0', 'Call 7', 'Push 0']);
      expect(stream.sublist(7), ['PullN 1', 'Push 2', 'PushConst 0', 'Add 2', 'Return 0']);
    });

    test('a two-parameter call: `b = add2(a, 7)`', () {
      const two = '(number r) fn add2(number x, number y):\n'
          '\treturn x + y\n'
          '\n'
          'number a\n'
          'number b = add2(a, 7)\n';
      final cells = List<int>.filled(4, 0)..[0] = q16(3.0);
      // a = 3.0, b = 10.0, and the frame holds x = 3.0 at cell 2 and y = 7.0 at cell 3.
      runBothWays('add2(a,7)', two, cells, [q16(3.0), q16(10.0), q16(3.0), q16(7.0)]);

      final compile = compileScriptText(two, optimize: false);
      final stream = [
        for (final i in compile.compiled!.instructions) '${i.label} ${i.parameter}',
      ];
      // The frame base is deepest, then x's word, then y's word (7.0 is pooled past +-32,767),
      // and the callee's first instruction is the `PullN` that lands both.
      expect(stream.take(5), ['PushImm 2', 'Push 0', 'PushConst 0', 'Call 6', 'Store 1']);
      expect(stream.sublist(6), ['PullN 2', 'Push 2', 'Push 3', 'Add 2', 'Return 0']);
    });
  });
}
