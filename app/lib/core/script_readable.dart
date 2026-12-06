/// The readable view of a decoded script image (Docs/App/Service Views/Script.md: the editor
/// "Shows everything in a organised human-readable format").
///
/// The disassembler hands over instructions; this reconstructs the source-level shape a person
/// reads, and nothing else. It is a **view, never a rewrite**: the semantic source stays the
/// truth, no bytecode is emitted back, and every line names the instruction span it was read
/// from, so the raw table is always one step away.
///
/// Three rules shape it:
///
///  * **Patterns, not words.** `Push c1; Push c2; Add 2; Store c3` is `c3 = c1 + c2`, not four
///    rows. Producers fold into their consumer, and a folded instruction carries no line of its
///    own - the line's span says which instructions it covers.
///  * **Names come from metadata the body hash verifies.** A cell is `lid_timeout` only when the
///    image's description block (or the app's compiled source) names it AND its body hash is
///    this body's hash; otherwise it is `c12`. A field is `Eye.Width` when named and
///    `block6.f2` when not - never a raw `BlockInfo` word.
///  * **No metadata, no reconstruction - unless a caller asks for structure.** Without a verified
///    description block or a matching compiled source the mode is [ScriptReadableMode.rawOnly] and
///    the view is the raw table: guessing the NAMES an image the app did not compile carries is
///    exactly the failure the hash exists to catch. A caller that only wants the body looked at
///    (the editor's read-only view of a script this phone did not write) passes `allowStructure`
///    and gets [ScriptReadableMode.structural]: the instructions' own shape, with every cell and
///    field left at its placeholder name.
library;

import 'script_description.dart';
import 'script_disassembler.dart';

/// How a readable view was produced, and therefore what its lines may claim.
enum ScriptReadableMode {
  /// The app holds the source this image was compiled from, its body hash matches, and every
  /// line carries the source line it came from.
  sourceMapped(
    'source-mapped',
    'Every line carries the source line the app compiled it from.',
  ),

  /// The metadata the body hash verifies names the cells and fields, but the app holds no
  /// source map for this body, so there are no source-line annotations.
  named(
    'named',
    'Names come from metadata the body hash verifies; the app holds no source map for this '
        'body.',
  ),

  /// Nothing names this body, but its instructions still lay out: the lines are reconstructed
  /// with placeholder names (`c3`, `block6.f0`), and the view says so.
  ///
  /// This is the mode a body the app did not compile is SHOWN in. Refusing to reconstruct it at
  /// all is what left a script uploaded from a PC with nothing to look at; a name is metadata,
  /// but which cell a `Store` writes follows from the instruction stream itself.
  structural(
    'structure only',
    'No metadata names this body, so its cells and fields are printed as c3 and block6.f0; the '
        'structure is the instructions\' own.',
  ),

  /// Nothing is reconstructed: the view is the raw instruction table.
  rawOnly(
    'raw only',
    'No description block is verified and no compiled source matches this body, so the raw '
        'table is the whole view.',
  );

  const ScriptReadableMode(this.label, this.description);

  /// The mode's short name, as a chip prints it.
  final String label;

  /// What the mode means, in one sentence, for the page's own note.
  final String description;
}

/// What the app holds of a script it compiled: the body hash the compile produced, the source
/// text, the instruction-to-source-line map, and its struct view (the names of cells, fields,
/// function records and constants).
///
/// The hash is the whole of its authority. A record whose [bodyHash] is not the body's own hash
/// describes some other image and is ignored entirely.
class ScriptCompiledSource {
  const ScriptCompiledSource({
    required this.bodyHash,
    this.source = const [],
    this.lineOfInstruction = const {},
    this.names = const [],
  });

  /// CRC-32/ISO-HDLC over the image's bytes from offset 0 through its last binding record - the
  /// same range the description block's own hash covers.
  final int bodyHash;

  /// The source text, one entry per line: `source[0]` is line 1.
  final List<String> source;

  /// Source line (1-based) per instruction index.
  final Map<int, int> lineOfInstruction;

  /// The app's struct view: the same entry shape the description payload carries, so the two
  /// can be merged without a second name model.
  final List<ScriptDescriptionEntry> names;
}

/// One reconstructed line: its text, the instruction span behind it, the stack depth before that
/// span, its block indentation, and the source line when the view is source-mapped.
class ScriptReadableLine {
  const ScriptReadableLine({
    required this.firstInstruction,
    required this.lastInstruction,
    required this.depth,
    required this.indent,
    required this.text,
    this.sourceLine,
  });

  /// The first instruction folded into this line.
  final int firstInstruction;

  /// The instruction that produced the line (the consumer, for a folded producer run).
  final int lastInstruction;

  /// The stack depth before [firstInstruction], or null when the analysis could not put a
  /// number there (a join with two different depths, an unreadable opcode, an unreachable
  /// instruction).
  final int? depth;

  /// Block indentation: 1 inside an `If` guard or a loop body.
  final int indent;

  /// The reconstructed text, without the indentation or the gutter.
  final String text;

  /// The source line (1-based) when the view is [ScriptReadableMode.sourceMapped], else null.
  final int? sourceLine;

  /// `#12` or `#4..5`: the instructions this line was read from.
  String get span => firstInstruction == lastInstruction
      ? '#$firstInstruction'
      : '#$firstInstruction..$lastInstruction';

  /// The depth as a reader sees it: a number, or `?` when it is not derivable.
  String get depthLabel => depth == null ? '?' : '${depth!}';
}

/// A decoded image, read: the mode, the lines, and the names the lines use.
class ScriptReadable {
  const ScriptReadable({
    required this.disassembly,
    required this.description,
    required this.compiled,
    required this.bodyHash,
    required this.mode,
    required this.lines,
    required this.instructionDepths,
    required this.cellNames,
    required this.fieldNames,
    this.fieldAliases = const {},
    required this.localFunctions,
    required this.linkedFunctionNames,
    required this.constantNames,
    required this.fieldLengths,
    this.reason,
  });

  final ScriptDisassembly disassembly;

  /// The image's own description block, or null when it carries none.
  final ScriptDescription? description;

  /// The app's record of the compile, or null when it holds none.
  final ScriptCompiledSource? compiled;

  /// CRC-32 over this image's body: what a metadata source has to match.
  final int bodyHash;

  final ScriptReadableMode mode;

  /// The reconstructed lines; empty in [ScriptReadableMode.rawOnly].
  final List<ScriptReadableLine> lines;

  /// The stack depth before each instruction, null where it is not derivable.
  final List<int?> instructionDepths;

  final Map<int, String> cellNames;
  final Map<int, String> fieldNames;

  /// The aliases the metadata records, by the field's `BlockInfo` word: what the script called
  /// each field, and both names as stored. A verified entry here is what a view prints as
  /// `@Block.Field` where it would otherwise print `block6.f2`.
  final Map<int, ScriptDescriptionEntry> fieldAliases;

  /// The `@Block.Field` label each field operation's parameter names, keyed by
  /// that parameter word - the shape the raw table's `fieldLabels` takes. A
  /// field the metadata does not verify has no entry, so a table given this map
  /// prints the bare parameter for it.
  ///
  /// `ReadField`/`WriteField` carry a link index and a cell count, so the link
  /// table resolves the field's `BlockInfo`; the foreign siblings still carry a
  /// data-word offset whose word is the `BlockInfo`.
  Map<int, String> get fieldLabelsByOffset {
    final labels = <int, String>{};
    final words = disassembly.dataWords;
    for (final instruction in disassembly.instructions) {
      final opcode = (instruction.opcodeWord >> 8) & 0xFF;
      if (!scriptFieldOpcodes.contains(opcode)) continue;
      final int? blockInfo;
      if (opcode == 0x81 || opcode == 0x82) {
        blockInfo = linkOf(instruction)?.blockInfo;
      } else {
        final offset = instruction.resolved;
        blockInfo = offset != null && offset >= 0 && offset < words.length
            ? words[offset]
            : null;
      }
      if (blockInfo == null) continue;
      final entry = fieldAliases[blockInfo];
      final label = entry?.atLabel ?? fieldNames[blockInfo];
      if (label != null) labels[instruction.parameterWord] = label;
    }
    return labels;
  }

  /// The link a `ReadField`/`WriteField` names, or null when the word names one
  /// the table does not carry.
  ScriptLink? linkOf(ScriptInstruction instruction) {
    final mnemonic = instruction.mnemonic;
    if (mnemonic != 'ReadField' && mnemonic != 'WriteField') return null;
    final index = (instruction.parameterWord >> 8) & 0xFF;
    for (final link in disassembly.links) {
      if (link.index == index) return link;
    }
    return null;
  }

  /// The local functions the metadata names, by the instruction index their body starts at:
  /// what a `Call` carries (`Script.md:203`).
  final Map<int, ScriptDescriptionFunction> localFunctions;

  /// The linked library function names, by their `CallLib` pair word.
  final Map<int, String> linkedFunctionNames;

  final Map<int, String> constantNames;

  /// The cell count of each named field, by `BlockInfo` word.
  final Map<int, int> fieldLengths;

  /// Why the view is not readable, in one sentence, when [mode] is
  /// [ScriptReadableMode.rawOnly]. Null otherwise.
  final String? reason;

  /// True when there is a reconstruction to show.
  bool get isReadable => mode != ScriptReadableMode.rawOnly;

  /// A cell's name: its metadata name, else `c12`.
  String nameOfCell(int index) => cellNames[index] ?? 'c$index';

  /// A field's name: the alias record's `@Block.Field`, else its metadata name, else a
  /// `Block.field` label never the raw word.
  String nameOfField(int blockInfo) =>
      fieldAliases[blockInfo]?.atLabel ??
      fieldNames[blockInfo] ??
      blockFieldLabel(blockInfo);

  /// A local function's name: its metadata name, else `fn<entry>`.
  String nameOfFunction(int entry) => localFunctions[entry]?.name ?? 'fn$entry';

  /// A linked library function's name: its metadata name, else the `lib.slot[index]` form the
  /// parameter itself reads as.
  String nameOfLibraryFunction(int pair) =>
      linkedFunctionNames[pair] ??
      'lib.${(pair >> 12) & 0xF}[${pair & 0xFFF}]';

  /// The line covering [instruction], or null when none does (a folded instruction is covered by
  /// its consumer's line; an instruction outside the reconstructed range has none).
  ScriptReadableLine? lineAt(int instruction) {
    for (final line in lines) {
      if (instruction >= line.firstInstruction &&
          instruction <= line.lastInstruction) {
        return line;
      }
    }
    return null;
  }

  /// The source text of [line], when the view is source-mapped.
  String? sourceTextOf(int? line) {
    if (line == null) return null;
    final source = compiled?.source;
    if (source == null || line < 1 || line > source.length) return null;
    return source[line - 1];
  }

  /// Reads [image] into a view.
  ///
  /// [disassembly] is the same image decoded. [compiled] is the app's record of the compile, or
  /// null; it is used only when its own body hash is this body's hash.
  ///
  /// [allowStructure] lets a body with NO verified metadata still be laid out, in
  /// [ScriptReadableMode.structural]: the lines are reconstructed from the instruction stream and
  /// every cell and field keeps its placeholder name. The editor's read-only body view asks for
  /// it - a script uploaded from a PC has to be lookable-at - while the default stays
  /// [ScriptReadableMode.rawOnly], so a view that promises the metadata's names never silently
  /// gains guesses.
  static ScriptReadable build({
    required List<int> image,
    required ScriptDisassembly disassembly,
    ScriptCompiledSource? compiled,
    bool allowStructure = false,
  }) {
    ScriptDescription? description;
    var bodyHash = 0;
    var laidOut = true;
    try {
      bodyHash = scriptBodyHash(image);
      description = ScriptDescription.read(image);
    } on ScriptImageRefused {
      laidOut = false;
    }

    final verified = description != null && description.isVerified;
    final matched = compiled != null && compiled.bodyHash == bodyHash;
    final cellNames = <int, String>{};
    final fieldNames = <int, String>{};
    final fieldAliases = <int, ScriptDescriptionEntry>{};
    final localFunctions = <int, ScriptDescriptionFunction>{};
    final linkedFunctionNames = <int, String>{};
    final constantNames = <int, String>{};
    final fieldLengths = <int, int>{};

    void absorb(
      Map<int, String> cells,
      Map<int, String> fields,
      Map<int, ScriptDescriptionFunction> functions,
      Map<int, String> linked,
      Map<int, String> constants,
      Map<int, int> lengths,
      Map<int, ScriptDescriptionEntry> aliases,
    ) {
      cellNames.addAll(cells);
      fieldNames.addAll(fields);
      fieldAliases.addAll(aliases);
      localFunctions.addAll(functions);
      linkedFunctionNames.addAll(linked);
      constantNames.addAll(constants);
      fieldLengths.addAll(lengths);
    }

    final block = description;
    if (block != null && block.isVerified) {
      absorb(
        block.cellNames,
        block.fieldNames,
        block.localFunctions,
        block.linkedFunctionNames,
        block.constantNames,
        block.fieldLengths,
        block.fieldAliases,
      );
    }
    // The app's own struct view wins over a file's block for the same entry: it is what the
    // editor is showing, and both describe the same body when the hash matched.
    final held = compiled;
    if (matched && held != null) {
      for (final entry in held.names) {
        switch (entry.kind) {
          case ScriptDescriptionKind.cell:
            cellNames[entry.index] = entry.name;
            break;
          case ScriptDescriptionKind.field:
            fieldNames[entry.index] = entry.name;
            fieldLengths[entry.index] = entry.length == 0 ? 1 : entry.length;
            break;
          case ScriptDescriptionKind.localFunction:
            localFunctions[entry.index] = ScriptDescriptionFunction(
              entry: entry.index,
              name: entry.name,
              inCount: entry.inCount,
              outCount: entry.outCount,
            );
            break;
          case ScriptDescriptionKind.linkedFunction:
            linkedFunctionNames[entry.index] = entry.name;
            break;
          case ScriptDescriptionKind.constant:
            constantNames[entry.index] = entry.name;
            break;
          case ScriptDescriptionKind.alias:
            fieldAliases[entry.index] = entry;
            fieldLengths[entry.index] = entry.length == 0 ? 1 : entry.length;
            break;
          case ScriptDescriptionKind.declaredDefault:
            // The input-default block names a value, not a cell, a field or a function: it adds
            // nothing to a view of the body, and `scriptDeclaredInputs` is its reader.
            break;
        }
      }
    }

    final depths = _analyseDepths(disassembly, fieldLengths, localFunctions);
    final ScriptReadableMode mode;
    String? reason;
    if (!laidOut) {
      mode = ScriptReadableMode.rawOnly;
      reason =
          'The image cannot be laid out as a script file, so nothing is reconstructed.';
    } else if (!verified && !matched && !allowStructure) {
      mode = ScriptReadableMode.rawOnly;
      final refusal = description?.refusal;
      if (refusal != null) {
        reason = refusal;
      } else {
        reason =
            'The image carries no description block, and the app holds no compiled source for '
            'this body: nothing here is reconstructed.';
      }
      if (compiled != null && !matched) {
        reason =
            '$reason The app holds a source for body 0x${_hex8(compiled.bodyHash)}, which is '
            'not this body\'s hash.';
      }
    } else if (matched &&
        held != null &&
        held.lineOfInstruction.isNotEmpty) {
      mode = ScriptReadableMode.sourceMapped;
    } else if (!verified && !matched) {
      // Laid out, but nothing names it: the structure is still the instructions' own, so the
      // body is shown with placeholder names rather than as a table of raw words.
      mode = ScriptReadableMode.structural;
      final refusal = description?.refusal;
      reason = refusal == null
          ? ScriptReadableMode.structural.description
          : '$refusal ${ScriptReadableMode.structural.description}';
    } else {
      mode = ScriptReadableMode.named;
    }

    final lines = mode == ScriptReadableMode.rawOnly
        ? const <ScriptReadableLine>[]
        : _Reconstructor(
            disassembly: disassembly,
            cellNames: cellNames,
            fieldNames: fieldNames,
            fieldAliases: fieldAliases,
            localFunctions: localFunctions,
            linkedFunctionNames: linkedFunctionNames,
            constantNames: constantNames,
            fieldLengths: fieldLengths,
            depths: depths,
            compiled: matched ? compiled : null,
          ).run();

    return ScriptReadable(
      disassembly: disassembly,
      description: description,
      compiled: compiled,
      bodyHash: bodyHash,
      mode: mode,
      lines: lines,
      instructionDepths: depths,
      cellNames: cellNames,
      fieldNames: fieldNames,
      fieldAliases: fieldAliases,
      localFunctions: localFunctions,
      linkedFunctionNames: linkedFunctionNames,
      constantNames: constantNames,
      fieldLengths: fieldLengths,
      reason: reason,
    );
  }
}

/// A field's structural label: `block6.f2` for type 6, field 2 (plus instance and key when the
/// access names them). Never the raw `BlockInfo` word - a reader cannot read one.
String blockFieldLabel(int blockInfo) {
  final type = (blockInfo >> 22) & 0x3FF;
  final instance = (blockInfo >> 16) & 0x3F;
  final field = (blockInfo >> 8) & 0xFF;
  final key = blockInfo & 0xFF;
  final extra = instance == 0 && key == 0 ? '' : '.$instance.$key';
  return 'block$type.f$field$extra';
}

// ---------------------------------------------------------------------------
// Stack depth
// ---------------------------------------------------------------------------

/// A stack effect: words consumed and words left behind.
class _Effect {
  const _Effect(this.pops, this.pushes);
  final int pops;
  final int pushes;
}

/// The stack depth before each instruction, or null where it is not derivable.
///
/// Entry is depth 0 and a local function's body enters with its `in_count` words already on the
/// stack - the count the description block carries, which for a parameter-taking body is the
/// frame base under the argument words (the `PullN` prologue consumes both). A join takes the
/// depth the first path through gives it; a second path
/// with a different depth is a program this decoder will not pretend to understand, and its
/// instructions keep whatever the first path said. Nothing here is read back from a device: it is
/// an abstract walk over the instruction list.
List<int?> _analyseDepths(
  ScriptDisassembly disassembly,
  Map<int, int> fieldLengths,
  Map<int, ScriptDescriptionFunction> functions,
) {
  final instructions = disassembly.instructions;
  final depths = List<int?>.filled(instructions.length, null);
  if (instructions.isEmpty) return depths;
  final work = <int>[0];
  depths[0] = 0;
  for (final function in functions.values) {
    final entry = function.entry;
    if (entry < 0 || entry >= instructions.length) continue;
    if (depths[entry] != null) continue;
    depths[entry] = function.inCount;
    work.add(entry);
  }
  while (work.isNotEmpty) {
    final index = work.removeLast();
    final before = depths[index];
    if (before == null) continue;
    final instruction = instructions[index];
    final effect = _effectOf(instruction, disassembly, fieldLengths, functions);
    if (effect == null || before < effect.pops) continue;
    final after = before - effect.pops + effect.pushes;
    for (final next in _successors(instruction, index, instructions.length)) {
      if (depths[next] != null) continue;
      depths[next] = after;
      work.add(next);
    }
  }
  return depths;
}

/// The stack effect of [instruction] (`Script.md:111-179`, the Pop/Push columns), or null when
/// this view cannot state it - an opcode the table does not assign, or a field whose length the
/// metadata does not carry.
_Effect? _effectOf(
  ScriptInstruction instruction,
  ScriptDisassembly disassembly,
  Map<int, int> fieldLengths,
  Map<int, ScriptDescriptionFunction> functions,
) {
  final count = instruction.resolved ?? 0;
  switch (instruction.mnemonic) {
    case 'Push':
    case 'PushConst':
    case 'PushImm':
    case 'GetTime':
      return const _Effect(0, 1);
    case 'Store':
    case 'Drop':
    case 'Log':
      return const _Effect(1, 0);
    case 'Modulo':
    case 'Power':
    case 'Xor':
    case 'Equal':
    case 'NotEqual':
    case 'Less':
    case 'LessOrEqual':
    case 'Greater':
    case 'GreaterOrEqual':
      return const _Effect(2, 1);
    case 'Minimum':
    case 'Maximum':
    case 'Add':
    case 'Subtract':
    case 'Multiply':
    case 'Divide':
    case 'And':
    case 'Or':
      return _Effect(count, 1);
    case 'Absolute':
    case 'Negate':
    case 'Not':
    case 'IntToNumber':
    case 'NumberToInt':
    case 'ToBool':
      return const _Effect(1, 1);
    case 'Limit':
    case 'Select':
      return const _Effect(3, 1);
    case 'Transform':
      return const _Effect(6, 6);
    case 'AddV':
    case 'SubV':
    case 'MulV':
    case 'DivV':
    case 'MinV':
    case 'MaxV':
      return _Effect(count * 2, count);
    case 'ByteGet':
      return const _Effect(2, 1);
    case 'BytePut':
      return const _Effect(3, 1);
    case 'If':
    case 'While':
    case 'WaitUntil':
      return const _Effect(1, 0);
    case 'Jump':
    case 'Nop':
    case 'ReportInfo':
    case 'Yield':
    case 'Halt':
    case 'Error':
    case 'Delay':
    case 'Return':
      return const _Effect(0, 0);
    case 'Call':
      // The callee's counts are the description block's, by the entry the call names; without
      // them the effect is unknown, not guessed as empty.
      final callee = functions[instruction.resolved];
      if (callee == null) return null;
      return _Effect(callee.inCount, callee.outCount);
    case 'CallLib':
      // A library entry's counts live in the library's own table, which this image does not
      // carry, so the depth past a linked call is not derivable here.
      return null;
    case 'ReadField':
    case 'WriteField':
    case 'ReadFieldForeign':
    case 'WriteFieldForeign':
      final length = _fieldLengthOf(instruction, disassembly, fieldLengths);
      if (length == null) return null;
      switch (instruction.mnemonic) {
        case 'ReadField':
          return _Effect(0, length);
        case 'WriteField':
          return _Effect(length, 0);
        case 'ReadFieldForeign':
          return _Effect(length + 1, length + 1);
        case 'WriteFieldForeign':
          return _Effect(length + 1, 1);
      }
      return null;
    case 'LoadScript':
      return const _Effect(2, 1);
    case 'UnloadScript':
    case 'Start':
    case 'Stop':
    case 'Pause':
    case 'Resume':
      return const _Effect(1, 1);
    case 'Copy':
    case 'CopyFromConst':
      return const _Effect(2, 0);
    case 'PushN':
      return _Effect(1, count);
    case 'PullN':
      return _Effect(count + 1, 0);
  }
  return null;
}

/// The cell count of the field a field instruction names, when the metadata
/// states it.
///
/// `ReadField`/`WriteField` name a link, whose own length is the field region;
/// the foreign siblings still name a data word holding the `BlockInfo`.
int? _fieldLengthOf(
  ScriptInstruction instruction,
  ScriptDisassembly disassembly,
  Map<int, int> fieldLengths,
) {
  if (instruction.mnemonic == 'ReadField' ||
      instruction.mnemonic == 'WriteField') {
    final index = (instruction.parameterWord >> 8) & 0xFF;
    for (final link in disassembly.links) {
      if (link.index != index) continue;
      final count = instruction.parameterWord & 0xFF;
      final declared = fieldLengths[link.blockInfo] ?? link.cells;
      return count < declared ? count : declared;
    }
    return null;
  }
  final offset = instruction.resolved;
  if (offset == null) return null;
  if (offset < 0 || offset >= disassembly.dataWords.length) return null;
  return fieldLengths[disassembly.dataWords[offset]];
}

/// The instructions control can reach from [index], with the stack depth carried unchanged.
List<int> _successors(
  ScriptInstruction instruction,
  int index,
  int length,
) {
  switch (instruction.mnemonic) {
    case 'Halt':
    case 'Return':
    case 'Error':
      return const [];
    case 'Jump':
      final target = instruction.resolved;
      return target != null && target >= 0 && target < length
          ? [target]
          : const [];
    case 'If':
    case 'While':
    case 'WaitUntil':
      final target = instruction.resolved;
      final out = <int>[];
      if (target != null && target >= 0 && target < length) out.add(target);
      if (index + 1 < length) out.add(index + 1);
      return out;
  }
  return index + 1 < length ? [index + 1] : const [];
}

// ---------------------------------------------------------------------------
// Reconstruction
// ---------------------------------------------------------------------------

/// A value on the expression stack: the text a line prints, and the cell or literal it came from
/// when it came from one.
class _Val {
  const _Val(this.text, {this.cell, this.literal});
  final String text;

  /// The cell index this value is, when it is one (`Push`, `PushN`, ...).
  final int? cell;

  /// The literal this value is, when it is one (`PushImm`), so a constant offset a program forms
  /// on the stack can still print as an offset.
  final int? literal;
}

/// A loop: the `While` at the key names [header] as its condition code and [jump] as its back
/// edge (`Script.md:187`).
class _Loop {
  const _Loop(this.header, this.jump);
  final int header;
  final int jump;
}

/// The single pass that turns instructions into lines.
class _Reconstructor {
  _Reconstructor({
    required this.disassembly,
    required this.cellNames,
    required this.fieldNames,
    this.fieldAliases = const {},
    required this.localFunctions,
    required this.linkedFunctionNames,
    required this.constantNames,
    required this.fieldLengths,
    required this.depths,
    this.compiled,
  });

  final ScriptDisassembly disassembly;
  final Map<int, String> cellNames;
  final Map<int, String> fieldNames;
  final Map<int, ScriptDescriptionEntry> fieldAliases;
  final Map<int, ScriptDescriptionFunction> localFunctions;
  final Map<int, String> linkedFunctionNames;
  final Map<int, String> constantNames;
  final Map<int, int> fieldLengths;
  final List<int?> depths;
  final ScriptCompiledSource? compiled;

  final List<ScriptReadableLine> lines = [];
  final List<_Val> _stack = [];

  /// Open blocks by their exclusive end index; the count is the current indentation.
  final List<int> _blockEnds = [];
  final Map<int, _Loop> _loops = {};

  /// The first instruction folded into the next line, or -1 when nothing is pending.
  int _foldStart = -1;

  /// Function bodies by their entry instruction, so a body starts with its arguments named and
  /// its `Return` knows whose body it ends: the description block's counts, keyed by the index a
  /// `Call` carries (`Script.md:203`, `:291`).
  final Map<int, ScriptDescriptionFunction> _entries = {};

  List<ScriptReadableLine> run() {
    final instructions = disassembly.instructions;
    _findLoops();
    for (final function in localFunctions.values) {
      if (function.entry <= 0 || function.entry >= instructions.length) continue;
      _entries[function.entry] = function;
    }
    for (var index = 0; index < instructions.length; index++) {
      _closeBlocks(index);
      _seedArguments(index);
      _step(index, instructions[index]);
    }
    return lines;
  }

  /// A function body starts with the words its caller pushed already on the stack (`Script.md:50`;
  /// a `PullN` prologue's index included), so the first statement that reads them names them
  /// `arg0`, `arg1`, ... rather than `?`.
  void _seedArguments(int index) {
    if (index == 0 || _stack.isNotEmpty) return;
    final record = _entries[index];
    if (record == null) return;
    for (var i = 0; i < record.inCount; i++) {
      _push(_Val('arg$i'));
    }
  }

  /// Finds each `While`'s back edge: the first `Jump` after it whose target is above it (the
  /// loop's own condition code).
  void _findLoops() {
    final instructions = disassembly.instructions;
    for (var index = 0; index < instructions.length; index++) {
      if (instructions[index].mnemonic != 'While') continue;
      final exit = instructions[index].resolved;
      final limit = exit != null && exit < instructions.length
          ? exit
          : instructions.length;
      for (var jumpAt = index + 1; jumpAt < limit; jumpAt++) {
        final jump = instructions[jumpAt];
        if (jump.mnemonic != 'Jump') continue;
        final target = jump.resolved;
        if (target == null || target >= index) continue;
        _loops[index] = _Loop(target, jumpAt);
        break;
      }
    }
  }

  void _closeBlocks(int at) {
    while (_blockEnds.isNotEmpty && _blockEnds.last <= at) {
      _blockEnds.removeLast();
    }
  }

  /// Opens a guarded region that ends at [end] (exclusive), when it holds any body instruction.
  void _openBlock(int from, int end) {
    final limit = _blockEnds.isEmpty
        ? disassembly.instructions.length
        : _blockEnds.last;
    final bounded = end < limit ? end : limit;
    if (bounded > from + 1) _blockEnds.add(bounded);
  }

  void _emit(int index, String text, {bool folds = true}) {
    final first = folds && _foldStart >= 0 ? _foldStart : index;
    lines.add(
      ScriptReadableLine(
        firstInstruction: first,
        lastInstruction: index,
        depth: depths[first],
        indent: _blockEnds.length,
        text: text,
        sourceLine: compiled?.lineOfInstruction[first],
      ),
    );
    if (folds) _foldStart = -1;
  }

  void _fold(int index) {
    if (_foldStart < 0) _foldStart = index;
  }

  void _push(_Val value) => _stack.add(value);

  _Val _pop() => _stack.isEmpty ? const _Val('?') : _stack.removeLast();

  /// Pops [count] values, returned deepest first - the order the operands were pushed in.
  List<_Val> _popMany(int count) {
    if (count <= 0) return const [];
    final out = <_Val>[];
    for (var i = 0; i < count; i++) {
      out.add(_pop());
    }
    return out.reversed.toList();
  }

  String _cellName(int? index) =>
      index == null ? '?' : (cellNames[index] ?? 'c$index');

  String _rangeOf(_Val value, int count) {
    final cell = value.cell;
    if (cell == null || count <= 0) return value.text;
    if (count == 1) return _cellName(cell);
    return '${_cellName(cell)}..${_cellName(cell + count - 1)}';
  }

  String _functionName(int? entry) =>
      entry == null ? '?' : (localFunctions[entry]?.name ?? 'fn$entry');

  /// The local body [index] belongs to: the function whose entry is the latest at or before it.
  /// The description block's entries are the only statement of where a body starts.
  ScriptDescriptionFunction? _bodyOf(int index) {
    ScriptDescriptionFunction? body;
    for (final function in _entries.values) {
      if (function.entry > index) continue;
      if (body == null || function.entry > body.entry) body = function;
    }
    return body;
  }

  void _step(int index, ScriptInstruction instruction) {
    switch (instruction.mnemonic) {
      case 'Push':
        _fold(index);
        _push(_Val(_cellName(instruction.resolved), cell: instruction.resolved));
        return;
      case 'PushImm':
        {
          _fold(index);
          final value = instruction.resolved ?? instruction.parameterWord;
          _push(_Val('$value', literal: value));
          return;
        }
      case 'PushConst':
        {
          _fold(index);
          final offset = instruction.resolved ?? instruction.parameterWord;
          _push(_Val(constantNames[offset] ?? '#$offset'));
          return;
        }
      case 'GetTime':
        _fold(index);
        _push(const _Val('time_ms'));
        return;
      case 'Store':
        {
          final value = _pop();
          _emit(index, '${_cellName(instruction.resolved)} = ${value.text}');
          return;
        }
      case 'Drop':
        _emit(index, 'drop ${_pop().text}');
        return;
      case 'Add':
        _nary(index, instruction, ' + ');
        return;
      case 'Subtract':
        _nary(index, instruction, ' - ');
        return;
      case 'Multiply':
        _nary(index, instruction, ' * ');
        return;
      case 'Divide':
        _nary(index, instruction, ' / ');
        return;
      case 'And':
        _nary(index, instruction, ' and ');
        return;
      case 'Or':
        _nary(index, instruction, ' or ');
        return;
      case 'Minimum':
        _callNary(index, instruction, 'min');
        return;
      case 'Maximum':
        _callNary(index, instruction, 'max');
        return;
      case 'Modulo':
        _binary(index, '%');
        return;
      case 'Xor':
        _binary(index, 'xor');
        return;
      case 'Equal':
        _binary(index, '==');
        return;
      case 'NotEqual':
        _binary(index, '!=');
        return;
      case 'Less':
        _binary(index, '<');
        return;
      case 'LessOrEqual':
        _binary(index, '<=');
        return;
      case 'Greater':
        _binary(index, '>');
        return;
      case 'GreaterOrEqual':
        _binary(index, '>=');
        return;
      case 'Power':
        _pair(index, 'pow');
        return;
      case 'Absolute':
        _unary(index, 'abs');
        return;
      case 'Negate':
        {
          final value = _pop();
          _fold(index);
          _push(_Val('-${value.text}'));
          return;
        }
      case 'Not':
        _unary(index, 'not');
        return;
      case 'IntToNumber':
        _unary(index, 'number');
        return;
      case 'NumberToInt':
        _unary(index, 'int');
        return;
      case 'ToBool':
        _unary(index, 'bool');
        return;
      case 'Limit':
        {
          final maximum = _pop();
          final minimum = _pop();
          final value = _pop();
          _fold(index);
          _push(
            _Val(
              'limit(${value.text}, ${minimum.text}, ${maximum.text})',
            ),
          );
          return;
        }
      case 'Select':
        {
          final otherwise = _pop();
          final whenTrue = _pop();
          final condition = _pop();
          _fold(index);
          _push(
            _Val(
              'select(${condition.text}, ${whenTrue.text}, ${otherwise.text})',
            ),
          );
          return;
        }
      case 'Transform':
        {
          final arguments = _popMany(6).map((v) => v.text).join(', ');
          _emit(index, 'transform($arguments) → 6 cells');
          for (var i = 0; i < 6; i++) {
            _push(_Val('transform[$i]'));
          }
          return;
        }
      case 'AddV':
        _vector(index, instruction, '+');
        return;
      case 'SubV':
        _vector(index, instruction, '-');
        return;
      case 'MulV':
        _vector(index, instruction, '*');
        return;
      case 'DivV':
        _vector(index, instruction, '/');
        return;
      case 'MinV':
        _vector(index, instruction, 'min');
        return;
      case 'MaxV':
        _vector(index, instruction, 'max');
        return;
      case 'ByteGet':
        {
          final byteIndex = _pop();
          final cell = _pop();
          _fold(index);
          _push(_Val('byte(${cell.text}, ${byteIndex.text})'));
          return;
        }
      case 'BytePut':
        {
          final byte = _pop();
          final byteIndex = _pop();
          final cell = _pop();
          _fold(index);
          _push(_Val('byte_put(${cell.text}, ${byteIndex.text}, ${byte.text})'));
          return;
        }
      case 'If':
        {
          final condition = _pop();
          final target = instruction.resolved ?? instruction.parameterWord;
          _emit(index, 'if ${condition.text} is 0 → skip to #$target');
          _openBlock(index, target);
          _stack.clear();
          return;
        }
      case 'While':
        {
          final condition = _pop();
          final exit = instruction.resolved ?? instruction.parameterWord;
          final loop = _loops[index];
          if (loop == null) {
            _emit(index, 'while ${condition.text} is 0 → exit #$exit');
            _openBlock(index, exit);
          } else {
            _emit(
              index,
              'while ${condition.text} is 0 → exit #$exit, repeat #${loop.header}',
            );
            _openBlock(index, loop.jump + 1);
          }
          _stack.clear();
          return;
        }
      case 'WaitUntil':
        {
          final condition = _pop();
          final target = instruction.resolved ?? instruction.parameterWord;
          _emit(index, 'wait until ${condition.text} (parks at #$target)');
          _stack.clear();
          return;
        }
      case 'Jump':
        {
          final target = instruction.resolved ?? instruction.parameterWord;
          _emit(
            index,
            target < index ? 'repeat → #$target' : 'jump → #$target',
            folds: false,
          );
          _stack.clear();
          return;
        }
      case 'Call':
        {
          // The parameter is the callee's entry instruction; its name and its counts come from
          // the description block (`Script.md:203`, `:291`).
          final entry = instruction.resolved;
          final callee = entry == null ? null : localFunctions[entry];
          final name = _functionName(entry);
          final arguments = _popMany(callee?.inCount ?? 0)
              .map((v) => v.text)
              .join(', ');
          final out = callee?.outCount ?? 0;
          _emit(
            index,
            out == 0
                ? '$name($arguments)'
                : '$name($arguments) → $out result${out == 1 ? '' : 's'}',
            folds: (callee?.inCount ?? 0) > 0,
          );
          for (var i = 0; i < out; i++) {
            _push(_Val(out == 1 ? '$name.result' : '$name.out$i'));
          }
          return;
        }
      case 'CallLib':
        {
          // A linked call: the library slot and the function index the parameter carries, named
          // as the pair itself reads (`Script.md:99`, `:203`). The library's entry table names
          // its function and counts, and it is not in this file.
          final pair = instruction.parameterWord;
          final label =
              'lib.${instruction.librarySlot}[${instruction.libraryFunctionIndex}]';
          final name = linkedFunctionNames[pair];
          _emit(
            index,
            name == null
                ? '$label(…) · linked call'
                : '$name(…) · linked as $label',
            folds: false,
          );
          // The library's entry states how many results the call leaves, and it is not in this
          // file: the expression stack starts afresh rather than claiming a count.
          _stack.clear();
          return;
        }
      case 'Return':
        {
          // `Return` carries no parameter: the body it ends is the one whose entry is the latest
          // at or before it (`Script.md:149`).
          final body = _bodyOf(index);
          final values = _popMany(body?.outCount ?? 0)
              .map((v) => v.text)
              .join(', ');
          final name = body == null ? '?' : _functionName(body.entry);
          _emit(
            index,
            values.isEmpty ? 'return · $name' : 'return $values · $name',
            folds: values.isNotEmpty,
          );
          _stack.clear();
          return;
        }
      case 'Halt':
        _emit(index, 'halt · the script enters Finished', folds: false);
        _stack.clear();
        return;
      case 'Error':
        _emit(index, 'error ${instruction.resolved ?? instruction.parameterWord}',
            folds: false);
        _stack.clear();
        return;
      case 'Delay':
        _emit(
          index,
          'delay ${instruction.resolved ?? instruction.parameterWord} ms',
          folds: false,
        );
        return;
      case 'Yield':
        _emit(index, 'yield · next pass', folds: false);
        return;
      case 'Nop':
        _emit(index, 'nop', folds: false);
        return;
      case 'ReportInfo':
        _emit(index, 'report_info', folds: false);
        return;
      case 'Log':
        _emit(index, 'log(${_pop().text})');
        return;
      case 'LoadScript':
        _service(index, 'load_script', 2);
        return;
      case 'UnloadScript':
        _service(index, 'unload_script', 1);
        return;
      case 'Start':
        _service(index, 'start', 1);
        return;
      case 'Stop':
        _service(index, 'stop', 1);
        return;
      case 'Pause':
        _service(index, 'pause', 1);
        return;
      case 'Resume':
        _service(index, 'resume', 1);
        return;
      case 'Copy':
        {
          final count = instruction.resolved ?? 0;
          final words = _popMany(2);
          final source = words.isNotEmpty ? words[0] : const _Val('?');
          final destination = words.length > 1 ? words[1] : const _Val('?');
          _emit(
            index,
            'copy ${_rangeOf(source, count)} → ${_rangeOf(destination, count)}',
          );
          return;
        }
      case 'CopyFromConst':
        {
          final count = instruction.resolved ?? 0;
          final words = _popMany(2);
          final offset = words.isNotEmpty ? words[0] : const _Val('?');
          final destination = words.length > 1 ? words[1] : const _Val('?');
          final literal = offset.literal;
          final source = literal == null
              ? offset.text
              : count <= 1
              ? '#$literal'
              : '#$literal..${literal + count - 1}';
          _emit(index, 'copy $source → ${_rangeOf(destination, count)}');
          return;
        }
      case 'PushN':
        {
          final count = instruction.resolved ?? 0;
          final start = _pop();
          _fold(index);
          for (var i = 0; i < count; i++) {
            final cell = start.cell;
            if (cell == null) {
              _push(_Val('cells[${start.text}+$i]'));
            } else {
              _push(_Val(_cellName(cell + i), cell: cell + i));
            }
          }
          return;
        }
      case 'PullN':
        {
          final count = instruction.resolved ?? 0;
          final words = _popMany(count + 1);
          final start = words.isNotEmpty ? words[0] : const _Val('?');
          final values = words.skip(1).map((v) => v.text).join(', ');
          _emit(index, '${_rangeOf(start, count)} = [$values]');
          return;
        }
      case 'ReadField':
      case 'WriteField':
      case 'ReadFieldForeign':
      case 'WriteFieldForeign':
        _field(index, instruction);
        return;
    }
    _emit(
      index,
      instruction.parameterText.isEmpty
          ? instruction.mnemonic
          : '${instruction.mnemonic} ${instruction.parameterText}',
      folds: false,
    );
  }

  void _binary(int index, String symbol) {
    final right = _pop();
    final left = _pop();
    _fold(index);
    _push(_Val('${left.text} $symbol ${right.text}'));
  }

  void _unary(int index, String name) {
    final value = _pop();
    _fold(index);
    _push(_Val('$name(${value.text})'));
  }

  void _pair(int index, String name) {
    final right = _pop();
    final left = _pop();
    _fold(index);
    _push(_Val('$name(${left.text}, ${right.text})'));
  }

  void _nary(int index, ScriptInstruction instruction, String separator) {
    final values = _popMany(instruction.resolved ?? 0)
        .map((v) => v.text)
        .join(separator);
    _fold(index);
    _push(_Val(values.isEmpty ? '?' : values));
  }

  void _callNary(int index, ScriptInstruction instruction, String name) {
    final arguments = _popMany(instruction.resolved ?? 0)
        .map((v) => v.text)
        .join(', ');
    _fold(index);
    _push(_Val('$name($arguments)'));
  }

  /// A vector operation, element by element: `AddV 3` over `[a, b, c]` and `[d, e, f]` leaves
  /// `a + d`, `b + e`, `c + f` on the stack, element 0 deepest (`Script.md:185`).
  void _vector(int index, ScriptInstruction instruction, String symbol) {
    final count = instruction.resolved ?? 0;
    final values = _popMany(count * 2);
    _fold(index);
    if (count <= 0) {
      _push(const _Val('?'));
      return;
    }
    for (var i = 0; i < count; i++) {
      final left = i < values.length ? values[i].text : '?';
      final right = i + count < values.length ? values[i + count].text : '?';
      _push(
        _Val(symbol == 'min' || symbol == 'max'
            ? '$symbol($left, $right)'
            : '$left $symbol $right'),
      );
    }
  }

  void _service(int index, String name, int arguments) {
    final values = _popMany(arguments).map((v) => v.text).join(', ');
    _emit(index, '$name($values) → status');
    _push(_Val('$name.status'));
  }

  /// A field access: the field's name from the link table and the metadata, no
  /// status word - an address either resolves or the access faults.
  void _field(int index, ScriptInstruction instruction) {
    final foreign = instruction.mnemonic == 'ReadFieldForeign' ||
        instruction.mnemonic == 'WriteFieldForeign';
    final read = instruction.mnemonic == 'ReadField' ||
        instruction.mnemonic == 'ReadFieldForeign';
    final int? blockInfo;
    final int length;
    if (foreign) {
      final offset = instruction.resolved;
      blockInfo = offset != null && offset >= 0 &&
              offset < disassembly.dataWords.length
          ? disassembly.dataWords[offset]
          : null;
      length = blockInfo == null ? 1 : (fieldLengths[blockInfo] ?? 1);
    } else {
      final linkIndex = (instruction.parameterWord >> 8) & 0xFF;
      ScriptLink? link;
      for (final candidate in disassembly.links) {
        if (candidate.index == linkIndex) {
          link = candidate;
          break;
        }
      }
      blockInfo = link?.blockInfo;
      final count = instruction.parameterWord & 0xFF;
      final declared = blockInfo == null ? count : (fieldLengths[blockInfo] ?? count);
      length = count < declared ? count : declared;
    }
    final name = blockInfo == null
        ? (foreign ? 'field@#${instruction.resolved}' : 'link ${(instruction.parameterWord >> 8) & 0xFF}')
        : (fieldAliases[blockInfo]?.atLabel ??
            fieldNames[blockInfo] ??
            blockFieldLabel(blockInfo));
    final words = _popMany(foreign ? length + 1 : length);
    final device = foreign && words.isNotEmpty ? words.first.text : null;
    final suffix = device == null ? '' : ' on device $device';
    if (read) {
      _emit(
        index,
        'read $name → ${length == 1 ? '1 value' : '$length values'}$suffix',
      );
      for (var i = 0; i < length; i++) {
        _push(_Val('$name[$i]'));
      }
      return;
    }
    final values = words
        .skip(foreign ? 1 : 0)
        .map((v) => v.text)
        .join(', ');
    _emit(index, 'write $name ← [$values]$suffix');
  }
}

String _hex8(int value) => value.toRadixString(16).padLeft(8, '0');
