/// The app's own rasteriser of a render stack (`Docs/Services/Render.md` "Semantics").
///
/// It exists so a page can show what an instruction list DRAWS without a device: the same decode
/// the instruction view lists ([RenderStack]) is what this walks, so a picture and a listing cannot
/// disagree. Every opcode the doc's "Operations" tables carry is executed - transformation, the
/// whole masking category, and colouring - and the rules it follows are the doc's: geometry is
/// transformed before it is rasterised, coverage is 8 bits and combined by the mask operation,
/// `Invert` flips the whole mask, and paint is source-over with the coverage as its weight.
///
/// **It is a preview, not the device.** The device computes in Q16.16 integer arithmetic
/// (`firmware/src/Render/RenderExec.h`); this computes the same geometry in doubles, which is exact
/// enough for a picture of a 16-cell panel and is NOT a byte-for-byte oracle. What it guarantees is
/// the semantics: the same shapes, the same combination order, the same colours in the same places.
/// A page that needs the bytes asks the device.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'render_stack.dart';

/// A 2x3 affine transform in the display block's own cell order - `a b tx / c d ty`, the same six
/// numbers `Transform` carries (`core/transform_23.dart`: the matrix is exactly its cells).
class RenderAffine {
  final double a;
  final double b;
  final double tx;
  final double c;
  final double d;
  final double ty;

  const RenderAffine(this.a, this.b, this.tx, this.c, this.d, this.ty);

  static const RenderAffine identity = RenderAffine(1, 0, 0, 0, 1, 0);

  /// The six cells a `Transform` instruction or an `Offset` field carries, in that order.
  factory RenderAffine.ofCells(List<double> cells) {
    if (cells.length < 6) return identity;
    return RenderAffine(cells[0], cells[1], cells[2], cells[3], cells[4], cells[5]);
  }

  List<double> get cells => [a, b, tx, c, d, ty];

  double get determinant => a * d - b * c;

  /// The uniform measure of the transform's scale, which is what turns a distance measured in the
  /// shape's own space into one measured in panel cells.
  double get scale => math.sqrt(determinant.abs());

  ({double x, double y}) apply(double x, double y) =>
      (x: a * x + b * y + tx, y: c * x + d * y + ty);

  /// This transform composed with [next] applied FIRST - the firmware's post-multiplied
  /// `RenderAffineCompose`, which is what makes a run of `Transform`s one accumulated matrix.
  RenderAffine compose(RenderAffine next) => RenderAffine(
    a * next.a + b * next.c,
    a * next.b + b * next.d,
    a * next.tx + b * next.ty + tx,
    c * next.a + d * next.c,
    c * next.b + d * next.d,
    c * next.tx + d * next.ty + ty,
  );

  /// The inverse, or null when the transform is singular - which covers nothing, as the device's
  /// `RenderLocalMapPrepare` does.
  RenderAffine? inverse() {
    final det = determinant;
    if (det == 0) return null;
    final ia = d / det;
    final ib = -b / det;
    final ic = -c / det;
    final id = a / det;
    return RenderAffine(
      ia,
      ib,
      -(ia * tx + ib * ty),
      ic,
      id,
      -(ic * tx + id * ty),
    );
  }
}

/// A rasterised RGBA picture: one pixel per layout cell, rows packed, alpha stored.
class RenderImage {
  final int width;
  final int height;

  /// `width * height * 4` bytes, `R G B A` per pixel.
  final Uint8List rgba;

  const RenderImage({
    required this.width,
    required this.height,
    required this.rgba,
  });

  bool get isEmpty => width == 0 || height == 0;

  /// One pixel as `0xAARRGGBB`, which is what Flutter's `Color` takes.
  int colourAt(int x, int y) {
    if (x < 0 || y < 0 || x >= width || y >= height) return 0;
    final at = (y * width + x) * 4;
    return rgba[at + 3] << 24 |
        rgba[at] << 16 |
        rgba[at + 1] << 8 |
        rgba[at + 2];
  }

  /// The pixels this picture actually shows (alpha above zero), for a legend that says whether a
  /// panel drew anything.
  int get litPixels {
    var lit = 0;
    for (var i = 3; i < rgba.length; i += 4) {
      if (rgba[i] != 0) lit++;
    }
    return lit;
  }
}

/// Rasterises [stack] into a [width] x [height] picture, beginning the transform at [start].
///
/// [start] is the display's own `Offset` - "every execution begins with the transform at the
/// display's `Offset`" - so a caller that renders one display passes that display's Offset and a
/// caller that wants the buffer's own picture passes [RenderAffine.identity].
///
/// A stack that failed to decode draws nothing: a refused stack is never executed, and drawing the
/// instructions that happened to precede the fault would show a picture the device will not.
RenderImage rasteriseRenderStack(
  RenderStack stack, {
  required int width,
  required int height,
  RenderAffine start = RenderAffine.identity,
}) {
  final canvas = _Canvas(width, height, start);
  if (!stack.ok) return canvas.toImage();
  for (final instruction in stack.table) {
    canvas.execute(instruction);
  }
  return canvas.toImage();
}

/// The drawing state one instruction at a time: transform, coverage, picture - the doc's "the
/// renderer's only state beyond the current transform and mask".
class _Canvas {
  _Canvas(this.width, this.height, this.startTransform)
    : rgba = Uint8List(width * height * 4),
      coverage = List<int>.filled(width * height, 255) {
    transform = startTransform;
  }

  final int width;
  final int height;
  final RenderAffine startTransform;
  final Uint8List rgba;
  final List<int> coverage;
  late RenderAffine transform;

  /// The last `Rect`/`Ellipse`/`Poly`/`Curve`, which is what `Outline` reads - the instruction
  /// itself, not a copy of its numbers, so the band and the shape cannot drift apart.
  RenderInstruction? lastShape;

  RenderImage toImage() => RenderImage(width: width, height: height, rgba: rgba);

  double centre(int cell) => cell + 0.5;

  void execute(RenderInstruction instruction) {
    final op = instruction.op;
    switch (op) {
      case RenderOp.nop:
        return;
      case RenderOp.transform:
        transform = transform.compose(RenderAffine.ofCells(instruction.matrix));
        return;
      case RenderOp.resetTransform:
        transform = startTransform;
        return;
      case RenderOp.resetMask:
        coverage.fillRange(0, coverage.length, 255);
        return;
      case RenderOp.fill:
        _paint(instruction.word(0), (x, y) => true);
        return;
      case RenderOp.blendLinear:
        _paintRamp(instruction, radial: false);
        return;
      case RenderOp.blendRadial:
        _paintRamp(instruction, radial: true);
        return;
      case RenderOp.points:
        _maskPoints(instruction);
        return;
      case RenderOp.noise:
        _maskNoise(instruction);
        return;
      case RenderOp.outline:
        _maskOutline(instruction);
        return;
      default:
        _maskShape(instruction);
    }
  }

  // ---- masking ---------------------------------------------------------------------------

  /// Runs a shape instruction: `Invert` flips the whole mask and consults no shape, and every
  /// other mode combines the shape's coverage with what the mask already holds.
  void _maskShape(RenderInstruction instruction) {
    final mode = instruction.maskMode ?? RenderMaskMode.replace;
    if (mode == RenderMaskMode.invert) {
      for (var i = 0; i < coverage.length; i++) {
        coverage[i] = 255 - coverage[i];
      }
      return;
    }
    final local = transform.inverse();
    if (local == null) return; // a singular transform covers nothing
    final edge = instruction.edge;
    switch (instruction.op) {
      case RenderOp.rect:
        lastShape = instruction;
        _combineShape(mode, (x, y) => _rect(instruction, local, x, y), edge);
      case RenderOp.ellipse:
        lastShape = instruction;
        _combineShape(mode, (x, y) => _ellipse(instruction, local, x, y), edge);
      case RenderOp.poly:
        lastShape = instruction;
        _combineShape(mode, (x, y) => _poly(instruction, local, x, y), edge);
      case RenderOp.curve:
        lastShape = instruction;
        _combineShape(mode, (x, y) => _curve(instruction, local, x, y), edge);
      case RenderOp.halfPlane:
        _combineShape(mode, (x, y) => _halfPlane(local, x, y), edge);
      case RenderOp.parabola:
        _combineShape(mode, (x, y) => _parabola(instruction, local, x, y), edge);
      case RenderOp.dualParabola:
        _combineShape(
          mode,
          (x, y) => _dualParabola(instruction, local, x, y),
          edge,
        );
      default:
        // A mode-carrying opcode outside the shapes cannot be reached: the decoder refuses one
        // whose operand count the doc does not state.
        break;
    }
  }

  /// A shape's own answer at panel pixel ([px], [py]): whether its centre is inside, and the
  /// signed distance to the boundary in the shape's units, positive inward.
  ({bool inside, double distance}) _rect(
    RenderInstruction instruction,
    RenderAffine local,
    int px,
    int py,
  ) {
    final point = local.apply(centre(px), centre(py));
    final halfX = instruction.fixed(2) / 2;
    final halfY = instruction.fixed(3) / 2;
    final dx = point.x.abs() - halfX;
    final dy = point.y.abs() - halfY;
    final inside = dx <= 0 && dy <= 0;
    if (inside) return (inside: true, distance: -(dx > dy ? dx : dy));
    final ox = dx > 0 ? dx : 0.0;
    final oy = dy > 0 ? dy : 0.0;
    return (inside: false, distance: -math.sqrt(ox * ox + oy * oy));
  }

  ({bool inside, double distance}) _ellipse(
    RenderInstruction instruction,
    RenderAffine local,
    int px,
    int py,
  ) {
    final point = local.apply(centre(px), centre(py));
    final rx = instruction.fixed(2);
    final ry = instruction.fixed(3);
    if (rx <= 0 || ry <= 0) return (inside: false, distance: 0);
    final qx = point.x / rx;
    final qy = point.y / ry;
    final radius = math.sqrt(qx * qx + qy * qy);
    if (radius > 1) return (inside: false, distance: 0);
    final gradient = math.sqrt(
      (qx / rx) * (qx / rx) + (qy / ry) * (qy / ry),
    );
    final distance = gradient > 0
        ? ((1 - radius) * radius) / gradient
        : math.min(rx, ry);
    return (inside: true, distance: distance);
  }

  ({bool inside, double distance}) _poly(
    RenderInstruction instruction,
    RenderAffine local,
    int px,
    int py,
  ) {
    final points = instruction.polygon;
    if (points.length < 3) return (inside: false, distance: 0);
    final point = local.apply(centre(px), centre(py));
    var winding = 0;
    var nearest = double.infinity;
    for (var i = 0; i < points.length; i++) {
      final a = points[i];
      final b = points[(i + 1) % points.length];
      final side = (b.x - a.x) * (point.y - a.y) - (point.x - a.x) * (b.y - a.y);
      if (a.y <= point.y) {
        if (b.y > point.y && side > 0) winding++;
      } else {
        if (b.y <= point.y && side < 0) winding--;
      }
      final distance = _segmentDistance(a.x, a.y, b.x, b.y, point.x, point.y);
      if (distance < nearest) nearest = distance;
    }
    final inside = winding != 0;
    return (inside: inside, distance: inside ? nearest : -nearest);
  }

  ({bool inside, double distance}) _curve(
    RenderInstruction instruction,
    RenderAffine local,
    int px,
    int py,
  ) {
    final chords = _chainChords(instruction);
    if (chords.isEmpty) return (inside: false, distance: 0);
    final point = local.apply(centre(px), centre(py));
    var nearest = double.infinity;
    var side = 0;
    for (final chord in chords) {
      final distance = _segmentDistance(
        chord.ax,
        chord.ay,
        chord.bx,
        chord.by,
        point.x,
        point.y,
      );
      if (distance < nearest) {
        nearest = distance;
        final cross =
            (chord.bx - chord.ax) * (point.y - chord.ay) -
            (chord.by - chord.ay) * (point.x - chord.ax);
        side = cross > 0 ? 1 : (cross < 0 ? -1 : 0);
      }
    }
    final inside = side > 0;
    return (inside: inside, distance: inside ? nearest : -nearest);
  }

  ({bool inside, double distance}) _halfPlane(
    RenderAffine local,
    int px,
    int py,
  ) {
    final point = local.apply(centre(px), centre(py));
    return (inside: point.y >= 0, distance: point.y);
  }

  ({bool inside, double distance}) _parabola(
    RenderInstruction instruction,
    RenderAffine local,
    int px,
    int py,
  ) {
    final k = instruction.fixed(2);
    final opensPositive = k >= 0;
    final point = local.apply(centre(px), centre(py));
    final gap = point.y - k * point.x * point.x;
    final inside = opensPositive ? gap >= 0 : gap <= 0;
    double distance;
    if (k == 0) {
      distance = point.y.abs();
    } else {
      distance = _parabolaDistance(k, 0, local, point.x, point.y);
    }
    return (inside: inside, distance: inside ? distance : -distance);
  }

  ({bool inside, double distance}) _dualParabola(
    RenderInstruction instruction,
    RenderAffine local,
    int px,
    int py,
  ) {
    final k = instruction.fixed(2);
    final separation = instruction.fixed(3);
    if (separation == 0) return _parabola(instruction, local, px, py);
    final opensPositive = k >= 0;
    final half = separation / 2;
    final point = local.apply(centre(px), centre(py));
    final rightGap = point.y - k * (point.x - half) * (point.x - half);
    final leftGap = point.y - k * (point.x + half) * (point.x + half);
    final inRight = opensPositive ? rightGap >= 0 : rightGap <= 0;
    final inLeft = opensPositive ? leftGap >= 0 : leftGap <= 0;
    final rightDistance = _parabolaDistance(k, half, local, point.x, point.y);
    final leftDistance = _parabolaDistance(k, -half, local, point.x, point.y);
    final rightSigned = inRight ? rightDistance : -rightDistance;
    final leftSigned = inLeft ? leftDistance : -leftDistance;
    final inside = !inRight && !inLeft;
    return (
      inside: inside,
      distance: -math.max(rightSigned, leftSigned),
    );
  }

  /// The distance from ([qx], [qy]) to the parabola `y = k * (x - apex)^2`, sampled at the panel's
  /// own cell pitch - the doc's "measured against the curve sampled at the panel's cell pitch".
  double _parabolaDistance(
    double k,
    double apex,
    RenderAffine local,
    double qx,
    double qy,
  ) {
    final scale = local.scale;
    final pitch = scale > 0 ? 1 / scale : 1.0;
    final span = math.max(width, height).toDouble() + 2;
    final count = math.min(96, (2 * span / pitch).ceil() + 2);
    final start = -span;
    var ax = start;
    var ay = k * (ax - apex) * (ax - apex);
    var nearest = double.infinity;
    for (var i = 1; i <= count; i++) {
      final bx = start + i * pitch;
      final by = k * (bx - apex) * (bx - apex);
      final distance = _segmentDistance(ax, ay, bx, by, qx, qy);
      if (distance < nearest) nearest = distance;
      ax = bx;
      ay = by;
    }
    return nearest.isFinite ? nearest : 0;
  }

  void _maskPoints(RenderInstruction instruction) {
    final mode = instruction.maskMode ?? RenderMaskMode.replace;
    if (mode == RenderMaskMode.invert) {
      for (var i = 0; i < coverage.length; i++) {
        coverage[i] = 255 - coverage[i];
      }
      return;
    }
    final named = instruction.cells;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        var covered = false;
        for (final cell in named) {
          if (cell.row == y && cell.column == x) {
            covered = true;
            break;
          }
        }
        final at = y * width + x;
        coverage[at] = _combine(coverage[at], covered ? 255 : 0, mode);
      }
    }
  }

  void _maskNoise(RenderInstruction instruction) {
    final mode = instruction.maskMode ?? RenderMaskMode.replace;
    if (mode == RenderMaskMode.invert) {
      for (var i = 0; i < coverage.length; i++) {
        coverage[i] = 255 - coverage[i];
      }
      return;
    }
    final kind = instruction.word(1) & 0xFF;
    final seed = instruction.word(2);
    final threshold = instruction.fixed(3);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final field = _noiseField(x, y, kind, seed);
        final at = y * width + x;
        coverage[at] = _combine(
          coverage[at],
          field >= threshold ? 255 : 0,
          mode,
        );
      }
    }
  }

  void _maskOutline(RenderInstruction instruction) {
    final mode = instruction.maskMode ?? RenderMaskMode.replace;
    if (mode == RenderMaskMode.invert) {
      for (var i = 0; i < coverage.length; i++) {
        coverage[i] = 255 - coverage[i];
      }
      return;
    }
    final local = transform.inverse();
    if (local == null) return;
    final width_ = instruction.fixed(1);
    final half = width_ / 2;
    final localHalf = local.scale > 0 ? half / local.scale : half;
    final shape = lastShape;
    // No last shape, or a width of zero, is an empty band - which combines as any empty shape
    // does, so `Replace` leaves nothing and `Add` leaves the mask alone.
    final bandExists = shape != null && width_ > 0;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final point = local.apply(centre(x), centre(y));
        var covered = false;
        if (bandExists) {
          covered = _nearShapeBoundary(shape, point.x, point.y, localHalf);
        }
        final at = y * width + x;
        coverage[at] = _combine(coverage[at], covered ? 255 : 0, mode);
      }
    }
  }

  /// Whether ([qx], [qy]) lies within [half] of [shape]'s boundary, in the shape's own units.
  ///
  /// The band uses the square metric the doc asks for ("square ends, and a filled square at each
  /// vertex"), so a join leaves a square rather than a disc.
  bool _nearShapeBoundary(
    RenderInstruction shape,
    double qx,
    double qy,
    double half,
  ) {
    switch (shape.op) {
      case RenderOp.rect:
        final halfX = shape.fixed(2) / 2;
        final halfY = shape.fixed(3) / 2;
        final absX = qx.abs();
        final absY = qy.abs();
        final nearSides =
            (absX - halfX).abs() <= half && absY <= halfY + half;
        final nearEnds =
            (absY - halfY).abs() <= half && absX <= halfX + half;
        return nearSides || nearEnds;
      case RenderOp.ellipse:
        final rx = shape.fixed(2);
        final ry = shape.fixed(3);
        if (rx <= 0 || ry <= 0) return false;
        final radius = math.sqrt(
          (qx / rx) * (qx / rx) + (qy / ry) * (qy / ry),
        );
        return ((1 - radius) * math.min(rx, ry)).abs() <= half;
      case RenderOp.poly:
        final points = shape.polygon;
        if (points.length < 2) return false;
        var nearest = double.infinity;
        for (var i = 0; i < points.length; i++) {
          final a = points[i];
          final b = points[(i + 1) % points.length];
          final distance = _squareDistance(a.x, a.y, b.x, b.y, qx, qy);
          if (distance < nearest) nearest = distance;
        }
        return nearest <= half;
      case RenderOp.curve:
        final chords = _chainChords(shape);
        if (chords.isEmpty) return false;
        var nearest = double.infinity;
        for (final chord in chords) {
          final distance = _squareDistance(
            chord.ax,
            chord.ay,
            chord.bx,
            chord.by,
            qx,
            qy,
          );
          if (distance < nearest) nearest = distance;
        }
        return nearest <= half;
      default:
        return false;
    }
  }

  /// Writes [shape]'s coverage over the whole panel, combining it with [mode].
  void _combineShape(
    int mode,
    ({bool inside, double distance}) Function(int x, int y) shape,
    double edge,
  ) {
    final scale = transform.scale;
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final value = shape(x, y);
        final coverage_ = _shapeCoverage(
          value.inside,
          value.distance * scale,
          edge,
        );
        final at = y * width + x;
        coverage[at] = _combine(coverage[at], coverage_, mode);
      }
    }
  }

  // ---- colouring -------------------------------------------------------------------------

  void _paint(int colour, bool Function(int x, int y) where) {
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (!where(x, y)) continue;
        _blend((y * width + x) * 4, colour, coverage[y * width + x]);
      }
    }
  }

  void _paintRamp(RenderInstruction instruction, {required bool radial}) {
    final local = transform.inverse();
    if (local == null) return;
    final colourA = instruction.word(0);
    final colourB = instruction.word(1);
    final extent = instruction.fixed(2);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final point = local.apply(centre(x), centre(y));
        final along = radial
            ? math.sqrt(point.x * point.x + point.y * point.y)
            : point.x;
        final t = _rampPosition(along, extent);
        _blend(
          (y * width + x) * 4,
          _rampColour(colourA, colourB, t),
          coverage[y * width + x],
        );
      }
    }
  }

  /// Source-over, exactly as the doc states it.
  void _blend(int at, int colour, int cov) {
    final alpha = (((colour >> 24) & 0xFF) * cov + 127) ~/ 255;
    final inverse = 255 - alpha;
    for (var channel = 0; channel < 3; channel++) {
      final source = (colour >> (8 * channel)) & 0xFF;
      rgba[at + channel] =
          (source * alpha + rgba[at + channel] * inverse + 127) ~/ 255;
    }
    rgba[at + 3] = alpha + (rgba[at + 3] * inverse + 127) ~/ 255;
  }

  // ---- geometry helpers ------------------------------------------------------------------

  /// A `Curve`'s chords: every quadratic segment flattened into eight straight pieces.
  ///
  /// A segment starts at a point; when the point AFTER it is marked `kind = 1` that one is the
  /// segment's control point and the segment ends at the point after it (`Render.md`: "`kind = 1`
  /// marking a control point for the next"), which is the walk the firmware's `RenderCurveLoad`
  /// performs.
  List<({double ax, double ay, double bx, double by})> _chainChords(
    RenderInstruction instruction,
  ) {
    final points = instruction.chain;
    if (points.length < 2) return const [];
    final chords = <({double ax, double ay, double bx, double by})>[];
    var i = 0;
    while (i + 1 < points.length) {
      final start = points[i];
      final quadratic = points[i + 1].kind == 1 && i + 2 < points.length;
      if (quadratic) {
        final control = points[i + 1];
        final end = points[i + 2];
        var ax = start.x;
        var ay = start.y;
        for (var step = 1; step <= 8; step++) {
          final t = step / 8;
          final px = start.x + (control.x - start.x) * t;
          final py = start.y + (control.y - start.y) * t;
          final qx = control.x + (end.x - control.x) * t;
          final qy = control.y + (end.y - control.y) * t;
          final bx = px + (qx - px) * t;
          final by = py + (qy - py) * t;
          chords.add((ax: ax, ay: ay, bx: bx, by: by));
          ax = bx;
          ay = by;
        }
        i += 2;
      } else {
        final end = points[i + 1];
        chords.add((ax: start.x, ay: start.y, bx: end.x, by: end.y));
        i += 1;
      }
    }
    return chords;
  }

  static double _segmentDistance(
    double ax,
    double ay,
    double bx,
    double by,
    double px,
    double py,
  ) {
    final ex = bx - ax;
    final ey = by - ay;
    final lengthSq = ex * ex + ey * ey;
    if (lengthSq == 0) {
      final dx = px - ax;
      final dy = py - ay;
      return math.sqrt(dx * dx + dy * dy);
    }
    var t = ((px - ax) * ex + (py - ay) * ey) / lengthSq;
    if (t < 0) t = 0;
    if (t > 1) t = 1;
    final dx = px - (ax + t * ex);
    final dy = py - (ay + t * ey);
    return math.sqrt(dx * dx + dy * dy);
  }

  /// The square metric: the larger of the distance off the segment's line and the distance past
  /// either end.
  static double _squareDistance(
    double ax,
    double ay,
    double bx,
    double by,
    double px,
    double py,
  ) {
    final ex = bx - ax;
    final ey = by - ay;
    final length = math.sqrt(ex * ex + ey * ey);
    if (length == 0) {
      final dx = px - ax;
      final dy = py - ay;
      return math.sqrt(dx * dx + dy * dy);
    }
    final perpendicular = ((ex * (py - ay) - ey * (px - ax)) / length).abs();
    final along = ((px - ax) * ex + (py - ay) * ey) / length;
    var overhang = 0.0;
    if (along < 0) {
      overhang = -along;
    } else if (along > length) {
      overhang = along - length;
    }
    return math.max(perpendicular, overhang);
  }
}

/// `cov = clamp(255 * d / edge)`, with `d` the signed distance to the boundary - so the ramp runs
/// inward from the edge and a pixel exactly on it is half covered. `edge = 0` is a hard step at the
/// pixel centre.
int _shapeCoverage(bool inside, double distance, double edge) {
  if (edge <= 0) return inside ? 255 : 0;
  if (distance <= 0) return 0;
  if (distance >= edge) return 255;
  return (255 * distance / edge).round();
}

/// How a shape combines with the mask (`Render.md`'s mask-operation table). A mode outside the six
/// is taken as `Replace`, which is what keeps the picture defined.
int _combine(int dest, int shape, int mode) => switch (mode) {
  RenderMaskMode.add => math.min(255, dest + shape),
  RenderMaskMode.cut => dest > shape ? dest - shape : 0,
  RenderMaskMode.xor => (dest - shape).abs(),
  RenderMaskMode.intersect => math.min(dest, shape),
  _ => shape,
};

/// 0..255 from a position along a ramp's extent, clamped at both ends - beyond the extent the far
/// colour holds.
int _rampPosition(double along, double extent) {
  if (extent <= 0) return 255;
  final scaled = (along / extent) * 255;
  if (scaled <= 0) return 0;
  if (scaled >= 255) return 255;
  return scaled.round();
}

int _rampColour(int colourA, int colourB, int t) {
  final inverse = 255 - t;
  var out = 0;
  for (var channel = 0; channel < 4; channel++) {
    final a = (colourA >> (8 * channel)) & 0xFF;
    final b = (colourB >> (8 * channel)) & 0xFF;
    final value = (a * inverse + b * t + 127) ~/ 255;
    out |= (value & 0xFF) << (8 * channel);
  }
  return out;
}

/// A 32-bit integer mix (`firmware/src/Render/RenderExec.h` `RenderNoiseHash`), reduced modulo 255
/// so a threshold of 0 covers the whole panel and 255 covers none of it.
int _noiseHash(int x, int y, int seed) {
  const mask = 0xFFFFFFFF;
  var h =
      ((x * 0x9E3779B1) & mask) ^
      (((y + 0x85EBCA77) * 0x165667B1) & mask) ^
      ((seed * 0xC2B2AE3D) & mask);
  h &= mask;
  h ^= h >> 15;
  h = (h * 0x2C1B3C6D) & mask;
  h ^= h >> 12;
  h = (h * 0x297A2D39) & mask;
  h ^= h >> 15;
  return h % 255;
}

int _noiseValue(int x, int y, int seed, int pitch) {
  final i = x ~/ pitch;
  final j = y ~/ pitch;
  final fx = ((x % pitch) * 256) ~/ pitch;
  final fy = ((y % pitch) * 256) ~/ pitch;
  final v00 = _noiseHash(i, j, seed);
  final v10 = _noiseHash(i + 1, j, seed);
  final v01 = _noiseHash(i, j + 1, seed);
  final v11 = _noiseHash(i + 1, j + 1, seed);
  final near = (v00 * (256 - fx) + v10 * fx) >> 8;
  final far = (v01 * (256 - fx) + v11 * fx) >> 8;
  return (near * (256 - fy) + far * fy) >> 8;
}

/// `White` is the hash itself, `Value` the interpolated lattice, `Fbm` two octaves of it.
int _noiseField(int x, int y, int kind, int seed) {
  if (kind == 1) return _noiseValue(x, y, seed, 4);
  if (kind == 2) {
    final coarse = _noiseValue(x, y, seed, 4);
    final fine = _noiseValue(x, y, seed ^ 0x9E3779B9, 2);
    return (2 * coarse + fine) ~/ 3;
  }
  return _noiseHash(x, y, seed);
}
