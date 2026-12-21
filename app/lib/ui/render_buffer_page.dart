/// One render buffer's page: its stack as a vertical column of compact, wide instruction entries,
/// each carrying its own operations on the right, and the compound preview of every display that
/// draws the buffer placed beside the stack on a wide screen and in a toggleable upper portion on
/// a tall one (`Docs/Services/Render.md`, `Docs/Modules and Blocks/LED Display.md`).
///
/// The page is a reader of one buffer. Every refusal is the device's own sentence: a handle that
/// does not exist reads `refused: handle 999 does not exist in buffer 0`, never "failed".
library;

import 'package:material_ui/material_ui.dart';

import '../core/notice.dart';
import '../core/render_preview.dart';
import '../core/render_stack.dart';
import 'dialogs.dart';
import 'render_buffer_layout.dart';
import 'render_stack_model.dart';
import 'theme.dart';
import 'widgets.dart';

/// The stack page of one render buffer, pushed from the buffers list.
class RenderBufferPage extends StatefulWidget {
  const RenderBufferPage({
    super.key,
    required this.model,
    required this.index,
    this.deviceName = 'Device',
  });

  /// The buffers page's model: the displays it already read, and the buffer this page opens.
  final RenderStackModel model;

  /// The buffer's index, the number a display block names.
  final int index;

  /// The device's display name.
  final String deviceName;

  @override
  State<RenderBufferPage> createState() => _RenderBufferPageState();
}

class _RenderBufferPageState extends State<RenderBufferPage>
    with AutoRefreshMixin<RenderBufferPage> {
  RenderStackModel get _model => widget.model;

  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  @override
  Future<void> onAutoRefresh() async {
    if (_loading || _busy) return;
    await _open();
  }

  Future<void> _open() async {
    setState(() {
      _loading = true;
      _busy = true;
    });
    await _model.openBuffer(widget.index);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _busy = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final open = _model.open;
    final shown = open != null && open.index == widget.index ? open : null;
    // Only the first read, when this buffer has nothing on screen yet, draws the full-page
    // loading state; a refresh keeps the stack and the preview and puts the wait in the app bar.
    final firstLoad = _loading && shown == null;
    return TamuPage(
      title: 'Buffer ${widget.index}',
      auto: this,
      onRefresh: _open,
      refreshing: _loading,
      state: firstLoad ? StateKind.loading : null,
      stateMessage: firstLoad ? 'Reading buffer ${widget.index}' : null,
      actions: [
        IconButton(
          key: const ValueKey('render-save'),
          tooltip: shown == null
              ? 'Save the buffer'
              : 'Save buffer ${shown.index} to ${shown.fileName}',
          icon: const Icon(Icons.save_outlined),
          onPressed: shown == null || _busy ? null : () => _saveLoad(save: true),
        ),
        IconButton(
          key: const ValueKey('render-load'),
          tooltip: shown == null
              ? 'Load the buffer'
              : 'Load ${shown.fileName} over buffer ${shown.index}',
          icon: const Icon(Icons.file_download_outlined),
          onPressed: shown == null || _busy ? null : () => _saveLoad(save: false),
        ),
      ],
      child: shown == null
          ? null
          : RenderBufferLayout(
              stack: _stackPane(context, shown),
              preview: _previewPane(context, shown),
            ),
    );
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

  // ---- the stack pane -----------------------------------------------------------------------

  Widget _stackPane(BuildContext context, RenderBufferView open) {
    final theme = Theme.of(context);
    final stack = open.stack;
    return ListView(
      padding: Insets.page,
      children: [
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
              key: const ValueKey('render-notice'),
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
          const SizedBox(height: Spacing.sm),
          const SectionLabel('Instructions'),
          const SizedBox(height: Spacing.xs),
          Text(
            '${stack!.instructions.length} instruction(s), execution order '
            '(ascending handle). Each operand is one word; tap one to change it.',
            style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
          const SizedBox(height: Spacing.md),
          if (stack.table.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: Spacing.md),
              child: Text(
                'The buffer holds no instruction.',
                style: theme.textTheme.bodyMedium?.copyWith(color: kTextMuted),
              ),
            ),
          for (final instruction in stack.table) ...[
            _instructionEntry(theme, instruction),
            const SizedBox(height: Spacing.sm),
          ],
          if (stack.table.isEmpty) _emptyPushButton(theme),
        ],
      ],
    );
  }

  /// One instruction as a compact, wide entry: handle, opcode and operands on the left, the
  /// instruction's own operations on the right.
  Widget _instructionEntry(ThemeData theme, RenderInstruction instruction) {
    return Card(
      key: ValueKey('instruction-${instruction.handle}'),
      color: kSurfaceAlt,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.lg,
          vertical: Spacing.sm,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${instruction.op.name} · handle ${instruction.handle}',
                    style: theme.textTheme.titleSmall,
                  ),
                  const SizedBox(height: Spacing.hairline),
                  Text(
                    'byte ${instruction.offset} · opcode '
                    '0x${instruction.op.code.toRadixString(16).padLeft(2, '0')}'
                    ' · ${instruction.words.length} '
                    '${instruction.words.length == 1 ? 'word' : 'words'}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kTextMuted,
                    ),
                  ),
                  const SizedBox(height: Spacing.xs),
                  if (instruction.operands.isEmpty)
                    Text(
                      'no operands',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: kTextMuted,
                      ),
                    )
                  else if (instruction.op == RenderOp.transform)
                    _transformOperands(theme, instruction)
                  else
                    Wrap(
                      spacing: Spacing.sm,
                      runSpacing: Spacing.xs,
                      children: [
                        for (
                          var word = 0;
                          word < instruction.operands.length;
                          word++
                        )
                          _operandField(theme, instruction, word),
                      ],
                    ),
                ],
              ),
            ),
            const SizedBox(width: Spacing.sm),
            _entryActions(instruction),
          ],
        ),
      ),
    );
  }

  /// The Transform's six words as its 2x3 matrix: two rows of three cells.
  Widget _transformOperands(ThemeData theme, RenderInstruction instruction) {
    Widget row(int first, int index) => Wrap(
      key: ValueKey('matrix-${instruction.handle}-$index'),
      spacing: Spacing.sm,
      runSpacing: Spacing.xs,
      children: [
        for (var word = first; word < first + 3; word++)
          if (word < instruction.operands.length)
            _operandField(theme, instruction, word),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        row(0, 0),
        if (instruction.operands.length > 3) ...[
          const SizedBox(height: Spacing.xs),
          row(3, 1),
        ],
      ],
    );
  }

  /// One operand as a name/value pair: the name muted and small above the value, tapped to edit
  /// that word. The word index stays out of the entry - it belongs to the edit dialog.
  Widget _operandField(
    ThemeData theme,
    RenderInstruction instruction,
    int word,
  ) {
    final operand = instruction.operands[word];
    return InkWell(
      key: ValueKey('operand-${instruction.handle}-$word'),
      borderRadius: Radii.tag,
      onTap: _busy ? null : () => _editWord(instruction, word),
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.sm,
          vertical: Spacing.hairline,
        ),
        decoration: BoxDecoration(
          color: kSubtleTint,
          borderRadius: Radii.tag,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              operand.label,
              style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (operand.colour != null) ...[
                  _swatch(operand.colour!),
                  const SizedBox(width: Spacing.xs),
                ],
                Flexible(
                  child: Text(operand.text, style: theme.textTheme.bodyMedium),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// The instruction's own operations, on the right side of its entry: edit an operand word,
  /// push behind this handle, pull this instruction.
  Widget _entryActions(RenderInstruction instruction) {
    final handle = instruction.handle;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          key: ValueKey('edit-$handle'),
          tooltip: 'Edit a word of handle $handle',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.edit_outlined, size: IconSize.sm),
          onPressed: _busy || instruction.operands.isEmpty
              ? null
              : () => _editWord(instruction, 0),
        ),
        IconButton(
          key: ValueKey('push-$handle'),
          tooltip: 'Push an instruction behind handle $handle',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.add, size: IconSize.sm),
          onPressed: _busy ? null : () => _push(behind: handle),
        ),
        IconButton(
          key: ValueKey('pull-$handle'),
          tooltip: 'Pull handle $handle',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.remove_circle_outline, size: IconSize.sm),
          onPressed: _busy ? null : () => _pull(handle),
        ),
      ],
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

  /// The one push an empty buffer offers: behind handle 0, which places it first.
  Widget _emptyPushButton(ThemeData theme) {
    return Align(
      alignment: Alignment.centerLeft,
      child: FilledButton.icon(
        key: const ValueKey('render-push'),
        onPressed: _busy ? null : () => _push(behind: 0),
        icon: const Icon(Icons.add),
        label: const Text('Push an instruction'),
      ),
    );
  }

  // ---- the preview pane ---------------------------------------------------------------------

  Widget _previewPane(BuildContext context, RenderBufferView open) {
    final theme = Theme.of(context);
    final preview = _model.preview;
    final displays = _model.displaysFor(open.index);
    if (displays.isEmpty || preview == null || preview.unnamed) {
      return Text(
        'No display names buffer ${open.index}, so nothing draws it.',
        style: theme.textTheme.bodyMedium?.copyWith(color: kTextMuted),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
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

  // ---- actions ------------------------------------------------------------------------------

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
    if (instruction.operands.isEmpty) return;
    final picked = await showTamuDialog<({int word, int value})>(
      context,
      title: '${instruction.op.name} · handle ${instruction.handle}',
      body: _WordEditForm(instruction: instruction, initialWord: word),
      actions: const [],
    );
    if (picked == null || !mounted) return;
    await _writeWord(instruction, picked.word, picked.value);
  }

  Future<void> _push({required int behind}) async {
    final stack = _model.open?.stack;
    if (stack == null) return;
    final result = await showTamuDialog<_PushRequest>(
      context,
      title: 'Push an instruction behind handle $behind',
      body: _PushForm(stack: stack, initialBehind: behind),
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

/// The word-edit form: choose which operand word of this instruction, type the value it reads as,
/// and write that one word - the same operation a script's render opcodes perform.
class _WordEditForm extends StatefulWidget {
  const _WordEditForm({required this.instruction, required this.initialWord});

  final RenderInstruction instruction;
  final int initialWord;

  @override
  State<_WordEditForm> createState() => _WordEditFormState();
}

class _WordEditFormState extends State<_WordEditForm> {
  late int _word;
  late final TextEditingController _value;

  @override
  void initState() {
    super.initState();
    final count = widget.instruction.operands.length;
    _word = widget.initialWord.clamp(0, count == 0 ? 0 : count - 1);
    _value = TextEditingController(
      text: count == 0 ? '' : widget.instruction.operands[_word].text,
    );
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _pick(int word) {
    setState(() {
      _word = word;
      _value.text = widget.instruction.operands[word].text;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final instruction = widget.instruction;
    final operand = instruction.operands[_word];
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${operand.label} - word $_word of ${instruction.words.length}, '
            'at byte ${instruction.wordOffset(_word)}. One write, applied as '
            'a whole.',
          ),
          if (instruction.operands.length > 1) ...[
            const SizedBox(height: Spacing.md),
            DropdownButton<int>(
              key: const ValueKey('render-word-pick'),
              value: _word,
              isExpanded: true,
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
              onChanged: (value) => _pick(value ?? _word),
            ),
          ],
          const SizedBox(height: Spacing.md),
          TextField(
            key: const ValueKey('render-word-field'),
            controller: _value,
            autofocus: true,
            decoration: InputDecoration(
              labelText: operand.label,
              helperText: _operandHint(operand),
              helperMaxLines: 2,
            ),
          ),
          const SizedBox(height: Spacing.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              const SizedBox(width: Spacing.sm),
              FilledButton(
                onPressed: () {
                  final value = parseRenderOperand(operand, _value.text);
                  if (value == null) return;
                  Navigator.pop(context, (word: _word, value: value));
                },
                child: const Text('Write word'),
              ),
            ],
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            'A script writes the same word with `@r<index>.<handle>.<word>`.',
            style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
        ],
      ),
    );
  }
}

/// The push form: choose the opcode, then its operands, then the handle to go behind.
class _PushForm extends StatefulWidget {
  const _PushForm({required this.stack, this.initialBehind = 0});

  final RenderStack stack;
  final int initialBehind;

  @override
  State<_PushForm> createState() => _PushFormState();
}

class _PushFormState extends State<_PushForm> {
  RenderOp _op = RenderOp.nop;
  final TextEditingController _words = TextEditingController();
  late final TextEditingController _behindField = TextEditingController(
    text: '${widget.initialBehind}',
  );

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
        // pane has, so a 360-pixel column shows the same picture as an 800-pixel one - the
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
