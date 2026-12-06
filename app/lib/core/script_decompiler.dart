/// A reverse conversion: a compiled v3 body back to the source text it was compiled from.
///
/// `Docs/Services/Script Language.md` is the whole definition of a program, and
/// `Docs/Services/Script.md` owns the file it compiles to. This module is the other direction of
/// the one compile door ([compileScriptText]): the image in, a document out - when the document
/// can be PROVEN to be the image's own program.
///
/// **The rule that makes it safe: correctness is measured, not argued.** A text is only offered
/// when compiling it reproduces the identical body - the same length and the same sha256 - and the
/// verdict names the first instruction where a candidate that did not match diverges
/// ([ScriptDecompile.firstDivergence]). A refusal is always better than a text that compiles into
/// a different script.
///
/// Two doors are measured, because they answer two different questions:
///
///  * **the lowering** (`optimize: false`) - what the text itself states. This is the answer a
///    body compiled before an optimisation pass existed can match, and it is the primary one: the
///    passes in `script_optimizer.dart` are proven behaviour-preserving rewrites, so an image that
///    predates one of them cannot be reproduced through the optimising door by ANY text. Measured:
///    the xmas `SCR_001` body lowers byte-identically, while the optimising door folds its two
///    `-k3` negations into pooled constants (124 -> 122 instructions).
///  * **the optimising door** (`optimize: true`, what the editor's Save runs) - reported as
///    [ScriptDecompile.optimizedSha256] so a caller knows exactly what a re-save of the recovered
///    text would write.
///
/// Nothing here writes anything: no device, no storage, no source store. Bytes in, a document and
/// a verdict out.
///
/// What is recovered, in the order the card states it:
///
///  1. **Bindings, exactly** - the description block's alias records are the names, and the link
///     table's `BlockInfo`/length is the address. An alias the block names becomes `name :=
///     @Block.Field`; a record with an empty name becomes the inline store the language writes for
///     it (`@Block.Field = value`), so the block comes back byte for byte.
///  2. **Cells and constants** - the cell space becomes `number`/`vector<n>` declarations at the
///     offsets the body uses (`c0`, `c1`, `c2` for a 7-cell run, ...), and every data word becomes
///     a `const number` in the data section's own order, so a `PushConst` names the same word at
///     the same offset. A run of cells a container access covers is ONE `vector<n>` declaration,
///     never seven scalars.
///  3. **Straight-line code** - one statement per instruction cluster, postfix to infix, stores and
///     loads as assignments.
///  4. **Branches** - an `If` whose body ends in a `Jump` past its target is `if (...) : ... else:
///     ...`; an `If` whose target follows its body is `if (...) : ...`. A `While` whose exit is its
///     target and whose last instructions are the compiler's own `Yield`/`Jump` back edge is a
///     `while (...) :` loop.
///  5. **What cannot be recovered is not invented** - an instruction the language cannot state
///     (`CallLib`, `WaitUntil`, `Transform`, `Copy`, a local function's body) names the offset and
///     offers no text. So does an image whose round trip does not hold.
library;

import 'script_compiler.dart';
import 'name_fold.dart';
import 'render_dict.dart' show renderDictKeyNames, isRenderDictType;
import 'script_description.dart';
import 'script_disassembler.dart';
import 'script_draft.dart' show ScriptFieldBinding;
import 'script_emitter.dart' show ScriptEmitRefused;
import 'sha256.dart';
import 'types.dart' show DataType;

/// Which compile reproduced the body.
enum ScriptDecompileDoor {
  /// The text's own lowering (`optimize: false`): the program the text states.
  lowering('the text\'s lowering'),

  /// The optimising door (`optimize: true`): what the editor's Save writes.
  optimized('the optimising compile');

  const ScriptDecompileDoor(this.label);

  final String label;
}

/// Why a body was not turned into text, and where the trouble is.
///
/// A refusal is a verdict, not an exception: the caller shows it and writes nothing. [name] is the
/// stable `SCRIPT_DECOMPILE_*` code; [instruction] and [byteOffset] place the instruction the
/// refusal is about inside the image, and are null when the refusal is about the file as a whole.
class ScriptDecompileRefusal {
  const ScriptDecompileRefusal({
    required this.name,
    required this.message,
    this.instruction,
    this.byteOffset,
  });

  /// The image is not a v3 body this decoder can lay out: a truncation, a part past the end of the
  /// file, an unknown or retired opcode.
  static const String decode = 'SCRIPT_DECOMPILE_DECODE';

  /// An instruction or a control shape the language cannot state. Never guessed.
  static const String unsupported = 'SCRIPT_DECOMPILE_UNSUPPORTED';

  /// The text compiled, and the image it produced is not this body.
  static const String roundTrip = 'SCRIPT_DECOMPILE_ROUND_TRIP';

  final String name;

  /// One sentence naming the thing and the offset.
  final String message;

  /// Instruction index inside the body, 0-based, when the refusal is about one.
  final int? instruction;

  /// The instruction's byte offset in the image, when [instruction] is set.
  final int? byteOffset;

  /// The refusal as the app writes it: `NAME (instruction N at byte B): sentence`.
  String get text {
    final at = instruction == null
        ? ''
        : ' (instruction $instruction at byte ${byteOffset ?? 0})';
    return '$name$at: $message';
  }

  @override
  String toString() => text;
}

/// What one measured compile of a candidate text did.
class ScriptRoundTrip {
  const ScriptRoundTrip({
    required this.matches,
    required this.compiledSha256,
    this.bodySha256 = '',
    this.firstDivergence,
    this.refusalText,
  });

  /// True when the compile produced the body's own bytes: the same length and the same sha256.
  final bool matches;

  /// The sha256 of the image the compile produced, or an empty string when it produced none.
  final String compiledSha256;

  /// The sha256 of the body that was asked for.
  final String bodySha256;

  /// The first instruction index where the compiled image and the body differ, when they do.
  final int? firstDivergence;

  /// Why the text did not compile at all, when it did not.
  final String? refusalText;
}

/// Verifies one candidate text against a body: parse, lower, prove, emit, and compare.
///
/// This is the gate itself, exposed so a caller (and a test) can ask the question without the
/// synthesis that produces candidates: a text that compiles to different bytes is refused, never
/// returned. [optimize] selects the door - see the library's own note on why both are measured.
///
/// The compile is the app's one text door, so a candidate is measured exactly as the editor's Save
/// would compile it.
ScriptRoundTrip verifyScriptRoundTrip({
  required List<int> image,
  required String text,
  Map<String, ScriptFieldBinding> fields = const {},
  int properties = 0,
  bool optimize = false,
}) {
  final bodySha256 = sha256Hex(image);
  final ScriptTextCompile outcome;
  try {
    outcome = compileScriptText(
      text,
      fields: fields,
      properties: properties,
      optimize: optimize,
    );
  } on ScriptCompileRefused catch (e) {
    return ScriptRoundTrip(
      matches: false,
      compiledSha256: '',
      bodySha256: bodySha256,
      refusalText: '${e.fault.name}: ${e.problem}',
    );
  } on ScriptEmitRefused catch (e) {
    return ScriptRoundTrip(
      matches: false,
      compiledSha256: '',
      bodySha256: bodySha256,
      refusalText: e.text,
    );
  }
  final compiled = outcome.compiled;
  if (compiled == null) {
    final first = outcome.errors.isEmpty ? null : outcome.errors.first.text;
    return ScriptRoundTrip(
      matches: false,
      compiledSha256: '',
      bodySha256: bodySha256,
      refusalText: first ?? 'the text produced no image',
    );
  }
  final got = compiled.image;
  final gotSha256 = sha256Hex(got);
  if (gotSha256 == bodySha256) {
    return ScriptRoundTrip(
      matches: true,
      compiledSha256: gotSha256,
      bodySha256: bodySha256,
    );
  }
  return ScriptRoundTrip(
    matches: false,
    compiledSha256: gotSha256,
    bodySha256: bodySha256,
    firstDivergence: firstDivergingInstruction(image, got),
  );
}

/// The first instruction index where [want] and [got] differ as instruction words, or null when
/// the two instruction streams are equal (the bytes then differ somewhere else, or the shorter
/// image ended inside the other).
///
/// A compiled image always decodes; the wanted body is decoded here too, so a divergence inside a
/// body this decoder cannot lay out is reported as the first index past what it could read rather
/// than as an exception out of a verdict.
int? firstDivergingInstruction(List<int> want, List<int> got) {
  List<ScriptInstruction>? a;
  List<ScriptInstruction>? b;
  try {
    a = ScriptDisassembler.disassemble(want).instructions;
  } on ScriptImageRefused {
    a = null;
  }
  try {
    b = ScriptDisassembler.disassemble(got).instructions;
  } on ScriptImageRefused {
    b = null;
  }
  if (a == null || b == null) return 0;
  final n = a.length < b.length ? a.length : b.length;
  for (var i = 0; i < n; i++) {
    if (a[i].opcodeWord != b[i].opcodeWord ||
        a[i].parameterWord != b[i].parameterWord) {
      return i;
    }
  }
  if (a.length != b.length) return n;
  return null;
}

/// A body read back: the text, the verdict that it reproduces the body, and what the optimising
/// door would write instead.
class ScriptDecompile {
  const ScriptDecompile({
    required this.bodyLength,
    required this.bodySha256,
    this.text,
    this.refusal,
    this.reproducedBy,
    this.reportedSha256,
    this.optimizedSha256,
    this.firstDivergence,
    this.notes = const [],
  });

  /// Bytes of the body the conversion was asked about.
  final int bodyLength;

  /// The body's sha256: what any offered text has to reproduce.
  final String bodySha256;

  /// The source document, or null when the conversion refused.
  final String? text;

  /// Why no text was offered. Null when one was.
  final ScriptDecompileRefusal? refusal;

  /// Which door reproduced the body, when one did.
  final ScriptDecompileDoor? reproducedBy;

  /// The sha256 the reproducing door produced: equal to [bodySha256] by construction.
  final String? reportedSha256;

  /// What the optimising door produces for the offered text, when that differs from the body.
  ///
  /// It is a rewrite the optimiser proves equivalent, never a different program: a caller that
  /// re-saves the text through the editor writes this image, and that is the honest thing to say
  /// rather than to hide.
  final String? optimizedSha256;

  /// The first instruction where the round trip diverged, when nothing reproduced the body.
  final int? firstDivergence;

  /// Facts the caller may want to show beside the text: a shape that was reconstructed flat, a
  /// name that had to fall back. Empty when there is nothing to say.
  final List<String> notes;

  /// True when a text is offered.
  bool get offered => text != null;

  /// `offered`/`refused` and the hash, in one line for a log or a page.
  String get summaryLine => offered
      ? 'offered ${text!.length} characters of source; '
            '$bodyLength B, sha256 $bodySha256 reproduced by ${reproducedBy!.label}'
      : 'refused: ${refusal!.text}';
}

/// Reads [image] and returns the source text that compiles back to it, or a refusal naming why
/// there is none.
///
/// The conversion is a pure function of the bytes: it reads no device, no file and no source store.
/// The body is measured twice (the text's lowering and the optimising door), and no text is
/// offered unless one of them reproduces it exactly.
///
/// [dictTypes] is the one fact the IMAGE does not carry: a dictionary field's dict type, by the
/// field's address (its `BlockInfo` with the key byte cleared). A caller that has the device's
/// metadata supplies it, and then a keyed access is written by the entry's NAME
/// (`@Block.Field.Size`, card t_74c7dd6f) instead of by its index. Without it the index is written:
/// still exact, because a key is part of the address, but not the spelling the contract prefers.
ScriptDecompile decompileScriptBody(
  List<int> image, {
  Map<int, int> dictTypes = const {},
}) {
  final bodySha256 = sha256Hex(image);
  ScriptDecompile refused(String name, String message,
          {int? instruction, int? byteOffset}) =>
      ScriptDecompile(
        bodyLength: image.length,
        bodySha256: bodySha256,
        refusal: ScriptDecompileRefusal(
          name: name,
          message: message,
          instruction: instruction,
          byteOffset: byteOffset,
        ),
      );

  if (image.length < 32) {
    return refused(
      ScriptDecompileRefusal.decode,
      'the file is ${image.length} B, and a script header alone is 32 B',
    );
  }
  final ScriptImageHeader header;
  try {
    header = ScriptDisassembler.readHeader(image);
  } on ScriptImageRefused catch (e) {
    return refused(ScriptDecompileRefusal.decode, e.text);
  }
  if (header.properties & ScriptImageProperties.encoding == 0) {
    return refused(
      ScriptDecompileRefusal.decode,
      'the header\'s Properties word is 0x${header.properties.toRadixString(16)}: bit 3 '
      '(Script.md:258) is clear, so this is the previous instruction format and not a v3 body',
    );
  }
  if (header.isFunctionLibrary) {
    return refused(
      ScriptDecompileRefusal.unsupported,
      'the body is a function library: it carries an entry table instead of a body, and the '
      'language states no library (Script Language.md:217)',
    );
  }

  final ScriptDisassembly disassembly;
  try {
    disassembly = ScriptDisassembler.disassemble(image);
  } on ScriptImageRefused catch (e) {
    return refused(
      ScriptDecompileRefusal.decode,
      '${e.text} The body is short of the words its header declares, so its instructions cannot '
      'be read and nothing is reconstructed',
    );
  }
  if (disassembly.problems.isNotEmpty) {
    final bad = disassembly.instructions
        .where((i) => i.problem != null)
        .toList();
    return refused(
      ScriptDecompileRefusal.decode,
      disassembly.problems.first,
      instruction: bad.isEmpty ? null : bad.first.index,
      byteOffset: bad.isEmpty ? null : bad.first.byteOffset,
    );
  }
  final description = ScriptDescription.read(image);
  if (description != null && !description.isVerified) {
    return refused(
      ScriptDecompileRefusal.decode,
      'the description block does not hash to the body (it says 0x'
      '${description.bodyHash.toRadixString(16)}, the body hashes to 0x'
      '${description.computedHash.toRadixString(16)}), so its names describe some other body',
    );
  }

  final synthesis = _Synthesis(
    disassembly: disassembly,
    description: description,
    dictTypes: dictTypes,
  );
  final built = synthesis.run();
  if (built.refusal != null) {
    return refused(
      built.refusal!.name,
      built.refusal!.message,
      instruction: built.refusal!.instruction,
      byteOffset: built.refusal!.byteOffset,
    );
  }
  final text = built.text!;
  final properties = header.properties;

  final lowering = verifyScriptRoundTrip(
    image: image,
    text: text,
    fields: synthesis.fields,
    properties: properties,
  );
  final optimized = verifyScriptRoundTrip(
    image: image,
    text: text,
    fields: synthesis.fields,
    properties: properties,
    optimize: true,
  );
  final ScriptDecompileDoor? door;
  if (lowering.matches) {
    door = ScriptDecompileDoor.lowering;
  } else if (optimized.matches) {
    door = ScriptDecompileDoor.optimized;
  } else {
    door = null;
  }
  if (door == null) {
    final diverged = lowering.firstDivergence ?? optimized.firstDivergence;
    final at = diverged ?? 0;
    final instruction = at < disassembly.instructions.length
        ? disassembly.instructions[at]
        : null;
    final why = lowering.refusalText ?? optimized.refusalText;
    return refused(
      ScriptDecompileRefusal.roundTrip,
      diverged == null && why != null
          ? 'the text the body was read as does not compile: $why'
          : 'the text the body was read as compiles to a different image, first differing at '
                'instruction $at'
                '${instruction == null ? '' : ' (${instruction.mnemonic} '
                          '${instruction.parameterText})'}'
                '${why == null ? '' : '; the lowering says $why'}',
      instruction: instruction?.index,
      byteOffset: instruction?.byteOffset,
    );
  }
  return ScriptDecompile(
    bodyLength: image.length,
    bodySha256: bodySha256,
    text: text,
    reproducedBy: door,
    reportedSha256: door == ScriptDecompileDoor.lowering
        ? lowering.compiledSha256
        : optimized.compiledSha256,
    optimizedSha256: optimized.matches ? null : optimized.compiledSha256,
    notes: built.notes,
  );
}

// ---------------------------------------------------------------------------
// Synthesis: instructions to a document
// ---------------------------------------------------------------------------

/// One body cell or a run of them: the declaration the text states for it.
class _Slot {
  const _Slot(this.base, this.cells);

  final int base;
  final int cells;

  bool get isContainer => cells > 1;

  String get name => 'c$base';

  String typed() => isContainer ? 'vector<$cells> $name' : 'number $name';
}

/// One link, as the description block and the binding part state it.
class _Link {
  const _Link({
    required this.index,
    required this.blockInfo,
    required this.cells,
    required this.name,
    required this.at,
    required this.written,
  });

  /// The link index an access operand's high byte carries.
  final int index;

  /// The field's `BlockInfo` word.
  final int blockInfo;

  /// Cells the field spans.
  final int cells;

  /// The alias name the description block records, or null when the record's name is empty.
  final String? name;

  /// `@Block.Field`, as the text writes it.
  final String at;

  /// How a value of the field is written in an expression: the alias name.
  final String written;

  /// True when the field is written inline (`@Block.Field = value`), because its record has no
  /// name.
  bool get inline => name == null;
}

/// A build that could not be completed: the named refusal and where it is.
class _BuildRefusal {
  const _BuildRefusal(this.name, this.message, {this.instruction, this.byteOffset});

  final String name;
  final String message;
  final int? instruction;
  final int? byteOffset;
}

class _Built {
  const _Built({
    this.text,
    this.refusal,
    this.notes = const [],
  });

  final String? text;
  final _BuildRefusal? refusal;
  final List<String> notes;
}

/// A value on the expression stack: its text and what kind of thing it is.
class _Value {
  const _Value(this.text, {this.prec = _primary, this.cell});

  /// The expression text, without outer parentheses.
  final String text;

  /// Its precedence: `_primary` 8, unary 7, `*` `/` 6, `+` `-` 5, relational 4, equality 3, `&&`
  /// 2, `||` 1. An operand of a tighter operator needs no parentheses.
  final int prec;

  /// The cell index this value is, when it is one cell of the body.
  final int? cell;

  _Value wrapped(int parent) => prec < parent ? _Value('($text)') : this;
}

const int _or = 1;
const int _and = 2;
const int _equality = 3;
const int _relational = 4;
const int _additive = 5;
const int _multiplicative = 6;
const int _unaryPrec = 7;
const int _primary = 8;

/// One rendered line: its indentation level and its text.
class _Line {
  const _Line(this.indent, this.text);
  final int indent;
  final String text;
}

/// A block the walk is inside: where it ends, and what it is.
class _Open {
  _Open.ifThen({required this.end, this.jumpAt})
    : kind = _OpenKind.ifThen,
      backEdge = null;
  _Open.whileLoop({required this.end, required this.backEdge})
    : kind = _OpenKind.loop,
      jumpAt = null;

  final _OpenKind kind;

  /// Index the block closes at (exclusive).
  final int end;

  /// For an `if`: the `Jump` that ends the then arm and skips the else arm.
  final int? jumpAt;

  /// For a loop: the `Jump` at the back edge.
  final int? backEdge;
}

enum _OpenKind { ifThen, loop }

/// Builds the document from one decoded body.
class _Synthesis {
  _Synthesis({
    required this.disassembly,
    required this.description,
    this.dictTypes = const {},
  });

  final ScriptDisassembly disassembly;
  final ScriptDescription? description;

  /// The dict type of each dictionary field, by its field address (a `BlockInfo` with the key byte
  /// cleared), when the caller knows it (`@Block.Field.Size`, card t_74c7dd6f).
  ///
  /// The image states the key a link addresses but never the field's dictionary, so without this
  /// map a keyed access is written as its INDEX - correct and stable in the bytes, and the only
  /// spelling the image alone supports. With it, the entry is written by its NAME, which is what
  /// the source said and what survives a key that moves between setups.
  final Map<int, int> dictTypes;

  /// The link table, by link index.
  final Map<int, _Link> links = {};

  /// The fields map the compile needs, built from the same links.
  final Map<String, ScriptFieldBinding> fields = {};

  /// The slots the cell space is cut into, ascending by base.
  final List<_Slot> slots = [];

  /// The slot covering a cell.
  final Map<int, _Slot> slotOf = {};

  final List<_Line> lines = [];
  final List<String> notes = [];
  final List<_Value> stack = [];
  final List<_Open> open = [];

  /// Instruction spans a container move covers, by first index.
  final Map<int, _ContainerMove> moves = {};

  /// The instruction the walk resumes at, when a step covered a span of its own.
  int _resume = 0;

  /// The `If` shapes, by the `If` instruction's index.
  final Map<int, _IfShape> ifShapes = {};

  /// The `While` shapes, by the `While` instruction's index.
  final Map<int, _WhileShape> whileShapes = {};

  _Built run() {
    final refusal = _prepare();
    if (refusal != null) return _Built(refusal: refusal);
    _planSlots();
    _planControl();
    _emitDeclarations();
    final built = _walk();
    if (built != null) return _Built(refusal: built);
    final out = StringBuffer();
    for (final line in lines) {
      out.write('\t' * line.indent);
      out.writeln(line.text);
    }
    return _Built(text: out.toString(), notes: notes);
  }

  // -- planning ---------------------------------------------------------------------------

  _BuildRefusal? _prepare() {
    final header = disassembly.header;
    if (header.functionCount > 0) {
      return const _BuildRefusal(
        ScriptDecompileRefusal.unsupported,
        'the body carries a local function table; a function body is not reconstructed',
      );
    }
    final index = _firstUnsupported();
    if (index != null) {
      final at = disassembly.instructions[index];
      return _BuildRefusal(
        ScriptDecompileRefusal.unsupported,
        'the language states no source form for ${at.mnemonic} '
        '${at.parameterText.isEmpty ? '' : '(${at.parameterText}) '}'.trimRight(),
        instruction: at.index,
        byteOffset: at.byteOffset,
      );
    }
    _planLinks();
    return null;
  }

  /// The first instruction whose mnemonic the synthesis does not lower, or null.
  int? _firstUnsupported() {
    const supported = {
      'Push',
      'PushImm',
      'PushConst',
      'Store',
      'ReadField',
      'WriteField',
      'Add',
      'Subtract',
      'Multiply',
      'Divide',
      'Minimum',
      'Maximum',
      'Power',
      'Equal',
      'NotEqual',
      'Less',
      'LessOrEqual',
      'Greater',
      'GreaterOrEqual',
      'Absolute',
      'Negate',
      'Not',
      'And',
      'Or',
      'Select',
      'Limit',
      'If',
      'While',
      'Jump',
      'Yield',
      'Delay',
      'Halt',
      'Log',
      'IntToNumber',
      'NumberToInt',
      'ToBool',
    };
    for (var i = 0; i < disassembly.instructions.length; i++) {
      final mnemonic = disassembly.instructions[i].mnemonic;
      if (!supported.contains(mnemonic)) return i;
    }
    return null;
  }

  void _planLinks() {
    final block = description;
    final byBlockInfo = <int, ScriptDescriptionEntry>{};
    if (block != null && block.isVerified) {
      for (final entry in block.entries) {
        if (entry.kind == ScriptDescriptionKind.alias) {
          byBlockInfo[entry.index] = entry;
        } else {
          // A constant or function record has no source text this synthesis can state at the same
          // offset; the round trip refuses, and the note says why.
          notes.add(
            'the description block also records a ${entry.kind.name} entry '
            '("${entry.name}"), which the text cannot restate',
          );
        }
      }
    }
    for (final link in disassembly.links) {
      final entry = byBlockInfo[link.blockInfo];
      final cells = link.cells;
      final at = _atLabel(link.blockInfo, entry);
      final name = entry == null || entry.name.isEmpty ? null : entry.name;
      links[link.index] = _Link(
        index: link.index,
        blockInfo: link.blockInfo,
        cells: cells,
        name: name,
        at: at,
        written: name ?? at,
      );
      final binding = ScriptFieldBinding(
        target: link.blockInfo,
        name: entry?.fieldLabel ?? 'f${(link.blockInfo >> 8) & 0xFF}',
        type: DataType.number.value,
        size: cells * 4,
      );
      final type = (link.blockInfo >> 22) & 0x3FF;
      final field = (link.blockInfo >> 8) & 0xFF;
      final key = link.blockInfo & 0xFF;
      if (entry != null &&
          entry.blockName.isNotEmpty &&
          entry.fieldName.isNotEmpty) {
        final name = '${entry.blockName}.${entry.fieldName}';
        fields[name] = binding;
        // The text this synthesis writes for a keyed link names that key (`_atLabel`), so the map
        // the round-trip compile resolves it against carries that key's own binding - and the base
        // name keeps pointing at the field so an unkeyed reference is still resolvable.
        if (key != 0) fields['$name[$key]'] = binding;
      }
      fields['@$type.$field'] = binding;
      if (key != 0) fields['@$type.$field[$key]'] = binding;
    }
    // A dictionary field's key 0 is the marker that STATES the field's dict type, and the text this
    // synthesis writes names entries by NAME when the type is known (`_atLabel`) - so the map the
    // round-trip compile resolves that name against has to state the type too. The marker's row has
    // no value (size 0), so it is added only where the body itself has no binding for that key.
    for (final dict in dictTypes.entries) {
      if (!isRenderDictType(dict.value)) continue;
      final type = (dict.key >> 22) & 0x3FF;
      final field = (dict.key >> 8) & 0xFF;
      final marker = ScriptFieldBinding(
        target: dict.key,
        name: 'f$field',
        type: dict.value,
        size: 0,
      );
      fields.putIfAbsent('@$type.$field[0]', () => marker);
    }
  }

  /// The `@Block.Field` a link is written as: the stored names folded to their written form, or
  /// the numeric `@type.field` when the description block names the block with nothing.
  ///
  /// A link to a KEY of the field carries the key byte in its `BlockInfo`, and the text has to say
  /// which key or the round trip would link key 0 instead (`@Block.Field.Size`, card t_74c7dd6f).
  /// When the field's dict type is known the entry is written by its NAME, because that is the
  /// contract - a key index can move between setups; otherwise the index is written, which is the
  /// only spelling the image alone can support, and it is still exact.
  String _atLabel(int blockInfo, ScriptDescriptionEntry? entry) {
    final type = (blockInfo >> 22) & 0x3FF;
    final field = (blockInfo >> 8) & 0xFF;
    // A record names a field only when the metadata states a name for it. A dynamic row's name
    // comes from the block's `.DN_` file (the only place it lives now, firmware card t_4d44fe39);
    // a row that file leaves blank has NO name, and is written numerically. A name that begins
    // with a numeral cannot be written at all, so it is written numerically too.
    final named =
        entry != null &&
        entry.blockName.isNotEmpty &&
        entry.fieldName.isNotEmpty &&
        scriptAddressNameWritable(entry.fieldName);
    final base = named
        ? '@${writeScriptName(entry.blockName)}.${writeScriptName(entry.fieldName)}'
        : '@$type.$field';
    final key = blockInfo & 0xFF;
    if (key == 0) return base;
    final dictType = dictTypes[blockInfo & ~0xFF];
    if (dictType != null && isRenderDictType(dictType)) {
      final names = renderDictKeyNames(dictType)!;
      if (key < names.length) return '$base.${writeScriptName(names[key])}';
    }
    return '$base[$key]';
  }

  /// Cuts the cell space into slots.
  ///
  /// A run a container access moves as one value is one `vector<n>`; every other cell is one
  /// `number`. The runs come from the two shapes a container move takes: a multi-cell `ReadField`
  /// followed by its stores, and a run of cell pushes followed by a multi-cell `WriteField`.
  void _planSlots() {
    final runs = <int, int>{}; // base -> cells
    for (var i = 0; i < disassembly.instructions.length; i++) {
      final instruction = disassembly.instructions[i];
      if (instruction.mnemonic == 'ReadField') {
        final cells = _accessCells(instruction.parameterWord);
        if (cells <= 1) continue;
        final store = _storesDownTo(i, cells);
        if (store != null) runs[store] = cells;
      } else if (instruction.mnemonic == 'WriteField') {
        final cells = _accessCells(instruction.parameterWord);
        if (cells <= 1) continue;
        final base = _pushesUpTo(i, cells);
        if (base != null) runs[base] = cells;
      }
    }
    final cells = disassembly.header.cellCount;
    var at = 0;
    while (at < cells) {
      final run = runs[at];
      if (run != null && at + run <= cells) {
        final slot = _Slot(at, run);
        slots.add(slot);
        for (var i = 0; i < run; i++) {
          slotOf[at + i] = slot;
        }
        at += run;
        continue;
      }
      final slot = _Slot(at, 1);
      slots.add(slot);
      slotOf[at] = slot;
      at++;
    }
    for (final entry in runs.entries) {
      if (entry.key + entry.value > cells) {
        notes.add(
          'a ${entry.value}-cell container at cell ${entry.key} runs past CellCount $cells',
        );
      }
    }
  }

  /// The base of the run of `cells` stores that a multi-cell `ReadField` at [readAt] fills, or
  /// null when the following instructions are not exactly that run.
  int? _storesDownTo(int readAt, int cells) {
    final instructions = disassembly.instructions;
    if (readAt + cells > instructions.length - 1) return null;
    final top = instructions[readAt + 1].resolved;
    if (instructions[readAt + 1].mnemonic != 'Store' || top == null) return null;
    for (var k = 0; k < cells; k++) {
      final at = instructions[readAt + 1 + k];
      if (at.mnemonic != 'Store' || at.resolved != top - k) return null;
    }
    final base = top - cells + 1;
    return base < 0 ? null : base;
  }

  /// The base of the run of `cells` cell pushes that a multi-cell `WriteField` at [writeAt]
  /// consumes, or null when the preceding instructions are not exactly that run.
  int? _pushesUpTo(int writeAt, int cells) {
    if (writeAt - cells < 0) return null;
    final base = disassembly.instructions[writeAt - cells].resolved;
    if (disassembly.instructions[writeAt - cells].mnemonic != 'Push' ||
        base == null) {
      return null;
    }
    for (var k = 0; k < cells; k++) {
      final at = disassembly.instructions[writeAt - cells + k];
      if (at.mnemonic != 'Push' || at.resolved != base + k) return null;
    }
    return base;
  }

  int _accessCells(int word) => word & 0xFF;

  int _accessLink(int word) => (word >> 8) & 0xFF;

  /// Records the `If` and `While` shapes the walk uses.
  void _planControl() {
    final instructions = disassembly.instructions;
    for (var i = 0; i < instructions.length; i++) {
      final instruction = instructions[i];
      if (instruction.mnemonic == 'If') {
        final target = instruction.resolved;
        if (target == null || target <= i || target > instructions.length) {
          continue;
        }
        final beforeTarget = target - 1;
        if (beforeTarget > i &&
            instructions[beforeTarget].mnemonic == 'Jump' &&
            (instructions[beforeTarget].resolved ?? -1) >= target) {
          ifShapes[i] = _IfShape(
            end: instructions[beforeTarget].resolved!,
            jumpAt: beforeTarget,
          );
        } else {
          ifShapes[i] = _IfShape(end: target, jumpAt: null);
        }
      } else if (instruction.mnemonic == 'While') {
        final exit = instruction.resolved;
        if (exit == null || exit <= i || exit > instructions.length) continue;
        final back = exit - 1;
        if (back > i &&
            instructions[back].mnemonic == 'Jump' &&
            (instructions[back].resolved ?? instructions.length) <= i) {
          whileShapes[i] = _WhileShape(
            header: instructions[back].resolved!,
            backEdge: back,
            end: exit,
          );
        }
      }
    }
    // The container moves, so the walk can emit one statement for each.
    for (var i = 0; i < instructions.length; i++) {
      final instruction = instructions[i];
      if (instruction.mnemonic == 'ReadField') {
        final cells = _accessCells(instruction.parameterWord);
        if (cells <= 1) continue;
        final base = _storesDownTo(i, cells);
        if (base == null) continue;
        final link = links[_accessLink(instruction.parameterWord)];
        if (link == null) continue;
        moves[i] = _ContainerMove(
          first: i,
          last: i + cells,
          read: link,
          cellBase: base,
          cells: cells,
        );
      } else if (instruction.mnemonic == 'WriteField') {
        final cells = _accessCells(instruction.parameterWord);
        if (cells <= 1) continue;
        final base = _pushesUpTo(i, cells);
        if (base == null) continue;
        final link = links[_accessLink(instruction.parameterWord)];
        if (link == null) continue;
        moves[i - cells] = _ContainerMove(
          first: i - cells,
          last: i,
          write: link,
          cellBase: base,
          cells: cells,
        );
      }
    }
  }

  // -- text ---------------------------------------------------------------------------------

  void _emitDeclarations() {
    for (var i = 0; i < disassembly.dataWords.length; i++) {
      lines.add(_Line(0, 'const number k$i = ${_q16(disassembly.dataWords[i])}'));
    }
    for (final slot in slots) {
      lines.add(_Line(0, slot.typed()));
    }
    for (final link in links.values) {
      if (link.name != null) lines.add(_Line(0, '${link.name} := ${link.at}'));
    }
  }

  /// The exact decimal a Q16.16 data word states: `word / 65536`, written out so the parser reads
  /// back the same 32-bit cell (`Script Language.md:84`).
  String _q16(int word) {
    final signed = word.toSigned(32);
    final negative = signed < 0;
    final magnitude = negative ? -signed : signed;
    final whole = magnitude ~/ 65536;
    var fraction = magnitude % 65536;
    if (fraction == 0) return '${negative ? '-' : ''}$whole';
    final digits = StringBuffer();
    while (fraction != 0 && digits.length < 16) {
      fraction *= 10;
      digits.write(fraction ~/ 65536);
      fraction %= 65536;
    }
    // Trailing zeros would be read back exactly the same, and the fraction is finite, so trim
    // them: a shorter literal is the same value.
    var text = digits.toString();
    while (text.endsWith('0')) {
      text = text.substring(0, text.length - 1);
    }
    return '${negative ? '-' : ''}$whole.$text';
  }

  /// The cell reference as the text writes it: the slot's name, or its element.
  String _cellRef(int cell) {
    final slot = slotOf[cell];
    if (slot == null) return 'c$cell';
    if (!slot.isContainer) return slot.name;
    return '${slot.name}[${cell - slot.base}]';
  }

  _BuildRefusal? _walk() {
    final instructions = disassembly.instructions;
    var index = 0;
    while (index < instructions.length) {
      _resume = index + 1;
      final refusal = _step(index, instructions[index]);
      if (refusal != null) return refusal;
      index = _resume;
    }
    if (open.isNotEmpty) {
      final at = open.last;
      return _BuildRefusal(
        ScriptDecompileRefusal.roundTrip,
        'the body ends inside a block that opened earlier (it should have closed at '
        'instruction ${at.end})',
        instruction: at.end < instructions.length ? at.end : null,
        byteOffset: at.end < instructions.length
            ? instructions[at.end].byteOffset
            : null,
      );
    }
    if (stack.isNotEmpty) {
      return _BuildRefusal(
        ScriptDecompileRefusal.roundTrip,
        '${stack.length} value(s) are left on the expression stack at the end of the body, and '
        'the source states one statement per cluster',
        instruction: instructions.length - 1,
        byteOffset: instructions.last.byteOffset,
      );
    }
    return null;
  }

  _BuildRefusal? _step(int index, ScriptInstruction instruction) {
    _closeBlocks(index);
    final block = open.isEmpty ? null : open.last;
    if (block != null && block.jumpAt != null && index == block.jumpAt) {
      // The `Jump` that ends the then arm: the else arm follows at the if's own indentation.
      lines.add(_Line(open.length - 1, 'else:'));
      return null;
    }
    if (block != null && block.kind == _OpenKind.loop) {
      // The compiler writes the back edge's `Yield` and `Jump` itself (`Script.md:219`), so the
      // loop's own text does not state them.
      if (block.backEdge == index) return null;
      if (block.backEdge == index + 1 && instruction.mnemonic == 'Yield') return null;
    }
    final move = moves[index];
    if (move != null) {
      return _containerMove(move);
    }
    if (instruction.mnemonic == 'Jump') {
      return _refuseAt(
        index,
        'a `Jump` to ${instruction.resolved} starts no loop and closes no arm: the source has no '
        'labels, so this shape is not reconstructed',
      );
    }
    return _expr(index, instruction);
  }

  void _closeBlocks(int at) {
    while (open.isNotEmpty && open.last.end <= at) {
      open.removeLast();
    }
  }

  void _line(String text) => lines.add(_Line(open.length, text));

  _BuildRefusal _refuseAt(int index, String message) => _BuildRefusal(
    ScriptDecompileRefusal.unsupported,
    message,
    instruction: index,
    byteOffset: disassembly.instructions[index].byteOffset,
  );

  _Value _pop() => stack.isEmpty ? const _Value('?') : stack.removeLast();

  List<_Value> _popMany(int count) {
    final out = <_Value>[];
    for (var i = 0; i < count && stack.isNotEmpty; i++) {
      out.add(stack.removeLast());
    }
    return out.reversed.toList();
  }

  _BuildRefusal? _containerMove(_ContainerMove move) {
    final slot = slotOf[move.cellBase];
    if (slot == null || slot.base != move.cellBase || slot.cells != move.cells) {
      return _refuseAt(
        move.first,
        'a ${move.cells}-cell move lands on cells that are not one ${move.cells}-cell run',
      );
    }
    _resume = move.last + 1;
    final link = move.read ?? move.write!;
    if (move.read != null) {
      if (link.inline) {
        return _refuseAt(
          move.first,
          'the body reads ${link.at}, and the description block records that field with no '
          'alias name: the language reads a field through an alias, and inventing one would '
          'write a different description block',
        );
      }
      _line('${slot.name} = ${link.written}');
    } else {
      if (link.inline) {
        _line('${link.at} = [${_elements(slot)}]');
      } else {
        _line('${link.written} = ${slot.name}');
      }
    }
    return null;
  }

  String _elements(_Slot slot) => [
    for (var i = 0; i < slot.cells; i++) '${slot.name}[$i]',
  ].join(', ');

  _BuildRefusal? _expr(int index, ScriptInstruction instruction) {
    switch (instruction.mnemonic) {
      case 'Push':
        final cell = instruction.resolved;
        if (cell == null) return _refuseAt(index, 'a `Push` without a cell index');
        stack.add(_Value(_cellRef(cell), cell: cell));
        return null;
      case 'PushImm':
        stack.add(_Value('${instruction.resolved ?? 0}'));
        return null;
      case 'PushConst':
        final offset = instruction.resolved;
        if (offset == null || offset < 0 || offset >= disassembly.dataWords.length) {
          return _refuseAt(index, 'a `PushConst` past the data section');
        }
        stack.add(_Value('k$offset'));
        return null;
      case 'Store':
        final cell = instruction.resolved;
        if (cell == null) return _refuseAt(index, 'a `Store` without a cell index');
        if (slotOf[cell] == null) {
          return _refuseAt(index, 'a `Store` to cell $cell, past CellCount');
        }
        final value = _pop();
        _line('${_cellRef(cell)} = ${value.text}');
        return null;
      case 'Add':
      case 'Subtract':
        return _nary(index, instruction, instruction.mnemonic == 'Add' ? '+' : '-', _additive);
      case 'Multiply':
      case 'Divide':
        return _nary(
          index,
          instruction,
          instruction.mnemonic == 'Multiply' ? '*' : '/',
          _multiplicative,
        );
      case 'And':
      case 'Or':
        return _nary(
          index,
          instruction,
          instruction.mnemonic == 'And' ? '&&' : '||',
          instruction.mnemonic == 'And' ? _and : _or,
        );
      case 'Minimum':
      case 'Maximum':
        return _callNary(index, instruction, instruction.mnemonic == 'Minimum' ? 'min' : 'max');
      case 'Modulo':
        // `%` is the remainder of two cells (`Script.md:113`), and the language spells it `%`.
        return _nary(index, instruction, '%', _multiplicative);
      case 'Power':
        return _binaryCall(index, 'pow');
      case 'Equal':
        return _binary(index, '==', _equality);
      case 'NotEqual':
        return _binary(index, '!=', _equality);
      case 'Less':
        return _binary(index, '<', _relational);
      case 'LessOrEqual':
        return _binary(index, '<=', _relational);
      case 'Greater':
        return _binary(index, '>', _relational);
      case 'GreaterOrEqual':
        return _binary(index, '>=', _relational);
      case 'Absolute':
        return _unary(index, 'abs', call: true);
      case 'Negate':
        return _unary(index, '-');
      case 'Not':
        return _unary(index, '!');
      case 'IntToNumber':
      case 'NumberToInt':
      case 'ToBool':
        // The source has no spelling for a conversion: it is inserted where a value's type meets
        // a site's. The value keeps its text and the round trip decides whether the declarations
        // make the compile insert the same instruction.
        return null;
      case 'Select':
        return _callNary(index, instruction, 'select');
      case 'Limit':
        return _callNary(index, instruction, 'limit');
      case 'ReadField':
        return _readField(index, instruction);
      case 'WriteField':
        return _writeField(index, instruction);
      case 'If':
        return _if(index, instruction);
      case 'While':
        return _while(index, instruction);
      case 'Yield':
        _line('yield');
        return null;
      case 'Delay':
        _line('delay(${instruction.resolved ?? 0})');
        return null;
      case 'Halt':
        _line('end');
        return null;
      case 'Log':
        final value = _pop();
        _line('log(${value.text})');
        return null;
    }
    return _refuseAt(index, 'the language states no source form for ${instruction.mnemonic}');
  }

  _BuildRefusal? _nary(
    int index,
    ScriptInstruction instruction,
    String operator,
    int prec,
  ) {
    final count = instruction.resolved ?? 0;
    if (count < 2) return _refuseAt(index, '${instruction.mnemonic} $count');
    final values = _popMany(count);
    if (values.length != count) {
      return _refuseAt(index, '${instruction.mnemonic} lacks its operands');
    }
    final parts = [for (final value in values) value.wrapped(prec + 1).text];
    stack.add(_Value(parts.join(' $operator '), prec: prec));
    return null;
  }

  _BuildRefusal? _binary(int index, String operator, int prec) {
    final right = _pop();
    final left = _pop();
    stack.add(
      _Value(
        '${left.wrapped(prec).text} $operator ${right.wrapped(prec + 1).text}',
        prec: prec,
      ),
    );
    return null;
  }

  _BuildRefusal? _binaryCall(int index, String name) {
    final right = _pop();
    final left = _pop();
    stack.add(_Value('$name(${left.text}, ${right.text})'));
    return null;
  }

  _BuildRefusal? _unary(int index, String operator, {bool call = false}) {
    final value = _pop();
    stack.add(
      _Value(
        call
            ? '$operator(${value.text})'
            : '$operator${value.wrapped(_unaryPrec).text}',
        prec: _primary,
      ),
    );
    return null;
  }

  _BuildRefusal? _callNary(int index, ScriptInstruction instruction, String name) {
    final count = instruction.resolved ?? 0;
    final values = _popMany(count);
    if (values.length != count) {
      return _refuseAt(index, '$name lacks its operands');
    }
    stack.add(_Value('$name(${values.map((v) => v.text).join(', ')})'));
    return null;
  }

  _BuildRefusal? _readField(int index, ScriptInstruction instruction) {
    final link = links[_accessLink(instruction.parameterWord)];
    final cells = _accessCells(instruction.parameterWord);
    if (link == null) {
      return _refuseAt(index, 'a field read naming link ${_accessLink(instruction.parameterWord)}');
    }
    if (link.inline) {
      return _refuseAt(
        index,
        'the body reads ${link.at}, and the description block records that field with no alias '
        'name: the language reads a field through an alias, and inventing one would write a '
        'different description block',
      );
    }
    if (cells != 1) {
      return _refuseAt(
        index,
        'a $cells-cell read of ${link.at} that is not stored into a $cells-cell run',
      );
    }
    stack.add(_Value(link.written));
    return null;
  }

  _BuildRefusal? _writeField(int index, ScriptInstruction instruction) {
    final link = links[_accessLink(instruction.parameterWord)];
    final cells = _accessCells(instruction.parameterWord);
    if (link == null) {
      return _refuseAt(index, 'a field write naming link ${_accessLink(instruction.parameterWord)}');
    }
    if (cells != 1) {
      return _refuseAt(
        index,
        'a $cells-cell write of ${link.at} that no run of $cells cell pushes feeds',
      );
    }
    final value = _pop();
    _line('${link.inline ? link.at : link.written} = ${value.text}');
    return null;
  }

  _BuildRefusal? _if(int index, ScriptInstruction instruction) {
    final shape = ifShapes[index];
    if (shape == null) {
      return _refuseAt(index, 'an `If` whose target is not forward inside the body');
    }
    final condition = _pop();
    _line('if (${_conditionText(condition)}):');
    open.add(
      _Open.ifThen(end: shape.end, jumpAt: shape.jumpAt),
    );
    stack.clear();
    return null;
  }

  _BuildRefusal? _while(int index, ScriptInstruction instruction) {
    final shape = whileShapes[index];
    if (shape == null) {
      return _refuseAt(
        index,
        'a `While` with no `Jump` back to its condition inside its body: the language states a '
        'loop only in that shape',
      );
    }
    final condition = _pop();
    _line('while (${_conditionText(condition)}):');
    open.add(_Open.whileLoop(end: shape.end, backEdge: shape.backEdge));
    stack.clear();
    return null;
  }

  /// The condition as the language writes one: a `bool` expression, and `true` for the immediate
  /// a proven loop's condition is.
  String _conditionText(_Value condition) {
    if (condition.text == '1') return 'true';
    if (condition.text == '0') return 'false';
    return condition.text;
  }
}

/// An `If`'s arms, from its target and the `Jump` past it.
class _IfShape {
  const _IfShape({required this.end, this.jumpAt});

  final int end;
  final int? jumpAt;
}

/// A `While`'s body, exit and back edge.
class _WhileShape {
  const _WhileShape({
    required this.header,
    required this.backEdge,
    required this.end,
  });

  final int header;
  final int backEdge;
  final int end;
}

/// One container move: a multi-cell read into a run, or a run written to a field.
class _ContainerMove {
  const _ContainerMove({
    required this.first,
    required this.last,
    required this.cellBase,
    required this.cells,
    this.read,
    this.write,
  });

  final int first;
  final int last;
  final int cellBase;
  final int cells;
  final _Link? read;
  final _Link? write;
}
