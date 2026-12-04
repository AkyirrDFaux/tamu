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
///     uint8 version (1)
///     records, until the block ends:
///       uint8  kind       0 cell, 1 field, 2 function record, 3 constant
///       uint16 index      cell index, BlockInfo, function-record index or data-word offset
///       uint16 length     cells/words the entry spans, 0 when it spans one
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
const int scriptDescriptionVersion = 1;

/// Bytes of a record's fixed part: kind, index, length and the name's length.
const int scriptDescriptionRecordBytes = 6;

/// What a description entry names.
enum ScriptDescriptionKind {
  /// A cell of the loaded cell space (`Push`, `Store`).
  cell(0, 'cell'),

  /// A block field, keyed by its `BlockInfo` word (the data word a field operation's parameter
  /// offset points at).
  field(1, 'field'),

  /// A function record, keyed by its index in the function table.
  functionRecord(2, 'function'),

  /// A constant, keyed by its data-word offset.
  constant(3, 'constant');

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

/// One named thing in a script: a cell, a field, a function record or a constant.
class ScriptDescriptionEntry {
  const ScriptDescriptionEntry({
    required this.kind,
    required this.index,
    required this.name,
    this.length = 0,
  });

  final ScriptDescriptionKind kind;

  /// The cell index, `BlockInfo`, function-record index or data-word offset the entry names.
  final int index;

  /// The name; never blank, because a blank name would label a cell as nothing.
  final String name;

  /// Cells (a field) or data words (a constant) the entry spans, 0 when it spans one.
  final int length;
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

  /// Function names by function-record index.
  Map<int, String> get functionNames => _names(ScriptDescriptionKind.functionRecord);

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
