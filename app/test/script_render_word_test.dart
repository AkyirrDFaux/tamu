/// The render word: the address section's second space, `@r<index>.<handle>.<word>`
/// (`Docs/Services/Script Language.md`, "Aliases"; card t_49e897e0).
///
/// The VM's rows are `RenderRead`/`RenderWrite` (`Docs/Services/Script.md:167-168`, opcode words
/// `0x9000`/`0x9100`), and the text compile has no form for them until now. What the tests here
/// measure:
///  * a read is the three address words pushed in the machine's order and one `RenderRead`, whose
///    word lands in the cell the assignment names;
///  * a write is the same three words, the value, one `RenderWrite` and the `Drop` of the status
///    the row pushes;
///  * a render word is ONE cell whose type is `unknown`, so an assignment type-checks like any
///    other cell's;
///  * an address the buffer will not hold is the renderer's `LINK` at run time, and the text that
///    names it compiles - the compile is handed no buffer. The fault itself is measured on the
///    native harness (`firmware/test/native/script_render_test.cpp`'s machine driven by an image
///    this compile wrote), because a fault needs a machine;
///  * a block may not be named `r<number>`, and the refusal names the rule;
///  * the text round-trips: compile, decompile, compile, byte-identical.
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart';

/// The text's own lowering (`optimize: false`): what the reader states, before any pass, which is
/// the stream each construct is defined to lower to.
ScriptTextCompile _compile(
  String text, {
  Map<String, ScriptFieldBinding> fields = const {},
}) => compileScriptText(text, fields: fields, optimize: false);

/// `Mnemonic parameter` for each instruction.
List<String> _stream(ScriptCompiled compiled) => [
  for (final instruction in compiled.instructions)
    '${instruction.label} ${instruction.parameter}',
];

/// The image as lower-case hex, two digits a byte.
String _hex(Uint8List image) =>
    [for (final byte in image) byte.toRadixString(16).padLeft(2, '0')].join();

/// The word a mnemonic is encoded as (`Script.md`, the instruction table).
int _opcodeWord(String mnemonic) =>
    scriptInstructionTable.values
        .firstWhere((info) => info.mnemonic == mnemonic)
        .opcode <<
    8;

void main() {
  group('the address form', () {
    test('a read of @r0.8.2 compiles to RenderRead with the index, handle and word', () {
      final result = _compile('unknown w = 0\nw = @r0.8.2\n');
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      final compiled = result.compiled!;

      // `RenderRead` pops the buffer index, the handle and the operand word, index deepest
      // (`Script.md:167`), so the compile pushes them in that order and the word it leaves goes
      // into the cell the assignment names.
      expect(_stream(compiled), [
        'PushImm 0',
        'Store 0',
        'PushImm 0',
        'PushImm 8',
        'PushImm 2',
        'RenderRead 0',
        'Store 0',
        'Halt 0',
      ]);

      // The row's own encoding: opcode word 0x9000, parameter word 0 (`Script.md:167`), and the
      // four bytes are that word little endian.
      expect(_opcodeWord('RenderRead'), 0x9000);
      final decoded = ScriptDisassembler.disassemble(compiled.image);
      final at = decoded.instructions
          .firstWhere((instruction) => instruction.mnemonic == 'RenderRead')
          .byteOffset;
      expect(_hex(compiled.image.sublist(at, at + 4)), '00900000');
    });

    test('a write of @r0.8.2 compiles to RenderWrite', () {
      final result = _compile('unknown sway = 0\n@r0.8.3 = sway\n');
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      final compiled = result.compiled!;

      // `RenderWrite` pops index, handle, word offset and value, index deepest, and pushes the
      // status (`Script.md:168`); the line ignores it, so it is dropped where it stands.
      expect(_stream(compiled), [
        'PushImm 0',
        'Store 0',
        'PushImm 0',
        'PushImm 8',
        'PushImm 3',
        'Push 0',
        'RenderWrite 0',
        'Drop 0',
        'Halt 0',
      ]);

      expect(_opcodeWord('RenderWrite'), 0x9100);
      final decoded = ScriptDisassembler.disassemble(compiled.image);
      final at = decoded.instructions
          .firstWhere((instruction) => instruction.mnemonic == 'RenderWrite')
          .byteOffset;
      expect(_hex(compiled.image.sublist(at, at + 4)), '00910000');
    });
  });

  group('a render word is one cell of type unknown', () {
    test('an assignment reads and writes it as a value', () {
      // One cell each way, and the value written is the value's own cell: a `number` is Q16.16,
      // which is the renderer's own fixed point, so 0.5 states the angle's own word.
      final result = _compile(
        'number sway = 0\n'
        '@r0.8.2 = sway\n'
        'unknown w = @r0.8.2\n'
        '@r0.9.0 = 0.5\n',
      );
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      expect(_stream(result.compiled!), [
        'PushImm 0',
        'Store 0',
        'PushImm 0',
        'PushImm 8',
        'PushImm 2',
        'Push 0',
        'RenderWrite 0',
        'Drop 0',
        'PushImm 0',
        'PushImm 8',
        'PushImm 2',
        'RenderRead 0',
        'Store 1',
        // 0.5 is Q16.16 32,768: past the immediate's 32,767, so it is a data word.
        'PushImm 0',
        'PushImm 9',
        'PushImm 0',
        'PushConst 0',
        'RenderWrite 0',
        'Drop 0',
        'Halt 0',
      ]);
      expect(result.compiled!.source.constants, [32768]);
    });

    test('an unknown word cannot be stored into a typed name, and the refusal names both', () {
      expect(
        () => _compile('number n = @r0.8.2\n'),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((refusal) => refusal.fault, 'fault', ScriptCompileFault.unknownAssign)
              .having(
                (refusal) => refusal.problem,
                'problem',
                allOf(contains('`unknown`'), contains('`number`')),
              ),
        ),
        reason: 'a render word is one raw cell; `unknown` is the type that says so',
      );
    });

    test('a container is not one operand word', () {
      expect(
        () => _compile('vector<2> v = [1, 1]\n@r0.8.2 = v\n'),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (refusal) => refusal.problem,
            'problem',
            contains('is not a single value'),
          ),
        ),
      );
    });

    test('an address the buffer will not hold still compiles: the refusal is the renderer\'s', () {
      // Nothing in the compile knows how many instructions buffer 0 holds, or which handles it
      // has, so a word offset past its instruction is `LINK` when the instruction runs
      // (`Script.md:167`). The native harness measures that fault; here the text must compile.
      final result = _compile('@r0.8.99 = 1\n');
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
      expect(_stream(result.compiled!), [
        'PushImm 0',
        'PushImm 8',
        'PushImm 99',
        'PushConst 0',
        'RenderWrite 0',
        'Drop 0',
        'Halt 0',
      ]);
    });
  });

  group('the language rule the form needs', () {
    test('a block named r0 is refused by the compiler, with the reason', () {
      final fields = {
        'r0.Duty': ScriptFieldBinding(
          target: makeBlockInfo(4, 0, 1, 0),
          name: 'Duty',
          type: DataType.number.value,
          size: 4,
        ),
      };
      expect(
        () => _compile('duty := @r0.Duty\n', fields: fields),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((refusal) => refusal.fault, 'fault', ScriptCompileFault.renderBlockName)
              .having(
                (refusal) => refusal.problem,
                'problem',
                allOf(contains('"r0"'), contains('may not be named'), contains('@r0')),
              ),
        ),
        reason:
            '`@r0.8.2` is an operand word, so a block of that name would make one spelling name '
            'two addresses',
      );
    });

    test('a name that is not `r` and a number is still a block name', () {
      // The rule refuses the render space's own head and nothing else: `r0Main` and `Row` are
      // blocks, and `@Row.Duty` resolves through the register as it always did.
      final fields = {
        'Row.Duty': ScriptFieldBinding(
          target: makeBlockInfo(4, 0, 1, 0),
          name: 'Duty',
          type: DataType.number.value,
          size: 4,
        ),
      };
      final result = _compile('duty := @Row.Duty\n', fields: fields);
      expect(result.ok, isTrue, reason: result.diagnostics.join('\n'));
    });

    test('a render word has no alias, and the refusal says where it is written', () {
      final result = _compile('w := @r0.8.2\n');
      expect(result.ok, isFalse);
      expect(result.diagnostics.first.text, contains('an alias names a Register field'));
    });
  });

  group('the text round-trips', () {
    test('compile, decompile, compile, byte-identical', () {
      const text = 'unknown sway = 0\n'
          '@r0.8.2 = sway\n'
          'sway = @r0.8.2 + 1\n'
          '@r0.9.0 = 0.5\n';
      final first = _compile(text).compiled!;
      final body = decompileScriptBody(first.image);
      expect(body.refusal, isNull, reason: body.refusal?.text);

      // The recovered text states the same forms, in the same order: the address where it was
      // written, and the pooled Q16.16 word as the constant the data section holds.
      expect(body.text, contains('@r0.8.2 = value0'));
      expect(body.text, contains('value0 = @r0.8.2 + 1'));
      expect(body.text, contains('const number constant0 = 0.5'));
      expect(body.text, contains('@r0.9.0 = constant0'));

      final again = _compile(body.text!).compiled!;
      expect(sha256Hex(again.image), sha256Hex(first.image));
      expect(again.image, equals(first.image));
    });
  });
}
