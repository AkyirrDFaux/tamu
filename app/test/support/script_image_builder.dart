/// A script image built to spec, for tests and fixtures (Docs/Services/Script.md "File Format").
///
/// The image is laid out from the documented layout - a 32-byte header, the library table, the
/// function records, the instruction words, the data section, the binding records - and
/// `script_disassembler_test.dart` pins the exact bytes of one image, so a drift in either side
/// shows up as a byte mismatch. The firmware lane's own cases are NOT read from here or from that
/// lane's live directory: the suite reads the app's frozen copy in `test/fixtures/corpus/`.
///
/// This is test support only: `lib/core/script_emitter.dart` is the app's real writer, and this
/// builder stays as the independent second writer the disassembler's byte-pinned image is laid
/// out with - `test/script_emitter_test.dart` emits the same program through the emitter and
/// compares the two, so a drift on either side shows up. The disassembler deliberately does not
/// depend on anything in here.
library;

import 'dart:typed_data';

import 'package:tamuapp/core/bootloader.dart' show Bootloader;
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/types.dart' show align4;

/// Bytes of a v3 script header.
const int fixtureHeaderSize = 32;

/// The two instruction words of one instruction: the opcode word (the opcode byte in bits 15-8,
/// zero in bits 7-0) and the parameter word.
List<int> instructionWords(int opcode, [int parameter = 0]) => [
  (opcode & 0xFF) << 8,
  parameter & 0xFFFF,
];

/// One 4-byte entry of a library's entry table: `entry u16 | in_count u8 | out_count u8`.
List<int> functionEntry(int entry, int inCount, int outCount) => [
  entry & 0xFF,
  (entry >> 8) & 0xFF,
  inCount & 0xFF,
  outCount & 0xFF,
];

/// A v3 script image, laid out as the docs describe it.
///
/// [words] is the instruction-word part (two words per instruction, from [instructionWords]);
/// [dataWords] the data section, one 32-bit constant each; [entries] a function library's entry
/// table, one [functionEntry] each; [libraries] the library table, one file id each. A script
/// carries the library table and no entry table, a library the entry table and no library table
/// (`Script.md:227`, `:238`). [names] writes a description block carrying those entries, with the
/// block's own `BodyHash` computed over the bytes before it - [bodyHashOverride] builds the
/// mismatched block a stale copy has. [trailingBytes] adds bytes after the last part, unhashed,
/// the way a foreign writer might.
///
/// The overrides exist to build the *broken* images the refusals are about (an `InstructionCount`
/// the body cannot fill, a non-zero Reserved at offset 14, a data section the header
/// mis-declares); a well-formed image needs none of them.
Uint8List buildScriptImage({
  // Properties word; bit 3 (encoding) is set by this format.
  int properties = 0x08,
  int cellCount = 16,
  int localCellCount = 16,
  int stackDepth = 8,
  List<int> words = const [],
  List<int> dataWords = const [],
  List<List<int>> entries = const [],
  List<int> libraries = const [],
  List<List<int>> links = const [],
  List<ScriptDescriptionEntry> names = const [],
  int? bodyHashOverride,
  int? instructionCountOverride,
  int? dataCountOverride,
  int reserved16 = 0,
  int? functionCountOverride,
  int? libraryCountOverride,
  int reserved8 = 0,
  int trailingBytes = 0,
}) {
  final payload = names.isEmpty
      ? const <int>[]
      : ScriptDescription.encodePayload(names);
  final descriptionLength = payload.isEmpty ? trailingBytes : 4 + payload.length;

  final isLibrary = properties & 0x04 != 0;
  final libraryOffset = fixtureHeaderSize;
  final libraryTableBytes = isLibrary ? 0 : libraries.length * 2;
  final entryTableOffset = libraryOffset + libraryTableBytes;
  final entryTableBytes = isLibrary ? entries.length * 4 : 0;
  final codeOffset = align4(entryTableOffset + entryTableBytes);
  final codeEnd = codeOffset + words.length * 2;
  final dataOffset = align4(codeEnd);
  final dataEnd = dataOffset + dataWords.length * 4;
  final linkOffset = dataEnd;
  final descriptionOffset = linkOffset + links.length * 8;
  final total = descriptionOffset + descriptionLength;

  final image = Uint8List(total);
  void u16(int offset, int value) {
    image[offset] = value & 0xFF;
    image[offset + 1] = (value >> 8) & 0xFF;
  }

  void u32(int offset, int value) {
    image[offset] = value & 0xFF;
    image[offset + 1] = (value >> 8) & 0xFF;
    image[offset + 2] = (value >> 16) & 0xFF;
    image[offset + 3] = (value >> 24) & 0xFF;
  }

  u16(0, properties);
  u16(2, cellCount);
  u16(4, localCellCount);
  image[6] = stackDepth & 0xFF;
  image[7] = functionCountOverride ?? (isLibrary ? entries.length & 0xFF : 0);
  image[8] = reserved8; // Reserved; the previous link layout held LocalFunctionCount
  image[9] = libraryCountOverride ?? (isLibrary ? 0 : libraries.length & 0xFF);
  image[10] = links.length & 0xFF; // link descriptions
  image[11] = 0; // reserved
  u16(12, instructionCountOverride ?? words.length ~/ 2); // this file's own instructions
  u16(14, reserved16); // the header's second Reserved field, 0
  u16(16, dataCountOverride ?? dataWords.length);
  u16(18, 0xFFFF); // ConstantFileId: this file shares no constant file
  u32(20, descriptionLength);
  u32(24, 0);
  u32(28, 0);

  if (isLibrary) {
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      for (var b = 0; b < 4; b++) {
        image[entryTableOffset + i * 4 + b] = b < entry.length ? entry[b] : 0;
      }
    }
  } else {
    for (var i = 0; i < libraries.length; i++) {
      u16(libraryOffset + i * 2, libraries[i]);
    }
  }
  for (var i = 0; i < words.length; i++) {
    u16(codeOffset + i * 2, words[i]);
  }
  for (var i = 0; i < dataWords.length; i++) {
    u32(dataOffset + i * 4, dataWords[i]);
  }
  for (var i = 0; i < links.length; i++) {
    final link = links[i];
    for (var word = 0; word < 4; word++) {
      u16(linkOffset + i * 8 + word * 2, word < link.length ? link[word] : 0);
    }
  }
  if (payload.isNotEmpty) {
    // The block's hash covers the file through its last link description, which
    // is where the block starts.
    u32(
      descriptionOffset,
      bodyHashOverride ?? Bootloader.crc32(image.sublist(0, descriptionOffset)),
    );
    image.setRange(
      descriptionOffset + 4,
      descriptionOffset + 4 + payload.length,
      payload,
    );
  }
  return image;
}
