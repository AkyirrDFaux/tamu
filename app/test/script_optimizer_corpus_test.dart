/// The optimiser's behaviour gate: a GENERATED corpus, not a hand-written case list.
///
/// The card that this file answers measured that the previous gate (twenty hand-written programs,
/// three cell initialisations) approved eight optimisation passes while CSE silently miscompiled
/// `a = a + 1; b = a + 1`. That defect was invisible not because the oracle was wrong but because
/// no case stored into a cell and reused a value computed from it, so the gate could not express
/// the bug. This file enumerates small programs over a fixed alphabet instead, so the shapes the
/// passes exist for are present by construction.
///
/// The oracle is the PLAIN compile: `optimize: false` is the lowering itself, and every generated
/// program is compiled both ways and run in the same host VM (`support/script_vm.dart`). The
/// observable state compared is the one the card names - cells, fields, the stack, the state, the
/// fault code and the log - after the same number of ticks.
///
/// # The alphabet
///
/// Nine statements, each a whole script-language statement (some are a compound statement, which
/// is why the statement count and the line count differ):
///
///   A  `a = a + 1`                                     self-reference
///   B  `b = a + 1`                                     store then read (with A: the CSE trap)
///   C  `a = b`                                         store then read
///   D  `a = 3`                                         assignment; D after D is store-then-store
///   E  `if (a < b): a = 1 else: a = 2`                 both arms write the same cell
///   F  `for (index i = 0, i < 2, i = i + 1): a = a + i` loop body writes another cell
///   G  `for (index i = 0, i < 2, i = i + 1): i = i + 1` loop body writes the counter
///   H  `b = f() + f()`                                  a call whose result is re-read
///   I  `c = a / b`                                       a value whose divisor may be zero
///
/// `f` is `(number r) fn f(): return 2`, declared in every program. The call shape is
/// parameterless because H is about a call whose RESULT is re-read, not about argument passing;
/// a parameter-passing call's stack shape (the frame base as `PullN`'s index, the argument words
/// above it) is covered end to end by `script_call_parameter_vm_test.dart`. That defect is fixed:
/// the callee used to push the frame base after the arguments, so `PullN` read the first argument
/// as the index and every parameter call faulted in BOTH images - which is exactly the shape a
/// differential cannot see, and why the fix has its own running test rather than a corpus form.
///
/// # The bound
///
/// Every program is an ordered sequence of statements over the alphabet, and the enumeration is
/// finite by a product rather than by a sample:
///
///   * all ordered PAIRS      9 x 9            =  81
///   * all ordered TRIPLES    9 x 9 x 9        = 729
///   * all ordered QUADRUPLES over the four straight-line forms {A, B, C, D} = 256
///                                            total = 1066 programs
///
/// That is 2-4 statement slots, 1066 programs, 3 cell initialisations each, both images: 6,396
/// executions of a handful of instructions each, no device and no build. The zero initialisation
/// makes `I`'s divisor zero, so the 256 runs of a program containing `I` with that initialisation
/// compare a fault and the log it wrote.
///
/// # Cells are observable, so the one accepted difference is NAMED
///
/// A cell's final value is readable through management CID 5, so a gate that ignores cells would
/// hide a wrong value. The one difference the optimiser is allowed to make is the dead-cell caveat
/// (`t_749998e7`): `Store c; Push c` may be replaced by the value already on the stack, so c keeps
/// its previous value instead of the one the store wrote. This corpus excludes exactly the cells
/// whose executed `Store` the optimised run NO LONGER PERFORMS - the store the value-forwarding
/// peephole or dead-store elimination removed - computed from the two runs' executed instructions,
/// never from the cell values being compared. Every other cell is compared exactly, including one
/// whose store is still there but whose value was computed wrongly: that is what keeps the
/// `a = a + 1; b = a + 1` CSE defect visible (b's store survives; only its value changes). If a
/// rewrite removed a store whose value the program later READS, the read's wrong value would show
/// up in the stack or in another cell, which are compared in full - so the exclusion can only hide
/// a dump nothing in the program reads. The excluded set is counted and its first twenty
/// differences printed with the program that produced them.
library;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';

import 'support/script_vm.dart';

/// One alphabet entry: a stable id and the statement's text.
class _Form {
  const _Form(this.id, this.text);

  final String id;
  final String text;
}

const List<_Form> _alphabet = [
  _Form('A', 'a = a + 1'),
  _Form('B', 'b = a + 1'),
  _Form('C', 'a = b'),
  _Form('D', 'a = 3'),
  _Form('E', 'if (a < b):\n\ta = 1\nelse:\n\ta = 2'),
  _Form('F', 'for (index i = 0, i < 2, i = i + 1):\n\ta = a + i'),
  _Form('G', 'for (index i = 0, i < 2, i = i + 1):\n\ti = i + 1'),
  _Form('H', 'b = f() + f()'),
  _Form('I', 'c = a / b'),
];

/// The function every program declares, so a call shape is always available.
const String _function = '(number r) fn f():\n\treturn 2';

/// One generated program: which alphabet entries it uses, and its source.
class _Program {
  _Program(this.forms);

  final List<_Form> forms;

  String get name => forms.map((f) => f.id).join(' ');

  String get text =>
      '$_function\n'
      '\n'
      'number a\n'
      'number b\n'
      'number c\n'
      '${forms.map((f) => f.text).join('\n')}\n';

  @override
  String toString() => '$name\n$text';
}

/// The three cell initialisations every program is run with. They are word patterns, not script
/// values: a `number` cell may hold any 32-bit word, so the edges scheme is what makes wrapping
/// additions and sign comparisons run.
const List<List<int>> _initialisations = [
  [0, 0, 0, 0],
  [3, -2, 7, 0],
  [2147483647, -2147483648, 65536, -65536],
];

List<int> _cellsFor(int index) {
  final pattern = _initialisations[index];
  final cells = <int>[];
  for (var i = 0; i < 64; i++) {
    cells.add(pattern[i % pattern.length]);
  }
  return cells;
}

/// The generated corpus, by the bound above.
List<_Program> _generate() {
  final programs = <_Program>[];
  for (final a in _alphabet) {
    for (final b in _alphabet) {
      programs.add(_Program([a, b]));
    }
  }
  for (final a in _alphabet) {
    for (final b in _alphabet) {
      for (final c in _alphabet) {
        programs.add(_Program([a, b, c]));
      }
    }
  }
  final straight = _alphabet.sublist(0, 4);
  for (final a in straight) {
    for (final b in straight) {
      for (final c in straight) {
        for (final d in straight) {
          programs.add(_Program([a, b, c, d]));
        }
      }
    }
  }
  return programs;
}

ScriptCompiled _compile(_Program program, {required bool optimize}) {
  final ScriptTextCompile result;
  try {
    result = compileScriptText(program.text, optimize: optimize);
  } on ScriptCompileRefused catch (refused) {
    fail('a generated program was refused\n${program.name}\n${program.text}\n$refused');
  }
  if (result.compiled == null) {
    fail(
      'a generated program did not compile\n${program.name}\n${program.text}\n'
      '${result.diagnostics.map((d) => '${d.name}: ${d.message}').join('\n')}',
    );
  }
  return result.compiled!;
}

/// The body as the image's own reader states it: what a failing program is quoted with.
List<String> _body(ScriptCompiled compiled) => [
  for (final instruction in ScriptDisassembler.disassemble(
    compiled.image,
  ).instructions)
    '${instruction.mnemonic} ${instruction.parameterText}'.trimRight(),
];

/// Cells whose executed `Store` the optimised run no longer performs: the value-forwarding
/// peephole removes `Store c; Push c` (the value stays on the stack) and dead-store elimination
/// removes an overwritten store, so c keeps its previous value. That is the one accepted
/// dead-cell difference (`t_749998e7`), computed from the two runs' executed stores, not from
/// their cell values. A run that addressed cells through a stack value turns the exclusion off:
/// the scan cannot see which cells those instructions touched, so it compares every cell instead
/// of guessing.
Set<int> _elidedStores(ScriptVmResult plain, ScriptVmResult optimised) {
  if (plain.indirectWrites || optimised.indirectWrites) return const {};
  final optimisedStores = optimised.stores.toSet();
  return {
    for (final cell in plain.stores.toSet())
      if (!optimisedStores.contains(cell)) cell,
  };
}

String _compare(
  _Program program,
  int init,
  ScriptVmResult plain,
  ScriptVmResult optimised,
  Set<int> masked,
) {
  final differences = <String>[];
  void check(String what, Object? a, Object? b) {
    if (a != b) differences.add('$what: plain $a / optimised $b');
  }

  check('state', plain.state, optimised.state);
  check('fault', plain.faultCode, optimised.faultCode);
  check('stack', plain.stack.join(','), optimised.stack.join(','));
  check('log', plain.log.join(','), optimised.log.join(','));
  check('field keys', (plain.fields.keys.toList()..sort()).join(','),
      (optimised.fields.keys.toList()..sort()).join(','));
  for (final key in plain.fields.keys) {
    check(
      'field $key',
      (plain.fields[key] ?? const []).join(','),
      (optimised.fields[key] ?? const []).join(','),
    );
  }
  final count = plain.cells.length < optimised.cells.length
      ? plain.cells.length
      : optimised.cells.length;
  for (var cell = 0; cell < count; cell++) {
    if (masked.contains(cell)) continue;
    check('cell $cell', plain.cells[cell], optimised.cells[cell]);
  }
  if (differences.isEmpty) return '';
  return '${program.name} (init ${init + 1})\n${program.text}\n'
      '${differences.join('\n')}\n'
      'plain body:\n${_body(_compile(program, optimize: false)).join('\n')}';
}

void main() {
  test('the alphabet and its bound', () {
    final programs = _generate();
    // ignore: avoid_print
    print(
      'alphabet ${_alphabet.map((f) => f.id).join(', ')}; '
      'bound 9^2 + 9^3 + 4^4 = ${9 * 9 + 9 * 9 * 9 + 4 * 4 * 4 * 4} programs; '
      'generated ${programs.length}; '
      '${_initialisations.length} initialisations; '
      '${programs.length * _initialisations.length * 2} image runs',
    );
    expect(programs.length, 1066);
    // Every shape the card names is present by construction.
    for (final id in ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I']) {
      expect(programs.any((p) => p.forms.any((f) => f.id == id)), isTrue,
          reason: 'the alphabet entry $id is never generated');
    }
    expect(
      programs.any((p) => p.forms.length == 2 &&
          p.forms[0].id == 'A' && p.forms[1].id == 'B'),
      isTrue,
      reason: '`a = a + 1; b = a + 1` must be a generated program, not only a handwritten case',
    );
  });

  test('the CSE trap shape is generated and compiles to two sums', () {
    final programs = _generate();
    final trap = programs.firstWhere(
      (p) => p.forms.length == 2 && p.forms[0].id == 'A' && p.forms[1].id == 'B',
    );
    // ignore: avoid_print
    print('generated trap: ${trap.name}\n${trap.text}');
    final plain = _compile(trap, optimize: false);
    final optimised = _compile(trap, optimize: true);
    int adds(ScriptCompiled c) =>
        _body(c).where((line) => line.startsWith('Add')).length;
    expect(adds(plain), 2);
    expect(adds(optimised), 2,
        reason: 'the second `a + 1` needs the old `a`, so neither sum may be reused');
    expect(_body(optimised).join(' | '), contains('Store cell 0'));
    expect(_body(optimised).join(' | '), contains('Store cell 1'));
  });

  test('every generated program runs to the same observable state', () {
    final programs = _generate();
    final stopwatch = Stopwatch()..start();
    var changedStreams = 0;
    var maskedPrograms = 0;
    var maskedCells = 0;
    var differentlyMasked = 0;
    var faulted = 0;
    var finished = 0;
    final failures = <String>[];
    final maskedExamples = <String>[];
    for (final program in programs) {
      final plainCompiled = _compile(program, optimize: false);
      final optimisedCompiled = _compile(program, optimize: true);
      final plainDecoded = ScriptDisassembler.disassemble(plainCompiled.image);
      if (plainDecoded.problems.isNotEmpty) {
        failures.add(
          'the plain image has a decoding problem\n${program.name}\n'
          '${program.text}\n${plainDecoded.problems.join('\n')}',
        );
        break;
      }
      if (plainCompiled.report.instructionCount !=
          optimisedCompiled.report.instructionCount) {
        changedStreams++;
      }
      var programMasked = false;
      for (var init = 0; init < _initialisations.length; init++) {
        final cells = _cellsFor(init);
        final plain =
            runScriptImage(plainCompiled.image, cells: cells, ticks: 64);
        final optimised = runScriptImage(
          optimisedCompiled.image,
          cells: cells,
          ticks: 64,
        );
        if (plain.state == ScriptVmState.error) faulted++;
        if (plain.state == ScriptVmState.finished) finished++;
        final masked = _elidedStores(plain, optimised);
        if (masked.isNotEmpty) {
          programMasked = true;
          maskedCells += masked.length;
        }
        for (final cell in masked) {
          if (plain.cells[cell] != optimised.cells[cell]) {
            differentlyMasked++;
            if (maskedExamples.length < 20) {
              maskedExamples.add(
                '${program.name} init ${init + 1} cell $cell: '
                'plain ${plain.cells[cell]} / optimised '
                '${optimised.cells[cell]} (the optimised image has no Store $cell)',
              );
            }
          }
        }
        final difference =
            _compare(program, init, plain, optimised, masked);
        if (difference.isNotEmpty) {
          failures.add(difference);
          break;
        }
      }
      if (programMasked) maskedPrograms++;
      if (failures.isNotEmpty) break;
    }
    stopwatch.stop();
    // ignore: avoid_print
    print(
      'corpus: ${programs.length} programs, '
      '${_initialisations.length} initialisations, '
      '2 images each = ${programs.length * _initialisations.length * 2} runs, '
      '${stopwatch.elapsedMilliseconds} ms\n'
      'the passes rewrote $changedStreams of ${programs.length} streams\n'
      'dead-store dumps skipped: $maskedCells cells in $maskedPrograms programs, '
      '$differentlyMasked of them actually differ\n'
      'runs that finished: $finished, faulted identically: $faulted\n'
      'live differences: ${failures.length}',
    );
    if (maskedExamples.isNotEmpty) {
      // ignore: avoid_print
      print('masked differences named:\n${maskedExamples.join('\n')}');
    }
    expect(failures, isEmpty, reason: failures.join('\n\n'));
    expect(changedStreams, greaterThan(0),
        reason: 'the corpus must exercise the passes, not only the plain path');
  });

  test('the host VM agrees with the cell-space reading of a plain body', () {
    // A smoke test of the model's branch, loop, arithmetic and cell-space reading: a sum, a
    // self-reference, a comparison branch and a loop. If the Dart model were wrong about, say,
    // signed comparison or the loop's Yield, this would show before the differential's meaning
    // was trusted.
    final program = _Program(const [
      _Form('A', 'a = a + 1'),
      _Form('D', 'a = 3'),
      _Form('E', 'if (a < b):\n\ta = 1\nelse:\n\ta = 2'),
      _Form('F', 'for (index i = 0, i < 2, i = i + 1):\n\ta = a + i'),
    ]);
    final compiled = _compile(program, optimize: false);
    final result = runScriptImage(compiled.image, cells: _cellsFor(1), ticks: 64);
    expect(result.state, ScriptVmState.finished);
    expect(result.faultCode, ScriptVmFault.none);
    expect(result.stack, isEmpty);
    // Small init scheme: a = 3, b = -2, c = 7 (raw words, so a is 3/65536 in Q16.16).
    // `a = a + 1` adds 1.0; `a = 3` stores 3.0 (196,608); `3 < -2` is false -> `a = 2.0`;
    // the loop adds 0.0 then 1.0 -> 3.0 (196,608).
    expect(result.cells[0], 196608);
    expect(
      listEquals(result.cells.sublist(0, 3), [196608, -2, 7]),
      isTrue,
      reason: 'cells 0..2 are a, b, c: ${result.cells.sublist(0, 3)}',
    );
  });
}
