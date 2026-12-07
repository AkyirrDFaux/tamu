/// The akyirr setup's own metadata, as a compile sees it.
///
/// `test/fixtures/di/akyirr_tamu_v2.0A.json` is the captured setup of the akyirr rig's core
/// (SOURCE.md beside it says where it came from), and `test/fixtures/akyirr/akyirr_scripts.json`
/// is the eight documents `akyirr/akyirr_setup.rewrite.zip` carries. The field map below is built
/// the way `scriptFieldsForLive` builds one from a device: one entry per written `Block.Field`, one
/// per keyed row, and the numeric `@type.field` spellings beside them.
///
/// Two kinds of row a capture cannot carry are supplied from the firmware's own field table, which
/// is what `tamu-setup/tools/compile_scripts.dart` does and what makes these eight documents
/// compile at all: a volatile static row (no persistence file behind it) and a field the tape
/// predates.
library;

import 'dart:convert';
import 'dart:io';

import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/backup_script.dart' show scriptPropertiesWordOf;
import 'package:tamuapp/core/backup_value.dart';
import 'package:tamuapp/core/name_fold.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/types.dart';

const String akyirrArchivePath = 'test/fixtures/akyirr/akyirr_setup_rewrite.json';
const String akyirrScriptsPath = 'test/fixtures/akyirr/akyirr_scripts.json';

/// One row a compile can resolve.
typedef AkyirrSite = ({
  int blockType,
  int instance,
  String blockName,
  int field,
  int key,
  String fieldName,
  ValueInfo meta,
});

class AkyirrScript {
  const AkyirrScript({
    required this.slot,
    required this.function,
    required this.properties,
    required this.text,
  });

  final int slot;
  final String function;
  final List<String> properties;
  final String text;

  /// The header's Properties word, the slot in bits 8-15 included.
  int get propertiesWord => scriptPropertiesWordOf(properties, slot: slot);
}

/// The eight documents the rewrite archive carries, in slot order.
List<AkyirrScript> akyirrScripts() {
  final json =
      jsonDecode(File(akyirrScriptsPath).readAsStringSync()) as List<dynamic>;
  return [
    for (final entry in json)
      AkyirrScript(
        slot: (entry as Map<String, dynamic>)['slot'] as int,
        function: entry['function'] as String,
        properties: (entry['properties'] as List).cast<String>(),
        text: entry['text'] as String,
      ),
  ];
}

/// Rows the firmware declares and a capture never carries.
const List<({int typeIndex, int field, int key, String name, DataType type, int size})>
_uncapturedRows = [
  // firmware/src/Blocks/Vysi1Layout.h:105 - LED Display field 0, Brightness.
  (typeIndex: 6, field: 0, key: 0, name: 'Brightness', type: DataType.number, size: 4),
  // firmware/src/Blocks/PWM.h:21 - the duty the tape predates.
  (typeIndex: 4, field: 1, key: 0, name: 'Duty', type: DataType.uint32, size: 4),
  // firmware/src/Blocks/Button.h:37 - a button's raw state.
  (typeIndex: 3, field: 0, key: 0, name: 'Button Raw State', type: DataType.bool_, size: 1),
  // firmware/src/Blocks/AccGyr.h:89-90 - the two vector rows.
  (typeIndex: 5, field: 5, key: 0, name: 'Acceleration', type: DataType.vector, size: 12),
  (typeIndex: 5, field: 6, key: 0, name: 'Angular Velocity', type: DataType.vector, size: 12),
];

/// A name a text can write: a stored name, never a label the app made up (`Field 5`).
String _compileName(String stored) =>
    scriptAddressNameWritable(stored) && !scriptNameIsSynthetic(stored)
    ? stored
    : '';

/// Every field a compile resolves `@Block.Field` against, from the archive's rows.
List<AkyirrSite> akyirrSites() {
  final json =
      jsonDecode(File(akyirrArchivePath).readAsStringSync())
          as Map<String, dynamic>;
  final archive = BackupDevice.fromJson(json);
  final sites = <AkyirrSite>[
    for (final block in archive.blocks)
      for (final entry in block.entries)
        (
          blockType: block.isDynamic
              ? dynamicTypeForIndex(block.instance)
              : block.typeIndex,
          instance: block.instance,
          blockName: block.name,
          field: entry.fieldIndex,
          key: entry.keyIndex,
          fieldName: _compileName(entry.field),
          meta: ValueInfo(
            // A container's shape is in its type CODE: a 2x3 matrix is 0x0212, not the family
            // base the archive's word names (`archiveEntryTypeCode`).
            type:
                archiveEntryTypeCode(entry.type, entry.size, entry.value) ??
                (dataTypeFromWord(entry.type) ?? DataType.none).value,
            size: entry.size,
            flags:
                (entry.persistent ? ValueFlags.persistent : 0) |
                (entry.readOnly ? ValueFlags.readOnly : 0),
          ),
        ),
    for (final row in _uncapturedRows)
      for (final block in archive.blocks)
        if (block.typeIndex == row.typeIndex)
          (
            blockType: block.typeIndex,
            instance: block.instance,
            blockName: block.name,
            field: row.field,
            key: row.key,
            fieldName: row.name,
            meta: ValueInfo(
              type: row.type == DataType.vector
                  ? vectorTypeCode(row.size ~/ 4)
                  : row.type.value,
              size: row.size,
            ),
          ),
    for (final script in archive.scripts) ...[
      for (var i = 0; i < script.inputs.length; i++)
        (
          blockType: scriptTypeForIndex(script.slot),
          instance: script.slot,
          blockName: 'Script ${script.slot}',
          field: 1,
          key: i,
          fieldName: 'Input',
          meta: ValueInfo(
            type: (dataTypeFromWord(script.inputs[i].type) ?? DataType.none).value,
            size: script.inputs[i].size,
          ),
        ),
      for (var i = 0; i < script.outputs.length; i++)
        (
          blockType: scriptTypeForIndex(script.slot),
          instance: script.slot,
          blockName: 'Script ${script.slot}',
          field: 2,
          key: i,
          fieldName: 'Output',
          meta: ValueInfo(
            type: (dataTypeFromWord(script.outputs[i].type) ?? DataType.none)
                .value,
            size: script.outputs[i].size,
            flags: ValueFlags.readOnly,
          ),
        ),
    ],
  ];
  return sites;
}

/// The compile's `fields` map: one entry per written name, one per keyed row, and the numeric
/// spellings - the rule `scriptFieldsFromSites` applies to a live device.
Map<String, ScriptFieldBinding> akyirrFields() {
  final sites = akyirrSites();
  final keysByName = <String, Set<int>>{};
  final keyedNames = <String>{};
  for (final site in sites) {
    final name = '${site.blockName}.${site.fieldName}';
    (keysByName[name] ??= <int>{}).add(site.key);
    if (isDynamicType(site.blockType) || isScriptType(site.blockType)) {
      keyedNames.add(name);
    }
  }
  for (final entry in keysByName.entries) {
    if (entry.value.length > 1) keyedNames.add(entry.key);
  }
  final out = <String, ScriptFieldBinding>{};
  final byName = <String>{};
  final byNumeric = <String>{};
  for (final site in sites) {
    final fieldName = site.fieldName;
    final named = fieldName.isNotEmpty;
    final name = '${site.blockName}.$fieldName';
    final numeric = '@${site.blockType}.${site.field}';
    final binding = ScriptFieldBinding(
      target: makeBlockInfo(site.blockType, site.instance, site.field, site.key),
      name: fieldName,
      type: site.meta.type,
      size: site.meta.size,
      readOnly: site.meta.readOnly,
    );
    if (named && keyedNames.contains(name)) {
      out.putIfAbsent('$name[${site.key}]', () => binding);
    }
    if (keyedNames.contains(name)) {
      out.putIfAbsent('$numeric[${site.key}]', () => binding);
    }
    if (named && byName.add(name)) {
      out[name] = binding;
    } else if (!named) {
      out.putIfAbsent(name, () => binding);
    }
    if (byNumeric.add(numeric)) out[numeric] = binding;
  }
  return out;
}

/// A field's own `ValueInfo` data type by its address: what the decompiler's `fieldTypes` states,
/// so a cell assigned from a field takes the field's own type instead of `unknown`.
Map<int, int> akyirrFieldTypes() => {
  for (final site in akyirrSites())
    makeBlockInfo(site.blockType, site.instance, site.field, site.key):
        site.meta.type,
};

/// The dictionary each field of type `Geometry`/`Texture` states at its key 0 - the one fact the
/// image does not carry, for the decompiler's `dictTypes`.
Map<int, int> akyirrDictTypes() => {
  for (final site in akyirrSites())
    if (site.key == 0 &&
        (site.meta.type == DataType.geometry.value ||
            site.meta.type == DataType.texture.value))
      makeBlockInfo(site.blockType, site.instance, site.field, 0) & ~0xFF:
          site.meta.type,
};
