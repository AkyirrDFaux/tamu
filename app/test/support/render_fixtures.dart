/// The bytes the render suites build their fixtures from: an instruction, a stack, a layout.
///
/// An instruction is `[opcode u8][operand words u8][handle u16][operands ...]`
/// (`Docs/Services/Render.md` "Instruction Format"), and its length is `4 + 4 * operandWords`, so
/// a fixture is the same walk the decoder performs, written the other way round.
library;

import 'dart:typed_data';

import 'package:tamuapp/core/render_stack.dart';
import 'package:tamuapp/core/types.dart';

/// One instruction's bytes, with [handle] in the header.
List<int> renderInstruction(RenderOp op, int handle, List<int> words) => [
  op.code,
  words.length,
  handle & 0xFF,
  (handle >> 8) & 0xFF,
  for (final word in words) ...uint32ToBytes(word),
];

/// A Q16.16 operand word.
int fixedWord(double value) => (value * 65536).round() & 0xFFFFFFFF;

/// An RGBA8888 colour word, packed the way the instruction carries it:
/// `R | G << 8 | B << 16 | A << 24`.
int colourWord(int red, int green, int blue, int alpha) =>
    (red & 0xFF) |
    ((green & 0xFF) << 8) |
    ((blue & 0xFF) << 16) |
    ((alpha & 0xFF) << 24);

/// A `Points` cell word: the row in the high byte, the column in the low.
int cellWord(int row, int column) => ((row & 0xFF) << 8) | (column & 0xFF);

/// A 2x3 transform as its six cells: `a b tx / c d ty`.
List<int> transformWords({
  double a = 1,
  double b = 0,
  double tx = 0,
  double c = 0,
  double d = 1,
  double ty = 0,
}) => [
  fixedWord(a),
  fixedWord(b),
  fixedWord(tx),
  fixedWord(c),
  fixedWord(d),
  fixedWord(ty),
];

/// A translation.
List<int> translateWords(double x, double y) => transformWords(tx: x, ty: y);

/// A rotation about the origin, in degrees, clockwise on the screen (y is downward): the panel's
/// own axes turn with it.
List<int> rotateWords(double degrees) {
  // Degrees are converted exactly here rather than with dart:math's double trig, so a fixture's
  // bytes are the same everywhere.
  final quarter = (degrees / 90).round();
  if (quarter % 4 == 0) return transformWords();
  if (quarter % 4 == 1) return transformWords(a: 0, b: -1, c: 1, d: 0);
  if (quarter % 4 == 2) return transformWords(a: -1, b: 0, c: 0, d: -1);
  return transformWords(a: 0, b: 1, c: -1, d: 0);
}

/// The stack the page's own tests open: a transform, a rectangle, a fill, a `Points` mask and a
/// second fill - small enough to read in a test, and every instruction the doc's tables carry a
/// row for.
///
/// ```
/// handle 16   ResetMask
/// handle 32   Transform   a 1, b 0, translation 2, 2 (c 0, d 1, translation y 2)
/// handle 48   Rect        mode Replace, edge 0, w 4, h 4
/// handle 64   Fill        R 220, G 40, B 40, A 255
/// handle 80   Points      mode Add, cell (9, 9)
/// handle 96   Fill        R 40, G 200, B 40, A 255
/// ```
List<int> renderPageStack() => [
  ...renderInstruction(RenderOp.resetMask, 16, const []),
  ...renderInstruction(RenderOp.transform, 32, translateWords(2, 2)),
  ...renderInstruction(RenderOp.rect, 48, [
    RenderMaskMode.replace,
    fixedWord(0),
    fixedWord(4),
    fixedWord(4),
  ]),
  ...renderInstruction(RenderOp.fill, 64, [
    colourWord(220, 40, 40, 255),
  ]),
  ...renderInstruction(RenderOp.points, 80, [
    RenderMaskMode.add,
    cellWord(9, 9),
  ]),
  ...renderInstruction(RenderOp.fill, 96, [
    colourWord(40, 200, 40, 255),
  ]),
];

/// The fixture that stands in for a device's xmas buffer: every category the doc's tables carry,
/// in handle order, on a tree-shaped little program.
///
/// It is written from the doc, not captured from a device - no `.RD_XX` exists in this tree - and
/// the page's acceptance quotes its decoded listing instead of a picture off the rig.
List<int> xmasStandInStack() => [
  // The reserved control slot: it executes and changes nothing.
  ...renderInstruction(RenderOp.nop, 16, const []),
  // A frame starts with the mask included and the transform at the display's offset; the buffer
  // states its own on top of that.
  ...renderInstruction(RenderOp.resetMask, 32, const []),
  ...renderInstruction(RenderOp.resetTransform, 48, const []),
  // The tree: a body rectangle under a translation, then a trunk under a second one.
  ...renderInstruction(RenderOp.transform, 64, translateWords(5.5, 3)),
  ...renderInstruction(RenderOp.rect, 80, [
    RenderMaskMode.replace,
    fixedWord(0.5),
    fixedWord(4),
    fixedWord(4),
  ]),
  ...renderInstruction(RenderOp.fill, 96, [colourWord(30, 140, 60, 255)]),
  // Two snow flakes named by cell, unioned onto the tree's mask.
  ...renderInstruction(RenderOp.points, 112, [
    RenderMaskMode.add,
    cellWord(1, 1),
    cellWord(1, 9),
  ]),
  ...renderInstruction(RenderOp.fill, 128, [colourWord(235, 245, 255, 255)]),
  // A hashed sprinkle over the whole panel, on its own mask.
  ...renderInstruction(RenderOp.points, 144, [
    RenderMaskMode.replace,
    cellWord(8, 2),
    cellWord(8, 8),
  ]),
  ...renderInstruction(RenderOp.noise, 160, [
    RenderMaskMode.intersect,
    2, // Fbm
    7, // seed
    fixedWord(96), // threshold
  ]),
  ...renderInstruction(RenderOp.fill, 176, [colourWord(200, 210, 255, 255)]),
  // A gradient down the trunk, then the trunk outlined in gold.
  ...renderInstruction(RenderOp.resetMask, 192, const []),
  ...renderInstruction(RenderOp.rect, 208, [
    RenderMaskMode.replace,
    fixedWord(0),
    fixedWord(1.5),
    fixedWord(3),
  ]),
  ...renderInstruction(RenderOp.blendLinear, 224, [
    colourWord(120, 60, 20, 255),
    colourWord(60, 25, 5, 255),
    fixedWord(3),
  ]),
  ...renderInstruction(RenderOp.outline, 240, [
    RenderMaskMode.cut,
    fixedWord(0.5),
  ]),
  // The star: an ellipse under a scale, then a colour ramp from the centre out.
  ...renderInstruction(RenderOp.transform, 256, transformWords(a: 0.5, b: 0, d: 0.5)),
  ...renderInstruction(RenderOp.ellipse, 272, [
    RenderMaskMode.add,
    fixedWord(0),
    fixedWord(1.5),
    fixedWord(1.5),
  ]),
  ...renderInstruction(RenderOp.blendRadial, 288, [
    colourWord(255, 240, 140, 255),
    colourWord(255, 200, 40, 0),
    fixedWord(2),
  ]),
  // The two curved splitters, as a sky and its inverted half, and a chain across it.
  ...renderInstruction(RenderOp.parabola, 304, [
    RenderMaskMode.replace,
    fixedWord(0),
    fixedWord(0.05),
  ]),
  ...renderInstruction(RenderOp.fill, 320, [colourWord(10, 20, 60, 160)]),
  ...renderInstruction(RenderOp.dualParabola, 336, [
    RenderMaskMode.intersect,
    fixedWord(0),
    fixedWord(0.2),
    fixedWord(4),
  ]),
  ...renderInstruction(RenderOp.curve, 352, [
    RenderMaskMode.cut,
    fixedWord(0),
    fixedWord(0), // x0
    fixedWord(2), // y0
    0, // the segment starts here
    fixedWord(10), // x1
    fixedWord(6), // y1
    1, // a control point for the segment that follows
    fixedWord(10), // x2
    fixedWord(4), // y2
    0, // the chain's last point passes through
  ]),
];

/// A layout file (`Docs/Modules and Blocks/LED Display.md` "Layout File"): brightness limit, width,
/// height, then `width * height` LED indices in row-first order.
Uint8List renderLayoutBytes(
  int width,
  int height, {
  int brightness = 178,
}) {
  final out = Uint8List(3 + width * height * 2);
  out[0] = brightness & 0xFF;
  out[1] = width & 0xFF;
  out[2] = height & 0xFF;
  for (var cell = 0; cell < width * height; cell++) {
    out[3 + cell * 2] = cell & 0xFF;
    out[4 + cell * 2] = (cell >> 8) & 0xFF;
  }
  return out;
}
