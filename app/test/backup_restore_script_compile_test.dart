/// The BACKUP/RESTORE lane writes compiled v3 bodies (`Docs/Services/Script.md`), not the previous
/// generation's 24-byte-header image (Issues.md E102 gap 1).
///
/// A setup archive stores a script semantically (`Docs/App/Backup.md`: "a `SCR_XXX` script is
/// stored only as the semantic script and the file is rebuilt on restore"). The restore rebuilds it
/// by COMPILING that form (`compileArchivedScript`: `ScriptDraft` -> `compileScript` ->
/// `ScriptEmitter`), the same write-side path the editor uses, so a restored file is a body a
/// current loader accepts and is byte-identical to what the editor would write for that script.
///
/// An archive cannot express everything a compile needs - it carries no binding record for a
/// declared input or output - so such an entry is REFUSED by name, with the compile's item, before
/// the storage write is asked for anything. That is the acceptance on the refusal side: writer
/// called zero times, never an old-format fallback.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

import 'support/restore_core.dart';
import 'support/restore_script_fixtures.dart';

/// A writer that records what it was handed, so a refusal can be shown to reach it zero times.
class _RecordingWriter {
  final calls = <Uint8List>[];

  Future<bool> call(Uint8List image) async {
    calls.add(image);
    return true;
  }
}

/// The restore's device, with the file table and whole-file reads modelled: the write stages,
/// fragments and renames, and the run reads the old bytes back before it overwrites them.
class _FakeCore extends RestoreCore {
  _FakeCore({super.table})
    : super(
        modelsFileTable: true,
        answersFileReads: true,
        throwOnUnknown: true,
      );
}

/// A plan for [archive] against [live], classified against the inventories the run was given.
RestorePlan _plan(
  BackupDevice archive,
  LiveDevice live, {
  LiveInventory inventory = const LiveInventory(),
}) => planFromSnapshot(
  devices: [archive],
  live: [live],
  inventories: {live.id: inventory},
);

RestorePlan _planForScript(BackupScript script) => _plan(
  scriptArchive(id: idFromString('39.1')!, scripts: [script]),
  scriptTarget(id: 0x2711),
);

void main() {
  late RequestChannel? previous;

  setUp(() => previous = requestChannel);
  tearDown(() => installRequestChannel(previous));

  test(
    'an archived script restores to the compiled v3 body, byte-identical to the write path',
    () async {
      final legacy = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();
      final v3 = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
      expect(v3, hasLength(248), reason: 'the frozen access-form image');

      // The archive's semantic form, built from xmas's own stored (previous-generation) file -
      // exactly what a capture of that core stores.
      final archived = BackupScript.fromImage(0, legacy);
      expect(archived.inputs, isEmpty, reason: 'this script declares no I/O to bind');
      expect(archived.lines, isNotEmpty);

      // The device as it is before the run: it holds the previous generation's body.
      final core = _FakeCore(table: {'SCR_000': legacy.length});
      core.files['SCR_000'] = legacy;
      installRequestChannel(core);

      final plan = _planForScript(archived);
      final item = plan.items.single;
      expect(item.ready, isTrue, reason: item.issue);
      expect(
        item.compiledScript!.image,
        hasLength(236),
        reason: 'the plan compiles the archive form to the optimised v3 image',
      );
      expect(item.selected, isTrue);

      final result = await applyRestorePlan(plan);
      expect(result.failed, 0, reason: result.failures.toString());

      final written = core.files['SCR_000']!;
      // The loader's own header check: a v3 body with the encoding bit set, not the previous
      // generation's 24-byte header.
      final header = ScriptDisassembler.readHeader(written);
      expect(header.properties & ScriptImageProperties.encoding, isNot(0));
      expect(header.instructionCount, 42);
      expect(header.cellCount, 3);

      // Byte-identical to compiling the same draft through the write path directly: the restore
      // did not invent its own body, and it ships the optimised one.
      expect(written, isNot(equals(v3)));
      final writer = _RecordingWriter();
      final direct = await writeScriptDraft(
        archived.toDraft(),
        write: writer.call,
      );
      expect(writer.calls, hasLength(1));
      expect(written, equals(direct.image));

      // The old encoder's bytes are explicitly NOT what went out.
      expect(written, isNot(equals(archived.toDraft().toImage())));
    },
  );

  test(
    'an archive entry the compile cannot express is refused by name, and writes nothing',
    () async {
      // A declared input of a PRE-TEXT entry whose row the target has no field for: the row is a
      // hint at the field it was written to (`Script 1.Input[0]`), and with no such field on the
      // target the entry is refused as a MISSING ROW naming the block, field, key and the
      // archive's own row name (card t_537d3062, item 4) - never bound to a guessed field.
      final script = BackupScript(
        slot: 1,
        functionName: 'Fan curve',
        properties: const [],
        inputs: const [
          BackupScriptValue(name: 'lux', type: 'Number', size: 4),
        ],
        outputs: const [],
        variables: const [],
        constants: const [],
        lines: const [],
      );
      final core = _FakeCore();
      installRequestChannel(core);

      final plan = _planForScript(script);
      final item = plan.items.single;
      expect(item.ready, isFalse);
      expect(item.compiledScript, isNull);
      expect(item.issue, contains('SCRIPT_ARCHIVE_MISSING_ROW'));
      expect(item.issue, contains('Script 1.Input[0]'));
      expect(item.issue, contains('"lux"'));
      expect(item.selected, isFalse, reason: 'an unplaceable row cannot be ticked');

      final result = await applyRestorePlan(plan);

      // Zero writer calls: no create, no fragment - the device was never asked to store anything.
      expect(
        core.sent.where(
          (c) =>
              c.service == ServiceType.storage &&
              (c.cid == 1 || c.cid == 6),
        ),
        isEmpty,
      );
      expect(core.files, isEmpty);
      expect(result.written, 0);
      expect(result.failed, 1);
      // Refused BY NAME: the row, the field it was written to and the archive's own row name.
      expect(
        result.reasons.single.code,
        allOf(
          contains('SCRIPT_ARCHIVE_MISSING_ROW'),
          contains('Script 1.Input[0]'),
          contains('"lux"'),
        ),
      );
      expect(
        result.reasons.single.subject,
        contains('SCR_001'),
        reason: 'the failure names the file the restore refused to write',
      );
    },
  );
}
