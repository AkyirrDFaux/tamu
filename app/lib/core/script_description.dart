/// The description block of a script image (Docs/Services/Script.md "Description Block").
///
/// A file may carry a block after its binding records: the four-byte `BodyHash` first, then an
/// app-only payload the device treats as opaque bytes. The hash covers the file's own bytes from
/// offset 0 through the last binding record, so it is the one proof that the metadata in the
/// block - and the source the app holds beside it - describes *this* body. A body edited outside
/// the app no longer matches and the readable view refuses to name anything from it.
///
/// The service doc leaves the payload's fields OPEN, so the app's own shape is stated here, in
/// one place, and nowhere else:
///
///     uint8 version (4)
///     records, until the block ends:
///       uint8  kind       0 cell, 1 field, 2 local function, 3 constant,
///                         4 linked library function, 5 alias
///       kind 0-4:
///         uint16 index    cell index, BlockInfo, the body's entry instruction
///                         index, data-word offset, or the CallLib pair word
///         uint16 length   cells/words the entry spans, 0 when it spans one; for
///                         a local function, in_count low byte, out_count high
///         uint8  nameLength
///         bytes  name      printable ASCII
///       kind 5 (alias):
///         uint32 blockInfo  the field's BlockInfo: type 10bit, instance 6bit,
///                           field uint8, key uint8 - the id, never a name
///         uint16 count      the alias's length in cells (version 4); version 3
///                           carried one byte, so an old record cannot state
///                           more than 255 cells
///         uint8  nameLength   the name the text used; 0 when the field is only
///                             ever written inline, so the text has no name for it
///         uint8  fieldNameLength  the field name as STORED (`_` folded to a space)
///         uint8  blockNameLength  the block name as stored; decoration only, the
///                                 blockInfo is the truth, 0 when unknown
///         bytes  name, fieldName, blockName
///
/// The alias count is the only length in this payload that has a ceiling: a `uint16`
/// states at most 65,535 cells ([scriptDescriptionAliasMaxCells]). That is the
/// format's own limit, not a chosen one - nothing in `Docs/` bounds a field - so a
/// binding above it is refused by name at the compile rather than written truncated;
/// the encoder throws rather than clamp. The kind-3 `field` record already states its
/// length as a `uint16`, which is why the alias record does the same as of version 4.
///
/// A payload this decoder cannot read is reported and yields no names at all: half the names
/// would mean half the view guessed, which is what the hash exists to prevent.
library;

import 'bootloader.dart' show Bootloader;
import 'script_disassembler.dart';
import 'types.dart' show u16FromBytes, uint32FromBytes;

/// The payload version this app writes.
///
/// Version 1 keyed a function by its record index in the body's function table, which this
/// layout no longer carries. Version 2 keys a local function by its body's entry instruction
/// index (what a `Call` carries) and a linked one by its `CallLib` pair, and adds each local
/// function's in/out counts in the record's `length` field, so the editor and the readable view
/// keep the metadata the body no longer holds (`Script.md:291`). Version 3 adds an `alias` record
/// (kind 5): the name a script gave a field, the field's `BlockInfo`, its length in cells and the
/// names as stored, so both views can print `@Block.Field` instead of a bare instruction and a
/// text can be rebuilt from the image alone. Version 4 widens that record's cell count from one
/// byte to a `uint16`, matching the kind-3 `field` record: a field of 256 cells or more states
/// its true length instead of a wrapped one, at the cost of one byte per alias.
const int scriptDescriptionVersion = 4;

/// The oldest payload this decoder still reads: a version-2 payload has no alias records but its
/// cell, field, function, constant and library records are laid out as version 3's are, so a
/// script written before aliases keeps its names. Version 3 is read with its one-byte alias count
/// ([scriptDescriptionAliasBytesV3]); only versions 4 and up carry the two-byte count.
const int scriptDescriptionOldestVersion = 2;

/// Bytes of a record's fixed part: kind, index, length and the name's length.
const int scriptDescriptionRecordBytes = 6;

/// Bytes of an alias record's fixed part in version 4: kind, the `BlockInfo` word, the two-byte
/// cell count and the three name lengths.
const int scriptDescriptionAliasBytes = 10;

/// The same fixed part in a version-3 payload, whose cell count was one byte. A payload written
/// before version 4 still reads at this width, and an alias in it cannot state more than 255
/// cells - which is exactly the wrap version 4 removes.
const int scriptDescriptionAliasBytesV3 = 9;

/// The most cells an alias record can state: its count is a `uint16`.
///
/// This is the record's own ceiling, not a chosen one - no document bounds a field's cells - so
/// a binding above it is a named compile refusal (`ScriptCompileFault.bindingTooLarge`) and the
/// encoder throws rather than write a truncated length.
const int scriptDescriptionAliasMaxCells = 0xFFFF;

/// What a description entry names.
enum ScriptDescriptionKind {
  /// A cell of the loaded cell space (`Push`, `Store`).
  cell(0, 'cell'),

  /// A block field, keyed by its `BlockInfo` word (the data word a field operation's parameter
  /// offset points at).
  field(1, 'field'),

  /// A local function, keyed by its body's entry instruction index - the index a `Call`
  /// carries. Its record's `length` holds `in_count` in the low byte and `out_count` in the
  /// high byte.
  localFunction(2, 'local function'),

  /// A constant, keyed by its data-word offset.
  constant(3, 'constant'),

  /// A linked library function, keyed by its `CallLib` pair word (slot in the high 4 bits, the
  /// function index in the low 12).
  linkedFunction(4, 'linked function'),

  /// A field a script aliases or writes inline, keyed by the field's `BlockInfo` word: the name
  /// the text used (empty when it has none), the field's length in cells, and the names as stored.
  /// One entry per alias, because a field a script reads and writes is one alias and direction no
  /// longer decides what is stored.
  alias(5, 'alias'),

  /// A declared input's default: the register field it belongs to and the cells the declaration
  /// writes into it. This is the image's own input-default block (`Script Language.md` "Aliases":
  /// the declaration and the field are one thing), carried in the description block because the
  /// v3 header has no part for it and the device never reads it.
  declaredDefault(6, 'declared default');

  const ScriptDescriptionKind(this.code, this.label);

  /// The byte the payload's kind field carries.
  final int code;

  /// The kind spelled out, as a view prints it.
  final String label;

  /// The kind a payload byte names, or null for a byte this app never writes.
  static ScriptDescriptionKind? ofCode(int code) {
    for (final kind in values) {
      if (kind.code == code) return kind;
    }
    return null;
  }
}

/// One named thing in a script: a cell, a field, a local function, a constant or a linked
/// library function.
class ScriptDescriptionEntry {
  const ScriptDescriptionEntry({
    required this.kind,
    required this.index,
    required this.name,
    this.length = 0,
    this.fieldName = '',
    this.blockName = '',
    this.words = const [],
  });

  /// A local function: [entry] is the instruction index its body starts at (what a `Call`
  /// carries), and its record carries the two counts.
  const ScriptDescriptionEntry.localFunction({
    required int entry,
    required this.name,
    int inCount = 0,
    int outCount = 0,
  }) : kind = ScriptDescriptionKind.localFunction,
       index = entry,
       length = ((outCount & 0xFF) << 8) | (inCount & 0xFF),
       fieldName = '',
       blockName = '',
       words = const [];

  /// A linked library function: the `CallLib` slot and function index it is named by.
  const ScriptDescriptionEntry.linkedFunction({
    required int slot,
    required int function,
    required this.name,
  }) : kind = ScriptDescriptionKind.linkedFunction,
       index = ((slot & 0xF) << 12) | (function & 0xFFF),
       length = 0,
       fieldName = '',
       blockName = '',
       words = const [];

  /// A field the script aliases, or writes inline: [blockInfo] is the field's `BlockInfo` word -
  /// the id, never a name - [count] its length in cells, [name] the name the text used (empty
  /// when the field is only ever written inline), [fieldName] the field's name as stored and
  /// [blockName] the block's name as stored, which is decoration for the reader.
  ///
  /// Since the access form (2026-12-05) this record is the APP'S VIEW of a field the script
  /// touches and of what the load validated - not a copy map: the body carries no cells for an
  /// alias, the link table states the address, and the record only names it so a view prints
  /// `@Block.Field` and a text can be rebuilt from the image alone. It never binds a field to a
  /// cell range, and nothing in the device reads it.
  const ScriptDescriptionEntry.alias({
    required int blockInfo,
    required int count,
    required this.name,
    required this.fieldName,
    this.blockName = '',
  }) : kind = ScriptDescriptionKind.alias,
       index = blockInfo,
       length = count,
       words = const [];

  /// A declared input's default: [blockInfo] is the field the declaration names, and [words] the
  /// cells its `= value` writes - the input-default block of the image, app-only like the rest of
  /// this payload.
  const ScriptDescriptionEntry.declaredDefault({
    required int blockInfo,
    required List<int> words,
  }) : kind = ScriptDescriptionKind.declaredDefault,
       index = blockInfo,
       length = words.length,
       name = '',
       fieldName = '',
       blockName = '',
       words = words;

  /// The cell index, `BlockInfo`, function entry index, data-word offset or `CallLib` pair the
  /// entry names. For a [ScriptDescriptionKind.alias] it is the field's 32-bit `BlockInfo` word,
  /// which is why that one record carries it as a `uint32`.
  final int index;

  /// The name; never blank for a cell, field, function or constant, because a blank name would
  /// label one as nothing. An [ScriptDescriptionKind.alias] may be blank: a field the script only
  /// ever writes inline has no name in the text at all, and its record then carries only the
  /// stored field name.
  final String name;

  /// Cells (a field), data words (a constant), or the two counts a local function carries.
  final int length;

  /// For an [ScriptDescriptionKind.alias], the field's name as the device stores it: the written
  /// name with every `_` folded to a space (`Script Language.md:100`). Empty for the other kinds.
  final String fieldName;

  /// For an [ScriptDescriptionKind.alias], the block's name as stored - decoration, because the
  /// `BlockInfo` is the id that decides which block is meant. Empty when it was not recorded.
  final String blockName;

  /// The cells a [ScriptDescriptionKind.declaredDefault] writes into its field; empty for every
  /// other kind. This is the image's input-default block: the value a declared input starts at,
  /// read by [scriptDeclaredInputs] so the app can seed the register row the declaration names.
  final List<int> words;

  /// What the record names.
  final ScriptDescriptionKind kind;

  /// The block's type, 10 bits of the `BlockInfo` word (`Script.md:315`).
  int get blockType => (index >> 22) & 0x3FF;

  /// The block's instance, 6 bits of the `BlockInfo` word.
  int get blockInstance => (index >> 16) & 0x3F;

  /// The field's index within its block, 8 bits of the `BlockInfo` word.
  int get fieldIndex => (index >> 8) & 0xFF;

  /// The field's key, the low 8 bits of the `BlockInfo` word.
  int get fieldKey => index & 0xFF;

  /// The block as a reader names it: the stored name when the record carries one, else the
  /// structural `block<type>` (plus the instance when the field names a nonzero one).
  String get blockLabel => blockName.isNotEmpty
      ? blockName
      : blockInstance == 0
          ? 'block$blockType'
          : 'block$blockType.$blockInstance';

  /// The field as a reader names it: the stored name, else the structural `f<index>`.
  String get fieldLabel => fieldName.isNotEmpty ? fieldName : 'f$fieldIndex';

  /// The `@Block.Field` form both views print for this alias.
  String get atLabel => '@$blockLabel.$fieldLabel';

  /// Words the function's caller pushes, for a local function; 0 otherwise.
  int get inCount => length & 0xFF;

  /// Words the function leaves for its caller, for a local function; 0 otherwise.
  int get outCount => (length >> 8) & 0xFF;

  /// The library slot a [ScriptDescriptionKind.linkedFunction] names.
  int get librarySlot => (index >> 12) & 0xF;

  /// The function index a [ScriptDescriptionKind.linkedFunction] names.
  int get libraryFunctionIndex => index & 0xFFF;
}

/// A local function as the description block names it: its body's entry instruction, its name and
/// the two counts the app compiled in.
class ScriptDescriptionFunction {
  const ScriptDescriptionFunction({
    required this.entry,
    required this.name,
    this.inCount = 0,
    this.outCount = 0,
  });

  /// Instruction index of the body's first instruction: what a `Call` carries.
  final int entry;

  final String name;

  /// Words the caller pushes before the call.
  final int inCount;

  /// Words the callee leaves on the stack.
  final int outCount;
}

/// A description block, read: its stored hash, the hash this body actually has, and the entries.
class ScriptDescription {
  const ScriptDescription({
    required this.version,
    required this.bodyHash,
    required this.computedHash,
    required this.entries,
    this.problem,
  });

  /// The payload version the block carries (0 when the block is too short to say).
  final int version;

  /// The hash the block records over the body (`Script.md:278`).
  final int bodyHash;

  /// The CRC-32 this body actually hashes to.
  final int computedHash;

  /// The named entries, in the order the payload carries them.
  final List<ScriptDescriptionEntry> entries;

  /// Why the payload could not be read, or null when it was.
  final String? problem;

  /// True when the payload decoded AND its hash is this body's hash: the only state in which a
  /// name or a length from it may be used.
  bool get isVerified => problem == null && bodyHash == computedHash;

  /// The sentence a view prints when the block cannot be trusted, or null when it can.
  String? get refusal {
    if (problem != null) {
      return 'The description block cannot be read ($problem), so no name or length in it is '
          'used.';
    }
    if (bodyHash != computedHash) {
      return 'The description block records body hash 0x${_hex8(bodyHash)}, but this body '
          'hashes to 0x${_hex8(computedHash)}: the image was not compiled against that '
          'metadata, so no name or structure is taken from it.';
    }
    return null;
  }

  /// Cell names by cell index.
  Map<int, String> get cellNames => _names(ScriptDescriptionKind.cell);

  /// Field names by `BlockInfo` word.
  Map<int, String> get fieldNames => _names(ScriptDescriptionKind.field);

  /// The local functions, by the instruction index their body starts at.
  Map<int, ScriptDescriptionFunction> get localFunctions => {
    for (final entry in entries)
      if (entry.kind == ScriptDescriptionKind.localFunction)
        entry.index: ScriptDescriptionFunction(
          entry: entry.index,
          name: entry.name,
          inCount: entry.inCount,
          outCount: entry.outCount,
        ),
  };

  /// Linked library function names, by their `CallLib` pair word.
  Map<int, String> get linkedFunctionNames =>
      _names(ScriptDescriptionKind.linkedFunction);

  /// Constant names by data-word offset.
  Map<int, String> get constantNames => _names(ScriptDescriptionKind.constant);

  /// The cell count of each named field, by `BlockInfo` word.
  ///
  /// An alias record carries the field's length too, so a field whose only metadata is an alias
  /// entry - a field a script writes inline and never names - still gets its length.
  Map<int, int> get fieldLengths {
    final lengths = <int, int>{};
    for (final entry in entries) {
      if (entry.kind != ScriptDescriptionKind.field &&
          entry.kind != ScriptDescriptionKind.alias) {
        continue;
      }
      lengths[entry.index] = entry.length == 0 ? 1 : entry.length;
    }
    return lengths;
  }

  /// The aliases, by the field's `BlockInfo` word: one entry per alias, whatever the script does
  /// with it. A script that both reads and writes one field has one entry, because the field is
  /// one field and direction no longer decides what is stored.
  Map<int, ScriptDescriptionEntry> get fieldAliases => {
    for (final entry in entries)
      if (entry.kind == ScriptDescriptionKind.alias) entry.index: entry,
  };

  /// The name each alias gave its field, by `BlockInfo` word. A field a script only ever writes
  /// inline has no name in the text, so it is absent here while its alias record still exists.
  Map<int, String> get aliasNames => {
    for (final entry in entries)
      if (entry.kind == ScriptDescriptionKind.alias && entry.name.isNotEmpty)
        entry.index: entry.name,
  };

  /// The `@Block.Field` label each alias record states, by `BlockInfo` word - what both views
  /// print in place of a bare field instruction.
  Map<int, String> get aliasLabels => {
    for (final entry in entries)
      if (entry.kind == ScriptDescriptionKind.alias) entry.index: entry.atLabel,
  };

  /// The declared inputs' defaults, by the field's `BlockInfo` word: the cells each `= value` in
  /// the text wrote. This is the image's input-default block, and [scriptDeclaredInputs] is the
  /// reader an app-side caller uses.
  Map<int, List<int>> get declaredDefaults => {
    for (final entry in entries)
      if (entry.kind == ScriptDescriptionKind.declaredDefault)
        entry.index: entry.words,
  };

  Map<int, String> _names(ScriptDescriptionKind kind) => {
    for (final entry in entries)
      if (entry.kind == kind) entry.index: entry.name,
  };

  /// Reads [image]'s description block, or null when the image carries none.
  ///
  /// A block that cannot be read is still returned, with [problem] set and no entries: the view
  /// has to be able to say why it is not naming anything.
  static ScriptDescription? read(List<int> image) {
    final ScriptImageHeader header;
    try {
      header = ScriptDisassembler.readHeader(image);
    } on ScriptImageRefused {
      return null;
    }
    if (header.descriptionLength == 0) return null;
    final blockStart = header.descriptionOffset;
    final blockEnd = blockStart + header.descriptionLength;
    if (header.descriptionLength < 4) {
      return ScriptDescription(
        version: 0,
        bodyHash: 0,
        computedHash: scriptBodyHash(image),
        entries: const [],
        problem:
            'the block is ${header.descriptionLength} B, too short for its 4-byte body hash',
      );
    }
    final bodyHash = uint32FromBytes(image, blockStart);
    final computed = scriptBodyHash(image);
    final payload = image.sublist(blockStart + 4, blockEnd);
    final decoded = _decodePayload(payload);
    return ScriptDescription(
      version: decoded.version,
      bodyHash: bodyHash,
      computedHash: computed,
      entries: decoded.entries,
      problem: decoded.problem,
    );
  }

  /// The payload bytes [entries] encode (without the block's own four-byte hash).
  static List<int> encodePayload(List<ScriptDescriptionEntry> entries) {
    final out = <int>[scriptDescriptionVersion];
    for (final entry in entries) {
      final name = _ascii(entry.name);
      if (entry.kind == ScriptDescriptionKind.declaredDefault) {
        if (entry.words.isEmpty || entry.words.length > 0xFF) {
          throw ArgumentError.value(
            entry.words.length,
            'entry.words',
            'a declared default states its cell count as a uint8, so it cannot carry '
                '${entry.words.length} cell(s)',
          );
        }
        out
          ..add(entry.kind.code)
          ..addAll(_u32(entry.index))
          ..add(entry.words.length);
        for (final word in entry.words) {
          out.addAll(_u32(word));
        }
        continue;
      }
      if (entry.kind == ScriptDescriptionKind.alias) {
        if (entry.length < 0 || entry.length > scriptDescriptionAliasMaxCells) {
          // The record states its count as a uint16; writing the low bytes instead would encode a
          // length every view then trusts and no script vouches for.
          throw ArgumentError.value(
            entry.length,
            'entry.length',
            'an alias record states its cell count as a uint16, so it cannot name '
                '${entry.length} cells (the record states 0-$scriptDescriptionAliasMaxCells)',
          );
        }
        final field = _ascii(entry.fieldName);
        final block = _ascii(entry.blockName);
        out
          ..add(entry.kind.code)
          ..addAll(_u32(entry.index))
          ..add(entry.length & 0xFF)
          ..add((entry.length >> 8) & 0xFF)
          ..add(name.length)
          ..add(field.length)
          ..add(block.length)
          ..addAll(name)
          ..addAll(field)
          ..addAll(block);
        continue;
      }
      out
        ..add(entry.kind.code)
        ..add(entry.index & 0xFF)
        ..add((entry.index >> 8) & 0xFF)
        ..add(entry.length & 0xFF)
        ..add((entry.length >> 8) & 0xFF)
        ..add(name.length)
        ..addAll(name);
    }
    return out;
  }
}

/// The `BodyHash` of [image]: CRC-32/ISO-HDLC over the file's bytes from offset 0 through the
/// last binding record (`Script.md:278`). The description block itself is outside the range, so
/// the hash can be computed before the block is written and never depends on its own contents.
int scriptBodyHash(List<int> image) {
  final header = ScriptDisassembler.readHeader(image);
  return Bootloader.crc32(image.sublist(0, header.descriptionOffset));
}

/// A payload, decoded or refused.
class _DecodedPayload {
  const _DecodedPayload(this.version, this.entries, this.problem);

  final int version;
  final List<ScriptDescriptionEntry> entries;
  final String? problem;
}

_DecodedPayload _decodePayload(List<int> payload) {
  if (payload.isEmpty) {
    return const _DecodedPayload(0, [], 'the payload is empty');
  }
  final version = payload[0];
  if (version < scriptDescriptionOldestVersion ||
      version > scriptDescriptionVersion) {
    return _DecodedPayload(
      version,
      const [],
      'the payload is version $version, not one this app reads '
      '($scriptDescriptionOldestVersion-$scriptDescriptionVersion)',
    );
  }
  final entries = <ScriptDescriptionEntry>[];
  var at = 1;
  while (at < payload.length) {
    final kindCode = payload[at];
    final kind = ScriptDescriptionKind.ofCode(kindCode);
    if (kind == null) {
      return _DecodedPayload(
        version,
        const [],
        'record kind $kindCode at byte $at is not a kind this app writes',
      );
    }
    if (kind == ScriptDescriptionKind.declaredDefault) {
      if (at + 6 > payload.length) {
        return _DecodedPayload(
          version,
          const [],
          'a declared-default record at byte $at runs past the payload',
        );
      }
      final blockInfo = uint32FromBytes(payload, at + 1);
      final cells = payload[at + 5];
      final wordsAt = at + 6;
      if (cells == 0 || wordsAt + cells * 4 > payload.length) {
        return _DecodedPayload(
          version,
          const [],
          'the declared default at byte $at names $cells cell(s) and runs past the payload',
        );
      }
      entries.add(
        ScriptDescriptionEntry.declaredDefault(
          blockInfo: blockInfo,
          words: [
            for (var i = 0; i < cells; i++)
              uint32FromBytes(payload, wordsAt + i * 4),
          ],
        ),
      );
      at = wordsAt + cells * 4;
      continue;
    }
    if (kind == ScriptDescriptionKind.alias) {
      if (version < 3) {
        return _DecodedPayload(
          version,
          const [],
          'record kind $kindCode at byte $at is an alias, which version $version does not '
          'carry',
        );
      }
      final record = _decodeAlias(payload, at, version);
      if (record.problem != null) {
        return _DecodedPayload(version, const [], record.problem);
      }
      entries.add(record.entry!);
      at = record.end;
      continue;
    }
    if (at + scriptDescriptionRecordBytes > payload.length) {
      return _DecodedPayload(
        version,
        const [],
        'a record header at byte $at runs past the payload',
      );
    }
    final index = u16FromBytes(payload, at + 1);
    final length = u16FromBytes(payload, at + 3);
    final nameLength = payload[at + 5];
    final nameAt = at + scriptDescriptionRecordBytes;
    if (nameAt + nameLength > payload.length) {
      return _DecodedPayload(
        version,
        const [],
        'the name at byte $nameAt runs past the payload',
      );
    }
    if (nameLength == 0) {
      return _DecodedPayload(
        version,
        const [],
        'the record at byte $at has no name',
      );
    }
    if (!_printable(payload, nameAt, nameLength)) {
      return _DecodedPayload(
        version,
        const [],
        'the name at byte $nameAt is not printable ASCII',
      );
    }
    entries.add(
      ScriptDescriptionEntry(
        kind: kind,
        index: index,
        length: length,
        name: String.fromCharCodes(payload.sublist(nameAt, nameAt + nameLength)),
      ),
    );
    at = nameAt + nameLength;
  }
  return _DecodedPayload(version, entries, null);
}

/// One alias record, read: the entry and where it ends, or the sentence naming why it cannot be
/// read.
class _AliasRead {
  const _AliasRead.done(this.entry, this.end) : problem = null;
  const _AliasRead.refused(this.problem) : entry = null, end = 0;

  final ScriptDescriptionEntry? entry;
  final String? problem;
  final int end;
}

/// One alias record: the entry, or the sentence naming why the payload cannot be read.
///
/// [version] decides the record's width: 3 states its cell count in one byte, 4 and up in two.
_AliasRead _decodeAlias(List<int> payload, int at, int version) {
  final fixedBytes = version >= 4
      ? scriptDescriptionAliasBytes
      : scriptDescriptionAliasBytesV3;
  if (at + fixedBytes > payload.length) {
    return const _AliasRead.refused('an alias record runs past the payload');
  }
  final blockInfo = uint32FromBytes(payload, at + 1);
  final count = version >= 4
      ? u16FromBytes(payload, at + 5)
      : payload[at + 5];
  final lengthsAt = version >= 4 ? at + 7 : at + 6;
  final nameLength = payload[lengthsAt];
  final fieldLength = payload[lengthsAt + 1];
  final blockLength = payload[lengthsAt + 2];
  final nameAt = at + fixedBytes;
  final fieldAt = nameAt + nameLength;
  final blockAt = fieldAt + fieldLength;
  final end = blockAt + blockLength;
  if (end > payload.length) {
    return const _AliasRead.refused('an alias name runs past the payload');
  }
  if (count == 0) {
    return const _AliasRead.refused('an alias record names no cells');
  }
  // An EMPTY field name is a state the writer produces, not a broken record: a dynamic block's row
  // that its `.DN_` file leaves unnamed has no name to state, so the record carries the address and
  // the empty name (`_recordFieldName`, "an unnamed field is addressed by its number" - owner,
  // 2026-12-06). Reading it as a fault made every body compiled against such a row unreadable - the
  // whole akyirr rig's dynamic blocks - and the decompiler then refused it as a hash mismatch it was
  // not. Only the binding NAME is required, because the text reads a field through an alias; a
  // record with neither name nor field name is the inline store, which is exact.
  for (final (start, length) in [
    (nameAt, nameLength),
    (fieldAt, fieldLength),
    (blockAt, blockLength),
  ]) {
    if (!_printable(payload, start, length)) {
      return const _AliasRead.refused('an alias name is not printable ASCII');
    }
  }
  return _AliasRead.done(
    ScriptDescriptionEntry.alias(
      blockInfo: blockInfo,
      count: count,
      name: String.fromCharCodes(payload.sublist(nameAt, nameAt + nameLength)),
      fieldName: String.fromCharCodes(
        payload.sublist(fieldAt, fieldAt + fieldLength),
      ),
      blockName: String.fromCharCodes(
        payload.sublist(blockAt, blockAt + blockLength),
      ),
    ),
    end,
  );
}

bool _printable(List<int> bytes, int at, int length) {
  for (var i = at; i < at + length; i++) {
    if (bytes[i] < 0x20 || bytes[i] > 0x7E) return false;
  }
  return true;
}

List<int> _ascii(String text) {
  final out = <int>[];
  for (final unit in text.codeUnits) {
    if (unit < 0x20 || unit > 0x7E) {
      throw ArgumentError.value(
        text,
        'text',
        'the description payload carries printable ASCII only',
      );
    }
    out.add(unit);
  }
  return out;
}

List<int> _u32(int value) => [
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
];

String _hex8(int value) => value.toRadixString(16).padLeft(8, '0');
