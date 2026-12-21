/// The `.DI` layer the app draws its controls from: the file read, the plan, the write-back, and the
/// one widget that renders a control.
///
/// This is shared by every place a control appears - the setup's Controls page and a bound
/// script's view - so "one value, one control, whichever view you are in" is one widget over one
/// decoded file, never a second description of the same field.
library;

import 'package:material_ui/material_ui.dart';

import '../core/di_file.dart';
import '../core/register_client.dart';
import '../core/script_file.dart' show ScriptUiType;
import '../core/storage_client.dart';
import '../core/types.dart';
import 'formatters.dart';
import 'theme.dart';
import 'viewer_kit.dart';

/// A device's `.DI` file, checked against the live device: what to draw, what was refused, and the
/// live values a control writes.
class DiControlsModel {
  DiControlsModel({required this.client, required this.storage});

  final RegisterClient client;
  final StorageClient storage;

  DiFile file = DiFile.empty;
  DiPlan plan = const DiPlan(<DiControl>[], <DiRefusal>[]);
  List<DiDeviceBlock> blocks = const <DiDeviceBlock>[];
  Map<int, DiLiveValue> values = <int, DiLiveValue>{};

  /// The file's byte length, for the page's one-line summary.
  int size = 0;

  /// Why a block's `.DN_<hex2>` names were not applied - another table revision, an unreadable
  /// file. A NOTE and not an error: the controls are still drawn, addressed by number, and the
  /// page says the names were not used rather than failing.
  List<String> namingNotes = const <String>[];

  /// True when the device holds no `.DI` file: no controls, and nothing is wrong.
  bool absent = false;

  /// Why the file could not be read at all, or null.
  String? error;

  /// Value keys with a write in flight, so a control cannot send two.
  final Set<int> writing = <int>{};

  /// Reads the file and the values it names. [isConnected] is answered by the caller; this only
  /// performs the reads.
  Future<void> load() async {
    absent = false;
    error = null;
    namingNotes = const <String>[];
    final read = await storage.readFileWhole(diFileName);
    if (read.absent) {
      size = 0;
      file = DiFile.empty;
      plan = const DiPlan(<DiControl>[], <DiRefusal>[]);
      blocks = const <DiDeviceBlock>[];
      values = <int, DiLiveValue>{};
      absent = true;
      return;
    }
    if (!read.ok) {
      error =
          read.detail ??
          'The .DI file could not be read (${read.fault?.label ?? 'no answer'}).';
      return;
    }

    final bytes = read.bytes!;
    final decoded = DiFile.decode(bytes);
    // Only the blocks the file addresses are read: each record names its own block and value. A
    // record whose BlockIndex is not dynamic is refused by the plan without asking the device.
    final byIndex = <int, DynBlock>{};
    final readBlocks = <DiDeviceBlock>[];
    final notes = <String>[];
    for (final record in decoded.records) {
      final index = record.blockIndex;
      if (index == null || byIndex.containsKey(index)) continue;
      final meta = await client.readDynamicBlockMeta(index);
      if (meta == null) continue;
      byIndex[index] = meta;
      // The block's `.DN_<hex2>` file is where a control's NAME is (the register carries none,
      // firmware t_4d44fe39), so the one read that names the block names its rows too. A file for
      // another table revision is a note, never a failure: the row is then drawn by address.
      if (meta.namesFault != null) notes.add(meta.namesFault!);
      readBlocks.add(
        DiDeviceBlock(
          index: index,
          type: meta.meta.type,
          name: meta.name,
          meta: meta.meta,
          names: meta.names,
        ),
      );
    }
    // One read per distinct value, so a block with several controls costs one read each.
    final live = <int, DiLiveValue>{};
    for (final record in decoded.records) {
      final index = record.blockIndex;
      if (index == null) continue;
      final block = byIndex[index];
      if (block == null) continue;
      final key = diValueKey(index, record.field, record.key);
      if (live.containsKey(key)) continue;
      final row = await client.readDynamicField(block, record.field, record.key);
      if (row != null) {
        live[key] = DiLiveValue(meta: row.meta, value: row.value);
      }
    }

    size = bytes.length;
    file = decoded;
    blocks = readBlocks;
    values = live;
    namingNotes = notes;
    plan = planDi(decoded, blocks: readBlocks, values: live);
  }

  /// Writes one value straight to its register address, then reads the row back so a view shows
  /// what the device holds rather than what was sent.
  ///
  /// Answers false when the write was refused; the caller says so. The value key is released even
  /// when the write fails, so the control can be tried again.
  Future<bool> write(DiControl control, List<int> bytes) async {
    final key = diValueKey(
      control.record.blockIndex!,
      control.record.field,
      control.record.key,
    );
    if (writing.contains(key)) return false;
    writing.add(key);
    final block = DynBlock(
      index: control.block.index,
      meta: control.block.meta,
      name: control.block.name,
    );
    final echoed = await client.writeDynamicEntry(
      block,
      control.record.field,
      control.record.key,
      control.live.meta,
      bytes,
    );
    DiLiveValue? readBack;
    if (echoed != null) {
      final row = await client.readDynamicField(
        block,
        control.record.field,
        control.record.key,
      );
      if (row != null) {
        readBack = DiLiveValue(meta: row.meta, value: row.value);
      }
    }
    writing.remove(key);
    if (readBack != null) {
      values[key] = readBack;
      plan = planDi(file, blocks: blocks, values: values);
    }
    return echoed != null;
  }
}

/// One control, drawn and edited: the same widget in the setup's Controls page and in a bound
/// script's view.
class DiControlTile extends StatelessWidget {
  const DiControlTile({
    super.key,
    required this.control,
    required this.onWrite,
  });

  final DiControl control;

  /// Writes the value. The *page* decides whether the control is enabled (a read-only value or a
  /// write in flight); the tile never guesses.
  final Future<bool> Function(List<int> bytes) onWrite;

  bool get _readOnly => control.live.meta.readOnly;

  bool get _enabled => !_readOnly;

  @override
  Widget build(BuildContext context) {
    final ro = _readOnly;
    switch (control.record.uiType) {
      case ScriptUiType.number:
        return _NumberControl(
          key: ValueKey(control.label),
          control: control,
          enabled: _enabled,
          onWrite: onWrite,
        );
      case ScriptUiType.slider:
        return _SliderControl(
          key: ValueKey(control.label),
          control: control,
          enabled: _enabled,
          onWrite: onWrite,
        );
      case ScriptUiType.toggle:
        return SwitchListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.title),
          subtitle: Text(_subtitle(control, ro)),
          value: control.live.value.isNotEmpty && control.live.value.first != 0,
          onChanged: _enabled ? (v) => onWrite([v ? 1 : 0]) : null,
        );
      case ScriptUiType.button:
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.title),
          subtitle: Text(_subtitle(control, ro)),
          trailing: FilledButton(
            onPressed: _enabled ? () => onWrite([1]) : null,
            child: const Text('Press'),
          ),
        );
      case ScriptUiType.dropdown:
        final options = control.record.options;
        final index = diDecodeNumber(
          control.dataType,
          control.live.value,
        ).round().clamp(0, options.isEmpty ? 0 : options.length - 1);
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.title),
          subtitle: Text(_subtitle(control, ro)),
          trailing: DropdownButton<int>(
            value: options.isEmpty ? null : index,
            hint: Text(options.isEmpty ? 'no choices' : ''),
            items: [
              for (var i = 0; i < options.length; i++)
                DropdownMenuItem<int>(value: i, child: Text(options[i])),
            ],
            onChanged: _enabled && options.isNotEmpty
                ? (v) {
                    if (v == null) return;
                    onWrite(
                      intToBytes(v, control.live.meta.size.clamp(1, 4)),
                    );
                  }
                : null,
          ),
        );
      case ScriptUiType.swatch:
        final argb = diColourValue(control.live.value);
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.title),
          subtitle: Text(_subtitle(control, ro)),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '#${argb.toRadixString(16).padLeft(8, '0').toUpperCase()}',
                style: Theme.of(context).textTheme.labelMedium,
              ),
              const SizedBox(width: Spacing.sm),
              InkWell(
                onTap: _enabled
                    ? () => _pickColour(context, argb)
                    : null,
                child: Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: Color(argb),
                    border: Border.all(color: kLine),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
            ],
          ),
        );
      default:
        // `auto` is legal for every type and describes no control: the value is shown, not edited.
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.title),
          subtitle: Text(_subtitle(control, ro)),
          trailing: MonoText(
            formatValue(control.dataType, control.live.value),
            muted: true,
          ),
        );
    }
  }

  String _subtitle(DiControl control, bool readOnly) =>
      '${diControlSummary(control)}${readOnly ? ' - read-only' : ''}';

  Future<void> _pickColour(BuildContext context, int current) async {
    final picked = await showDialog<int>(
      context: context,
      builder: (context) => _ColourDialog(current: current),
    );
    if (picked == null) return;
    await onWrite(diColourBytes(picked));
  }
}

/// The numeric control: a text field that writes the value on submit or focus loss.
class _NumberControl extends StatefulWidget {
  const _NumberControl({
    super.key,
    required this.control,
    required this.enabled,
    required this.onWrite,
  });

  final DiControl control;
  final bool enabled;
  final Future<bool> Function(List<int> bytes) onWrite;

  @override
  State<_NumberControl> createState() => _NumberControlState();
}

class _NumberControlState extends State<_NumberControl> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _reset();
    _focus.addListener(() {
      if (!_focus.hasFocus) _commit();
    });
  }

  @override
  void didUpdateWidget(covariant _NumberControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focus.hasFocus) _reset();
  }

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _reset() {
    final value = diDecodeNumber(
      widget.control.dataType,
      widget.control.live.value,
    );
    _text.text = _numberText(widget.control.dataType, value);
  }

  Future<void> _commit() async {
    final parsed = double.tryParse(_text.text.trim());
    if (parsed == null) {
      _reset();
      return;
    }
    final record = widget.control.record;
    var value = parsed;
    if (record.max > record.min) {
      value = value.clamp(record.min, record.max);
    }
    if (record.step > 0) {
      value = record.min + ((value - record.min) / record.step).round() * record.step;
    }
    _text.text = _numberText(widget.control.dataType, value);
    await widget.onWrite(diEncodeNumber(widget.control.dataType, value));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final record = widget.control.record;
    final limits = record.max > record.min
        ? ' (${_numberText(widget.control.dataType, record.min)} to '
              '${_numberText(widget.control.dataType, record.max)})'
        : '';
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.sm,
        Spacing.lg,
        Spacing.sm,
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.control.title, style: theme.textTheme.bodyMedium),
                Text(
                  '${diControlSummary(widget.control)}$limits',
                  style: theme.textTheme.labelSmall?.copyWith(color: kTextMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: Spacing.md),
          SizedBox(
            width: 110,
            child: TextField(
              controller: _text,
              focusNode: _focus,
              enabled: widget.enabled,
              textAlign: TextAlign.end,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
                signed: true,
              ),
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _commit(),
            ),
          ),
        ],
      ),
    );
  }
}

/// A number as its control shows it: whole numbers without a fraction, `Number` with two decimals.
String _numberText(DataType type, double value) =>
    type == DataType.integer || type == DataType.uint32
    ? value.round().toString()
    : value.toStringAsFixed(2);

/// The slider control: writes on release, and never while the user is dragging.
class _SliderControl extends StatefulWidget {
  const _SliderControl({
    super.key,
    required this.control,
    required this.enabled,
    required this.onWrite,
  });

  final DiControl control;
  final bool enabled;
  final Future<bool> Function(List<int> bytes) onWrite;

  @override
  State<_SliderControl> createState() => _SliderControlState();
}

class _SliderControlState extends State<_SliderControl> {
  double _value = 0;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _SliderControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dragging) _sync();
  }

  void _sync() {
    _value = diDecodeNumber(
      widget.control.dataType,
      widget.control.live.value,
    ).clamp(widget.control.record.min, widget.control.record.max);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final record = widget.control.record;
    final step = record.step > 0 ? record.step : (record.max - record.min) / 100;
    final divisions = ((record.max - record.min) / step).round().clamp(1, 1000);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.sm,
        Spacing.lg,
        Spacing.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.control.title,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              MonoText(
                _numberText(widget.control.dataType, _value),
                muted: true,
              ),
            ],
          ),
          Text(
            diControlSummary(widget.control),
            style: theme.textTheme.labelSmall?.copyWith(color: kTextMuted),
          ),
          Slider(
            value: _value.clamp(record.min, record.max),
            min: record.min,
            max: record.max,
            divisions: divisions,
            onChangeStart: widget.enabled ? (_) => _dragging = true : null,
            onChanged: widget.enabled
                ? (v) => setState(() => _value = v)
                : null,
            onChangeEnd: widget.enabled
                ? (v) {
                    _dragging = false;
                    widget.onWrite(
                      diEncodeNumber(widget.control.dataType, v),
                    );
                  }
                : null,
          ),
        ],
      ),
    );
  }
}

/// A small palette over the value's alpha, so a swatch can be set from a touch screen.
class _ColourDialog extends StatelessWidget {
  const _ColourDialog({required this.current});

  final int current;

  static const List<int> _palette = [
    0xFFFFFFFF, 0xFF000000, 0xFFFF8A1F, 0xFFF44336, 0xFF9C27B0,
    0xFF3F51B5, 0xFF2196F3, 0xFF00BCD4, 0xFF009688, 0xFF4CAF50,
    0xFF8BC34A, 0xFFFFEB3B, 0xFFFFC107, 0xFFFF5722, 0xFF795548,
    0xFF9E9E9E,
  ];

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Pick a colour'),
      content: SizedBox(
        width: 280,
        child: Wrap(
          spacing: Spacing.sm,
          runSpacing: Spacing.sm,
          children: [
            for (final argb in _palette)
              InkWell(
                // A palette entry keeps the value's own alpha.
                onTap: () => Navigator.of(context).pop(
                  (argb & 0x00FFFFFF) | (current & 0xFF000000),
                ),
                child: Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: Color(argb),
                    border: Border.all(color: kLine),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}
