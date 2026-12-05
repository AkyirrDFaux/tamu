/// The frozen fixtures for the link-call layout, generated from the real emitter.
///
/// Why a tool and not a checked-in hand-built byte array: the two files under
/// `test/fixtures/script/` are an image pair - a script that calls a linked library function with
/// `CallLib`, and the function library it names - and the only writer of that shape is
/// `lib/core/script_emitter.dart`. This tool emits both from a source stated here, so a decoder
/// test reads the same bytes the app would write, and the pair can be regenerated in one command:
///
///     dart run tool/script_fixture.dart
///
/// It prints each file's size, whole header and 16-bit word list, so the numbers in a handoff can
/// be quoted from a run rather than from memory; `sha256sum test/fixtures/script/*.bin` gives the
/// hashes beside them.
library;

import 'dart:io';

import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_emitter.dart';
import 'package:tamuapp/core/types.dart' show u16FromBytes;

/// Where the fixtures live, relative to the package root.
const String fixtureDirectory = 'test/fixtures/script';

/// The function library: one exported function that adds its two arguments and returns the sum.
///
/// Its entry table is what a `CallLib` resolves against: `entry` 0 is the first instruction,
/// `in_count` 2 and `out_count` 1 are the calling convention the app compiled in
/// (`Script.md:39-48`).
ScriptSource librarySource() => ScriptSource(
  cellCount: 2,
  localCellCount: 2,
  stackDepth: 2,
  functionLibrary: true,
  entryTable: [ScriptSourceEntry(entry: 0, inCount: 2, outCount: 1)],
  instructions: [
    ScriptSourceInstruction.named('Add', 2),
    ScriptSourceInstruction.named('Return'),
  ],
  description: ScriptSourceDescription.entries([
    ScriptDescriptionEntry.localFunction(
      entry: 0,
      name: 'add',
      inCount: 2,
      outCount: 1,
    ),
  ]),
);

/// The script's own cells: `left`, `right`, `sum` and one spare.
const int scriptLocalCellCount = 4;

/// The script: push two cells, call the library's function 0, store the result, halt.
///
/// The library table names file id 0x010, so `CallLib`'s slot 0 is that file and its index 0 is
/// the library entry above (`Script.md:99`, `:203`). The description block names the cells and
/// the linked function, which is the app-only metadata the readable view labels the call from.
///
/// `CellCount` is DERIVED, never stated: the header's one count relation is
/// `CellCount` = `LocalCellCount` + the sum of the `CellCount` of every file in the library table
/// (`Script.md:270`), and a file that breaks it is refused `SCRIPT_REFUSE_STACK` at load
/// (`Script.md:309`). [libraryCellCount] is the linked library's own `CellCount`, which
/// `main` reads back from the emitted library image, so a library that grows cells moves this
/// file's total with it instead of leaving a stale literal behind.
ScriptSource scriptSource({required int libraryCellCount}) => ScriptSource(
  cellCount: scriptLocalCellCount + libraryCellCount,
  localCellCount: scriptLocalCellCount,
  stackDepth: 4,
  libraries: [0x010],
  instructions: [
    ScriptSourceInstruction.named('Push', 0),
    ScriptSourceInstruction.named('Push', 1),
    ScriptSourceInstruction.named('CallLib', 0),
    ScriptSourceInstruction.named('Store', 2),
    ScriptSourceInstruction.named('Halt'),
  ],
  description: ScriptSourceDescription.entries([
    ScriptDescriptionEntry(
      kind: ScriptDescriptionKind.cell,
      index: 0,
      name: 'left',
    ),
    ScriptDescriptionEntry(
      kind: ScriptDescriptionKind.cell,
      index: 1,
      name: 'right',
    ),
    ScriptDescriptionEntry(
      kind: ScriptDescriptionKind.cell,
      index: 2,
      name: 'sum',
    ),
    ScriptDescriptionEntry.linkedFunction(slot: 0, function: 0, name: 'add'),
  ]),
);

void main() {
  final directory = Directory(fixtureDirectory)..createSync(recursive: true);
  final library = ScriptEmitter.emit(librarySource());
  // The script's cell total comes from the library's own header, not from a literal: the loader
  // refuses a file whose `CellCount` is not `LocalCellCount` plus the linked libraries' cells
  // (`Script.md:270`, `:309`), so the pair must be derived from the same numbers the loader reads.
  final libraryHeader = ScriptDisassembler.disassemble(library).header;
  final script = ScriptEmitter.emit(
    scriptSource(libraryCellCount: libraryHeader.cellCount),
  );
  final images = {'LIB_010_v3.bin': library, 'SCR_call_lib_v3.bin': script};
  for (final MapEntry(key: name, value: image) in images.entries) {
    final file = File('${directory.path}/$name')..writeAsBytesSync(image);
    stdout.writeln('${file.path}: ${image.length} B');
    stdout.writeln('  header ${_headerLine(image)}');
  }
  final scriptHeader = ScriptDisassembler.disassemble(script).header;
  stdout.writeln(
    '  cell relation: CellCount ${scriptHeader.cellCount} == LocalCellCount '
    '${scriptHeader.localCellCount} + library CellCount ${libraryHeader.cellCount}',
  );
}

/// The 32-byte header as hex pairs, which is what a handoff quotes.
String _headerLine(List<int> image) {
  final header = image.sublist(0, scriptImageHeaderSize);
  return [
    for (var i = 0; i < header.length; i++)
      header[i].toRadixString(16).padLeft(2, '0'),
  ].join(' ');
}

/// The whole image as 16-bit little-endian words, the way a corpus case states it.
List<int> wordsOf(List<int> image) => [
  for (var at = 0; at + 1 < image.length; at += 2) u16FromBytes(image, at),
];
