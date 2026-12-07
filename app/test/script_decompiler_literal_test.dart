/// A bracketed literal written into one of the body's OWN cells: `CopyFromConst`.
///
/// `_writeLiteralWords` (`script_program_compiler.dart`) lowers a container literal whose
/// destination is a body cell run - not a field alias - as `PushImm offset` (the literal's first
/// word in the data section), `PushImm cell` (the destination run) and `CopyFromConst n`. Card
/// `t_e40c91fb`: those three instructions had no source form in the reader, so a body the compiler
/// itself wrote came back as "the language states this as a bracketed literal ... and this reader
/// does not reconstruct it yet". They are one line of the language, and the shape of that line is
/// the destination's own: a vector's elements in order, a `matrix<r, c>`'s rows one bracket each,
/// row-major (`Script Language.md:136`).
///
/// The matrix half is derived, never guessed: an image states no rows or columns for a cell run, so
/// the run is a `matrix<2, 3>` only when the body moves it whole to or from a field whose own
/// `ValueInfo` is that matrix (`0x0212`, 24 B, six cells) AND no cell of it is addressed on its own
/// (the language subscripts a matrix `m[row, column]`, `Script Language.md:134`). Without that
/// fact the run is a flat `vector<n>`, and both spellings recompile to the same bytes.
///
/// Every quote below is the module's own measurement: the body's length and sha256, the recovered
/// text, and the recompile reproducing both.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/sha256.dart';

/// A 24 B `matrix<2, 3>` row (`0x0212`, six cells) and a 12 B `vector<3>` row (`0x0103`), as the
/// register states them.
const fields = {
  'Panel.Matrix': ScriptFieldBinding(
    target: 0x1800300,
    name: 'Matrix',
    type: 0x0212,
    size: 24,
  ),
  'Panel.Triple': ScriptFieldBinding(
    target: 0x1800400,
    name: 'Triple',
    type: 0x0103,
    size: 12,
  ),
};

List<int> compiled(String source) {
  final outcome = compileScriptText(source, fields: fields, properties: 0x8);
  expect(outcome.errors, isEmpty, reason: outcome.errors.map((e) => e.text).join('\n'));
  return outcome.compiled!.image;
}

/// The body the text compiles back to, measured the only way this module accepts: length and
/// sha256 of the image.
({int length, String sha256}) shapeOf(List<int> image) =>
    (length: image.length, sha256: sha256Hex(image));

void main() {
  group('a literal written into a body cell comes back as the line it is', () {
    test('a `vector<3>` literal is `[7, 8, 9]`, and the body recompiles', () {
      final image = compiled(
        'vector<3> v = [7, 8, 9]\n'
        'w := @Panel.Triple\n'
        'w = v\n',
      );
      // The opcode under test is really in the body, and it is the whole literal.
      final disassembly = ScriptDisassembler.disassemble(image);
      final at = disassembly.instructions.indexWhere(
        (i) => i.mnemonic == 'CopyFromConst',
      );
      expect(at, greaterThan(1));
      expect(disassembly.instructions[at].resolved, 3);
      expect(disassembly.instructions[at - 2].mnemonic, 'PushImm');
      expect(disassembly.instructions[at - 1].mnemonic, 'PushImm');

      final result = decompileScriptBody(image, fieldTypes: {0x1800400: 0x0103});
      expect(result.offered, isTrue, reason: result.refusal?.text);
      expect(result.reproducedBy, ScriptDecompileDoor.lowering);
      expect(
        result.text,
        'vector<3> value0 = [7, 8, 9]\n'
        'w := @Panel.Triple\n'
        'w = value0\n',
      );

      final want = shapeOf(image);
      // ignore: avoid_print
      print('vector<3> literal: ${want.length} B, sha256 ${want.sha256}');
      expect(want.length, 111);
      expect(
        want.sha256,
        'd12a4f00cbfd82b97d39e9ab2b542ba06ffdecc59a91fc1a260f5d059e394f27',
      );
      expect(result.reportedSha256, want.sha256);

      final again = compileScriptText(
        result.text!,
        fields: fields,
        properties: 0x8,
        optimize: false,
      );
      expect(again.errors, isEmpty);
      expect(shapeOf(again.compiled!.image), want);
    });

    test('a `matrix<2, 3>` literal is `[[1, 2, 3], [4, 5, 6]]`, row by row', () {
      final image = compiled(
        'matrix<2, 3> place = [[1, 2, 3], [4, 5, 6]]\n'
        'm := @Panel.Matrix\n'
        'm = place\n',
      );
      final disassembly = ScriptDisassembler.disassemble(image);
      final at = disassembly.instructions.indexWhere(
        (i) => i.mnemonic == 'CopyFromConst',
      );
      expect(at, greaterThan(1));
      expect(disassembly.instructions[at].resolved, 6);

      // The rows come from the FIELD's own `ValueInfo` (`0x0212`), which is the only fact an image
      // can carry about a matrix.
      final result = decompileScriptBody(image, fieldTypes: {0x1800300: 0x0212});
      expect(result.offered, isTrue, reason: result.refusal?.text);
      expect(
        result.text,
        'matrix<2, 3> value0 = [[1, 2, 3], [4, 5, 6]]\n'
        'm := @Panel.Matrix\n'
        'm = value0\n',
      );

      final want = shapeOf(image);
      // ignore: avoid_print
      print('matrix<2, 3> literal: ${want.length} B, sha256 ${want.sha256}');
      expect(want.length, 135);
      expect(
        want.sha256,
        'eefae064c08ad32a140e3590192e7ac1e9ccc84b8658d40a491aa7d6f03d9c43',
      );

      final again = compileScriptText(
        result.text!,
        fields: fields,
        properties: 0x8,
        optimize: false,
      );
      expect(again.errors, isEmpty);
      expect(shapeOf(again.compiled!.image), want);
    });

    test('without the field the run is a flat `vector<6>`, and it still recompiles', () {
      // The same body with no register metadata: the six words are known, the rows are not, so the
      // declaration states the width and nothing more - never a guessed pair of dimensions.
      final image = compiled(
        'matrix<2, 3> place = [[1, 2, 3], [4, 5, 6]]\n'
        'm := @Panel.Matrix\n'
        'm = place\n',
      );

      final result = decompileScriptBody(image);
      expect(result.offered, isTrue, reason: result.refusal?.text);
      expect(result.text, contains('vector<6> value0 = [1, 2, 3, 4, 5, 6]\n'));
      expect(result.text, isNot(contains('matrix<')));

      final again = compileScriptText(
        result.text!,
        fields: fields,
        properties: 0x8,
        optimize: false,
      );
      expect(again.errors, isEmpty);
      expect(shapeOf(again.compiled!.image), shapeOf(image));
    });

    test('a second literal is a statement, and both recompile', () {
      final image = compiled(
        'vector<3> v = [7, 8, 9]\n'
        'w := @Panel.Triple\n'
        'w = v\n'
        'vector<3> u = [1, 2, 3]\n'
        'w = u\n',
      );

      final result = decompileScriptBody(image, fieldTypes: {0x1800400: 0x0103});
      expect(result.offered, isTrue, reason: result.refusal?.text);
      expect(
        result.text,
        'vector<3> value0 = [7, 8, 9]\n'
        'vector<3> value3\n'
        'w := @Panel.Triple\n'
        'w = value0\n'
        'value3 = [1, 2, 3]\n'
        'w = value3\n',
      );

      final want = shapeOf(image);
      // ignore: avoid_print
      print('two vector literals: ${want.length} B, sha256 ${want.sha256}');
      expect(want.length, 151);
      expect(
        want.sha256,
        'c2ada1459d05c85cf39b9ea59631bc9eb0b88d1605fcccb8b7717f5f1309c0b8',
      );

      final again = compileScriptText(
        result.text!,
        fields: fields,
        properties: 0x8,
        optimize: false,
      );
      expect(again.errors, isEmpty);
      expect(shapeOf(again.compiled!.image), want);
    });

    test('a literal the data section does not end with is refused, not shifted', () {
      // The compile appends a literal's words where its statement stands, and pools a value outside
      // the immediate range when it is first pushed. Here a `PushConst` pools a word AFTER the
      // literal, so a text that restated the literal would put a second copy behind it and move
      // every data offset the body carries. The reader says so instead of writing that text.
      final image = compiled(
        'vector<3> v = [7, 8, 9]\n'
        'w := @Panel.Triple\n'
        'w = v\n'
        'number a = 100000\n'
        'w[0] = a\n',
      );

      final result = decompileScriptBody(image, fieldTypes: {0x1800400: 0x0103});

      expect(result.offered, isFalse);
      expect(result.text, isNull);
      expect(result.refusal!.name, ScriptDecompileRefusal.unsupported);
      expect(result.refusal!.instruction, 2);
      expect(
        result.refusal!.text,
        contains('not the last words of the 4-word data section'),
      );
      // ignore: avoid_print
      print('refused: ${result.refusal!.text}');
    });
  });

  test('`CopyFromConst` is a form the reader writes, not a pending entry', () {
    expect(scriptOpcodeStated('CopyFromConst'), isTrue);
    expect(scriptOpcodePending.containsKey('CopyFromConst'), isFalse);
  });
}
