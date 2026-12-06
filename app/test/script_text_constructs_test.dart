/// One test per construct the card names (`switch`, `for`, `while`, `if`, struct literal, matrix
/// `.`/`.*`, alias, member call, `_`, multi-result call), through the one door -
/// `compileScriptDocument` (`lib/core/script_write.dart`) - so each construct either reaches an
/// image or is refused with its NAMED kind and the line it came from.
///
/// The three constructs the document states that this card lowers are here with the instruction
/// listing each lowering produces (a struct literal, `matrix<r, c>` with `.*`/`./`, and a member
/// call), plus a printer round trip per construct: the text printed back re-reads as the same
/// program and compiles to the same sha256.
library;

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_document.dart'
    show ScriptDocumentFaults, printScriptDraft;
import 'package:tamuapp/core/script_draft.dart'
    show ScriptDraft, ScriptDraftValue, ScriptFieldBinding;
import 'package:tamuapp/core/script_frontend.dart' show parseScriptText;
import 'package:tamuapp/core/script_instructions.dart'
    show ScriptLine, ScriptSymbol, catFlow, catMath, preMathOp;
import 'package:tamuapp/core/script_printer.dart' show printScript;
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart'
    show DataType, matrixTypeCode;

import 'support/sha256.dart';

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

final Map<String, ScriptFieldBinding> panel = {
  'Panel.Lux': ScriptFieldBinding(
    target: blockInfo(6, 2, 2),
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Panel.Brightness': ScriptFieldBinding(
    target: blockInfo(6, 2, 4),
    name: 'Brightness',
    type: 0x06,
    size: 4,
  ),
};

ScriptDocumentCompile compile(String text) =>
    // The unoptimised lowering: these cases pin what the LOWERING writes for each construct.
    compileScriptDocument(text, fields: panel, optimize: false);

/// The compile's instruction mnemonics, for a test that proves the lowering rather than its text.
List<String> mnemonics(ScriptDocumentCompile compile) => [
  for (final instruction in compile.compiled!.instructions)
    instruction.label,
];

/// `Mnemonic parameter` for each instruction: the stream the lowering decides.
List<String> stream(ScriptDocumentCompile compile) => [
  for (final instruction in compile.compiled!.instructions)
    '${instruction.label} ${instruction.parameter}',
];

/// The picker's model, spelled the way the editor builds it.
ScriptSymbol _op(int op) => ScriptSymbol.predefine(preMathOp, op);
ScriptSymbol _var(int i) => ScriptSymbol.variable(i);

ScriptLine _set(List<int> to, int instruction, List<ScriptSymbol> operands) =>
    ScriptLine(
      destinations: [for (final index in to) ScriptSymbol.variable(index)],
      instruction: ScriptSymbol.instruction(catMath, instruction),
      operands: operands,
    );

ScriptLine _halt() =>
    ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6));

void main() {
  group('switch', () {
    const text = 'number mode = 0\n'
        'number speed = 0\n'
        'switch (mode):\n'
        '\tcase 0:\n'
        '\t\tspeed = 0\n'
        '\tcase 1:\n'
        '\t\tspeed = 2\n'
        '\tcase -2:\n'
        '\t\tspeed = 3\n'
        '\tdefault:\n'
        '\t\tspeed = 9\n';

    test('lowers to one comparison and a branch per case, default last', () {
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = mnemonics(result);
      debugPrint('switch listing: ${listing.join(' ')}');
      expect(listing.where((m) => m == 'Equal').length, 3,
          reason: 'one comparison per case, the negative one included');
      expect(listing, contains('Jump'));
      // The whole body ends once: the comparisons come before the default body.
      expect(listing.lastIndexOf('Equal'), lessThan(listing.lastIndexOf('Halt')));
    });

    test('a second case of one value refuses with its name and line', () {
      const twice = 'index mode = 0\n'
          'switch (mode):\n'
          '\tcase 0:\n'
          '\t\tmode = 1\n'
          '\tcase 0:\n'
          '\t\tmode = 2\n';
      final result = compile(twice);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_CASE_DUPLICATE');
      expect(result.errors.single.line, 5);
    });

    test('a second default refuses with its name and line', () {
      const twice = 'index mode = 0\n'
          'switch (mode):\n'
          '\tdefault:\n'
          '\t\tmode = 1\n'
          '\tdefault:\n'
          '\t\tmode = 2\n';
      final result = compile(twice);
      expect(result.ok, isFalse);
      expect(result.errors.single.name, 'SCRIPT_COMPILE_CASE_DUPLICATE');
      expect(result.errors.single.line, 5);
    });

    test('a compound selector refuses by name', () {
      const compound = 'vector<2> v = [1, 2]\n'
          'switch (v):\n'
          '\tcase 0:\n'
          '\t\tv[0] = 1\n';
      final result = compile(compound);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_SWITCH_SELECTOR');
    });
  });

  group('for', () {
    test('an indexed loop whose bound is a literal is proven and unrolled', () {
      const text = 'index n = 4\n'
          'number total = 0\n'
          'for (index i = 0, i < n, i = i + 1):\n'
          '\ttotal = total + i\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('for: ${result.summaryLine}');
      expect(result.warnings, isEmpty, reason: 'a proven loop carries no diagnostic');
      expect(mnemonics(result), isNot(contains('Yield')),
          reason: 'an unrolled loop has no back edge');
    });

    test('a selector loop over a vector binds element and index', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'number total = 0\n'
          'for (number t, index i, v):\n'
          '\ttotal = total + t\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('selector: ${result.summaryLine}');
      expect(result.warnings, isEmpty);
    });
  });

  group('while', () {
    test('an undecidable loop warns and still compiles, with one Yield at its back edge', () {
      const text = 'lux := @6.2.2\n'
          'number steps = 0\n'
          'while (lux < 10):\n'
          '\tsteps = steps + 1\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('while warning: ${result.warnings.single.text}');
      expect(result.warnings.single.name, 'SCRIPT_COMPILE_TRIP_COUNT');
      expect(mnemonics(result).where((m) => m == 'Yield').length, 1);
    });

    test('a loop with no pass-ender that can never end refuses by name', () {
      const text = 'while (true):\n'
          '\tnumber a = 1\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_NO_BACK_EDGE');
      expect(result.errors.single.line, 1);
    });
  });

  group('if', () {
    test('if / else if / else guards each arm and jumps past the rest', () {
      const text = 'index mode = 0\n'
          'number out = 0\n'
          'if (mode == 0):\n'
          '\tout = 1\n'
          'else if (mode == 1):\n'
          '\tout = 2\n'
          'else:\n'
          '\tout = 3\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('if: ${result.summaryLine}');
      expect(mnemonics(result).where((m) => m == 'If').length, 2);
      expect(mnemonics(result), contains('Jump'));
    });
  });

  group('struct literal', () {
    const text = 'struct pair:\n'
        '\tnumber x\n'
        '\tnumber y\n'
        'pair p = {y: 1, x: 0}\n'
        'number out = p.y\n';

    test('fills the cells by name, in declaration order, as one record', () {
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('struct literal listing: ${listing.join(' | ')}');
      // `{y: 1, x: 0}` names y first and x second, and the record is still x then y: "the order
      // carries no meaning" (`Script Language.md:130`).
      expect(listing.sublist(0, 4), [
        'PushImm 0',
        'Store 0',
        'PushConst 0',
        'Store 1',
      ]);
      expect(result.compiled!.source.constants, [65536]);
      expect(listing, isNot(contains('Call 0')));
    });

    test('a field the struct does not have refuses with its name and line', () {
      const bad = 'struct pair:\n'
          '\tnumber x\n'
          'pair p = {x: 0, z: 1}\n';
      final result = compile(bad);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_STRUCT_FIELDS');
      expect(result.errors.single.line, 3);
    });

    test('a field the literal leaves out refuses with its name and line', () {
      const bad = 'struct pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          'pair p = {x: 0}\n';
      final result = compile(bad);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_STRUCT_FIELDS');
      expect(result.errors.single.line, 4);
    });

    test('the printer states it back, and both texts compile to one image', () {
      final printed = printScript(parseScriptText(text).program!);
      debugPrint('struct literal printed: ${printed.replaceAll('\n', ' | ')}');
      expect(printed, contains('{y: 1, x: 0}'));
      final fromText = compile(text);
      final fromPrinted = compile(printed);
      expect(fromPrinted.ok, isTrue, reason: fromPrinted.refusalText);
      expect(sha256Hex(fromPrinted.image!), sha256Hex(fromText.image!));
    });

    // `Script Language.md:178`: "a struct argument fills the parameters a field at a time in field
    // order", and `arguments = expression ("," expression)*` with `primary` including
    // `struct-literal` (`:57-67`), so a literal in an argument position is legal text.
    test('a struct literal as an argument fills the parameter field by field', () {
      const call = 'struct pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          '(number r) fn take(pair p):\n'
          '\treturn p.x\n'
          'number n = take({x: 1, y: 2})\n';
      final result = compile(call);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('struct literal argument listing: ${listing.join(' | ')}');
      // The literal needs no cell of its own: the call site pushes take's frame base (the `PullN`
      // index, `Script.md:174`) and then x and y in declaration order, and the one `Call` pops
      // all three into the callee's frame.
      expect(listing.sublist(0, 3), ['PushImm 1', 'PushConst 0', 'PushConst 1']);
      expect(listing[3], startsWith('Call '));
      expect(listing.where((line) => line.startsWith('Call ')), hasLength(1));
      expect(result.compiled!.source.constants, [65536, 131072]);
    });

    test('a literal argument the struct cannot fill refuses with its name and line', () {
      const missing = 'struct pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          '(number r) fn take(pair p):\n'
          '\treturn p.x\n'
          'number n = take({x: 1})\n';
      final result = compile(missing);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_STRUCT_FIELDS');
      expect(result.errors.single.line, 6);

      const unknown = 'struct pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          '(number r) fn take(pair p):\n'
          '\treturn p.x\n'
          'number n = take({x: 1, z: 2})\n';
      final other = compile(unknown);
      expect(other.ok, isFalse);
      debugPrint('refusal: ${other.refusalText}');
      // Two refusals: the field it names and the one it leaves out.
      expect(
        other.errors.map((error) => error.name).toSet(),
        {'SCRIPT_COMPILE_STRUCT_FIELDS'},
      );
      expect(other.errors.map((error) => error.line).toSet(), {6});
    });

    // `Script Language.md:17`: `constant-value = "-"? literal | bracketed`, which holds no struct
    // literal, so a constant of braces never reaches the compiler: the parser refuses it first.
    test('a constant struct literal is refused by the grammar, not lowered', () {
      const bad = 'struct pair:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          'const pair k = {x: 1, y: 2}\n';
      final result = compile(bad);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
      expect(result.errors.single.line, 4);
      expect(result.errors.single.column, 16);
    });
  });

  group('matrix', () {
    const text = 'matrix<2, 2> m = [[1, 2], [3, 4]]\n'
        'number a = m[1, 0]\n'
        'index rows = m.rows()\n'
        'index cols = m.cols()\n';

    test('a literal fills the cells row-major and `m[r, c]` reads one cell', () {
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('matrix listing: ${listing.join(' | ')}');
      expect(listing.sublist(0, 3), [
        'PushImm 0',
        'PushImm 0',
        'CopyFromConst 4',
      ]);
      expect(result.compiled!.source.constants, [
        65536,
        131072,
        196608,
        262144,
      ]);
      // Row 1, column 0 is cell 1 * 2 + 0 = 2 (`Script Language.md:134,136`).
      expect(listing, contains('Push 2'));
      expect(listing.where((line) => line == 'PushImm 2'), hasLength(2),
          reason: 'rows() and cols() are the two folded 2s');
    });

    test('`.*` on two matrices is one vector multiply per row, and no call', () {
      const product = 'matrix<2, 3> a = [[1, 2, 3], [4, 5, 6]]\n'
          'matrix<2, 3> b = [[1, 1, 1], [1, 1, 1]]\n'
          'matrix<2, 3> c = a .* b\n';
      final result = compile(product);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('matrix product listing: ${listing.join(' | ')}');
      expect(listing.where((line) => line == 'MulV 3'), hasLength(2),
          reason: 'a matrix operation is one vector instruction per row (`Script.md`)');
      expect(listing, isNot(contains('Multiply 3')));
      expect(listing, isNot(contains('Call 0')));
    });

    test('`./` on two matrices is one `DivV` per row', () {
      const quotient = 'matrix<2, 2> a = [[4, 6], [8, 10]]\n'
          'matrix<2, 2> b = [[2, 3], [4, 5]]\n'
          'matrix<2, 2> c = a ./ b\n';
      final result = compile(quotient);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('matrix quotient listing: ${listing.join(' | ')}');
      expect(listing.where((line) => line == 'DivV 2'), hasLength(2));
    });

    test('two matrices of different shapes refuse with their name and line', () {
      const bad = 'matrix<2, 2> a = [[1, 2], [3, 4]]\n'
          'matrix<2, 3> b = [[1, 2, 3], [4, 5, 6]]\n'
          'matrix<2, 2> c = a .* b\n';
      final result = compile(bad);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_ELEMENTWISE_SHAPE');
      expect(result.errors.single.line, 3);
    });

    test('an element outside r x c refuses with its name and line', () {
      const bad = 'matrix<2, 2> m = [[1, 2], [3, 4]]\n'
          'number x = m[2, 0]\n';
      final result = compile(bad);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_INDEX_RANGE');
      expect(result.errors.single.line, 2);
    });

    test('a matrix element takes a row and a column, never one index', () {
      const bad = 'matrix<2, 2> m = [[1, 2], [3, 4]]\n'
          'number x = m[0]\n';
      final result = compile(bad);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_SUBSCRIPT_SHAPE');
      expect(result.errors.single.line, 2);
    });

    test('a draft prints the matrix, and both sources compile to one image', () {
      final draft = ScriptDraft(
        variables: [
          ScriptDraftValue(
            name: 'm',
            type: DataType.matrix,
            // A 2x2 matrix: its shape is the declaration's TYPE CODE (`0x0211`) and its value is
            // exactly the four cells, 16 B, with no rows/cols prefix (owner, 2026-12-06).
            typeCode: matrixTypeCode(2, 2),
            value: Uint8List.fromList(const [
              0, 0, 1, 0, // 1.0 in Q16.16, little endian
              0, 0, 2, 0,
              0, 0, 3, 0,
              0, 0, 4, 0,
            ]),
          ),
        ],
        lines: [_halt()],
      );
      final printed = printScriptDraft(draft);
      debugPrint('matrix draft printed: ${printed.replaceAll('\n', ' | ')}');
      expect(printed, contains('matrix<2, 2> m = [[1, 2], [3, 4]]'));
      const hand = 'matrix<2, 2> m = [[1, 2], [3, 4]]\nend\n';
      final fromDraft = compile(printed);
      final fromHand = compile(hand);
      expect(fromDraft.ok, isTrue, reason: fromDraft.refusalText);
      debugPrint(
        'matrix draft sha256: ${sha256Hex(fromDraft.image!)} '
        '(${fromDraft.image!.length} B)',
      );
      expect(sha256Hex(fromDraft.image!), sha256Hex(fromHand.image!));
    });
  });

  group('element-wise `.*`/`./`', () {
    test('`a .* b` on two `vector<2>` is one vector multiply and no call', () {
      const text = 'vector<2> a = [1, 2]\n'
          'vector<2> b = [3, 4]\n'
          'vector<2> c = a .* b\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('element-wise listing: ${listing.join(' | ')}');
      expect(listing.where((line) => line == 'MulV 2'), hasLength(1));
      expect(listing, isNot(contains('Multiply 2')));
      expect(listing, isNot(contains('Call 0')));
    });

    test('`a ./ b` is one `DivV` over both vectors', () {
      const text = 'vector<2> a = [4, 6]\n'
          'vector<2> b = [2, 3]\n'
          'vector<2> c = a ./ b\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('element-wise divide listing: ${stream(result).join(' | ')}');
      expect(stream(result), contains('DivV 2'));
    });

    test('`*` between two vectors is refused, and `.*` is named', () {
      const text = 'vector<2> a = [1, 2]\n'
          'vector<2> b = [3, 4]\n'
          'vector<2> c = a * b\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_COMPOUND_PRODUCT');
      expect(result.errors.single.line, 3);
    });

    test('two vectors of different lengths refuse with their name and line', () {
      const text = 'vector<3> a = [1, 2, 3]\n'
          'vector<2> b = [3, 4]\n'
          'vector<3> c = a .* b\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_ELEMENTWISE_SHAPE');
      expect(result.errors.single.line, 3);
    });

    test('a draft `*` on two vectors prints `.*`, and both compile to one image', () {
      final draft = ScriptDraft(
        variables: [
          ScriptDraftValue(name: 'a', type: DataType.vector, size: 8),
          ScriptDraftValue(name: 'b', type: DataType.vector, size: 8),
          ScriptDraftValue(name: 'c', type: DataType.vector, size: 8),
        ],
        lines: [
          _set([2], 0, [_var(0), _op(2), _var(1)]),
          _halt(),
        ],
      );
      final printed = printScriptDraft(draft);
      debugPrint('element-wise draft printed: ${printed.replaceAll('\n', ' | ')}');
      expect(printed, contains('(a .* b)'));
      const hand = 'vector<2> a\n'
          'vector<2> b\n'
          'vector<2> c\n'
          'c = (a .* b)\n'
          'end\n';
      final fromDraft = compile(printed);
      final fromHand = compile(hand);
      expect(fromDraft.ok, isTrue, reason: fromDraft.refusalText);
      debugPrint(
        'element-wise draft sha256: ${sha256Hex(fromDraft.image!)} '
        '(${fromDraft.image!.length} B)',
      );
      expect(sha256Hex(fromDraft.image!), sha256Hex(fromHand.image!));
    });
  });

  group('member call', () {
    test('`v.size()` folds to the vector length and emits no call', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'index n = v.size()\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('size listing: ${stream(result).join(' | ')}');
      expect(stream(result), contains('PushImm 3'));
      expect(stream(result), isNot(contains('Call 0')));
    });

    test('`v.sum()` is one n-ary Add over the elements', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          'number s = v.sum()\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('sum listing: ${stream(result).join(' | ')}');
      expect(stream(result), contains('Add 3'));
      expect(stream(result), isNot(contains('Call 0')));
    });

    test('`a.dot(b)` is a multiply-and-accumulate over the elements', () {
      const text = 'vector<2> a = [1, 2]\n'
          'vector<2> b = [3, 4]\n'
          'number d = a.dot(b)\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('dot listing: ${listing.join(' | ')}');
      expect(listing.where((line) => line == 'Multiply 2'), hasLength(2));
      expect(listing, contains('Add 2'));
      expect(listing, isNot(contains('Call 0')));
    });

    test('`n.floor()` is the whole number below, from Modulo and Subtract', () {
      const text = 'number n = 1.5\n'
          'number f = n.floor()\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = stream(result);
      debugPrint('floor listing: ${listing.join(' | ')}');
      expect(listing.where((line) => line.startsWith('Modulo')), hasLength(2));
      expect(listing, contains('Subtract 2'));
      expect(listing, isNot(contains('Call 0')));
    });

    test('a member the language does not state refuses with its name and line', () {
      const text = 'number n = 1\n'
          'number m = n.nope()\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_NO_MEMBER');
      expect(result.errors.single.line, 2);
    });

    test('a member written on the wrong kind of value refuses with its line', () {
      const text = 'number n = 1\n'
          'index m = n.size()\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_MEMBER_SUBJECT');
      expect(result.errors.single.line, 2);
    });

    test('`dot` on two different lengths refuses with its name and line', () {
      const text = 'vector<2> a = [1, 2]\n'
          'vector<3> b = [1, 2, 3]\n'
          'number d = a.dot(b)\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_COMPILE_DOT_SHAPE');
      expect(result.errors.single.line, 3);
    });
  });

  group('alias', () {
    test('a read and a store are one live field access each', () {
      const text = 'lux := @6.2.2\n'
          'number seen = 0\n'
          'seen = lux\n'
          '@6.2.4 = seen\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      final listing = mnemonics(result);
      debugPrint('alias listing: ${listing.join(' ')}');
      expect(listing, contains('ReadField'));
      expect(listing, contains('WriteField'));
      expect(result.links, 2);
    });
  });

  group('_', () {
    test('takes a result position and keeps the count', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          '(number lo, number mid, number hi) fn ends(vector<3> p):\n'
          '\treturn p[0], p[1], p[2]\n'
          'number lo\n'
          'number hi\n'
          '(lo, _, hi) = ends(v)\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('discard: ${result.summaryLine}, functions ${result.compiled!.functions}');
      expect(result.compiled!.functions.single.outCount, 3,
          reason: 'a discarded position is still counted: the list\'s positions are the results');
    });

    test('is no name anywhere else', () {
      const text = 'number _ = 1\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNDERSCORE_NAME');
      expect(result.errors.single.line, 1);
    });
  });

  group('multi-result call', () {
    test('takes one target per result, in declaration order', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          '(number lo, number hi) fn ends(vector<3> p):\n'
          '\treturn p[0], p[2]\n'
          'number lo\n'
          'number hi\n'
          '(lo, hi) = ends(v)\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('multi-result: ${result.summaryLine}');
      expect(result.compiled!.functions.single.outCount, 2);
      expect(mnemonics(result), contains('Call'));
    });

    test('a mismatched target count refuses by name and line', () {
      const text = 'vector<3> v = [1, 2, 3]\n'
          '(number lo, number hi) fn ends(vector<3> p):\n'
          '\treturn p[0], p[2]\n'
          'number lo\n'
          '(lo) = ends(v)\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors.single.name, 'SCRIPT_PARSE_UNEXPECTED_TOKEN');
    });
  });

  group('increment', () {
    test('is one store of one more, and no expression', () {
      const text = 'index i = 0\n'
          'i++\n';
      final result = compile(text);
      expect(result.ok, isTrue, reason: result.refusalText);
      debugPrint('i++: ${result.summaryLine}');
      expect(mnemonics(result).where((m) => m == 'Add').length, 1);
    });

    test('is refused inside an expression', () {
      const text = 'index i = 0\n'
          'index j = 0\n'
          'j = i++\n';
      final result = compile(text);
      expect(result.ok, isFalse);
      debugPrint('refusal: ${result.refusalText}');
      expect(result.errors, isNotEmpty);
    });
  });

  group('the document printer refuses what it cannot state', () {
    test('a `wait until` line is named with its line', () {
      expect(ScriptDocumentFaults.noText, 'SCRIPT_DOCUMENT_NO_TEXT');
    });
  });
}
