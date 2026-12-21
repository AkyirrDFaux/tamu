import 'package:material_ui/material_ui.dart';

import 'core/connection.dart';
import 'core/diagnostics.dart';
import 'core/script_source_store.dart';
import 'core/settings.dart';
import 'ui/backup_page.dart';
import 'ui/connection_page.dart';
import 'ui/devices_page.dart';
import 'ui/notice_host.dart';
import 'ui/settings_page.dart';
import 'ui/theme.dart';
import 'ui/unsaved_settings_watcher.dart';
import 'ui/update_page.dart';
import 'ui/widgets.dart';

void main() async {
  // path_provider (Android settings) and the plugin channels need the binding.
  WidgetsFlutterBinding.ensureInitialized();
  // Surface widget/build errors in the app's Log page (helps diagnose a dialog that throws,
  // which otherwise shows as a frozen dimmed screen).
  final previousOnError = FlutterError.onError;
  FlutterError.onError = (details) {
    AppDiagnostics.log('app', 'Flutter error: ${details.exceptionAsString()}');
    previousOnError?.call(details);
  };
  // Load persisted settings (autoconnect target etc.) before the UI starts.
  await AppSettings.instance.load();
  // The app's own record of each script's source, so a stored script can be reopened (`Docs/`
  // leaves the description payload open and no device-side sidecar is allowed).
  await ScriptSourceStore.instance.load();
  runApp(const TamuApp());
}

class TamuApp extends StatelessWidget {
  const TamuApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Tamu',
      theme: buildTheme(),
      themeMode: ThemeMode.dark,
      // Every route - pages, pushed editors, dialogs - is wrapped so the app's one
      // in-app notice gets a strip of its own below the page instead of a snack bar
      // floating over it (ui/notice_host.dart).
      builder: noticeHostBuilder,
      home: const ShellPage(),
    );
  }
}

/// Top-level layout (Docs/App/General info.md):
/// Connection, Devices, Update, Backup, Settings.
class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _index = 0;

  /// Tabs built so far. [IndexedStack] builds every child eagerly, so unvisited tabs
  /// are replaced with an empty placeholder until first selected (a lazily-built shell).
  final Set<int> _visited = {0};

  static const _pages = [
    ConnectionPage(),
    DevicesPage(),
    UpdatePage(),
    BackupPage(),
    SettingsPage(),
  ];

  static const _icons = [
    Icons.link,
    Icons.device_hub,
    Icons.system_update_alt,
    Icons.settings_backup_restore,
    Icons.settings,
  ];

  static const _labels = [
    'Connection',
    'Devices',
    'Update',
    'Backup',
    'Settings',
  ];

  void _select(int i) {
    setState(() {
      _index = i;
      _visited.add(i);
    });
    ShellTabs.instance.update(i);
    shellScaffoldKey.currentState?.closeDrawer();
  }

  Widget _linkBadge({double iconSize = 24, bool withLabel = false}) {
    final connected = ConnectionManager.instance.isConnected;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.developer_board,
          size: iconSize,
          color: connected ? kOrange : Colors.white38,
        ),
        if (withLabel)
          Text(
            connected ? 'LINK' : 'OFF',
            style: TextStyle(
              fontSize: 10,
              color: connected ? kOrange : Colors.white38,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final compact = ShellLayout.isCompact(context);
    final content = IndexedStack(
      index: _index,
      children: [
        for (var i = 0; i < _pages.length; i++)
          _visited.contains(i) ? _pages[i] : const SizedBox.shrink(),
      ],
    );
    return Scaffold(
      key: shellScaffoldKey,
      // A window that cannot fit the rail on both axes (too narrow, or too short
      // for its five labelled destinations) gets the drawer; otherwise the rail
      // stays visible.
      drawer: compact ? _buildDrawer() : null,
      // The watcher is a pass-through: it raises the app-wide notices about unsaved
      // device settings (which outlive the panel that made them) and draws the shell
      // unchanged (ui/unsaved_settings_watcher.dart).
      body: UnsavedSettingsWatcher(
        child: compact
            ? SafeArea(child: content)
            : Row(
                children: [
                  ListenableBuilder(
                    listenable: ConnectionManager.instance,
                    builder: (context, _) => NavigationRail(
                      selectedIndex: _index,
                      onDestinationSelected: (i) {
                        setState(() {
                          _index = i;
                          _visited.add(i);
                        });
                        ShellTabs.instance.update(i);
                      },
                      labelType: NavigationRailLabelType.all,
                      leading: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: _linkBadge(withLabel: true),
                      ),
                      destinations: const [
                        NavigationRailDestination(
                          icon: Icon(Icons.link),
                          label: Text('Connection'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.device_hub),
                          label: Text('Devices'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.system_update_alt),
                          label: Text('Update'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.settings_backup_restore),
                          label: Text('Backup'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.settings),
                          label: Text('Settings'),
                        ),
                      ],
                    ),
                  ),
                  const VerticalDivider(width: 1),
                  Expanded(child: content),
                ],
              ),
      ),
    );
  }

  Widget _buildDrawer() {
    return Drawer(
      child: SafeArea(
        child: Column(
          children: [
            ListenableBuilder(
              listenable: ConnectionManager.instance,
              builder: (context, _) => Padding(
                padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
                child: Row(
                  children: [
                    _linkBadge(iconSize: 30),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        ConnectionManager.instance.isConnected
                            ? 'Link established'
                            : 'Not connected',
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            for (var i = 0; i < _pages.length; i++)
              ListTile(
                leading: Icon(_icons[i], color: _index == i ? kOrange : null),
                title: Text(_labels[i]),
                selected: _index == i,
                onTap: () => _select(i),
              ),
          ],
        ),
      ),
    );
  }
}
