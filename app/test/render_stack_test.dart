import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/render_stack.dart';

import 'support/render_fixtures.dart';

/// The buffer the page opens in its own tests, byte for byte: a transform, a rectangle, a fill, a
/// `Points` mask and a second fill.
void main() {
  test('the page decodes a stack into handles, opcode names and operands with '
      'meaning', () {
    final stack = RenderStack.decode(renderPageStack());
    expect(stack.ok, isTrue, reason: stack.fault?.sentence);
    expect(
      [for (final i in stack.table) i.handle],
      [16, 32, 48, 64, 80, 96],
      reason: 'the table is sorted by handle, which is execution order',
    );
    expect(
      [for (final i in stack.table) i.op.name],
      ['ResetMask', 'Transform', 'Rect', 'Fill', 'Points', 'Fill'],
    );
    // The walk is `4 + 4 * operandWords`, so each offset is the previous one's end.
    expect([for (final i in stack.table) i.offset], [0, 4, 32, 52, 60, 72]);

    final transform = stack.byHandle(32)!;
    expect(transform.operands.map((o) => o.label), [
      'm00',
      'm01',
      'tx',
      'm10',
      'm11',
      'ty',
    ]);
    expect(transform.operands[2].text, '2');
    expect(transform.operands[5].text, '2');

    final rect = stack.byHandle(48)!;
    expect(rect.op.name, 'Rect');
    expect(rect.operands.map((o) => '${o.label}=${o.text}'), [
      'mode=Replace',
      'edge=0',
      'width=4',
      'height=4',
    ]);
  });

  test('every opcode names its operands as the Render.md operand column does', () {
    List<String> labelsOf(RenderOp op, List<int> words) {
      final stack = RenderStack.decode([...renderInstruction(op, 16, words)]);
      expect(stack.ok, isTrue, reason: '${op.name}: ${stack.fault?.sentence}');
      return stack.byHandle(16)!.operands.map((o) => o.label).toList();
    }

    expect(labelsOf(RenderOp.nop, const []), isEmpty);
    expect(labelsOf(RenderOp.resetTransform, const []), isEmpty);
    expect(labelsOf(RenderOp.resetMask, const []), isEmpty);
    expect(labelsOf(RenderOp.transform, transformWords()), [
      'm00',
      'm01',
      'tx',
      'm10',
      'm11',
      'ty',
    ]);
    expect(
      labelsOf(RenderOp.rect, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(4),
        fixedWord(4),
      ]),
      ['mode', 'edge', 'width', 'height'],
    );
    expect(
      labelsOf(RenderOp.ellipse, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(2),
        fixedWord(3),
      ]),
      ['mode', 'edge', 'radius x', 'radius y'],
    );
    expect(
      labelsOf(RenderOp.poly, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(1),
        fixedWord(1),
        fixedWord(2),
        fixedWord(2),
        fixedWord(3),
        fixedWord(3),
      ]),
      ['mode', 'edge', 'point 1', 'point 2', 'point 3'],
    );
    expect(
      labelsOf(RenderOp.outline, [RenderMaskMode.replace, fixedWord(2)]),
      ['mode', 'width'],
    );
    expect(
      labelsOf(RenderOp.points, [
        RenderMaskMode.add,
        cellWord(1, 2),
        cellWord(3, 4),
      ]),
      ['mode', 'cell 1', 'cell 2'],
    );
    expect(
      labelsOf(RenderOp.noise, [
        RenderMaskMode.intersect,
        2,
        7,
        fixedWord(96),
      ]),
      ['mode', 'kind', 'seed', 'threshold'],
    );
    expect(
      labelsOf(RenderOp.halfPlane, [RenderMaskMode.replace, fixedWord(0)]),
      ['mode', 'edge'],
    );
    expect(
      labelsOf(RenderOp.parabola, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(2),
      ]),
      ['mode', 'edge', 'curvature k'],
    );
    expect(
      labelsOf(RenderOp.dualParabola, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(2),
        fixedWord(1),
      ]),
      ['mode', 'edge', 'curvature k', 'separation'],
    );
    expect(
      labelsOf(RenderOp.curve, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(0),
        fixedWord(0),
        0,
        fixedWord(1),
        fixedWord(1),
        0,
      ]),
      ['mode', 'edge', 'point 1', 'point 2'],
    );
    expect(
      labelsOf(RenderOp.fill, [colourWord(20, 178, 255, 255)]),
      ['colour'],
    );
    expect(
      labelsOf(RenderOp.blendLinear, [
        colourWord(1, 2, 3, 255),
        colourWord(4, 5, 6, 255),
        fixedWord(5),
      ]),
      ['colour A', 'colour B', 'extent'],
    );
    expect(
      labelsOf(RenderOp.blendRadial, [
        colourWord(1, 2, 3, 255),
        colourWord(4, 5, 6, 255),
        fixedWord(5),
      ]),
      ['colour A', 'colour B', 'extent'],
    );
  });

  test('a mask\'s mode is shown as its word, not as its number', () {
    final stack = RenderStack.decode([
      ...renderInstruction(RenderOp.rect, 16, [
        RenderMaskMode.intersect,
        fixedWord(1),
        fixedWord(2),
        fixedWord(3),
      ]),
    ]);
    expect(stack.ok, isTrue);
    final mode = stack.byHandle(16)!.operands.first;
    expect(mode.label, 'mode');
    expect(mode.text, 'Intersect');
    expect(mode.raw, RenderMaskMode.intersect);
    // And every word in the doc's table has a name, so nothing is printed as a bare number.
    for (final name in RenderMaskMode.names) {
      expect(name, isNot(matches(RegExp(r'^\d+$'))));
    }
    expect(RenderMaskMode.names, [
      'Replace',
      'Add',
      'Cut',
      'Xor',
      'Intersect',
      'Invert',
    ]);
  });

  test('a colour operand is shown as a swatch with its channels', () {
    final stack = RenderStack.decode([
      ...renderInstruction(RenderOp.fill, 16, [colourWord(20, 178, 255, 255)]),
    ]);
    final colour = stack.byHandle(16)!.operands.single;
    expect(colour.kind, RenderOperandKind.colour);
    expect(colour.text, 'R 20, G 178, B 255, A 255');
    expect(colour.colour, colourWord(20, 178, 255, 255));
    // The swatch value is the wire word turned around: R in the high byte of an ARGB int.
    expect(renderColourArgb(colour.colour!), 0xFF14B2FF);
  });

  test('cells in Points are coordinates rather than packed words', () {
    final stack = RenderStack.decode([
      ...renderInstruction(RenderOp.points, 16, [
        RenderMaskMode.replace,
        cellWord(3, 7),
        cellWord(0, 0),
      ]),
    ]);
    final points = stack.byHandle(16)!;
    expect(points.cells, [
      (row: 3, column: 7),
      (row: 0, column: 0),
    ]);
    expect(points.operands[1].text, '(7, 3)');
    expect(points.operands[2].text, '(0, 0)');
  });

  test('a Transform is its six numbers, with the translation called out', () {
    final stack = RenderStack.decode([
      ...renderInstruction(RenderOp.transform, 16, [
        ...transformWords(a: 0, b: -1, tx: 5.5, c: 1, d: 0, ty: -2),
      ]),
    ]);
    final instruction = stack.byHandle(16)!;
    expect(instruction.matrix, [0, -1, 5.5, 1, 0, -2]);
    expect(instruction.operands[2].label, 'tx');
    expect(instruction.operands[2].text, '5.5');
    expect(instruction.operands[5].label, 'ty');
    expect(instruction.operands[5].text, '-2');
  });

  test('the xmas stand-in decodes, and its listing is one instruction per line', () {
    final stack = RenderStack.decode(xmasStandInStack());
    expect(stack.ok, isTrue, reason: stack.fault?.sentence);
    expect(stack.instructions.length, greaterThan(20));
    final listing = <String>[
      for (final instruction in stack.table)
        'handle ${instruction.handle}  ${instruction.op.name}'
            '${instruction.operands.isEmpty ? '' : '  '}'
            '${instruction.operands.map((o) => '${o.label} ${o.text}').join(', ')}',
    ];
    // Printed so the card's acceptance can quote the decoded list instead of a picture off a rig
    // (no `.RD_XX` exists in this tree): handle, opcode, operands, one instruction per line.
    // ignore: avoid_print
    print('--- xmas stand-in, decoded ---\n${listing.join('\n')}\n---');
    expect(listing.first, startsWith('handle 16  Nop'));
    expect(
      listing.any((line) => line.startsWith('handle 48  ResetTransform')),
      isTrue,
    );
    expect(listing.any((line) => line.contains('mode Replace')), isTrue);
  });

  group('a refused buffer names the instruction and why', () {
    test('an unknown opcode', () {
      final stack = RenderStack.decode([
        ...renderInstruction(RenderOp.nop, 16, const []),
        0x99, 0, 32, 0,
      ]);
      expect(stack.ok, isFalse);
      expect(stack.fault!.name, 'UnknownOpcode');
      expect(
        stack.fault!.sentence,
        'UnknownOpcode at instruction 1 (byte 4): the opcode 0x99 is not one '
        'the render service describes',
      );
    });

    test('an operand count that disagrees with its opcode', () {
      final stack = RenderStack.decode([
        ...renderInstruction(RenderOp.rect, 16, [
          RenderMaskMode.replace,
          fixedWord(0),
          fixedWord(4),
        ]),
      ]);
      expect(stack.fault!.name, 'OperandCount');
      expect(
        stack.fault!.sentence,
        'OperandCount at instruction 0 (byte 0): Rect carries 4 operand '
        'word(s), the header says 3',
      );
    });

    test('an instruction that would run past the end', () {
      final bytes = renderInstruction(RenderOp.rect, 16, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(4),
        fixedWord(4),
      ]);
      final stack = RenderStack.decode(bytes.sublist(0, bytes.length - 2));
      expect(stack.fault!.name, 'Overrun');
      expect(stack.fault!.index, 0);
      expect(stack.fault!.text, contains('2 byte(s) short'));
    });

    test('an instruction carrying handle 0', () {
      final stack = RenderStack.decode([
        ...renderInstruction(RenderOp.resetMask, 0, const []),
      ]);
      expect(stack.fault!.name, 'HandleZero');
      expect(stack.fault!.index, 0);
    });

    test('two instructions sharing a handle', () {
      final stack = RenderStack.decode([
        ...renderInstruction(RenderOp.nop, 16, const []),
        ...renderInstruction(RenderOp.nop, 16, const []),
      ]);
      expect(stack.fault!.name, 'DuplicateHandle');
      expect(stack.fault!.index, 1);
      expect(
        stack.fault!.text,
        'handle 16 is carried by a second instruction',
      );
    });

    test('a mask edge past the ceiling', () {
      final stack = RenderStack.decode([
        ...renderInstruction(RenderOp.rect, 16, [
          RenderMaskMode.replace,
          fixedWord(5),
          fixedWord(4),
          fixedWord(4),
        ]),
      ]);
      expect(stack.fault!.name, 'EdgeTooWide');
      expect(stack.fault!.text, contains('5 cells'));
    });

    test('a curve whose last point is a control point', () {
      final stack = RenderStack.decode([
        ...renderInstruction(RenderOp.curve, 16, [
          RenderMaskMode.replace,
          fixedWord(0),
          fixedWord(0),
          fixedWord(0),
          0,
          fixedWord(1),
          fixedWord(1),
          0,
          fixedWord(2),
          fixedWord(2),
          1,
        ]),
      ]);
      expect(stack.fault!.name, 'OperandCount');
      expect(stack.fault!.text, contains('last point is a control point'));
    });
  });
}
