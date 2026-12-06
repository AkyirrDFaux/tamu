// Edit / dialog / prompt actions for the Register page (dynamic blocks, entries,
// values, flags).
//
// Part of register_page.dart: an extension on its State so the dialogs keep private
// access to the page's client and caches.

part of 'register_page.dart';

/// Prompts for a numeric index. Returns the parsed value (null when dismissed or
/// unparseable); callers range-check the result.
Future<int?> _promptIntIndex(
  BuildContext context, {
  required String title,
  required String initial,
  String? helper,
}) {
  final controller = TextEditingController(text: initial);
  return showTamuDialog<int>(
    context,
    title: title,
    body: TextField(
      controller: controller,
      autofocus: true,
      keyboardType: TextInputType.number,
      decoration: helper == null ? null : InputDecoration(helperText: helper),
    ),
    actions: tamuDialogActions(
      onCancel: () => Navigator.pop(context),
      onConfirm: () =>
          Navigator.pop(context, int.tryParse(controller.text.trim())),
    ),
  );
}

extension on _RegisterPageState {
  /// The cached reading of one dynamic entry, or null when the page's cache does not hold it (the
  /// last read did not cover that block, or that key is not there).
  ///
  /// The cache is one map per block, keyed `(type << 8) | inst`, and each map is keyed
  /// `field * 256 + key` - every dynamic-entry editor reads the entry through this one accessor so
  /// the two halves of that key cannot be spelled differently in one of them.
  ({ValueInfo meta, List<int> value})? _dynamicEntryAt(
    int blockType,
    int inst,
    int fieldIndex,
    int key,
  ) => _fieldCache[(blockType << 8) | inst]?[fieldIndex * 256 + key];

  /// The frame every dynamic-entry editor starts in: the page is still there, the block is one of
  /// the page's own, and the page holds a reading of that (field, key) to edit. Null means the
  /// editor has nothing to run its body on and returns.
  ///
  /// What is deliberately NOT in the frame: whether a READ-ONLY row may be edited. Only the value
  /// editor refuses one - changing a row's flags, its type or its key is exactly how a read-only
  /// row is changed - so that rule stays a line of [_editDynamicEntry]'s own body instead of a flag
  /// passed in here.
  ({ReportedBlock block, ({ValueInfo meta, List<int> value}) entry})?
  _entryEditorArgs(ReportedBlock? block, int fieldIndex, int key) {
    if (block == null || !mounted) return null;
    final entry = _dynamicEntryAt(block.type, block.inst, fieldIndex, key);
    if (entry == null) return null;
    return (block: block, entry: entry);
  }

  /// The frame's tail for an editor that writes a value into one (field, key): the block and the
  /// field are addressed the same way every time, so they are built here once. Returns whether the
  /// device confirmed the write; the sentence reported for it stays the editor's own.
  ///
  /// [newType] is part of the WRITE (a re-type sends the type it is re-typed to) and not a rule
  /// about what may be written - a null keeps the entry's declared type, as a plain value write
  /// does.
  Future<bool> _writeEntryValue(
    ({ReportedBlock block, ({ValueInfo meta, List<int> value}) entry}) args, {
    required int fieldIndex,
    required int key,
    required List<int> bytes,
    DataType? newType,
  }) async {
    final dynBlock = DynBlock(
      index: args.block.inst,
      meta: args.block.meta,
      name: args.block.name,
    );
    final dynField = DynField(
      index: fieldIndex,
      meta: args.entry.meta,
      value: args.entry.value,
    );
    final confirmed = await _client.writeDynamicField(
      dynBlock,
      dynField,
      bytes,
      newType: newType,
      key: key,
    );
    return confirmed != null;
  }

  /// The frame's "a new value" prompt: the type first, then a seed of that type. Both entry
  /// creators ask in that order, and neither lets a dismissal half-write anything.
  Future<({DataType type, List<int> seed})?> _promptNewValue({
    DataType? selected,
  }) async {
    final dataType = await _pickDataType(selected: selected);
    if (dataType == null || !mounted) return null;
    final seed = await showValueEditor(context, dataType, []);
    if (seed == null) return null;
    return (type: dataType, seed: seed);
  }

  /// The frame's key prompt for one field: what the prompt offers is the field's dictionary shape
  /// (or its absence), and the three steps that read that shape only mean anything together.
  Future<int?> _promptFieldKey({
    required String title,
    required int startKey,
    required int blockType,
    required int inst,
    required int fieldIndex,
  }) {
    final shape = _dictShape(blockType, inst, fieldIndex);
    return _promptKey(
      title: title,
      startKey: startKey,
      isDict: shape.isDict,
      dictType: shape.dictType,
      selector: shape.selector,
    );
  }

  Future<void> _editBlock(int blockIndex, ReportedBlock? block) async {
    if (block == null || !mounted) return;
    if (!isDynamicType(block.type)) {
      _snack('Only dynamic blocks can be renamed');
      return;
    }
    final result = await promptBlockName(
      context,
      title: 'Edit block',
      initialName: block.name,
    );
    if (result == null || !mounted) return;
    final (name, _) = result;

    final ok = await _client.writeDynamicBlockMeta(
      DynBlock(index: block.inst, meta: block.meta, name: block.name),
      name,
      null,
    );
    _snack(ok ? 'Block updated' : 'Update failed');
    await _refreshAll();
  }

  Future<void> _createBlock() async {
    if (!mounted) return;
    final result = await promptBlockName(
      context,
      title: 'New dynamic block',
      withIndex: true,
    );
    if (result == null || !mounted) return;
    final (name, index) = result;

    final created = await _client.createDynamicBlock(name, index: index);
    // A block's name is the app's `.DN_` file, written beside the table Save All writes: until
    // then the name is held here, and the register has nothing to send it to.
    _snack(
      created != null
          ? 'Block created (Save All writes its name)'
          : 'Create failed',
    );
    await _refreshAll();
  }

  Future<void> _deleteBlock(int blockIndex, ReportedBlock? block) async {
    if (block == null || !mounted) return;

    final ok = await _client.deleteDynamic(block: block.inst);
    _snack(ok ? 'Block deleted (save to free)' : 'Delete failed');
    await _refreshAll();
  }

  Future<void> _addEntry(int blockIndex, ReportedBlock? block) async {
    if (block == null || !mounted) return;
    final fields = _dynamicFields[block.inst] ?? <int>[];
    var firstFree = 0;
    while (fields.contains(firstFree)) {
      firstFree++;
    }
    final indexController = TextEditingController(text: '$firstFree');
    var selectedType = DataType.number;
    final result = await showTamuDialog<(int, DataType)>(
      context,
      title: 'Add field',
      body: StatefulBuilder(
        builder: (context, setLocalState) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: indexController,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Field index',
                helperText: '0..255, must be unused',
              ),
            ),
            const SizedBox(height: Spacing.md),
            DropdownButtonFormField<DataType>(
              initialValue: selectedType,
              decoration: const InputDecoration(labelText: 'Type'),
              items: [
                for (final t in DataType.values)
                  if (t != DataType.none && t != DataType.undefined)
                    DropdownMenuItem(value: t, child: Text(dataTypeLabel(t))),
              ],
              onChanged: (t) =>
                  setLocalState(() => selectedType = t ?? DataType.number),
            ),
          ],
        ),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context),
        onConfirm: () {
          final idx = int.tryParse(indexController.text.trim());
          if (idx == null) return;
          Navigator.pop(context, (idx, selectedType));
        },
        confirmLabel: 'Next',
      ),
    );
    if (result == null || !mounted) return;
    final (field, dataType) = result;
    if (field < 0 || field > 255) return;
    if (fields.contains(field)) {
      _snack('Field $field already exists');
      return;
    }
    // A dictionary field's key 0 is a MARKER: it declares the field's type and carries no value of
    // its own (firmware `Blocks/Render.h`; Docs "Data Formats.md" "Dictionaries"). The firmware
    // refuses every write with no value bytes, so the app cannot create one from the host - say so
    // instead of sending a write that can only come back FAIL.
    if (dataType == DataType.geometry || dataType == DataType.texture) {
      _snack(
        'A dictionary field is a key-0 marker with no value, and the firmware '
        'refuses a write with no value bytes - the field has to be created on '
        'the device itself',
      );
      return;
    }
    final seed = await showValueEditor(context, dataType, []);
    if (seed == null || !mounted) return;
    final dynBlock = DynBlock(
      index: block.inst,
      meta: block.meta,
      name: block.name,
    );
    final meta = ValueInfo(type: dataType.value, key: 0, size: seed.length);
    final confirmed = await _client.writeDynamicEntry(
      dynBlock,
      field,
      0,
      meta,
      seed,
    );
    _snack(confirmed != null ? 'Field added' : 'Add failed');
    await _refreshAll();
  }

  Future<DataType?> _pickDataType({DataType? selected}) {
    return showTamuDialog<DataType>(
      context,
      title: 'Entry data type',
      maxWidth: 300,
      body: ListView(
        shrinkWrap: true,
        children: [
          for (final t in DataType.values)
            if (t != DataType.none && t != DataType.undefined)
              ListTile(
                title: Text(dataTypeLabel(t)),
                selected: t == selected,
                trailing: t == selected ? const Icon(Icons.check) : null,
                onTap: () => Navigator.pop(context, t),
              ),
        ],
      ),
    );
  }

  Future<void> _editValue(
    int blockType,
    int inst,
    ReportedBlock? block,
    int fieldIndex, {
    int? memberKey,
  }) async {
    if (block == null || !mounted) return;
    final cacheKey = (blockType << 8) | inst;
    final cache = _fieldCache[cacheKey];
    final isSystemField = blockType == 0 && inst == 0;
    // A System struct member is cached under its member-key slot; everything else under the
    // field index.
    final lookup = (isSystemField && memberKey != null)
        ? 256 + fieldIndex * 256 + memberKey
        : fieldIndex;
    final entry = cache?[lookup];
    if (entry == null || entry.meta.readOnly) return;
    if (!mounted) return;

    final blockInfo = blockInfoFor(BlockType.fromValue(block.meta.type));
    // The System Name field is 16 bytes; cap the editor accordingly.
    final fieldInfo = isSystemField
        ? (fieldIndex == 6 ? const FieldInfo('Name', maxChars: 16) : null)
        : blockInfo?.field(fieldIndex);

    final newValue = await showValueEditor(
      context,
      entry.meta.dataType,
      entry.value,
      info: fieldInfo,
      typeCode: entry.meta.type,
    );
    if (newValue == null) return;

    // A System struct member is addressed by its member key; the scalar/static paths keep
    // their single primary key.
    final key =
        memberKey ??
        (blockType == 0
            ? systemKeysForField(fieldIndex).first
            : (isDynamicType(blockType) ? 0 : 0xFF));
    final meta = ValueInfo(
      type: entry.meta.type,
      flags: entry.meta.flags,
      size: newValue.length,
      key: key,
    );
    final confirmed = await _client.writeBlockField(
      blockType,
      inst,
      fieldIndex,
      key,
      meta,
      newValue,
    );
    _snack(confirmed != null ? 'Value written' : 'Write failed');
    if (confirmed != null) {
      // E71: a `Persistent` static field lands in the device's RAM and only Save all writes `.SV`,
      // so the write is recorded in the device's store and the strip above the tree names it -
      // leaving the page then asks about it instead of letting a reset revert it in silence.
      if (_persistsWithSaveAll(blockType, entry.meta)) {
        _markUnsavedField(
          blockType: blockType,
          inst: inst,
          field: fieldIndex,
          key: key,
          meta: meta,
          bytes: newValue,
          blockName: block.name,
          fieldName: isSystemField
              ? systemFieldName(fieldIndex)
              : (fieldInfo?.name ?? 'Field $fieldIndex'),
        );
      }
      // The System struct fields are read whole and sliced by member; everything else is a
      // plain (field, key) read.
      final fresh = isSystemField
          ? await _client.readField(fieldIndex, key)
          : await _client.readBlockField(blockType, inst, fieldIndex, key);
      if (fresh != null) {
        final cache = _fieldCache[cacheKey];
        if (cache != null) {
          if (isSystemField && memberKey != null) {
            cache[256 + fieldIndex * 256 + memberKey] = fresh;
          } else {
            cache[fieldIndex] = fresh;
          }
        }
      }
      if (mounted) _rebuild(() {});
    }
  }

  /// Edits one (field, key) entry of a dynamic block.
  Future<void> _editDynamicEntry(
    ReportedBlock? block,
    int fieldIndex,
    int key,
  ) async {
    final args = _entryEditorArgs(block, fieldIndex, key);
    if (args == null) return;
    final entry = args.entry;
    // This editor's own rule: a read-only row is not a value edit. Flags, type and key remain
    // editable on such a row, which is why the check is here and not in the frame.
    if (entry.meta.readOnly) return;
    final head =
        _fieldCache[(args.block.type << 8) | args.block.inst]?[fieldIndex *
            256];
    final dictType = (head != null && isRenderDictType(head.meta.type))
        ? head.meta.type
        : entry.meta.type;
    final info = isRenderDictType(dictType)
        ? renderKeyFieldInfo(dictType, key)
        : null;
    final newValue = await showValueEditor(
      context,
      entry.meta.dataType,
      entry.value,
      info: info,
      typeCode: entry.meta.type,
    );
    if (newValue == null) return;
    final ok = await _writeEntryValue(
      args,
      fieldIndex: fieldIndex,
      key: key,
      bytes: newValue,
    );
    _snack(ok ? 'Value written' : 'Write failed');
    await _refreshAll();
  }

  /// Deletes one (field, key) entry of a dynamic block.
  Future<void> _deleteDynamicEntry(
    int blockType,
    int inst,
    ReportedBlock? block,
    int fieldIndex,
    int key,
  ) async {
    if (block == null || !mounted) return;
    final ok = await _client.deleteDynamic(
      block: inst,
      field: fieldIndex,
      key: key,
    );
    _snack(ok ? 'Entry deleted' : 'Delete failed');
    await _refreshAll();
  }

  /// Deletes an entire field (every (field, key) entry).
  Future<void> _deleteField(
    int blockType,
    int inst,
    ReportedBlock? block,
    int fieldIndex,
  ) async {
    if (block == null || !mounted) return;
    final ok = await _client.deleteDynamic(block: inst, field: fieldIndex);
    _snack(ok ? 'Field deleted' : 'Delete failed');
    await _refreshAll();
  }

  /// Re-numbers a field to a chosen index (dialogue; pre-filled with the current).
  Future<void> _changeFieldIndex(
    int blockType,
    int inst,
    ReportedBlock? block,
    int fieldIndex,
  ) async {
    if (block == null || !mounted) return;
    final newField = await _promptIntIndex(
      context,
      title: 'Change field index',
      initial: '$fieldIndex',
      helper: '0..255, must be unused',
    );
    if (newField == null ||
        newField < 0 ||
        newField > 255 ||
        newField == fieldIndex) {
      return;
    }
    final dynBlock = DynBlock(index: inst, meta: block.meta, name: block.name);
    final ok = await _client.setDynamicFieldIndex(
      dynBlock,
      fieldIndex,
      newField,
    );
    _snack(ok ? 'Field moved' : 'Move failed (index already used?)');
    await _refreshAll();
  }

  /// Edits the Read-only / Persistent flags of one (field, key) entry.
  Future<void> _editEntryFlags(
    ReportedBlock? block,
    int fieldIndex,
    int key,
  ) async {
    final args = _entryEditorArgs(block, fieldIndex, key);
    if (args == null) return;
    final entry = args.entry;
    var ro = entry.meta.readOnly;
    var per = entry.meta.persistent;
    final result = await showTamuDialog<List<bool>>(
      context,
      title: 'Entry flags (field $fieldIndex)',
      body: StatefulBuilder(
        builder: (context, setLocalState) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SwitchListTile(
              title: const Text('Read-only'),
              subtitle: const Text('Blocks value edits from the app'),
              value: ro,
              onChanged: (v) => setLocalState(() => ro = v),
            ),
            SwitchListTile(
              title: const Text('Persistent'),
              subtitle: const Text(
                'Saved to the block DV file on Save; survives reboot',
              ),
              value: per,
              onChanged: (v) => setLocalState(() => per = v),
            ),
          ],
        ),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context),
        onConfirm: () => Navigator.pop(context, [ro, per]),
      ),
    );
    if (result == null || !mounted) return;
    final dynBlock = DynBlock(
      index: args.block.inst,
      meta: args.block.meta,
      name: args.block.name,
    );
    final ok = await _client.setDynamicEntryFlags(
      dynBlock,
      fieldIndex,
      key,
      readOnly: result[0],
      persistent: result[1],
    );
    _snack(ok != null ? 'Flags updated' : 'Update failed');
    await _refreshAll();
  }

  /// Prompts for a key number to add/change in a field. For dictionaries the meaningful
  /// keys of the current shape/effect are offered as a selector, but manual numeric input
  /// (0..255) is always allowed - including keys beyond the dictionary specification.
  Future<int?> _promptKey({
    required String title,
    required int startKey,
    required bool isDict,
    required int dictType,
    required int selector,
  }) async {
    final controller = TextEditingController(text: '$startKey');
    List<int> meaningful;
    if (isDict) {
      final ks = dictType == geometryDictType
          ? geometryKeysForShape(selector)
          : textureKeysForType(selector);
      meaningful = ks.toList()..sort();
    } else {
      meaningful = <int>[];
    }
    int? chosenDropdown;
    return showTamuDialog<int>(
      context,
      title: title,
      body: StatefulBuilder(
        builder: (context, setLocalState) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (meaningful.isNotEmpty) ...[
              DropdownButtonFormField<int?>(
                initialValue: chosenDropdown,
                decoration: const InputDecoration(labelText: 'Dictionary keys'),
                hint: Text(
                  controller.text == '$startKey'
                      ? 'Pick (or type below)'
                      : 'Type below',
                ),
                items: [
                  for (final k in meaningful)
                    DropdownMenuItem(
                      value: k,
                      child: Text('$k · ${renderDictKeyName(dictType, k)}'),
                    ),
                ],
                onChanged: (v) => setLocalState(() {
                  if (v != null) {
                    chosenDropdown = v;
                    controller.text = '$v';
                  }
                }),
              ),
              const SizedBox(height: Spacing.md),
            ],
            TextField(
              controller: controller,
              autofocus: true,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Key number',
                helperText: '0..255 - any value allowed',
              ),
            ),
          ],
        ),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context),
        onConfirm: () {
          final v = int.tryParse(controller.text.trim());
          if (v == null || v < 0 || v > 255) return;
          Navigator.pop(context, v);
        },
      ),
    );
  }

  /// The dictionary shape of one dynamic field: the key-0 marker type (0 when the field is not a
  /// dictionary), the selector byte key 1 carries (the geometry shape or texture effect that picks
  /// the meaningful keys), and whether this field is a dictionary at all.
  ///
  /// Two handlers read this shape - adding a key and re-keying one - and the four steps that build
  /// it (marker, type, selector, dictionary test) only mean anything together.
  ({int dictType, bool isDict, int selector}) _dictShape(
    int blockType,
    int inst,
    int fieldIndex,
  ) {
    final cache = _fieldCache[(blockType << 8) | inst];
    final head = cache?[fieldIndex * 256 + 0];
    final dictType = (head != null && isRenderDictType(head.meta.type))
        ? head.meta.type
        : 0;
    final selectorEntry = cache?[fieldIndex * 256 + 1];
    final selector = (selectorEntry != null && selectorEntry.value.isNotEmpty)
        ? selectorEntry.value.first
        : 0;
    return (
      dictType: dictType,
      isDict: isRenderDictType(dictType),
      selector: selector,
    );
  }

  /// Adds a key to a dynamic block's field: asks which key (dict selector + manual
  /// numeric, always), then the type and a value.
  Future<void> _addDynamicEntry(ReportedBlock? block, int fieldIndex) async {
    if (block == null || !mounted) return;
    final keys = _dynamicKeys[block.inst]?[fieldIndex] ?? <int>[];

    var startKey = 0;
    while (keys.contains(startKey)) {
      startKey++;
    }

    final newKey = await _promptFieldKey(
      title: 'Add key to field $fieldIndex',
      startKey: startKey,
      blockType: block.type,
      inst: block.inst,
      fieldIndex: fieldIndex,
    );
    if (newKey == null || !mounted) return;
    if (keys.contains(newKey)) {
      _snack('Key $newKey already exists in this field');
      return;
    }

    final chosen = await _promptNewValue(selected: DataType.number);
    if (chosen == null || !mounted) return;
    final dataType = chosen.type;
    final seed = chosen.seed;
    final dynBlock = DynBlock(
      index: block.inst,
      meta: block.meta,
      name: block.name,
    );
    final meta = ValueInfo(
      type: dataType.value,
      key: newKey,
      size: seed.length,
    );
    final confirmed = await _client.writeDynamicEntry(
      dynBlock,
      fieldIndex,
      newKey,
      meta,
      seed,
    );
    _snack(confirmed != null ? 'Entry added' : 'Add failed');
    await _refreshAll();
  }

  /// Changes one entry's data type (writes a fresh value of the new type).
  Future<void> _changeDynamicType(
    ReportedBlock? block,
    int fieldIndex,
    int key,
  ) async {
    final args = _entryEditorArgs(block, fieldIndex, key);
    if (args == null) return;
    final chosen = await _promptNewValue(selected: args.entry.meta.dataType);
    if (chosen == null) return;
    final ok = await _writeEntryValue(
      args,
      fieldIndex: fieldIndex,
      key: key,
      bytes: chosen.seed,
      newType: chosen.type,
    );
    _snack(ok ? 'Type changed' : 'Change failed');
    await _refreshAll();
  }

  /// Re-keys one entry (moves it to a different key byte within the field). Uses the
  /// dict-aware key selector + always allows manual numeric input.
  Future<void> _changeDynamicKey(
    ReportedBlock? block,
    int fieldIndex,
    int key,
  ) async {
    final args = _entryEditorArgs(block, fieldIndex, key);
    if (args == null) return;
    final keys = _dynamicKeys[args.block.inst]?[fieldIndex] ?? <int>[];

    final newKey = await _promptFieldKey(
      title: 'Change key (was $key)',
      startKey: key,
      blockType: args.block.type,
      inst: args.block.inst,
      fieldIndex: fieldIndex,
    );
    if (newKey == null || newKey == key) return;
    if (newKey < 0 || newKey > 255) return;
    if (keys.contains(newKey)) {
      _snack('Key $newKey already exists in this field');
      return;
    }
    var ok = await _writeEntryValue(
      args,
      fieldIndex: fieldIndex,
      key: newKey,
      bytes: args.entry.value,
    );
    if (ok) {
      // Only report success when the old key was actually removed, otherwise the move
      // leaves a duplicate behind.
      final deleted = await _client.deleteDynamic(
        block: args.block.inst,
        field: fieldIndex,
        key: key,
      );
      if (deleted != true) ok = false;
    }
    _snack(ok ? 'Key changed' : 'Change failed');
    await _refreshAll();
  }
}
