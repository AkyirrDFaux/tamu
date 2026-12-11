import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/render_preview.dart';
import 'package:tamuapp/core/render_raster.dart';
import 'package:tamuapp/core/render_stack.dart';

import 'support/render_fixtures.dart';

/// The compound preview: one picture, every display's pixels placed by its own Offset.
void main() {
  /// A buffer that fills its whole panel: one `ResetMask` and one `Fill`, so any display that
  /// accepts it paints every cell it owns.
  RenderStack filled(_Colour colour) => RenderStack.decode([
    ...renderInstruction(RenderOp.resetMask, 16, const []),
    ...renderInstruction(RenderOp.fill, 32, [
      colourWord(colour.red, colour.green, colour.blue, colour.alpha),
    ]),
  ]);

  RenderPreviewDisplay display(
    String name, {
    required int buffer,
    int width = 11,
    int height = 10,
    RenderAffine offset = RenderAffine.identity,
    String? layoutFault,
  }) => RenderPreviewDisplay(
    name: name,
    instance: 0,
    bufferIndex: buffer,
    offset: offset,
    width: layoutFault == null ? width : 0,
    height: layoutFault == null ? height : 0,
    layoutFault: layoutFault,
  );

  test('three displays on one buffer draw one compound preview, and each '
      'placement uses its own Offset', () {
    final stack = filled(const _Colour(220, 40, 40, 255));
    final preview = buildRenderPreview(
      stack: stack,
      bufferIndex: 0,
      displays: [
        display('LED Display', buffer: 0),
        display(
          'LED Display 1',
          buffer: 0,
          offset: const RenderAffine(1, 0, 11, 0, 1, 0),
        ),
        display(
          'LED Display 2',
          buffer: 0,
          offset: const RenderAffine(1, 0, 0, 0, 1, 10),
        ),
      ],
    );
    expect(preview.unnamed, isFalse);
    expect(preview.panels.length, 3);
    // Two panels side by side and one below: one picture of 22 x 20 cells.
    expect((preview.width, preview.height), (22, 20));
    expect(
      [for (final panel in preview.panels) panel.placementText],
      ['(0, 0)', '(11, 0)', '(0, 10)'],
    );
    expect(preview.overlaps, isEmpty);
    // Every cell of the compound picture is painted, and a cell only the third panel covers is
    // painted too - the picture is one image, not three panels each in its own box.
    expect(preview.rgba.length, 22 * 20 * 4);
    int alphaAt(int x, int y) => preview.rgba[(y * 22 + x) * 4 + 3];
    expect(alphaAt(0, 0), 255);
    expect(alphaAt(21, 0), 255);
    expect(alphaAt(0, 19), 255);
    // A cell no display places stays transparent: the canvas is the union of the placements, not
    // a filled rectangle around them.
    expect(alphaAt(21, 19), 0);
    expect([for (final panel in preview.panels) panel.drew], [true, true, true]);
  });

  test('a rotated panel reads as rotated', () {
    // A single panel turned a quarter turn: its pixels land rotated, and the compound canvas grows
    // to the rotated footprint (10 wide, 11 high).
    final stack = RenderStack.decode([
      ...renderInstruction(RenderOp.points, 16, [
        RenderMaskMode.replace,
        cellWord(0, 0),
      ]),
      ...renderInstruction(RenderOp.fill, 32, [colourWord(220, 40, 40, 255)]),
    ]);
    final preview = buildRenderPreview(
      stack: stack,
      bufferIndex: 0,
      displays: [
        display(
          'LED Display',
          buffer: 0,
          offset: const RenderAffine(0, -1, 0, 1, 0, 0),
        ),
      ],
    );
    expect((preview.width, preview.height), (10, 11));
    final lit = <(int, int)>[];
    for (var y = 0; y < preview.height; y++) {
      for (var x = 0; x < preview.width; x++) {
        if (preview.rgba[(y * preview.width + x) * 4 + 3] != 0) {
          lit.add((x, y));
        }
      }
    }
    // The named cell is the panel's (0, 0); the quarter turn puts it at the picture's (9, 0).
    expect(lit, [(9, 0)]);
  });

  test('a preview whose layout disagrees with the buffer\'s size is refused by '
      'name and contributes nothing', () {
    final stack = filled(const _Colour(220, 40, 40, 255));
    final preview = buildRenderPreview(
      stack: stack,
      bufferIndex: 0,
      displays: [
        display('LED Display', buffer: 0),
        display(
          'LED Display 1',
          buffer: 0,
          offset: const RenderAffine(1, 0, 11, 0, 1, 0),
        ),
        display(
          'LED Display 2',
          buffer: 0,
          width: 4,
          height: 4,
          offset: const RenderAffine(1, 0, 22, 0, 1, 0),
        ),
      ],
    );
    expect(preview.panels.length, 2);
    expect(preview.refusals, [
      'LED Display 2 is refused: its layout is 4x4 and the buffer is 11x10 '
          'pixels',
    ]);
    // The refused display contributes no pixels and does not widen the picture.
    expect((preview.width, preview.height), (22, 10));
    int alphaAt(int x, int y) => preview.rgba[(y * preview.width + x) * 4 + 3];
    expect(alphaAt(21, 0), 255);
    expect(alphaAt(0, 9), 255);
  });

  test('a buffer no display names says so once', () {
    final preview = buildRenderPreview(
      stack: filled(const _Colour(220, 40, 40, 255)),
      bufferIndex: 1,
      displays: [display('LED Display', buffer: 0)],
    );
    expect(preview.unnamed, isTrue);
    expect(preview.panels, isEmpty);
    expect(preview.rgba, isEmpty);
    expect(
      preview.unnamedText,
      'No display names buffer 1, so nothing draws it.',
    );
  });

  test('overlapping placements are drawn in block order, last on top', () {
    final stack = RenderStack.decode([
      ...renderInstruction(RenderOp.resetMask, 16, const []),
      ...renderInstruction(RenderOp.fill, 32, [colourWord(220, 40, 40, 255)]),
    ]);
    final preview = buildRenderPreview(
      stack: stack,
      bufferIndex: 0,
      displays: [
        display('LED Display', buffer: 0),
        display(
          'LED Display 1',
          buffer: 0,
          offset: const RenderAffine(1, 0, 5, 0, 1, 0),
        ),
      ],
    );
    expect(preview.width, 16);
    expect(preview.overlaps, ['LED Display and LED Display 1 overlap']);
    // The later block owns the shared cells: both paints are the same colour here, so the fact
    // under test is the sentence and the ownership that produced it.
    expect(preview.panels.last.placedX, 5);
  });

  test('a display with no readable layout is refused, in the reader\'s words', () {
    final preview = buildRenderPreview(
      stack: filled(const _Colour(220, 40, 40, 255)),
      bufferIndex: 0,
      displays: [
        display('LED Display', buffer: 0),
        display(
          'LED Display 1',
          buffer: 0,
          layoutFault: 'the layout file is not there',
        ),
      ],
    );
    expect(preview.panels.length, 1);
    expect(preview.refusals, [
      'LED Display 1 is refused: the layout file is not there',
    ]);
  });
}

/// A colour the fixture builder can spell without pulling Flutter in.
class _Colour {
  final int red;
  final int green;
  final int blue;
  final int alpha;

  const _Colour(this.red, this.green, this.blue, this.alpha);
}
