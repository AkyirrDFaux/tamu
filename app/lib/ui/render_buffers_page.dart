/// The render service's page for one device: the list of buffers the device reports, and the
/// Create / Delete that allocate and free one. Tapping a buffer pushes that buffer's own stack
/// page (`render_buffer_page.dart`).
///
/// The list is the device's `List` reply and nothing invented: Create and Delete re-read it after
/// the device carries the operation out, so a refused operation leaves the list as it was with
/// the device's own sentence beside it.
library;

import 'package:material_ui/material_ui.dart';

import '../core/connection.dart';
import '../core/notice.dart';
import '../core/render_client.dart';
import '../core/render_file.dart';
import '../core/register_client.dart';
import '../core/storage_client.dart';
import '../core/types.dart';
import 'render_buffer_page.dart';
import 'render_stack_model.dart';
import 'theme.dart';
import 'widgets.dart';

/// The render service's buffers page for one device.
class RenderBuffersPage extends StatefulWidget {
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

  const RenderBuffersPage({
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
  State<RenderBuffersPage> createState() => _RenderBuffersPageState();
}

class _RenderBuffersPageState extends State<RenderBuffersPage> {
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

  @override
  Widget build(BuildContext context) {
    final free = _model.nextFreeIndex;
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
          key: const ValueKey('render-create'),
          tooltip: _model.absent
              ? 'No render service'
              : free == null
              ? 'All $renderMaxBuffers buffers exist'
              : 'Create buffer $free',
          icon: const Icon(Icons.add),
          onPressed: free == null || _busy || _model.absent
              ? null
              : () => _create(free),
        ),
      ],
      child: _hasBody() ? _body(context) : null,
    );
  }

  Widget _retry() =>
      FilledButton(onPressed: _load, child: const Text('Try again'));

  bool _hasBody() =>
      !_loading && !_linkDown && _model.error == null && !_model.absent;

  StateKind? _stateKind() {
    if (_loading) return StateKind.loading;
    if (_linkDown) return StateKind.error;
    if (_model.error != null) return StateKind.error;
    if (_model.absent) return StateKind.empty;
    return null;
  }

  String? _stateMessage() {
    if (_loading) return 'Reading the render service';
    if (_linkDown) return 'There is no link to the device';
    if (_model.error != null) return 'The buffers could not be listed';
    if (_model.absent) return 'No render service';
    return null;
  }

  String? _stateDetails() {
    if (_loading) return null;
    if (_linkDown) return 'There is no link to the device.';
    if (_model.error != null) return _model.error;
    if (_model.absent) return renderServiceAbsenceText;
    return null;
  }

  Future<void> _create(int index) async {
    setState(() => _busy = true);
    final reply = await _model.createBuffer(index);
    if (!mounted) return;
    setState(() => _busy = false);
    if (reply != null && !reply.carriedOut) {
      showNotice(_model.notice ?? 'The buffer was not created');
    }
  }

  Future<void> _delete(int index) async {
    setState(() => _busy = true);
    final reply = await _model.deleteBuffer(index);
    if (!mounted) return;
    setState(() => _busy = false);
    if (reply != null && !reply.carriedOut) {
      showNotice(_model.notice ?? 'The buffer was not deleted');
    }
  }

  Future<void> _openBuffer(int index) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => RenderBufferPage(
          model: _model,
          index: index,
          deviceName: widget.deviceName,
        ),
      ),
    );
    if (!mounted) return;
    setState(() {});
  }

  Widget _body(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: Insets.page,
      children: [
        if (_model.notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: Spacing.sm),
            child: SelectableText(
              _model.notice!,
              key: const ValueKey('render-buffers-notice'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: _model.noticeIsRefusal ? kError : kTextSecondary,
              ),
            ),
          ),
        _buffersSection(theme),
      ],
    );
  }

  // ---- the buffers list --------------------------------------------------------------------

  Widget _buffersSection(ThemeData theme) {
    final empty = _model.buffers.isEmpty;
    final free = _model.nextFreeIndex;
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
        if (empty) ...[
          Text(
            'The device lists no render buffer. A display with no buffer draws '
            'nothing, which is the empty-display case and needs no flag of its own.',
            style: theme.textTheme.bodyMedium?.copyWith(color: kTextMuted),
          ),
          const SizedBox(height: Spacing.md),
          if (free != null)
            FilledButton.icon(
              key: const ValueKey('render-empty-create'),
              onPressed: _busy ? null : () => _create(free),
              icon: const Icon(Icons.add),
              label: Text('Create buffer $free'),
            ),
        ],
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
    return Row(
      children: [
        Expanded(
          child: InkWell(
            key: ValueKey('render-buffer-${buffer.index}'),
            onTap: _busy ? null : () => _openBuffer(buffer.index),
            child: Padding(
              padding: Insets.cardBody,
              child: Wrap(
                spacing: Spacing.md,
                runSpacing: Spacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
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
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kTextMuted,
                    ),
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
          ),
        ),
        IconButton(
          key: ValueKey('render-delete-${buffer.index}'),
          tooltip: 'Delete buffer ${buffer.index}',
          icon: const Icon(Icons.delete_outline),
          onPressed: _busy ? null : () => _delete(buffer.index),
        ),
        const SizedBox(width: Spacing.sm),
      ],
    );
  }
}
