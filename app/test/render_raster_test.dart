import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/render_raster.dart';
import 'package:tamuapp/core/render_stack.dart';

import 'support/render_fixtures.dart';

/// The app's rasteriser, driven by the same fixtures the page's tests use.
void main() {
  const red = 0xFFDC2828; // R 220, G 40, B 40, A 255 as 0xAARRGGBB

  RenderImage render(List<int> bytes, {int width = 4, int height = 4}) =>
      rasteriseRenderStack(
        RenderStack.decode(bytes),
        width: width,
        height: height,
      );

  test('a Fill with no mask paints every pixel of the panel', () {
    final image = render([
      ...renderInstruction(RenderOp.fill, 16, [colourWord(220, 40, 40, 255)]),
    ], width: 2, height: 2);
    for (var y = 0; y < 2; y++) {
      for (var x = 0; x < 2; x++) {
        expect(image.colourAt(x, y), red);
      }
    }
  });

  test('a Rect is centred on the transform\'s origin, and a translation moves it', () {
    final image = render([
      ...renderInstruction(RenderOp.transform, 16, translateWords(2, 2)),
      ...renderInstruction(RenderOp.rect, 32, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(2),
        fixedWord(2),
      ]),
      ...renderInstruction(RenderOp.fill, 48, [colourWord(220, 40, 40, 255)]),
    ]);
    // A 2x2 rectangle centred at (2, 2) covers the pixel centres at (1.5..2.5) on both axes.
    for (final cell in const [
      (1, 1),
      (2, 1),
      (1, 2),
      (2, 2),
    ]) {
      expect(image.colourAt(cell.$1, cell.$2), red, reason: 'cell ${cell.$1},${cell.$2}');
    }
    expect(image.colourAt(0, 0), 0, reason: 'outside the rectangle');
    expect(image.colourAt(3, 3), 0);
  });

  test('Points names cells directly, without consulting the transform', () {
    final image = render([
      ...renderInstruction(RenderOp.transform, 16, translateWords(2, 2)),
      ...renderInstruction(RenderOp.points, 32, [
        RenderMaskMode.replace,
        cellWord(0, 0),
        cellWord(3, 2),
      ]),
      ...renderInstruction(RenderOp.fill, 48, [colourWord(220, 40, 40, 255)]),
    ]);
    expect(image.colourAt(0, 0), red);
    expect(image.colourAt(2, 3), red);
    expect(image.colourAt(2, 2), 0);
    expect(image.litPixels, 2);
  });

  test('Invert flips the whole mask, not the shape', () {
    final image = render([
      ...renderInstruction(RenderOp.points, 16, [
        RenderMaskMode.replace,
        cellWord(0, 0),
      ]),
      ...renderInstruction(RenderOp.points, 32, [
        RenderMaskMode.invert,
        cellWord(3, 3),
      ]),
      ...renderInstruction(RenderOp.fill, 48, [colourWord(220, 40, 40, 255)]),
    ]);
    expect(image.colourAt(0, 0), 0, reason: 'the inverted mask excludes it');
    expect(image.colourAt(3, 3), red);
    expect(image.litPixels, 15);
  });

  test('a Transform composes onto the current transform', () {
    final image = render([
      ...renderInstruction(RenderOp.transform, 16, translateWords(1, 1)),
      ...renderInstruction(RenderOp.transform, 32, translateWords(1, 1)),
      ...renderInstruction(RenderOp.rect, 48, [
        RenderMaskMode.replace,
        fixedWord(0),
        fixedWord(2),
        fixedWord(2),
      ]),
      ...renderInstruction(RenderOp.fill, 64, [colourWord(220, 40, 40, 255)]),
    ]);
    // Two unit translations make (2, 2), so the rectangle's cells are (1, 1) and (2, 2).
    expect(image.colourAt(1, 1), red);
    expect(image.colourAt(2, 2), red);
    expect(image.colourAt(3, 3), 0);
    expect(image.colourAt(0, 0), 0);
  });

  test('ResetTransform returns to where execution began', () {
    final image = rasteriseRenderStack(
      RenderStack.decode([
        ...renderInstruction(RenderOp.transform, 16, translateWords(2, 2)),
        ...renderInstruction(RenderOp.resetTransform, 32, const []),
        ...renderInstruction(RenderOp.points, 48, [
          RenderMaskMode.replace,
          cellWord(0, 0),
        ]),
        ...renderInstruction(RenderOp.fill, 64, [colourWord(220, 40, 40, 255)]),
      ]),
      width: 4,
      height: 4,
      start: RenderAffine.identity,
    );
    expect(image.colourAt(0, 0), red);
  });

  test('the xmas stand-in rasterises without a refusal and paints something', () {
    final stack = RenderStack.decode(xmasStandInStack());
    expect(stack.ok, isTrue, reason: stack.fault?.sentence);
    final image = rasteriseRenderStack(stack, width: 11, height: 10);
    expect(image.width, 11);
    expect(image.height, 10);
    // The stand-in fills its background, so the panel is not blank.
    expect(image.litPixels, greaterThan(0));
  });
}
