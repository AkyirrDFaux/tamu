import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../core/backup.dart';
import '../core/backup_format.dart';
import '../core/ble_security.dart';
import '../core/connection.dart';
import '../core/device_db.dart';
import '../core/host_files.dart';
import '../core/notifications.dart';
import '../core/script_file.dart';
import '../core/script_source_store.dart';
import '../core/transport.dart' show UsbTransport;
import '../core/types.dart';
import '../core/notice.dart';
import 'theme.dart';
import 'loading.dart';
import 'restore_result.dart';
import 'viewer_kit.dart';
import 'wait.dart';
import 'widgets.dart';

/// The app's save path: the file picker's own save dialog, which writes the
/// bytes itself. Named so [BackupPage]'s call site reads the same whether a
/// test replaced the dialog or not.
Future<String?> _saveWithPicker(String fileName, List<int> bytes) =>
    saveBytesWithPicker(fileName: fileName, bytes: bytes);

/// Backup page (Docs/App/Backup.md): unified whole-network backup and restore
/// as a zipfile of per-device JSON files, with per-part selection of synced
/// items and target remapping when compatible.
class BackupPage extends StatefulWidget {
  const BackupPage({
    super.key,
    this.database,
    this.isConnected,
    this.overUsb,
    this.pickArchive,
    this.saveArchive,
    this.planBuilder,
  });

  /// The device database the page lists. Null (the app's case) is the shared one.
  @visibleForTesting
  final DeviceDatabase? database;

  /// Whether a link is up. Null (the app's case) asks [ConnectionManager].
  @visibleForTesting
  final bool Function()? isConnected;

  /// Whether the live link is USB, which decides what a restore may even attempt (see
  /// `linkWriteRefusals`). Null (the app's case) asks [ConnectionManager].
  @visibleForTesting
  final bool Function()? overUsb;

  /// Reads the archive the user picked, or null when they cancelled. A widget test replaces the
  /// file picker, which needs a platform and cannot run inside one.
  @visibleForTesting
  final Future<List<int>?> Function()? pickArchive;

  /// Stores the captured archive and answers where it went, or null when the user cancelled. A
  /// widget test replaces the save dialog for the same reason as [pickArchive].
  @visibleForTesting
  final Future<String?> Function(String fileName, List<int> bytes)? saveArchive;

  /// The restore plan builder. A widget test replaces it to reach the build's FAILED exit: every
  /// read the real builder makes answers null for a lost reply instead of throwing, so the
  /// failure the screen catches is a bug in the build, not something a fake bus can produce.
  @visibleForTesting
  final Future<RestorePlan> Function(
    List<BackupDevice> devices,
    RestoreProgressCallback? onProgress,
  )?
  planBuilder;

  @override
  State<BackupPage> createState() => _BackupPageState();
}

class _BackupPageState extends State<BackupPage> {
  DeviceDatabase get _db => widget.database ?? DeviceDatabase.instance;
  final _selected = <int>{};
  bool _busy = false;
  bool _includeFiles = true;

  /// The capture/plan wait, drawn as a band over the device list: both operations count their
  /// units (devices captured, then rows scanned), so the bar is determinate.
  final WaitController _wait = WaitController();

  @override
  void dispose() {
    _wait.dispose();
    super.dispose();
  }

  void _snack(String message) => showNotice(message);

  /// The system file picker, for the archive a restore reads. Split out so a widget test can
  /// supply [BackupPage.pickArchive] instead - the picker needs a platform.
  Future<List<int>?> _pickArchiveBytes() async {
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    final file = result.singleOrNull;
    return file?.readAsBytes();
  }

  Future<void> _createBackup() async {
    if (_selected.isEmpty) return;
    setState(() => _busy = true);
    _wait.begin('Capturing the devices', total: _selected.length);
    try {
      final devices = <BackupDevice>[];
      var index = 0;
      for (final id in _selected) {
        index++;
        _wait.step(
          label: 'Capturing ${idToString(id)}',
          completed: index,
          total: _selected.length,
        );
        final captured = await captureDevice(
          id,
          includeFiles: _includeFiles,
          sourceStore: ScriptSourceStore.instance,
        );
        if (captured != null) devices.add(captured);
      }
      if (devices.isEmpty) {
        _snack('No device responded');
        return;
      }
      final zip = buildBackupZip(devices);
      final save = widget.saveArchive ?? _saveWithPicker;
      final target = await save(
        'tamu_backup_${DateTime.now().toIso8601String().substring(0, 10)}.zip',
        zip,
      );
      if (target == null) return; // cancelled
      final items = devices.fold<int>(
        0,
        (sum, d) => sum + d.blocks.fold<int>(0, (s, b) => s + b.entries.length),
      );
      _snack(
        'Backup saved (${devices.length} device(s), $items register entries)',
      );
      notifyAppEvent(
        'Backup finished',
        'Backup saved (${devices.length} device(s), $items register entries)',
      );
    } catch (error) {
      _snack('Backup failed: $error');
    } finally {
      _wait.end();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _restoreBackup() async {
    final bytes = widget.pickArchive != null
        ? await widget.pickArchive!()
        : await _pickArchiveBytes();
    if (bytes == null) return;
    setState(() => _busy = true);
    List<BackupDevice> devices;
    try {
      devices = parseBackupZip(bytes);
    } catch (error) {
      _snack('Restore failed: $error');
      if (mounted) setState(() => _busy = false);
      return;
    }

    RestorePlan plan;
    if (!mounted) return;
    try {
      // The plan build is the long one: it scans every node, reads what each one holds and then
      // classifies every row against it. It runs behind a dialog that names each phase and counts
      // its items - and the synchronous classification inside it is sliced, so the bar moves
      // instead of the screen freezing (see planFromSnapshotChunked).
      void progress(RestoreProgress p) => _wait.step(
        label: p.label,
        completed: p.determinate ? p.completed : null,
        total: p.determinate ? p.total : null,
      );
      final built = await runBehindWait<RestorePlan>(
        context,
        _wait,
        label: 'Reading the network',
        task: () => widget.planBuilder == null
            ? buildRestorePlan(
                devices,
                onProgress: progress,
                // The block's write rule is the firmware's `BleWriteAllowed`: USB, or a secured
                // Bluetooth session - which is every link this app holds - so the plan only
                // refuses rows for a link that cannot write them at all.
                linkRefusedBlocks: linkWriteRefusals(
                  overUsb:
                      (widget.overUsb ??
                      () =>
                          ConnectionManager.instance.transport
                              is UsbTransport)(),
                ),
              )
            : widget.planBuilder!(devices, progress),
      );
      plan = built.value;
    } catch (error) {
      _wait.end();
      _snack('Could not build the restore plan: $error');
      if (mounted) setState(() => _busy = false);
      return;
    }
    // The archive is OPEN: its own text becomes this install's source for every script whose body
    // the target already holds (`archiveSourceAdoptions`), so a script uploaded from another
    // machine can be inspected AND edited where it is opened. A script the device holds with a
    // different body is named and not recorded.
    final adoptions = await adoptArchiveSources(
      plan,
      store: ScriptSourceStore.instance,
    );
    if (mounted) setState(() => _busy = false);
    if (!mounted) return;
    final adopted = adoptions.where((a) => a.adopted).length;
    final refused = [for (final a in adoptions) if (!a.adopted) a];
    if (adoptions.isNotEmpty) {
      // One notice, naming every script that kept no source, so "the device holds a different
      // SCR_001" is not hidden behind another snackbar.
      _snack(
        [
          if (adopted > 0)
            'kept the source of $adopted script(s), so they open for editing here',
          for (final a in refused) '${a.fileName}: ${a.refusal}',
        ].join(' · '),
      );
    }

    final applied = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => RestorePlanPage(plan: plan)),
    );
    if (applied == true && mounted) {
      // The run's report is the session's last one now, so the page's "Last restore" opens what the
      // plan page just showed.
      setState(() {});
      _snack('Restore applied');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_db, ConnectionManager.instance]),
      builder: (context, _) {
        final connected =
            (widget.isConnected ??
            () => ConnectionManager.instance.isConnected)();
        final devices = _db.all;
        return Scaffold(
          appBar: AppBar(
            title: const Text('Backup'),
            leading: const ShellDrawerButton(),
            actions: [
              // The last restore stays readable after its dialog is gone: the owner reads the run,
              // closes it, and only then writes the card (Akyirr, 2026-10-25).
              TextButton.icon(
                onPressed: RestoreSession.last == null
                    ? null
                    : () => showRestoreResult(context, RestoreSession.last!),
                icon: const Icon(Icons.receipt_long_outlined),
                label: const Text('Last restore'),
              ),
            ],
          ),
          body: !connected
              ? const Center(child: Text('Not connected'))
              : Column(
                  children: [
                    // A capture runs over the list (the file picker comes after it), so its wait is
                    // a band here rather than a dialog.
                    WaitView(controller: _wait, shape: WaitShape.banner),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                      child: Row(
                        children: [
                          Text(
                            '${_selected.length} of ${devices.length} selected',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          const Spacer(),
                          TextButton(
                            onPressed: () => setState(
                              () => _selected.length == devices.length
                                  ? _selected.clear()
                                  : _selected.addAll(devices.map((d) => d.id)),
                            ),
                            child: Text(
                              _selected.length == devices.length &&
                                      devices.isNotEmpty
                                  ? 'Deselect all'
                                  : 'Select all',
                            ),
                          ),
                        ],
                      ),
                    ),
                    SwitchListTile(
                      dense: true,
                      title: const Text('Include device files'),
                      value: _includeFiles,
                      onChanged: (v) => setState(() => _includeFiles = v),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.builder(
                        itemCount: devices.length,
                        itemBuilder: (context, index) {
                          final device = devices[index];
                          return CheckboxListTile(
                            secondary: Icon(deviceTypeIcon(device.type)),
                            title: Text(device.name),
                            subtitle: Text(
                              '${idToString(device.id)} - ${device.type.label}',
                            ),
                            value: _selected.contains(device.id),
                            onChanged: device.stale
                                ? null
                                : (value) => setState(() {
                                    value == true
                                        ? _selected.add(device.id)
                                        : _selected.remove(device.id);
                                  }),
                          );
                        },
                      ),
                    ),
                  ],
                ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy || _selected.isEmpty
                          ? null
                          : _createBackup,
                      icon: const Icon(Icons.archive),
                      label: const Text('Create backup'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy || !connected ? null : _restoreBackup,
                      icon: const Icon(Icons.restore),
                      label: const Text('Restore'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The icon of a diff class: a plus, a swap, a tick or a bin. Null (a row with no class)
/// gets the question mark.
///
/// The page's rows and its filter bar draw the same four marks in the same inks, so the two
/// live here once instead of one switch per class.
IconData _diffIcon(DiffKind? kind) => switch (kind) {
  DiffKind.add => Icons.add_circle_outline,
  DiffKind.change => Icons.sync_alt,
  DiffKind.same => Icons.check_circle_outline,
  DiffKind.remove => Icons.delete_outline,
  null => Icons.help_outline,
};

/// The ink of a diff class, from the status tokens.
Color _diffInk(DiffKind? kind) => switch (kind) {
  DiffKind.add => kSuccess,
  DiffKind.change => kWarning,
  DiffKind.same => kTextMuted,
  DiffKind.remove => kError,
  null => kTextDisabled,
};

/// Per-part restore: pick which items to write and (optionally) remap a source
/// device/block to a different live one when compatible.
class RestorePlanPage extends StatefulWidget {
  final RestorePlan plan;

  const RestorePlanPage({super.key, required this.plan});

  @override
  State<RestorePlanPage> createState() => _RestorePlanPageState();
}

class _RestorePlanPageState extends State<RestorePlanPage> {
  RestorePlan get plan => widget.plan;
  bool _busy = false;

  /// The apply, as it runs: *items of N* written, with a Stop that ends the run between two items.
  final WaitController _wait = WaitController();

  @override
  void dispose() {
    _wait.dispose();
    super.dispose();
  }

  /// The view filter. [PlanFilter.diff] by default: a restore plan exists to show what it would
  /// change, not the hundred rows it would rewrite with the same value.
  PlanFilter _filter = PlanFilter.diff;

  void _reselectDevice(int sourceId, LiveDevice device) {
    setState(() {
      plan.deviceTargets[sourceId] = device;
      plan.blockTargets.removeWhere((key, _) => key.startsWith('$sourceId:'));
      plan.resolve();
    });
  }

  void _reselectBlock(int sourceDeviceId, BackupBlock block, LiveBlock target) {
    setState(() {
      plan.blockTargets[RestorePlan.blockKey(sourceDeviceId, block)] = target;
      plan.resolve();
    });
  }

  Future<void> _apply() async {
    setState(() => _busy = true);
    RestoreReport? report;
    try {
      // The run writes item by item, so its bar is determinate and its Stop is real: the apply
      // checks the flag between two writes and reports what it never got to.
      final applied = await runBehindWait<RestoreReport>(
        context,
        _wait,
        label: 'Applying the restore plan',
        cancelLabel: 'Stop',
        task: () => applyRestorePlan(
          plan,
          onProgress: (p) => _wait.step(
            label: p.label,
            completed: p.determinate ? p.completed : null,
            total: p.determinate ? p.total : null,
          ),
          isCancelled: () => _wait.cancelled,
          // A restored script's source is kept, so the editor reopens it instead of refusing
          // the app's own v3 body by name (`script_source_store.dart`).
          sourceStore: ScriptSourceStore.instance,
        ),
      );
      report = applied.value;
      // The counts and - above all - the reasons per item: a bare "17 failed" in a snackbar is the
      // report Akyirr's card is about. The dialog is also the screen the text is copied from.
      if (mounted) await showRestoreResult(context, report);
    } catch (error) {
      _wait.end();
      if (mounted) showNotice('Restore failed: $error');
    } finally {
      _wait.end();
      if (mounted) setState(() => _busy = false);
    }
    if (report != null && mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final view = plan.view(_filter);
    return Scaffold(
      appBar: AppBar(title: const Text('Restore plan')),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RestoreFilterBar(
            plan: plan,
            filter: _filter,
            onFilter: (filter) => setState(() => _filter = filter),
            onClass: (kind, selected) =>
                setState(() => plan.setClassSelected(kind, selected)),
          ),
          const Divider(height: 1),
          Expanded(child: _body(view)),
        ],
      ),
      bottomNavigationBar: _footer(view),
    );
  }

  /// The plan, filtered: one section per source device, then the rows it shows.
  ///
  /// A device with nothing to show keeps its section under `all` and `diff` and says why (it is
  /// the answer the user came for: this device already matches), and is dropped under a
  /// single-class filter, where an empty section would only be noise.
  Widget _body(PlanView view) {
    if (view.isEmpty) return _emptyState();
    final sections = <Widget>[];
    for (final device in plan.devices) {
      final items = [
        for (final item in view.items)
          if (item.device.id == device.id) item,
      ];
      final removals = [
        for (final removal in view.removals)
          if (removal.device.id == device.id) removal,
      ];
      if (items.isEmpty &&
          removals.isEmpty &&
          _filter != PlanFilter.all &&
          _filter != PlanFilter.diff) {
        continue;
      }
      sections.add(_deviceSection(device, items, removals));
    }
    return ListView(children: sections);
  }

  /// What the page says when the filter shows nothing.
  ///
  /// The default view of an archive that already matches is empty by definition, so it offers the
  /// way out instead of leaving the user on a blank page: `all` is where the untouched rows live.
  Widget _emptyState() {
    final matches = plan.items.isNotEmpty || plan.removals.isNotEmpty;
    if (_filter == PlanFilter.diff && matches) {
      return Center(
        child: Padding(
          padding: Insets.page,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.check_circle_outline,
                size: IconSize.xl,
                color: kSuccess,
              ),
              const SizedBox(height: Spacing.md),
              Text(
                'No differences',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: Spacing.xs),
              Text(
                'Every item in this archive already matches the device.',
                style: Theme.of(context).textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
              TextButton(
                onPressed: () => setState(() => _filter = PlanFilter.all),
                child: const Text('Show all items'),
              ),
            ],
          ),
        ),
      );
    }
    return StateMessage.empty(
      message: 'Nothing under ${_filter.label.toLowerCase()}',
      details: 'Switch the filter to see what the plan carries.',
    );
  }

  /// The footer: the counts of the FILTERED view, the deletions counted apart, and the commit.
  Widget _footer(PlanView view) {
    final theme = Theme.of(context);
    // What the Restore button commits is the whole plan, not only the rows on screen - the filter
    // is a view, so switching it must never change what the run would write.
    final deletions = plan.removals.where((r) => r.selected).length;
    final total = plan.selectedCount + deletions;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.lg),
        child: Row(
          children: [
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${view.selected} of ${view.shown} shown selected',
                    style: theme.textTheme.bodySmall,
                  ),
                  if (view.deletes > 0)
                    Text(
                      '${view.deletesSelected} of ${view.deletes} to delete',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: kError,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  if (view.unavailable > 0)
                    Text(
                      '${view.unavailable} unavailable',
                      style: theme.textTheme.bodySmall,
                    ),
                ],
              ),
            ),
            FilledButton.icon(
              onPressed: _busy || total == 0 ? null : _apply,
              icon: const Icon(Icons.restore),
              label: const Text('Restore'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _deviceSection(
    BackupDevice device,
    List<RestoreItem> items,
    List<RestoreRemoval> removals,
  ) {
    final target = plan.deviceTargets[device.id];
    final entries = items.where((i) => i.kind == RestoreKind.entry).toList();
    final blocks = <BackupBlock>{for (final i in entries) i.block!}.toList();
    final scripts = items.where((i) => i.kind == RestoreKind.script).toList();
    final subs = items
        .where((i) => i.kind == RestoreKind.subscription)
        .toList();
    final sndb = items.where((i) => i.kind == RestoreKind.sndb).toList();
    final files = items.where((i) => i.kind == RestoreKind.file).toList();
    return Card(
      margin: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.xs,
        Spacing.lg,
        Spacing.md,
      ),
      child: ExpansionTile(
        initiallyExpanded: true,
        title: Text('${device.name} (${device.type})'),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: Spacing.xs),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _deviceTargetPicker(device, target),
              Padding(
                padding: const EdgeInsets.only(top: Spacing.xs),
                child: Text(
                  _deviceAmounts(device),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),
        children: [
          if (items.isEmpty && removals.isEmpty)
            Padding(
              padding: Insets.row,
              child: Text(
                _filter == PlanFilter.diff
                    ? 'No differences: this device already matches the archive.'
                    : 'Nothing under ${_filter.label.toLowerCase()} for this device.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          for (final block in blocks) _blockSection(device, block, entries),
          if (scripts.isNotEmpty) _group('Scripts', scripts),
          if (sndb.isNotEmpty) _group('SNDB', sndb),
          if (files.isNotEmpty) _group('Files', files),
          if (subs.isNotEmpty) _group('Subscriptions', subs),
          // The deletions last and named as such: what the device would STOP doing, kept apart
          // from what it would be given.
          if (removals.isNotEmpty) _removalGroup(removals),
        ],
      ),
    );
  }

  /// The device's diff, counted by class: `3 add · 1 replace · 2 delete · 5 same`.
  ///
  /// Counted over the WHOLE plan for this device, not over the filtered rows, so the line says
  /// what the device is like even while a filter hides most of it.
  String _deviceAmounts(BackupDevice device) {
    final counts = <DiffKind, int>{};
    for (final item in plan.items) {
      if (item.device.id != device.id || item.diff == null) continue;
      counts[item.diff!] = (counts[item.diff!] ?? 0) + 1;
    }
    final deletes = plan.removals.where((r) => r.device.id == device.id).length;
    if (deletes > 0) counts[DiffKind.remove] = deletes;
    final parts = [
      for (final kind in DiffKind.values)
        if ((counts[kind] ?? 0) > 0) '${counts[kind]} ${_amountWord(kind)}',
    ];
    return parts.isEmpty ? 'nothing to compare' : parts.join(' · ');
  }

  /// How a class reads in the device line: an action for the three that change something, and
  /// "unchanged" for the one that does not.
  static String _amountWord(DiffKind kind) => switch (kind) {
    DiffKind.add => 'to add',
    DiffKind.change => 'to replace',
    DiffKind.remove => 'to delete',
    DiffKind.same => 'unchanged',
  };

  Widget _deviceTargetPicker(BackupDevice device, LiveDevice? target) {
    return DropdownButton<int>(
      isExpanded: true,
      value: target?.id,
      hint: const Text('No target'),
      items: [
        for (final live in plan.liveDevices)
          DropdownMenuItem(
            value: live.id,
            child: Text(
              '${live.name} (${idToString(live.id)})',
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
      onChanged: (id) {
        final live = plan.liveDevices.where((d) => d.id == id).firstOrNull;
        if (live != null) _reselectDevice(device.id, live);
      },
    );
  }

  Widget _group(String title, List<RestoreItem> items) => _groupFrame(
    title,
    rows: [for (final item in items) _itemTile(item)],
  );

  /// The deletion rows of one device, under their own heading and in the failure colour: an
  /// unload or a cancel stops something the rig is doing, so it is never listed among the writes
  /// without a word.
  Widget _removalGroup(List<RestoreRemoval> removals) => _groupFrame(
    'Delete from the device',
    colour: kError,
    rows: [for (final removal in removals) _removalTile(removal)],
  );

  /// One titled group of plan rows: the padding, the heading and the rows. The heading's colour is
  /// the only thing a caller varies - a deletion group is written in the failure ink.
  Widget _groupFrame(
    String title, {
    Color? colour,
    required List<Widget> rows,
  }) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(
              top: Spacing.md,
              bottom: Spacing.hairline,
            ),
            child: Text(
              title,
              style: Theme.of(
                context,
              ).textTheme.titleSmall?.copyWith(color: colour),
            ),
          ),
          ...rows,
        ],
      ),
    );
  }

  Widget _blockSection(
    BackupDevice device,
    BackupBlock block,
    List<RestoreItem> entries,
  ) {
    final items = entries.where((i) => identical(i.block, block)).toList();
    final head = items.isNotEmpty ? items.first : null;
    final targetDevice = plan.deviceTargets[device.id];
    final options = targetDevice == null
        ? <LiveBlock>[]
        : plan.compatibleBlocks(targetDevice, block);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Spacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${block.type} "${block.name}" #${block.instance}',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (options.length > 1)
                DropdownButton<LiveBlock>(
                  value: head?.targetBlock,
                  hint: const Text('Target'),
                  items: [
                    for (final live in options)
                      DropdownMenuItem(
                        value: live,
                        child: Text(
                          '${live.name} #${live.instance}',
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (live) {
                    if (live != null) _reselectBlock(device.id, block, live);
                  },
                ),
            ],
          ),
          for (final item in items) _itemTile(item),
        ],
      ),
    );
  }

  /// One archive row: its class in the action word the box commits to (`ADD`, `REPLACE`,
  /// `SAME`), the icon and ink of that class, then the row's title and its detail.
  ///
  /// The row stays the page's own [CheckboxListTile] - the shared row for a plan - and the class
  /// is carried by tokens ([TamuChip]'s measured tones, the status inks), not by a colour of its
  /// own: a ticked `change` row says REPLACE, a ticked `add` row says ADD.
  Widget _itemTile(RestoreItem item) {
    final kind = item.diff;
    return CheckboxListTile(
      dense: true,
      value: item.selected,
      onChanged: item.ready
          ? (v) => setState(() => item.selected = v == true)
          : null,
      secondary: Icon(
        _classIcon(kind),
        size: IconSize.md,
        color: _classInk(kind),
      ),
      title: Row(
        children: [
          if (kind != null) ...[
            TamuChip(kind.word.toUpperCase(), tone: _classTone(kind)),
            const SizedBox(width: Spacing.sm),
          ],
          Expanded(child: Text(_title(item), overflow: TextOverflow.ellipsis)),
        ],
      ),
      subtitle: Text(
        _subtitle(item),
        overflow: TextOverflow.ellipsis,
        style: item.issue != null
            ? Theme.of(context).textTheme.bodySmall?.copyWith(color: kWarning)
            : null,
      ),
    );
  }

  /// One deletion row: what the device holds and the archive does not. Unticking it keeps it.
  Widget _removalTile(RestoreRemoval removal) {
    return CheckboxListTile(
      dense: true,
      value: removal.selected,
      onChanged: (v) => setState(() => removal.selected = v == true),
      secondary: const Icon(
        Icons.delete_outline,
        size: IconSize.md,
        color: kError,
      ),
      title: Row(
        children: [
          TamuChip(removal.diff.word.toUpperCase(), tone: ChipTone.error),
          const SizedBox(width: Spacing.sm),
          Expanded(child: Text(removal.label, overflow: TextOverflow.ellipsis)),
        ],
      ),
      subtitle: Text(
        removal.detail,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(color: kError),
      ),
    );
  }

  /// The icon and ink of a class, from the one pair of helpers the filter bar also uses.
  IconData _classIcon(DiffKind? kind) => _diffIcon(kind);

  /// The ink of a class, from the status tokens.
  Color _classInk(DiffKind? kind) => _diffInk(kind);

  /// The chip tone of a class: success, warning, subtle or error - the tones [TamuChip] already
  /// carries and the contrast audit already measures.
  ChipTone _classTone(DiffKind kind) => switch (kind) {
    DiffKind.add => ChipTone.success,
    DiffKind.change => ChipTone.warning,
    DiffKind.same => ChipTone.subtle,
    DiffKind.remove => ChipTone.error,
  };

  String _title(RestoreItem item) {
    switch (item.kind) {
      case RestoreKind.entry:
        return '${item.entry!.field} / ${item.entry!.key}';
      case RestoreKind.script:
        return '${item.script!.functionName.isEmpty ? 'Script' : item.script!.functionName} '
            '(${scriptFileName(item.script!.slot)})';
      case RestoreKind.subscription:
        return '${item.subscription!.trigger} from ${item.subscription!.provider}';
      case RestoreKind.sndb:
        return 'SNDB ${item.sndbEntry!.address}';
      case RestoreKind.file:
        return item.file!.name;
    }
  }

  /// The row's second line: why it is a difference, then the value it carries.
  ///
  /// For a `change` the note comes first ("the device holds a different value"), because that is
  /// the decision the box commits to; the archived value follows so the row still says what would
  /// be written.
  String _subtitle(RestoreItem item) {
    if (item.issue != null) return item.issue!;
    final detail = _detail(item);
    final note = item.diffNote;
    return note == null ? detail : '$note - $detail';
  }

  String _detail(RestoreItem item) {
    switch (item.kind) {
      case RestoreKind.entry:
        final e = item.entry!;
        final unit = (e.unit ?? '').isEmpty ? '' : ' ${e.unit}';
        return '${e.type} = ${_preview(e.value)}$unit';
      case RestoreKind.script:
        return '${item.script!.inputs.length} in, ${item.script!.outputs.length} out, '
            '${item.script!.lines.length} lines';
      case RestoreKind.subscription:
        final s = item.subscription!;
        return '${s.source.block} / ${s.source.field} -> ${s.target.block} / ${s.target.field}';
      case RestoreKind.sndb:
        return item.sndbEntry!.serial;
      case RestoreKind.file:
        return '${item.file!.kind} (${item.file!.bytes.length} B)';
    }
  }

  String _preview(Object? value) {
    final text = value?.toString() ?? 'null';
    return text.length > 50 ? '${text.substring(0, 47)}...' : text;
  }
}

/// The restore plan's filter bar: the five view modes (each with its own count) and the class
/// toggles that tick or untick a whole class in one gesture.
///
/// Layout rule (the responsive policy, `Docs/App/General Info.md`): both groups are [Wrap]s, so
/// they take one line when the window is wide and move onto the next line when it is not - the bar
/// never stretches a row past the width it was given, and it is measured at 360x640 and 800x360.
/// The measurements are the evidence, not the rule: nothing here tests a pixel width.
class RestoreFilterBar extends StatelessWidget {
  const RestoreFilterBar({
    super.key,
    required this.plan,
    required this.filter,
    required this.onFilter,
    required this.onClass,
  });

  final RestorePlan plan;
  final PlanFilter filter;

  /// A view mode was chosen.
  final ValueChanged<PlanFilter> onFilter;

  /// A whole class was ticked ([selected] true) or unticked.
  final void Function(DiffKind kind, bool selected) onClass;

  /// The classes the bar can toggle: the three actionable ones. `same` rows are left ticked and
  /// are unticked one row at a time - a restore always writes them, so a class switch over them
  /// would be a control with no effect on the device.
  static const List<DiffKind> toggledKinds = [
    DiffKind.add,
    DiffKind.change,
    DiffKind.remove,
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.lg,
        Spacing.md,
        Spacing.lg,
        Spacing.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: Spacing.sm,
            runSpacing: Spacing.xs,
            children: [
              for (final mode in PlanFilter.values)
                ChoiceChip(
                  label: Text('${mode.label} ${plan.view(mode).shown}'),
                  selected: mode == filter,
                  onSelected: (_) => onFilter(mode),
                  // Compact so the bar does not eat a short window: the chips stack when the
                  // width runs out, and a 48 px tap target per line would make that stack taller
                  // than the rows it filters.
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: Spacing.sm),
            child: Wrap(
              spacing: Spacing.sm,
              runSpacing: Spacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Include', style: theme.textTheme.bodySmall),
                for (final kind in toggledKinds)
                  FilterChip(
                    avatar: Icon(
                      _icon(kind),
                      size: IconSize.sm,
                      color: _ink(kind),
                    ),
                    // Plural on purpose: the bar also carries a filter MODE per class, and two
                    // controls reading `Add 3` would be two different things wearing one name.
                    label: Text(
                      '${kind.word}s ${plan.classCount(kind)}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: _ink(kind),
                      ),
                    ),
                    selected: plan.classSelected(kind),
                    onSelected: (value) => onClass(kind, value),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static IconData _icon(DiffKind kind) => _diffIcon(kind);

  static Color _ink(DiffKind kind) => _diffInk(kind);
}
