/// The `.DI` controls page: the controls a device's `.DI` file describes over its dynamic blocks.
///
/// This replaces the old script input UI. A control here is bound to one dynamic block value, and
/// editing it writes that value's register address directly (Register CID 3) - there is no script
/// input row, no copy and no script involved. The file is described in `core/di_file.dart`, the
/// read/write model and the control widget are in `di_controls.dart`, and this page is the setup's
/// view of them.
library;

import 'package:material_ui/material_ui.dart';

import '../core/connection.dart';
import '../core/di_file.dart';
import '../core/notice.dart';
import '../core/register_client.dart';
import '../core/storage_client.dart' show StorageClient;
import 'di_controls.dart';
import 'theme.dart';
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
  late final DiControlsModel _model = DiControlsModel(
    client:
        (widget.clientFactory ??
            (int id) => RegisterClient(
              deviceId: id,
              readAttempts: RegisterClient.snapshotReadAttempts,
            ))(widget.deviceId),
    storage:
        (widget.storageFactory ?? (int id) => StorageClient(deviceId: id))(
          widget.deviceId,
        ),
  );

  bool _loading = true;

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
      _linkDown = false;
    });
    if (!_connected) {
      setState(() {
        _loading = false;
        _linkDown = true;
      });
      return;
    }

    await _model.load();
    if (!mounted) return;
    setState(() => _loading = false);
  }

  /// True when there is no link, which is not a missing `.DI`: the page says so instead of drawing
  /// an empty control list.
  bool _linkDown = false;

  /// Writes one value straight to its register address. The model reads the row back, so the
  /// display shows what the device holds rather than what was sent.
  Future<bool> _write(DiControl control, List<int> bytes) async {
    final key = diValueKey(
      control.record.blockIndex!,
      control.record.field,
      control.record.key,
    );
    if (_writing.contains(key)) return false;
    setState(() => _writing.add(key));
    final ok = await _model.write(control, bytes);
    if (!mounted) return false;
    setState(() => _writing.remove(key));
    if (!ok) showNotice('Write refused');
    return ok;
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
      child: _hasBody ? _body(context) : null,
    );
  }

  bool get _hasBody =>
      !_loading && !_linkDown && _model.error == null && !_model.absent;

  StateKind? _stateKind() {
    if (_loading) return StateKind.loading;
    if (_linkDown) return StateKind.error;
    if (_model.error != null) return StateKind.error;
    final file = _model.file;
    if (_model.absent || (file.records.isEmpty && file.issues.isEmpty)) {
      return StateKind.empty;
    }
    return null;
  }

  String? _stateMessage() {
    if (_loading) return 'Reading .DI';
    if (_linkDown) return 'The .DI file could not be read';
    if (_model.error != null) return 'The .DI file could not be read';
    final file = _model.file;
    if (_model.absent || (file.records.isEmpty && file.issues.isEmpty)) {
      return 'No controls';
    }
    return null;
  }

  String? _stateDetails() {
    if (_linkDown) return 'There is no link to the device.';
    if (_model.error != null) return _model.error;
    if (_model.absent) {
      return 'This device has no .DI file. Nothing is wrong - a device without one '
          'defines no controls.';
    }
    final file = _model.file;
    if (file.records.isEmpty && file.issues.isEmpty) {
      return 'The .DI file holds no records, so there are no controls to draw.';
    }
    return null;
  }

  Widget? _stateAction() => _linkDown || _model.error != null
      ? FilledButton(onPressed: _load, child: const Text('Try again'))
      : null;

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    final file = _model.file;
    final plan = _model.plan;
    final reports = <String>[
      for (final issue in file.issues) issue.text,
      for (final refusal in plan.refusals) refusal.text,
    ];
    // One group per block, in the order its first control appears, titled by the BLOCK's own name
    // from its `.DN_<hex2>` file - the same file that names each row. A block that file leaves
    // unnamed is titled by its type and index, so nothing here depends on a name existing.
    final groups = <({String label, List<DiControl> controls})>[];
    final groupAt = <int, int>{};
    for (final control in plan.controls) {
      final at = groupAt[control.blockIndex];
      if (at == null) {
        groupAt[control.blockIndex] = groups.length;
        groups.add((label: control.block.label, controls: <DiControl>[control]));
      } else {
        groups[at].controls.add(control);
      }
    }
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
              '${_model.size} bytes - ${file.records.length} record(s) - '
              '${plan.controls.length} control(s)',
              style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
            ),
          ],
        ),
        const SizedBox(height: Spacing.md),
        for (final group in groups) ...[
          InfoCard(
            title: group.label,
            children: [
              for (var i = 0; i < group.controls.length; i++) ...[
                if (i > 0) const Divider(height: 1),
                DiControlTile(
                  control: group.controls[i],
                  onWrite: (bytes) => _write(group.controls[i], bytes),
                ),
              ],
            ],
          ),
          const SizedBox(height: Spacing.md),
        ],
        if (plan.controls.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: Spacing.lg),
            child: Text(
              'No record in this file matched the device, so no control is drawn.',
              style: theme.textTheme.bodyMedium?.copyWith(color: kTextMuted),
            ),
          ),
        // A name file that could not be applied is a NOTE: the controls above are drawn and usable,
        // addressed by number, and nothing about this is an error on the device.
        if (_model.namingNotes.isNotEmpty) ...[
          const SectionLabel('Naming notes'),
          const SizedBox(height: Spacing.xs),
          for (final note in _model.namingNotes)
            Padding(
              padding: const EdgeInsets.only(bottom: Spacing.xs),
              child: SelectableText(
                note,
                style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
              ),
            ),
          const SizedBox(height: Spacing.lg),
        ],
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
}
