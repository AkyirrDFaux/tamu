/// The render page: a display's stack shown as what it is - a list of instructions - one operand
/// word edited in place, an instruction pushed behind a handle or pulled, the buffer saved and
/// loaded, and one compound preview of every display that draws it
/// (`Docs/Services/Render.md`, `Docs/Modules and Blocks/LED Display.md`).
///
/// The page is a reader of one buffer at a time. It names the display blocks the register's own
/// rows name, shows the stack the device answers, and its one picture is drawn by the app's own
/// rasteriser over the same decode the list shows - so the list and the picture cannot disagree.
/// Every refusal is the device's own sentence: a handle that does not exist reads
/// `refused: handle 999 does not exist in buffer 0`, never "failed".
library;

import 'package:material_ui/material_ui.dart';

import '../core/connection.dart';
import '../core/notice.dart';
import '../core/render_client.dart';
import '../core/render_preview.dart';
import '../core/render_stack.dart';
import '../core/register_client.dart';
import '../core/storage_client.dart';
import '../core/types.dart';
import 'dialogs.dart';
import 'theme.dart';
import 'widgets.dart';
import 'render_stack_model.dart';

/// The render service's page for one device.
class RenderStackPage extends StatefulWidget {
  final int deviceId;

  /// The device's display name, for the app-bar title's second line and for nothing else.
  final String deviceName;

  /// Whether the device STATES the render service (`Capability.render`). A device that does not is
  /// never asked: the page says so once and offers nothing to read.
  final bool hasRenderService;

  /// Test seams: the link gate, and the three clients. A widget test hands in its own so the page
  /// can be driven without a rig.
  final bool Function()? isConnected;
  final RenderClient Function(int deviceId)? renderFactory;
  final RegisterClient Function(int deviceId)? registerFactory;
  final StorageClient Function(int deviceId)? storageFactory;

  const RenderStackPage({
    super.key,
    required this.deviceId,
    this.deviceName = 'Device',
    this.hasRenderService = true,
    this.isConnected,
    this.renderFactory,
    this.registerFactory,
    this.storageFactory,
  });

  @override
  State<RenderStackPage> createState() => _RenderStackPageState();
}

class _RenderStackPageState extends State<RenderStackPage> {
  late final RenderStackModel _model = RenderStackModel(
    render:
        (widget.renderFactory ??
            (int id) => RenderClient(
              deviceId: id,
              capabilities: widget.hasRenderService ? Capability.render : 0,
            ))(widget.deviceId),
    register:
        (widget.registerFactory ?? (int id) => RegisterClient(deviceId: id))(
          widget.deviceId,
        ),
    storage:
        (widget.storageFactory ?? (int id) => StorageClient(deviceId: id))(
          widget.deviceId,
        ),
  );

  bool _loading = false;
  bool _linkDown = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  bool get _connected =>
      widget.isConnected?.call() ?? ConnectionManager.instance.isConnected;

  Future<void> _load() async {
    if (!_connected) {
      setState(() {
        _linkDown = true;
        _loading = false;
      });
      return;
    }
    setState(() {
      _loading = true;
      _linkDown = false;
    });
    await _model.load();
    if (!mounted) return;
    setState(() => _loading = false);
  }

  Future<void> _open(int index) async {
    setState(() => _busy = true);
    await _model.openBuffer(index);
    if (!mounted) return;
    setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final open = _model.open;
    return TamuPage(
      title: 'Render',
      onRefresh: _load,
      refreshing: _loading,
      state: _stateKind(),
      stateMessage: _stateMessage(),
      stateDetails: _stateDetails(),
      stateAction: _linkDown ? _retry() : null,
      actions: [
        IconButton(
          key: const ValueKey('render-save'),
          tooltip: open == null
              ? 'Save a buffer (open one first)'
              : 'Save buffer ${open.index} to ${open.fileName}',
          icon: const Icon(Icons.save_outlined),
          onPressed: open == null || _busy ? null : () => _saveLoad(save: true),
        ),
        IconButton(
          key: const ValueKey('render-load'),
          tooltip: open == null
              ? 'Load a buffer (open one first)'
              : 'Load ${open.fileName} over buffer ${open.index}',
          icon: const Icon(Icons.file_download_outlined),
          onPressed: open == null || _busy ? null : () => _saveLoad(save: false),
        ),
      ],
      child: _hasBody() ? _body(context) : null,
    );
  }

  Widget _retry() =>
      FilledButton(onPressed: _load, child: const Text('Try again'));

  bool _hasBody() => !_loading && !_linkDown && _model.error == null;

  StateKind? _stateKind() {
    if (_loading) return StateKind.loading;
    if (_linkDown) return StateKind.error;
    if (_model.error != null) return StateKind.error;
    if (_model.absent) return StateKind.empty;
    if (_model.buffers.isEmpty) return StateKind.empty;
    return null;
  }

  String? _stateMessage() {
    if (_loading) return 'Reading the render service';
    if (_linkDown) return 'There is no link to the device';
    if (_model.error != null) return 'The buffers could not be listed';
    if (_model.absent) return 'No render service';
    if (_model.buffers.isEmpty) return 'No buffers';
    return null;
  }

  String? _stateDetails() {
    if (_loading) return null;
    if (_linkDown) return 'There is no link to the device.';
    if (_model.error != null) return _model.error;
    if (_model.absent) return renderServiceAbsenceText;
    if (_model.buffers.isEmpty) {
      return 'The device lists no render buffer. A display with no buffer draws '
          'nothing, which is the empty-display case and needs no flag of its own.';
    }
    return null;
  }

  Future<void> _saveLoad({required bool save}) async {
    setState(() => _busy = true);
    if (save) {
      await _model.saveBuffer();
    } else {
      await _model.loadBuffer();
    }
    if (!mounted) return;
    setState(() => _busy = false);
  }

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    final open = _model.open;
    return ListView(
      padding: Insets.page,
      children: [
        _buffersSection(theme),
        if (open != null) ...[
          const SizedBox(height: Spacing.lg),
          _openSection(theme, open),
        ],
      ],
    );
  }

  // ---- the buffers list --------------------------------------------------------------------

  Widget _buffersSection(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionLabel('Buffers'),
        const SizedBox(height: Spacing.xs),
        Text(
          '${_model.buffers.length} buffer(s) the device holds; a buffer is '
          'addressed by index, the same number a display block names.',
          style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
        ),
        const SizedBox(height: Spacing.md),
        for (final buffer in _model.buffers) ...[
          InfoCard(
            title: 'Buffer ${buffer.index}',
            children: [
              _bufferTile(theme, buffer),
            ],
          ),
          const SizedBox(height: Spacing.md),
        ],
      ],
    );
  }

  Widget _bufferTile(ThemeData theme, RenderBufferInfo buffer) {
    final display = _model.displayNamesFor(buffer.index);
    final open = _model.open?.index == buffer.index;
    return InkWell(
      key: ValueKey('render-buffer-${buffer.index}'),
      onTap: _busy ? null : () => _open(buffer.index),
      child: Padding(
        padding: Insets.cardBody,
        child: Wrap(
          spacing: Spacing.md,
          runSpacing: Spacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              open ? 'open' : 'open this buffer',
              style: theme.textTheme.bodySmall?.copyWith(color: kOrange),
            ),
            Text(
              '${buffer.length} byte(s)',
              style: theme.textTheme.bodyMedium,
            ),
            Text(
              '${buffer.instructions} instruction(s)',
              style: theme.textTheme.bodyMedium,
            ),
            Text(
              buffer.fileName,
              style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
            ),
            Text(
              display.isEmpty
                  ? 'no display uses this buffer'
                  : 'drawn by $display',
              style: theme.textTheme.bodySmall?.copyWith(
                color: display.isEmpty ? kWarning : kTextSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---- one buffer ---------------------------------------------------------------------------

  Widget _openSection(ThemeData theme, RenderBufferView open) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionLabel('Open buffer'),
        const SizedBox(height: Spacing.xs),
        Text(
          '${open.fileName} · ${open.length} byte(s) · '
          '${open.instructions} instruction(s)',
          style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
        ),
        const SizedBox(height: Spacing.xs),
        if (_model.notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: Spacing.sm),
            child: SelectableText(
              _model.notice!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: _model.noticeIsRefusal ? kError : kTextSecondary,
              ),
            ),
          ),
        if (open.readFault != null)
          _report(theme, 'The buffer could not be read', [open.readFault!])
        else if (open.fault != null)
          _report(theme, 'The buffer is refused by the decoder', [open.fault!])
        else ...[
          _instructionList(theme, open),
          const SizedBox(height: Spacing.lg),
          _controlSection(theme, open),
          const SizedBox(height: Spacing.lg),
          _previewSection(theme, open),
        ],
      ],
    );
  }

  /// The stack as a list: one card per instruction, in execution order (handle order - the table
  /// the decoder derives), each with its handle, its opcode name and its operands with meaning.
  Widget _instructionList(ThemeData theme, RenderBufferView open) {
    final stack = open.stack!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionLabel('Instructions'),
        const SizedBox(height: Spacing.xs),
        Text(
          '${stack.instructions.length} instruction(s), execution order '
          '(ascending handle). Each operand is one word; tap one to change it.',
          style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
        ),
        const SizedBox(height: Spacing.md),
        for (final instruction in stack.table) ...[
          _instructionCard(theme, instruction),
          const SizedBox(height: Spacing.sm),
        ],
        _pushButton(theme),
      ],
    );
  }

  Widget _instructionCard(ThemeData theme, RenderInstruction instruction) {
    return InfoCard(
      title: 'handle ${instruction.handle} · ${instruction.op.name}',
      children: [
        Padding(
          padding: Insets.cardBody,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: Spacing.md,
                runSpacing: Spacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'byte ${instruction.offset}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kTextMuted,
                    ),
                  ),
                  Text(
                    '0x${instruction.op.code.toRadixString(16).padLeft(2, '0')}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kTextMuted,
                    ),
                  ),
                  Text(
                    '${instruction.words.length} operand word(s)',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kTextMuted,
                    ),
                  ),
                  TextButton(
                    key: ValueKey('pull-${instruction.handle}'),
                    onPressed: _busy
                        ? null
                        : () => _pull(instruction.handle),
                    child: const Text('Pull'),
                  ),
                ],
              ),
              if (instruction.operands.isEmpty)
                Text(
                  'no operands',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: kTextMuted,
                  ),
                ),
              for (var word = 0; word < instruction.operands.length; word++)
                _operandRow(theme, instruction, word),
            ],
          ),
        ),
      ],
    );
  }

  Widget _operandRow(
    ThemeData theme,
    RenderInstruction instruction,
    int word,
  ) {
    final operand = instruction.operands[word];
    return InkWell(
      key: ValueKey('operand-${instruction.handle}-$word'),
      onTap: _busy ? null : () => _editWord(instruction, word),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
        child: Wrap(
          spacing: Spacing.sm,
          runSpacing: Spacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              operand.label,
              style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
            ),
            if (operand.colour != null) _swatch(operand.colour!),
            Text(operand.text, style: theme.textTheme.bodyMedium),
            Text(
              'word ${word + 1}',
              style: theme.textTheme.bodySmall?.copyWith(
                color: kTextDisabled,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// A colour operand's swatch: the one place the operand's own bits are painted.
  Widget _swatch(int colour) {
    return Container(
      width: IconSize.sm,
      height: IconSize.sm,
      decoration: BoxDecoration(
        color: Color(renderColourArgb(colour)),
        border: Border.all(color: kLine),
        borderRadius: Radii.tag,
      ),
    );
  }

  Widget _pushButton(ThemeData theme) {
    return Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        key: const ValueKey('render-push'),
        onPressed: _busy ? null : _push,
        icon: const Icon(Icons.add),
        label: const Text('Push an instruction'),
      ),
    );
  }

  // ---- a control's word --------------------------------------------------------------------

  /// The card a script's own write reaches: one word, named by its handle.
  ///
  /// A script's render opcodes (`0x9000-0x9300`) write exactly this - a buffer index, an offset
  /// and four bytes - so a value written here is the value the script writes, at the address the
  /// instruction carries. That identity is why the page shows the word by handle instead of
  /// inventing a control name for it.
  Widget _controlSection(ThemeData theme, RenderBufferView open) {
    return InfoCard(
      title: 'A control\'s word',
      children: [
        Padding(
          padding: Insets.cardBody,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'A word by handle and index - the same operation a script '
                'performs, so a Sway control and this page write the same '
                'instruction.',
                style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
              ),
              const SizedBox(height: Spacing.md),
              _ControlWordForm(
                key: ValueKey('render-control-${open.index}'),
                stack: open.stack!,
                enabled: !_busy,
                onWrite: (instruction, word, value) =>
                    _writeWord(instruction, word, value),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---- the compound preview ----------------------------------------------------------------

  Widget _previewSection(ThemeData theme, RenderBufferView open) {
    final preview = _model.preview;
    final displays = _model.displaysFor(open.index);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionLabel('Displays'),
        const SizedBox(height: Spacing.xs),
        if (displays.isEmpty || preview == null || preview.unnamed)
          Text(
            'No display names buffer ${open.index}, so nothing draws it.',
            style: theme.textTheme.bodyMedium?.copyWith(color: kTextMuted),
          )
        else ...[
          Text(
            'One picture: every display that names buffer ${open.index}, its '
            'pixels placed by its own Offset.',
            style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
          const SizedBox(height: Spacing.sm),
          CompoundRenderPreview(preview: preview),
          const SizedBox(height: Spacing.sm),
          for (final panel in preview.panels)
            _legendRow(
              theme,
              '${panel.display.name} · ${panel.width}x${panel.height} · '
              'Offset ${panel.placementText}',
              panel.drew ? 'drew' : 'drew nothing',
              kTextSecondary,
            ),
          if (preview.refusals.isNotEmpty)
            _report(theme, 'Refused displays', preview.refusals)
          else
            const SizedBox.shrink(),
          if (preview.overlaps.isNotEmpty)
            _report(
              theme,
              'Overlapping placements (later block on top)',
              preview.overlaps,
              colour: kWarning,
            ),
        ],
      ],
    );
  }

  Widget _legendRow(
    ThemeData theme,
    String left,
    String right,
    Color colour,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.xs),
      child: Wrap(
        spacing: Spacing.sm,
        runSpacing: Spacing.xs,
        children: [
          Text(left, style: theme.textTheme.bodySmall),
          Text(
            right,
            style: theme.textTheme.bodySmall?.copyWith(color: colour),
          ),
        ],
      ),
    );
  }

  Widget _report(
    ThemeData theme,
    String title,
    List<String> lines, {
    Color colour = kError,
  }) {
    return InfoCard(
      title: title,
      children: [
        Padding(
          padding: Insets.cardBody,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final line in lines)
                Padding(
                  padding: const EdgeInsets.only(bottom: Spacing.xs),
                  child: SelectableText(
                    line,
                    style: theme.textTheme.bodySmall?.copyWith(color: colour),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // ---- actions -----------------------------------------------------------------------------

  Future<void> _writeWord(
    RenderInstruction instruction,
    int word,
    int value,
  ) async {
    setState(() => _busy = true);
    final reply = await _model.writeWord(instruction, word, value);
    if (!mounted) return;
    setState(() => _busy = false);
    if (reply != null && !reply.carriedOut) {
      showNotice(_model.notice ?? 'The write was not carried out');
    }
  }

  Future<void> _editWord(
    RenderInstruction instruction,
    int word,
  ) async {
    final operand = instruction.operands[word];
    final controller = TextEditingController(text: operand.text);
    final value = await showTamuDialog<int>(
      context,
      title: '${instruction.op.name} · ${operand.label}',
      body: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Word ${word + 1} of ${instruction.words.length}, at byte '
              '${instruction.wordOffset(word)}. One write, applied as a whole.',
            ),
            const SizedBox(height: Spacing.md),
            TextField(
              key: const ValueKey('render-word-field'),
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Value',
                helperText: _operandHint(operand),
                helperMaxLines: 2,
              ),
            ),
          ],
        ),
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context, null),
        onConfirm: () => Navigator.pop(
          context,
          parseRenderOperand(operand, controller.text),
        ),
        confirmLabel: 'Write word',
      ),
    );
    if (value == null || !mounted) return;
    await _writeWord(instruction, word, value);
  }

  Future<void> _push() async {
    final stack = _model.open?.stack;
    if (stack == null) return;
    final result = await showTamuDialog<_PushRequest>(
      context,
      title: 'Push an instruction',
      body: _PushForm(stack: stack),
      actions: const [],
    );
    if (result == null || !mounted) return;
    setState(() => _busy = true);
    final reply = await _model.push(
      behind: result.behind,
      op: result.op,
      words: result.words,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (reply != null && !reply.carriedOut) {
      showNotice(_model.notice ?? 'The push was not carried out');
    }
  }

  Future<void> _pull(int handle) async {
    setState(() => _busy = true);
    final reply = await _model.pull(handle);
    if (!mounted) return;
    setState(() => _busy = false);
    if (reply != null && !reply.carriedOut) {
      showNotice(_model.notice ?? 'The instruction was not pulled');
    }
  }
}

/// One word of a stack, read and written by its handle - the shape a script's render opcodes use.
class _ControlWordForm extends StatefulWidget {
  const _ControlWordForm({
    super.key,
    required this.stack,
    required this.enabled,
    required this.onWrite,
  });

  final RenderStack stack;
  final bool enabled;
  final Future<void> Function(RenderInstruction instruction, int word, int value)
  onWrite;

  @override
  State<_ControlWordForm> createState() => _ControlWordFormState();
}

class _ControlWordFormState extends State<_ControlWordForm> {
  int _handle = 0;
  int _word = 0;
  late final TextEditingController _value = TextEditingController();

  RenderInstruction? get _instruction {
    final table = widget.stack.table;
    if (table.isEmpty) return null;
    for (final instruction in table) {
      if (instruction.handle == _handle) return instruction;
    }
    return table.first;
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final instruction = _instruction;
    if (instruction == null) {
      return Text(
        'The buffer carries no instruction, so it has no word to write.',
        style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
      );
    }
    final handle = instruction.handle;
    final word = _word < instruction.words.length ? _word : 0;
    final operand = instruction.operands.isEmpty
        ? null
        : instruction.operands[word];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: Spacing.md,
          runSpacing: Spacing.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('handle', style: theme.textTheme.bodySmall),
            DropdownButton<int>(
              key: const ValueKey('render-control-handle'),
              value: handle,
              items: [
                for (final entry in widget.stack.table)
                  DropdownMenuItem(
                    value: entry.handle,
                    child: Text('${entry.handle} · ${entry.op.name}'),
                  ),
              ],
              onChanged: widget.enabled
                  ? (value) => setState(() {
                      _handle = value ?? handle;
                      _word = 0;
                    })
                  : null,
            ),
            Text('word', style: theme.textTheme.bodySmall),
            DropdownButton<int>(
              key: const ValueKey('render-control-word'),
              value: word,
              items: [
                for (var i = 0; i < instruction.operands.length; i++)
                  DropdownMenuItem(
                    value: i,
                    child: Text(
                      '${instruction.operands[i].label} = '
                      '${instruction.operands[i].text}',
                    ),
                  ),
              ],
              onChanged: widget.enabled && instruction.operands.isNotEmpty
                  ? (value) => setState(() => _word = value ?? 0)
                  : null,
            ),
          ],
        ),
        const SizedBox(height: Spacing.sm),
        if (operand != null)
          SelectableText(
            '${instruction.op.name} (handle $handle) ${operand.label} is '
            '${operand.text} - word ${word + 1} at byte '
            '${instruction.wordOffset(word)}',
            style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
        const SizedBox(height: Spacing.sm),
        Wrap(
          spacing: Spacing.sm,
          runSpacing: Spacing.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 160,
              child: TextField(
                key: const ValueKey('render-control-value'),
                controller: _value,
                enabled: widget.enabled && operand != null,
                decoration: const InputDecoration(
                  labelText: 'New word',
                  isDense: true,
                ),
              ),
            ),
            FilledButton(
              key: const ValueKey('render-control-write'),
              onPressed: widget.enabled && operand != null
                  ? () async {
                      final value = _parseWord(_value.text);
                      if (value == null) return;
                      await widget.onWrite(instruction, word, value);
                    }
                  : null,
              child: const Text('Write'),
            ),
          ],
        ),
      ],
    );
  }
}

/// The push form: choose the opcode, then its operands, then the handle to go behind.
class _PushForm extends StatefulWidget {
  const _PushForm({required this.stack});

  final RenderStack stack;

  @override
  State<_PushForm> createState() => _PushFormState();
}

class _PushFormState extends State<_PushForm> {
  RenderOp _op = RenderOp.nop;
  final TextEditingController _words = TextEditingController();
  final TextEditingController _behindField = TextEditingController(text: '0');

  @override
  void dispose() {
    _words.dispose();
    _behindField.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final stated = _op.words;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'The device assigns the new handle and answers it; `behind 0` '
            'places the instruction first.',
            style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
          const SizedBox(height: Spacing.md),
          DropdownButton<RenderOp>(
            key: const ValueKey('render-push-op'),
            value: _op,
            isExpanded: true,
            items: [
              for (final op in RenderOp.values)
                DropdownMenuItem(value: op, child: Text(op.name)),
            ],
            onChanged: (value) => setState(() => _op = value ?? _op),
          ),
          const SizedBox(height: Spacing.sm),
          TextField(
            key: const ValueKey('render-push-words'),
            controller: _words,
            decoration: InputDecoration(
              labelText: 'Operand words',
              helperText: stated == null
                  ? 'Comma-separated; the count is the instruction\'s own'
                  : '$stated word(s): comma-separated, decimal or 0x hex',
              helperMaxLines: 2,
            ),
          ),
          const SizedBox(height: Spacing.sm),
          TextField(
            key: const ValueKey('render-push-behind'),
            controller: _behindField,
            decoration: const InputDecoration(
              labelText: 'Behind handle (0 places it first)',
              isDense: true,
            ),
          ),
          const SizedBox(height: Spacing.md),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              key: const ValueKey('render-push-confirm'),
              onPressed: () => Navigator.pop(
                context,
                _PushRequest(
                  behind: int.tryParse(_behindField.text.trim()) ?? 0,
                  op: _op,
                  words: _parseWords(_words.text),
                ),
              ),
              child: const Text('Push'),
            ),
          ),
        ],
      ),
    );
  }
}

/// What the push form answers: the opcode, its operands, and the handle to go behind.
class _PushRequest {
  final int behind;
  final RenderOp op;
  final List<int> words;

  const _PushRequest({
    required this.behind,
    required this.op,
    required this.words,
  });
}

/// One word from a text field: decimal, or `0x` hex, as an unsigned 32-bit word.
int? _parseWord(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  final negative = trimmed.startsWith('-');
  final body = negative ? trimmed.substring(1) : trimmed;
  final value = body.toLowerCase().startsWith('0x')
      ? int.tryParse(body.substring(2), radix: 16)
      : int.tryParse(body);
  if (value == null) return null;
  final signed = negative ? -value : value;
  return signed & 0xFFFFFFFF;
}

/// A new value for [operand], written as the operand READS - a mode by its word, a colour by its
/// four channels, a cell by its coordinates, a distance in cells - and turned into the word the
/// device carries.
///
/// This is the page's half of "the same operation a script performs": a person types what the
/// listing shows, and what leaves is one 32-bit word at one offset. A raw `0x` word is accepted
/// everywhere, because an operand's own scale is the doc's statement and never a fence.
int? parseRenderOperand(RenderOperand operand, String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('0x')) {
    final raw = int.tryParse(lower.substring(2), radix: 16);
    return raw == null ? null : raw & 0xFFFFFFFF;
  }
  switch (operand.kind) {
    case RenderOperandKind.maskMode:
      for (var mode = 0; mode < RenderMaskMode.names.length; mode++) {
        if (RenderMaskMode.names[mode].toLowerCase() == lower) return mode;
      }
      final mode = int.tryParse(trimmed);
      return mode != null && mode >= 0 && mode <= 5 ? mode : null;
    case RenderOperandKind.colour:
      final parts = trimmed.split(',');
      if (parts.length == 4) {
        final channels = [for (final part in parts) int.tryParse(part.trim())];
        if (channels.any((channel) => channel == null)) return null;
        return renderColourWord(
          channels[0]!,
          channels[1]!,
          channels[2]!,
          channels[3]!,
        );
      }
      return _parseWord(trimmed);
    case RenderOperandKind.cell:
      final body = trimmed.replaceAll('(', '').replaceAll(')', '');
      final parts = body.split(',');
      if (parts.length == 2) {
        final column = int.tryParse(parts[0].trim());
        final row = int.tryParse(parts[1].trim());
        if (column == null || row == null) return null;
        if (column < 0 || column > 255 || row < 0 || row > 255) return null;
        return ((row & 0xFF) << 8) | (column & 0xFF);
      }
      return _parseWord(trimmed);
    case RenderOperandKind.cells:
    case RenderOperandKind.distance:
    case RenderOperandKind.matrixCell:
    case RenderOperandKind.threshold:
      final value = double.tryParse(trimmed);
      return value == null ? null : (value * 65536).round() & 0xFFFFFFFF;
    case RenderOperandKind.word:
      return _parseWord(trimmed);
  }
}

/// What an operand's own value looks like, as its edit field's hint.
String _operandHint(RenderOperand operand) => switch (operand.kind) {
  RenderOperandKind.maskMode =>
    'One of Replace, Add, Cut, Xor, Intersect, Invert.',
  RenderOperandKind.colour =>
    'Four channels R, G, B, A (0-255), or one 0x word.',
  RenderOperandKind.cell => 'A cell as (column, row).',
  RenderOperandKind.cells => 'A width in cells, fractions allowed.',
  RenderOperandKind.distance => 'A distance in cells, fractions allowed.',
  RenderOperandKind.matrixCell => 'A matrix cell, fractions allowed.',
  RenderOperandKind.threshold => 'A threshold on the field\'s 0-255 scale.',
  RenderOperandKind.word => 'A whole number.',
};

/// A colour word from its four channels, packed the way the instruction carries it:
/// `R | G << 8 | B << 16 | A << 24`.
int renderColourWord(int red, int green, int blue, int alpha) =>
    (red & 0xFF) |
    ((green & 0xFF) << 8) |
    ((blue & 0xFF) << 16) |
    ((alpha & 0xFF) << 24);

List<int> _parseWords(String text) => [
  for (final part in text.split(','))
    if (_parseWord(part) != null) _parseWord(part)!,
];

/// The compound picture: one image, every display's pixels placed by its own Offset.
class CompoundRenderPreview extends StatelessWidget {
  const CompoundRenderPreview({super.key, required this.preview});

  final RenderPreview preview;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        // The picture keeps the compound canvas's own aspect ratio and takes whatever width the
        // page has, so a 360-pixel column shows the same picture as an 800-pixel one - the
        // structural rule is "one image, scaled to the width it is given", never a fixed size.
        final width = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : preview.width * 8.0;
        final height = preview.height == 0
            ? width
            : width * preview.height / preview.width;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: width,
              height: height,
              decoration: BoxDecoration(
                color: Colors.black,
                border: Border.all(color: kLine),
              ),
              child: CustomPaint(
                key: const ValueKey('render-preview'),
                painter: _RenderPreviewPainter(preview),
                size: Size(width, height),
              ),
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              '${preview.sizeText} cells · ${preview.panels.length} display(s)',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: kTextMuted),
            ),
          ],
        );
      },
    );
  }
}

/// Paints the compound picture: one rectangle per cell, so a rotated placement reads as rotated.
class _RenderPreviewPainter extends CustomPainter {
  _RenderPreviewPainter(this.preview);

  final RenderPreview preview;

  @override
  void paint(Canvas canvas, Size size) {
    if (preview.width == 0 || preview.height == 0) return;
    final cellWidth = size.width / preview.width;
    final cellHeight = size.height / preview.height;
    final paint = Paint()..style = PaintingStyle.fill;
    for (var y = 0; y < preview.height; y++) {
      for (var x = 0; x < preview.width; x++) {
        final at = (y * preview.width + x) * 4;
        final alpha = preview.rgba[at + 3];
        if (alpha == 0) continue;
        paint.color = Color.fromARGB(
          alpha,
          preview.rgba[at],
          preview.rgba[at + 1],
          preview.rgba[at + 2],
        );
        canvas.drawRect(
          Rect.fromLTWH(
            x * cellWidth,
            y * cellHeight,
            cellWidth + 0.5,
            cellHeight + 0.5,
          ),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_RenderPreviewPainter oldDelegate) =>
      oldDelegate.preview != preview;
}
