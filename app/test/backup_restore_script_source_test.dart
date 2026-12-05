/// The BACKUP/RESTORE lane records the source it compiled, so a restored script reopens for
/// editing instead of being refused by name as a compiled body (Issues.md E102 gap 4).
///
/// A restore writes a v3 BODY, which carries no source lines, function name or input
/// specification (`Docs/Services/Script.md` Model). The archive does carry that source
/// (`BackupScript`, `backup_script.dart`), so the run hands it to the app's one source store
/// (`ScriptSourceStore`) after the storage write accepted the image - the same store the editor and
/// the Scripts page record through. No device-side file format and no sidecar is added.
///
/// The cases this file pins, one test each:
///   * a restored script's record survives a fresh store instance, `reopenStoredScript` gives the
///     archive's own lines and declarations, and writing that draft again is byte-identical to
///     the restored image;
///   * a restored body whose bytes no longer match its record is refused by name (the existing
///     stale rule), never shown as a draft.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/restore_core.dart';
import 'support/restore_script_fixtures.dart';

/// A writer that records what it was handed, so "one write" is a fact.
class _RecordingWriter {
  final calls = <List<int>>[];

  Future<bool> call(List<int> image) async {
    calls.add(image);
    return true;
  }
}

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

void _expectSameLines(
  List<ScriptLine> actual,
  List<ScriptLine> expected,
  String what,
) {
  String symbol(ScriptSymbol s) => '${s.type}/${s.subtype}/${s.value}';
  expect(actual, hasLength(expected.length), reason: '$what line count');
  for (var i = 0; i < expected.length; i++) {
    final a = actual[i];
    final e = expected[i];
    expect(
      [for (final d in a.destinations) symbol(d)],
      [for (final d in e.destinations) symbol(d)],
      reason: '$what[$i] destinations',
    );
    expect(
      symbol(a.instruction),
      symbol(e.instruction),
      reason: '$what[$i] instruction',
    );
    expect(
      [for (final o in a.operands) symbol(o)],
      [for (final o in e.operands) symbol(o)],
      reason: '$what[$i] operands',
    );
    expect(a.functionTarget, e.functionTarget, reason: '$what[$i] call target');
  }
}

/// The declarations a reopen has to give back: name, type, size, value, UI spec and binding.
void _expectSameValues(
  List<ScriptDraftValue> actual,
  List<ScriptDraftValue> expected,
  String what,
) {
  expect(actual, hasLength(expected.length), reason: '$what count');
  for (var i = 0; i < expected.length; i++) {
    final a = actual[i];
    final e = expected[i];
    expect(a.name, e.name, reason: '$what[$i] name');
    expect(a.type, e.type, reason: '$what[$i] type');
    expect(a.size, e.size, reason: '$what[$i] size');
    expect(a.value, equals(e.value), reason: '$what[$i] value');
    expect(a.binding == null, e.binding == null, reason: '$what[$i] binding');
  }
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

  /// The archive of xmas's own stored script: its semantic form is what a capture keeps, and it
  /// declares no I/O to bind, so the compile accepts it.
  BackupScript archivedScript() => BackupScript.fromImage(
    0,
    File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync(),
  );

  /// Restores [script] onto a fake core, recording the source through [store].
  Future<({List<int> image, RestoreReport report, _FakeCore core})> restore(
    BackupScript script,
    ScriptSourceStore store, {
    String? serial,
  }) async {
    final core = _FakeCore();
    installRequestChannel(core);
    final live = _liveTarget(0x2711, serial: serial);
    final plan = planFromSnapshot(
      devices: [
        scriptArchive(id: idFromString('39.1')!, scripts: [script]),
      ],
      live: [live],
    );
    final report = await applyRestorePlan(plan, sourceStore: store);
    return (image: core.files['SCR_000']!, report: report, core: core);
  }

  test('a restored script records its source, and reopens as the archive draft with a '
      'byte-identical second write', () async {
    const serial = 'A1B2C3D4E5F60718293A4B5C6D7E8F90';
    final archived = archivedScript();
    final store = ScriptSourceStore(file: storeFile);

    final run = await restore(archived, store, serial: serial);
    expect(run.report.failed, 0, reason: run.report.failures.toString());
    final image = run.image;

    // Read the record back through a FRESH instance: a record that only lives in the RAM of
    // the run is not a record the editor can reopen a script from after a restart.
    final reloaded = ScriptSourceStore(file: storeFile);
    await reloaded.load();
    final key = scriptSourceDeviceKey(deviceId: 0x2711, serial: serial);
    expect(key, 'serial:$serial', reason: 'the key is the device serial');
    final record = reloaded.lookup(key, 'SCR_000');
    expect(record, isNotNull, reason: 'the restore recorded SCR_000');
    expect(
      record!.bodyHash,
      scriptBodyHash(image),
      reason: 'the hash describes the bytes the device now holds',
    );

    // The record is the archived draft, not a lossy copy of the compiled body.
    final reopened = reopenStoredScript(
      image: image,
      fileName: 'SCR_000',
      record: record,
    );
    final expected = archived.toDraft();
    expect(reopened.functionName, expected.functionName);
    expect(reopened.properties, expected.properties);
    _expectSameValues(reopened.inputs, expected.inputs, 'inputs');
    _expectSameValues(reopened.outputs, expected.outputs, 'outputs');
    _expectSameValues(reopened.variables, expected.variables, 'variables');
    _expectSameValues(reopened.constants, expected.constants, 'constants');
    expect(reopened.functions, hasLength(expected.functions.length));
    for (var i = 0; i < expected.functions.length; i++) {
      expect(reopened.functions[i].name, expected.functions[i].name);
      expect(reopened.functions[i].kind, expected.functions[i].kind);
      _expectSameLines(
        reopened.functions[i].body,
        expected.functions[i].body,
        'function ${expected.functions[i].name}',
      );
    }
    _expectSameLines(reopened.lines, expected.lines, 'program');

    // A save from the reopened draft does not change the file: the same source compiles to
    // the same body.
    final writer = _RecordingWriter();
    final second = await writeScriptDraft(reopened, write: writer.call);
    expect(writer.calls, hasLength(1));
    expect(
      second.image,
      equals(image),
      reason: 'a second write is byte-identical to the restored image',
    );
  });

  test(
    'a restored body whose bytes no longer match its record is refused by name',
    () async {
      final archived = archivedScript();
      final store = ScriptSourceStore(file: storeFile);
      final run = await restore(archived, store);
      expect(run.report.failed, 0, reason: run.report.failures.toString());

      final key = scriptSourceDeviceKey(deviceId: 0x2711);
      final record = store.lookup(key, 'SCR_000');
      expect(record, isNotNull, reason: 'the restore recorded SCR_000');

      // The body is edited outside the app: one byte in the hashed range. The record still
      // exists, so the reopen is the STALE refusal - never a draft that a save would recompile
      // over the bytes somebody else wrote.
      final changed = [...run.image];
      changed[8] = changed[8] ^ 0xFF;
      expect(
        () => reopenStoredScript(
          image: changed,
          fileName: 'SCR_000',
          record: record,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('SCR_000'),
              contains('no longer describes the stored file'),
            ),
          ),
        ),
      );
    },
  );
}
