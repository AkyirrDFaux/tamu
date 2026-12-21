import 'package:material_ui/material_ui.dart';

import '../core/ble_security.dart' show hasBleSettingsBlock;
import '../core/connection.dart';
import '../core/device_db.dart';
import '../core/diagnostics.dart';
import '../core/enter_bootloader.dart';
import '../core/notice.dart';
import '../core/register_client.dart';
import '../core/types.dart';
import '../core/wifi_settings.dart' show hasWifiSettingsBlock;
import 'ble_security_page.dart';
import 'dialogs.dart';
import 'di_controls_page.dart';
import 'formatters.dart';
import 'log_page.dart';
import 'register_page.dart';
import 'render_buffers_page.dart';
import 'scripts_page.dart';
import 'sndb_page.dart';
import 'storage_page.dart';
import 'subscriptions_page.dart';
import 'theme.dart';
import 'update_page.dart';
import 'viewer_kit.dart';
import 'widgets.dart';
import 'wifi_page.dart';

/// Declared size of the rename mark in the app-bar title row: an affordance, not
/// text, so it keeps this slot whatever the text scale. The gap before it is
/// [Spacing.sm].
const double _editIconSize = 16;

/// Device view (Docs/App/Device view.md): known facts about one device.
class DeviceViewPage extends StatefulWidget {
  final int deviceId;

  /// The roster to read, defaulting to the app's [DeviceDatabase.instance]. A widget
  /// test hands in a `DeviceDatabase.forTest()` so the page can be driven without a
  /// rig - the same seam [DevicesPage] carries.
  final DeviceDatabase? database;

  /// Whether the link is up, as the page's own guard for the commands that need a
  /// live link (the enter-bootloader action). Null means "ask the app's connection";
  /// a widget test supplies its own, so mounting the page never installs the app's
  /// manager as the request channel.
  final bool Function()? isConnected;

  const DeviceViewPage({
    super.key,
    required this.deviceId,
    this.database,
    this.isConnected,
  });

  @override
  State<DeviceViewPage> createState() => _DeviceViewPageState();
}

class _DeviceViewPageState extends State<DeviceViewPage>
    with AutoRefreshMixin<DeviceViewPage> {
  late final DeviceDatabase _db = widget.database ?? DeviceDatabase.instance;

  /// The link gate for the app-bar commands, from the widget's seam or the app's
  /// connection.
  bool get _connected =>
      (widget.isConnected ?? (() => ConnectionManager.instance.isConnected))();

  bool _renaming = false;
  bool _refreshing = false;

  /// True while this page's enter-bootloader request is out, which is what bars the
  /// app-bar action: a second press while the first is in flight would send a
  /// second Device CID 4 to a node that is leaving its app.
  bool _enteringBootloader = false;

  /// The device's own block list, asked once per page: only the Bluetooth and WiFi tiles are
  /// gated on it (WiFi's block is a compile-in option, and a non-core device carries neither).
  /// The client caches the enumeration, so an autorefresh does not re-ask.
  late final RegisterClient _register = RegisterClient(
    deviceId: widget.deviceId,
  );
  bool _hasWifiBlock = false;
  bool _hasBleBlock = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  Future<void> onAutoRefresh() => _refresh();

  @override
  void onAutoRefreshStarted() {
    _refresh();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await _db.refreshDevice(widget.deviceId);
      await _db.refreshRuntime(widget.deviceId);
      final types = await _register.enumerateBlockTypes();
      // A null answer means the device did not say: keep what was known instead of dropping the
      // tile off a page that is merely mid-reconnect.
      if (types != null) {
        _hasWifiBlock = hasWifiSettingsBlock(types);
        _hasBleBlock = hasBleSettingsBlock(types);
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  String _formatUptime(int? ms) => ms == null ? '-' : formatUptimeMs(ms);

  /// The device's capability names, or `-` when it reports none.
  static String _capabilitiesText(int capabilities) {
    final names = Capability.describe(capabilities);
    return names.isEmpty ? '-' : names.join(', ');
  }

  /// Puts the device into its bootloader (Device CID 4) and follows it to the Update
  /// page.
  ///
  /// This is the flow the Devices list used to carry, moved next to the device it acts
  /// on and nothing else about it changed: the same link gate before anything is sent,
  /// the same confirmation, one `enterNodeBootloader` attempt, and a result that names
  /// which outcome the node gave - "refused", "not implemented" and "not sent" are
  /// different answers and the notice says which one it was.
  Future<void> _enterBootloader() async {
    if (!_connected) {
      showNotice('Not connected');
      return;
    }
    final name =
        _db.byId(widget.deviceId)?.displayName ??
        'Device ${idToString(widget.deviceId)}';

    final confirmed = await showTamuDialog<bool>(
      context,
      title: 'Enter Bootloader',
      body: const Text(
        'This will restart the device into bootloader mode. Continue?',
      ),
      actions: tamuDialogActions(
        onCancel: () => Navigator.pop(context, false),
        onConfirm: () => Navigator.pop(context, true),
        confirmLabel: 'Enter Bootloader',
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _enteringBootloader = true);
    _log('Sending enter bootloader command to $name...');
    try {
      final result = await enterNodeBootloader(widget.deviceId);
      if (!mounted) return;
      if (result.entered) {
        _log('$name entered bootloader mode');
        showNotice('Device entered bootloader mode', tone: NoticeTone.success);
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => UpdatePage(deviceId: widget.deviceId),
          ),
        );
      } else {
        // The outcome's own word is the failure's name; the whole sentence (with the
        // identify probe's evidence) goes to the log.
        _log('Failed to enter bootloader: ${result.message}');
        showNotice('Failed to enter bootloader: ${result.outcome.word}');
      }
    } catch (error) {
      _log('Enter bootloader failed: $error');
      showNotice('Enter bootloader failed: $error');
    } finally {
      if (mounted) setState(() => _enteringBootloader = false);
    }
  }

  void _log(String line) => AppDiagnostics.log('devices', line);

  @override
  Widget build(BuildContext context) {
    final entry = _db.byId(widget.deviceId);
    return ListenableBuilder(
      listenable: _db,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          // The name takes the width the bar has and ellipsizes; the edit mark
          // beside it keeps its own slot, so a 16-byte (the docs' limit) device
          // name cannot push the title row past the bar.
          title: DeviceTitle(
            name: entry?.displayName ?? 'Device',
            onTap: () => setState(() => _renaming = true),
          ),
          actions: [
            // Enter bootloader: the one command on this page that changes the node's
            // state, so it sits in the bar rather than in the services list, behind its
            // own confirmation. It is disabled while its own request is out.
            IconButton(
              key: const ValueKey('enter-bootloader'),
              tooltip: 'Enter bootloader',
              icon: _enteringBootloader
                  ? const SizedBox(
                      width: IconSize.md,
                      height: IconSize.md,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.usb_off),
              onPressed: _enteringBootloader ? null : _enterBootloader,
            ),
            IconButton(
              tooltip: 'Identify device (blink its LED)',
              icon: const Icon(Icons.visibility_outlined),
              onPressed: () async {
                final ok = await _db.identify(widget.deviceId);
                if (!ok && context.mounted) {
                  showNotice('Identify request failed');
                }
              },
            ),
            RefreshButton(
              onRefresh: _refresh,
              autoActive: autoRefreshActive,
              refreshing: _refreshing,
              error: false,
              selectedInterval: selectedInterval,
              onSelectAuto: applyAuto,
            ),
          ],
        ),
        body: entry == null
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: Insets.page,
                children: [
                  if (_renaming) ...[
                    RenameField(
                      currentName:
                          entry.name, // rename flow edits the REPORTED name
                      onDone: (name) async {
                        setState(() => _renaming = false);
                        if (name != null && name.isNotEmpty) {
                          await _db.setName(widget.deviceId, name);
                        }
                      },
                    ),
                    const SizedBox(height: Spacing.lg),
                  ],
                  // The connection badge: which app interfaces THIS DEVICE reports live, read
                  // from the System block's bit field (USB/BLE/WiFi can be live together). The
                  // shell's own badge says whether this app has a link at all; this one is the
                  // device's answer.
                  Padding(
                    padding: const EdgeInsets.only(bottom: Spacing.md),
                    child: Wrap(
                      spacing: Spacing.sm,
                      runSpacing: Spacing.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        const SectionLabel('App link'),
                        AppInterfaceBadges(entry.appActiveBits),
                      ],
                    ),
                  ),
                  // The info block opens with its first three fields (ID, Net, Device
                  // type) and takes a tap on its title to show the rest; the rows and
                  // their order are the ones this page has always listed.
                  ExpandableInfoCard(
                    title: 'Device info',
                    collapsedCount: 3,
                    children: [
                      InfoRow('ID', idToString(entry.id)),
                      InfoRow('Net', '${entry.net}'),
                      InfoRow('Device type', entry.type.label),
                      InfoRow('Serial number', entry.serialNumber ?? '-'),
                      InfoRow('Software version', entry.softwareVersion ?? '-'),
                      InfoRow('Uptime', _formatUptime(entry.uptimeMs)),
                      InfoRow(
                        'Avg loop time',
                        entry.avgLoopTimeMs?.toStringAsFixed(2) ?? '-',
                      ),
                      InfoRow(
                        'Max loop time',
                        entry.maxLoopTimeMs?.toStringAsFixed(2) ?? '-',
                      ),
                      InfoRow(
                        'Time offset',
                        entry.timeOffsetMs == null
                            ? '-'
                            : formatOffsetMs(entry.timeOffsetMs!),
                      ),
                      InfoRow(
                        'Capabilities',
                        _capabilitiesText(entry.capabilities),
                      ),
                    ],
                  ),
                  const Divider(height: Spacing.xxl),
                  InfoCard(
                    title: 'Services',
                    children: [
                      // Per Docs/App/Device view.md: hide unavailable services
                      // based on the device's capability field. Register (covers the
                      // System block, static blocks and dynamic/keyed memory), Storage
                      // and Logs are mandatory; SNDB is core-only.
                      // Router table awaits its firmware service.
                      _serviceTile(
                        context,
                        Icons.table_chart,
                        'Register',
                        () => RegisterPage(
                          deviceId: widget.deviceId,
                          hasDynamicMemory:
                              entry.capabilities & Capability.dynamicMemory !=
                              0,
                          hasRenderService:
                              entry.capabilities & Capability.render != 0,
                        ),
                      ),
                      // The .DI controls layer (core/di_file.dart): the controls a device's own
                      // `.DI` file describes over its DYNAMIC blocks. Only a device with dynamic
                      // memory can carry one, so a static-only device shows no Controls tile.
                      if (entry.capabilities & Capability.dynamicMemory != 0)
                        _serviceTile(
                          context,
                          Icons.tune,
                          'Controls',
                          () => DiControlsPage(deviceId: widget.deviceId),
                        ),
                      _serviceTile(
                        context,
                        Icons.save_outlined,
                        'Storage',
                        () => StoragePage(deviceId: widget.deviceId),
                      ),
                      if (entry.capabilities &
                              (Capability.subscriptionRequest |
                                  Capability.subscriptionProvide) !=
                          0)
                        _serviceTile(
                          context,
                          Icons.sync_alt,
                          'Subscriptions',
                          () => SubscriptionsPage(
                            deviceId: widget.deviceId,
                            deviceName: entry.displayName,
                          ),
                        ),
                      if (entry.capabilities & Capability.scripts != 0)
                        _serviceTile(
                          context,
                          Icons.code,
                          'Scripts',
                          () => ScriptsPage(
                            deviceId: widget.deviceId,
                            deviceName: entry.displayName,
                          ),
                        ),
                      // The render service: a display's stack, its instruction list and the one
                      // compound preview of every display that draws it. Gated on the device's own
                      // capability word - a device that does not state the service is never asked
                      // (Render.md "Service", `renderServiceAbsence`).
                      if (entry.capabilities & Capability.render != 0)
                        _serviceTile(
                          context,
                          Icons.grid_on,
                          'Render',
                          () => RenderBuffersPage(
                            deviceId: widget.deviceId,
                            deviceName: entry.displayName,
                          ),
                        ),
                      // The Bluetooth panel: the BLE Settings block (0x0B). Like WiFi it is
                      // gated on the device's own enumeration - a non-core device carries no
                      // such block, and a tile for one would open an empty page.
                      if (_hasBleBlock)
                        _serviceTile(
                          context,
                          Icons.bluetooth,
                          'Bluetooth',
                          () => BleSecurityPage(deviceId: widget.deviceId),
                        ),
                      // WiFi Settings is a compile-in firmware option, off by default: the
                      // tile exists only for a device that actually enumerates the block, so a
                      // stock core shows no WiFi entry (and no empty panel behind one).
                      if (_hasWifiBlock)
                        _serviceTile(
                          context,
                          Icons.wifi,
                          'WiFi',
                          () => WifiPage(deviceId: widget.deviceId),
                        ),
                      if (entry.isCore) ...[
                        _serviceTile(
                          context,
                          Icons.format_list_numbered,
                          'SN Database',
                          () => const SndbPage(),
                        ),
                        // The log DATABASE lives on cores only (Docs/Services/
                        // Log Handler.md); non-core views get no logs entry.
                        _serviceTile(
                          context,
                          Icons.article_outlined,
                          'Logs',
                          () => LogViewerPage(deviceId: widget.deviceId),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
      ),
    );
  }

  Widget _serviceTile(
    BuildContext context,
    IconData icon,
    String title,
    Widget Function() page,
  ) {
    return ListTile(
      dense: true,
      leading: Icon(icon),
      title: Text(title),
      trailing: const Icon(Icons.chevron_right),
      onTap: () =>
          Navigator.of(context).push(MaterialPageRoute(builder: (_) => page())),
    );
  }
}

/// The Device view's app-bar title (Docs/App/Device view.md): the device's
/// reported name with the rename mark beside it, the whole thing tappable.
///
/// The name is the part that gives way: it takes whatever width the bar has left
/// and ellipsizes, and the mark keeps its [_editIconSize] slot, so a long name
/// ellipsizes instead of overflowing the title row.
class DeviceTitle extends StatelessWidget {
  const DeviceTitle({super.key, required this.name, this.onTap});

  final String name;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(width: Spacing.sm),
          const Icon(Icons.edit, size: _editIconSize),
        ],
      ),
    );
  }
}

class RenameField extends StatefulWidget {
  final String currentName;
  final ValueChanged<String?> onDone;

  const RenameField({
    super.key,
    required this.currentName,
    required this.onDone,
  });

  @override
  State<RenameField> createState() => _RenameFieldState();
}

class _RenameFieldState extends State<RenameField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.currentName,
  );

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: _controller,
            autofocus: true,
            maxLength: 16, // docs: the System Name field is 16 bytes
            decoration: const InputDecoration(hintText: 'Device name'),
            onSubmitted: widget.onDone,
          ),
        ),
        IconButton(
          icon: const Icon(Icons.check, color: kSuccess),
          onPressed: () => widget.onDone(_controller.text.trim()),
        ),
        IconButton(
          icon: const Icon(Icons.close, color: kError),
          onPressed: () => widget.onDone(null),
        ),
      ],
    );
  }
}
