/// A stored script this phone did not write is SHOWN from its body, never just refused.
///
/// The owner (2026-12-05): the xmas setup was uploaded from the PC, so the phone holds no source
/// record for either body - and `reopenStoredScript`'s no-record path fell straight into
/// `ScriptDraft.fromStoredImage`, whose v3 rule is a by-name refusal. The body is perfectly
/// readable and the device is running it; refusing to look at it was the bug.
///
/// The gate is the row test below over the REAL xmas body (`test/fixtures/xmas/SCR_xmas_v3.bin`),
/// read through a store that holds no record for it, exactly as the page does.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_decompiler.dart' show ScriptDecompileRefusal;
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_readable.dart';
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/sha256.dart';

void main() {
  final xmas = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
  const fileName = 'SCR_001';

  /// A store with no file on disk: every lookup is a body this phone never wrote.
  ScriptSourceStore emptyStore() => ScriptSourceStore(
    file: File('${Directory.systemTemp.path}/no-such-source.json'),
  );

  test('the fixture is the xmas body this phone exported', () {
    expect(
      xmas.length,
      248,
      reason: 'the frozen xmas v3 image (link-call layout)',
    );
    expect(
      sha256Hex(xmas),
      '1a63b8faa7fe3ea8919e2b6147268872baf604d5cd9af7fd4a800746e2d4eac5',
    );
    expect(ScriptDisassembler.tryReadHeader(xmas), isNotNull);
  });

  test(
    'with no source record the body opens as a readable view, not a refusal',
    () async {
      final store = emptyStore();
      await store.load();
      expect(
        store.lookup('serial:LENOVO', fileName),
        isNull,
        reason: 'the store holds no record for this file',
      );

      // What the page does with no record: it asks for the body view first, and only a body it
      // cannot decode is refused.
      final body = readOnlyScriptBody(xmas, fileName: fileName);
      expect(body, isNotNull, reason: 'a v3 body that disassembles is shown');
      expect(body!.readable.mode, ScriptReadableMode.structural);
      expect(body.bodyHash, scriptBodyHash(xmas));
      expect(body.bodyHashText, '0x4fb6f274');
      expect(body.instructionCount, 50);
      expect(body.cellCount, 3);
      expect(body.linkCount, 2);
      expect(
        body.description,
        isNull,
        reason: 'the file carries no description block',
      );

      // The body itself is read back as the language's text, and THIS one refuses: the fixture
      // carries no description block, so the field it reads has no alias name and the language
      // reads a field only through an alias. The refusal is named, and the structural rows are
      // then the fallback (`script_recovered_source_view_test.dart` draws both).
      final decompiled = body.decompiled;
      expect(decompiled.offered, isFalse);
      expect(decompiled.text, isNull);
      expect(decompiled.refusal!.name, ScriptDecompileRefusal.unsupported);
      expect(decompiled.refusal!.instruction, 5);
      expect(
        decompiled.refusal!.text,
        startsWith(
          'SCRIPT_DECOMPILE_UNSUPPORTED (instruction 5 at byte 52): the body reads @1008.0.0, '
          'and the description block records that field with no alias name',
        ),
      );

      // The rows the owner reads: the instructions' own shape, with placeholder names.
      final rows = [for (final line in body.readable.lines) line.text];
      expect(rows.length, 18);
      expect(rows.take(8).toList(), [
        'write block6.f0 ← [number(100)]',
        'while 1 is 0 → exit #49, repeat #3',
        'read block1008.f0 → 1 value',
        'c0 = block1008.f0[0]',
        'if c0 == c1 is 0 → skip to #16',
        'c2 = c2 + number(1)',
        'if c0 != c1 is 0 → skip to #25',
        'c2 = number(0)',
      ]);
      // And the same body is still refused as a DRAFT: no source, no editable buffer.
      expect(
        reopenStoredSource(image: xmas, fileName: fileName, record: null),
        isNull,
        reason: 'no record means no source, which is the body view above',
      );
      expect(
        () => ScriptDraft.fromStoredImage(xmas, fileName: fileName),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test('a truncated v3 body is still refused, by name', () {
    // The header declares 50 instructions; these bytes carry four words of them.
    final truncated = xmas.sublist(0, 48);
    expect(
      () => readOnlyScriptBody(truncated, fileName: fileName),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          allOf(
            contains(fileName),
            contains('is a v3 script image, but its body does not decode'),
            contains('runs past the end of the image'),
          ),
        ),
      ),
    );
    // And the draft path refuses the same file: it is never opened as an empty draft.
    expect(
      reopenStoredSource(image: truncated, fileName: fileName, record: null),
      isNull,
    );
    expect(
      () => ScriptDraft.fromStoredImage(truncated, fileName: fileName),
      throwsA(isA<FormatException>()),
    );
  });

  test('an unknown generation is still refused by the old parser, by name', () {
    // Not a v3 image (the encoding bit is clear) and not a readable previous-generation file:
    // the old parser owns it, and its refusal is the one the page shows.
    final junk = List<int>.filled(20, 0);
    expect(readOnlyScriptBody(junk, fileName: fileName), isNull);
    expect(
      reopenStoredSource(image: junk, fileName: fileName, record: null),
      isNull,
    );
    expect(
      () => ScriptDraft.fromStoredImage(junk, fileName: fileName),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('script file shorter than the header'),
        ),
      ),
    );
  });

  test('a body the app DID write still opens as its source, not as a body', () {
    // The other half of the rule: a record whose hash matches IS the source, and the read-only
    // view is never reached for it.
    final record = ScriptSourceRecord.fromText(
      'end\n',
      bodyHash: scriptBodyHash(xmas),
      functionName: 'Darkness switch',
    );
    expect(record, isNotNull);
    final source = reopenStoredSource(
      image: xmas,
      fileName: fileName,
      record: record,
    );
    expect(source, isNotNull);
    expect(source!.text, 'end\n');
    expect(source.functionName, 'Darkness switch');
  });
}
