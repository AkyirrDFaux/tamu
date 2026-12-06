/// The `.DI` controls page: the controls a device's `.DI` file describes over its dynamic blocks.
///
/// This replaces the old script input UI. A control here is bound to one dynamic block value, and
/// editing it writes that value's register address directly (Register CID 3) - there is no script
/// input row, no copy and no script involved. The file itself is described in `core/di_file.dart`;
/// this page reads it, checks it against the live device and draws only the records that matched.
library;

import 'package:flutter/material.dart';

import '../core/connection.dart';
import '../core/di_file.dart';
import '../core/notice.dart';
import '../core/register_client.dart';
import '../core/script_file.dart' show ScriptUiType;
import '../core/storage_client.dart' show StorageClient;
import '../core/types.dart';
import 'formatters.dart';
import 'theme.dart';
import 'viewer_kit.dart';
import 'widgets.dart';

/// The device's `.DI` controls.
class DiControlsPage extends StatefulWidget {
  final int deviceId;

  /// Test seam: the page only reads on a live link, which a widget test cannot make. Defaults to
  /// the app's connection.
  final bool Function()? isConnected;

  /// Test seam: how the page builds its register client.
  final RegisterClient Function(int deviceId)? clientFactory;

  /// Test seam: how the page builds its storage client.
  final StorageClient Function(int deviceId)? storageFactory;

  const DiControlsPage({
    super.key,
    required this.deviceId,
    this.isConnected,
    this.clientFactory,
    this.storageFactory,
  });

  @override
  State<DiControlsPage> createState() => _DiControlsPageState();
}

class _DiControlsPageState extends State<DiControlsPage> {
  late final RegisterClient _client =
      (widget.clientFactory ??
          (int id) => RegisterClient(
            deviceId: id,
            readAttempts: RegisterClient.snapshotReadAttempts,
          ))(widget.deviceId);
  late final StorageClient _storage =
      (widget.storageFactory ?? (int id) => StorageClient(deviceId: id))(
        widget.deviceId,
      );

  bool _loading = true;
  String? _error;
  bool _absent = false;
  int _size = 0;
  DiFile _file = DiFile.empty;
  DiPlan _plan = const DiPlan(<DiControl>[], <DiRefusal>[]);
  List<DiDeviceBlock> _blocks = const <DiDeviceBlock>[];
  final Map<int, DiLiveValue> _values = <int, DiLiveValue>{};

  /// Value keys with a write in flight, so a control cannot send two.
  final Set<int> _writing = <int>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  bool get _connected =>
      widget.isConnected?.call() ?? ConnectionManager.instance.isConnected;

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _absent = false;
    });
    if (!_connected) {
      setState(() {
        _loading = false;
        _error = 'There is no link to the device.';
      });
      return;
    }

    final read = await _storage.readFileWhole(diFileName);
    if (!mounted) return;
    if (read.absent) {
      setState(() {
        _loading = false;
        _absent = true;
        _size = 0;
        _file = DiFile.empty;
        _plan = const DiPlan(<DiControl>[], <DiRefusal>[]);
        _blocks = const <DiDeviceBlock>[];
        _values.clear();
      });
      return;
    }
    if (!read.ok) {
      setState(() {
        _loading = false;
        _error =
            read.detail ??
            'The .DI file could not be read (${read.fault?.label ?? 'no answer'}).';
      });
      return;
    }

    final bytes = read.bytes!;
    final file = DiFile.decode(bytes);
    // Only the blocks the file addresses are read: each record names its own block and value.
    final byId = <int, DynBlock>{};
    final blocks = <DiDeviceBlock>[];
    for (final record in file.records) {
      if (record.blockId > diMaxBlockId || byId.containsKey(record.blockId)) {
        continue;
      }
      final meta = await _client.readDynamicBlockMeta(record.blockId);
      if (!mounted) return;
      if (meta == null) continue;
      byId[record.blockId] = meta;
      blocks.add(
        DiDeviceBlock(
          index: record.blockId,
          type: meta.meta.type,
          name: meta.name,
          meta: meta.meta,
        ),
      );
    }
    // One read per distinct value, so a block with several controls costs one read each.
    final values = <int, DiLiveValue>{};
    for (final record in file.records) {
      final block = byId[record.blockId];
      if (block == null) continue;
      final key = diValueKey(record.blockId, record.field, record.key);
      if (values.containsKey(key)) continue;
      final row = await _client.readDynamicField(
        block,
        record.field,
        record.key,
      );
      if (!mounted) return;
      if (row != null) {
        values[key] = DiLiveValue(meta: row.meta, value: row.value);
      }
    }

    setState(() {
      _loading = false;
      _absent = false;
      _size = bytes.length;
      _file = file;
      _blocks = blocks;
      _values
        ..clear()
        ..addAll(values);
      _plan = planDi(file, blocks: blocks, values: _values);
    });
  }

  /// Writes one value straight to its register address, then reads the row back so the display
  /// shows what the device holds rather than what was sent.
  Future<bool> _write(DiControl control, List<int> bytes) async {
    final key = diValueKey(
      control.record.blockId,
      control.record.field,
      control.record.key,
    );
    if (_writing.contains(key)) return false;
    setState(() => _writing.add(key));
    final block = DynBlock(
      index: control.block.index,
      meta: control.block.meta,
      name: control.block.name,
    );
    final echoed = await _client.writeDynamicEntry(
      block,
      control.record.field,
      control.record.key,
      control.live.meta,
      bytes,
    );
    DiLiveValue? readBack;
    if (echoed != null) {
      final row = await _client.readDynamicField(
        block,
        control.record.field,
        control.record.key,
      );
      if (row != null) {
        readBack = DiLiveValue(meta: row.meta, value: row.value);
      }
    }
    if (!mounted) return false;
    setState(() {
      _writing.remove(key);
      if (readBack != null) {
        _values[key] = readBack;
        _plan = planDi(_file, blocks: _blocks, values: _values);
      }
    });
    if (echoed == null) {
      showNotice('Write refused');
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    return TamuPage(
      title: 'Controls',
      onRefresh: _load,
      refreshing: _loading,
      state: _stateKind(),
      stateMessage: _stateMessage(),
      stateDetails: _stateDetails(),
      stateAction: _stateAction(),
      child: _error == null && !_loading && !_absent ? _body(context) : null,
    );
  }

  StateKind? _stateKind() {
    if (_loading) return StateKind.loading;
    if (_error != null) return StateKind.error;
    if (_absent || _file.records.isEmpty && _file.issues.isEmpty) {
      return StateKind.empty;
    }
    return null;
  }

  String? _stateMessage() {
    if (_loading) return 'Reading .DI';
    if (_error != null) return 'The .DI file could not be read';
    if (_absent) return 'No controls';
    if (_file.records.isEmpty && _file.issues.isEmpty) return 'No controls';
    return null;
  }

  String? _stateDetails() {
    if (_error != null) return _error;
    if (_absent) {
      return 'This device has no .DI file. Nothing is wrong - a device without one '
          'defines no controls.';
    }
    if (_file.records.isEmpty && _file.issues.isEmpty) {
      return 'The .DI file holds no records, so there are no controls to draw.';
    }
    return null;
  }

  Widget? _stateAction() =>
      _error == null ? null : FilledButton(onPressed: _load, child: const Text('Try again'));

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    final reports = <String>[
      for (final issue in _file.issues) issue.text,
      for (final refusal in _plan.refusals) refusal.text,
    ];
    return ListView(
      padding: Insets.page,
      children: [
        Wrap(
          spacing: Spacing.sm,
          runSpacing: Spacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const SectionLabel('.DI'),
            Text(
              '$_size bytes - ${_file.records.length} record(s) - '
              '${_plan.controls.length} control(s)',
              style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
            ),
          ],
        ),
        const SizedBox(height: Spacing.md),
        if (_plan.controls.isNotEmpty)
          InfoCard(
            title: 'Controls',
            children: [
              for (var i = 0; i < _plan.controls.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                _controlTile(_plan.controls[i]),
              ],
            ],
          ),
        if (_plan.controls.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: Spacing.lg),
            child: Text(
              'No record in this file matched the device, so no control is drawn.',
              style: theme.textTheme.bodyMedium?.copyWith(color: kTextMuted),
            ),
          ),
        if (reports.isNotEmpty) ...[
          const SizedBox(height: Spacing.lg),
          InfoCard(
            title: 'Refused records (${reports.length})',
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  Spacing.lg,
                  Spacing.sm,
                  Spacing.lg,
                  Spacing.md,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final line in reports)
                      Padding(
                        padding: const EdgeInsets.only(bottom: Spacing.xs),
                        child: SelectableText(
                          line,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: kError,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  bool _readOnly(DiControl control) => control.live.meta.readOnly;

  bool _busy(DiControl control) => _writing.contains(
    diValueKey(
      control.record.blockId,
      control.record.field,
      control.record.key,
    ),
  );

  Widget _controlTile(DiControl control) {
    final ro = _readOnly(control);
    switch (control.record.uiType) {
      case ScriptUiType.number:
        return _NumberControl(
          key: ValueKey(control.label),
          control: control,
          enabled: !ro && !_busy(control),
          onWrite: (bytes) => _write(control, bytes),
        );
      case ScriptUiType.slider:
        return _SliderControl(
          key: ValueKey(control.label),
          control: control,
          enabled: !ro && !_busy(control),
          onWrite: (bytes) => _write(control, bytes),
        );
      case ScriptUiType.toggle:
        return SwitchListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.label),
          subtitle: Text(_subtitle(control, ro)),
          value: control.live.value.isNotEmpty && control.live.value.first != 0,
          onChanged: ro || _busy(control)
              ? null
              : (v) => _write(control, [v ? 1 : 0]),
        );
      case ScriptUiType.button:
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.label),
          subtitle: Text(_subtitle(control, ro)),
          trailing: FilledButton(
            onPressed: ro || _busy(control)
                ? null
                : () => _write(control, [1]),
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
          title: Text(control.label),
          subtitle: Text(_subtitle(control, ro)),
          trailing: DropdownButton<int>(
            value: options.isEmpty ? null : index,
            hint: Text(options.isEmpty ? 'no choices' : ''),
            items: [
              for (var i = 0; i < options.length; i++)
                DropdownMenuItem<int>(value: i, child: Text(options[i])),
            ],
            onChanged: ro || _busy(control) || options.isEmpty
                ? null
                : (v) {
                    if (v == null) return;
                    _write(
                      control,
                      intToBytes(v, control.live.meta.size.clamp(1, 4)),
                    );
                  },
          ),
        );
      case ScriptUiType.swatch:
        final argb = diColourValue(control.live.value);
        return ListTile(
          dense: true,
          contentPadding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
          title: Text(control.label),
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
                onTap: ro || _busy(control)
                    ? null
                    : () => _pickColour(control, argb),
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
          title: Text(control.label),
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

  Future<void> _pickColour(DiControl control, int current) async {
    final picked = await showDialog<int>(
      context: context,
      builder: (context) => _ColourDialog(current: current),
    );
    if (picked == null || !mounted) return;
    await _write(control, diColourBytes(picked));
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
                Text(widget.control.label, style: theme.textTheme.bodyMedium),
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
                  widget.control.label,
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
