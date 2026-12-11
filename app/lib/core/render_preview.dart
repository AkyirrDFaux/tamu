/// One preview of every display that draws a buffer, each placed by its own `Offset`
/// (`Docs/Modules and Blocks/LED Display.md`: the `Offset` field "defines the 0,0 screen position
/// and the default rotation"; `Docs/Services/Render.md`: "When a display has an index, the layout
/// beside it says how the buffer's pixels reach the strip").
///
/// The rule this file implements, in the owner's words (2026-12-11): *"show the render stack and a
/// preview of all the displays the stack is used on, offset respectively by the base offsets"* -
/// and combined into ONE view, not one panel per display.
///
/// **The buffer is drawn for every display that names it, into one picture.** Every display that
/// names the buffer contributes its own layout's pixels, and those pixels are placed by that
/// display's `Offset`: the panel's cell `(0, 0)` lands at the offset's translation, a rotated offset
/// rotates the panel, and two panels whose offsets sit side by side read as one picture. The
/// panel's pixels are the buffer's own picture, rasterised by [rasteriseRenderStack] with an
/// identity start transform - the stack is authored in the panel's cells ("the buffer is one pixel
/// per layout cell"), and the offset is what places it. Because every accepted display states the
/// same size (a different one is refused below), one rasterisation IS each panel's picture, placed
/// once per display.
///
/// **A display whose layout disagrees with the buffer is refused by name.** The stack states no
/// size of its own - no instruction says how many elements it carries - so the buffer's size can
/// only come from the display that draws it: the first display that names it, in block order, owns
/// the size, and a second display stating a different one is listed as refused and contributes
/// nothing. That is the device's own rule (`Vysi1Draw.h`: a canvas whose pixel count disagrees with
/// the layout is `SizeRefused`, never scaled or clipped), and scaling it here would hide exactly
/// the fault the page exists to show.
///
/// **Overlaps are drawn in block order, last on top, and named.** A cell two placements both cover
/// belongs to the later block, and the legend says which displays overlap, because two panels
/// painting one cell is a mounting fact the owner has to see rather than a rendering detail.
///
/// The composite is sampled nearest-neighbour through each placement's inverse transform: an
/// unrotated placement is cell-exact, and a rotation lands on whole cells, which is the resolution
/// the panel has anyway.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'render_raster.dart';
import 'render_stack.dart';

/// One display block as the preview needs it: which buffer it names, where its panel sits, and the
/// layout that says how many pixels it contributes.
class RenderPreviewDisplay {
  /// The display's own label for the legend - its block name and instance.
  final String name;

  /// The block instance, so an order that matches the register's rows is kept.
  final int instance;

  /// The buffer index this display draws, or -1 for none.
  final int bufferIndex;

  /// The `Offset` field: the transform that places the panel's pixels.
  final RenderAffine offset;

  /// The layout's size, or 0 when the file could not be read.
  final int width;
  final int height;

  /// Why this display has no layout size (a missing file, a file that is not a layout), or null.
  final String? layoutFault;

  /// The layout's storage file name, for the legend.
  final String layoutName;

  const RenderPreviewDisplay({
    required this.name,
    required this.instance,
    required this.bufferIndex,
    this.offset = RenderAffine.identity,
    this.width = 0,
    this.height = 0,
    this.layoutFault,
    this.layoutName = '',
  });

  /// True when this display draws [index].
  bool names(int index) => bufferIndex == index;

  int get cells => width * height;

  String get sizeText => width > 0 && height > 0 ? '${width}x$height' : '-';
}

/// One display's placement in the compound view.
class RenderPreviewPanel {
  final RenderPreviewDisplay display;

  /// The panel's size in cells - what it contributes to the picture.
  final int width;
  final int height;

  /// Where the panel's `(0, 0)` cell lands in the compound picture.
  final int placedX;
  final int placedY;

  /// Whether this panel painted any pixel.
  final bool drew;

  /// The panel's own raster, for a caller that wants to look at one display's pixels.
  final RenderImage image;

  const RenderPreviewPanel({
    required this.display,
    required this.width,
    required this.height,
    required this.placedX,
    required this.placedY,
    required this.drew,
    required this.image,
  });

  /// `(0, 0)` or `(8, 2)`, for the legend.
  String get placementText => '($placedX, $placedY)';
}

/// The compound preview: one picture, the panels that made it, what was refused and what overlaps.
class RenderPreview {
  /// The buffer the preview was drawn for.
  final int bufferIndex;

  /// The compound picture's own size, in cells.
  final int width;
  final int height;

  /// `width * height * 4` bytes, `R G B A` per pixel.
  final List<int> rgba;

  /// The accepted panels, in block order.
  final List<RenderPreviewPanel> panels;

  /// Displays that name the buffer and were refused, in the rendering display's own terms.
  final List<String> refusals;

  /// Pairs of displays whose placements cover a shared cell, in block order.
  final List<String> overlaps;

  /// True when no display names the buffer at all.
  final bool unnamed;

  /// The buffer's pixel count, as its owning display states it (0 when no display resolved one).
  final int bufferWidth;
  final int bufferHeight;

  const RenderPreview({
    required this.bufferIndex,
    this.width = 0,
    this.height = 0,
    this.rgba = const [],
    this.panels = const [],
    this.refusals = const [],
    this.overlaps = const [],
    this.unnamed = false,
    this.bufferWidth = 0,
    this.bufferHeight = 0,
  });

  bool get isEmpty => panels.isEmpty;

  /// The one line a page shows instead of an empty picture.
  String get unnamedText =>
      'No display names buffer $bufferIndex, so nothing draws it.';

  /// `8x6 picture from 2 display(s)`.
  String get sizeText => '$width x $height';
}

/// Builds the compound preview of [stack] for [bufferIndex] over [displays].
///
/// [displays] is every LED Display block the device reports, in register order; the ones that do
/// not name [bufferIndex] are ignored. A stack that failed to decode has nothing to draw, and the
/// page shows the decoder's own sentence instead of calling this.
RenderPreview buildRenderPreview({
  required RenderStack stack,
  required int bufferIndex,
  required List<RenderPreviewDisplay> displays,
}) {
  final naming = displays.where((d) => d.names(bufferIndex)).toList();
  if (naming.isEmpty) {
    return RenderPreview(bufferIndex: bufferIndex, unnamed: true);
  }
  final refusals = <String>[];
  final accepted = <RenderPreviewDisplay>[];
  // The buffer's size is the first display's, in block order: the stack states none of its own.
  RenderPreviewDisplay? owner;
  for (final display in naming) {
    if (display.layoutFault != null || display.width <= 0 || display.height <= 0) {
      refusals.add(
        '${display.name} is refused: ${display.layoutFault ?? 'its layout is '
            '${display.sizeText}'}',
      );
      continue;
    }
    if (owner == null) {
      owner = display;
      accepted.add(display);
      continue;
    }
    if (display.width != owner.width || display.height != owner.height) {
      refusals.add(
        '${display.name} is refused: its layout is ${display.sizeText} and the '
        'buffer is ${owner.width}x${owner.height} pixels',
      );
      continue;
    }
    accepted.add(display);
  }
  if (owner == null) {
    return RenderPreview(
      bufferIndex: bufferIndex,
      refusals: refusals,
    );
  }

  final image = rasteriseRenderStack(
    stack,
    width: owner.width,
    height: owner.height,
  );

  // The compound canvas: the union of every accepted placement, in cells.
  var minX = double.infinity;
  var minY = double.infinity;
  var maxX = double.negativeInfinity;
  var maxY = double.negativeInfinity;
  for (final display in accepted) {
    for (final corner in const [
      (0.0, 0.0),
      (1.0, 0.0),
      (0.0, 1.0),
      (1.0, 1.0),
    ]) {
      final point = display.offset.apply(
        corner.$1 * owner.width,
        corner.$2 * owner.height,
      );
      minX = math.min(minX, point.x);
      minY = math.min(minY, point.y);
      maxX = math.max(maxX, point.x);
      maxY = math.max(maxY, point.y);
    }
  }
  final originX = minX.floor();
  final originY = minY.floor();
  final width = math.max(1, maxX.ceil() - originX);
  final height = math.max(1, maxY.ceil() - originY);
  final rgba = Uint8List(width * height * 4);
  final ownerAt = List<int>.filled(width * height, -1);
  final pairPanels = <String, (int, int)>{};
  final panels = <RenderPreviewPanel>[];
  for (final display in accepted) {
    if (display.offset.inverse() == null) {
      refusals.add(
        '${display.name} is refused: its Offset has no inverse, so it places no '
        'pixels',
      );
      continue;
    }
    final panelIndex = panels.length;
    var drew = false;
    // Each panel's own cells, asked where they land - so a rotated panel is rotated and a
    // translated one is translated, with no second transform applied to the picture.
    for (var py = 0; py < owner.height; py++) {
      for (var px = 0; px < owner.width; px++) {
        final point = display.offset.apply(px + 0.5, py + 0.5);
        final x = point.x.floor() - originX;
        final y = point.y.floor() - originY;
        if (x < 0 || y < 0 || x >= width || y >= height) continue;
        final at = y * width + x;
        final previous = ownerAt[at];
        if (previous >= 0 && previous != panelIndex) {
          final key = previous < panelIndex
              ? '$previous:$panelIndex'
              : '$panelIndex:$previous';
          pairPanels.putIfAbsent(key, () => (previous, panelIndex));
        }
        ownerAt[at] = panelIndex;
        final source = (py * owner.width + px) * 4;
        rgba[at * 4] = image.rgba[source];
        rgba[at * 4 + 1] = image.rgba[source + 1];
        rgba[at * 4 + 2] = image.rgba[source + 2];
        rgba[at * 4 + 3] = image.rgba[source + 3];
        if (image.rgba[source + 3] != 0) drew = true;
      }
    }
    final origin = display.offset.apply(0, 0);
    panels.add(
      RenderPreviewPanel(
        display: display,
        width: owner.width,
        height: owner.height,
        placedX: origin.x.floor() - originX,
        placedY: origin.y.floor() - originY,
        drew: drew,
        image: image,
      ),
    );
  }
  final overlaps = <String>[
    for (final entry in pairPanels.values)
      '${panels[entry.$1].display.name} and '
          '${panels[entry.$2].display.name} overlap',
  ];
  return RenderPreview(
    bufferIndex: bufferIndex,
    width: width,
    height: height,
    rgba: rgba,
    panels: panels,
    refusals: refusals,
    overlaps: overlaps,
    bufferWidth: owner.width,
    bufferHeight: owner.height,
  );
}
