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

/// One 4-byte function record: `entry u16 | in_count u8 | out_count u8`.
List<int> functionRecord(int entry, int inCount, int outCount) => [
  entry & 0xFF,
  (entry >> 8) & 0xFF,
  inCount & 0xFF,
  outCount & 0xFF,
];

/// A v3 script image, laid out as the docs describe it.
///
/// [words] is the instruction-word part (two words per instruction, from [instructionWords]);
/// [dataWords] the data section, one 32-bit constant each; [functions] the function records, one
/// [functionRecord] each; [libraries] the library table, one file id each. [names] writes a
/// description block carrying those entries, with the block's own `BodyHash` computed over the
/// bytes before it - [bodyHashOverride] builds the mismatched block a stale copy has.
/// [trailingBytes] adds bytes after the last part, unhashed, the way a foreign writer might.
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
  List<List<int>> functions = const [],
  List<int> libraries = const [],
  List<ScriptDescriptionEntry> names = const [],
  int? bodyHashOverride,
  int? instructionCountOverride,
  int? dataCountOverride,
  int reserved16 = 0,
  int trailingBytes = 0,
}) {
  final payload = names.isEmpty
      ? const <int>[]
      : ScriptDescription.encodePayload(names);
  final descriptionLength = payload.isEmpty ? trailingBytes : 4 + payload.length;

  final libraryOffset = fixtureHeaderSize;
  final functionOffset = libraryOffset + libraries.length * 2;
  final codeOffset = align4(functionOffset + functions.length * 4);
  final codeEnd = codeOffset + words.length * 2;
  final dataOffset = align4(codeEnd);
  final dataEnd = dataOffset + dataWords.length * 4;
  final total = dataEnd + descriptionLength;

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
  image[7] = functions.length & 0xFF;
  image[8] = functions.length & 0xFF;
  image[9] = libraries.length & 0xFF;
  image[10] = 0; // binding records
  image[11] = 0; // reserved
  u16(12, instructionCountOverride ?? words.length ~/ 2); // this file's own instructions
  u16(14, reserved16); // the header's second Reserved field, 0
  u16(16, dataCountOverride ?? dataWords.length);
  u16(18, 0xFFFF); // ConstantFileId: this file shares no constant file
  u32(20, descriptionLength);
  u32(24, 0);
  u32(28, 0);

  for (var i = 0; i < libraries.length; i++) {
    u16(libraryOffset + i * 2, libraries[i]);
  }
  for (var i = 0; i < functions.length; i++) {
    final record = functions[i];
    for (var b = 0; b < 4; b++) {
      image[functionOffset + i * 4 + b] = b < record.length ? record[b] : 0;
    }
  }
  for (var i = 0; i < words.length; i++) {
    u16(codeOffset + i * 2, words[i]);
  }
  for (var i = 0; i < dataWords.length; i++) {
    u32(dataOffset + i * 4, dataWords[i]);
  }
  if (payload.isNotEmpty) {
    // The block's hash covers the file through its last binding record, which is where the
    // block starts (`Script.md:278`).
    u32(dataEnd, bodyHashOverride ?? Bootloader.crc32(image.sublist(0, dataEnd)));
    image.setRange(dataEnd + 4, dataEnd + 4 + payload.length, payload);
  }
  return image;
}
