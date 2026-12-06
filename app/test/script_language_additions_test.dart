/// The language additions the akyirr rewrite needs, on the owner's rulings (card `t_7724fe14`):
/// `%`, colours by literal and by construction, a transform as a matrix product, a declared input
/// whose default travels in the image's input-default block, and a global call that stays refused
/// in favour of a local function.
///
/// The numbers in the prints are the handoff's evidence: each `print('--- ...')` line is quoted
/// there. The images this file writes under `.dart_tool/hermes/additions/` are the ones the
/// firmware's own interpreter runs (`opt/vmrun`), which is where the emitted words are turned into
/// values.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart'
    show scriptFieldsFromSites, scriptInputField, scriptRowSites;
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_input_defaults.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_printer.dart';
import 'package:tamuapp/core/types.dart';

/// The slot the declared input belongs to: a script's own rows are `Script_<slot>.Input[k]`.
const int scriptSlot = 2;

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

/// The device the compile is given: a panel colour, three 2x3 matrices and the rows `Script 2`
/// exposes (input 0 a `number`, input 1 an `index`, output 0 a 2x3 matrix).
Map<String, ScriptFieldBinding> deviceFields() => scriptFieldsFromSites([
  (
    blockType: 0x06,
    instance: 0,
    blockName: 'Panel',
    field: 2,
    key: 0,
    fieldName: 'Tint',
    meta: ValueInfo(type: DataType.colour.value, size: 4),
  ),
  for (final name in ['First', 'Second', 'Product'])
    (
      blockType: 0x06,
      instance: 0,
      blockName: 'Panel',
      field: name == 'First' ? 3 : (name == 'Second' ? 4 : 5),
      key: 0,
      fieldName: name,
      meta: ValueInfo(type: DataType.matrix.value, size: 28),
    ),
  ...scriptRowSites(scriptSlot, [
    (
      field: scriptInputField,
      key: 0,
      fieldName: 'Input',
      type: DataType.number.value,
      size: 4,
      readOnly: false,
    ),
    (
      field: scriptInputField,
      key: 1,
      fieldName: 'Input',
      type: DataType.integer.value,
      size: 4,
      readOnly: false,
    ),
    (
      field: 2,
      key: 0,
      fieldName: 'Output',
      type: DataType.matrix.value,
      size: 28,
      readOnly: true,
    ),
  ]),
]);

/// A text compile with the optimiser OFF, so a listing is the lowering itself.
ScriptTextCompile compilePlain(String text) =>
    compileScriptText(text, fields: deviceFields(), optimize: false);

/// One instruction per line: `index mnemonic parameter`.
String listing(List<int> image) {
  final d = ScriptDisassembler.disassemble(image);
  return [
    for (final i in d.instructions)
      '${i.index.toString().padLeft(3)} ${i.mnemonic.padRight(12)} ${i.parameterText}',
  ].join('\n');
}

/// The body's data words, in order, as 32-bit hex: a colour constant is one of them.
String dataWords(ScriptCompiled body) => [
  for (final w in body.source.constants)
    '0x${(w & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0')}',
].join(' ');

/// The compile's refusal text, or `ok`.
String outcome(ScriptTextCompile compiled) => compiled.ok
    ? 'ok, ${compiled.compiled!.image.length} B'
    : compiled.diagnostics.map((d) => d.text).join('\n');

/// Writes [image] where the host interpreter run picks it up.
Uri emit(String name, List<int> image) {
  final dir = Directory('.dart_tool/hermes/additions')..createSync(recursive: true);
  final file = File('${dir.path}/$name.bin')..writeAsBytesSync(image);
  return file.absolute.uri;
}

/// The old form of one akyirr line: `Transform -> mat tilt txR tyP 2#1 2#1`, with the angle
/// fixed and skew 0, written as the line model the device ran before the language existed.
///
/// This is the "what the old `Transform` produced" side of the comparison: the same firmware
/// instruction, executed by the same interpreter the host harness links
/// (`firmware/src/Core/Services/ScriptInterp.h`, `ScrOpTransform`).
List<int> transformImage({required double angle, required double tx, required double ty}) {
  ScriptSymbol number(double value) =>
      ScriptSymbol.predefine(preNumber, (value * 256).round());
  ScriptLine rotate(double rot, double x, double y) => ScriptLine(
    destinations: [ScriptSymbol.variable(0)],
    instruction: ScriptSymbol.instruction(catMath, mathTransformOp),
    operands: [
      number(rot),
      number(x),
      number(y),
      number(1),
      number(1),
      number(0),
    ],
  );
  final draft = ScriptDraft(
    variables: [
      ScriptDraftValue(name: 'mat', type: DataType.matrix, size: 28),
    ],
    lines: [rotate(angle, tx, ty)],
  );
  return compileScript(draft, optimize: false).image;
}

void main() {
  group('% is the remainder of two cells', () {
    test('a number line compiles to one Modulo', () {
      final compiled = compilePlain('number a = 7.5\nnumber r = a % 2\n');
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      final text = listing(body.image);
      // ignore: avoid_print
      print('--- % on two numbers, ${body.image.length} B\n$text');
      expect(text, contains('Modulo'));
      // `Modulo` is the two-operand remainder and carries no parameter word (`Script.md:113`).
      expect(
        body.instructions.where((i) => i.label == 'Modulo').single.parameter,
        0,
      );
    });

    test('the akyirr line (style + 1) % 4 compiles and stays an index', () {
      // Slot 5, line 9 of the old listing: `(style + 1) % 4`, which the old document layer
      // refused with SCRIPT_DOCUMENT_NO_OPERATOR.
      const line = 'style = (style + 1) % 4';
      final compiled = compilePlain('index style = 3\n$line\n');
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      final text = listing(body.image);
      // ignore: avoid_print
      print('--- "$line", ${body.image.length} B\n$text');
      expect(text, contains('Modulo'));
      // Two `index` operands keep their representation: no conversion words at all.
      expect(text, isNot(contains('IntToNumber')));
      expect(text, isNot(contains('NumberToInt')));
      expect(printedText('index style = 3\n$line\n'), contains(line));
    });

    test('a chain is two remainders, not one three-operand fold', () {
      final compiled = compilePlain('index a = 9\nindex r = a % 4 % 3\n');
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final text = listing(compiled.compiled!.image);
      // ignore: avoid_print
      print('--- a % 4 % 3\n$text');
      expect(
        compiled.compiled!.instructions.where((i) => i.label == 'Modulo').length,
        2,
      );
    });
  });

  group('a colour', () {
    test('a hex literal is AARRGGBB, and the cell keeps R in its lowest byte', () {
      final compiled = compilePlain('@Panel.Tint = 0xFF408C1A\n');
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      final words = dataWords(body);
      // ignore: avoid_print
      print(
        '--- @Panel.Tint = 0xFF408C1A: data words $words\n${listing(body.image)}',
      );
      expect(
        body.source.constants.single & 0xFFFFFFFF,
        0xFF1A8C40,
        reason: 'A 0xFF, R 0x40, G 0x8C, B 0x1A',
      );
      final word = body.source.constants.single;
      expect(word & 0xFF, 0x40, reason: 'R is the lowest byte');
      expect((word >> 8) & 0xFF, 0x8C, reason: 'then G');
      expect((word >> 16) & 0xFF, 0x1A, reason: 'then B');
      expect((word >> 24) & 0xFF, 0xFF, reason: 'then A');
    });

    test('colour(r, g, b, a) with four written channels is the same image', () {
      final literal = compilePlain('@Panel.Tint = 0xFF408C1A\n').compiled!;
      final built = compilePlain('@Panel.Tint = colour(64, 140, 26, 255)\n').compiled!;
      // ignore: avoid_print
      print(
        '--- colour(64, 140, 26, 255), ${built.image.length} B\n'
        '${listing(built.image)}',
      );
      expect(built.image, literal.image, reason: 'one word, one body');
    });

    test('a computed channel compiles to four BytePut words', () {
      final compiled = compilePlain(
        'index g = 140\n@Panel.Tint = colour(64, g, 26, 255)\n',
      );
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      final text = listing(body.image);
      // ignore: avoid_print
      print('--- colour(64, g, 26, 255) with g computed, ${body.image.length} B\n$text');
      expect(
        body.instructions.where((i) => i.label == 'BytePut').length,
        4,
        reason: 'one BytePut per channel, over a zero cell',
      );
      // The literal spelling and the constructed one are the same value, so the run of both on
      // the host interpreter is the comparison the card asks for.
      emit('colour-hex', compilePlain('@Panel.Tint = 0xFF408C1A\n').compiled!.image);
      emit('colour-built', body.image);
    });

    test('a decimal in a colour site is the cell word, not an AARRGGBB colour', () {
      // The spelling a body written before the colour literal carries: one packed cell. The two
      // forms are told apart by their own form, so neither is guessed at.
      final compiled = compilePlain('@Panel.Tint = 255\n');
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final text = listing(compiled.compiled!.image);
      // ignore: avoid_print
      print('--- @Panel.Tint = 255\n$text');
      // 255 is `PushImm 255` - the packed word itself, with no byte reorder.
      expect(compiled.compiled!.instructions.first.label, 'PushImm');
      expect(compiled.compiled!.instructions.first.parameter, 255);
    });
  });

  group('a transform is a matrix', () {
    test('a literal rotation multiplied by a translation', () {
      final compiled = compilePlain(
        'matrix<2, 3> rot = [[0.7071, 0.7071, 0], [-0.7071, 0.7071, 0]]\n'
        'matrix<2, 3> move = [[1, 0, 3], [0, 1, 4]]\n'
        'matrix<2, 3> mat = rot * move\n',
      );
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      // ignore: avoid_print
      print('--- rot * move, ${body.image.length} B\n${listing(body.image)}');
      expect(
        body.instructions.where((i) => i.label == 'Multiply').length,
        12,
        reason: '2 rows x 3 columns x 2 linear terms',
      );
      expect(
        body.instructions.where((i) => i.label == 'Add').length,
        6,
        reason: 'one fold per output cell, the translation column with three terms',
      );
      emit('matrix-text', body.image);
      // The same transform in the OLD form, for the interpreter run that compares the two.
      emit(
        'transform-old',
        transformImage(angle: 0.5, tx: 3, ty: 4),
      );
      // And the product of the angle's OWN matrix by the translation: the cells are the ones
      // `Transform` computed at run time for 0.5 rad (a 57551, b 31412 - read from the host
      // interpreter's stack dump), so a product that reproduces them is the same transform by
      // another spelling.
      final same = compilePlain(
        'matrix<2, 3> rot = [[0.8781585693359375, 0.47930908203125, 0], '
        '[-0.47930908203125, 0.8781585693359375, 0]]\n'
        'matrix<2, 3> move = [[1, 0, 3], [0, 1, 4]]\n'
        'matrix<2, 3> mat = rot * move\n',
      );
      expect(same.ok, isTrue, reason: outcome(same));
      emit('matrix-transform-equal', same.compiled!.image);
    });

    test('a 28-byte matrix FIELD is seven cells, so it is no matrix<2, 3> yet', () {
      // The device's matrix value carries its shape in its first four bytes
      // (`transform_23.dart`: `[u16 rows, u16 cols, a, b, tx, c, d, ty]`), so a 2x3 field is SEVEN
      // cells while the language's `matrix<2, 3>` is six. The alias view therefore sees
      // `vector<7>` and the product is refused - the finding this card reports, not a rewrite of
      // the language.
      final text = refusalOf(
        'First := @Panel.First\n'
        'Second := @Panel.Second\n'
        'Product := @Panel.Product\n'
        'Product = First * Second\n',
      );
      // ignore: avoid_print
      print('--- a matrix field is vector<7>: $text');
      expect(text, contains('SCRIPT_COMPILE_MALFORMED'));
      expect(text, contains('First'));
      expect(text, contains('Second'));
    });

    test('the product is refused where the shape is not affine', () {
      final text = refusalOf(
        'matrix<2, 2> a = [[1, 0], [0, 1]]\n'
        'matrix<2, 2> b = [[1, 0], [0, 1]]\n'
        'matrix<2, 2> c = a * b\n',
      );
      // ignore: avoid_print
      print('--- matrix<2, 2> * matrix<2, 2>: $text');
      expect(text, contains('SCRIPT_COMPILE_COMPOUND_PRODUCT'));
    });
  });

  group('a declared input is a register field', () {
    test('its default travels in the image, and a host seeds the row from it', () {
      final compiled = compilePlain('Target := @Script_2.Input[0] = 21.5\n');
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      // The declaration names the row by name; the compile resolves it to that row's own
      // `BlockInfo`, which is the address the app's Register uses.
      final row = deviceFields().values.firstWhere(
        (binding) =>
            ((binding.target >> 8) & 0xFF) == scriptInputField &&
            (binding.target & 0xFF) == 0,
      );
      final field = row.target;
      final defaults = scriptDeclaredInputs(body.image);
      // ignore: avoid_print
      print(
        '--- declared input: field 0x${field.toRadixString(16)}, '
        'default ${defaults.report}',
      );
      expect(defaults.ok, isTrue, reason: defaults.problem);
      expect(defaults.inputs.single.field, field);
      expect(defaults.inputs.single.words.single, (21.5 * 65536).round());
      // The row the declaration names: the script's Input field, key 0.
      expect((field >> 8) & 0xFF, scriptInputField);
      expect(field & 0xFF, 0);
      // A host read: the seed writes the declared default into the row, and the row reads back
      // the same bytes the declaration stated.
      final register = <int, List<int>>{};
      final written = seedDeclaredInputs(defaults, (input) {
        register[input.field] = input.words;
        return true;
      });
      // ignore: avoid_print
      print(
        '--- seeded ${written.length} row(s): '
        '${register.map((k, v) => MapEntry('0x${k.toRadixString(16)}', v))}',
      );
      expect(written.single, field);
      expect(register[field]!.single, (21.5 * 65536).round());
    });

    test('a declaration whose register row does not exist is refused by kind', () {
      final text = refusalOf('Target := @Script_2.Input[2] = 21.5\n');
      // ignore: avoid_print
      print('--- no such row: $text');
      expect(text, contains('SCRIPT_COMPILE_NO_KEY'));
      expect(text, contains('Script_2.Input'));
    });

    test('the printer writes the default, and the default is a literal', () {
      const text = 'Target := @Script_2.Input[0] = 21.5\n';
      expect(printedText(text), contains('= 21.5'));
      final computed = refusalOf('Target := @Script_2.Input[0] = 21.5 + 1\n');
      // ignore: avoid_print
      print('--- computed default: $computed');
      expect(computed, contains('a constant value is a literal'));
    });
  });

  group('a global function is replaced by a local one', () {
    test('a call to a name no script declares is refused by kind', () {
      final compiled = compilePlain('ForceBlink()\n');
      expect(compiled.ok, isFalse);
      final text = compiled.diagnostics.map((d) => d.text).join('\n');
      // ignore: avoid_print
      print('--- global call: $text');
      expect(text, contains('SCRIPT_COMPILE_NO_FUNCTION'));
      expect(text, contains('ForceBlink'));
    });

    test('the same body as a local function compiles and calls', () {
      final compiled = compilePlain(
        '() fn ForceBlink():\n'
        '\t@Panel.Tint = 0xFF408C1A\n'
        'ForceBlink()\n',
      );
      expect(compiled.ok, isTrue, reason: outcome(compiled));
      final body = compiled.compiled!;
      // ignore: avoid_print
      print('--- local ForceBlink, ${body.image.length} B\n${listing(body.image)}');
      expect(body.instructions.where((i) => i.label == 'Call').length, 1);
      expect(body.functions.single.name, 'ForceBlink');
    });
  });
}

/// What a compile refuses [text] with, as one line: the compile throws
/// `ScriptCompileRefused` for a fault it finds while laying the body out, so the message is the
/// evidence a reviewer reads.
String refusalOf(String text) {
  try {
    final compiled = compilePlain(text);
    if (compiled.ok) return 'compiled: ${compiled.compiled!.image.length} B';
    return compiled.diagnostics.map((d) => d.text).join('\n');
  } on ScriptCompileRefused catch (refused) {
    return refused.text;
  }
}

/// The printer's text for [text] (`printScript`), for the round-trip a reviewer can re-run.
String printedText(String text) {
  final tree = parseScriptText(text);
  expect(tree.program, isNotNull, reason: tree.report);
  return printScript(tree.program!);
}
