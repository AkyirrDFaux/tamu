/// Whole-network backup and restore (Docs/App/Backup.md).
///
/// "Unified tool for whole-network backup and restoration. Works with the device's
/// file systems (backup restoration), optional live restore. Creates a zipfile
/// containing per device JSON files if backing up the entire network."
///
/// Capture records the register's PERSISTENT state (every persistent block entry; a dynamic
/// block's non-persistent rows travel as structural rows without their values), the requester
/// subscription table, the Scripts, the LED layouts and the SNDB semantically, plus every device
/// file. The zip holds one JSON per device (no aggregate manifest).
/// Restore matches items by name so small firmware changes do not break an archive,
/// and items can be synced to a different device/block when compatible.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';

import 'backup_format.dart';
import 'backup_layout.dart';
import 'backup_script.dart';
import 'backup_value.dart';
import 'block_registry.dart';
import 'device_identity.dart';
import 'diagnostics.dart';
import 'dynamic_names.dart';
import 'hex_bytes.dart';
import 'name_fold.dart';
import 'protocol.dart';
import 'register_client.dart';
import 'render_client.dart';
import 'render_file.dart';
import 'request_channel.dart';
import 'script_client.dart';
import 'script_compiler.dart';
import 'script_disassembler.dart';
import 'script_description.dart';
import 'script_document.dart';
import 'script_draft.dart';
import 'script_emitter.dart';
import 'script_file.dart';
import 'script_source_store.dart';
import 'script_write.dart';
import 'sndb.dart';
import 'storage_client.dart';
import 'subscription_client.dart';
import 'system_schema.dart';
import 'types.dart';
import 'unsaved_settings.dart';

part 'backup_capture.dart'; // capture a device into the semantic backup model
part 'backup_failure.dart'; // why a restore item failed, and the run's report
part 'backup_restore.dart'; // live model, restore plan and apply

/// One step of a restore plan build or apply, as a page shows it.
///
/// The plan is built from the live devices (a scan, then what each one holds) and applied item by
/// item, so both have a REAL total to count against - which is why the backup page draws a
/// determinate bar rather than a spinner (Akyirr, 2026-11-05).
class RestoreProgress {
  /// Which part of the run this is: `scan`, `inventory`, `plan`, `resolve`, `classify`, `write`,
  /// `sweep`.
  final String phase;

  /// One line naming what is happening, in the user's words.
  final String label;

  /// Units done and units expected; [total] is 0 when the phase cannot know it.
  final int completed;
  final int total;

  const RestoreProgress({
    required this.phase,
    required this.label,
    this.completed = 0,
    this.total = 0,
  });

  /// True when a real total is known, i.e. the bar can be determinate.
  bool get determinate => total > 0;

  @override
  String toString() => 'RestoreProgress($phase: $label $completed/$total)';
}

/// A restore run's progress, for a page that shows it.
typedef RestoreProgressCallback = void Function(RestoreProgress progress);

/// Lets the UI breathe: one macrotask boundary, during which Flutter can build and paint a frame.
///
/// This is the whole freeze fix - a synchronous loop that takes 60 ms starves the frame, and the
/// same loop cut into slices separated by this call paints a moving bar instead.
Future<void> _yieldFrame() => Future<void>.delayed(Duration.zero);

/// Files larger than this are not captured (the 64-byte Storage fragments make
/// large reads prohibitively slow); the value can be raised by the caller.
const int defaultMaxFileBytes = 128 * 1024;

// The System block schema (names/keys) is shared with the UI in core/system_schema.dart.

// ---------------------------------------------------------------------------
// Semantic naming helpers
// ---------------------------------------------------------------------------

/// The block type's DISPLAY name: the block registry's name when known ("Accelerometer"), the
/// System block resolved explicitly, and the enum label as the fallback.
///
/// Not the semantic vocabulary: the word a backup archive stores and the decoder matches is
/// [blockTypeLabel] (the enum label, "Acc"). Use this one for anything a person reads.
String blockTypeDisplayName(int typeValue) {
  if (typeValue == systemBlockTypeValue) return 'System';
  if (isDynamicType(typeValue)) return 'Dynamic';
  if (isScriptType(typeValue)) return 'Script';
  final type = BlockType.fromValue(typeValue);
  return blockInfoFor(type)?.typeName ?? type.label;
}

/// The registry field info for a static/system block field, if any.
FieldInfo? _staticFieldInfo(int typeValue, int field) =>
    blockInfoFor(BlockType.fromValue(typeValue))?.field(field);

/// Field name in words for a Register address (system/static names, else "Field N").
String registerFieldName(int typeIndex, int field) {
  if (typeIndex == systemBlockTypeValue) return systemFieldName(field);
  return _staticFieldInfo(typeIndex, field)?.name ?? 'Field $field';
}

String registerKeyName(int typeIndex, int field, int key) {
  if (typeIndex == systemBlockTypeValue) return systemKeyName(field, key);
  return 'Key $key';
}

/// A semantic address for a 32-bit BlockInfo.
BackupBlockRef _blockRef(int blockInfo) {
  final type = blockInfoType(blockInfo);
  final inst = blockInfoInstance(blockInfo);
  final field = blockInfoField(blockInfo);
  final key = blockInfoKey(blockInfo);
  return BackupBlockRef(
    block: blockTypeDisplayName(type),
    typeIndex: type,
    instance: inst,
    field: registerFieldName(type, field),
    fieldIndex: field,
    key: registerKeyName(type, field, key),
    keyIndex: key,
  );
}

// ---------------------------------------------------------------------------
// Device walk (one read-order definition for capture and the live snapshot)
// ---------------------------------------------------------------------------

/// A register field visited by [walkDeviceBlocks]: its address, the descriptive
/// field/key names, the read metadata and the raw value bytes.
class VisitedField {
  final int field;
  final int key;
  final String fieldName;
  final String keyName;
  final ValueInfo meta;
  final FieldInfo? info;
  final List<int> value;

  VisitedField({
    required this.field,
    required this.key,
    required this.fieldName,
    required this.keyName,
    required this.meta,
    required this.value,
    this.info,
  });
}

/// A block and the fields visited in it.
class VisitedBlock {
  final int type;
  final int instance;
  final String name;
  final bool isDynamic;
  final List<VisitedField> fields;

  /// Why a dynamic block's rows carry no names, when they do not: its `.DN_<hex2>` file was
  /// written for another revision of its table, could not be read, or is not a name file. Null
  /// when the names were applied (or when the block simply has no name file, which is not a
  /// fault). A static block's names come from the firmware schema and never carry this.
  final String? nameFault;

  VisitedBlock({
    required this.type,
    required this.instance,
    required this.name,
    required this.isDynamic,
    required this.fields,
    this.nameFault,
  });
}

/// What [walkDeviceBlocks] visited, plus the block types the device did not answer for.
///
/// [unreadTypes] carries the block types whose instance metadata read was lost (see
/// [BlocksRead.unreadTypes]): a type in there is UNREAD, not absent, so a caller that decides
/// device shape must not report it as a block the device does not carry.
typedef DeviceWalk = ({List<VisitedBlock> blocks, Set<int> unreadTypes});

/// Walks every restorable block of [reg] in one defined read order, skipping script
/// blocks and dynamic tombstones. Returns null when the block list cannot be read.
///
/// This is the single place that decides which fields/keys a device has and how they
/// are named, so backup capture and the live restore snapshot cannot drift apart.
Future<DeviceWalk?> walkDeviceBlocks(RegisterClient reg) async {
  final read = await reg.readBlocks();
  if (read == null) return null;
  final blocks = read.blocks;
  final out = <VisitedBlock>[];
  for (final b in blocks) {
    final type = b.type;
    if (isScriptType(type)) continue; // scripts captured semantically
    // Dynamic tombstones (None/Deleted) carry no data; skip them.
    if (isDynamicType(type) &&
        (b.meta.type == BlockType.none.value ||
            b.meta.type == BlockType.deleted.value)) {
      continue;
    }
    if (isDynamicType(type)) {
      final dyn = DynBlock(index: b.inst, meta: b.meta, name: b.name);
      // A dynamic block's names - the block's and each row's - are the app's `.DN_<hex2>` file,
      // read against the table revision it was written for (`dynamic_names.dart`). A file for
      // another revision is NOT applied: the rows are then addressed by number, and the reason is
      // carried out on the block so a restore report can name it.
      final names = await readDynamicBlockNames(
        deviceId: reg.deviceId,
        globalIndex: b.inst,
        storage: RegisterClient.storageFor(reg.deviceId),
      );
      var fields = await reg.getDynamicFields(b.inst) ?? const <int>[];
      if (fields.isEmpty && b.meta.size > 0) {
        fields = [for (var i = 0; i < b.meta.size; i++) i];
      }
      final visited = <VisitedField>[];
      for (final field in fields) {
        final keys = await reg.getDynamicKeys(b.inst, field) ?? const <int>[0];
        for (final key in (keys.isEmpty ? const [0] : keys)) {
          final read = await reg.readDynamicField(dyn, field, key);
          if (read == null) continue;
          visited.add(
            VisitedField(
              field: field,
              key: key,
              // The name the block's `.DN_` file stores for this row, or '' when it names none.
              // No label is invented here ("never a name that is a number in disguise", owner
              // 2026-12-06): a view still prints `Field 7` for a nameless row, and the script
              // address language writes `@Block.7` instead.
              fieldName: names.names?.nameOf(field, key) ?? '',
              keyName: 'Key $key',
              meta: read.meta,
              value: read.value,
            ),
          );
        }
      }
      out.add(
        VisitedBlock(
          type: b.meta.type,
          instance: b.inst,
          name: b.name,
          isDynamic: true,
          fields: visited,
          nameFault: names.fault,
        ),
      );
    } else if (type == systemBlockTypeValue) {
      final visited = <VisitedField>[];
      for (var field = 0; field < systemFieldCount; field++) {
        final keys = systemFieldKeys[field] ?? const {0: 'Key 0'};
        for (final key in keys.keys) {
          final read = await reg.readField(field, key);
          if (read == null) continue;
          visited.add(
            VisitedField(
              field: field,
              key: key,
              fieldName: systemFieldName(field),
              keyName: systemKeyName(field, key),
              meta: read.meta,
              value: read.value,
            ),
          );
        }
      }
      out.add(
        VisitedBlock(
          type: systemBlockTypeValue,
          instance: 0,
          name: 'System',
          isDynamic: false,
          fields: visited,
        ),
      );
    } else {
      // Enumerate the block's real (field, key) pairs. The field indexes need not be contiguous:
      // the LED/Button block carries field 0 and field 3 with 1-2 reserved and absent, so a
      // `0..size-1` sweep stops at the first gap and silently drops every field past it. A
      // captured LED State entry then has no live counterpart and the restore reports it as
      // unmatched, while a fresh capture drops it altogether.
      final fieldKeys =
          await reg.enumerateFieldKeys(type, b.inst) ?? const <int>[];
      final visited = <VisitedField>[];
      for (final fk in fieldKeys) {
        final field = fk >> 8;
        final key = fk & 0xFF;
        final read = await reg.readBlockField(type, b.inst, field, key);
        if (read == null) continue;
        final info = _staticFieldInfo(type, field);
        visited.add(
          VisitedField(
            field: field,
            key: key,
            fieldName: info?.name ?? '',
            keyName: 'Key $key',
            meta: read.meta,
            info: info,
            value: read.value,
          ),
        );
      }
      out.add(
        VisitedBlock(
          type: type,
          instance: b.inst,
          name: b.name,
          isDynamic: false,
          fields: visited,
        ),
      );
    }
  }
  return (blocks: out, unreadTypes: read.unreadTypes);
}

/// The rows every loaded script slot exposes through the Register, read the same way a device
/// block's rows are.
///
/// RETIRED (card t_537d3062): a loaded script no longer exposes `Input`/`Output` rows through the
/// Register - firmware card t_0f9e4c89 removed the Scripts range from the register, and the owner
/// dropped the rows as a model (*"script output is a link to an existing register field/block"*).
/// This read is gone rather than kept: a text resolves the fields it names against the target's
/// own walk (`scriptFieldsForWalk`), and a pre-text entry's rows only HINT at where a field is
/// (`scriptArchiveRowBinding`).
///
/// Kept as a comment, not code, so the next reader knows the Register no longer answers this: a
/// `Script.<slot>` count reads 0 and its field reads fail.

/// The label a view/archive shows for a walked field whose setup states no name.
///
/// The walk itself carries `''` (a label is not a name), but an archive entry and a restore report
/// still print the row as `Field 7`, exactly as they did before names became the script address
/// language's business - so the display string is made HERE, where it cannot be written as a name.
String visitedFieldLabel(VisitedField f) =>
    f.fieldName.isEmpty ? 'Field ${f.field}' : f.fieldName;

/// Capture side of the shared walk: a walked block as the semantic backup model.
///
/// Only PERSISTENT state is archived (Docs/Services/Register.md "System + Static Memory Blocks":
/// `Persistent` = settings kept in flash, `Volatile` = everything else), because everything else
/// is runtime state the firmware resets at boot or keeps itself:
///
///  * A STATIC block has a compile-time layout, so a non-persistent field is dropped outright: its
///    value is a live reading (a measurement, a button state) and there is nothing structural the
///    archive would need to carry.
///  * A DYNAMIC block's table is persistent device state of its own (`.DT_<hex2>`, separate from
///    the value space `.DV_<hex2>` - firmware `MemoryDynamic.h`), and a restore rebuilds that table
///    from the archived rows. So a non-persistent row is kept as a STRUCTURAL row - identity,
///    type, flags and size, with no value - and only its value is dropped.
BackupBlock backupBlockFromVisited(VisitedBlock b) => BackupBlock(
  type: blockTypeDisplayName(b.type),
  typeIndex: b.type,
  instance: b.instance,
  name: b.name,
  isDynamic: b.isDynamic,
  entries: [
    for (final f in b.fields)
      if (f.meta.persistent || b.isDynamic)
        BackupEntry(
          field: visitedFieldLabel(f),
          fieldIndex: f.field,
          key: f.keyName,
          keyIndex: f.key,
          type: dataTypeWord(f.meta.dataType),
          flags: flagWords(f.meta.flags),
          unit: f.info?.unit,
          value: f.meta.persistent
              ? encodeSemantic(
                  f.meta.dataType,
                  f.value,
                  info: f.info,
                  typeCode: f.meta.type,
                )
              : null,
          structural: !f.meta.persistent,
          size: f.value.length,
        ),
  ],
);

/// Restore side of the shared walk: a walked block as the live snapshot model. It agrees
/// with [backupBlockFromVisited] on every field/key address and name by construction.
LiveBlock liveBlockFromVisited(VisitedBlock b) => LiveBlock(
  type: b.type,
  instance: b.instance,
  name: b.name,
  isDynamic: b.isDynamic,
  nameFault: b.nameFault,
  entries: [
    for (final f in b.fields)
      LiveEntry(
        field: f.field,
        key: f.key,
        // A dynamic row's name is what its `.DN_` file states and nothing else: the walk leaves
        // an unnamed row '', and a view prints `visitedFieldLabel`'s `Field 7` without that label
        // ever reaching the compile's map.
        fieldName: f.fieldName,
        keyName: f.keyName,
        meta: f.meta,
        info: f.info,
        // The value the walk read with the metadata: what a plan compares an archive entry
        // against, so it costs no second request.
        value: f.value,
      ),
  ],
);

// ---------------------------------------------------------------------------
// Capture
// ---------------------------------------------------------------------------

/// Collects all of one device's data semantically.
