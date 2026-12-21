/// A render buffer as what it is: a list of instructions
/// (`Docs/Services/Render.md` "Instruction Format" and "Initialisation").
///
/// The walk is the renderer's own - `4 + 4 * operandWords`, advancing by a count the header has
/// just stated - and it produces the same two facts the device's decoder produces: the instructions
/// in buffer order, and the handle table sorted by handle, which is the order execution walks. A
/// buffer that breaks one of the doc's rules is refused HERE, by name and with the instruction it
/// was on, because the alternative is a page that shows half a stack as if it were the stack.
///
/// The operand words are decoded once, into [RenderOperand]s that carry their MEANING: a mask
/// mode as its word, a colour as its channels, a cell as a row and a column, a matrix as its six
/// numbers with the translation called out. Both the instruction view and the app's rasteriser read
/// those same bytes through this type, so what is listed and what is drawn cannot disagree.
library;

import 'render_file.dart' show renderMaxBytes;

/// The opcode set of the doc's "Operations", in its own order.
enum RenderOp {
  nop(0x00, 'Nop', 0),
  transform(0x01, 'Transform', 6),
  resetTransform(0x02, 'ResetTransform', 0),
  resetMask(0x10, 'ResetMask', 0),
  rect(0x11, 'Rect', 4),
  ellipse(0x12, 'Ellipse', 4),
  poly(0x13, 'Poly', null),
  outline(0x14, 'Outline', 2),
  points(0x15, 'Points', null),
  noise(0x16, 'Noise', 4),
  halfPlane(0x17, 'HalfPlane', 2),
  parabola(0x18, 'Parabola', 3),
  dualParabola(0x19, 'DualParabola', 4),
  curve(0x1a, 'Curve', null),
  fill(0x20, 'Fill', 1),
  blendLinear(0x21, 'BlendLinear', 3),
  blendRadial(0x22, 'BlendRadial', 3);

  const RenderOp(this.code, this.name, this.words);

  /// The opcode byte.
  final int code;

  /// The name the doc's tables give it, which is also the name the instruction view prints.
  final String name;

  /// How many operand words the opcode states, or null when the instruction's own count carries
  /// its element count (`Poly`'s points, `Points`' cells, `Curve`'s points).
  final int? words;

  static RenderOp? byCode(int code) {
    for (final op in values) {
      if (op.code == code) return op;
    }
    return null;
  }

  /// A mask instruction combines a shape with the current mask; `Outline`, `Points`, `Noise` and
  /// the splitters are the rest of the category, and all of them carry a mode word first.
  bool get isMask => this != nop && this != transform && this != resetTransform;

  /// A colouring op blends onto the buffer; the transform supplies its orientation.
  bool get isColour =>
      this == fill || this == blendLinear || this == blendRadial;
}

/// The mask operations, in the doc's table order (`Render.md` "Operations").
abstract final class RenderMaskMode {
  static const int replace = 0;
  static const int add = 1;
  static const int cut = 2;
  static const int xor = 3;
  static const int intersect = 4;
  static const int invert = 5;

  /// The mode's word, or the number itself when it is not one of the six - which is what the
  /// renderer does with an out-of-range mode (it takes it as `Replace`), stated here rather than
  /// hidden behind a word the doc does not have.
  static String name(int code) => switch (code) {
    replace => 'Replace',
    add => 'Add',
    cut => 'Cut',
    xor => 'Xor',
    intersect => 'Intersect',
    invert => 'Invert',
    _ => 'mode $code',
  };

  /// The six words, for a picker.
  static const List<String> names = [
    'Replace',
    'Add',
    'Cut',
    'Xor',
    'Intersect',
    'Invert',
  ];
}

/// What an operand word means, so a view can print it as itself rather than as a packed number.
enum RenderOperandKind {
  /// A mask operation (`Replace`, `Add`, ...).
  maskMode,

  /// A width measured in cells (a mask's edge, `Outline`'s width, a ramp's extent).
  cells,

  /// A coordinate or radius in the instruction's own space, Q16.16.
  distance,

  /// One cell, as a row (high byte) and a column (low byte).
  cell,

  /// An RGBA8888 colour.
  colour,

  /// One of a `Transform`'s six matrix cells.
  matrixCell,

  /// A count or an identity (a point count, a noise kind, a seed), printed as a whole number.
  word,

  /// A noise threshold, Q16.16 on the field's 0..255 scale.
  threshold,
}

/// One operand word, decoded into its meaning.
class RenderOperand {
  /// The doc's own name for the operand (`mode`, `edge`, `w`, `h`, `colour A`, `x`, `y`, ...).
  final String label;

  /// The word as the instruction carries it.
  final int raw;

  final RenderOperandKind kind;

  /// The value as a person reads it (`Replace`, `1.5`, `(3, 5)`, `R 20, G 178, B 255, A 255`).
  final String text;

  /// The colour word, when this operand is one.
  final int? colour;

  /// The cell's row and column, when this operand is one.
  final int? row;
  final int? column;

  const RenderOperand(
    this.label,
    this.raw,
    this.kind,
    this.text, {
    this.colour,
    this.row,
    this.column,
  });
}

/// One instruction: its identity, its place in the buffer, and its operands with meaning.
class RenderInstruction {
  /// The identity the device assigned. Never zero, never reused.
  final int handle;

  final RenderOp op;

  /// Where the instruction begins in the buffer.
  final int offset;

  /// The operand words exactly as they travel, in order.
  final List<int> words;

  /// The operands decoded into their meanings, in the same order as [words].
  final List<RenderOperand> operands;

  const RenderInstruction({
    required this.handle,
    required this.op,
    required this.offset,
    required this.words,
    required this.operands,
  });

  /// `4 + 4 * operandWords`.
  int get length => renderInstructionMin + 4 * words.length;

  /// Byte [at] of the instruction's own bytes - the header first, then the operands. What a
  /// `Write` of one word addresses is `offset + 4 + 4 * wordIndex`, which is [wordOffset].
  int wordOffset(int wordIndex) => offset + renderInstructionMin + 4 * wordIndex;

  /// The word at [index] as a signed Q16.16 value.
  double fixed(int index) => index >= 0 && index < words.length
      ? (words[index].toSigned(32)) / 65536
      : 0;

  /// The word at [index] as a signed whole number.
  int signed(int index) => index >= 0 && index < words.length
      ? words[index].toSigned(32)
      : 0;

  /// The word at [index] as an unsigned whole number, which is what a cell, a mode and a colour
  /// are.
  int word(int index) => index >= 0 && index < words.length ? words[index] : 0;

  /// The mask operation this instruction applies, for the instructions that carry one.
  int? get maskMode => op.isMask && words.isNotEmpty ? words[0] & 0xFF : null;

  /// The mask's own edge width, in cells - `Rect`, `Ellipse`, `Poly`, `HalfPlane`, `Parabola`,
  /// `DualParabola`, `Curve`. `Outline`'s second word is a width, and `Noise` has no edge.
  double get edge => switch (op) {
    RenderOp.rect ||
    RenderOp.ellipse ||
    RenderOp.poly ||
    RenderOp.halfPlane ||
    RenderOp.parabola ||
    RenderOp.dualParabola ||
    RenderOp.curve => fixed(1),
    _ => 0,
  };

  /// A `Points` instruction's cells, in the order the instruction names them.
  List<({int row, int column})> get cells => [
    for (var i = 1; i < words.length; i++)
      (row: (words[i] >> 8) & 0xFF, column: words[i] & 0xFF),
  ];

  /// A `Poly`'s points, in the shape's own units.
  List<({double x, double y})> get polygon => [
    for (var i = 2; i + 1 < words.length; i += 2)
      (x: fixed(i), y: fixed(i + 1)),
  ];

  /// A `Curve`'s points, each with its kind: 1 marks the control point of the segment after it.
  List<({double x, double y, int kind})> get chain => [
    for (var i = 2; i + 2 < words.length; i += 3)
      (x: fixed(i), y: fixed(i + 1), kind: words[i + 2] & 0xFF),
  ];

  /// A `Transform`'s six cells, row-major: `a b tx / c d ty`.
  List<double> get matrix => [for (var i = 0; i < 6; i++) fixed(i)];

  /// The instruction in one line: `Transform (handle 32)`.
  String get summary => '${op.name} (handle $handle)';
}

/// Why a buffer is not a stack, in the decoder's own terms (`Render.md` "Initialisation": a load is
/// refused by name).
class RenderStackFault {
  /// The rule that was broken, named the way the firmware's `RenderRefusal` names it.
  final String name;

  /// What is wrong, in words, with the numbers the buffer itself states.
  final String text;

  /// The byte offset of the instruction (the buffer's own offset for a length fault).
  final int offset;

  /// Which instruction, counted from zero, or -1 when the fault is about the buffer as a whole.
  final int index;

  const RenderStackFault({
    required this.name,
    required this.text,
    this.offset = 0,
    this.index = -1,
  });

  /// The one sentence a page shows: which instruction, where, and why.
  String get sentence => index < 0
      ? '$name at byte $offset: $text'
      : '$name at instruction $index (byte $offset): $text';
}

/// A decoded buffer: its instructions in buffer order, the handle table in handle order, or the
/// fault that stopped the decode.
class RenderStack {
  /// The bytes the stack was decoded from.
  final List<int> bytes;

  /// The instructions in the order the buffer carries them.
  final List<RenderInstruction> instructions;

  /// The same instructions sorted by handle - the table execution walks, which is derived here
  /// exactly as the device derives it at load.
  final List<RenderInstruction> table;

  /// Why this is not a stack, or null.
  final RenderStackFault? fault;

  const RenderStack({
    required this.bytes,
    this.instructions = const [],
    this.table = const [],
    this.fault,
  });

  bool get ok => fault == null;

  bool get isEmpty => instructions.isEmpty;

  /// The instruction with [handle], or null.
  RenderInstruction? byHandle(int handle) {
    for (final instruction in table) {
      if (instruction.handle == handle) return instruction;
    }
    return null;
  }

  /// Decodes [bytes] into a stack, or refuses it by name.
  ///
  /// The rules are the doc's load refusals, in the firmware's order: an unknown opcode, an operand
  /// count that disagrees with its opcode, an instruction that would run past the end, handle 0,
  /// an edge wider than `RenderMaxEdge`, a curve whose last point is a control point, and two
  /// instructions sharing a handle. A trailing run shorter than a header is an overrun, never a
  /// dropped fragment: a hole in a stack is not a stack.
  static RenderStack decode(List<int> bytes) {
    if (bytes.length > renderMaxBytes) {
      return RenderStack(
        bytes: bytes,
        fault: RenderStackFault(
          name: 'BufferTooLong',
          text:
              'the buffer is ${bytes.length} bytes, past the '
              '$renderMaxBytes-byte ceiling',
        ),
      );
    }
    final instructions = <RenderInstruction>[];
    final seen = <int>{};
    var at = 0;
    while (at < bytes.length) {
      final index = instructions.length;
      if (bytes.length - at < renderInstructionMin) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'Overrun',
            text:
                'an instruction needs $renderInstructionMin bytes and '
                '${bytes.length - at} are left',
            offset: at,
            index: index,
          ),
        );
      }
      final code = bytes[at];
      final words = bytes[at + 1];
      final handle = bytes[at + 2] | (bytes[at + 3] << 8);
      final op = RenderOp.byCode(code);
      if (op == null) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'UnknownOpcode',
            text: 'the opcode 0x${code.toRadixString(16).padLeft(2, '0')} '
                'is not one the render service describes',
            offset: at,
            index: index,
          ),
        );
      }
      final length = renderInstructionMin + 4 * words;
      final stated = op.words;
      if (stated != null && words != stated) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'OperandCount',
            text:
                '${op.name} carries $stated operand word(s), the header says '
                '$words',
            offset: at,
            index: index,
          ),
        );
      }
      if (words > 0 && !_variableCountValid(op, words)) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'OperandCount',
            text: _variableCountReason(op, words),
            offset: at,
            index: index,
          ),
        );
      }
      if (at + length > bytes.length) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'Overrun',
            text:
                '${op.name} needs $length bytes and the buffer ends '
                '${at + length - bytes.length} byte(s) short',
            offset: at,
            index: index,
          ),
        );
      }
      if (handle == 0) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'HandleZero',
            text: 'an instruction carries handle 0, which is never a valid '
                'instruction',
            offset: at,
            index: index,
          ),
        );
      }
      final operands = <int>[
        for (var i = 0; i < words; i++) _word(bytes, at + renderInstructionMin + 4 * i),
      ];
      if (_carriesEdge(op) && operands.length > 1) {
        final edge = operands[1].toSigned(32) / 65536;
        if (edge > renderMaxEdge) {
          return RenderStack(
            bytes: bytes,
            fault: RenderStackFault(
              name: 'EdgeTooWide',
              text:
                  'the mask edge is ${_fixed(edge)} cells, past the '
                  '$renderMaxEdge-cell ceiling',
              offset: at,
              index: index,
            ),
          );
        }
      }
      if (op == RenderOp.curve && operands.length >= 5) {
        // The last point's kind: `kind = 1` says "the control point of the segment that follows",
        // and the last point has no segment after it.
        final lastKind = (operands[operands.length - 1] & 0xFF);
        if ((operands.length - 2) % 3 == 0 && lastKind == 1) {
          return RenderStack(
            bytes: bytes,
            fault: RenderStackFault(
              name: 'OperandCount',
              text: 'the chain\'s last point is a control point, so its last '
                  'segment has no end',
              offset: at,
              index: index,
            ),
          );
        }
      }
      if (!seen.add(handle)) {
        return RenderStack(
          bytes: bytes,
          fault: RenderStackFault(
            name: 'DuplicateHandle',
            text: 'handle $handle is carried by a second instruction',
            offset: at,
            index: index,
          ),
        );
      }
      instructions.add(
        RenderInstruction(
          handle: handle,
          op: op,
          offset: at,
          words: operands,
          operands: renderOperands(op, operands),
        ),
      );
      at += length;
    }
    final table = [...instructions]
      ..sort((a, b) => a.handle.compareTo(b.handle));
    return RenderStack(bytes: bytes, instructions: instructions, table: table);
  }

  /// This stack with [bytes] as its buffer, for an edit that changed one word in place: the
  /// caller supplies the new bytes and the page re-decodes rather than patching a list by hand.
  RenderStack redecoded(List<int> bytes) => decode(bytes);
}

/// The instruction min size: a header is this many bytes, and its operands follow.
const int renderInstructionMin = 4;

/// `RenderMaxEdge` (`Render.md` "Limits"): a mask edge is at most this many cells.
const int renderMaxEdge = 4;

int _word(List<int> bytes, int at) =>
    bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16) | (bytes[at + 3] << 24);

bool _carriesEdge(RenderOp op) => switch (op) {
  RenderOp.rect ||
  RenderOp.ellipse ||
  RenderOp.poly ||
  RenderOp.halfPlane ||
  RenderOp.parabola ||
  RenderOp.dualParabola ||
  RenderOp.curve => true,
  _ => false,
};

/// Whether a variable opcode's declared count is a whole number of its elements.
bool _variableCountValid(RenderOp op, int words) => switch (op) {
  RenderOp.poly => words >= 8 && (words - 2) % 2 == 0,
  RenderOp.points => words >= 1,
  RenderOp.curve => words >= 5 && (words - 2) % 3 == 0,
  _ => true,
};

String _variableCountReason(RenderOp op, int words) => switch (op) {
  RenderOp.poly => '$words operand word(s) are not a whole number of points '
      '(mode, edge, then two words per point, three points or more)',
  RenderOp.curve => '$words operand word(s) are not a whole number of points '
      '(mode, edge, then three words per point)',
  _ => '$words operand word(s) do not fit ${op.name}',
};

/// The operands of [op] with their meaning, in the order the instruction carries them.
///
/// One builder for every reader: the instruction view prints these, and the rasteriser takes the
/// same instruction's [RenderInstruction] accessors, so a listing and a picture come from one
/// decode.
List<RenderOperand> renderOperands(RenderOp op, List<int> words) {
  final out = <RenderOperand>[];
  void add(
    String label,
    int index,
    RenderOperandKind kind,
    String text, {
    int? colour,
    int? row,
    int? column,
  }) {
    if (index >= words.length) return;
    out.add(
      RenderOperand(
        label,
        words[index],
        kind,
        text,
        colour: colour,
        row: row,
        column: column,
      ),
    );
  }

  void mode() => add(
    'mode',
    0,
    RenderOperandKind.maskMode,
    RenderMaskMode.name(words[0] & 0xFF),
  );
  void edge() =>
      add('edge', 1, RenderOperandKind.cells, _fixed(words[1].toSigned(32) / 65536));
  void cells(int index, String label) =>
      add(label, index, RenderOperandKind.cells, _fixed(words[index].toSigned(32) / 65536));
  void colour(int index, String label) {
    if (index >= words.length) return;
    final word = words[index];
    add(
      label,
      index,
      RenderOperandKind.colour,
      renderColourText(word),
      colour: word,
    );
  }

  switch (op) {
    case RenderOp.nop:
    case RenderOp.resetTransform:
    case RenderOp.resetMask:
      break;
    case RenderOp.transform:
      final labels = ['m00', 'm01', 'tx', 'm10', 'm11', 'ty'];
      for (var i = 0; i < 6 && i < words.length; i++) {
        add(
          labels[i],
          i,
          RenderOperandKind.matrixCell,
          _fixed(words[i].toSigned(32) / 65536),
        );
      }
    case RenderOp.rect:
      mode();
      edge();
      cells(2, 'width');
      cells(3, 'height');
    case RenderOp.ellipse:
      mode();
      edge();
      cells(2, 'radius x');
      cells(3, 'radius y');
    case RenderOp.poly:
      mode();
      edge();
      for (var i = 2; i + 1 < words.length; i += 2) {
        add(
          'point ${(i - 2) ~/ 2 + 1}',
          i,
          RenderOperandKind.distance,
          '(${_fixed(words[i].toSigned(32) / 65536)}, '
              '${_fixed(words[i + 1].toSigned(32) / 65536)})',
        );
      }
    case RenderOp.outline:
      mode();
      cells(1, 'width');
    case RenderOp.points:
      mode();
      for (var i = 1; i < words.length; i++) {
        final row = (words[i] >> 8) & 0xFF;
        final column = words[i] & 0xFF;
        add(
          'cell $i',
          i,
          RenderOperandKind.cell,
          '($column, $row)',
          row: row,
          column: column,
        );
      }
    case RenderOp.noise:
      mode();
      add('kind', 1, RenderOperandKind.word, _noiseKindName(words[1] & 0xFF));
      add('seed', 2, RenderOperandKind.word, '${words[2]}');
      add(
        'threshold',
        3,
        RenderOperandKind.threshold,
        _fixed(words[3].toSigned(32) / 65536),
      );
    case RenderOp.halfPlane:
      mode();
      edge();
    case RenderOp.parabola:
      mode();
      edge();
      cells(2, 'curvature k');
    case RenderOp.dualParabola:
      mode();
      edge();
      cells(2, 'curvature k');
      cells(3, 'separation');
    case RenderOp.curve:
      mode();
      edge();
      for (var i = 2; i + 2 < words.length; i += 3) {
        final kind = words[i + 2] & 0xFF;
        add(
          'point ${(i - 2) ~/ 3 + 1}',
          i,
          RenderOperandKind.distance,
          '(${_fixed(words[i].toSigned(32) / 65536)}, '
              '${_fixed(words[i + 1].toSigned(32) / 65536)})'
              '${kind == 1 ? ' control' : ''}',
        );
      }
    case RenderOp.fill:
      colour(0, 'colour');
    case RenderOp.blendLinear:
    case RenderOp.blendRadial:
      colour(0, 'colour A');
      colour(1, 'colour B');
      cells(2, 'extent');
  }
  return out;
}

/// The noise kind's name (`Render.md` "Noise kinds").
String _noiseKindName(int kind) => switch (kind) {
  0 => 'White',
  1 => 'Value',
  2 => 'Fbm',
  _ => 'kind $kind',
};

/// One colour word as its channels: `R 20, G 178, B 255, A 255`.
///
/// The wire word is `R | G << 8 | B << 16 | A << 24` - the same packing the script cells use
/// (`firmware/src/Render/RenderExec.h` `RenderColourChannel`) - so the text and the swatch read the
/// same bits.
String renderColourText(int word) =>
    'R ${word & 0xFF}, G ${(word >> 8) & 0xFF}, '
    'B ${(word >> 16) & 0xFF}, A ${(word >> 24) & 0xFF}';

/// A colour word as a Flutter-ready `0xAARRGGBB` value: the wire's packing turned around.
int renderColourArgb(int word) =>
    ((word >> 24) & 0xFF) << 24 |
    (word & 0xFF) << 16 |
    ((word >> 8) & 0xFF) << 8 |
    ((word >> 16) & 0xFF);

/// A Q16.16 value as text: a whole number when it is one, otherwise up to three decimals - the
/// shape the firmware's own refusal builder prints (`RenderText::PutFixed`), trimmed of trailing
/// zeros.
String _fixed(double value) {
  if (value == value.roundToDouble()) return '${value.toInt()}';
  var text = value.toStringAsFixed(3);
  while (text.endsWith('0')) {
    text = text.substring(0, text.length - 1);
  }
  return text;
}
