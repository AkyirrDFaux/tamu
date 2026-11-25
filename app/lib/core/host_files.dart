/// Host-side file IO helpers shared by the backup and storage pages.
///
/// On desktop the file picker exposes a local path the app can read itself; on
/// Android/iOS it returns a content URI, so reads go through the `PlatformFile`
/// the picker returns. [saveBytesWithPicker] lets the picker write the bytes on
/// every platform (file_picker 13 hands it the payload).
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';

Future<void> writePlatformFile(String path, List<int> bytes) async {
  await File(path).writeAsBytes(bytes);
}

List<int> readPlatformFile(String path) => File(path).readAsBytesSync();

/// The save dialog [saveBytesWithPicker] goes through: it suggests [fileName],
/// writes [bytes] itself and answers the chosen location (a file URI on
/// desktop, a content URI on mobile), or null when the user cancels.
///
/// A parameter rather than a global so a test can drive the wrapper without a
/// platform channel.
typedef SaveFileDialog =
    Future<String?> Function(String fileName, Uint8List bytes);

/// Shows a save dialog and stores [bytes]. Returns the chosen location, or null
/// when the user cancels.
///
/// file_picker 13 takes the payload in [FilePicker.saveFile] and writes it
/// itself on every platform, so the app no longer writes the file after the
/// dialog. The suggested [fileName] is then the dialog's only hint - which is
/// why a backup passes a name ending in `.zip`: `saveFile`'s `type` and
/// `allowedExtensions` never filtered anything, are deprecated in 13.4 and are
/// removed in v14, so nothing passes them.
Future<String?> saveBytesWithPicker({
  required String fileName,
  required List<int> bytes,
  SaveFileDialog? dialog,
}) => (dialog ?? _pickerSaveFile)(fileName, Uint8List.fromList(bytes));

Future<String?> _pickerSaveFile(String fileName, Uint8List bytes) async {
  final target = await FilePicker.saveFile(fileName: fileName, bytes: bytes);
  return target?.toString();
}
