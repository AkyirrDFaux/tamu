/// Script BlockInfo picker (register targets): a tiered block -> field -> key dialogue
/// reusing the Subscriptions dialog's pickers (Docs/Services/Script.md: register read/write
/// take a blockinfo operand).
library;

import 'package:material_ui/material_ui.dart';

import '../core/name_fold.dart';
import '../core/script_draft.dart';
import '../core/types.dart';
import 'subscriptions_dialog.dart'
    show
        BlockPicker,
        BlockSelection,
        FieldPicker,
        FieldSelection,
        KeyPicker,
        fetchBlockSelections,
        fetchFieldSelections;
import 'dialogs.dart';

/// A Register field picked for a script binding: its `BlockInfo` word and the metadata the
/// Register reports for it (`ValueInfo`: type, length in bytes, flags including read-only).
///
/// A binding record carries the field's metadata (`Docs/Services/Script.md` "Binding Record"), so
/// the picker keeps it: the compile compares it with the declaration and writes it into the record.
class PickedField {
  const PickedField({
    required this.target,
    required this.name,
    required this.meta,
    required this.block,
    required this.field,
    required this.key,
  });

  /// The field's `BlockInfo` word: type 10 bits, instance 6, field 8, key 8.
  final int target;

  /// The field's name as the Register's schema shows it.
  final String name;

  /// The field's live metadata.
  final ValueInfo meta;

  /// The block the field belongs to.
  final BlockSelection block;

  /// The field's index in that block.
  final int field;

  /// The key picked for a keyed field (0 otherwise).
  final int key;

  /// The label a binding list shows: the block and the field, plus the key when the field is
  /// keyed, because one keyed field is many bindable values.
  String get label => key == 0
      ? '${block.name} · $name'
      : '${block.name} · $name [$key]';

  /// The address a script writes for this field, in the language's one form: names when the setup
  /// states them, numbers where it does not, and the key as a third dotted component.
  ///
  /// A walk's `Field 7` is a label, not a name ("never a name that is a number in disguise"): such
  /// a field is offered as `@Block.7`, and a block with no name as `@type.instance.field`. The label
  /// above stays the stored spelling, so the list still reads as the Register shows it.
  String get scriptName {
    final blockNamed = block.name.isNotEmpty;
    final fieldNamed =
        scriptAddressNameWritable(name) && !scriptNameIsSynthetic(name);
    final blockPart = blockNamed
        ? writeScriptName(block.name)
        : '${block.type}.${block.inst}';
    final fieldPart = fieldNamed ? writeScriptName(name) : '$field';
    final keyPart = key == 0 ? '' : '.$key';
    return '@$blockPart.$fieldPart$keyPart';
  }

  /// This field as a binding the draft carries (`ScriptDraftValue.binding`): its `BlockInfo`, its
  /// label and the metadata the record must state.
  ScriptFieldBinding toFieldBinding() => ScriptFieldBinding(
    target: target,
    name: label,
    type: meta.type,
    size: meta.size,
    readOnly: meta.readOnly,
  );
}

/// Shows the tiered BlockInfo picker and returns the 4-byte value, or null when cancelled.
Future<List<int>?> pickBlockInfo(
  BuildContext context,
  int deviceId, {
  List<int> current = const [],
}) async {
  final picked = await pickBindingField(
    context,
    deviceId,
    current: current.isEmpty ? 0 : uint32FromBytes(current),
  );
  return picked == null ? null : uint32ToBytes(picked.target);
}

/// Shows the tiered picker and returns the field with its metadata, or null when cancelled.
Future<PickedField?> pickBindingField(
  BuildContext context,
  int deviceId, {
  int current = 0,
}) {
  return showDialog<PickedField>(
    context: context,
    builder: (_) => _BlockInfoDialog(deviceId: deviceId, current: current),
  );
}

class _BlockInfoDialog extends StatefulWidget {
  final int deviceId;
  final int current;

  const _BlockInfoDialog({required this.deviceId, required this.current});

  @override
  State<_BlockInfoDialog> createState() => _BlockInfoDialogState();
}

class _BlockInfoDialogState extends State<_BlockInfoDialog> {
  bool _loading = true;
  String? _error;
  List<BlockSelection> _blocks = [];
  List<FieldSelection> _fields = [];
  BlockSelection? _block;
  FieldSelection? _field;
  int _key = 0;

  /// Why this block's names cannot be offered: two stored names fold to one written name
  /// (`core/name_fold.dart`), so a script could not say which one it meant.
  String? _nameRefusal;

  @override
  void initState() {
    super.initState();
    _load();
  }

  int get _bi => widget.current;

  Future<void> _load() async {
    try {
      final list = await fetchBlockSelections(widget.deviceId);
      final curType = blockInfoType(_bi);
      final curInst = blockInfoInstance(_bi);
      final curField = blockInfoField(_bi);
      final curKey = blockInfoKey(_bi);
      BlockSelection? sel;
      for (final b in list) {
        if (b.type == curType && b.inst == curInst) {
          sel = b;
          break;
        }
      }
      if (!mounted) return;
      setState(() {
        _blocks = list;
        _block = sel;
        _key = curKey;
        _loading = false;
      });
      if (sel != null) await _loadFields(sel, curField);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _loadFields(BlockSelection block, [int? select]) async {
    final fields = await fetchFieldSelections(widget.deviceId, block);
    if (!mounted) return;
    // The names this block's fields are offered under, keyed by the one normaliser: two stored
    // names that fold to one written name cannot both be offered, so the block is refused by name
    // here rather than resolved to a guess at compile time.
    final Map<String, FieldSelection> offered;
    try {
      offered = scriptNameTable<FieldSelection>([
        for (final field in fields)
          ScriptNameEntry(block: block.name, field: field.name, value: field),
      ]);
    } on ScriptNameClash catch (clash) {
      setState(() {
        _fields = [];
        _field = null;
        _nameRefusal = clash.text;
      });
      return;
    } on ScriptNameStartsWithDigit catch (refused) {
      setState(() {
        _fields = [];
        _field = null;
        _nameRefusal = refused.text;
      });
      return;
    }
    setState(() {
      _fields = offered.values.toList(growable: false);
      _nameRefusal = null;
      _field =
          _fields.where((e) => e.field == select).firstOrNull ??
          _fields.firstOrNull;
    });
  }

  PickedField get _picked => PickedField(
    target: makeBlockInfo(_block!.type, _block!.inst, _field!.field, _key),
    name: _field!.name,
    meta: _field!.meta,
    block: _block!,
    field: _field!.field,
    key: _key,
  );

  @override
  Widget build(BuildContext context) {
    final body = _loading
        ? const SizedBox(
            height: 120,
            child: Center(child: CircularProgressIndicator()),
          )
        : _error != null
        ? Text('Could not load blocks: $_error')
        : _nameRefusal != null
        ? Text('This block cannot offer its field names: $_nameRefusal')
        : Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              BlockPicker(
                label: 'Block',
                hint: 'Pick a block',
                blocks: _blocks,
                value: _block,
                onChanged: (b) {
                  if (b == null) return;
                  setState(() {
                    _block = b;
                    _fields = [];
                    _field = null;
                    _nameRefusal = null;
                  });
                  _loadFields(b);
                },
              ),
              const SizedBox(height: 8),
              FieldPicker(
                label: 'Field',
                fields: _fields,
                value: _field,
                onChanged: (f) => setState(() => _field = f),
              ),
              const SizedBox(height: 8),
              KeyPicker(
                label: 'Key',
                value: _key,
                keys: _field?.keys ?? const [],
                onChanged: (k) => setState(() => _key = k),
              ),
              if (_field != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '${dataTypeWord(_field!.meta.dataType)}, ${_field!.meta.size}B'
                    '${_field!.meta.readOnly ? ' · read-only' : ''}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          );
    return PickerShell(
      title: 'BlockInfo',
      body: body,
      actions: [
        FilledButton(
          onPressed: _block == null || _field == null
              ? null
              : () => Navigator.pop(context, _picked),
          child: const Text('OK'),
        ),
      ],
    );
  }
}
