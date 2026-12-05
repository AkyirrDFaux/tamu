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
///     uint8 version (2)
///     records, until the block ends:
///       uint8  kind       0 cell, 1 field, 2 local function, 3 constant,
///                         4 linked library function
///       uint16 index      cell index, BlockInfo, the body's entry instruction
///                         index, data-word offset, or the CallLib pair word
///       uint16 length     cells/words the entry spans, 0 when it spans one; for
///                         a local function, in_count low byte, out_count high
///       uint8  nameLength
///       bytes  name        printable ASCII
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
/// keep the metadata the body no longer holds (`Script.md:291`).
const int scriptDescriptionVersion = 2;

/// Bytes of a record's fixed part: kind, index, length and the name's length.
const int scriptDescriptionRecordBytes = 6;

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
  linkedFunction(4, 'linked function');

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
       length = ((outCount & 0xFF) << 8) | (inCount & 0xFF);

  /// A linked library function: the `CallLib` slot and function index it is named by.
  const ScriptDescriptionEntry.linkedFunction({
    required int slot,
    required int function,
    required this.name,
  }) : kind = ScriptDescriptionKind.linkedFunction,
       index = ((slot & 0xF) << 12) | (function & 0xFFF),
       length = 0;

  final ScriptDescriptionKind kind;

  /// The cell index, `BlockInfo`, function entry index, data-word offset or `CallLib` pair the
  /// entry names.
  final int index;

  /// The name; never blank, because a blank name would label a cell as nothing.
  final String name;

  /// Cells (a field), data words (a constant), or the two counts a local function carries.
  final int length;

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
  Map<int, int> get fieldLengths {
    final lengths = <int, int>{};
    for (final entry in entries) {
      if (entry.kind != ScriptDescriptionKind.field) continue;
      lengths[entry.index] = entry.length == 0 ? 1 : entry.length;
    }
    return lengths;
  }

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
      final name = entry.name.codeUnits;
      out
        ..add(entry.kind.code)
        ..add(entry.index & 0xFF)
        ..add((entry.index >> 8) & 0xFF)
        ..add(entry.length & 0xFF)
        ..add((entry.length >> 8) & 0xFF)
        ..add(name.length & 0xFF)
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
  if (version != scriptDescriptionVersion) {
    return _DecodedPayload(
      version,
      const [],
      'the payload is version $version, not version $scriptDescriptionVersion',
    );
  }
  final entries = <ScriptDescriptionEntry>[];
  var at = 1;
  while (at < payload.length) {
    if (at + scriptDescriptionRecordBytes > payload.length) {
      return _DecodedPayload(
        version,
        const [],
        'a record header at byte $at runs past the payload',
      );
    }
    final kindCode = payload[at];
    final kind = ScriptDescriptionKind.ofCode(kindCode);
    if (kind == null) {
      return _DecodedPayload(
        version,
        const [],
        'record kind $kindCode at byte $at is not a kind this app writes',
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
    for (var i = nameAt; i < nameAt + nameLength; i++) {
      if (payload[i] < 0x20 || payload[i] > 0x7E) {
        return _DecodedPayload(
          version,
          const [],
          'the name at byte $nameAt is not printable ASCII',
        );
      }
    }
    if (nameLength == 0) {
      return _DecodedPayload(
        version,
        const [],
        'the record at byte $at has no name',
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

String _hex8(int value) => value.toRadixString(16).padLeft(8, '0');
