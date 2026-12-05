/// The app's source store (`ScriptSourceStore`) fed by the BACKUP/RESTORE lane: a restored script
/// keeps its DOCUMENT, and an archive that is merely OPENED gives its text to this install.
///
/// A v3 BODY carries no source (`Docs/Services/Script.md` Model). The archive does carry it
/// (`BackupScript.text`), and the app's store now keeps exactly that shape - the text plus the
/// facts outside it (slot, Properties words, link names) and the body hash the text produced - so
/// a script uploaded from another machine can be INSPECTED and EDITED where it is opened.
///
/// The cases this file pins, one test each:
///   * a restore writes the body and records the archive's text; reopening gives that text, and
///     compiling it again writes the same bytes;
///   * opening an archive (building its plan) records the text of every script whose body the
///     device already holds: two records, quoted, then both scripts reopen and save unchanged with
///     the image hash not moving;
///   * a script the device holds with a DIFFERENT body is named and not recorded;
///   * the hash rule still refuses a body that changed under its record, by kind;
///   * a script the language cannot state as a text records no source (the read-only body view is
///     the fallback card t_3bd11189 added).
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/restore_core.dart';
import 'support/restore_script_fixtures.dart';

const String _serial = 'A1B2C3D4E5F60718293A4B5C6D7E8F90';

/// The restore's device, with the file table and whole-file reads modelled: the write stages,
/// fragments and renames, and the run reads the old bytes back before it overwrites them.
class _FakeCore extends RestoreCore {
  _FakeCore()
    : super(
        modelsFileTable: true,
        answersFileReads: true,
        throwOnUnknown: true,
      );
}

/// The live rig the archive is restored onto. It answers a SERIAL, because that is the identity a
/// restored source is keyed by once the read carries one.
LiveDevice _liveTarget(int id, {String? serial}) => LiveDevice(
  id: id,
  name: 'Tamu',
  serial: serial,
  capabilities: Capability.scripts,
  blocks: const [],
);

/// One document as a setup archive carries it: the text, its slot and its Properties words.
BackupScript _textScript(
  int slot,
  String text, {
  String name = '',
  List<String> properties = const [],
}) => BackupScript.fromText(slot, text, functionName: name, properties: properties);

/// The body [entry]'s text compiles to, as a restore would write it.
List<int> _bodyOf(BackupScript entry) {
  final compile = compileArchivedScript(entry, fields: const {});
  expect(compile.image, isNotNull, reason: compile.refusalText);
  return compile.image!;
}

void main() {
  late RequestChannel? previous;

  setUp(() => previous = requestChannel);
  tearDown(() => installRequestChannel(previous));

  late Directory dir;
  late File storeFile;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('tamu_restore_source');
    storeFile = File('${dir.path}/script_sources.json');
    addTearDown(() => dir.deleteSync(recursive: true));
  });

  /// The archive of xmas's own stored script: an OLD structured entry, whose program names a
  /// Register read the language has no statement for.
  BackupScript xmasStructured() => BackupScript.fromImage(
    0,
    File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync(),
  );

  group('a restore', () {
    test('records the archive\'s TEXT, and a reopen compiles the same bytes again', () async {
      final entry = _textScript(0, 'number a\na = 1\nend\n', name: 'Lamp');
      final core = _FakeCore();
      installRequestChannel(core);
      final live = _liveTarget(0x2711, serial: _serial);
      final plan = planFromSnapshot(
        devices: [
          scriptArchive(id: idFromString('39.1')!, scripts: [entry]),
        ],
        live: [live],
      );
      final store = ScriptSourceStore(file: storeFile);
      final report = await applyRestorePlan(plan, sourceStore: store);
      expect(report.failed, 0, reason: report.failures.toString());
      final image = core.files['SCR_000']!;

      // Read the record back through a FRESH instance: a record that only lives in the RAM of
      // the run is not a record the editor can reopen a script from after a restart.
      final reloaded = ScriptSourceStore(file: storeFile);
      await reloaded.load();
      final key = scriptSourceDeviceKey(deviceId: 0x2711, serial: _serial);
      expect(key, 'serial:$_serial', reason: 'the key is the device serial');
      final record = reloaded.lookup(key, 'SCR_000');
      expect(record, isNotNull, reason: 'the restore recorded SCR_000');
      expect(record!.text, entry.text);
      expect(
        record.bodyHash,
        scriptBodyHash(image),
        reason: 'the hash describes the bytes the device now holds',
      );
      // ignore: avoid_print
      print('restored record: ${jsonEncode(record.toJson())}');

      // The record is the archive's document, and compiling it again is the body on the device.
      final reopened = reopenStoredSource(
        image: image,
        fileName: 'SCR_000',
        record: record,
      );
      expect(reopened, isNotNull);
      expect(reopened!.text, entry.text);
      final second = await writeScriptText(
        reopened.text,
        fields: const {},
        properties: reopened.propertiesWord,
        write: (bytes) async => true,
      );
      expect(second.image, equals(image));
    });

    test('records no source for a program the language cannot state', () async {
      final core = _FakeCore();
      installRequestChannel(core);
      final plan = planFromSnapshot(
        devices: [
          scriptArchive(
            id: idFromString('39.1')!,
            scripts: [xmasStructured()],
          ),
        ],
        live: [_liveTarget(0x2711, serial: _serial)],
      );
      final store = ScriptSourceStore(file: storeFile);
      final report = await applyRestorePlan(plan, sourceStore: store);
      expect(report.failed, 0, reason: report.failures.toString());
      expect(core.files.containsKey('SCR_000'), isTrue, reason: 'the body is written');
      expect(
        store.lookup(
          scriptSourceDeviceKey(deviceId: 0x2711, serial: _serial),
          'SCR_000',
        ),
        isNull,
        reason: 'no text, no record: the body stays readable read-only',
      );
    });

    test('a restored body whose bytes no longer match its record is refused by kind', () async {
      final entry = _textScript(0, 'number a\na = 1\nend\n');
      final core = _FakeCore();
      installRequestChannel(core);
      final plan = planFromSnapshot(
        devices: [
          scriptArchive(id: idFromString('39.1')!, scripts: [entry]),
        ],
        live: [_liveTarget(0x2711)],
      );
      final store = ScriptSourceStore(file: storeFile);
      await applyRestorePlan(plan, sourceStore: store);
      final image = core.files['SCR_000']!;
      final record = store.lookup(
        scriptSourceDeviceKey(deviceId: 0x2711),
        'SCR_000',
      );
      expect(record, isNotNull);

      // The body is edited outside the app: one byte in the hashed range. The record still
      // exists, so the reopen is the STALE refusal - never a source that a save would recompile
      // over the bytes somebody else wrote.
      final changed = [...image];
      changed[8] = changed[8] ^ 0xFF;
      expect(
        () => reopenStoredSource(
          image: changed,
          fileName: 'SCR_000',
          record: record,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith(ScriptSourceFaults.stale),
              contains('SCR_000'),
              contains('no longer describes the stored file'),
            ),
          ),
        ),
      );
    });
  });

  group('opening an archive', () {
    // Two documents, as a setup archive carries them, and the bodies a device holds once they are
    // uploaded: the archive's own text is this install's source for both.
    final first = _textScript(0, 'end\n', name: 'Blink');
    final second = _textScript(1, 'number a\na = 1\nend\n', name: 'Fade');

    RestorePlan planAgainst(Map<String, List<int>> held) {
      expect(held.keys, unorderedEquals(['SCR_000', 'SCR_001']));
      return planFromSnapshot(
        devices: [
          scriptArchive(id: idFromString('39.1')!, scripts: [first, second]),
        ],
        live: [_liveTarget(0x2711, serial: _serial)],
        inventories: {
          0x2711: LiveInventory(
            fileNames: held.keys.toSet(),
            fileSizes: {
              for (final entry in held.entries) entry.key: entry.value.length,
            },
            files: held,
          ),
        },
      );
    }

    test('records each script\'s text, and both scripts then open for editing and save '
        'unchanged without the image hash moving', () async {
      final held = {'SCR_000': _bodyOf(first), 'SCR_001': _bodyOf(second)};
      final store = ScriptSourceStore(file: storeFile);
      final adoptions = await adoptArchiveSources(
        planAgainst(held),
        store: store,
      );

      expect(adoptions.map((a) => a.fileName), ['SCR_000', 'SCR_001']);
      expect(
        [for (final a in adoptions) a.adopted],
        [true, true],
        reason: 'both bodies on the device are the archive text\'s own',
      );
      final json = jsonDecode(storeFile.readAsStringSync()) as Map<String, dynamic>;
      // ignore: avoid_print
      print('adopted records: ${const JsonEncoder.withIndent('  ').convert(json)}');
      final sources = (json['sources'] as Map).cast<String, dynamic>();
      final key = scriptSourceDeviceKey(deviceId: 0x2711, serial: _serial);
      expect(sources.keys, unorderedEquals(['$key|SCR_000', '$key|SCR_001']));
      expect((sources['$key|SCR_000'] as Map)['text'], 'end\n');
      expect((sources['$key|SCR_000'] as Map)['function'], 'Blink');
      expect((sources['$key|SCR_001'] as Map)['text'], 'number a\na = 1\nend\n');
      expect(
        (sources['$key|SCR_001'] as Map)['bodyHash'],
        scriptBodyHash(held['SCR_001']!),
      );

      // Both scripts open for editing, and a save that changes nothing writes the same bytes.
      for (final name in ['SCR_000', 'SCR_001']) {
        final record = store.lookup(key, name)!;
        final source = reopenStoredSource(
          image: held[name]!,
          fileName: name,
          record: record,
        )!;
        final write = await writeScriptText(
          source.text,
          fields: const {},
          properties: source.propertiesWord,
          write: (bytes) async => true,
        );
        expect(write.image, equals(held[name]), reason: '$name is unchanged');
        expect(
          scriptBodyHash(write.image!),
          record.bodyHash,
          reason: '$name: the image hash did not move',
        );
      }
    });

    test('names a script whose body on the device differs, and does not record it', () async {
      final ours = _bodyOf(first);
      // The body really on the device: xmas's own stored script, which the harness uploaded and
      // whose source the archive's text is not. Its body hash is the one the read-only body card
      // prints (`0x4fb6f274`).
      final other = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
      expect(scriptBodyHash(other), 0x4fb6f274);
      expect(other, isNot(equals(_bodyOf(second))));
      final store = ScriptSourceStore(file: storeFile);
      final adoptions = await adoptArchiveSources(
        planAgainst({'SCR_000': ours, 'SCR_001': other}),
        store: store,
      );

      expect(adoptions.map((a) => a.adopted), [true, false]);
      final refused = adoptions.last;
      expect(refused.fileName, 'SCR_001');
      expect(
        refused.refusal,
        allOf(
          contains('different body'),
          // Both hashes, so the line says what the device holds and what the text would write.
          contains('0x4fb6f274'),
          contains('the archive\'s text compiles to'),
        ),
      );
      // ignore: avoid_print
      print('not adopted: SCR_001: ${refused.refusal}');

      final key = scriptSourceDeviceKey(deviceId: 0x2711, serial: _serial);
      expect(store.lookup(key, 'SCR_000'), isNotNull);
      expect(
        store.lookup(key, 'SCR_001'),
        isNull,
        reason: 'a body this text did not produce is never given that source',
      );
    });
  });
}
