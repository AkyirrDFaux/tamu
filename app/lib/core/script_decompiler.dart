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
///  2. **Names** - the image states cells and data words by index, so a name is the reader's.
///     Three sources, in order of authority ([_Synthesis._planNames]): the description block's own
///     `cell`/`constant` records (the author's name, when the body carries one); the role the
///     instruction stream gives the value (a bound on a field, the level a field is set to, the
///     step of a counter, the cell a loop assigns from a field and compares with it); and an index
///     last, only when nothing else applies. `k0`/`c0` are the last resort, never the default.
///  3. **Types** - back-propagated from the outputs (Owner ruling, 2026-12-06): a cell assigned
///     from a field takes the field's own `ValueInfo` type when the caller supplies the register
///     metadata ([decompileScriptBody]'s `fieldTypes`), a cell read through a conversion is an
///     `index`, and a value nothing types is declared `unknown` - never a guessed `number`. A
///     constant is always `number`, because a data word IS a Q16.16 number (`Script.md`, data
///     section). Where the language does not accept `unknown` yet, the plain `number` is written
///     and [ScriptDecompile.notes] says so.
///  4. **Declarations carry their initial value** - `unknown previousLux = 0`, not `number c0`
///     followed by `c0 = 0`.
///  5. **Flow as written** - a block ends by dedent, so a trailing `Halt` is not written as `end`;
///     a `While` that is a `for` in the source (a counter initialised to a literal, tested at the
///     header, stepped at the back edge) comes back as `for`; an `else` arm that opens with an
///     `If` ending where its parent ends is one `else if`.
///  6. **What cannot be recovered is not invented** - an instruction the language cannot state
///     (`CallLib`, `WaitUntil`, `Transform`, `Copy`, a local function's body) names the offset and
///     offers no text. So does an image whose round trip does not hold.
///
/// **A readable form is a candidate, not a promise.** The readable text is measured first; when it
/// does not reproduce the body the plain text (the pre-2026-12-06 shape: `number c0` + `c0 = 0`, a
/// trailing `end`, the jump-shaped loop) is measured, and [ScriptDecompile.notes] names the first
/// instruction that differed. The gate never moves: no text is offered that compiles to other
/// bytes.
library;

import 'script_compiler.dart';
import 'name_fold.dart';
import 'render_dict.dart' show renderDictKeyNames, isRenderDictType;
import 'script_description.dart';
import 'script_disassembler.dart';
import 'script_draft.dart' show ScriptFieldBinding;
import 'script_emitter.dart' show ScriptEmitRefused;
import 'script_lexer.dart' show scriptTypeNamed;
import 'sha256.dart';
import 'types.dart' show DataType, valueShapeOfType;

/// Whether the synthesis states [mnemonic] from the instruction stream: the one table that says
/// what the reader can write, and the reasons for everything it cannot.
///
/// `Script.md` "Instruction Set" is the opcode list and `Script Language.md` is the source grammar;
/// this map is the join of the two, one entry per opcode of the ISA:
///
///  * `''` - the language states it, and this synthesis writes it back ([scriptOpcodeStated]).
///  * a sentence - the language cannot state it, and the sentence says why. A refusal quotes it
///    instead of claiming "the language states no source form" for an instruction that has one.
///
/// An opcode the language DOES state but this reader does not reconstruct yet is not a reason and
/// not a form: it is [scriptOpcodePending], which names the language's own spelling so the refusal
/// says what is missing instead of blaming the language.
const Map<String, String> scriptOpcodeForms = {
  // Math: the operators and the builtins the grammar states.
  'Modulo': '',
  'Minimum': '',
  'Maximum': '',
  'Absolute': '',
  'Limit': '',
  'Add': '',
  'Subtract': '',
  'Multiply': '',
  'Divide': '',
  'Power': '',
  'Negate': '',
  'Transform':
      'the language has no transform constructor: the text compile states a transform as the '
      'product of two `matrix<r, r+1>` in the product\'s own cell arithmetic and never emits '
      '`Transform` (`script_program_compiler.dart` `_matrixProduct`), so a body carrying it was '
      'not compiled from a text',
  'MinV':
      'the language states `min` of two `vector<n>` one `Minimum` per element '
      '(`script_program_compiler.dart` `_vectorElementwise`), and the text compile never emits '
      '`MinV`',
  'MaxV':
      'the language states `max` of two `vector<n>` one `Maximum` per element '
      '(`script_program_compiler.dart` `_vectorElementwise`), and the text compile never emits '
      '`MaxV`',
  // Logic.
  'Select': '',
  'And': '',
  'Or': '',
  'Xor':
      'the language has no exclusive-or: its operators are `&&`, `||` and `!` on `bool` '
      '(Script Language.md:105-120), and `!=` on two `bool` cells is the nearest thing it states',
  'Not': '',
  'Equal': '',
  'NotEqual': '',
  'Less': '',
  'LessOrEqual': '',
  'Greater': '',
  'GreaterOrEqual': '',
  // Flow.
  'If': '',
  'While': '',
  'Jump': '',
  'Halt': '',
  'CallLib':
      'a library function is outside the language (Script Language.md:225: "A constant file and a '
      'function library are outside the language for now"), so no text names one',
  'WaitUntil':
      'the language states no wait-for-condition: a pass ends with `yield` or `delay(ms)`, and a '
      'condition is a branch (Script Language.md:152,195-196)',
  'Yield': '',
  // Time.
  'Delay': '',
  'GetTime': '',
  // Service.
  'Log': '',
  'ReadField': '',
  'WriteField': '',
  // A render word is the address section's second space (`@r0.8.2`, Script Language.md:27), and
  // its read and write are the two forms the text compile lowers one level down to these rows.
  'RenderRead': '',
  'RenderWrite': '',
  'RenderPush':
      'the language addresses a render instruction\'s operand word and no more: `@r0.8.2` reads '
      'and writes a word of an instruction that is already there, and inserting or removing an '
      'instruction has no spelling (Script Language.md "Aliases")',
  'RenderPull':
      'the language addresses a render instruction\'s operand word and no more: `@r0.8.2` reads '
      'and writes a word of an instruction that is already there, and inserting or removing an '
      'instruction has no spelling (Script Language.md "Aliases")',
  'Nop':
      'the language has no empty statement: every statement it states lowers to an instruction of '
      'its own (Script Language.md:145-152), so nothing compiles to `Nop`',
  'ReadFieldForeign':
      'the language addresses the local register only (Script Language.md:27,96), so a field of '
      'another device has no spelling',
  'WriteFieldForeign':
      'the language addresses the local register only (Script Language.md:27,96), so a field of '
      'another device has no spelling',
  'LoadScript':
      'the language states no script management: its statements are the ones Script '
      'Language.md:145-152 lists, and a load is none of them',
  'UnloadScript':
      'the language states no script management: its statements are the ones Script '
      'Language.md:145-152 lists, and an unload is none of them',
  'Start':
      'the language states no script management: its statements are the ones Script '
      'Language.md:145-152 lists, and a start is none of them',
  'Stop':
      'the language states no script management: its statements are the ones Script '
      'Language.md:145-152 lists, and a stop is none of them',
  'Pause':
      'the language states no script management: its statements are the ones Script '
      'Language.md:145-152 lists, and a pause is none of them',
  'Resume':
      'the language states no script management: its statements are the ones Script '
      'Language.md:145-152 lists, and a resume is none of them',
  'Error':
      'the language states no error report: `log(code)` writes one log entry and is the only '
      'reporting builtin it has (Script Language.md:197)',
  'ReportInfo':
      'the language states no information report: `log(code)` writes one log entry and is the only '
      'reporting builtin it has (Script Language.md:197)',
  // Stack and store.
  'Drop': '',
  'Push': '',
  'Store': '',
  'PushConst': '',
  'PushImm': '',
  // Containers and calls: a run of cells moved whole, a call to a function the text declares, and
  // a bracketed literal written into a run of the body's own cells. All five have a written form:
  // `Copy` is `a = b` on two values of one shape, `CopyFromConst` is `a = [1, 2, 3]` (or
  // `[[1, 2, 3], [4, 5, 6]]` for a `matrix<r, c>`), `PullN` is the
  // `(results) fn name(parameters):` header, `Call` is `f(arguments)`, and `Return` is `return ...`
  // or the end of a body. The walk reconstructs each one (`_copy`, `_fromConst`, `_call`,
  // `_return`) from the span [_FunctionSpan] the description block's `localFunction` records name.
  'Copy': '',
  'CopyFromConst': '',
  'PullN': '',
  'Call': '',
  'Return': '',
  // Conversion.
  'IntToNumber': '',
  'NumberToInt': '',
  'ToBool': '',
  'BytePut': '',
  'ByteGet':
      'the language has no byte access on a cell: a colour is one value whose channels are built '
      'by `colour(r, g, b, a)` (Script Language.md:79, and `_colour` in '
      '`script_program_compiler.dart`), and no construct reads one byte back out',
};

/// The opcodes the language states and this synthesis does not reconstruct yet, each with the
/// language's own spelling for it.
///
/// This is a work list, not a verdict: the refusal names the form the text WOULD have written, so
/// no reader is told the language has no spelling for a line it can write.
const Map<String, String> scriptOpcodePending = {
  'AddV': '`a + b` on two `vector<n>`',
  'SubV': '`a - b` on two `vector<n>`',
  'MulV': '`a .* b` on two containers of one shape',
  'DivV': '`a ./ b` on two containers of one shape',
  'PushN': 'a container value written where one is read',
};

/// True when [mnemonic] is stated by a form this synthesis writes.
bool scriptOpcodeStated(String mnemonic) => scriptOpcodeForms[mnemonic] == '';

/// What a refusal says about [mnemonic]: the language's own spelling when this reader has none
/// yet, and otherwise why the language cannot state it at all.
String scriptOpcodeSentence(String mnemonic) {
  final pending = scriptOpcodePending[mnemonic];
  if (pending != null) {
    return 'the language states this as $pending, and this reader does not reconstruct it yet';
  }
  final why = scriptOpcodeForms[mnemonic];
  if (why == null) return 'the instruction table states no such opcode';
  return why;
}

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
    this.compiled,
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

  /// The image the text compiled to, when it compiled and differed: the bytes
  /// [firstDivergence] was read from.
  final List<int>? compiled;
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
    compiled: got,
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

/// DEBUG probe: the last candidate text the synthesis built (removed before handover).
String lastCandidateText = '';

/// DEBUG probe: the image the last candidate compiled to (removed before handover).
List<int>? lastCandidateImage;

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

/// The two facts the image does not carry, taken from a field map built from the device's own
/// register rows ([scriptFieldsForLive] / [scriptFieldsForWalk] - the map a text compile resolves
/// a document against when it compiles for this device).
///
/// [fieldTypes] is every row's own `ValueInfo` type by its `BlockInfo`; [dictTypes] is a dictionary
/// field's dict type by its address with the key byte cleared. A dictionary is stated by its key-0
/// marker row (the zero-size `Geometry`/`Texture` row, `render_dict.dart`'s [isRenderDictType]),
/// which is the same row a capture and a restore read the shape from - never a guess from the
/// field's number.
///
/// The map states both written spellings of a field (`Block.Field`, `@T.F`, and the keyed
/// `Name[k]`), so a target is seen more than once with the same binding and the result is one
/// entry per address.
({Map<int, int> fieldTypes, Map<int, int> dictTypes}) decompilerTypeMaps(
  Map<String, ScriptFieldBinding> fields,
) {
  final fieldTypes = <int, int>{};
  final dictTypes = <int, int>{};
  for (final binding in fields.values) {
    fieldTypes[binding.target] = binding.type;
    if (binding.target & 0xFF == 0 && isRenderDictType(binding.type)) {
      dictTypes[binding.target & ~0xFF] = binding.type;
    }
  }
  return (fieldTypes: fieldTypes, dictTypes: dictTypes);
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
///
/// [fieldTypes] is the second fact the image does not carry: a field's own `ValueInfo` data type
/// (`DataType.value`), by the same field address - and a keyed row's OWN address is asked first,
/// because a dictionary's key carries its own type (key 0 is the zero-size marker that states the
/// dict type and no value). A cell assigned from that field then takes the field's type, which is
/// the back-propagation the Owner ruling of 2026-12-06 asks for ("for types our best guess comes
/// from the bindings"). Without it a value nothing else types is declared `unknown` rather than
/// guessed as `number`.
ScriptDecompile decompileScriptBody(
  List<int> image, {
  Map<int, int> dictTypes = const {},
  Map<int, int> fieldTypes = const {},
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
      'language states no library (Script Language.md:225)',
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
    // Two different faults, and the message has to be the one that happened: a payload this reader
    // cannot decode is not a body whose hash moved, and printing both hashes for the second case
    // once produced "it says 0x178db77c, the body hashes to 0x178db77c" - a sentence that refutes
    // itself. `ScriptDescription.refusal` states which of the two it is.
    return refused(
      ScriptDecompileRefusal.decode,
      '${description.refusal} The names in it are what the text would be written from, so a '
      'payload this app cannot trust offers no text',
    );
  }

  // The forms the document is written in, most readable first. Each is measured; the first that
  // reproduces the body is the text, and every earlier one that failed is named in `notes` with
  // the instruction where it diverged. `unknown` is only offered when the parser accepts the type.
  final acceptsUnknown = scriptTypeNamed('unknown', const {}) != null;
  final forms = <_Form>[
    if (acceptsUnknown)
      const _Form(readable: true, spellUnknown: true, label: 'the readable form'),
    _Form(
      readable: true,
      spellUnknown: false,
      label: acceptsUnknown
          ? 'the readable form, spelling an unknown value as number'
          : 'the readable form',
    ),
    const _Form(readable: false, spellUnknown: false, label: 'the plain form'),
  ];
  final properties = header.properties;
  final demoted = <String>[];
  ScriptDecompileRefusal? firstRefusal;
  for (final form in forms) {
    final synthesis = _Synthesis(
      disassembly: disassembly,
      description: description,
      readable: form.readable,
      spellUnknown: form.spellUnknown,
      dictTypes: dictTypes,
      fieldTypes: fieldTypes,
    );
    final built = synthesis.run();
    if (built.refusal != null) {
      firstRefusal ??= ScriptDecompileRefusal(
        name: built.refusal!.name,
        message: built.refusal!.message,
        instruction: built.refusal!.instruction,
        byteOffset: built.refusal!.byteOffset,
      );
      demoted.add(
        '${form.label} cannot be built - ${built.refusal!.message}'
        '${built.refusal!.instruction == null ? '' : ' (instruction '
                  '${built.refusal!.instruction})'} - so this text is the plain form',
      );
      continue;
    }
    final text = built.text!;
    lastCandidateText = text;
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
      lastCandidateImage = lowering.compiled ?? optimized.compiled;
      demoted.add(_demotion(form, lowering, optimized, disassembly));
      continue;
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
      notes: [...built.notes, ...demoted],
    );
  }
  if (firstRefusal != null && demoted.isEmpty) {
    return refused(
      firstRefusal.name,
      firstRefusal.message,
      instruction: firstRefusal.instruction,
      byteOffset: firstRefusal.byteOffset,
    );
  }
  // Nothing reproduced the body. The verdict names the first divergent instruction of the plain
  // form - the form with the fewest choices in it, so the divergence is the body's own shape.
  final plainSynthesis = _Synthesis(
    disassembly: disassembly,
    description: description,
    readable: false,
    spellUnknown: false,
    dictTypes: dictTypes,
    fieldTypes: fieldTypes,
  );
  final plain = plainSynthesis.run();
  if (plain.refusal != null) {
    return refused(
      plain.refusal!.name,
      plain.refusal!.message,
      instruction: plain.refusal!.instruction,
      byteOffset: plain.refusal!.byteOffset,
    );
  }
  final lowering = verifyScriptRoundTrip(
    image: image,
    text: plain.text!,
    fields: plainSynthesis.fields,
    properties: properties,
  );
  final optimized = verifyScriptRoundTrip(
    image: image,
    text: plain.text!,
    fields: plainSynthesis.fields,
    properties: properties,
    optimize: true,
  );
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

/// One sentence saying what a form that did not reproduce the body lost, and where.
String _demotion(
  _Form form,
  ScriptRoundTrip lowering,
  ScriptRoundTrip optimized,
  ScriptDisassembly disassembly,
) {
  final diverged = lowering.firstDivergence ?? optimized.firstDivergence;
  final why = lowering.refusalText ?? optimized.refusalText;
  final String where;
  if (diverged == null) {
    where = why == null ? 'it compiled' : 'it does not compile ($why)';
  } else {
    final instruction = diverged < disassembly.instructions.length
        ? disassembly.instructions[diverged]
        : null;
    where = 'instruction $diverged'
        '${instruction == null ? '' : ' (${instruction.mnemonic}'
                  '${instruction.parameterText.isEmpty ? '' : ' ${instruction.parameterText}'})'}';
  }
  return '${form.label} does not reproduce the body - it differs first at $where - so this '
      'text is the plain form';
}

/// One way of writing the recovered document: the readable grammar of the language, or the plain
/// instruction-per-statement shape. See the library note on why both are measured.
class _Form {
  const _Form({
    required this.readable,
    required this.spellUnknown,
    required this.label,
  });

  /// Dedent blocks, `for`, `else if`, declarations with their initial value, no trailing `end`.
  final bool readable;

  /// Declare a value whose type the stream does not fix as `unknown` (`Script Language.md`, card
  /// t_e3198576) rather than `number`.
  final bool spellUnknown;

  /// How the form is named in a demotion note.
  final String label;
}

// ---------------------------------------------------------------------------
// Synthesis: instructions to a document
// ---------------------------------------------------------------------------

/// One body cell or a run of them: the declaration the text states for it.
///
/// [name] and [type] are assigned by the planning pass ([_Synthesis._planNames],
/// [_Synthesis._planTypes]); `c$base`/`number` are only what stands there before planning runs.
class _Slot {
  _Slot(this.base, this.cells)
    : name = 'c$base',
      type = cells > 1 ? 'vector<$cells>' : 'number';

  final int base;
  final int cells;

  /// The name the declaration and every reference states.
  String name;

  /// The type the declaration states: `vector<n>` for a run, else a scalar type word.
  String type;

  /// The rows and columns a `matrix<r, c>` run holds, when the body itself says the run is one: a
  /// field it is read from or written to whose `ValueInfo` states a matrix of this run's own
  /// element count. Null for every other run.
  int? matrixRows;
  int? matrixColumns;

  /// True when this run is one frame cell of a local function: its declaration belongs inside the
  /// function body, not at the top of the text.
  bool inFunction = false;

  /// True once the function's own text has declared this frame run, so the `Copy` that fills it is
  /// written as the declaration and a later `Copy` into it is an assignment.
  bool declared = false;

  bool get isContainer => cells > 1;

  bool get isMatrix => matrixRows != null && matrixColumns != null;

  String typed() => isMatrix
      ? 'matrix<$matrixRows, $matrixColumns> $name'
      : isContainer
      ? 'vector<$cells> $name'
      : '$type $name';
}

/// One local function the description block names: the instruction span its body occupies, the
/// frame the body works in, and the slots that frame is cut into.
///
/// A `Call` carries the body's first instruction index, and the description block's
/// `localFunction` record (kind 2) names it and states the words the caller pushes and the words
/// the callee leaves. Those two facts are the whole of what a call site needs.
class _FunctionSpan {
  _FunctionSpan({
    required this.start,
    required this.end,
    required this.name,
    this.inCount = 0,
    this.outCount = 0,
  });

  /// The body's first instruction index - what a `Call` names.
  final int start;

  /// One past the body's last instruction.
  final int end;

  final String name;

  /// Words the caller pushes, the frame base included.
  final int inCount;

  /// Words the callee leaves on the stack.
  final int outCount;

  /// The frame's first cell, as the `PullN` prologue's `PushImm` states it.
  int? frameBase;

  /// Words `PullN` lands: the parameter cells.
  int pullCount = 0;

  /// One past the frame's last cell, from every cell the body names.
  int frameEnd = 0;

  /// The runs of the frame that are parameters, in the order the prologue pulled them.
  final List<_Slot> parameters = [];

  /// The runs of the frame the body allocates for itself.
  final List<_Slot> locals = [];

  /// The runs the body leaves at its `Return`, in the order it pushes them: the header's result
  /// list. Empty when the function leaves nothing.
  final List<_Slot> results = [];

  bool covers(int index) => index >= start && index < end;

  bool holdsCell(int cell) =>
      frameBase != null && cell >= frameBase! && cell < frameEnd;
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
    required this.offset,
    required this.fieldCells,
  });

  /// The link index an access operand's high byte carries.
  final int index;

  /// The field's `BlockInfo` word.
  final int blockInfo;

  /// Cells the field spans.
  final int cells;

  /// The cells the whole field holds, from the alias record: a one-cell link into a six-cell
  /// field is an element access, and [cells] (the link's own length) cannot tell the two apart.
  final int fieldCells;

  /// Byte offset into the field's value: 4 per cell. An element access is a link of its own
  /// (`_elementLink` in `script_program_compiler.dart`), so this is the only place the element
  /// index survives - the description record names the field, never the cell.
  final int offset;

  /// The alias name the description block records, or null when the record's name is empty.
  final String? name;

  /// `@Block.Field`, as the text writes it.
  final String at;

  /// How a value of the field is written in an expression: the alias name.
  final String written;

  /// True when the field is written inline (`@Block.Field = value`), because its record has no
  /// name.
  bool get inline => name == null;

  /// The text a one-cell access to this link is written as: the alias name, subscripted by the
  /// element the link's own byte offset names when the field holds more than one cell.
  ///
  /// A container's element is a link of its own (`_elementLink`), so the offset is the element:
  /// `gyro[1]` reads the link at byte 4, and writing `gyro` for it would state the whole vector
  /// where the body moves one cell.
  String get element =>
      fieldCells > 1 ? '$written[${offset ~/ 4}]' : written;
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
  const _Value(
    this.text, {
    this.prec = _primary,
    this.cell,
    this.colourBytes,
  });

  /// The expression text, without outer parentheses.
  final String text;

  /// Its precedence: `_primary` 8, unary 7, `*` `/` 6, `+` `-` 5, relational 4, equality 3, `&&`
  /// 2, `||` 1. An operand of a tighter operator needs no parentheses.
  final int prec;

  /// The cell index this value is, when it is one cell of the body.
  final int? cell;

  /// The four bytes of a colour this walk is building, when it is one in progress: `BytePut` writes
  /// one byte of a cell per instruction (`Script.md:180`), and `colour(r, g, b, a)` is the only
  /// spelling the language has for the result. A null entry is a byte not written yet; the list is
  /// null once the colour is complete (its text is then the call) and on every other value.
  final List<String?>? colourBytes;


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

  /// For an `if`: the `Jump` that ends the then arm and skips the else arm. A first `if` that
  /// becomes the parent's `else if` hands its own arm's `Jump` to the parent block, so the field is
  /// the one piece of an open block the walk adjusts.
  int? jumpAt;

  /// For a loop: the `Jump` at the back edge.
  final int? backEdge;
}

enum _OpenKind { ifThen, loop }

/// Builds the document from one decoded body.
class _Synthesis {
  _Synthesis({
    required this.disassembly,
    required this.description,
    this.readable = true,
    this.spellUnknown = false,
    this.dictTypes = const {},
    this.fieldTypes = const {},
  });

  final ScriptDisassembly disassembly;
  final ScriptDescription? description;

  /// True when the text is written the way the language is written: dedent blocks, `for`, `else
  /// if`, a declaration carrying its initial value, and no trailing `end`.
  final bool readable;

  /// True when a value whose type the stream does not fix is declared `unknown` rather than
  /// `number`.
  final bool spellUnknown;

  /// A field's `ValueInfo` data type by field address, when the caller has the register metadata:
  /// a cell assigned from that field takes the field's own type.
  final Map<int, int> fieldTypes;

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

  /// The bracketed literals the body writes into its own cell runs, by the first instruction of
  /// each `PushImm offset; PushImm destination; CopyFromConst n` cluster.
  final Map<int, _LiteralRun> literalRuns = {};

  /// Why a `CopyFromConst` cluster is not written, by the `CopyFromConst` instruction's index.
  final Map<int, String> literalProblems = {};

  /// The data-section offsets a literal cluster's words occupy. Their constant declarations are
  /// suppressed: a declared word is pooled at compile start, so restating a literal's words would
  /// put a second copy after the literal and move every offset the body carries.
  final Set<int> literalCovered = {};

  /// The instruction the walk resumes at, when a step covered a span of its own.
  int _resume = 0;

  /// The `If` shapes, by the `If` instruction's index.
  final Map<int, _IfShape> ifShapes = {};

  /// The `While` shapes, by the `While` instruction's index.
  final Map<int, _WhileShape> whileShapes = {};

  /// The `for` shapes the readable form writes, by the `While` instruction's index.
  final Map<int, _ForShape> forShapes = {};

  /// For an `If` that opens an `else` arm: the `If` whose arm it is, so the two are one `else if`.
  final Map<int, int> elseIfOf = {};

  /// The `Jump` indices that end a then arm whose else arm opens an `else if`: the walk writes no
  /// `else:` line there, because the nested `If` writes `else if (...)` itself.
  final Set<int> collapsedJumps = {};

  /// The slot bases a `for` header declares, so they are not declared at the top as well.
  final Set<int> forCounters = {};

  /// The stack slot base a `for`'s step assignment stores to, by the `Store` instruction index.
  final Map<int, int> forStepStore = {};

  /// The value each slot is declared with, by slot base: a store the body makes in its prologue,
  /// written as the declaration's initialiser instead of a statement of its own.
  final Map<int, String> slotInit = {};

  /// The first instruction the walk states: the instructions before it were folded into the
  /// declarations.
  int _start = 0;

  /// The local functions the description block names, in the order it names them.
  final List<_FunctionSpan> functionSpans = [];

  /// The local function whose body starts at an instruction index - what a `Call` names.
  final Map<int, _FunctionSpan> functionAt = {};

  /// The indentation the walk's own lines start from: 0 in the main body, 1 inside a function.
  int _indentBase = 0;

  /// The local function whose body the walk is inside, so `Return` and a result store can name
  /// its counts. Null in the main body.
  _FunctionSpan? _currentSpan;

  /// The `for` headers the walk has written, innermost last: each cannot be completed until the
  /// assignment that steps its counter is reached.
  final List<_ForPending> _pendingFors = [];

  _Built run() {
    _planFunctions();
    final refusal = _prepare();
    if (refusal != null) return _Built(refusal: refusal);
    _planSlots();
    _bindFunctionSlots();
    _planControl();
    _planForShapes();
    _planElseIf();
    _planCellNames();
    _planConstantNames();
    _planTypes();
    _planLiteralRuns();
    _planPrologue();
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

  /// The local functions the description block names: the instruction span each body occupies and
  /// the frame it works in.
  ///
  /// A `Call` carries the body's first instruction index, and the block's `localFunction` record
  /// states the callee's name and the words the caller pushes and the callee leaves. A span ends
  /// where the next function starts, or at the body's end - the layout `_layoutFunctions` writes,
  /// which puts every frame after the main body's cells. The two facts name a region of this image
  /// without the function table the body no longer carries (`Script.md:291`).
  void _planFunctions() {
    final block = description;
    if (block == null || !block.isVerified) return;
    final records = block.localFunctions;
    if (records.isEmpty) return;
    final starts = records.keys.toList()..sort();
    for (var i = 0; i < starts.length; i++) {
      final start = starts[i];
      final record = records[start]!;
      final span = _FunctionSpan(
        start: start,
        end: i + 1 < starts.length
            ? starts[i + 1]
            : disassembly.instructions.length,
        name: record.name,
        inCount: record.inCount,
        outCount: record.outCount,
      );
      _readFrame(span);
      functionSpans.add(span);
      functionAt[start] = span;
    }
  }

  /// The frame a function's body works in: its prologue's `PullN` states how many words it lands,
  /// and every cell the body names lies inside one run that starts at the frame's first cell - the
  /// caller pushes that cell as a literal before the arguments, so it is the lowest cell the body
  /// or its call site names.
  void _readFrame(_FunctionSpan span) {
    final instructions = disassembly.instructions;
    if (span.start < instructions.length) {
      final first = instructions[span.start];
      if (first.mnemonic == 'PullN') span.pullCount = first.resolved ?? 0;
    }
    // The call site pushes one word per `in_count` the record states, and the FIRST of them is the
    // frame base (`_call`: `_pushLiteral(compiler._frameBase[function]!)` before the arguments), so
    // the deepest word of that run is the base - no guess. The frame's last cell is the highest the
    // body names: a cell it pushes or stores, or a run a `Copy` moves.
    var base = -1;
    var high = -1;
    void note(int cell) {
      if (cell > high) high = cell;
    }

    for (final at in instructions) {
      if (at.mnemonic != 'Call' || at.resolved != span.start) continue;
      final firstPushed = at.index - span.inCount;
      if (firstPushed < 0) continue;
      final push = instructions[firstPushed];
      if (push.mnemonic != 'PushImm') continue;
      final cell = push.resolved;
      if (cell == null) continue;
      if (base < 0 || cell < base) base = cell;
    }
    for (var i = span.start; i < span.end; i++) {
      final at = instructions[i];
      if (at.mnemonic == 'Push' || at.mnemonic == 'Store') {
        final cell = at.resolved;
        if (cell != null) note(cell);
      } else if (at.mnemonic == 'Copy' && i >= 2) {
        final cells = at.resolved ?? 0;
        for (final operand in [
          disassembly.instructions[i - 2],
          disassembly.instructions[i - 1],
        ]) {
          final cell = operand.resolved;
          if (cell != null) note(cell + cells - 1);
        }
      }
    }
    if (base < 0 || high < base) return;
    span.frameBase = base;
    span.frameEnd = high + 1;
  }

  /// Cuts each function's frame into the runs its own text declares: the parameters the header
  /// lists (the cells the prologue's `PullN` lands) and the locals the body allocates.
  ///
  /// The header's parameter list is the object the call site's arguments are grouped by, so a frame
  /// whose runs cannot be cut at the parameter boundary is a frame this reader cannot state - and
  /// the note says so rather than writing a header that splits one parameter in two.
  void _bindFunctionSlots() {
    for (final span in functionSpans) {
      final base = span.frameBase;
      if (base == null) continue;
      final parametersEnd = base + span.pullCount;
      for (final slot in slots) {
        if (slot.base < base || slot.base >= span.frameEnd) continue;
        slot.inFunction = true;
        if (slot.base < parametersEnd) {
          if (slot.base + slot.cells > parametersEnd) {
            notes.add(
              'the frame run at cell ${slot.base} of "${span.name}" straddles the end of its '
              'parameter cells ($parametersEnd), so its header cannot state the parameters',
            );
            continue;
          }
          span.parameters.add(slot);
        } else {
          span.locals.add(slot);
        }
      }
    }
  }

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
      final callee = at.mnemonic == 'Call' ? functionAt[at.resolved] : null;
      final named = callee == null
          ? ''
          : ' `${callee.name}` (${callee.inCount} in, ${callee.outCount} out)';
      final parameter = at.parameterText.isEmpty ? '' : ' (${at.parameterText})';
      return _BuildRefusal(
        ScriptDecompileRefusal.unsupported,
        '${at.mnemonic}$parameter$named ${scriptOpcodeSentence(at.mnemonic)}',
        instruction: at.index,
        byteOffset: at.byteOffset,
      );
    }
    _planLinks();
    return null;
  }

  /// The first instruction whose mnemonic this synthesis does not write, or null.
  int? _firstUnsupported() {
    for (var i = 0; i < disassembly.instructions.length; i++) {
      if (!scriptOpcodeStated(disassembly.instructions[i].mnemonic)) return i;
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
    // The field's whole byte span, from every link into it. An element access is a link of four
    // bytes at the element's own offset (`_elementLink`), so taking the binding's size from one
    // link states FOUR bytes for a six-cell field read one cell at a time - and the recompile then
    // holds `gyro` as one cell and refuses `gyro[0]`. The span is also what keeps a one-byte row
    // (`bool`, `Enum`) at one byte, which `cells * 4` would not.
    final span = <int, int>{};
    for (final link in disassembly.links) {
      final end = link.offset + link.length;
      if (end > (span[link.blockInfo] ?? 0)) span[link.blockInfo] = end;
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
        offset: link.offset,
        fieldCells: entry?.length ?? cells,
      );
      final binding = ScriptFieldBinding(
        target: link.blockInfo,
        // The record's own field name, EMPTY included: a dynamic row its `.DN_` file leaves
        // unnamed has no name to state, and the recompile has to write that same record back
        // (`_recordFieldName` falls back to this name). The block is still named, so the address
        // is the owner's form - `@Right_Eye.3.Colour_1`.
        name: entry?.fieldName ?? '',
        // The ROW's own `ValueInfo` type when the caller states it, or the field's. It is not a
        // decoration: the round-trip compile reads the type off this binding, so a bool row typed
        // `number` lowers `1` to the pooled Q16.16 word 65536 where the body wrote the immediate
        // 1, and the text is refused for a difference the map invented. `number` stays the answer
        // only when the metadata states nothing.
        type: fieldTypes[link.blockInfo] ??
            fieldTypes[link.blockInfo & ~0xFF] ??
            DataType.number.value,
        // The field's whole BYTE span, summed from all its links: a one-byte row (`bool`, `Enum`)
        // stays one byte, and a six-cell field read one element at a time is six cells rather than
        // the four bytes of the one link that created the binding.
        size: span[link.blockInfo] ?? link.length,
      );
      final type = (link.blockInfo >> 22) & 0x3FF;
      final field = (link.blockInfo >> 8) & 0xFF;
      final key = link.blockInfo & 0xFF;
      final blockName = entry?.blockName ?? '';
      final fieldName = entry?.fieldName ?? '';
      if (blockName.isNotEmpty) {
        // The spelling the text writes, keyed exactly as the record names it: `Block.Field` when
        // the row has a name, `Block.` when it does not (the same convention `scriptFieldsFromSites`
        // uses - the compile learns a block's name from it and leaves the unnamed row a number).
        // A named block with an unnamed field is the ordinary case on a dynamic block: the entry
        // carries the block's own name and a label, never a row name.
        final written =
            '$blockName.${fieldName.isEmpty ? '' : fieldName}';
        fields.putIfAbsent(written, () => binding);
      }
      // One entry per KEY, spelled the way the language writes an address - the key as the last
      // component (`@Right_Eye.3.4`), never as a subscript (owner, 2026-12-06). The spelling is
      // neither what the text writes nor what the round-trip compile looks up: a reference
      // resolves through the block's rows, and those are read off each binding's own `BlockInfo`
      // (the key byte included). What it must be is DISTINCT per key, so every key the body links
      // keeps its own binding in this map. The INSTANCE is part of the spelling for exactly that
      // reason: two blocks of one type both hold a field 7, and `@1008.7.0` would keep only the
      // last block's row - the other block's dictionary then had no key-0 marker and the recompile
      // refused a name the text had just written (card t_be68669e).
      final instance = (link.blockInfo >> 16) & 0x3F;
      fields['@$type.$instance.$field.$key'] = binding;
    }
    // A dictionary field's key 0 is the marker that STATES the field's dict type, and the text this
    // synthesis writes names entries by NAME when the type is known (`_atLabel`) - so the map the
    // round-trip compile resolves that name against has to state the type too. The marker's row has
    // no value (size 0), so it is added only where the body itself has no binding for that key.
    for (final dict in dictTypes.entries) {
      if (!isRenderDictType(dict.value)) continue;
      final type = (dict.key >> 22) & 0x3FF;
      final instance = (dict.key >> 16) & 0x3F;
      final field = (dict.key >> 8) & 0xFF;
      final marker = ScriptFieldBinding(
        target: dict.key,
        name: 'f$field',
        type: dict.value,
        size: 0,
      );
      // Added under the DOTTED key-0 address, so a body that links that key itself keeps its own
      // binding (the map gains no second spelling of the same address). The instance is part of it
      // for the same reason as above: `@1008.7.0` named both eyes' field 7.
      fields.putIfAbsent('@$type.$instance.$field.0', () => marker);
    }
  }

  /// The `@Block.Field` a link is written as: the stored names folded to their written form, the
  /// block's name with the field's NUMBER when the row has no name of its own, or the numeric
  /// `@type.instance.field` when the description block names no block.
  ///
  /// A link to a KEY of the field carries the key byte in its `BlockInfo`, and the text has to say
  /// which key or the round trip would link key 0 instead (`@Block.Field.Size`, card t_74c7dd6f).
  /// A key is the address' last COMPONENT, never a subscript (owner, 2026-12-06; card t_10773674):
  /// when the field's dict type is known the entry is written by its NAME, because that is the
  /// contract - a key index can move between setups; otherwise the index is written, which is the
  /// only spelling the image alone can support, and it is still exact.
  ///
  /// The components mix freely (`_fieldAndKey`, "a field is a name or a whole number"): a dynamic
  /// block's row can have NO name - the record states nothing for it - while the BLOCK is named.
  /// That is the owner's own address, `@Right_Eye.3.Colour_1`: the block by name, the row by
  /// number, the key by name. Writing the whole address numerically there would throw away the one
  /// name the record states. A name the record DOES state is a name even when it reads `Field 0`
  /// (the `.DN_` file is the only place a dynamic name lives, and a stored name is the user's).
  String _atLabel(int blockInfo, ScriptDescriptionEntry? entry) {
    final type = (blockInfo >> 22) & 0x3FF;
    final instance = (blockInfo >> 16) & 0x3F;
    final field = (blockInfo >> 8) & 0xFF;
    // A record names a field only when the metadata states a name for it. A dynamic row's name
    // comes from the block's `.DN_` file (the only place it lives now, firmware card t_4d44fe39);
    // a row that file leaves blank has NO name, and is written numerically. A name that begins
    // with a numeral cannot be written at all, so it is written numerically too.
    final blockNamed =
        entry != null &&
        entry.blockName.isNotEmpty &&
        scriptAddressNameWritable(entry.blockName);
    final fieldNamed =
        entry != null &&
        entry.fieldName.isNotEmpty &&
        scriptAddressNameWritable(entry.fieldName);
    final base = blockNamed && fieldNamed
        ? '@${writeScriptName(entry.blockName)}.${writeScriptName(entry.fieldName)}'
        : blockNamed
        ? '@${writeScriptName(entry.blockName)}.$field'
        : '@$type.$instance.$field';
    final key = blockInfo & 0xFF;
    if (key == 0) return base;
    final dictType = dictTypes[blockInfo & ~0xFF];
    if (dictType != null && isRenderDictType(dictType)) {
      final names = renderDictKeyNames(dictType)!;
      if (key < names.length) return '$base.${writeScriptName(names[key])}';
    }
    return '$base.$key';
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
      } else if (instruction.mnemonic == 'Copy' && i >= 2) {
        // `PushImm source; PushImm destination; Copy n` copies a WHOLE run (`_containerAssign`),
        // so both ends are n-cell runs - the only statement the body makes about the shape of a
        // function's frame, which the image states nowhere else.
        final cells = instruction.resolved ?? 0;
        if (cells <= 1) continue;
        for (final operand in [
          disassembly.instructions[i - 2],
          disassembly.instructions[i - 1],
        ]) {
          final base = operand.resolved;
          if (operand.mnemonic != 'PushImm' || base == null) continue;
          runs.putIfAbsent(base, () => cells);
        }
      } else if (instruction.mnemonic == 'CopyFromConst' && i >= 2) {
        // `PushImm offset; PushImm destination; CopyFromConst n` writes a bracketed literal into
        // one n-cell run of the body's own cells (`_writeLiteralWords`), so the destination is a
        // run of n even when nothing else in the body moves it whole.
        final cells = instruction.resolved ?? 0;
        if (cells <= 1) continue;
        final destination = disassembly.instructions[i - 1];
        final base = destination.resolved;
        if (destination.mnemonic != 'PushImm' || base == null) continue;
        runs.putIfAbsent(base, () => cells);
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

  // -- names, types, flow -------------------------------------------------------------------

  /// Names every slot from the role the instruction stream gives it.
  ///
  /// Authority first: the description block's own `cell` records are the author's names, and a
  /// body that carries them is named exactly as it was written. Otherwise the role decides, and a
  /// bare index is the last resort - `c0` says nothing, while `previousLux` says the cell a loop
  /// assigns from `lux` and compares with it.
  void _planCellNames() {
    final recorded = <int, String>{};
    final names = description?.cellNames;
    if (names != null) {
      for (final entry in names.entries) {
        if (_writableName(entry.value)) recorded[entry.key] = entry.value;
      }
    }
    for (final slot in slots) {
      final fromBlock = recorded[slot.base];
      final facts = _SlotUse.read(this, slot);
      slotUse[slot.base] = facts;
      if (fromBlock != null) {
        slot.name = _unique(fromBlock, 'c${slot.base}');
        continue;
      }
      if (forCounters.contains(slot.base)) {
        // A counter the `for` header declares: the loop's own index, named for that role.
        slot.name = _unique('loopIndex', 'c${slot.base}');
        continue;
      }
      slot.name = _unique(_slotRole(slot, facts), 'c${slot.base}');
    }
  }

  /// What each slot's stores say about it, by slot base: the reading the names come from, kept so
  /// the constant names can ask the same question (is this cell's arithmetic stepped?).
  final Map<int, _SlotUse> slotUse = {};

  /// The role-derived name of one slot, from [_SlotUse]'s reading of its stores.
  String _slotRole(_Slot slot, _SlotUse facts) {
    if (slot.isContainer) {
      // A run is filled by one container access, not by a store of a single field: the read move
      // that covers the whole run is what names it.
      for (final move in moves.values) {
        if (move.read != null &&
            move.cellBase == slot.base &&
            move.cells == slot.cells) {
          return '${move.read!.written}Value';
        }
      }
      final alias = facts.alias;
      if (alias != null) return '${alias}Value';
      return 'value${slot.base}';
    }
    final alias = facts.alias;
    if (alias != null) {
      // A cell a loop fills from a field and compares with that same field holds the earlier
      // reading: `lux == previousLux` is what `ReadField; Push cell; Equal` states.
      return facts.comparesWithAlias ? 'previous${_capitalised(alias)}' : '${alias}Value';
    }
    if (facts.elementOf != null) {
      final owner = slotOf[facts.elementOf!]?.name ?? 'c${facts.elementOf}';
      return '${owner}Element${facts.element}';
    }
    final scaled = facts.scaledSource;
    if (scaled != null) return '${scaled}Term';
    // A counter that is zeroed, stepped by a constant and tested against another constant is a run
    // of consecutive passes; one that is only stepped is still a count.
    if (facts.selfStep && facts.zeroed && facts.comparedWithConstant) {
      return 'passStreak';
    }
    if (facts.selfStep) return 'stepCount';
    // A value the body adds another cell to each pass is a running total, unless it is also
    // bounded by a constant - then it is a position the loop steps and tests.
    if (facts.selfCell) {
      return facts.comparedWithConstant ? 'phase' : 'runningTotal';
    }
    if (facts.onlySignedConstants && facts.constantStore && facts.negatedStore) {
      return 'direction';
    }
    return 'value${slot.base}';
  }

  /// Names every data word, from the same authority: the description block's `constant` records,
  /// then the role, then an index.
  ///
  /// The role is the one a reader would give the word from the line it stands in: the bound a
  /// value is compared against (`luxCeiling`, `luxFloor`), the level a field is set to
  /// (`brightnessHigh`/`brightnessLow`, ordered by value), the step a counter adds
  /// (`passStreakStep`), or the factor an expression scales by (`driftScale`).
  void _planConstantNames() {
    final recorded = description?.constantNames ?? const <int, String>{};
    final byWord = <int, String>{};
    // The words pushed straight into one field, so a set of levels can be ordered by value.
    final storedInto = <int, List<int>>{};
    final instructions = disassembly.instructions;
    for (var i = 0; i < instructions.length; i++) {
      final instruction = instructions[i];
      if (instruction.mnemonic != 'PushConst') continue;
      final word = instruction.resolved;
      if (word == null) continue;
      if (byWord.containsKey(word)) continue;
      final next = _skipForward(instructions, i + 1);
      if (next >= instructions.length) continue;
      // `-K` is the same constant stated with a sign, so a `Negate` between the word and its
      // consumer does not hide the role: `x <= -K` still bounds x.
      var consumerAt = next;
      if (instructions[consumerAt].mnemonic == 'Negate') {
        consumerAt = _skipForward(instructions, consumerAt + 1);
        if (consumerAt >= instructions.length) continue;
      }
      final consumer = instructions[consumerAt].mnemonic;
      final below = _valueBelow(this, i);
      final belowName = below == null ? null : _valueLabel(this, below);
      switch (consumer) {
        case 'Less':
        case 'LessOrEqual':
          if (belowName != null) byWord[word] = '${belowName}Ceiling';
          break;
        case 'Greater':
        case 'GreaterOrEqual':
          if (belowName != null) byWord[word] = '${belowName}Floor';
          break;
        case 'Equal':
        case 'NotEqual':
          if (belowName != null) byWord[word] = '${belowName}Match';
          break;
        case 'WriteField':
          final link = links[_accessLink(instructions[consumerAt].parameterWord)];
          if (link != null) {
            storedInto.putIfAbsent(link.index, () => []).add(word);
            // Classified, with no role of its own yet: the field's levels are named below, as a
            // set, because which one is "high" is a fact about the whole set.
            byWord[word] = '';
          }
          break;
        case 'Add':
        case 'Subtract':
          // `x = x + K` / `x = x - K`: the constant is the cell's own step.
          final after = _skipForward(instructions, consumerAt + 1);
          final target = after < instructions.length &&
                  instructions[after].mnemonic == 'Store'
              ? instructions[after].resolved
              : null;
          if (below != null && below.cell != null && target == below.cell) {
            byWord[word] = '${_valueLabel(this, below)}Step';
          }
          break;
        case 'Multiply':
        case 'Divide':
          if (belowName != null) byWord[word] = '${_withoutElement(belowName)}Scale';
          break;
        case 'Store':
          // The constant IS the value the store writes, so the cell it lands in names it: a step
          // when that cell adds a constant to itself, a level when it is simply set to it.
          final target = instructions[consumerAt].resolved;
          if (target != null) {
            final stepped = slotUse[target]?.selfStep ?? false;
            byWord[word] =
                '${_cellRef(target)}${stepped ? 'Step' : 'Level'}';
          }
          break;
        case 'Push':
        case 'ReadField':
          // `K * value`: the constant is the multiplier, and the value above it is the subject.
          final then = _skipForward(instructions, consumerAt + 1);
          final above = _valueOf(this, next);
          final aboveName = above == null ? null : _valueLabel(this, above);
          if (aboveName != null &&
              then < instructions.length &&
              (instructions[then].mnemonic == 'Multiply' ||
                  instructions[then].mnemonic == 'Divide')) {
            byWord[word] = '${_withoutElement(aboveName)}Scale';
          }
          break;
      }
    }
    // A set of levels one field is set to is ordered by value: the largest is the high end.
    for (final entry in storedInto.entries) {
      final link = links[entry.key];
      if (link == null) continue;
      final words = entry.value.toSet().toList()
        ..sort(
          (a, b) => disassembly.dataWords[b]
              .toSigned(32)
              .compareTo(disassembly.dataWords[a].toSigned(32)),
        );
      final field = _fieldShort(link);
      for (var i = 0; i < words.length; i++) {
        final name = switch (words.length) {
          1 => '${field}Value',
          2 => i == 0 ? '${field}High' : '${field}Low',
          3 => i == 0
              ? '${field}High'
              : i == 1
              ? '${field}Mid'
              : '${field}Low',
          _ => i == 0
              ? '${field}High'
              : i == words.length - 1
              ? '${field}Low'
              : '${field}Value$i',
        };
        byWord[words[i]] = name;
      }
    }
    for (var word = 0; word < disassembly.dataWords.length; word++) {
      final fromBlock = recorded[word];
      final role = byWord[word];
      constName[word] = _unique(
        fromBlock != null && _writableName(fromBlock) ? fromBlock : '',
        role == null || role.isEmpty ? 'constant$word' : role,
      );
    }
  }

  /// Declares each value with the type the outputs give it, and says `unknown` where they give
  /// none - the Owner ruling of 2026-12-06: a wrong type is worse than a stated unknown.
  void _planTypes() {
    final untyped = <String>[];
    final types = _cellTypes();
    for (final slot in slots) {
      if (slot.isContainer) {
        slot.type = _containerType(slot);
        continue;
      }
      final known = types[slot.base];
      if (known != null) {
        slot.type = known;
        continue;
      }
      slot.type = spellUnknown ? 'unknown' : 'number';
      if (!spellUnknown) untyped.add(slot.name);
    }
    if (untyped.isNotEmpty) {
      notes.add(
        'the stream does not fix the type of ${untyped.join(', ')}, and the language does not '
        'accept `unknown` yet (Script Language.md:24, card t_e3198576), so the declaration states '
        '`number` - the cells are raw either way, so the bytes are the same',
      );
    }
  }

  /// The declared type of a run, from the shape the body itself states for it.
  ///
  /// A run's WIDTH is its own cell count and nothing else, so `vector<n>` is always exact. Its
  /// shape is `matrix<r, c>` when the body moves the run whole to or from a field whose `ValueInfo`
  /// states a matrix of exactly this many elements - a 24 B `matrix<2, 3>` row (`0x0212`, six
  /// cells) is the one fact an image can carry about a matrix. Without that fact the run is a flat
  /// `vector<n>`, never a guess at rows and columns.
  String _containerType(_Slot slot) {
    // A run the body addresses one cell at a time (`x[1] = ...`) is a flat vector in the source,
    // whatever a field it also moves to declares about rows and columns: the language subscripts a
    // matrix as `m[row, column]` (`Script Language.md:134`), never by one index.
    if (_runIsIndexed(slot)) return 'vector<${slot.cells}>';
    for (final move in moves.values) {
      if (move.cellBase != slot.base || move.cells != slot.cells) continue;
      final link = move.read ?? move.write;
      if (link == null) continue;
      final dataType = fieldTypes[link.blockInfo] ?? fieldTypes[link.blockInfo & ~0xFF];
      if (dataType == null) continue;
      final shape = valueShapeOfType(dataType);
      if (shape == null || !shape.matrix) continue;
      if (shape.elements != slot.cells) continue;
      slot.matrixRows = shape.rows;
      slot.matrixColumns = shape.cols;
      return 'matrix<${shape.rows}, ${shape.cols}>';
    }
    return 'vector<${slot.cells}>';
  }

  /// True when the body names one cell of the run on its own - a `Push` or a `Store` of a cell in
  /// it that no container move covers - so the run is subscripted (`x[1]`) and is a flat vector.
  bool _runIsIndexed(_Slot slot) {
    final instructions = disassembly.instructions;
    final inMove = <int>{};
    for (final move in moves.values) {
      for (var at = move.first; at <= move.last; at++) {
        inMove.add(at);
      }
    }
    for (var i = 0; i < instructions.length; i++) {
      if (inMove.contains(i)) continue;
      final instruction = instructions[i];
      if (instruction.mnemonic != 'Push' && instruction.mnemonic != 'Store') continue;
      final cell = instruction.resolved;
      if (cell == null) continue;
      if (cell >= slot.base && cell < slot.base + slot.cells) return true;
    }
    return false;
  }

  /// Plans the bracketed literals the body writes into its own cells.
  ///
  /// `_writeLiteralWords` (`script_program_compiler.dart`) lowers a container literal whose
  /// destination is a body cell run - not a field alias - as `PushImm offset` (the literal's first
  /// word in the data section), `PushImm cell` (the destination run's base) and
  /// `CopyFromConst n`. Those three instructions ARE the source line `a = [1, 2, 3]`, so one
  /// cluster is one statement, and the words it moves are read from the data section at the offset
  /// the body itself carries.
  ///
  /// The data section is laid out by the compile in two parts: every declared constant, in
  /// declaration order, and then the words each literal appends where its statement stands. A text
  /// restates the constants as `const number` declarations at the top, so a literal's own words
  /// must be exactly the TAIL of the section, in body order - otherwise the recovered text would
  /// pool a second copy after them and every offset would move. A body whose literal words are not
  /// that tail is refused rather than written with a shifted data section.
  void _planLiteralRuns() {
    final instructions = disassembly.instructions;
    final candidates = <int, _LiteralRun>{};
    final problems = <int, String>{};
    for (var i = 0; i < instructions.length; i++) {
      if (instructions[i].mnemonic != 'CopyFromConst') continue;
      final cells = instructions[i].resolved ?? 0;
      if (cells < 2) {
        problems[i] = 'a $cells-cell `CopyFromConst`: the language writes a bracketed literal only '
            'for a container of two cells or more, and it refuses a one-cell literal ('
            '`script_program_compiler.dart` `_value`)';
        continue;
      }
      if (i < 2) {
        problems[i] = 'a `CopyFromConst` with no two addresses before it';
        continue;
      }
      final offsetAt = instructions[i - 2];
      final destinationAt = instructions[i - 1];
      if (offsetAt.mnemonic != 'PushImm' ||
          offsetAt.resolved == null ||
          destinationAt.mnemonic != 'PushImm' ||
          destinationAt.resolved == null) {
        problems[i] = 'a `CopyFromConst` whose data offset and destination are not two immediate '
            'addresses';
        continue;
      }
      final offset = offsetAt.resolved!;
      final base = destinationAt.resolved!;
      if (offset < 0 || offset + cells > disassembly.dataWords.length) {
        problems[i] =
            'a $cells-word `CopyFromConst` at data offset $offset, and the data section holds '
            '${disassembly.dataWords.length} word(s)';
        continue;
      }
      final slot = slotOf[base];
      if (slot == null || slot.base != base || slot.cells != cells) {
        problems[i] =
            'a $cells-word literal written to cell $base, which is not the start of a '
            '$cells-cell run this body declares';
        continue;
      }
      candidates[i - 2] = _LiteralRun(
        first: i - 2,
        last: i,
        offset: offset,
        cells: cells,
        base: base,
        text: _literalTextOf(offset, cells, slot),
      );
    }
    // The literal words have to be the section's tail, in body order.
    final ordered = candidates.values.toList()
      ..sort((a, b) => a.first.compareTo(b.first));
    var total = 0;
    for (final run in ordered) {
      total += run.cells;
    }
    var cursor = disassembly.dataWords.length - total;
    final tail = cursor >= 0 &&
        ordered.every((run) {
          if (run.offset != cursor) return false;
          cursor += run.cells;
          return true;
        });
    if (!tail) {
      for (final run in ordered) {
        problems[run.last] =
            'a ${run.cells}-word literal at data offset ${run.offset}, and the literal words are '
            'not the last words of the ${disassembly.dataWords.length}-word data section: the '
            'compile appends a literal where its statement stands, so a text that writes this one '
            'pools a second copy after the constants and every offset moves';
      }
      candidates.clear();
    }
    literalRuns.addAll(candidates);
    literalProblems.addAll(problems);
    for (final run in candidates.values) {
      for (var word = run.offset; word < run.offset + run.cells; word++) {
        literalCovered.add(word);
      }
    }
  }

  /// The bracketed literal the words at [offset] state, in the shape the destination run declares:
  /// a vector's elements in order, a `matrix<r, c>`'s rows one bracket each, row-major
  /// (`Script Language.md:136`).
  String _literalTextOf(int offset, int cells, _Slot slot) {
    final words = [
      for (var i = 0; i < cells; i++) _q16(disassembly.dataWords[offset + i]),
    ];
    final rows = slot.matrixRows;
    final columns = slot.matrixColumns;
    if (rows != null && columns != null && rows * columns == cells) {
      final parts = <String>[];
      for (var row = 0; row < rows; row++) {
        parts.add('[${words.sublist(row * columns, (row + 1) * columns).join(', ')}]');
      }
      return '[${parts.join(', ')}]';
    }
    return '[${words.join(', ')}]';
  }

  /// The type the instruction stream fixes for a cell, or null when it fixes none.
  ///
  /// Two facts, both from the body itself: a cell read through `IntToNumber` into a comparison
  /// with a `number` is an `index` (the conversion exists only because it is one), and a cell
  /// assigned from a field takes the field's `ValueInfo` type when the caller supplied the
  /// register metadata. A cell compared with a value of known type takes that type too.
  Map<int, String> _cellTypes() {
    final out = <int, String>{};
    final instructions = disassembly.instructions;
    for (var i = 0; i + 1 < instructions.length; i++) {
      if (instructions[i].mnemonic == 'Push' &&
          instructions[i + 1].mnemonic == 'IntToNumber') {
        final cell = instructions[i].resolved;
        if (cell != null) out[cell] = 'index';
      }
      // `time()` is an `index` (`Script Language.md:195`), and the compile widens it only at a
      // numeric site (`_coerce(DataType.integer, want, ...)`): a cell stored straight from
      // `GetTime` - no conversion between - holds the count itself.
      if (instructions[i].mnemonic == 'GetTime') {
        final next = _skipForward(instructions, i + 1);
        if (next < instructions.length && instructions[next].mnemonic == 'Store') {
          final cell = instructions[next].resolved;
          if (cell != null) out.putIfAbsent(cell, () => 'index');
        }
      }
    }
    for (var i = 1; i < instructions.length; i++) {
      if (instructions[i].mnemonic != 'Store') continue;
      final cell = instructions[i].resolved;
      if (cell == null) continue;
      final from = _skipBack(instructions, i - 1);
      if (from < 0 || instructions[from].mnemonic != 'ReadField') continue;
      final link = links[_accessLink(instructions[from].parameterWord)];
      if (link == null) continue;
      // The ROW's own type first: a keyed row carries its own `ValueInfo` (a dictionary's key 4 is
      // a colour while its key 0 is the zero-size marker that only names the dict), so asking the
      // field's base address alone would type every key by the marker. The base is the fallback for
      // a field whose rows share one type.
      final word = _scriptTypeWord(
        fieldTypes[link.blockInfo] ?? fieldTypes[link.blockInfo & ~0xFF],
      );
      if (word != null) out[cell] = word;
    }
    // A cell that IS a branch's condition is a `bool`: `Script Language.md:146` makes a condition
    // a `bool`, and `if (changed):` is `Push changed; If`, with no comparison in between.
    for (var i = 1; i < instructions.length; i++) {
      final mnemonic = instructions[i].mnemonic;
      if (mnemonic != 'If' && mnemonic != 'While') continue;
      final before = _skipBack(instructions, i - 1);
      if (before < 0 || instructions[before].mnemonic != 'Push') continue;
      final cell = instructions[before].resolved;
      if (cell != null) out.putIfAbsent(cell, () => 'bool');
    }
    // A cell pushed straight into `Not` is a `bool`: `!x` takes a `bool` and the compile inserts
    // `ToBool` when the operand is not one (`_condition`), so an adjacent `Push; Not` states that
    // the cell already holds a `bool` - `Push c; Not` is the whole of `!c`.
    for (var i = 1; i < instructions.length; i++) {
      if (instructions[i].mnemonic != 'Not') continue;
      final before = _skipBack(instructions, i - 1);
      if (before < 0 || instructions[before].mnemonic != 'Push') continue;
      final cell = instructions[before].resolved;
      if (cell != null) out.putIfAbsent(cell, () => 'bool');
    }
    // A cell stored straight from another cell holds the same value, so it takes that cell's type:
    // `Push a; Store b` is `b = a` with no conversion between, and a `bool` copied through it stays
    // a `bool` (the compile inserts `IntToNumber` only when the two types differ, so an adjacent
    // push and store states they are the same representation).
    for (var pass = 0; pass < 8; pass++) {
      var changed = false;
      for (var i = 0; i + 1 < instructions.length; i++) {
        if (instructions[i].mnemonic != 'Push') continue;
        if (instructions[i + 1].mnemonic != 'Store') continue;
        final from = instructions[i].resolved;
        final to = instructions[i + 1].resolved;
        if (from == null || to == null) continue;
        final type = out[from];
        if (type == null || out[to] != null) continue;
        out[to] = type;
        changed = true;
      }
      if (!changed) break;
    }
    // A comparison with a value of known type fixes the other side: `==` and the orderings take
    // two operands of one representation (`Script Language.md:122`).
    const comparisons = {
      'Equal',
      'NotEqual',
      'Less',
      'LessOrEqual',
      'Greater',
      'GreaterOrEqual',
    };
    for (var i = 2; i < instructions.length; i++) {
      if (!comparisons.contains(instructions[i].mnemonic)) continue;
      final right = _valueBelow(this, i);
      final left = _leftOperand(this, i);
      if (right == null || left == null) continue;
      final rightType = _valueType(this, right, out);
      final leftType = _valueType(this, left, out);
      if (rightType != null && left.cell != null) out.putIfAbsent(left.cell!, () => rightType);
      if (leftType != null && right.cell != null) out.putIfAbsent(right.cell!, () => leftType);
    }
    return out;
  }

  /// Folds the body's own opening stores into the declarations they initialise.
  ///
  /// `PushImm 0; Store 0` at the top of a body is a declaration's initial value, not a statement:
  /// the source wrote `number prev = 0`. The run stops at the first instruction that is not
  /// `push literal; store next slot`, so nothing is moved past code that must run first.
  void _planPrologue() {
    if (!readable) return;
    final instructions = disassembly.instructions;
    var i = 0;
    for (final slot in slots) {
      if (forCounters.contains(slot.base)) break;
      // A bracketed literal the body writes into this run before anything else is the
      // declaration's initial value: `matrix<2, 3> place = [[1, 2, 3], [4, 5, 6]]`.
      final literal = literalRuns[i];
      if (literal != null &&
          slot.isContainer &&
          !slot.inFunction &&
          literal.base == slot.base) {
        slotInit[slot.base] = literal.text;
        i = literal.last + 1;
        continue;
      }
      if (slot.isContainer) break;
      if (i + 1 >= instructions.length) break;
      final push = instructions[i];
      if (push.mnemonic != 'PushImm' && push.mnemonic != 'PushConst') break;
      final store = instructions[i + 1];
      if (store.mnemonic != 'Store' || store.resolved != slot.base) break;
      slotInit[slot.base] = _literalText(push);
      i += 2;
    }
    _start = i;
  }

  /// Finds the loops the source wrote as `for`, so the counter's jumps are not transcribed.
  ///
  /// A `for` lowers to a counter assignment, a `While` over a test of that counter, then a step
  /// assignment at the back edge (`script_program_compiler.dart`'s `_forIndex`). The header
  /// declares the counter, so the recovered text can only state the loop that way when the
  /// counter's cell is the last one the body has: suppressing its top-level declaration then
  /// leaves every other cell where the body put it.
  void _planForShapes() {
    if (!readable) return;
    final instructions = disassembly.instructions;
    final cells = disassembly.header.localCellCount;
    for (final entry in whileShapes.entries) {
      final whileAt = entry.key;
      final shape = entry.value;
      // The counter's assignment is before the loop's own header - the `While`'s target - and the
      // condition between the two is a test of the counter (`_forIndex`: assign, header, test,
      // `While`, body, step, `Jump header`).
      final header = shape.header;
      if (header < 2 || header >= instructions.length || whileAt < 2) continue;
      final initStore = instructions[header - 1];
      final initPush = instructions[header - 2];
      if (initStore.mnemonic != 'Store') continue;
      final counter = initStore.resolved;
      if (counter == null) continue;
      if (initPush.mnemonic != 'PushImm' && initPush.mnemonic != 'PushConst') continue;
      if (instructions[header].mnemonic != 'Push' ||
          instructions[header].resolved != counter) {
        continue;
      }
      final stepStore = shape.backEdge - 2;
      if (stepStore <= whileAt || stepStore >= instructions.length) continue;
      if (instructions[stepStore].mnemonic != 'Store' ||
          instructions[stepStore].resolved != counter) {
        continue;
      }
      final slot = slotOf[counter];
      if (slot == null || slot.isContainer || slot.base != cells - 1) {
        notes.add(
          'the loop at instruction $whileAt is a `for` in the source, and its counter is not the '
          'body\'s last cell, so it is written `while` with the step as its last statement',
        );
        continue;
      }
      forShapes[whileAt] = _ForShape(
        counter: counter,
        initText: _literalText(initPush),
        stepStore: stepStore,
      );
      forCounters.add(slot.base);
      forStepStore[stepStore] = slot.base;
    }
  }

  /// Folds an `else` arm that opens with an `If` ending where the parent ends into one
  /// `else if`, so the source's construct is not reconstructed as a nested `else: if`.
  void _planElseIf() {
    if (!readable) return;
    for (final entry in ifShapes.entries) {
      final shape = entry.value;
      final jumpAt = shape.jumpAt;
      if (jumpAt == null) continue;
      for (var k = jumpAt + 1; k < shape.end; k++) {
        final inner = ifShapes[k];
        if (inner == null) continue;
        if (inner.end == shape.end && _pureExpression(jumpAt + 1, k)) {
          elseIfOf[k] = entry.key;
          collapsedJumps.add(jumpAt);
        }
        break;
      }
    }
  }

  /// True when instructions [from] to [to) only push and combine values: no statement is among
  /// them, so an `If` at [to] is the first statement of what follows.
  bool _pureExpression(int from, int to) {
    const values = {
      'Push',
      'PushImm',
      'PushConst',
      'ReadField',
      'Add',
      'Subtract',
      'Multiply',
      'Divide',
      'Modulo',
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
      'IntToNumber',
      'NumberToInt',
      'ToBool',
      'GetTime',
    };
    final instructions = disassembly.instructions;
    for (var i = from; i < to && i < instructions.length; i++) {
      if (!values.contains(instructions[i].mnemonic)) return false;
    }
    return true;
  }

  /// The name a data word is declared under.
  String constNameOf(int word) => constName[word] ?? 'constant$word';

  /// The text a `PushImm`/`PushConst` states: the literal, or the constant's own name.
  String _literalText(ScriptInstruction instruction) {
    if (instruction.mnemonic == 'PushConst') {
      final word = instruction.resolved;
      if (word != null) return constNameOf(word);
    }
    return '${instruction.resolved ?? 0}';
  }

  /// A name that states something, de-duplicated against the names already taken. The numeric
  /// suffix is the last resort, because two things that share a role still have to differ.
  String _unique(String preferred, String fallback) {
    var name = preferred.isEmpty ? fallback : preferred;
    if (!_writableName(name)) name = fallback;
    // A name derived from a field is only a label in the text; if the derivation still cannot be
    // written (a keyed or otherwise odd field name), a plain name is the honest one.
    if (!_writableName(name)) name = 'constant';
    if (_used.add(name)) return name;
    for (var n = 2; ; n++) {
      final candidate = '$name$n';
      if (_used.add(candidate)) return candidate;
    }
  }

  final Set<String> _used = {};

  /// The name each data word is declared under, by data-word offset.
  final Map<int, String> constName = {};

  // -- text ---------------------------------------------------------------------------------

  void _emitDeclarations() {
    for (var i = 0; i < disassembly.dataWords.length; i++) {
      // A literal's own words are pooled by the literal's statement, not by a declaration: see
      // [_planLiteralRuns].
      if (literalCovered.contains(i)) continue;
      // A data word IS a Q16.16 number (`Script.md`, data section), so a constant is `number`
      // whatever the body does with it: `const number` states the word the `PushConst` names.
      lines.add(_Line(0, 'const number ${constNameOf(i)} = ${_q16(disassembly.dataWords[i])}'));
    }
    for (final slot in slots) {
      // A local function's frame cells are declared inside its body, under its header.
      if (slot.inFunction) continue;
      // A `for` header declares its own counter, at the place the body allocated it.
      if (forCounters.contains(slot.base)) {
        slot.declared = true;
        continue;
      }
      final init = slotInit[slot.base];
      lines.add(_Line(0, init == null ? slot.typed() : '${slot.typed()} = $init'));
      // The declaration is the run's only one: a later `Copy`/`Call` into it is an assignment.
      // Declaring the name again inside a block would open a NEW cell there (`matrix<2, 3> l =
      // place(...)` in a loop body) - the allocator gives a nested declaration its own cells, so
      // the whole body would shift by one run and the call's frame base with it.
      slot.declared = true;
    }
    // One declaration per field, in the description block's own order: the block lists the aliases
    // in the order the text declares them, and the round trip compares bytes, so that order is
    // part of what has to be restated. One declaration per FIELD as well - an element read is a
    // link of its own (`_elementLink`), so a field read at three offsets would otherwise be
    // declared three times, and the second declaration is 'the container is not a single value'.
    final declared = <String>{};
    final block = description;
    if (block != null && block.isVerified) {
      for (final entry in block.entries) {
        if (entry.kind != ScriptDescriptionKind.alias) continue;
        if (entry.name.isEmpty) continue;
        if (!declared.add(entry.name)) continue;
        lines.add(_Line(0, '${entry.name} := ${_atLabel(entry.index, entry)}'));
      }
      return;
    }
    for (final link in links.values) {
      if (link.name == null) continue;
      if (!declared.add(link.name!)) continue;
      lines.add(_Line(0, '${link.name} := ${link.at}'));
    }
  }

  /// The exact decimal a Q16.16 data word states: `word / 65536`, written out so the parser reads
  /// back the same 32-bit cell (`Script Language.md:86`).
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
    // The main body comes first in the layout and ends at the first function's body entry
    // (`_Compiler.compile`: emit main, then each function). Its `Halt` is that end.
    final mainEnd = functionSpans.isEmpty
        ? instructions.length
        : functionSpans.first.start;
    // The lines `_emitDeclarations` wrote are declarations and stay first; the main body's
    // statements are appended after them and are moved below the `fn` lines afterwards.
    final bodyStart = lines.length;
    var refusal = _walkRange(_start, mainEnd);
    if (refusal != null) return refusal;
    // `program = declaration* statement*`: a `fn` is a declaration, so its lines come BEFORE the
    // main body's statements even though its instructions come after them in the image.
    final mainLines = lines.sublist(bodyStart);
    lines.removeRange(bodyStart, lines.length);
    for (final span in functionSpans) {
      refusal = _walkFunction(span);
      if (refusal != null) return refusal;
    }
    if (mainLines.isNotEmpty) lines.addAll(mainLines);
    if (_pendingFors.isNotEmpty) {
      return _BuildRefusal(
        ScriptDecompileRefusal.roundTrip,
        'a `for` header the walk wrote never reached the assignment that steps its counter, so the '
        'loop cannot be stated as a `for`',
      );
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

  /// Walks the instructions in `[from, to)`, one step per instruction.
  _BuildRefusal? _walkRange(int from, int to) {
    final instructions = disassembly.instructions;
    var index = from;
    while (index < to) {
      _resume = index + 1;
      final refusal = _step(index, instructions[index]);
      if (refusal != null) return refusal;
      index = _resume;
    }
    return null;
  }

  /// Writes one local function: its header (results and parameters), then its body's
  /// instructions at one indentation level.
  ///
  /// The header is not decoration - it is the only place the text states what the frame's first
  /// cells are, and the `PullN` the compiler emits for them. The body then declares the frame's
  /// other runs where the body first fills them, because that is the order the compile allocates
  /// them in.
  _BuildRefusal? _walkFunction(_FunctionSpan span) {
    final header = _functionHeader(span);
    if (header.refusal != null) return header.refusal;
    for (final slot in span.parameters) {
      slot.declared = true;
    }
    for (final slot in span.locals) {
      slot.declared = false;
    }
    lines.add(_Line(0, header.text!));
    _currentSpan = span;
    _indentBase = 1;
    final refusal = _walkRange(span.start, span.end);
    _indentBase = 0;
    _currentSpan = null;
    return refusal;
  }

  /// The declaration line a function's body hangs under: `(results) fn name(parameters):`.
  ///
  /// The parameters are the frame runs the prologue's `PullN` lands, in frame order; the results
  /// are the runs the body pushes immediately before its `Return` (the compiler's `return p`
  /// pushes a container one cell at a time, `_loadContainer`). A result that is not such a run -
  /// a computed expression - is a shape this reader does not state yet, and says so.
  ({String? text, _BuildRefusal? refusal}) _functionHeader(_FunctionSpan span) {
    final instructions = disassembly.instructions;
    span.results.clear();
    if (span.outCount > 0) {
      final returnAt = span.end - 1;
      if (returnAt < 0 || instructions[returnAt].mnemonic != 'Return') {
        return (
          text: null,
          refusal: _refuseAt(
            span.start,
            'the function "${span.name}" leaves ${span.outCount} word(s) and its body has no '
            '`Return` to state them',
          ),
        );
      }
      final first = returnAt - span.outCount;
      if (first < 0) {
        return (
          text: null,
          refusal: _refuseAt(
            returnAt,
            'the function "${span.name}" leaves ${span.outCount} word(s) and its `Return` is '
            'not fed by that many pushes',
          ),
        );
      }
      var at = first;
      while (at < returnAt) {
        final push = instructions[at];
        final cell = push.resolved;
        final slot = cell == null ? null : slotOf[cell];
        if (push.mnemonic != 'Push' || slot == null || slot.base != cell) {
          return (
            text: null,
            refusal: _refuseAt(
              at,
              'the value "${span.name}" returns is not a whole declared run at instruction '
              '$at: the text states a computed result, and this reader does not reconstruct a '
              'result expression yet',
            ),
          );
        }
        if (at + slot.cells > returnAt) {
          return (
            text: null,
            refusal: _refuseAt(
              at,
              'the run at cell ${slot.base} of "${span.name}" crosses the end of its result '
              'pushes',
            ),
          );
        }
        for (var k = 0; k < slot.cells; k++) {
          if (instructions[at + k].mnemonic != 'Push' ||
              instructions[at + k].resolved != slot.base + k) {
            return (
              text: null,
              refusal: _refuseAt(
                at + k,
                'the run at cell ${slot.base} of "${span.name}" is not pushed whole, in cell '
                'order, before its `Return`',
              ),
            );
          }
        }
        span.results.add(slot);
        at += slot.cells;
      }
    }
    final parameters = span.parameters.map((slot) => slot.typed()).join(', ');
    final results = span.results.map((slot) => slot.typed()).join(', ');
    return (
      text: '($results) fn ${span.name}($parameters):',
      refusal: null,
    );
  }

  /// The source text of one argument from the values its cells were pushed as.
  ///
  /// A scalar argument is one value. A container argument is only ever a NAME in the language
  /// (`_containerSlot`), so its cells arrive as the object's own elements, `x[0]` to `x[n-1]`,
  /// and the name is the common prefix. Anything else is refused: the language states no other
  /// container argument.
  String? _argumentText(List<_Value> values) {
    if (values.length == 1) return values.single.text;
    final first = values.first.text;
    final match = RegExp(r'^(.*)\[0\]$').firstMatch(first);
    if (match == null) return null;
    final name = match.group(1)!;
    for (var i = 1; i < values.length; i++) {
      if (values[i].text != '$name[$i]') return null;
    }
    return name;
  }

  /// `Copy`: `PushImm source; PushImm destination; Copy n` copies one whole run
  /// (`script_program_compiler.dart` `_containerAssign`), which the text states as `a = b`.
  ///
  /// The destination's first `Copy` inside a function declares the run (`matrix<2,3> p = rot`);
  /// a later one assigns it. The two addresses are the instruction's own operands, because the
  /// two pushes have already been folded into literals on the expression stack.
  _BuildRefusal? _copy(int index, ScriptInstruction instruction) {
    final cells = instruction.resolved ?? 0;
    final instructions = disassembly.instructions;
    if (index < 2 || cells < 1) {
      return _refuseAt(index, 'a `Copy` of $cells cell(s) with no two addresses before it');
    }
    final source = instructions[index - 2];
    final destination = instructions[index - 1];
    if (source.mnemonic != 'PushImm' || destination.mnemonic != 'PushImm') {
      return _refuseAt(index, 'a `Copy` that does not name its two runs as literals');
    }
    final sourceBase = source.resolved;
    final destinationBase = destination.resolved;
    if (sourceBase == null || destinationBase == null) {
      return _refuseAt(index, 'a `Copy` with an unresolved run address');
    }
    _pop();
    _pop();
    final from = slotOf[sourceBase];
    final to = slotOf[destinationBase];
    if (from == null || to == null) {
      return _refuseAt(index, 'a `Copy` between cells the body does not declare');
    }
    if (from.base != sourceBase || to.base != destinationBase) {
      return _refuseAt(
        index,
        'a $cells-cell `Copy` from cell $sourceBase to $destinationBase, which does not start '
        'the destination run',
      );
    }
    if (from.cells != cells || to.cells != cells) {
      return _refuseAt(
        index,
        'a `Copy` of $cells cell(s) between a ${from.cells}-cell run and a ${to.cells}-cell run: '
        'the text copies one whole value',
      );
    }
    final value = cells == 1 ? _cellRef(sourceBase) : from.name;
    if (to.declared) {
      _line('${to.name} = $value');
    } else {
      to.declared = true;
      _line('${to.typed()} = $value');
    }
    return null;
  }

  /// `CopyFromConst`: `PushImm offset; PushImm destination; CopyFromConst n` writes the n-word
  /// bracketed literal at [offset] in the data section into one n-cell run of the body's own cells
  /// (`script_program_compiler.dart` `_writeLiteralWords`).
  ///
  /// The destination's first literal is the run's declaration (`matrix<2, 3> place = [[1, 2, 3],
  /// [4, 5, 6]]`), which [_planPrologue] wrote when the cluster opens the body; a later one
  /// assigns the run.
  _BuildRefusal? _fromConst(int index, ScriptInstruction instruction) {
    final cells = instruction.resolved ?? 0;
    // The two addresses the cluster pushed are folded into the statement.
    _pop();
    _pop();
    if (index < 2) {
      return _refuseAt(index, 'a `CopyFromConst` with no two addresses before it');
    }
    final problem = literalProblems[index];
    if (problem != null) {
      return _refuseAt(index, 'a `CopyFromConst` of $cells word(s): $problem');
    }
    final run = literalRuns[index - 2];
    if (run == null || run.last != index) {
      return _refuseAt(
        index,
        'a `CopyFromConst` of $cells word(s) that this reader planned no bracketed literal for',
      );
    }
    final slot = slotOf[run.base];
    if (slot == null || slot.base != run.base || slot.cells != run.cells) {
      return _refuseAt(
        index,
        'a ${run.cells}-word literal written to cell ${run.base}, which is not the start of a '
        '${run.cells}-cell run this body declares',
      );
    }
    if (slot.declared) {
      _line('${slot.name} = ${run.text}');
    } else {
      slot.declared = true;
      _line('${slot.typed()} = ${run.text}');
    }
    return null;
  }

  /// `Call`: the caller pushed the callee's frame base, then its arguments; the callee leaves
  /// `outCount` words. The call site's text is `f(arguments)`, and where the results go depends on
  /// what follows the instruction (`script_program_compiler.dart` `_callStatement`/`_assign`).
  _BuildRefusal? _call(int index, ScriptInstruction instruction) {
    final span = functionAt[instruction.resolved];
    if (span == null) {
      return _refuseAt(
        index,
        'a `Call` to instruction ${instruction.resolved}, which no `localFunction` record names: '
        'the text can only call a function it declares',
      );
    }
    final words = span.inCount;
    if (stack.length < words) {
      return _refuseAt(index, 'a `Call` to "${span.name}" whose $words argument word(s) are not '
          'on the stack');
    }
    final values = _popMany(words);
    // The first word is the frame base the callee's `PullN` lands the parameters from, not an
    // argument (`_call`: `_pushLiteral(compiler._frameBase[function]!)` before the arguments).
    final argumentValues = words > 0 ? values.sublist(1) : values;
    final arguments = <String>[];
    var at = 0;
    for (final parameter in span.parameters) {
      if (at + parameter.cells > argumentValues.length) {
        return _refuseAt(
          index,
          'a `Call` to "${span.name}" whose argument for "${parameter.name}" is missing',
        );
      }
      final text = _argumentText(argumentValues.sublist(at, at + parameter.cells));
      if (text == null) {
        return _refuseAt(
          index,
          'an argument of "${span.name}" is not written as one value: the language passes a '
          'container by name only (`_containerSlot`)',
        );
      }
      arguments.add(text);
      at += parameter.cells;
    }
    if (at != argumentValues.length) {
      return _refuseAt(
        index,
        'a `Call` to "${span.name}" whose ${span.inCount} pushed word(s) do not group into its '
        '${span.parameters.length} parameter(s)',
      );
    }
    final call = '${span.name}(${arguments.join(', ')})';
    if (span.outCount == 0) {
      _line(call);
      return null;
    }
    if (span.outCount == 1) {
      stack.add(_Value(call));
      return null;
    }
    // A run of results is stored into one destination, highest cell first (`_storeContainer`).
    final instructions = disassembly.instructions;
    final end = index + 1 + span.outCount;
    if (end > instructions.length) {
      return _refuseAt(index, 'a `Call` to "${span.name}" whose ${span.outCount} result words fall '
          'off the body');
    }
    final last = instructions[index + span.outCount];
    final base = last.resolved;
    if (last.mnemonic != 'Store' || base == null) {
      return _refuseAt(
        index,
        'a `Call` to "${span.name}" leaves ${span.outCount} words, and the instruction after '
        'them is not the first cell of one destination run',
      );
    }
    for (var k = 0; k < span.outCount; k++) {
      final store = instructions[index + 1 + k];
      if (store.mnemonic != 'Store' ||
          store.resolved != base + span.outCount - 1 - k) {
        return _refuseAt(
          index + 1 + k,
          'the results of "${span.name}" are not stored down one run: the text assigns a '
          'function\'s result list in `(a, b) = f(...)` order, which this reader does not '
          'reconstruct yet',
        );
      }
    }
    final destination = slotOf[base];
    if (destination == null ||
        destination.base != base ||
        destination.cells != span.outCount) {
      return _refuseAt(
        index,
        'the results of "${span.name}" land on cells that are not one '
        '${span.outCount}-cell run',
      );
    }
    _resume = end;
    if (destination.declared) {
      _line('${destination.name} = $call');
    } else {
      destination.declared = true;
      _line('${destination.typed()} = $call');
    }
    return null;
  }

  /// `Return`: the end of a function body. With no results the text states nothing (the body's
  /// end is the `Return`); with results it reads back the runs the body pushed, `return p`.
  _BuildRefusal? _return(int index, ScriptInstruction instruction) {
    final span = _currentSpan;
    if (span == null) {
      return _refuseAt(
        index,
        'a `Return` outside a local function: the language returns only from a `fn` body',
      );
    }
    if (span.outCount == 0) return null;
    final values = _popMany(span.outCount);
    final results = <String>[];
    var at = 0;
    for (final result in span.results) {
      if (at + result.cells > values.length) {
        return _refuseAt(index, 'a `Return` from "${span.name}" missing one of its result runs');
      }
      final text = _argumentText(values.sublist(at, at + result.cells));
      if (text == null) {
        return _refuseAt(
          index,
          'the value "${span.name}" returns is not written as one value',
        );
      }
      results.add(text);
      at += result.cells;
    }
    if (at != values.length) {
      return _refuseAt(
        index,
        'a `Return` from "${span.name}" whose ${span.outCount} word(s) do not group into its '
        '${span.results.length} result(s)',
      );
    }
    _line('return ${results.join(', ')}');
    return null;
  }

  _BuildRefusal? _step(int index, ScriptInstruction instruction) {
    _closeBlocks(index);
    final block = open.isEmpty ? null : open.last;
    if (block != null && block.jumpAt != null && index == block.jumpAt) {
      // The `Jump` that ends the then arm: the else arm follows at the if's own indentation -
      // unless the arm opens an `If`, which writes the whole `else if` itself.
      if (!collapsedJumps.contains(index)) {
        lines.add(_Line(_indentBase + open.length - 1, 'else:'));
      }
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
    final refusal = _expr(index, instruction);
    if (refusal != null) return refusal;
    if (_pendingFors.isNotEmpty && index == _pendingFors.last.stepStore) {
      _captureForStep(_pendingFors.removeLast());
    }
    return null;
  }

  /// Moves the step statement a `for` already wrote into the header's third clause.
  void _captureForStep(_ForPending pending) {
    if (lines.isEmpty) return;
    final step = lines.removeLast();
    final header = lines[pending.headerLine];
    lines[pending.headerLine] = _Line(
      header.indent,
      'for (index ${_cellRef(pending.counter)} = ${pending.init}, ${pending.condition}, '
          '${step.text}):',
    );
  }

  void _closeBlocks(int at) {
    while (open.isNotEmpty && open.last.end <= at) {
      open.removeLast();
    }
  }

  void _line(String text) => lines.add(_Line(_indentBase + open.length, text));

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
        // A `PushConst` names a data word, and every data word is a declared `const number` at the
        // top of the text. That spelling is only readable from the TOP LEVEL: a function body sees
        // its parameters and its own locals and nothing else (the compile refuses an outer name
        // there), so inside a function the word is written as its own literal - which the compile
        // interns to the same pool word, because the declarations above have already put every
        // data word in the pool in data-section order.
        stack.add(
          _Value(
            _currentSpan == null
                ? constNameOf(offset)
                : _q16(disassembly.dataWords[offset]),
          ),
        );
        return null;
      case 'Store':
        final cell = instruction.resolved;
        if (cell == null) return _refuseAt(index, 'a `Store` without a cell index');
        final slot = slotOf[cell];
        if (slot == null) {
          return _refuseAt(index, 'a `Store` to cell $cell, past CellCount');
        }
        final value = _pop();
        // A run's declaration is written where the run is first filled. At the top level
        // `_emitDeclarations` has already done it; inside a function body it has not, and a local
        // is declared exactly where its first store lands - which is where the source put it
        // (`number white = 255` inside the arm that needs it).
        if (!slot.declared && slot.base == cell) {
          slot.declared = true;
          _line('${slot.typed()} = ${value.text}');
          return null;
        }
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
        // Its parameter word carries no count: the arity is the table's own (`Script.md:182`).
        return _naryCount(index, '%', _multiplicative, 2);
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
        // `Script.md:131`: condition, value for true, value for false - three operands, and the
        // parameter word carries no count.
        return _callNaryCount(index, 'select', 3);
      case 'Limit':
        // `Script.md:117`: value, minimum, maximum - three operands, no count in the parameter.
        return _callNaryCount(index, 'limit', 3);
      case 'GetTime':
        // `Script Language.md:195`: the millisecond counter as an `index`. The type is the site's
        // business (`_cellTypes` types a cell stored from it `index`), and the `IntToNumber` the
        // compile inserts at a numeric site is a conversion, which states no text.
        stack.add(_Value('time()'));
        return null;
      case 'BytePut':
        return _bytePut(index);
      case 'Drop':
        // A value the author throws away: a member call's result (`v.sum()` as a statement), or a
        // discarded position of a result list (`Script Language.md:179-182`). The expression's own
        // text is the statement.
        final dropped = _pop();
        if (dropped.text != '?') _line(dropped.text);
        return null;
      case 'PullN':
        // The function's first instruction: the header's parameter list IS this prologue.
        return null;
      case 'Copy':
        return _copy(index, instruction);
      case 'CopyFromConst':
        return _fromConst(index, instruction);
      case 'Call':
        return _call(index, instruction);
      case 'Return':
        return _return(index, instruction);
      case 'ReadField':
        return _readField(index, instruction);
      case 'WriteField':
        return _writeField(index, instruction);
      case 'RenderRead':
        return _renderRead(index);
      case 'RenderWrite':
        return _renderWrite(index);
      case 'If':
        // A value-producing `If` is a `&&`/`||` operand, not a statement: the compiler states
        // both as branches that leave one 0-or-1 value (`Script Language.md:120`), and
        // [_branchValue] is the inverse of that lowering.
        final branch = _branchValue(index);
        if (branch.refusal != null) return branch.refusal;
        if (branch.stated) return null;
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
        // The program simply ends: a block is indentation, so a trailing `end` states nothing the
        // body does not already say (`Script Language.md:3-5,152`). The main body's `Halt` ends
        // either the whole stream or, when local functions follow, the main body.
        if (readable) return null;
        _line('end');
        return null;
      case 'Log':
        final value = _pop();
        _line('log(${value.text})');
        return null;
    }
    return _refuseAt(index, scriptOpcodeSentence(instruction.mnemonic));
  }

  _BuildRefusal? _nary(
    int index,
    ScriptInstruction instruction,
    String operator,
    int prec,
  ) {
    final count = instruction.resolved ?? 0;
    return _naryCount(index, operator, prec, count);
  }

  /// One infix operator over a FIXED number of operands, for an instruction whose parameter word
  /// carries no count (`Modulo`, `Script.md:182`).
  _BuildRefusal? _naryCount(int index, String operator, int prec, int count) {
    if (count < 2) return _refuseAt(index, '$operator $count');
    final values = _popMany(count);
    if (values.length != count) {
      return _refuseAt(index, '$operator lacks its operands');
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

  /// `BytePut`: "Cell, byte index and byte, pushes the edited cell" (`Script.md:180`).
  ///
  /// The language states a colour as `colour(r, g, b, a)` and states no byte write on a cell
  /// (`Script Language.md:79`). The four `BytePut`s `_colourCall` emits over a zero cell are
  /// therefore written back as the one call they came from - in the cell's own channel order, R
  /// first - and a byte put on anything else is refused with the reason, never guessed.
  _BuildRefusal? _bytePut(int index) {
    final byte = _pop();
    final at = _pop();
    final cell = _pop();
    final channel = int.tryParse(at.text);
    if (channel == null || channel < 0 || channel > 3) {
      return _refuseAt(
        index,
        'a `BytePut` at byte "${at.text}": `colour(r, g, b, a)` fills the four bytes of one cell '
        '(index 0 to 3), and no statement addresses another byte',
      );
    }
    final parts = cell.colourBytes ??
        (cell.text == '0' ? List<String?>.filled(4, null) : null);
    if (parts == null) {
      return _refuseAt(
        index,
        'a `BytePut` on "${cell.text}": the language builds a colour from four channels over a '
        'zero cell, and states no byte write on a value it already holds',
      );
    }
    if (parts[channel] != null) {
      return _refuseAt(
        index,
        'a second `BytePut` at byte $channel of one cell: `colour(r, g, b, a)` writes each byte '
        'once',
      );
    }
    final written = List<String?>.of(parts)..[channel] = byte.text;
    if (written.any((part) => part == null)) {
      stack.add(_Value('0', colourBytes: written));
      return null;
    }
    stack.add(_Value('colour(${written.join(', ')})'));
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
    return _callNaryCount(index, name, count);
  }

  /// A call-shaped instruction of a FIXED arity: `Limit`, `Select` and the rest of the table's
  /// rows whose parameter word carries no count (`Script.md:182`: only the operations whose fold
  /// is well defined take their count from it).
  _BuildRefusal? _callNaryCount(int index, String name, int count) {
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
    stack.add(_Value(link.element));
    return null;
  }

  _BuildRefusal? _writeField(int index, ScriptInstruction instruction) {
    final link = links[_accessLink(instruction.parameterWord)];
    final cells = _accessCells(instruction.parameterWord);
    if (link == null) {
      return _refuseAt(index, 'a field write naming link ${_accessLink(instruction.parameterWord)}');
    }
    final target = link.inline ? link.at : link.element;
    if (cells != 1) {
      final values = _popMany(cells);
      if (values.length == cells) {
        // A container value the body already names: the cells arrived as `x[0]`..`x[n-1]`.
        final named = _argumentText(values);
        if (named != null) {
          _line('$target = $named');
          return null;
        }
        // A written container literal: the language states it as `[a, b]`, and the compiler
        // pushes the cells in the order the literal lists them.
        final literal = _vectorLiteral(index, cells);
        if (literal != null) {
          _line('$target = $literal');
          return null;
        }
      }
      return _refuseAt(
        index,
        'a $cells-cell write of ${link.at} that no run of $cells cell pushes feeds',
      );
    }
    final value = _pop();
    // A colour is one cell whose four bytes the compiler folds from `colour(r, g, b, a)`. Written
    // as the number the data word spells, the value recompiles to a truncated cell (the colour
    // site reads a decimal as `toInt()`), so a folded colour word is written back as the call.
    final colourWord = _isColourLink(link) ? _pushedWord(index) : null;
    if (colourWord != null) {
      _line('$target = ${_colourCallText(colourWord)}');
      return null;
    }
    _line('$target = ${value.text}');
    return null;
  }

  /// `RenderRead` (`Script.md:167`): the buffer index, the handle and the operand word are popped,
  /// index deepest, and the word they address is pushed.
  ///
  /// The three numbers are the text's own address words, pushed by the compile as literals in
  /// that order, and the value is `@r0.8.2` - the form the read was written as. They must be
  /// literals: a body that computed an address word has no written address, and inventing one
  /// would be a text that compiles to other bytes.
  _BuildRefusal? _renderRead(int index) {
    final address = _renderAddress();
    if (address == null) return _renderAddressRefusal(index);
    stack.add(_Value(address));
    return null;
  }

  /// `RenderWrite` (`Script.md:168`): index, handle, word offset and value are popped, index
  /// deepest, so the value comes off first and the address words follow.
  _BuildRefusal? _renderWrite(int index) {
    final value = _pop();
    final address = _renderAddress();
    if (address == null) return _renderAddressRefusal(index);
    _line('$address = ${value.text}');
    return null;
  }

  /// `@r<index>.<handle>.<word>` from the three words the stack holds, or null when one of them
  /// is not a whole number the text can state.
  String? _renderAddress() {
    final word = _pop();
    final handle = _pop();
    final buffer = _pop();
    final wordAt = int.tryParse(word.text);
    final handleAt = int.tryParse(handle.text);
    final bufferAt = int.tryParse(buffer.text);
    if (wordAt == null || handleAt == null || bufferAt == null) return null;
    return '@r$bufferAt.$handleAt.$wordAt';
  }

  _BuildRefusal _renderAddressRefusal(int index) => _refuseAt(
    index,
    'a render access whose buffer index, handle and operand word are not three whole numbers: '
    'the language addresses a render word by position (`@r0.8.2`, Script Language.md:27), and a '
    'computed address has no written form',
  );

  /// The `colour(r, g, b, a)` spelling of a colour cell's word: R is the lowest byte, then G, B, A
  /// (`Script Language.md:79`), which is the order `_colourCall` encodes.
  static String _colourCallText(int word) {
    final r = word & 0xFF;
    final g = (word >> 8) & 0xFF;
    final b = (word >> 16) & 0xFF;
    final a = (word >> 24) & 0xFF;
    return 'colour($r, $g, $b, $a)';
  }

  bool _isColourLink(_Link link) =>
      _scriptTypeWord(
        fieldTypes[link.blockInfo] ?? fieldTypes[link.blockInfo & ~0xFF],
      ) ==
      'colour';

  /// The raw word the push immediately before [index] leaves, when writing the `colour(...)` call
  /// would put that word on the wire as the SAME instruction, or null otherwise.
  ///
  /// A `PushImm` is always one: the compiler folds a four-channel call with no conversion between.
  /// A `PushConst` is one only when the word is outside the immediate range - the fold then pools
  /// it, which is exactly the instruction the image carries. A word inside the range would come
  /// back as a `PushImm`, so there the body's own constant name is the faithful spelling
  /// (`const number C_DARK = 0`; `pixel = C_DARK` is a `PushConst`, `colour(0, 0, 0, 0)` is not).
  int? _pushedWord(int index) {
    final instructions = disassembly.instructions;
    var i = index - 1;
    while (i >= 0 && _conversion(instructions[i].mnemonic)) {
      i--;
    }
    if (i < 0) return null;
    final pushed = instructions[i];
    if (pushed.mnemonic == 'PushImm') return pushed.resolved;
    if (pushed.mnemonic == 'PushConst') {
      final offset = pushed.resolved;
      if (offset == null || offset < 0 || offset >= disassembly.dataWords.length) {
        return null;
      }
      final word = disassembly.dataWords[offset].toSigned(32);
      return word >= -32768 && word <= 32767 ? null : word;
    }
    return null;
  }

  /// `[a, b, ...]` when the [cells] words before [index] are literal pushes, or null when the
  /// write's value is computed and so is not a written container literal.
  String? _vectorLiteral(int index, int cells) {
    final instructions = disassembly.instructions;
    final texts = <String>[];
    var i = index - 1;
    while (texts.length < cells && i >= 0) {
      if (_conversion(instructions[i].mnemonic)) {
        i--;
        continue;
      }
      final pushed = instructions[i];
      if (pushed.mnemonic == 'PushImm') {
        texts.add('${pushed.resolved ?? 0}');
      } else if (pushed.mnemonic == 'PushConst') {
        final offset = pushed.resolved;
        if (offset == null || offset < 0 || offset >= disassembly.dataWords.length) return null;
        texts.add(_q16(disassembly.dataWords[offset]));
      } else {
        return null;
      }
      i--;
    }
    if (texts.length != cells) return null;
    return '[${texts.reversed.join(', ')}]';
  }

  /// The inverse of the compiler's `&&`/`||` lowering, when the `If` at [index] is one of those
  /// branches rather than a statement: the value it leaves on the stack, or null when this `If` is
  /// an ordinary statement.
  ///
  /// `_and` (`script_program_compiler.dart`) emits `condition(left); If -> skip; condition(right);
  /// Jump -> end; skip: PushImm 0; end:` and `_or` emits `condition(left); If -> right;
  /// PushImm 1; Jump -> end; right: condition(right); end:`. Both leave exactly one 0-or-1 value,
  /// which is why `a && b` is a `bool` expression and not a cell (`Script Language.md:120`). The
  /// pattern is exact, so an `If` that does not match is left to [_if] and written as a statement.
  /// What a value-producing branch did: the value is on the stack ([stated]) or this `If` is a
  /// statement after all, and a refusal when the branch matched and its operand could not be read.
  ({bool stated, _BuildRefusal? refusal}) _branchValue(int index) {
    const no = (stated: false, refusal: null);
    final instructions = disassembly.instructions;
    final target = instructions[index].resolved;
    if (target == null) return no;
    // `||`: the then arm is the literal `true` and a jump past the right operand.
    if (index + 2 < instructions.length &&
        instructions[index + 1].mnemonic == 'PushImm' &&
        instructions[index + 1].resolved == 1 &&
        instructions[index + 2].mnemonic == 'Jump') {
      final end = instructions[index + 2].resolved;
      if (end != null && end > index + 3 && target == index + 3) {
        return _logicalValue(
          index,
          from: index + 3,
          to: end,
          operator: '||',
          precedence: _or,
        );
      }
    }
    // `&&`: the else side is the literal `false` after the right operand's own jump.
    if (target - 1 > index + 1 &&
        target < instructions.length &&
        instructions[target].mnemonic == 'PushImm' &&
        instructions[target].resolved == 0 &&
        instructions[target - 1].mnemonic == 'Jump' &&
        // The `skip:` arm of `_and` is exactly the literal `false`: the jump past it lands on the
        // very next instruction. An `if`/`else` whose else arm happens to start with `PushImm 0`
        // (a store of zero) looks alike until that is required, and it is a statement, not `&&`.
        (instructions[target - 1].resolved ?? -1) == target + 1) {
      return _logicalValue(
        index,
        from: index + 1,
        to: target - 1,
        // The right operand ends with its own `Jump` to the merge point, and that jump states
        // nothing the `&&` does not: the walk resumes where the jump lands, not on the jump.
        resumeAt: instructions[target - 1].resolved,
        operator: '&&',
        precedence: _and,
      );
    }
    return no;
  }

  /// Evaluates the right operand of a `&&`/`||` branch and combines it with the condition already
  /// on the stack.
  ///
  /// The condition is the stack's top value, so a span that is not one value leaves the walk where
  /// it was and the `If` becomes a statement ([_if]).
  ({bool stated, _BuildRefusal? refusal}) _logicalValue(
    int index, {
    required int from,
    required int to,
    int? resumeAt,
    required String operator,
    required int precedence,
  }) {
    final left = stack.isEmpty ? null : stack.last;
    if (left == null) return (stated: false, refusal: null);
    final outerStack = List<_Value>.of(stack)..removeLast();
    final outerLines = lines.length;
    stack.clear();
    final refusal = _expressionRange(from, to);
    final right = stack.length == 1 ? stack.single : null;
    stack
      ..clear()
      ..addAll(outerStack);
    if (refusal != null || right == null) {
      // Not this shape: put the walk back and let the `If` be a statement.
      while (lines.length > outerLines) {
        lines.removeLast();
      }
      stack.add(left);
      return (stated: false, refusal: null);
    }
    stack.add(
      _Value(
        '${left.wrapped(precedence).text} $operator ${right.wrapped(precedence + 1).text}',
        prec: precedence,
      ),
    );
    _resume = resumeAt ?? to;
    return (stated: true, refusal: null);
  }

  /// Runs the expression instructions in `[from, to)` onto the stack; a refusal when one of them is
  /// not an expression.
  _BuildRefusal? _expressionRange(int from, int to) {
    final instructions = disassembly.instructions;
    var i = from;
    while (i < to) {
      _resume = i + 1;
      final refusal = _expr(i, instructions[i]);
      if (refusal != null) return refusal;
      i = _resume;
    }
    return null;
  }

  _BuildRefusal? _if(int index, ScriptInstruction instruction) {
    final shape = ifShapes[index];
    if (shape == null) {
      return _refuseAt(index, 'an `If` whose target is not forward inside the body');
    }
    final condition = _pop();
    if (elseIfOf.containsKey(index) && open.isNotEmpty) {
      // `else if (cond):` - the arm is one construct, so no block is opened: the parent's own
      // block is the arm's, and it closes where the parent does.
      lines.add(_Line(_indentBase + open.length - 1, 'else if (${_conditionText(condition)}):'));
      open.last.jumpAt = shape.jumpAt;
      stack.clear();
      return null;
    }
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
    final forShape = forShapes[index];
    if (forShape != null) {
      // The counter's assignment is the statement just written; the `for` header states it.
      final counter = _cellRef(forShape.counter);
      final expected = '$counter = ${forShape.initText}';
      if (lines.isEmpty || lines.last.text != expected) {
        return _refuseAt(
          index,
          'a `for` whose counter assignment is not the statement before its loop',
        );
      }
      lines.removeLast();
      final indent = open.length;
      lines.add(_Line(indent, '@for@'));
      final headerLine = lines.length - 1;
      open.add(_Open.whileLoop(end: shape.end, backEdge: shape.backEdge));
      _pendingFors.add(_ForPending(
        headerLine: headerLine,
        counter: forShape.counter,
        init: forShape.initText,
        condition: _conditionText(condition),
        stepStore: forShape.stepStore,
      ));
      stack.clear();
      return null;
    }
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

/// A loop the source wrote as `for`, and what its header states.
///
/// `for (index i = 0, i < n, i = i + 1)` lowers to the counter's assignment, a `While` over a test
/// of that counter and a step assignment at the back edge (`script_program_compiler.dart`'s
/// `_forIndex`), so the three parts are all in the body - only the header's spelling is not.
class _ForShape {
  const _ForShape({
    required this.counter,
    required this.initText,
    required this.stepStore,
  });

  /// The cell the counter occupies; no top-level declaration states it, because the header does.
  final int counter;

  /// The counter's starting value, as the header's first clause writes it.
  final String initText;

  /// The `Store` instruction that ends the step assignment at the back edge.
  final int stepStore;
}

/// A `for` header the walk has written but cannot complete until the step is reached.
class _ForPending {
  const _ForPending({
    required this.headerLine,
    required this.counter,
    required this.init,
    required this.condition,
    required this.stepStore,
  });

  /// Index of the placeholder line in [_Synthesis.lines].
  final int headerLine;

  final int counter;
  final String init;
  final String condition;
  final int stepStore;
}

/// One value a single instruction pushes, when it pushes one on its own: a cell, a field read, a
/// constant word or an immediate. Enough to name the subject of a comparison or a product.
class _SimpleValue {
  const _SimpleValue({
    this.cell,
    this.alias,
    this.constWord,
    this.literal,
    this.negated = false,
  });

  final int? cell;
  final String? alias;
  final int? constWord;
  final String? literal;

  /// True when the value is the negation of what [constWord] names.
  final bool negated;
}

/// What a slot's stores say about it. One reading, and the role names are derived from it.
class _SlotUse {
  _SlotUse();

  /// The alias every store of the slot reads, when that is the only thing they read.
  String? alias;

  /// True when the slot is also compared with a fresh read of that same alias: it holds the
  /// earlier reading.
  bool comparesWithAlias = false;

  /// The container cell the slot is a copy of, when every store copies one element.
  int? elementOf;
  int element = 0;

  /// True when the slot is stored from itself plus a constant.
  bool selfStep = false;

  /// True when the slot is stored from itself plus another cell.
  bool selfCell = false;

  /// True when a store writes a constant zero.
  bool zeroed = false;

  /// True when every store writes a constant or the negation of one.
  bool onlySignedConstants = true;

  /// True when some store writes a constant, and true when one writes its negation: a cell whose
  /// values are a constant and its opposite is the direction of a stepped value.
  bool constantStore = false;
  bool negatedStore = false;

  /// True when one operand of a comparison the slot takes part in is a constant: a stepped value
  /// that is tested against a constant is a position, not a running total.
  bool comparedWithConstant = false;

  /// The cell a store scales by a constant (`x = K * y`), when one does.
  String? scaledSource;

  static _SlotUse read(_Synthesis s, _Slot slot) {
    final use = _SlotUse();
    final instructions = s.disassembly.instructions;
    final from = slot.base;
    final to = slot.base + slot.cells;
    final aliases = <String>{};
    final shapes = <String>{};
    for (var i = 0; i < instructions.length; i++) {
      final instruction = instructions[i];
      if (instruction.mnemonic != 'Store') continue;
      final cell = instruction.resolved;
      if (cell == null || cell < from || cell >= to) continue;
      final value = _valueBelow(s, i);
      if (value == null) {
        shapes.add('other');
        use.onlySignedConstants = false;
        continue;
      }
      if (value.alias != null) {
        aliases.add(value.alias!);
        shapes.add('alias');
        use.onlySignedConstants = false;
        continue;
      }
      if (value.constWord != null || value.literal != null) {
        shapes.add(value.literal == '0' || value.literal == '-0' ? 'zero' : 'const');
        if (value.literal == '0') use.zeroed = true;
        use.constantStore = true;
        if (value.negated || (value.literal?.startsWith('-') ?? false)) {
          use.negatedStore = true;
        }
        continue;
      }
      if (value.cell != null) {
        final other = s.slotOf[value.cell!];
        if (other != null && other.name == slot.name) {
          // A value the slot already holds: `x = K * x` is a scale, not a copy.
          use.scaledSource = slot.name;
          shapes.add('self');
          continue;
        }
        if (other != null && other.isContainer) {
          use.elementOf = other.base;
          use.element = value.cell! - other.base;
          shapes.add('element');
          use.onlySignedConstants = false;
          continue;
        }
        shapes.add('cell');
        use.onlySignedConstants = false;
        continue;
      }
      shapes.add('other');
      use.onlySignedConstants = false;
    }
    // `x = x + K` / `x = x + y`: the slot's own read is the first operand.
    for (var i = 2; i < instructions.length; i++) {
      final instruction = instructions[i];
      if (instruction.mnemonic != 'Add' && instruction.mnemonic != 'Subtract') continue;
      final right = _valueBelow(s, i);
      final left = _leftOperand(s, i);
      if (right == null || left == null || left.cell == null) continue;
      if (left.cell! < from || left.cell! >= to) continue;
      if (right.cell != null) {
        use.selfCell = true;
      } else if (right.constWord != null || right.literal != null) {
        use.selfStep = true;
      }
    }
    // `x = K * y` / `x = y * K`: a value scaled by a constant is named for what it scales.
    for (var i = 2; i < instructions.length; i++) {
      final instruction = instructions[i];
      if (instruction.mnemonic != 'Store') continue;
      final cell = instruction.resolved;
      if (cell == null || cell < from || cell >= to) continue;
      final product = _skipBack(instructions, i - 1);
      if (product < 0) continue;
      final op = instructions[product].mnemonic;
      if (op != 'Multiply' && op != 'Divide') continue;
      final right = _valueBelow(s, product);
      final left = _leftOperand(s, product);
      final factor = right?.constWord != null || right?.literal != null ? left : right;
      if (factor == null || factor.cell == null) continue;
      use.scaledSource = s._cellRef(factor.cell!);
    }
    if (aliases.length == 1) use.alias = aliases.single;
    if (!shapes.contains('alias')) use.alias = null;
    if (use.alias != null) {
      final alias = use.alias!;
      use.comparesWithAlias = _comparedWith(s, slot, alias);
    }
    use.comparedWithConstant = _comparesWithConstant(s, slot);
    return use;
  }

  /// True when the slot is one operand of a comparison against a constant.
  static bool _comparesWithConstant(_Synthesis s, _Slot slot) {
    final instructions = s.disassembly.instructions;
    const comparisons = {
      'Equal',
      'NotEqual',
      'Less',
      'LessOrEqual',
      'Greater',
      'GreaterOrEqual',
    };
    for (var i = 0; i < instructions.length; i++) {
      if (!comparisons.contains(instructions[i].mnemonic)) continue;
      final right = _valueBelow(s, i);
      final left = _leftOperand(s, i);
      if (right == null || left == null) continue;
      final leftIsSlot = left.cell != null &&
          left.cell! >= slot.base &&
          left.cell! < slot.base + slot.cells;
      final rightIsSlot = right.cell != null &&
          right.cell! >= slot.base &&
          right.cell! < slot.base + slot.cells;
      if (!leftIsSlot && !rightIsSlot) continue;
      final other = leftIsSlot ? right : left;
      if (other.constWord != null || other.literal != null) return true;
    }
    return false;
  }

  /// True when the slot is one operand of `==`/`!=` against a read of [alias].
  static bool _comparedWith(_Synthesis s, _Slot slot, String alias) {
    final instructions = s.disassembly.instructions;
    const equalities = {'Equal', 'NotEqual'};
    for (var i = 0; i < instructions.length; i++) {
      if (!equalities.contains(instructions[i].mnemonic)) continue;
      final right = _valueBelow(s, i);
      final left = _leftOperand(s, i);
      if (right == null || left == null) continue;
      final leftIsSlot = left.cell != null &&
          left.cell! >= slot.base &&
          left.cell! < slot.base + slot.cells;
      final rightIsSlot = right.cell != null &&
          right.cell! >= slot.base &&
          right.cell! < slot.base + slot.cells;
      if (leftIsSlot && right.alias == alias) return true;
      if (rightIsSlot && left.alias == alias) return true;
    }
    return false;
  }
}

/// The value instruction [at] pushes, when it pushes one of the simple shapes ([_SimpleValue]).
_SimpleValue? _valueOf(_Synthesis s, int at) {
  final instructions = s.disassembly.instructions;
  var i = at;
  if (i < 0 || i >= instructions.length) return null;
  final instruction = instructions[i];
  switch (instruction.mnemonic) {
    case 'Push':
      final cell = instruction.resolved;
      return cell == null ? null : _SimpleValue(cell: cell);
    case 'ReadField':
      final link = s.links[(instruction.parameterWord >> 8) & 0xFF];
      if (link == null || (instruction.parameterWord & 0xFF) != 1) return null;
      return _SimpleValue(alias: link.written);
    case 'PushConst':
      final word = instruction.resolved;
      return word == null ? null : _SimpleValue(constWord: word);
    case 'PushImm':
      return _SimpleValue(literal: '${instruction.resolved ?? 0}');
    case 'Negate':
      final inner = _valueOf(s, _skipBack(instructions, i - 1));
      if (inner == null) return null;
      if (inner.literal != null) {
        final body = inner.literal!;
        return _SimpleValue(
          literal: body.startsWith('-') ? body.substring(1) : '-$body',
        );
      }
      if (inner.constWord != null) {
        return _SimpleValue(constWord: inner.constWord, negated: !inner.negated);
      }
      return null;
  }
  return null;
}

/// The value ending at instruction [end]: the simple value the operand's own instructions start
/// from, so `Push cell; IntToNumber` is the cell and `Push a; Push b; Add` is `a`.
_SimpleValue? _operandValue(_Synthesis s, int end) {
  if (end < 0) return null;
  return _valueOf(s, _operandStart(s.disassembly.instructions, end));
}

/// The value pushed immediately before instruction [at].
_SimpleValue? _valueBelow(_Synthesis s, int at) => _operandValue(s, at - 1);

/// The first operand of the operator at [op].
_SimpleValue? _leftOperand(_Synthesis s, int op) => _operandValue(
  s,
  _operandStart(s.disassembly.instructions, op - 1) - 1,
);

/// The instruction index the expression ending at [end] starts at.
///
/// Walks back until the instructions read so far consume exactly what they produce, and keeps
/// going while it is standing on a conversion, because a conversion is part of the operand it
/// widens rather than an operand of its own.
int _operandStart(List<ScriptInstruction> instructions, int end) {
  var need = 0;
  var i = end;
  while (i >= 0) {
    final instruction = instructions[i];
    need += _consumed(instruction) - _produced(instruction.mnemonic);
    if (need <= 0 && !_conversion(instruction.mnemonic)) return i;
    i--;
  }
  return 0;
}

/// Values instruction [instruction] takes from the stack.
int _consumed(ScriptInstruction instruction) {
  switch (instruction.mnemonic) {
    case 'Push':
    case 'PushImm':
    case 'PushConst':
    case 'ReadField':
      return 0;
    case 'RenderRead':
      return 3;
    case 'RenderWrite':
      return 4;
    case 'Absolute':
    case 'Negate':
    case 'Not':
    case 'IntToNumber':
    case 'NumberToInt':
    case 'ToBool':
      return 1;
    case 'Add':
    case 'Subtract':
    case 'Multiply':
    case 'Divide':
    case 'Modulo':
    case 'Minimum':
    case 'Maximum':
    case 'And':
    case 'Or':
      return instruction.resolved ?? 2;
    case 'Select':
      return 3;
    case 'Limit':
      return 3;
    case 'Transform':
      return 6;
    case 'ByteGet':
      return 2;
    case 'BytePut':
      return 3;
    case 'Drop':
      return 1;
    case 'Power':
      return 2;
  }
  return 0;
}

/// Values instruction [mnemonic] leaves on the stack: one, for the operations above.
int _produced(String mnemonic) {
  switch (mnemonic) {
    case 'Push':
    case 'PushImm':
    case 'PushConst':
    case 'ReadField':
    case 'RenderRead':
    case 'Absolute':
    case 'Negate':
    case 'Not':
    case 'RenderWrite':
    case 'IntToNumber':
    case 'NumberToInt':
    case 'ToBool':
    case 'GetTime':
    case 'Add':
    case 'Subtract':
    case 'Multiply':
    case 'Divide':
    case 'Modulo':
    case 'Minimum':
    case 'Maximum':
    case 'Power':
    case 'And':
    case 'Or':
    case 'Select':
    case 'Limit':
      return 1;
  }
  return 0;
}

/// How a [_SimpleValue] is written in the recovered text: a cell's name, the alias, or the
/// constant's name.
String? _valueLabel(_Synthesis s, _SimpleValue value) {
  if (value.cell != null) return s._cellRef(value.cell!);
  if (value.alias != null) return value.alias;
  if (value.constWord != null) return s.constNameOf(value.constWord!);
  return value.literal;
}

/// The known type of a [_SimpleValue], from the cells typed so far.
String? _valueType(_Synthesis s, _SimpleValue value, Map<int, String> known) {
  if (value.cell != null) return known[value.cell!];
  if (value.alias != null) {
    for (final link in s.links.values) {
      if (link.written == value.alias) {
        return _scriptTypeWord(s.fieldTypes[link.blockInfo & ~0xFF]);
      }
    }
  }
  return null;
}

/// The instruction index [i] lands on after skipping the conversions the compiler inserts, which
/// state no source text of their own.
int _skipForward(List<ScriptInstruction> instructions, int i) {
  while (i < instructions.length && _conversion(instructions[i].mnemonic)) {
    i++;
  }
  return i;
}

/// The instruction index [i] lands on going back past the conversions.
int _skipBack(List<ScriptInstruction> instructions, int i) {
  while (i >= 0 && _conversion(instructions[i].mnemonic)) {
    i--;
  }
  return i;
}

bool _conversion(String mnemonic) =>
    mnemonic == 'IntToNumber' || mnemonic == 'NumberToInt' || mnemonic == 'ToBool';

/// The written type a field's `ValueInfo` data type stands for, or null when it stands for none
/// the language can declare on one cell.
String? _scriptTypeWord(int? dataType) {
  if (dataType == null) return null;
  switch (DataType.fromValue(dataType)) {
    case DataType.number:
      return 'number';
    case DataType.integer:
      return 'index';
    case DataType.bool_:
      return 'bool';
    case DataType.colour:
      return 'colour';
    case DataType.uint32:
      return 'uint32';
    default:
      return null;
  }
}

/// [name] without a trailing `Element<n>`: a factor derived from a container's elements is named
/// for the container, not for the one element the first site happened to use.
String _withoutElement(String name) {
  final match = RegExp(r'Element\d+$').firstMatch(name);
  return match == null ? name : name.substring(0, match.start);
}

/// The field's own name in lower camel case, for a name built out of it (`brightnessHigh`).
String _fieldShort(_Link link) {
  final at = link.at;
  final dot = at.lastIndexOf('.');
  var name = dot < 0 ? at : at.substring(dot + 1);
  if (name.startsWith('@')) name = name.substring(1);
  // A keyed name is `Name[k]`: the key is an address, not part of a name that can be declared, so
  // the derived constant names drop it (`lidPosValue5` would be a different key's name too).
  final key = name.indexOf('[');
  if (key >= 0) name = name.substring(0, key);
  if (!_writableName(name)) name = 'field${(link.blockInfo >> 8) & 0xFF}';
  return name[0].toLowerCase() + name.substring(1);
}

/// True when [name] can be written as an identifier (`Script Language.md:7`).
bool _writableName(String name) =>
    name.isNotEmpty && RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name) && name != '_';

/// [name] with its first letter upper-cased, for the middle of a compound name.
String _capitalised(String name) =>
    name.isEmpty ? name : name[0].toUpperCase() + name.substring(1);

/// One bracketed literal a body writes into its own cells: the three instructions that state it,
/// the data words it moves, and the text the language states it as.
class _LiteralRun {
  const _LiteralRun({
    required this.first,
    required this.last,
    required this.offset,
    required this.cells,
    required this.base,
    required this.text,
  });

  /// The first instruction: the `PushImm` that names the literal's first data word.
  final int first;

  /// The last instruction: the `CopyFromConst` itself.
  final int last;

  /// The literal's first word in the data section.
  final int offset;

  /// The words it moves: the `CopyFromConst` parameter.
  final int cells;

  /// The first cell of the body run it is written into.
  final int base;

  /// `[1, 2, 3]`, or `[[1, 2, 3], [4, 5, 6]]` for a `matrix<r, c>`.
  final String text;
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
