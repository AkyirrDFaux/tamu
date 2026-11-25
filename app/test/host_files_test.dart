import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/host_files.dart';

/// The save path must still reach a dialog with the payload and a suggested
/// name that carries the extension: `saveFile` never filtered anything through
/// `type` / `allowedExtensions` (deprecated in file_picker 13.4, removed in
/// v14), so the name is the only hint the dialog gets.
void main() {
  group('saveBytesWithPicker', () {
    test('hands the dialog the suggested name and the whole payload', () async {
      String? askedName;
      Uint8List? askedBytes;
      Future<String?> fake(String fileName, Uint8List bytes) async {
        askedName = fileName;
        askedBytes = bytes;
        return 'file:///home/akyirr/tamu_backup_2026-11-25.zip';
      }

      final target = await saveBytesWithPicker(
        fileName: 'tamu_backup_2026-11-25.zip',
        bytes: const [1, 2, 3, 254],
        dialog: fake,
      );

      expect(target, 'file:///home/akyirr/tamu_backup_2026-11-25.zip');
      expect(askedName, 'tamu_backup_2026-11-25.zip');
      expect(askedBytes, [1, 2, 3, 254]);
    });

    test('a cancelled dialog is null, not an empty location', () async {
      Future<String?> cancel(String fileName, Uint8List bytes) async => null;

      expect(
        await saveBytesWithPicker(
          fileName: 'file.bin',
          bytes: const [0],
          dialog: cancel,
        ),
        isNull,
      );
    });

    test('the payload is copied, not aliased', () async {
      Uint8List? askedBytes;
      Future<String?> keep(String fileName, Uint8List bytes) async {
        askedBytes = bytes;
        return null;
      }

      final source = [7, 8, 9];
      await saveBytesWithPicker(
        fileName: 'file.bin',
        bytes: source,
        dialog: keep,
      );
      source[0] = 0;
      source.add(10);

      expect(askedBytes, [7, 8, 9]);
    });

    test('a backup name carries its extension, since nothing filters', () async {
      String? askedName;
      Future<String?> keep(String fileName, Uint8List bytes) async {
        askedName = fileName;
        return null;
      }

      // What BackupPage passes: the extension lives in the name alone.
      await saveBytesWithPicker(
        fileName: 'tamu_backup_2026-11-25.zip',
        bytes: const [0],
        dialog: keep,
      );

      expect(askedName, endsWith('.zip'));
    });
  });
}
