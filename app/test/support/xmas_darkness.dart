/// Reads a `SCR_XXX` file off a device without the device: the app's own parser.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_file.dart';

/// The old-format body of xmas's slot-0 "Darkness switch", read from the core on 2026-12-05
/// (storage CID 5, `SCR_000`, 400 B) and frozen under `test/fixtures/xmas/`.
///
/// The device's stored script predates this format - its header is the previous generation,
/// which is why the image cannot be handed to `ScriptDisassembler` (that reads v3 only). The
/// compile step's input is the draft the app's own reader builds from it, which is what this
/// returns: the same 20 lines, 3 variables and 2 BlockInfo constants the device runs today.
ScriptDraft xmasDarknessDraft() {
  final bytes = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();
  if (bytes.isEmpty) {
    throw StateError(
      'the frozen xmas fixture is empty - re-read SCR_000 from the core',
    );
  }
  return ScriptDraft.fromFile(ScriptFileData.parse(bytes));
}

/// The fixture's bytes, for a test that wants the file itself.
Uint8List xmasDarknessBytes() =>
    File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();
