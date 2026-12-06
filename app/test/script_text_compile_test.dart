/// The text compile end to end: `Docs/Services/Script Language.md` source -> the front end's tree
/// -> the compiler's cells, instructions and image -> the app's own disassembler.
///
/// Every case asserts the INSTRUCTION STREAM, because that is what the lowering decides: the
/// emitter's layout is already proven by `script_emitter_test.dart`, and the cell figures here are
/// the compile's own (declaration order), not a hand-assembled case's.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;

ScriptTextCompile _compile(String text, {int properties = 0}) =>
    compileScriptText(text, properties: properties);

/// `Mnemonic parameter` for each instruction, the parameter in decimal unless it is a branch
/// target, which is written `@index`.
List<String> _stream(ScriptCompiled compiled) => [
  for (final instruction in compiled.instructions)
    '${instruction.label} ${instruction.parameter}',
];

void main() {
  group('the one path: text to image to disassembly', () {
    test('a program compiles and decodes back to the same instruction sequence', () {
      const text = 'number a\n'
          'number b\n'
          'number sum\n'
          'sum = a + b + 1\n';
      final result = _compile(text);
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      final compiled = result.compiled!;

      expect(_stream(compiled), [
        'Push 0',
        'Push 1',
        // 1.0 is Q16.16 65,536: wider than the immediate's 32,767, so it is a data word
        // (`Script.md:102`).
        'PushConst 0',
        'Add 3',
        'Store 2',
        'Halt 0',
      ]);
      expect(compiled.source.constants, [65536]);

      final decoded = ScriptDisassembler.disassemble(compiled.image);
      expect(decoded.instructions, hasLength(compiled.instructions.length));
      for (var at = 0; at < compiled.instructions.length; at++) {
        expect(decoded.instructions[at].mnemonic, compiled.instructions[at].label);
        expect(
          decoded.instructions[at].parameterWord,
          compiled.instructions[at].parameter,
          reason: 'instruction $at',
        );
        expect(decoded.instructions[at].problem, isNull);
      }
    });

    test('the counts are the compile\'s own: cells in declaration order, data words', () {
      const text = 'number a\n'
          'number b\n'
          'number sum\n'
          'sum = a + b\n';
      final compiled = _compile(text).compiled!;
      expect(compiled.report.cellCount, 3);
      expect(compiled.report.localCellCount, 3);
      expect(compiled.report.dataWords, 0);
      expect(compiled.report.stackDepth, 2);
    });
  });

  group('conditions compile to branches', () {
    test('`&&` short-circuits: the right side is guarded by an If', () {
      const text = 'bool a\n'
          'bool b\n'
          'number n\n'
          'if (a && b):\n'
          '\tn = 1\n';
      final compiled = _compile(text).compiled!;
      final stream = _stream(compiled);
      // `a` and `b` are read, the first guards the second, and no `And` word is emitted.
      expect(stream.any((line) => line.startsWith('And')), isFalse);
      // Two Ifs: the one the short-circuit needs, and the branch's own test.
      expect(stream.where((line) => line.startsWith('If ')).length, 2);
      expect(stream.where((line) => line.startsWith('Jump ')), hasLength(1));
      // The condition never reaches a cell: Push a, If -> skip b, Push b, Jump, PushImm 0.
      expect(stream.sublist(0, 6), [
        'Push 0',
        'If 4',
        'Push 1',
        'Jump 5',
        'PushImm 0',
        'If 8',
      ]);
      expect(stream.contains('Store 2'), isTrue);
    });

    test('`||` short-circuits: the right side runs only when the left is zero', () {
      const text = 'bool a\n'
          'bool b\n'
          'number n\n'
          'if (a || b):\n'
          '\tn = 1\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.any((line) => line.startsWith('Or ')), isFalse);
      expect(stream.sublist(0, 6), [
        'Push 0',
        'If 4',
        'PushImm 1',
        'Jump 5',
        'Push 1',
        'If 8',
      ]);
    });

    test('a condition with a comparison leaves no cell behind', () {
      const text = 'number n\n'
          'number m\n'
          'if (n < m):\n'
          '\tm = 1\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.sublist(0, 5), ['Push 0', 'Push 1', 'Less 0', 'If 6', 'PushConst 0']);
    });

    test('`&&` in a value position still short-circuits, then the cell is written', () {
      const text = 'bool a\n'
          'bool b\n'
          'bool both\n'
          'both = a && b\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.where((line) => line.startsWith('And')), isEmpty);
      expect(stream.contains('Store 2'), isTrue);
      expect(stream.contains('PushImm 0'), isTrue);
    });

    test('`!` is one Not over the condition', () {
      const text = 'bool a\nbool b\nb = !a\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.sublist(0, 3), ['Push 0', 'Not 0', 'Store 1']);
    });
  });

  group('arithmetic', () {
    test('a chain of one operator is one n-ary word, Q16.16 literals included', () {
      const text = 'number a\nnumber b\nnumber c\nnumber r\nr = a + b + c + 1\n';
      expect(_stream(_compile(text).compiled!).first, 'Push 0');
      final stream = _stream(_compile(text).compiled!);
      expect(stream.contains('Add 4'), isTrue);
      expect(stream.contains('PushConst 0'), isTrue);
    });

    test('`-` and `/` are the same binary words; a divide is not guarded', () {
      const text = 'number a\nnumber b\nnumber r\nr = a / b\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.sublist(0, 4), ['Push 0', 'Push 1', 'Divide 2', 'Store 2']);
      // A division by zero faults the instruction (`Script.md:125`); the compiler adds no check.
      expect(stream.where((line) => line.startsWith('If')), isEmpty);
    });

    test('an index step stays integer arithmetic', () {
      const text = 'index i\ni = i + 1\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.sublist(0, 4), ['Push 0', 'PushImm 1', 'Add 2', 'Store 0']);
      expect(stream.any((line) => line.startsWith('IntToNumber')), isFalse);
    });

    test('an index at a number site becomes IntToNumber', () {
      const text = 'index i\nnumber n\nn = i\n';
      expect(_stream(_compile(text).compiled!).sublist(0, 3), [
        'Push 0',
        'IntToNumber 0',
        'Store 1',
      ]);
    });
  });

  group('containers', () {
    test('a vector addition is one vector word over both operands', () {
      const text = 'vector<3> a\nvector<3> b\nvector<3> c\nc = a + b\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.sublist(0, 7), [
        'Push 0',
        'Push 1',
        'Push 2',
        'Push 3',
        'Push 4',
        'Push 5',
        'AddV 3',
      ]);
      expect(stream.sublist(7, 10), ['Store 8', 'Store 7', 'Store 6']);
    });

    test('a scalar scales every element as its own multiply', () {
      const text = 'vector<3> a\nvector<3> c\nc = a * 2\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.where((line) => line.startsWith('MulV')), isEmpty);
      expect(stream.where((line) => line.startsWith('Multiply 2')), hasLength(3));
      expect(stream.where((line) => line.startsWith('Store ')), hasLength(3));
    });

    test('a struct literal is a data run and a copy is one Copy', () {
      const text = 'struct Sample:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          'Sample s = [1, 2]\n'
          'Sample t = s\n';
      final compiled = _compile(text).compiled!;
      final stream = _stream(compiled);
      expect(stream.sublist(0, 3), [
        'PushImm 0',
        'PushImm 0',
        'CopyFromConst 2',
      ]);
      expect(stream.sublist(3, 6), ['PushImm 0', 'PushImm 2', 'Copy 2']);
      // The data section is the literal's two Q16.16 words.
      expect(compiled.source.constants, [65536, 131072]);
    });

    test('a copy pushes the source address as a literal, not the cell\'s value', () {
      // A pad cell in front moves the container off cell 0, and a's first element is 5.0
      // (Q16.16 327,680): `Push cell 1` would copy from address 327,680 instead of address 1
      // (`Script.md:175` - `Copy` pops the source index under the destination index).
      const text = 'number pad\n'
          'vector<2> a = [5, 7]\n'
          'vector<2> b\n'
          'b = a\n';
      final stream = _stream(_compile(text).compiled!);
      final copyAt = stream.indexOf('Copy 2');
      expect(copyAt, greaterThan(1));
      expect(stream.sublist(copyAt - 2, copyAt + 1), [
        'PushImm 1',
        'PushImm 3',
        'Copy 2',
      ]);
      // Nothing in the stream reads a container through `Push`: only elements are ever loaded.
      expect(stream, isNot(contains('Push 1')));
    });

    test('a vector element read and write use cell arithmetic', () {
      const text = 'vector<3> v\nv[1] = 5\nnumber first\nfirst = v[0]\n';
      final compiled = _compile(text).compiled!;
      final stream = _stream(compiled);
      // 5.0 is Q16.16 327,680, a data word; the store is the element's own cell.
      expect(stream.sublist(0, 2), ['PushConst 0', 'Store 1']);
      expect(compiled.source.constants, [327680]);
      expect(stream.sublist(2, 4), ['Push 0', 'Store 3']);
    });
  });

  group('functions', () {
    test('parameters are pulled into the frame, and a result is left on the stack', () {
      const text = '(number r) fn add(number a, number b):\n'
          '\treturn a + b\n'
          '\n'
          'number x\n'
          'number y\n'
          'number z\n'
          'z = add(x, y)\n';
      final compiled = _compile(text).compiled!;
      final stream = _stream(compiled);
      expect(compiled.functions.single.name, 'add');
      // Words the caller pushes: add's frame base (the `PullN` index) and the two argument words.
      expect(compiled.functions.single.inCount, 3);
      expect(compiled.functions.single.outCount, 1);
      final entry = compiled.functions.single.entry;
      // `PullN` reads its index as the DEEPEST word it pops (`Script.md:174`), so the call site
      // pushes the frame base FIRST and the arguments above it; the callee just pulls.
      expect(stream.sublist(0, entry), [
        'PushImm 3',
        'Push 0',
        'Push 1',
        'Call $entry',
        'Store 2',
        'Halt 0',
      ]);
      expect(stream.sublist(entry, entry + 4), [
        'PullN 2',
        'Push 3',
        'Push 4',
        'Add 2',
      ]);
      expect(stream.sublist(entry + 4), ['Return 0']);
    });

    test('a `-` in a results list drops that word and keeps the count', () {
      const text = '(number lo, number hi) fn ends():\n'
          '\treturn 1, 2\n'
          '\n'
          'number a\n'
          '(a, -) = ends()\n';
      final stream = _stream(_compile(text).compiled!);
      final call = stream.indexWhere((line) => line.startsWith('Call '));
      // Results are left on the stack left to right (`Script.md:50`), so the last one is on top
      // and is dropped first; the kept result is stored after it.
      expect(stream, hasLength(7), reason: stream.join(' | '));
      expect(stream.sublist(0, 4), ['Call 4', 'Drop 0', 'Store 0', 'Halt 0'],
          reason: stream.join(' | '));
      expect(call, 0);
    });
  });

  group('loops', () {
    test('an undecidable loop warns as a list, yields at its back edge, and compiles', () {
      const text = 'index n\nindex limit\nwhile (n < limit):\n\tn = n + 1\n';
      final result = _compile(text);
      expect(result.ok, isTrue);
      expect(result.warnings, hasLength(1));
      expect(result.warnings.single.name, 'SCRIPT_COMPILE_TRIP_COUNT');
      final stream = _stream(result.compiled!);
      expect(stream.contains('Yield 0'), isTrue);
      final jump = stream.indexWhere((line) => line.startsWith('Jump '));
      expect(stream[jump - 1], 'Yield 0');
    });

    test('a for whose bound is a literal unrolls and takes no back edge', () {
      const text = 'index i\nindex total\nfor (index i = 0, i < 3, i = i + 1):\n'
          '\ttotal = total + i\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.any((line) => line.startsWith('Yield')), isFalse);
      expect(stream.where((line) => line.startsWith('Add 2')), hasLength(3));
    });

    test('a selector unrolls over the declared length with constant cells', () {
      const text = 'vector<3> v\nnumber total\n'
          'for (number t, index i, v):\n'
          '\ttotal = total + t\n';
      final stream = _stream(_compile(text).compiled!);
      expect(stream.any((line) => line.startsWith('Yield')), isFalse);
      // Each pass reads the element's cell and writes its position as the same constant.
      expect(stream.contains('Push 0'), isTrue);
      expect(stream.contains('Push 1'), isTrue);
      expect(stream.contains('Push 2'), isTrue);
      expect(stream.contains('PushImm 2'), isTrue);
    });

    test('a proven never-ending loop needs no warning but a refused one reports', () {
      const passender = 'number n\nwhile (true):\n\tdelay(250)\n';
      final ok = _compile(passender);
      expect(ok.ok, isTrue);
      expect(ok.warnings, isEmpty);

      const refused = 'number n\nwhile (true):\n\tn = n + 1\n';
      final bad = _compile(refused);
      expect(bad.ok, isFalse);
      expect(
        bad.errors.map((e) => e.name),
        contains('SCRIPT_COMPILE_NO_BACK_EDGE'),
      );
      expect(bad.compiled, isNull);
    });

    test('break leaves the innermost loop', () {
      const text = 'for (index i = 0, i < 4, i = i + 1):\n'
          '\tindex j\n'
          '\tfor (index j = 0, j < 2, j = j + 1):\n'
          '\t\tbreak\n';
      // The LOWERING's shape: one `break` per unrolled body, the inner loop unrolled twice inside
      // each of the four outer iterations. (With the optimiser on, the first `break` jumps out of
      // the whole unrolled loop, so everything after it is dead and the program compiles to
      // nothing - which is what `script_optimizer_test.dart` measures, not what this pins.)
      final stream = _stream(compileScriptText(text, optimize: false).compiled!);
      expect(stream.where((line) => line.startsWith('Jump ')), hasLength(8));
    });
  });

  group('aliases', () {
    const fields = {
      'Block.Field': ScriptFieldBinding(
        target: 0x0102,
        name: 'value',
        type: 0x06, // Number
        size: 4,
      ),
      'Block.Light': ScriptFieldBinding(
        target: 0x0203,
        name: 'lit',
        type: 0x04, // Bool
        size: 4,
      ),
      'Block.Gain': ScriptFieldBinding(
        target: 0x0304,
        name: 'gain',
        type: 0x06,
        size: 4,
      ),
      'Block.Note': ScriptFieldBinding(
        target: 0x0405,
        name: 'note',
        type: 0x0A, // Text: not cells a script holds
        size: 16,
      ),
    };

    test('a read of the name is one ReadField against its link', () {
      const text = 'v := @Block.Field\nnumber n\nn = v\n';
      final compiled = compileScriptText(text, fields: fields).compiled!;
      // An alias is the field's address (Script Language.md:92), so the file
      // carries one link and a live access that indexes it.
      expect(compiled.source.bindings, hasLength(1));
      expect(compiled.source.bindings.single.target, 0x0102);
      final reads = _stream(compiled).where((l) => l.startsWith('ReadField '));
      expect(reads, hasLength(1));
      final operand = int.parse(reads.single.split(' ').last);
      expect(operand >> 8, 0, reason: 'link 0');
      expect(operand & 0xFF, 1, reason: 'one cell');
    });

    test('a store into the name is one WriteField, per statement', () {
      const text = 'lit := @Block.Light\n'
          'g := @Block.Gain\n'
          'lit = true\n'
          'g = 1\n'
          'number x\n'
          'x = g\n';
      final compiled = compileScriptText(text, fields: fields).compiled!;
      // One link per field, and one access per store/read - never a mirror
      // refreshed before the dispatch.
      expect(compiled.source.bindings, hasLength(2));
      expect(
        _stream(compiled).where((l) => l.startsWith('WriteField ')),
        hasLength(2),
      );
      expect(
        _stream(compiled).where((l) => l.startsWith('ReadField ')),
        hasLength(1),
      );
    });

    test('a field the metadata does not hold is refused by name', () {
      expect(
        () => compileScriptText('v := @Block.Nope\n'),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (r) => r.fault,
            'fault',
            ScriptCompileFault.unresolvedBinding,
          ),
        ),
      );
      // A number is resolved against the metadata too: no guessed `BlockInfo`.
      expect(
        () => compileScriptText('v := @9.0.9\n', fields: fields),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (r) => r.fault,
            'fault',
            ScriptCompileFault.unresolvedBinding,
          ),
        ),
      );
    });

    test('a field whose metadata is not cells a script holds is refused', () {
      expect(
        () => compileScriptText('v := @Block.Note\n', fields: fields),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (r) => r.fault,
            'fault',
            ScriptCompileFault.bindingType,
          ),
        ),
      );
    });
  });

  group('branches', () {
    test('if / else if / else guards each arm and jumps past the rest', () {
      const text = 'number v\n'
          'number band\n'
          'if (v < 10):\n'
          '\tband = 1\n'
          'else if (v < 20):\n'
          '\tband = 2\n'
          'else:\n'
          '\tband = 3\n';
      final compiled = _compile(text).compiled!;
      final stream = _stream(compiled);
      final ifs = [
        for (var at = 0; at < stream.length; at++)
          if (stream[at].startsWith('If ')) at,
      ];
      expect(ifs, hasLength(2));
      // Each arm that is followed by another ends with a Jump to the same end.
      final jumps = [
        for (var at = 0; at < stream.length; at++)
          if (stream[at].startsWith('Jump ')) stream[at],
      ];
      expect(jumps, hasLength(2));
      expect(jumps.toSet(), hasLength(1), reason: 'both arms leave for the same end');
      final end = int.parse(jumps.first.split(' ').last);
      expect(stream[end], 'Halt 0');
    });

    test('a struct is passed and returned as its cell run', () {
      const text = 'struct Pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          '\n'
          '(Pair r) fn id(Pair p):\n'
          '\treturn p\n'
          '\n'
          'Pair s = [1, 2]\n'
          'Pair t = id(s)\n';
      final result = _compile(text);
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      final compiled = result.compiled!;
      expect(compiled.functions.single.inCount, 3);
      expect(compiled.functions.single.outCount, 2);
      final stream = _stream(compiled);
      final call = stream.indexWhere((line) => line.startsWith('Call '));
      // The call site pushes the frame base (the `PullN` index, `Script.md:174`) and then the
      // source's two cells; the call leaves two results, stored descending.
      expect(stream.sublist(call - 3, call + 3), [
        'PushImm 4',
        'Push 0',
        'Push 1',
        'Call ${compiled.functions.single.entry}',
        'Store 3',
        'Store 2',
      ]);
    });
  });

  group('the document\'s own examples', () {
    test('a bounded loop compiles, and its listing is the acceptance table', () {
      const text = 'index n = 4\n'
          'number total = 0\n'
          'for (index i = 0, i < n, i = i + 1):\n'
          '\ttotal = total + i * n\n';
      final result = _compile(text);
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      final compiled = result.compiled!;
      final decoded = ScriptDisassembler.disassemble(compiled.image);
      // ignore: avoid_print
      print('--- Bounded Loop: ${compiled.image.length} B, '
          '${compiled.report.instructionCount} instructions');
      for (final instruction in decoded.instructions) {
        // ignore: avoid_print
        print(
          '${instruction.index.toString().padLeft(3)} '
          '${instruction.mnemonic.padRight(12)} ${instruction.parameterText}',
        );
      }
      expect(decoded.instructions, hasLength(compiled.instructions.length));
    });
  });
}
