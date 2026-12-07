// The script editor's cards (controls, values, functions, errors).
//
// Part of script_editor_page.dart: an extension on its State so the cards keep
// private access to the page's draft and state.

part of 'script_editor_page.dart';

/// The standard editor section body: a card with the stacked-card gap and the
/// card body inset around a start-aligned column. Shared by the editor's section
/// and validity cards.
Widget _editorCard(List<Widget> children) => Card(
  margin: Insets.cardGap,
  child: Padding(
    padding: Insets.cardBody,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: children,
    ),
  ),
);

extension on _ScriptEditorPageState {
  /// The document as TEXT: the language highlighted from the parser's own tokens, and every
  /// diagnostic at its own span.
  ///
  /// This is the pane the owner asked for - "text editor + a symbolic viewer built on top of that"
  /// - and it is the page's document: Upload compiles this text (`_document`), so nothing here is
  /// a preview of some other model. It never rewrites what was typed: a highlight is a style over
  /// a range, so an indent stays one tab and an alignment keeps its spaces.
  Widget _textCard(ScriptDraft draft) {
    final theme = Theme.of(context);
    final document = _document(draft);
    final refusal = document.refusal;
    final text = document.text;
    final edited = _documentText != null;
    final lines = text == null ? 0 : '\n'.allMatches(text).length + 1;
    final symbolic = text == null ? null : _symbolicViewOf(text);
    return _editorCard([
      ScriptCardHeading(
        'Text',
        icon: Icons.code,
        count: text == null ? null : '${text.length} chars · $lines lines',
        action: IconButton(
          visualDensity: VisualDensity.compact,
          tooltip: _showSymbolic
              ? 'Hide the symbolic view (the text keeps its scroll and caret)'
              : 'Show the symbolic view',
          icon: Icon(
            _showSymbolic ? Icons.account_tree : Icons.account_tree_outlined,
            size: IconSize.md,
          ),
          onPressed: () => _rebuild(() => _showSymbolic = !_showSymbolic),
        ),
      ),
      Text(
        'The document this editor compiles. The highlighting is the parser\'s own lexing, and a '
        'diagnostic is underlined where it happens, with the compiler\'s name for it.',
        style: theme.textTheme.bodySmall,
      ),
      if (refusal != null)
        // The draft cannot be written as the language's text at all (an input with no field, an
        // instruction with no statement). That refusal is named, and nothing is invented here.
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
          child: Text(
            refusal,
            style: theme.textTheme.bodySmall?.copyWith(color: kError),
          ),
        )
      else ...[
        if (edited)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.sm),
            child: Text(
              'You have typed into this text, so it is the document: Upload compiles exactly what '
              'stands here. The rows below are its parsed statements, and a control in them '
              'rewrites this text.',
              style: theme.textTheme.bodySmall?.copyWith(color: kOrange),
            ),
          ),
        // The symbolic view sits ABOVE the text it is a projection of. It is kept in the tree
        // while hidden, so hiding and showing it does not rebuild the text field (its scroll and
        // caret survive the switch) and the row list keeps the position the page's controller
        // holds.
        if (symbolic != null)
          Offstage(
            offstage: !_showSymbolic,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: Spacing.sm),
                ScriptSymbolicView(
                  document: symbolic,
                  fieldChoices: _scriptFieldChoices,
                  onApplied: _applySymbolicEdit,
                  onSelectRow: _selectSymbolicRow,
                  scrollController: _symbolicScroll,
                  enabled: !_busy,
                ),
                if (symbolic.ok) const SizedBox(height: Spacing.md),
              ],
            ),
          ),
        ScriptTextEditor(
          controller: _textController,
          onChanged: _onDocumentChanged,
        ),
        // What may be written at the caret, and what the line would rather say: the pane is the
        // completion's list and the corrections' reasons, never a rewrite of its own.
        ScriptCompletionView(
          completion: _completion,
          corrections: _corrections,
          onAccept: _acceptCompletion,
          onApply: _applyCorrection,
        ),
        const SizedBox(height: Spacing.md),
        ScriptCardHeading(
          'Diagnostics',
          count: _textSpans.isEmpty
              ? null
              : '${_textSpans.where((p) => p.diagnostic.severity == ScriptDiagnosticSeverity.error).length} '
                    'error(s), '
                    '${_textSpans.where((p) => p.diagnostic.severity == ScriptDiagnosticSeverity.warning).length} '
                    'warning(s)',
        ),
        if (_textRefusal != null && _textSpans.isEmpty)
          Padding(
            padding: const EdgeInsets.only(top: Spacing.sm),
            child: Text(
              _textRefusal!,
              style: theme.textTheme.bodySmall?.copyWith(color: kError),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: Spacing.sm),
          child: ScriptDiagnosticsView(
            diagnostics: _textSpans,
            onTap: _selectDiagnostic,
          ),
        ),
      ],
    ]);
  }

  Widget _controlsCard() {
    final theme = Theme.of(context);
    return _editorCard([
      Row(
        children: [
          ScriptStateDot(_state),
          const SizedBox(width: Spacing.md),
          Text(ScriptState.label(_state), style: theme.textTheme.titleSmall),
          const Spacer(),
          Text(
            _callDepth > 0
                ? 'IC $_instructionCounter · depth $_callDepth'
                : 'IC $_instructionCounter',
            style: theme.textTheme.bodySmall,
          ),
        ],
      ),
      if (_fault() case final fault?)
        Padding(
          padding: const EdgeInsets.only(top: Spacing.sm),
          child: ScriptFaultRow(fault),
        ),
      const SizedBox(height: Spacing.lg),
      ScriptControlBar(
        state: _state,
        onStart: () => _control(ScriptAction.start),
        onPauseToggle: () => _control(
          _state == ScriptState.paused
              ? ScriptAction.resume
              : ScriptAction.pause,
        ),
        onStop: () => _control(ScriptAction.stop, reset: true),
        onRestart: () => _control(ScriptAction.start, reset: true),
        extra: [
          OutlinedButton.icon(
            onPressed: _moveToLine,
            icon: const Icon(Icons.alt_route, size: IconSize.md),
            label: const Text('Move to line'),
          ),
        ],
      ),
    ]);
  }

  /// The current fault, decoded: the report record's `instruction | error` pair turned into a
  /// sentence (line, instruction, register, error name). Null when the script is not in error.
  ///
  /// The register comes from the draft's own program - the record carries no operand, so the
  /// constant BlockInfo has to be read back from the line the fault names (see [draftFault]).
  ScriptFault? _fault() {
    if (_errorCode == 0 && _errorInstruction == 0) return null;
    final report = ScriptReport(
      state: _state,
      depth: _callDepth,
      line: _instructionCounter,
      instruction: _errorInstruction,
      error: _errorCode,
    );
    final draft = _draft;
    return draft == null
        ? ScriptFault.fromReport(report)
        : draftFault(report, draft);
  }

  Future<void> _moveToLine() async {
    final controller = TextEditingController(text: '$_instructionCounter');
    final line = await showTamuDialog<int>(
      context,
      title: 'Move to line',
      body: TextField(
        controller: controller,
        autofocus: true,
        keyboardType: TextInputType.number,
        decoration: const InputDecoration(labelText: 'Line index (0-based)'),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context),
        onConfirm: () =>
            Navigator.pop(context, int.tryParse(controller.text.trim())),
      ),
    );
    if (line == null || !mounted) return;
    final ok = await _client.moveToInstruction(_slot, line);
    if (!mounted) return;
    showNotice(ok ? 'Moved to line $line' : 'Move failed');
    await _refresh();
  }

  Widget _storedNotice() {
    return Card(
      margin: Insets.cardGap,
      child: const ListTile(
        leading: Icon(Icons.info_outline, color: kOrange),
        title: Text('Stored script'),
        subtitle: Text(
          'Not loaded. Edit and upload; load it from the Scripts page to run.',
        ),
      ),
    );
  }

  /// What the page says when the document came from the app's own record of this script.
  ///
  /// The record is the TEXT (plus the slot, the Properties words and the links it declares), so
  /// the text pane is the source and the declaration/instruction cards - which describe a draft -
  /// are not drawn. Saying so is the difference between an empty card and a full document and a
  /// reader wondering which one the device runs.
  Widget _textSourceNotice() {
    return Card(
      margin: Insets.cardGap,
      child: const ListTile(
        leading: Icon(Icons.article_outlined, color: kOrange),
        title: Text('Source kept for this script'),
        subtitle: Text(
          'This is the document the app saved for it (from a save here or from a setup '
          'archive), and the text below is what Upload compiles. The declarations and '
          'instruction cards describe a draft, which this script does not have.',
        ),
      ),
    );
  }

  Widget _functionCard(ScriptDraft draft) {
    return _editorCard([
      const ScriptCardHeading('Function'),
      const SizedBox(height: Spacing.md),
      TextFormField(
        initialValue: draft.functionName,
        maxLength: 23,
        decoration: const InputDecoration(labelText: 'Function name'),
        onChanged: (v) {
          draft.functionName = v;
          _touch();
        },
      ),
      SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: const Text('Load on boot'),
        value: draft.properties & ScriptProperties.loadOnBoot != 0,
        onChanged: (v) {
          draft.properties = v
              ? draft.properties | ScriptProperties.loadOnBoot
              : draft.properties & ~ScriptProperties.loadOnBoot;
          _touch();
        },
      ),
      SwitchListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: const Text('Run on load'),
        value: draft.properties & ScriptProperties.runOnLoad != 0,
        onChanged: (v) {
          draft.properties = v
              ? draft.properties | ScriptProperties.runOnLoad
              : draft.properties & ~ScriptProperties.runOnLoad;
          _touch();
        },
      ),
      FunctionLibrarySwitch(
        value: draft.properties & ScriptProperties.functionLibrary != 0,
        onChanged: (v) {
          draft.properties = v
              ? draft.properties | ScriptProperties.functionLibrary
              : draft.properties & ~ScriptProperties.functionLibrary;
          _touch();
        },
      ),
      // The slot a load-on-boot script loads into (Properties bits 8-15).
      if (draft.properties & ScriptProperties.loadOnBoot != 0)
        _bootSlotField(draft),
    ]);
  }

  Widget _bootSlotField(ScriptDraft draft) {
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.xs),
      child: TextFormField(
        initialValue: '${scriptPropertiesSlot(draft.properties)}',
        keyboardType: TextInputType.number,
        decoration: const InputDecoration(
          labelText: 'Boot slot (0-255)',
          helperText: 'The slot a load-on-boot script loads into',
        ),
        onChanged: (v) {
          final n = int.tryParse(v.trim());
          if (n == null || n < 0 || n > 255) return;
          draft.properties = scriptPropertiesWithSlot(draft.properties, n);
          _touch();
        },
      ),
    );
  }

  Widget _valueSection(ScriptDraft draft, ScriptValueCategory category) {
    final list = draft.listOf(category);
    final live = _statusText[category];
    final title = category.pluralLabel;
    return _editorCard([
      ScriptCardHeading(
        title,
        count: '${list.length}',
        action: IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add, size: IconSize.lg),
          tooltip: 'Add $title',
          onPressed: () => _addValue(category),
        ),
      ),
      for (var i = 0; i < list.length; i++)
        _valueRow(category, i, list[i], live),
    ]);
  }

  Widget _valueRow(
    ScriptValueCategory category,
    int index,
    ScriptDraftValue v,
    List<String>? live,
  ) {
    final theme = Theme.of(context);
    final liveText = live != null && index < live.length ? live[index] : null;
    final field = v.binding;
    final bindable =
        category == ScriptValueCategory.input ||
        category == ScriptValueCategory.output;
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(v.name.isEmpty ? '#$index' : v.name),
      subtitle: Text(
        '${dataTypeLabel(v.type)} · ${v.size}B'
        '${category == ScriptValueCategory.input ? ' · ${ScriptUiType.label(v.spec.uiType)}' : ''}'
        '${bindable ? (field == null ? ' · no field' : ' · ${field.name}') : ''}',
        style: theme.textTheme.bodySmall,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (liveText != null) MonoText(liveText, muted: true),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.edit, size: IconSize.md),
            onPressed: () => _editValue(category, index),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.remove_circle_outline,
              size: IconSize.md,
              color: kError,
            ),
            onPressed: () => _removeValue(category, index),
          ),
        ],
      ),
      onTap: () => _editValue(category, index),
    );
  }

  void _addValue(ScriptValueCategory category) {
    final draft = _draft!;
    final list = draft.listOf(category);
    if (list.length >= 255) return;
    list.add(ScriptDraftValue(type: DataType.number, size: 4));
    _touch();
    _editValue(category, list.length - 1);
  }

  void _removeValue(ScriptValueCategory category, int index) {
    final draft = _draft!;
    final list = draft.listOf(category);
    if (index < 0 || index >= list.length) return;
    _rebuild(() {
      list.removeAt(index);
      _dirty = true;
      // Removing a value invalidates symbol references, so drop the program's symbols
      // that pointed at or beyond the removed index to keep the draft consistent.
      _dropSymbolReferences(category, index);
    });
  }

  void _dropSymbolReferences(ScriptValueCategory category, int removed) {
    final type = category.symbolType;
    bool bad(ScriptSymbol s) => s.type == type && s.value >= removed;
    for (final lines in _allLineLists) {
      for (final line in lines) {
        line.destinations.removeWhere(bad);
        line.operands.removeWhere(bad);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Value edit dialog
  // ---------------------------------------------------------------------------

  Future<void> _editValue(ScriptValueCategory category, int index) async {
    final draft = _draft!;
    final list = draft.listOf(category);
    if (index >= list.length) return;
    final updated = await showTamuPicker<ScriptDraftValue>(
      context,
      ScriptValueDialog(
        category: category,
        initial: list[index],
        index: index,
        deviceId: widget.deviceId,
      ),
    );
    if (updated == null || !mounted) return;
    _rebuild(() {
      list[index] = updated;
      _dirty = true;
    });
  }

  // ---------------------------------------------------------------------------
  // Instructions
  // ---------------------------------------------------------------------------

  Widget _instructionsCard(ScriptDraft draft) {
    final lines = _activeLines;
    final depths = _ScriptEditorPageState._blockDepths(lines);
    final scope = _activeFunction ?? -1;
    return _editorCard([
      ScriptCardHeading(
        'Instructions',
        count: '${lines.length} lines',
        action: IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add, size: IconSize.lg),
          tooltip: 'Add line',
          onPressed: () => _rebuild(() {
            lines.add(
              ScriptLine(instruction: ScriptSymbol.instruction(catMath, 0)),
            );
            _dirty = true;
          }),
        ),
      ),
      // Scope: edit the main program or a function's body. The app lays a body out at
      // assembly (Docs/Services/Script.md "Functions and Macros").
      DropdownButton<int>(
        isExpanded: true,
        value: scope,
        items: [
          const DropdownMenuItem(value: -1, child: Text('Main program')),
          for (var i = 0; i < draft.functions.length; i++)
            DropdownMenuItem(
              value: i,
              enabled: draft.functions[i].hasBody,
              child: Text(
                '${draft.functions[i].kind.label} · '
                '${draft.functions[i].name.isEmpty ? '#$i' : draft.functions[i].name}',
              ),
            ),
        ],
        onChanged: (v) =>
            _rebuild(() => _activeFunction = (v ?? -1) < 0 ? null : v),
      ),
      const SizedBox(height: Spacing.xs),
      _legend(),
      if (lines.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.md),
          child: Text(
            'No instructions yet. Add a line to start the program.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        )
      else
        ReorderableListView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          itemCount: lines.length,
          onReorderItem: (oldIndex, newIndex) => _rebuild(() {
            final line = lines.removeAt(oldIndex);
            lines.insert(newIndex, line);
            _dirty = true;
          }),
          itemBuilder: (context, i) => _lineEditor(draft, i, depths[i]),
        ),
    ]);
  }

  /// The declared functions (local, macro and global). Local/macro bodies are edited through
  /// the Instructions card's scope selector; a global function is a link declaration with no
  /// body (it lives in a function-library file).
  Widget _functionsCard(ScriptDraft draft) {
    final theme = Theme.of(context);
    return _editorCard([
      ScriptCardHeading(
        'Functions & macros',
        count: '${draft.functions.length}',
        action: IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add, size: IconSize.lg),
          tooltip: 'Add function',
          onPressed: _addFunction,
        ),
      ),
      if (draft.functions.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.md),
          child: Text(
            'No functions. A local function or macro is expanded into a Flow Call plus a '
            'body; a global function is linked at load.',
            style: theme.textTheme.bodySmall,
          ),
        ),
      for (var i = 0; i < draft.functions.length; i++)
        ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text(
            draft.functions[i].name.isEmpty ? '#$i' : draft.functions[i].name,
          ),
          subtitle: Text(
            draft.functions[i].isGlobal
                ? 'Global · ${scriptFileName(draft.functions[i].globalFileId)} · '
                      'mem ${draft.functions[i].globalMemOffset}, '
                      'instr ${draft.functions[i].globalInstrOffset}'
                : '${draft.functions[i].kind.label} · '
                      '${draft.functions[i].body.length} lines',
            style: theme.textTheme.bodySmall,
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (draft.functions[i].hasBody)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Edit body',
                  icon: const Icon(Icons.edit_note, size: IconSize.md),
                  onPressed: () => _rebuild(() => _activeFunction = i),
                ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(
                  Icons.remove_circle_outline,
                  size: IconSize.md,
                  color: kError,
                ),
                onPressed: () => _rebuild(() {
                  draft.functions.removeAt(i);
                  if (_activeFunction == i) _activeFunction = null;
                  _dirty = true;
                }),
              ),
            ],
          ),
        ),
    ]);
  }

  Future<void> _addFunction() async {
    final draft = _draft!;
    final nameController = TextEditingController();
    final fileController = TextEditingController();
    final memController = TextEditingController(text: '0');
    final instrController = TextEditingController(text: '0');
    var kind = ScriptFunctionKind.local;
    final result = await showTamuDialog<bool>(
      context,
      title: 'Add function',
      body: StatefulBuilder(
        builder: (context, setLocal) => SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              const SizedBox(height: Spacing.md),
              DropdownButtonFormField<ScriptFunctionKind>(
                initialValue: kind,
                decoration: const InputDecoration(labelText: 'Kind'),
                items: [
                  for (final k in ScriptFunctionKind.values)
                    DropdownMenuItem(value: k, child: Text(k.label)),
                ],
                onChanged: (v) =>
                    setLocal(() => kind = v ?? ScriptFunctionKind.local),
              ),
              if (kind == ScriptFunctionKind.global) ...[
                const SizedBox(height: Spacing.md),
                TextField(
                  controller: fileController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Library file id (SCR_XXX, decimal)',
                  ),
                ),
                TextField(
                  controller: memController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Memory-space offset',
                  ),
                ),
                TextField(
                  controller: instrController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Instruction-space offset',
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context, false),
        onConfirm: () => Navigator.pop(context, true),
        confirmLabel: 'Add',
      ),
    );
    if (result != true || !mounted) return;
    _rebuild(() {
      draft.functions.add(
        ScriptFunction(
          name: nameController.text.trim(),
          kind: kind,
          globalFileId: int.tryParse(fileController.text.trim()) ?? 0,
          globalMemOffset: int.tryParse(memController.text.trim()) ?? 0,
          globalInstrOffset: int.tryParse(instrController.text.trim()) ?? 0,
        ),
      );
      if (kind != ScriptFunctionKind.global) {
        _activeFunction = draft.functions.length - 1;
      }
      _dirty = true;
    });
  }

  /// Picks the function a Flow `Call` targets. Returns the function index, or null when the
  /// dialog is dismissed. Assembly turns the choice into the resolved address (a body line
  /// index for a local/macro, a reservation reference for a global).
  Future<int?> _pickCallTarget(ScriptDraft draft) {
    final theme = Theme.of(context);
    return showTamuPicker<int>(
      context,
      PickerShell(
        title: 'Call target',
        maxWidth: 360,
        height: 380,
        body: ListView(
          children: [
            for (var i = 0; i < draft.functions.length; i++)
              ListTile(
                dense: true,
                leading: const Icon(Icons.call_made, size: IconSize.md),
                title: Text(
                  draft.functions[i].name.isEmpty
                      ? '#$i'
                      : draft.functions[i].name,
                ),
                subtitle: Text(
                  draft.functions[i].kind.label,
                  style: theme.textTheme.bodySmall,
                ),
                onTap: () => Navigator.pop(context, i),
              ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Bytecode
  // ---------------------------------------------------------------------------

  /// The instruction index the CID 3 report's counter names, when the script is in error.
  ///
  /// The report carries the faulting instruction's own encoding and the instruction pointer;
  /// `0xFFFF` is "outside any instruction", which marks no row.
  int? get _faultInstruction => _errorCode == 0 || _instructionCounter >= 0xFFFF
      ? null
      : _instructionCounter;

  /// The stored file's raw bytecode (Docs/Services/Script.md "Instruction Encoding"): the
  /// disassembly of the image the device holds, with the instruction a fault names marked.
  ///
  /// The Instructions card above is the author's view of the program; this is the bytes under
  /// it, which is what the device runs. A file in the previous instruction format has no v3 body
  /// and the view says so; a script that was never written has no bytes at all, and the card says
  /// that instead of showing an empty table as if the body were empty.
  Widget _bytecodeCard() {
    final image = _image;
    final faultAt = _faultInstruction;
    return _editorCard([
      ScriptCardHeading(
        'Bytecode',
        icon: Icons.memory,
        count: image == null ? null : '${image.length} B',
      ),
      if (image == null)
        Padding(
          padding: const EdgeInsets.only(top: Spacing.sm),
          child: Text(
            'This script has not been written to the device yet, so there are no bytes to '
            'decode.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        )
      else
        Padding(
          padding: const EdgeInsets.only(top: Spacing.sm),
          child: ScriptReadableView(
            image: image,
            faultInstruction: faultAt,
            faultLabel: faultAt == null
                ? null
                : ScriptErrorCode.name(_errorCode),
            // The cursor the controls card prints is this page's cursor: the instruction the
            // device is on. Feeding it in marks the reconstructed line the reader is inside.
            // A script that is not loaded has no cursor on the device, so there is nothing to
            // mark and no line to follow back - the view stays read-only.
            activeInstruction: widget.loaded ? _instructionCounter : null,
            onLineTap: widget.loaded ? _followReadableLine : null,
          ),
        ),
    ]);
  }

  // ---------------------------------------------------------------------------
  // A body this phone holds no source for
  // ---------------------------------------------------------------------------

  /// A stored script this phone did not write, shown READ-ONLY from its body.
  ///
  /// `Script.md` (Model) makes a script's types the app's own metadata, and a v3 body carries none
  /// of it, so there is no draft to open. What the file does carry is the program the device runs,
  /// and that is what these cards show: a sentence saying what is being looked at and why it
  /// cannot be edited, the file's own facts, and the reverse interpreter's text for the body -
  /// or, when it refuses, the refusal by name with the structural rendering as its labelled
  /// fallback ([ScriptRecoveredSourceView]). No editable card is drawn - a buffer that only looks
  /// like the source would upload a different script on its first save.
  Widget _bodyOnlyBody(StoredScriptBody body) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.only(bottom: Spacing.xxl),
      children: [
        if (widget.loaded) _controlsCard(),
        _editorCard([
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.lock_outline, color: kOrange, size: IconSize.md),
              const SizedBox(width: Spacing.md),
              Expanded(
                child: Text(
                  _readOnlyReason,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: Spacing.md),
          Tooltip(
            message: _readOnlyReason,
            child: FilledButton.icon(
              onPressed: null,
              icon: const Icon(Icons.edit),
              label: const Text('Edit'),
            ),
          ),
        ]),
        _bodyFactsCard(body),
        _editorCard([
          ScriptCardHeading(
            'Body',
            icon: Icons.memory,
            count: '${body.image.length} B',
          ),
          const SizedBox(height: Spacing.sm),
          // The reverse interpreter's own text when it offered one; otherwise its refusal, with
          // the structural rows below it as the named fallback.
          ScriptRecoveredSourceView(
            body: body,
            faultInstruction: _faultInstruction,
            faultLabel: _faultInstruction == null
                ? null
                : ScriptErrorCode.name(_errorCode),
          ),
        ]),
      ],
    );
  }

  /// The stored file's own facts, as the description card reads them: its body hash, how many
  /// instructions and cells it carries, its links and data words, and whether the description
  /// block (which is what names any of them) verifies this body.
  Widget _bodyFactsCard(StoredScriptBody body) {
    final theme = Theme.of(context);
    Widget fact(String label, String value) => Padding(
      // Keyed so a test can read the fact it means: these counts are the card's evidence.
      key: ValueKey('body-fact-$label'),
      padding: const EdgeInsets.only(top: Spacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 132,
            child: Text(label, style: theme.textTheme.bodySmall),
          ),
          Expanded(child: MonoText(value)),
        ],
      ),
    );
    final description = body.description;
    final blockNote = description == null
        ? 'The file carries no description block, so no cell or field in it is named.'
        : description.isVerified
        ? 'The description block verifies this body\'s hash: the names the view prints come '
              'from it.'
        : description.refusal;
    return _editorCard([
      ScriptCardHeading('Compiled body', icon: Icons.description_outlined),
      fact('Body hash', body.bodyHashText),
      fact('Instructions', '${body.instructionCount}'),
      fact('Cells', '${body.cellCount}'),
      fact('Links', '${body.linkCount}'),
      fact('Data words', '${body.disassembly.dataWords.length}'),
      if (blockNote != null)
        Padding(
          padding: const EdgeInsets.only(top: Spacing.sm),
          child: Text(blockNote, style: theme.textTheme.bodySmall),
        ),
    ]);
  }

  /// Moves the editor's cursor onto the line a reader tapped in the readable view.
  ///
  /// The cursor is the device's instruction counter (CID 6, the same command the Move-to-line
  /// dialog uses), so following a line is a command, not an edit: no byte of the file changes
  /// and no new read is added - the page then refreshes the state it already refreshes.
  ///
  /// The line's first instruction is where the source line's statement starts, so that is where
  /// the cursor lands; the `here` mark then covers the whole tapped span.
  Future<void> _followReadableLine(ScriptReadableLine line) async {
    final ok = await _client.moveToInstruction(_slot, line.firstInstruction);
    if (!mounted) return;
    final source = line.sourceLine == null ? '' : ' (L${line.sourceLine})';
    showNotice(ok ? 'Moved to #${line.firstInstruction}$source' : 'Move failed');
    await _refresh();
  }
}
