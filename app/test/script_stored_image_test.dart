/// A stored `SCR_XXX` is opened by its GENERATION, never by its length.
///
/// The editor used to read every stored file with the previous generation's parser. After the
/// write path started producing v3 bodies (`lib/core/script_write.dart`), that parser either threw
/// "script file lengths exceed the file size" (a message about a corrupt device file, for a file
/// the app itself had just written) or, for a v3 image whose declared lengths happened to fit,
/// decoded a garbage draft that the next save would have recompiled into a different script.
///
/// [ScriptDraft.fromStoredImage] decides on the header: a v3 image is refused by name, a
/// previous-generation file is decoded and recompiles to the proven v3 body on save.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

class _RecordingWriter {
  final calls = <Uint8List>[];

  Future<bool> call(Uint8List image) async {
    calls.add(image);
    return true;
  }
}

void main() {
  final v3 = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
  final legacy = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();

  group('the editor opens a stored script by its generation', () {
    test('a v3 image is refused by name, not as a corrupt file', () {
      expect(v3, hasLength(248), reason: 'the frozen access-form image');
      expect(
        () => ScriptDraft.fromStoredImage(v3, fileName: 'SCR_000'),
        throwsA(
          isA<FormatException>()
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('SCR_000'),
                  contains('v3 script image'),
                  isNot(contains('lengths exceed')),
                ),
              ),
        ),
      );
    });

    test('a previous-generation image decodes and its save compiles to the proven body', () async {
      final draft = ScriptDraft.fromStoredImage(legacy, fileName: 'SCR_000');
      expect(draft.lines, isNotEmpty, reason: 'the old parser read the program');
      expect(draft.functionName, isNotEmpty);

      final writer = _RecordingWriter();
      final result = await writeScriptDraft(draft, write: writer.call);
      expect(writer.calls, hasLength(1));
      expect(
        result.image,
        equals(
          compileScript(
            draft,
            fieldTypes: const {0: DataType.number, 1: DataType.number},
          ).image,
        ),
        reason: 'an old stored script is recompiled to the image the compile proves',
      );
      // The frozen 248 B fixture is the pre-optimisation body; the shipped one is 236 B.
      expect(v3, hasLength(248));
      expect(result.image, hasLength(236));
    });
  });
}
