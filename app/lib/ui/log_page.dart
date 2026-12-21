import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../core/connection.dart';
import '../core/device_db.dart';
import '../core/diagnostics.dart';
import '../core/protocol.dart';
import '../core/types.dart';
import '../core/notice.dart';
import 'formatters.dart';
import 'theme.dart';
import 'viewer_kit.dart';
import 'widgets.dart';

/// Log viewer for CORE devices (Docs/Services/Log Handler.md): fetches the RAM
/// log database (GetLogs CID 1) streamed as LogDatabase entries, decodes them
/// into readable text, offers a per-device filter and clearing.
class LogViewerPage extends StatefulWidget {
  final int deviceId;

  /// Test seam: the log fetch itself (`LogHandler CID 1`). Defaults to the live connection,
  /// which a widget test cannot fake. A page built with a fetcher also skips the connection
  /// check, since there is no transport in a widget test.
  final Future<List<int>?> Function(int deviceId)? logFetcher;

  const LogViewerPage({super.key, required this.deviceId, this.logFetcher});

  @override
  State<LogViewerPage> createState() => _LogViewerPageState();
}

class _LogViewerPageState extends State<LogViewerPage>
    with AutoRefreshMixin<LogViewerPage> {
  List<LogEntry>? _logs;
  String? _error;
  bool _loading = false;

  /// Device ids and the per-device grouping of the current log store, computed once when the
  /// log is (re)read instead of on every build.
  List<int> _deviceIds = const [];
  Map<int, List<LogEntry>> _groups = const {};

  /// null = show every device's entries.
  int? _deviceFilter;

  // The device streams its *entire* log store for every read, so a quiet view would pull the
  // whole buffer - several packets over the RS-Bus once the store is full - on every 0.5 s
  // tick. An identical reply therefore backs the poll off (linearly, up to [_maxSkip] ticks),
  // while any change - or a manual refresh - puts it straight back to every tick, so a device
  // that is actually logging stays live.
  static const int _maxSkip = 10;
  int _skip = 1;
  int _tick = 0;
  List<int>? _lastReply;

  @override
  void initState() {
    super.initState();
    _fetch();
  }

  @override
  Future<void> onAutoRefresh() async {
    if (++_tick < _skip) return;
    _tick = 0;
    await _fetch();
  }

  /// Manual refresh (the button and pull-to-refresh): always fetches and restarts the fast
  /// cadence.
  Future<void> _refreshNow() async {
    _skip = 1;
    _tick = 0;
    await _fetch();
  }

  Future<List<int>?> _request() {
    final seamed = widget.logFetcher;
    if (seamed != null) return seamed(widget.deviceId);
    return ConnectionManager.instance.request(
      widget.deviceId,
      ServiceType.logHandler,
      1,
      timeout: const Duration(seconds: 5),
    );
  }

  Future<void> _fetch() async {
    if (_loading) return;
    if (widget.logFetcher == null && !ConnectionManager.instance.isConnected) {
      return;
    }
    setState(() => _loading = true);
    List<int>? reply;
    try {
      reply = await _request();
    } catch (_) {}
    if (!mounted) return;
    final changed = _lastReply == null || !listEquals(reply, _lastReply);
    _lastReply = reply;
    _skip = changed ? 1 : (_skip < _maxSkip ? _skip + 1 : _maxSkip);
    setState(() {
      _loading = false;
      if (reply == null) {
        _error = 'Device did not respond';
      } else if (reply.isEmpty) {
        _logs = [];
        _deviceIds = const [];
        _groups = const {};
      } else {
        _logs = [
          for (var offset = 0; offset + 16 <= reply.length; offset += 16)
            LogEntry.fromBytes(reply.sublist(offset, offset + 16)),
        ];
        _deviceIds = (_logs!.map((l) => l.deviceId).toSet().toList())..sort();
        _groups = _groupByDevice(_logs!);
      }
    });
  }

  /// The log entries grouped by the device that logged them, in the order they were read.
  static Map<int, List<LogEntry>> _groupByDevice(Iterable<LogEntry> logs) {
    final groups = <int, List<LogEntry>>{};
    for (final l in logs) {
      (groups[l.deviceId] ??= []).add(l);
    }
    return groups;
  }

  Future<void> _clearAll() async {
    final confirmed = await confirmDialog(
      context,
      title: 'Clear log database',
      body: 'Remove all stored log entries from the core?',
      confirmLabel: 'Clear',
    );
    if (confirmed != true) return;
    // ClearReadLogs CID 2: count of oldest entries to drop; 0xFFFFFFFF = all.
    try {
      await ConnectionManager.instance.request(
        widget.deviceId,
        ServiceType.logHandler,
        2,
        payload: [...uint32ToBytes(0xFFFFFFFF)],
        timeout: const Duration(seconds: 5),
      );
    } catch (_) {}
    await _fetch();
  }

  /// Surfaces the app-side diagnostic ring (timeouts, parse errors, link changes)
  /// that the transports/services log during a session - handy for bug reports.
  Future<void> _showDiagnostics() async {
    final events = AppDiagnostics.events;
    final text = events.isEmpty
        ? 'No app diagnostics recorded'
        : AppDiagnostics.dump();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('App diagnostics'),
        content: DialogBody(
          maxWidth: 520,
          height: 360,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: events.isEmpty
                ? null
                : () {
                    Clipboard.setData(ClipboardData(text: text));
                    showNotice('Diagnostics copied');
                  },
            child: const Text('Copy'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  List<LogEntry> get _filtered {
    final logs = _logs;
    if (logs == null) return const [];
    if (_deviceFilter == null) return logs;
    return logs.where((l) => l.deviceId == _deviceFilter).toList();
  }

  @override
  Widget build(BuildContext context) {
    final devices = _logs == null ? null : _deviceIds;
    return Scaffold(
      appBar: AppBar(
        title: Text('Logs - ${idToString(widget.deviceId)}'),
        actions: [
          if (devices != null && devices.length > 1)
            PopupMenuButton<int?>(
              tooltip: 'Filter by device',
              icon: Badge(
                isLabelVisible: _deviceFilter != null,
                smallSize: 8,
                child: const Icon(Icons.filter_alt_outlined),
              ),
              initialValue: _deviceFilter,
              onSelected: (id) => setState(() => _deviceFilter = id),
              itemBuilder: (_) => [
                const PopupMenuItem(value: null, child: Text('All devices')),
                for (final id in devices)
                  PopupMenuItem(
                    value: id,
                    child: Text('Device ${idToString(id)}'),
                  ),
              ],
            ),
          IconButton(
            onPressed: _showDiagnostics,
            tooltip: 'App diagnostics',
            icon: const Icon(Icons.bug_report_outlined),
          ),
          IconButton(
            onPressed: _clearAll,
            tooltip: 'Clear database',
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
          RefreshButton(
            onRefresh: _refreshNow,
            autoActive: autoRefreshActive,
            refreshing: _loading,
            error: _error != null,
            selectedInterval: selectedInterval,
            onSelectAuto: applyAuto,
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading && _logs == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _logs == null) return Center(child: Text(_error!));
    final logs = _filtered;
    if (logs.isEmpty) {
      return Center(
        child: Text(
          _logs == null || _logs!.isEmpty
              ? 'No logs recorded'
              : 'No logs match the filter',
        ),
      );
    }
    // Group the entries by source device so each device reads as one section. The no-filter
    // case reuses the grouping computed when the log was read.
    final byDevice = _deviceFilter == null ? _groups : _groupByDevice(logs);
    final groupIds = byDevice.keys.toList()..sort();

    final children = <Widget>[];
    for (final id in groupIds) {
      final entries = byDevice[id]!;
      final device = DeviceDatabase.instance.byId(id);
      children.add(_deviceHeader(id, device?.displayName, entries.length));
      for (final l in entries) {
        children.add(_logTile(l));
      }
    }
    return Column(
      children: [
        Expanded(
          // The toolkit's one incremental list shell, with no pageSize: the device
          // returns its whole log store, so there is nothing further to page in.
          child: TamuPagedList<Widget>(
            items: children,
            itemBuilder: (context, child, _) => child,
          ),
        ),
        Padding(
          padding: const EdgeInsets.all(Spacing.sm),
          child: Text(
            '${_logs!.length} entr${_logs!.length == 1 ? 'y' : 'ies'}'
            ' from ${byDevice.length} device${byDevice.length == 1 ? '' : 's'}',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: kTextMuted),
          ),
        ),
      ],
    );
  }

  Widget _deviceHeader(int id, String? name, int count) {
    final device = DeviceDatabase.instance.byId(id);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Spacing.xs,
        Spacing.xs,
        Spacing.xs,
        Spacing.hairline,
      ),
      child: ListTile(
        leading: Icon(
          deviceTypeIcon(device?.type ?? DeviceType.unknown),
          color: kOrange,
        ),
        title: Text(
          name ?? idToString(id),
          style: Theme.of(context).textTheme.titleSmall,
        ),
        subtitle: Text(
          '$count entr${count == 1 ? 'y' : 'ies'}',
          style: Theme.of(
            context,
          ).textTheme.labelSmall?.copyWith(color: kTextMuted),
        ),
      ),
    );
  }

  Widget _logTile(LogEntry log) {
    final theme = Theme.of(context);
    final isError = log.code != 0;
    final accent = isError ? kError : kOrange;
    return Card(
      margin: const EdgeInsets.only(bottom: Spacing.hairline),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        dense: true,
        leading: Icon(
          log.isBlock ? Icons.widgets_outlined : Icons.settings_suggest,
          size: IconSize.lg,
          color: accent,
        ),
        title: Text(
          log.describe(),
          style: theme.textTheme.labelMedium?.copyWith(
            color: isError ? kError : kTextPrimary,
          ),
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: Spacing.hairline),
          child: TamuChipRow(
            chips: [
              TamuChip(log.isBlock ? 'Block' : 'Service'),
              TamuChip(log.sourceName()),
              TamuChip('x${log.count}'),
              TamuChip(formatUptimeMs(log.timestampMs)),
            ],
          ),
        ),
      ),
    );
  }
}

/// One LogDatabase entry (Docs/Services/Log Handler.md):
/// Source Device u16 | Count u16 | Log Struct (source u32 + code u32 + timestamp u32).
class LogEntry {
  final int deviceId;
  final int count;
  final int source;
  final int code;
  final int timestampMs;

  LogEntry({
    required this.deviceId,
    required this.count,
    required this.source,
    required this.code,
    required this.timestampMs,
  });

  factory LogEntry.fromBytes(List<int> bytes) => LogEntry(
    deviceId: bytes[0] | (bytes[1] << 8),
    count: bytes[2] | (bytes[3] << 8),
    source: uint32FromBytes(bytes, 4),
    code: uint32FromBytes(bytes, 8),
    timestampMs: uint32FromBytes(bytes, 12),
  );

  // Log Struct (Docs/Services/Log Handler.md): source = the whole block index (BlockInfo
  // type|instance|field|key, u32), code = the source-specific 32-bit code. A service log uses
  // the reserved type 0x3FF with the ServiceType in the instance field.
  bool get isBlock => sourceType != 0x3FF;
  int get sourceType => blockInfoType(source);
  int get instance => blockInfoInstance(source);
  int get sourceId => isBlock ? sourceType : instance;

  String sourceName() {
    if (isBlock) {
      return blockTypeLabel(sourceId);
    }
    final service = ServiceType.fromValue(sourceId);
    return service?.name ?? 'Service ${sourceId & 0xFF}';
  }

  /// User-readable one-liner (Docs/Services/Log Handler.md: the app "should be
  /// able to decode into readable text"). The firmware logs are structured
  /// (source + code), so the code is mapped to a descriptive message.
  String describe() {
    if (!isBlock) {
      final text = _serviceMeaning();
      if (text != null) return text;
      return '${sourceName()} reported code ${codeText()}';
    }
    switch (BlockType.fromValue(sourceId)) {
      case BlockType.accGyr:
        const errors = [
          'No error',
          'Gyroscope communication error (I2C bus)',
          'Gyroscope not found (check wiring/power)',
          'Gyroscope initialization failed',
          'Gyroscope timed out',
        ];
        return code < errors.length
            ? errors[code]
            : 'Acc/Gyr error ${codeText()}';
      default:
        return '${sourceName()} reported code ${codeText()}';
    }
  }

  /// Maps a service log (source = service type, code = the failing CID or 0 for
  /// a boot/plain report) to a descriptive sentence.
  String? _serviceMeaning() {
    final srv = ServiceType.fromValue(sourceId);
    if (srv == null) return null;
    switch (srv) {
      case ServiceType.device:
        switch (code) {
          case 0:
            return 'Device started';
          case 1:
            return 'Device did not respond to ping';
          case 2:
            return 'Identify request failed';
          case 3:
            return 'Time synchronization failed';
          case 10:
            return 'Core discovery failed';
          case 11:
            return 'Could not read device database';
          case 12:
            return 'Could not write device database';
          case 13:
            return 'Could not read the device database (all)';
        }
        return 'Device service error ${codeText()}';
      case ServiceType.register:
        switch (code) {
          case 1:
            return 'Could not read register value';
          case 2:
            return 'Could not write register value';
          case 3:
            return 'Could not save registers to backup';
          case 4:
            return 'Could not recall registers from backup';
          case 0x10:
            return 'Could not create dynamic block';
          case 0x11:
            return 'Could not delete dynamic block';
          case 0x12:
            return 'Could not read block name';
          case 0x13:
            return 'Could not set block name';
        }
        return 'Register error ${codeText()}';
      case ServiceType.storage:
        switch (code) {
          case 0:
            return 'Filesystem format failed';
          case 1:
            return 'Could not create file';
          case 2:
            return 'Could not delete file';
          case 3:
            return 'Could not resize file';
          case 4:
            return 'Could not rename file';
          case 5:
            return 'Could not read file';
          case 6:
            return 'Could not write file';
        }
        return 'Storage error ${codeText()}';
      case ServiceType.subscriptions:
        switch (code) {
          case 1:
            return 'Could not change subscription';
          case 2:
            return 'Could not read provider subscriptions';
          case 3:
            return 'Could not read requester subscriptions';
          case 4:
            return 'Could not set requester subscription';
        }
        return 'Subscription error ${codeText()}';
      case ServiceType.logHandler:
        switch (code) {
          case 1:
            return 'Could not read logs';
          case 2:
            return 'Could not clear logs';
        }
        return 'Log handler error ${codeText()}';
      default:
        return null;
    }
  }

  String codeText() =>
      '0x${code.toRadixString(16).padLeft(4, '0').toUpperCase()}';
}
