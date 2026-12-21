import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../core/block_registry.dart';
import '../core/connection.dart';
import '../core/device_backup.dart';
import '../core/dynamic_names.dart' show DynamicBlockNames;
import '../core/register_client.dart';
import '../core/render_client.dart' show renderServiceAbsenceText;
import '../core/render_dict.dart'
    show
        geometryDictType,
        geometryKeysForShape,
        isRenderDictType,
        renderDictKeyName,
        renderKeyFieldInfo,
        textureKeysForType;
import '../core/script_file.dart' show ScriptField;
import '../core/system_schema.dart';
import '../core/storage_client.dart'
    show FileRead, FileReadFault, StorageClient, normalizeFileName;
import '../core/types.dart';
import '../core/notice.dart';
import '../core/orientation.dart' show eulerFromOrientationBytes;
import '../core/unsaved_settings.dart';
import 'dialogs.dart';
import 'formatters.dart';
import 'loading.dart';
import 'register_backup_view.dart';
import 'theme.dart';
import 'unsaved_settings_panel.dart';
import 'value_editor.dart' show showValueEditor;
import 'viewer_kit.dart';
import 'wait.dart';
import 'widgets.dart';

part 'register_page_tiles.dart';
part 'register_page_edit.dart';

/// The Register tree's label column widths: a field row and its nested key/member
/// rows align their labels on one column.
const double _labelColumnWidth = 120;
const double _memberLabelWidth = 100;
const double _keyLabelWidth = 90;

/// Register service view (Docs/App/Service views/Register.md):
/// System block, static blocks, and dynamic memory.
class RegisterPage extends StatefulWidget {
  final int deviceId;
  final bool hasDynamicMemory;

  /// Whether the device states the render service (`Capability.render`).
  ///
  /// A device whose `cap` word lacks it has no render buffers: the display block's field 2 then
  /// names a stack nothing on the device can show or edit, and the tree says so ONCE, with that
  /// consequence, instead of leaving the row silently blank. The tree itself still works - every
  /// other field is the register's as usual.
  final bool hasRenderService;

  /// Test seam: the refresh paths only run on a live link
  /// (`ConnectionManager.instance.isConnected`), which a widget test cannot fake. Defaults to
  /// the real manager.
  final bool Function()? isConnected;

  /// Test seam: how the page builds its register client. Defaults to a real [RegisterClient].
  final RegisterClient Function(int deviceId)? clientFactory;

  /// Test seam: the store the page records an unsaved `Persistent` write in. Defaults to the
  /// app's ([UnsavedSettings.instance]), whose state belongs to the device and not to this page.
  final UnsavedSettings? unsaved;

  const RegisterPage({
    super.key,
    required this.deviceId,
    this.hasDynamicMemory = true,
    this.hasRenderService = true,
    this.isConnected,
    this.clientFactory,
    this.unsaved,
  });

  @override
  State<RegisterPage> createState() => _RegisterPageState();
}

class _RegisterPageState extends State<RegisterPage>
    with
        AutoRefreshMixin<RegisterPage>,
        WidgetsBindingObserver,
        UnsavedSettingsPanel<RegisterPage> {
  late final RegisterClient _client =
      (widget.clientFactory ?? (int id) => RegisterClient(deviceId: id))(
        widget.deviceId,
      );

  /// Stores [type, instance, meta, name] for each block
  List<({int type, int inst, ValueInfo meta, String name})?>? _blockMetas;
  final Map<int, Map<int, ({ValueInfo meta, List<int> value})?>> _fieldCache =
      {};
  final Map<int, List<int>> _dynamicFields = {};
  final Map<int, Map<int, List<int>>> _dynamicKeys = {};

  /// Each dynamic block's row names, from its `.DN_<hex2>` file (`dynamic_names.dart`), by the
  /// block's global index.
  ///
  /// The register carries no name for a dynamic row and its `.DT_` table has none (firmware card
  /// t_4d44fe39), so this file is the ONLY place a row's name can come from: a screen that never
  /// reads it can only print `Field k`. An entry is read when the block's rows are first loaded and
  /// dropped on every topology read, so a name written since (a rename, a Save All) is picked up
  /// without the values tick paying for a file read every half second.
  final Map<int, DynamicBlockNames?> _dynamicNames = {};

  /// Why a dynamic block's name file was not applied, by the block's global index - a note printed
  /// with the block's rows, never an error: the rows are drawn, addressed by number.
  final Map<int, String> _dynamicNameNotes = {};

  /// Script blocks (the Scripts range 0x3F4-0x3F7): cacheKey -> field -> keys/entity indexes.
  final Map<int, Map<int, List<int>>> _scriptKeys = {};
  String? _error;
  final Set<int> _expanded = {};
  bool _refreshing = false;

  /// When the tree on screen was last read from the device.
  ///
  /// A refresh that fails keeps the tree (dropping it would claim the device carries no blocks)
  /// but must not let it pass as current, so the stale banner names this moment. Null before the
  /// first successful topology read - there is then no tree to age.
  DateTime? _topologyReadAt;

  bool get _connected =>
      (widget.isConnected ?? (() => ConnectionManager.instance.isConnected))();
  bool _busy = false;
  bool _editMode = false;

  // The unsaved-writes half ([UnsavedSettingsPanel]). A `Persistent` write this page makes lands
  // in the device's RAM like a settings panel's does, so it is recorded in the device's store and
  // spoken for the same ways: the strip above the list, the leave prompt, the save action.

  @override
  UnsavedSettings get unsavedStore =>
      widget.unsaved ?? UnsavedSettings.instance;

  @override
  int get unsavedDeviceId => widget.deviceId;

  @override
  RegisterClient get unsavedClient => _client;

  @override
  bool get unsavedConnected => _connected;

  /// The app's connection, or null when the page was given its own link state: a test that
  /// supplies [RegisterPage.isConnected] also keeps its fake request channel, because touching the
  /// singleton would install the real connection over it.
  ConnectionManager? get _appLink =>
      widget.isConnected == null ? ConnectionManager.instance : null;

  @override
  Listenable? get unsavedLink => _appLink;

  @override
  void unsavedLinkRestored() => unawaited(_refreshAll());

  /// Docs/App/Service views/Register.md: a Current/Backup view toggle in the appbar.
  /// Current shows the live RAM values; Backup shows what a Save persisted (decoded from
  /// the device's `.SV` / .DT_ / .DV_ files).
  RegisterViewMode _viewMode = RegisterViewMode.current;
  DeviceBackup? _backup;
  bool _backupBusy = false;
  String? _backupError;

  /// The static blocks' persistent fields, read from the device (the `.SV` layout source).
  /// Re-read with the topology so the app never mirrors the firmware's compile-time table.
  StaticFieldLayout _staticFields = const {};

  /// What the page is reading: the register tree (a panel before the first tree, a band over it
  /// afterwards) and the stored backup (its files, one at a time, with their fragments).
  final WaitController _wait = WaitController();

  @override
  void dispose() {
    unsavedDispose();
    _wait.dispose();
    super.dispose();
  }

  /// Reads the static field layout once per topology generation.
  Future<StaticFieldLayout> _ensureStaticFields() async {
    if (_staticFields.isEmpty) {
      _staticFields = await _client.readStaticFieldLayout();
    }
    return _staticFields;
  }

  bool get _backupMode => _viewMode == RegisterViewMode.backup;

  /// Runs a long operation (Save/Recall) with the busy spinner shown in the app bar.
  Future<bool> _withBusy(Future<bool> Function() task) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      return await task();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    unsavedInit();
    _refreshAll();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // Docs/App/Service views/Register.md: the memory view auto-refreshes at 0.5 s.
      if (mounted) applyAuto(const Duration(milliseconds: 500));
    });
  }

  /// The auto-refresh re-reads the topology every this many ticks (counted rather than timed,
  /// so it is deterministic and does not depend on the wall clock).
  static const int _topologyEveryTicks = 10;
  int _ticksSinceTopology = 0;

  /// The auto-refresh (docs: "automatically refreshes the visible view") re-reads *values*
  /// only. The block/field **topology** is re-read every [_topologyEveryTicks] ticks:
  /// enumerating the types, the instances and a meta per block is ~8-12 bus round-trips for
  /// data that only changes when a block or field is created, deleted, reordered or re-typed -
  /// and every one of those paths refreshes explicitly anyway. A view with nothing expanded
  /// therefore costs no traffic at all.
  @override
  Future<void> onAutoRefresh() async {
    if (_backupMode || !_connected) {
      await _refreshAll();
      return;
    }
    if (_ticksSinceTopology >= _topologyEveryTicks) {
      await _refreshAll();
    } else {
      _ticksSinceTopology++;
      await _refreshValuesOnly();
    }
  }

  /// Re-reads the visible blocks' values without touching the block/field topology.
  Future<void> _refreshValuesOnly() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      await _loadVisibleFields();
    } finally {
      _refreshing = false;
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    showNotice(message);
  }

  /// State update used by the part-file extensions: `setState` is @protected and an
  /// extension is not a subclass of State, so the tiles/edit actions go through here.
  void _rebuild(VoidCallback fn) => setState(fn);

  /// Full refresh: re-reads the block/field topology *and* the visible values.
  Future<void> _refreshAll() async {
    if (_refreshing) return;
    _refreshing = true;
    // The band is for a wait with nothing to show yet. The 5.5 s topology tick re-reads on its own
    // schedule, and a bar flashing on every tick would be noise, so only a first read (or a
    // Backup view with no decoded backup) opens a wait here.
    if (_backupMode ? _backup == null : _blockMetas == null) {
      _wait.begin(
        _backupMode ? 'Reading the stored backup' : 'Reading the register tree',
      );
    }
    try {
      if (!_connected) return;
      if (_backupMode) {
        // In Backup view the data on show is the stored data, so a refresh reloads it.
        await _loadBackup();
        return;
      }
      // A loaded script has no register block any more (firmware t_0f9e4c89): the walk lists the
      // blocks the register actually carries, and the Script service's own list is where a script
      // appears (card t_537d3062).
      final read = await _client.readBlocks();
      if (!mounted) return;
      // A block type lands in `unreadTypes` when an instance's metadata read came back with no
      // answer. That is not "the device carries fewer blocks": it is a topology read that did
      // not finish, so the tree would silently lose blocks and read as current.
      final blocks = read?.blocks;
      final unread = read?.unreadTypes ?? const <int>{};
      if (blocks == null || unread.isNotEmpty) {
        // The tree that is already on screen is KEPT: replacing it with an error page would
        // claim the device carries no blocks, and dropping it silently would leave an old tree
        // looking current. It is marked stale with the moment it was read, and the reason is
        // shown with the retry that re-reads the topology.
        setState(() {
          _error = blocks == null
              ? 'The device did not respond to the topology read'
              : 'The device did not answer for '
                    '${unread.map(blockTypeLabel).join(', ')}, so this tree is '
                    'incomplete';
          // Re-read the topology on the normal cadence rather than on every 0.5 s value tick:
          // the device is not answering, and a failed refresh must not become a poll storm.
          _ticksSinceTopology = 0;
        });
        return;
      }
      _error = null;
      _topologyReadAt = DateTime.now();
      _ticksSinceTopology = 0;
      // Preserve cache for blocks that still exist
      final newMetas = <({int type, int inst, ValueInfo meta, String name})?>[];
      final oldCache =
          Map<int, Map<int, ({ValueInfo meta, List<int> value})?>>.from(
            _fieldCache,
          );
      _fieldCache.clear();
      for (final b in blocks) {
        final cacheKey = (b.type << 8) | b.inst;
        if (oldCache.containsKey(cacheKey)) {
          _fieldCache[cacheKey] = oldCache[cacheKey]!;
        }
        newMetas.add(b);
      }
      _blockMetas = newMetas;
      // The row names are read beside the topology for the same reason the topology is: a name
      // file, and the table its hash must match, are a statement about the table on the device
      // NOW. Dropping the cache here makes the next row load read them again; the values tick
      // (which does not get here) keeps using what it already has.
      _dynamicNames.clear();
      _dynamicNameNotes.clear();
      _staticFields = const {}; // re-read the layout with the new topology
      await _ensureStaticFields();
      await _loadVisibleFields();
    } finally {
      _refreshing = false;
      _wait.end();
    }
  }

  Future<void> _loadVisibleFields() async {
    if (_backupMode) {
      return; // Backup view renders the decoded backup, not live fields.
    }
    final blocks = _blockMetas;
    if (blocks == null) return;
    final open = [
      for (var i = 0; i < blocks.length; i++)
        if (_expanded.contains(i) && blocks[i] != null) i,
    ];
    var done = 0;
    for (var i = 0; i < blocks.length; i++) {
      if (!_expanded.contains(i)) continue;
      final block = blocks[i];
      if (block != null) {
        done++;
        // Items of N over the expanded blocks, which is what a refresh of the visible fields
        // actually costs: each one walks its fields and their keys.
        _wait.step(
          label: 'Reading ${block.name}',
          completed: done,
          total: open.length,
        );
        await _loadBlockFields(
          block.type,
          block.inst,
          block,
          forceRefresh: true,
        );
        if (i < blocks.length - 1) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
      }
    }
    if (mounted) setState(() {});
  }

  /// Switches the Current/Backup view (docs Register.md appbar). Entering Backup reads the
  /// stored values; returning to Current drops the live cache so a Recall is picked up.
  Future<void> _setViewMode(RegisterViewMode mode) async {
    if (mode == _viewMode) return;
    setState(() {
      _viewMode = mode;
      if (mode == RegisterViewMode.current) _fieldCache.clear();
    });
    if (mode == RegisterViewMode.backup) {
      await _loadBackup();
    } else {
      await _refreshAll();
    }
  }

  /// Reads and decodes the device's backup files: `.SV` for the static/System fields
  /// and `.DT_`/`.DV_` for each dynamic slot (docs Register.md "Save").
  ///
  /// Every read goes through the ONE shared whole-file reader ([StorageClient.readFileWhole] /
  /// [StorageClient.readFileTableResult]), and the three cases are kept apart: an absent file is a
  /// backup step that was simply never saved (the rows print "not backed up"), while a read that
  /// FAILED or came back PARTIAL is an error with the reason and a retry - never an empty backup
  /// table, which would read as "this device has nothing saved".
  Future<void> _loadBackup() async {
    if (_backupBusy) return;
    setState(() {
      _backupBusy = true;
      _backupError = null;
    });
    // This wait is opened HERE, so it is closed HERE on every exit - the success, the error and the
    // exception alike. The error state's own Retry ([_backupBody]) calls this method directly
    // rather than going through [_refreshAll], so leaving the end to that caller's `finally` kept a
    // frozen "Reading the stored backup" band over a table that had already loaded.
    _wait.begin('Reading the stored backup');
    try {
      final store = StorageClient(deviceId: widget.deviceId);
      final table = await store.readFileTableResult(
        onProgress: (received, total) =>
            _wait.step(note: 'file table: fragment $received of $total'),
      );
      if (!table.ok && !table.absent) {
        if (!mounted) return;
        setState(
          () => _backupError =
              table.detail ?? 'The file table could not be read.',
        );
        return;
      }
      List<int>? sv;
      final tables = <int, List<int>>{};
      final values = <int, List<int>>{};
      final failures = <String>[];
      final wanted = table.recordsOrEmpty.where((f) {
        final name = normalizeFileName(f.name).toUpperCase();
        return name == '.SV' ||
            name.startsWith('.DT_') ||
            name.startsWith('.DV_');
      }).toList();
      var fileIndex = 0;
      for (final f in table.recordsOrEmpty) {
        final name = normalizeFileName(f.name).toUpperCase();
        final isSv = name == '.SV';
        final isDynamic = name.startsWith('.DT_') || name.startsWith('.DV_');
        if (!isSv && !isDynamic) continue;
        var slot = 0;
        if (isDynamic) {
          final parsed = int.tryParse(name.substring(4).trim(), radix: 16);
          if (parsed == null) continue;
          slot = parsed;
        }
        fileIndex++;
        // Items of N over the backup files, with the file's own fragment count underneath.
        _wait.step(
          label: 'Reading $name (${formatFileSize(f.size)})',
          completed: fileIndex,
          total: wanted.length,
        );
        final read = await store.readFileWhole(
          f.name,
          size: f.size,
          onProgress: (received, total) =>
              _wait.step(note: '$name: fragment $received of $total'),
        );
        if (read.absent) {
          // The record vanished between the table read and the read itself: that step is not
          // stored, which is a device state, not a failure.
          continue;
        }
        if (!read.ok) {
          failures.add(read.detail ?? 'Could not read ${f.name}.');
          continue;
        }
        if (isSv) {
          sv = read.bytes;
        } else if (name.startsWith('.DT_')) {
          tables[slot] = read.bytes!;
        } else {
          values[slot] = read.bytes!;
        }
      }
      if (failures.isNotEmpty) {
        // A partial backup decoded as if it were the whole thing is the defect: say which files
        // failed and let the retry re-ask, instead of showing "not backed up" for them.
        if (!mounted) return;
        setState(
          () => _backupError =
              'Some backup files could not be read, so the stored values are '
              'unknown: ${failures.join(' ')}',
        );
        return;
      }
      // `.SV` is a raw mirror of the static persistent space, so the registry must be the same
      // ordered list the layout is computed from: every non-System block, in page order.
      final registry = _staticRegistry;
      final dynamic = <int, ({List<int> table, List<int> values})>{
        for (final slot in tables.keys)
          slot: (table: tables[slot]!, values: values[slot] ?? const []),
      };
      final decoded = DeviceBackup.decode(
        sv: sv,
        staticRegistry: registry,
        staticFields: await _ensureStaticFields(),
        dynamic: dynamic,
        hasNetId: _hasNetId,
      );
      if (!mounted) return;
      setState(() => _backup = decoded);
    } catch (e) {
      if (!mounted) return;
      setState(() => _backupError = '$e');
    } finally {
      _wait.end();
      if (mounted) setState(() => _backupBusy = false);
    }
  }

  /// Recalls one stored field into RAM (the Backup view's per-entry button). The wire only
  /// carries `Recall All`, so a single recall is a register write of the stored value.
  Future<void> _recallBackupField(
    int blockType,
    int inst,
    int field,
    int key,
  ) async {
    final ok = await _withBusy(
      () => _writeStoredFieldToRam(blockType, inst, field, key),
    );
    if (ok) _forgetUnsavedField(blockType, inst, field);
    _snack(ok ? 'Recalled' : 'Recall failed');
    if (ok && mounted) {
      // The live cache no longer matches RAM; drop the recalled entry (dynamic entries are
      // cached at field*256 + key, static/System entries at the field index).
      final entryKey = isDynamicType(blockType) ? field * 256 + key : field;
      setState(() => _fieldCache[(blockType << 8) | inst]?.remove(entryKey));
    }
  }

  /// The static registry the `.SV` layout is computed from: every non-System block, in
  /// enumeration order (the same list the backup decoder is given).
  List<({int type, int inst})> get _staticRegistry =>
      staticRegistryOf(_blockMetas);

  /// The device has the System NetID field (a core) when its System block reports >= 8 fields;
  /// it changes the System segment size in the `.SV` space.
  bool get _hasNetId => hasNetIdFor(_blockMetas);

  /// Reads one storage file through the ONE shared tolerant reader, keeping its three cases.
  ///
  /// The file table tells the size to check the reply against and whether the file is there at
  /// all: a name the table does not carry is [FileReadFault.absent] (a legitimate empty - a
  /// backup step never saved), while a failed or partial read keeps the reader's sentence.
  Future<FileRead> _readFile(String name) async {
    final store = StorageClient(deviceId: widget.deviceId);
    final table = await store.readFileTableResult();
    if (!table.ok) {
      return FileRead(
        name: name,
        fault: table.fault ?? FileReadFault.failed,
        detail: table.fault == FileReadFault.absent
            ? 'The device holds no file "$name".'
            : (table.detail ?? 'The file table could not be read.'),
        attempts: table.attempts,
      );
    }
    final key = normalizeFileName(name).toUpperCase();
    for (final f in table.recordsOrEmpty) {
      if (normalizeFileName(f.name).toUpperCase() == key) {
        return store.readFileWhole(f.name, size: f.size);
      }
    }
    return FileRead(
      name: name,
      fault: FileReadFault.absent,
      detail: 'The device holds no file "$name".',
      attempts: table.attempts,
    );
  }

  /// Writes one field's live value into its backup file - the app-side half of a partial save
  /// (docs Register.md: "partial saving ... app with direct file writes"). `.SV` for the
  /// System/static fields, at the field's computed offset; `.DV_<xx>` for a dynamic entry.
  Future<bool> _writeFieldToBackup(
    int blockType,
    int inst,
    int field,
    int key,
  ) async {
    final cacheKey = (blockType << 8) | inst;
    final isDynamic = isDynamicType(blockType);
    final live = _fieldCache[cacheKey]?[isDynamic ? field * 256 + key : field];
    if (live == null) return false; // the live value has to be known to save it
    final store = StorageClient(deviceId: widget.deviceId);

    if (isDynamic) {
      final suffix = inst.toRadixString(16).toUpperCase().padLeft(2, '0');
      final tableRead = await _readFile('.DT_$suffix');
      final valuesRead = await _readFile('.DV_$suffix');
      // Both files are needed to rewrite the table: a FAILED read is not an empty one, or the
      // save would write a blank over the entries the device does hold.
      if (!tableRead.ok) return false;
      if (valuesRead.failed || valuesRead.partial) return false;
      final table = decodeDynamicTable(tableRead.bytes!);
      if (table == null) return false;
      final next = dvSaveField(
        table,
        valuesRead.bytes ?? const [],
        field,
        key,
        live.value,
      );
      if (next == null) return false;
      return store.writeFile('.DV_$suffix', next);
    }

    // `.SV` is the raw static persistent space: write the field at its computed offset.
    final layout = StaticSpaceLayout.fromRegistry(
      _staticRegistry,
      await _ensureStaticFields(),
      hasNetId: _hasNetId,
    );
    final size = layout.sizeOf(blockType, field);
    if (size == null) return false;
    var value = live.value;
    if (value.length < size) {
      // Fixed-size character fields are null-padded on the wire (Docs/Services/Register.md);
      // numeric buffers stay 0.
      value = [...value, ...List<int>.filled(size - value.length, 0)];
    }
    final svRead = await _readFile('.SV');
    // An ABSENT `.SV` is a first save (there is nothing to preserve); a failed or partial one is
    // NOT an empty space - writing a blank over it would erase the device's stored values.
    if (svRead.failed || svRead.partial) return false;
    final sv = svRead.bytes ?? const <int>[];
    final next = svSaveField(sv, layout, blockType, inst, field, value);
    if (next == null) return false;
    return store.writeFile('.SV', next);
  }

  /// Writes one stored value back into RAM with a register write - the app-side half of a
  /// partial recall.
  Future<bool> _writeStoredFieldToRam(
    int blockType,
    int inst,
    int field,
    int key,
  ) async {
    final backup = _backup;
    if (backup == null) return false;
    final isDynamic = isDynamicType(blockType);
    final stored = isDynamic
        ? backup.dynamicField(inst, field, key)
        : backup.staticField(
            blockType == systemBlockTypeValue ? 0 : blockType,
            inst,
            field,
          );
    if (stored == null || stored.value.isEmpty) return false;
    final meta = ValueInfo(
      type: stored.meta.type,
      flags: stored.meta.flags,
      key: key,
      size: stored.value.length,
    );
    if (isDynamic) {
      final block = await _client.readDynamicBlockMeta(inst);
      if (block == null) return false;
      return await _client.writeDynamicEntry(
            block,
            field,
            key,
            meta,
            stored.value,
          ) !=
          null;
    }
    return await _client.writeBlockField(
          blockType,
          inst,
          field,
          key,
          meta,
          stored.value,
        ) !=
        null;
  }

  /// Persists the whole device to its backup (CID 5 "Save All", docs Register.md): the System
  /// block's persistent fields, every static block, and every dynamic block's .DT_/.DV_ files.
  ///
  /// Save All is also what writes a dynamic block's `.DT_`, so the app's `.DN_` name file is
  /// written by the client right after it ([RegisterClient.saveDynamicNames]); its notes are the
  /// blocks whose names could not be put beside their table, and they are said here rather than
  /// lost.
  Future<bool> _saveAll() async {
    final ok = await _client.saveAll();
    if (ok && _client.lastNameNotes.isNotEmpty) {
      showNotice(_client.lastNameNotes.join('\n'), tone: NoticeTone.warning);
    }
    return ok;
  }

  /// The entries the settings panels hold for this device, named, or null when there are none.
  String? get _unsavedFields => unsavedDirty ? unsavedDescription : null;

  /// Save All, then the panels' half of it: `Enabled`, `Display name` and `SSID` written from a
  /// settings panel are held in `core/unsaved_settings.dart` until a Save All confirms them, and
  /// this button sends the same CID 5. So the entries are read back here rather than assumed
  /// saved - the same confirmation a panel's own Save all ends on.
  Future<bool> _saveAllWithConfirm() async {
    if (!await _saveAll()) return false;
    final outcome = await confirmPendingSettings(
      _client,
      deviceId: widget.deviceId,
      store: unsavedStore,
    );
    if (!outcome.clean) {
      showNotice(outcome.message, tone: NoticeTone.warning);
    }
    return true;
  }

  /// Recalls the whole device from its backup (CID 4 "Recall All").
  Future<bool> _recallAll() => _client.recallAll();

  /// Recall All loads `.SV` over the RAM copy, so it discards exactly the writes the settings
  /// panels still hold: their records go with the values, and the user is told which ones.
  ///
  /// This is why nothing else in the app sends CID 4 (`core/unsaved_settings.dart`): a reload must
  /// not be fired between a write and its save behind the user's back.
  Future<bool> _recallAllWithDiscard() async {
    final discarded = _unsavedFields;
    if (!await _recallAll()) return false;
    unsavedStore.clearDevice(widget.deviceId);
    if (discarded != null) {
      showNotice(
        'Recalled the saved values: the unsaved change to $discarded is gone, because the device '
        'loaded its backup over it.',
        tone: NoticeTone.warning,
      );
    }
    return true;
  }

  /// The record of an unsaved write ends where the app itself writes the field into `.SV` or reads
  /// `.SV` back over it: both change what the device holds for that field.
  void _forgetUnsavedField(int blockType, int inst, int field) =>
      unsavedStore.resolveField(
        widget.deviceId,
        blockType: blockType,
        inst: inst,
        field: field,
      );

  /// Whether a register-editor write to this field is one Save All could make durable.
  ///
  /// Only a `Persistent` field is mirrored into the device's backup, so only that write is a
  /// change a reset would revert and a Save All would keep - the state this page records.
  ///
  /// Two write paths are deliberately outside it. A dynamic row is one of many keys of one field
  /// and the store clears an entry by field (`resolveField`, which this page's own per-row Save
  /// uses), so saving one key would clear another's; a dynamic row's durable form is its `.DV_`
  /// file, written by that row's Save. A script entry is the running script's own register, saved
  /// with the script and never by CID 5 - an entry there could not be cleared by any save action.
  bool _persistsWithSaveAll(int blockType, ValueInfo meta) =>
      meta.persistent && !isDynamicType(blockType) && !isScriptType(blockType);

  /// Records a register-editor write of a `Persistent` static field: the value is in the device's
  /// RAM and only Save All writes `.SV` (E71), exactly like a settings panel's write.
  ///
  /// [fieldName] is the name this page prints on the row, so the strip and the leave dialog say
  /// what the user is looking at ("Display name", not "field 1").
  void _markUnsavedField({
    required int blockType,
    required int inst,
    required int field,
    required int key,
    required ValueInfo meta,
    required List<int> bytes,
    required String blockName,
    required String fieldName,
  }) {
    unsavedMark(
      PendingSetting(
        deviceId: widget.deviceId,
        blockName: blockName,
        blockType: blockType,
        inst: inst,
        field: field,
        fieldName: fieldName,
        meta: meta,
        bytes: List<int>.unmodifiable(bytes),
      ),
    );
  }

  /// Saves one persistent field to its backup (the docs' per-value Save). The wire only
  /// carries `Save All`, so this is the app-side half: see [_writeFieldToBackup].
  Future<void> _saveField(
    int blockType,
    int inst,
    ({int type, int inst, ValueInfo meta, String name})? block,
    int fieldIndex,
  ) async {
    final ok = await _withBusy(
      () => _writeFieldToBackup(blockType, inst, fieldIndex, 0),
    );
    // The app wrote the live value into `.SV` itself, so a settings-panel record of that field is
    // durable now.
    if (ok) _forgetUnsavedField(blockType, inst, fieldIndex);
    _snack(ok ? 'Saved' : 'Save failed');
  }

  /// Recalls one stored field into RAM (the docs' per-value Recall).
  Future<void> _recallField(
    int blockType,
    int inst,
    ({int type, int inst, ValueInfo meta, String name})? block,
    int fieldIndex,
  ) async {
    final ok = await _withBusy(
      () => _writeStoredFieldToRam(blockType, inst, fieldIndex, 0),
    );
    // A recall loads the stored value over the RAM copy: whatever was unsaved for this field is
    // gone, so the record of it goes too.
    if (ok) _forgetUnsavedField(blockType, inst, fieldIndex);
    _snack(ok ? 'Recalled' : 'Recall failed');
    if (ok) {
      await _loadBlockFields(blockType, inst, block, forceRefresh: true);
      if (mounted) setState(() {});
    }
  }

  /// Reads one dynamic block's `.DN_<hex2>` names, once per topology read.
  ///
  /// A block whose file is absent keeps a null entry: a block nobody has named yet is addressed by
  /// number and that is not a fault. A file that does not fit the table on the device (another
  /// revision, an unreadable one) is kept as a NOTE beside the rows.
  Future<void> _ensureDynamicNames(int instance) async {
    if (_dynamicNames.containsKey(instance)) return;
    final read = await _client.readDynamicNameFile(instance);
    _dynamicNames[instance] = read.names;
    if (read.fault != null) {
      _dynamicNameNotes[instance] = read.fault!;
    } else {
      _dynamicNameNotes.remove(instance);
    }
  }

  /// The stored name of one dynamic row, or '' when the block's file does not name it.
  String _dynamicRowName(int instance, int field, int key) =>
      _dynamicNames[instance]?.nameOf(field, key) ?? '';

  Future<void> _loadBlockFields(
    int blockType,
    int instance,
    ({int type, int inst, ValueInfo meta, String name})? block, {
    bool forceRefresh = false,
  }) async {
    if (block == null) return;
    final cacheKey = (blockType << 8) | instance;
    final cache = _fieldCache.putIfAbsent(cacheKey, () => {});
    final fields = _dynamicFields.putIfAbsent(instance, () => <int>[]);

    if (forceRefresh) {
      cache.clear();
      fields.clear();
    }

    /// Reads the pending (field, key) rows of this block, [blockReadBatch] at a time, and puts
    /// them in [cache]. One read per row in sequence is what made a dynamic block with 53
    /// rows take six seconds to open over Bluetooth (measured on the rig): the rows are
    /// independent, so their round trips overlap instead of queueing.
    Future<void> readRows(
      List<(int field, int key)> pending,
      Future<({ValueInfo meta, List<int> value})?> Function(int field, int key)
      read,
      void Function(
        (int field, int key) row,
        ({ValueInfo meta, List<int> value})? e,
      )
      store,
    ) async {
      for (
        var start = 0;
        start < pending.length;
        start += RegisterClient.blockReadBatch
      ) {
        final end = (start + RegisterClient.blockReadBatch).clamp(
          0,
          pending.length,
        );
        final group = pending.sublist(start, end);
        final results = await Future.wait([
          for (final row in group) read(row.$1, row.$2),
        ]);
        for (var i = 0; i < group.length; i++) {
          store(group[i], results[i]);
        }
      }
    }

    /// The (field -> keys) map of one enumeration reply: the device answers one word per row,
    /// the field in the high byte and the key in the low one. Both keyed branches below read the
    /// same reply shape.
    Map<int, List<int>> groupKeysByField(List<int> words) {
      final byField = <int, List<int>>{};
      for (final w in words) {
        final f = w >> 8;
        (byField[f] ??= <int>[]).add(w & 0xFF);
      }
      return byField;
    }

    /// Reads the pending (field, key) rows of this block into [cache]: a keyed row that no longer
    /// answers is removed, so the row does not keep a stale value.
    Future<void> readKeyedRows(List<(int, int)> pending) => readRows(
      pending,
      (f, key) => _client.readBlockField(blockType, instance, f, key),
      (row, entry) {
        if (entry != null) {
          cache[row.$1 * 256 + row.$2] = entry;
        } else {
          cache.remove(row.$1 * 256 + row.$2);
        }
      },
    );

    // Dynamic blocks use the flat Field&Key model: enumerate the distinct fields and
    // read every (field, key) entry (cached as cache[field*256 + key]).
    if (isDynamicType(blockType)) {
      // The rows' NAMES are the block's own `.DN_<hex2>` file and nothing else: the register
      // answers an empty name slot and the table carries none (firmware card t_4d44fe39). Without
      // this read a row can only be printed as `Field k`.
      await _ensureDynamicNames(instance);
      // One enumeration gives EVERY (field, key) row, so the key map is built from it instead
      // of asking the device once per field.
      final byField = groupKeysByField(
        await _client.enumerateFieldKeys(blockType, instance & 0x3F) ??
            const <int>[],
      );
      final fieldList = byField.keys.toList()..sort();
      fields
        ..clear()
        ..addAll(fieldList);
      final keyMap = _dynamicKeys.putIfAbsent(instance, () => {});
      for (final f in fieldList) {
        keyMap[f] = byField[f]!;
      }
      await readKeyedRows([
        for (final f in fieldList)
          for (final key in byField[f]!)
            if (forceRefresh || !cache.containsKey(f * 256 + key)) (f, key),
      ]);
      return;
    }

    // Script blocks (the Scripts range 0x3F4-0x3F7): keyed entries per category field. The Header (field 0) is
    // script metadata, not register content, so only the Input/Output/Variable/Constant
    // categories are exposed here.
    if (isScriptType(blockType)) {
      final keyMap = _scriptKeys.putIfAbsent(cacheKey, () => {});
      final byField = groupKeysByField(
        await _client.enumerateFieldKeys(blockType, instance) ?? const <int>[],
      );
      for (var f = ScriptField.input; f < block.meta.size; f++) {
        keyMap[f] = byField[f] ?? <int>[];
      }
      await readKeyedRows([
        for (var f = ScriptField.input; f < block.meta.size; f++)
          for (final key in byField[f] ?? const <int>[])
            if (forceRefresh || !cache.containsKey(f * 256 + key)) (f, key),
      ]);
      return;
    }

    final fieldCount = block.meta.size;
    if (blockType == 0) {
      final pending = <(int, int)>[
        for (var f = 0; f < fieldCount; f++)
          if (forceRefresh || !cache.containsKey(f))
            for (final key in systemKeysForField(f)) (f, key),
      ];
      final rows = <(int, int), ({ValueInfo meta, List<int> value})>{};
      await readRows(pending, (f, key) => _client.readField(f, key), (
        row,
        entry,
      ) {
        if (entry != null) rows[row] = entry;
      });
      for (var f = 0; f < fieldCount; f++) {
        final keys = systemKeysForField(f);
        final fieldMap = <int, ({ValueInfo meta, List<int> value})>{
          for (final key in keys)
            if (rows.containsKey((f, key))) key: rows[(f, key)]!,
        };
        if (fieldMap.isNotEmpty) {
          final primaryKey = keys.first;
          cache[f] = fieldMap[primaryKey] ?? fieldMap.values.first;
          for (final entry in fieldMap.entries) {
            if (entry.key != primaryKey) {
              // Use offset 256 to avoid collision with primary field indices (0-255)
              cache[256 + f * 256 + entry.key] = entry.value;
            }
          }
        } else if (!cache.containsKey(f) || forceRefresh) {
          cache.remove(f);
        }
      }
      return;
    }
    // Static blocks: one value row per field.
    final pending = <int>[
      for (var f = 0; f < fieldCount; f++)
        if (forceRefresh || !cache.containsKey(f)) f,
    ];
    await readRows(
      [for (final f in pending) (f, 0xFF)],
      (f, _) => _client.readBlockField(blockType, instance, f, 0xFF),
      (row, field) {
        if (field != null) {
          cache[row.$1] = field;
        } else {
          cache.remove(row.$1);
        }
      },
    );
  }

  /// The page, with the pop guarded: leaving while the device holds a `Persistent` write this app
  /// made and has not saved asks the same question a settings panel asks, with the same dialog
  /// ([showUnsavedLeaveDialog]), because the answer is about the device's RAM, not this page.
  @override
  Widget build(BuildContext context) => _leaveGuard(_buildPage());

  Widget _buildPage() {
    return TamuPage(
      title: 'Register - ${idToString(widget.deviceId)}',
      actions: [
        // Current/Backup view (docs Register.md appbar, right).
        TextButton.icon(
          onPressed: _busy
              ? null
              : () => _setViewMode(
                  _backupMode
                      ? RegisterViewMode.current
                      : RegisterViewMode.backup,
                ),
          icon: Icon(
            _backupMode ? Icons.history : Icons.sensors,
            size: IconSize.md,
          ),
          label: Text(_backupMode ? 'Backup' : 'Current'),
          style: TextButton.styleFrom(
            foregroundColor: _backupMode ? kOrange : null,
            visualDensity: VisualDensity.compact,
          ),
        ),
        if (!_backupMode)
          IconButton(
            tooltip: 'Save all to backup',
            icon: const Icon(Icons.save),
            onPressed: () async {
              final ok = await _withBusy(_saveAllWithConfirm);
              _snack(ok ? 'Saved' : 'Save failed');
            },
          )
        else
          IconButton(
            tooltip: 'Recall all from backup',
            icon: const Icon(Icons.restore),
            onPressed: () async {
              final ok = await _withBusy(_recallAllWithDiscard);
              _snack(ok ? 'Recalled' : 'Recall failed');
              if (ok) await _loadBackup();
            },
          ),
        if (widget.hasDynamicMemory && !_backupMode)
          IconButton(
            tooltip: _editMode ? 'Exit edit mode' : 'Edit dynamic blocks',
            icon: Icon(
              _editMode ? Icons.check : Icons.edit_outlined,
              color: _editMode ? kOrange : null,
            ),
            onPressed: () => setState(() => _editMode = !_editMode),
          ),
        if (_busy || _backupBusy) ...[
          const SizedBox(width: Spacing.lg),
          const SizedBox(
            width: IconSize.md,
            height: IconSize.md,
            child: CircularProgressIndicator(),
          ),
        ],
        PageActions.autoRefresh(
          control: this,
          onRefresh: _refreshAll,
          refreshing: _refreshing,
          error: _error != null,
        ),
      ],
      child: _buildBody(),
    );
  }

  /// Blocks the pop while the device holds a write this app made and has not saved, and asks about
  /// it: save, or leave knowing a reset brings the old value back (the entry stays in the store, so
  /// the next visit names it again).
  Widget _leaveGuard(Widget page) => PopScope(
    canPop: !unsavedDirty,
    onPopInvokedWithResult: (didPop, _) async {
      if (didPop) return;
      final leave = await unsavedConfirmLeave();
      if (leave && mounted) Navigator.of(context).pop();
    },
    child: page,
  );

  /// The tree on screen was read before the last topology refresh failed: say when it was read
  /// and why the refresh failed, with the retry that re-reads it. Without this the previous tree
  /// is indistinguishable from a current one.
  Widget _staleBanner(BuildContext context) {
    final theme = Theme.of(context);
    final at = _topologyReadAt;
    final when = at == null
        ? 'its age is unknown'
        : 'last read at ${_clock(at)}';
    return Card(
      color: kSurfaceAlt,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: Insets.row,
        child: Row(
          children: [
            const Icon(Icons.error_outline, color: kError, size: IconSize.md),
            const SizedBox(width: Spacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'This register tree is stale - $when.',
                    style: theme.textTheme.bodySmall?.copyWith(color: kError),
                  ),
                  Text(
                    '${_error ?? 'The device did not respond'}. '
                    'What is shown is what the device reported then.',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: kTextMuted,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: Spacing.sm),
            TextButton(onPressed: _refreshAll, child: const Text('Try again')),
          ],
        ),
      ),
    );
  }

  /// One sentence for a device whose `cap` word lacks the render service: its display blocks
  /// still name a buffer (field 2 is the register's, as always), but the stack that buffer holds
  /// cannot be shown or changed, and saying so once is the difference between "an older device"
  /// and "a stack that is empty".
  Widget _noRenderServiceNote(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      color: kSurfaceAlt,
      margin: EdgeInsets.zero,
      child: Padding(
        padding: Insets.row,
        child: Row(
          children: [
            const Icon(
              Icons.layers_clear_outlined,
              color: kTextMuted,
              size: IconSize.md,
            ),
            const SizedBox(width: Spacing.sm),
            Expanded(
              child: Text(
                renderServiceAbsenceText,
                style: theme.textTheme.bodySmall?.copyWith(color: kTextMuted),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// `HH:MM:SS`, so a stale tree carries the time it was read.
  static String _clock(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}:'
      '${t.second.toString().padLeft(2, '0')}';

  Widget _buildBody() {
    final blocks = _blockMetas;
    if (blocks == null) {
      final error = _error;
      if (error == null) {
        // The first topology read: the wait names the tree read instead of a bare spinner.
        return WaitView(controller: _wait, shape: WaitShape.panel);
      }
      // A block list that could not be read is an error with the reason and the retry, never an
      // empty tree ("No blocks found" would read as a device with nothing in it).
      return readFailed(
        'The register could not be read',
        error,
        onRetry: _refreshAll,
      );
    }
    if (blocks.isEmpty) {
      // An empty tree plus a failed refresh is not "this device carries no blocks" either: the
      // banner says when the empty list was read.
      if (_error != null) {
        return BlockScrollBody(children: [_staleBanner(context)]);
      }
      return const StateMessage.empty(message: 'No blocks found');
    }
    if (_backupMode) {
      // A backup still being read gets the same kind of panel as the tree, naming the file it is
      // on and the fragments of that file.
      final body = _backupBody(blocks);
      return _withStrip(_wrapWithWait(body, banner: _backup != null));
    }
    return _withStrip(_wrapWithWait(_liveBody(blocks), banner: true));
  }

  /// The unsaved strip above the body, never inside the scroll view: a warning that scrolls away
  /// with the rows it talks about is the same as no warning.
  Widget _withStrip(Widget body) {
    final strip = unsavedStrip();
    if (strip == null) return body;
    return Column(
      children: [
        strip,
        Expanded(child: body),
      ],
    );
  }

  /// Puts the wait above content that is already on screen (a band) - or leaves the panel inside
  /// the view alone when there is nothing to keep.
  Widget _wrapWithWait(Widget body, {required bool banner}) {
    if (!banner) return body;
    return Column(
      children: [
        WaitView(controller: _wait, shape: WaitShape.banner),
        Expanded(child: body),
      ],
    );
  }

  /// The Backup view: the stored values, read-only, with a per-field recall.
  Widget _backupBody(
    List<({int type, int inst, ValueInfo meta, String name})?> blocks,
  ) {
    final error = _backupError;
    if (error != null) {
      // A backup that could not be read is an error with the reason and a retry - never an empty
      // table, which would read as "this device has nothing saved".
      return readFailed(
        'The stored backup could not be read',
        error,
        onRetry: _loadBackup,
      );
    }
    final backup = _backup;
    if (backup == null) {
      // The stored backup is still being read: name the file and count its fragments.
      return WaitView(controller: _wait, shape: WaitShape.panel);
    }
    return RegisterBackupView(
      backup: backup,
      blocks: blocks,
      busy: _busy,
      hasNetId: _hasNetId,
      onRecall: _recallBackupField,
    );
  }

  Widget _liveBody(
    List<({int type, int inst, ValueInfo meta, String name})?> blocks,
  ) {
    // Partition: static/system blocks keep their fixed order; dynamic blocks are a
    // separate section (reorderable in edit mode).
    final fixed = <int>[];
    final dynamic = <int>[];
    for (var i = 0; i < blocks.length; i++) {
      final b = blocks[i];
      // A None-typed block is a dynamic tombstone slot (static blocks are never None).
      if (b != null && isDynamicType(b.meta.type)) {
        dynamic.add(i);
      } else {
        fixed.add(i);
      }
    }

    final children = <Widget>[
      if (_error != null) _staleBanner(context),
      if (!widget.hasRenderService) _noRenderServiceNote(context),
      for (final i in fixed) _blockCard(context, i, blocks[i]),
    ];

    if (dynamic.isNotEmpty || (_editMode && widget.hasDynamicMemory)) {
      if (_editMode) {
        final dynCards = <Widget>[
          for (final (si, i) in dynamic.indexed)
            _blockCard(
              context,
              i,
              blocks[i],
              cardKey: ValueKey('dyn-$i'),
              dragIndex: si,
            ),
        ];
        children.add(const Divider());
        children.add(
          ReorderableListView(
            header: const SectionHeader('Dynamic blocks'),
            footer: ListTile(
              leading: const Icon(Icons.add_box_outlined),
              title: const Text('Add dynamic block'),
              onTap: _createBlock,
            ),
            shrinkWrap: true,
            padding: Insets.row,
            buildDefaultDragHandles: false,
            children: dynCards,
            onReorderItem: (oldIndex, newIndex) =>
                _reorderBlocks(dynamic, oldIndex, newIndex),
          ),
        );
      } else {
        for (final i in dynamic) {
          final b = blocks[i];
          if (b != null && isDynamicType(b.meta.type)) {
            children.add(_blockCard(context, i, b));
          }
        }
      }
    }

    return BlockScrollBody(children: children);
  }

  /// Applies a drag-reorder of a block's fields.
  Future<void> _reorderFields(
    ({int type, int inst, ValueInfo meta, String name})? block,
    List<int> fields,
    int oldIndex,
    int newIndex,
  ) async {
    if (block == null || oldIndex == newIndex) return;
    final order = fields.toList();
    final moved = order.removeAt(oldIndex);
    order.insert(newIndex, moved);
    final dynBlock = DynBlock(
      index: block.inst,
      meta: block.meta,
      name: block.name,
    );
    final ok = await _client.reorderDynamicFields(dynBlock, order);
    _snack(ok ? 'Fields reordered' : 'Reorder failed');
    await _refreshAll();
  }

  /// Applies a drag-reorder of the dynamic block section (oldIndex/newIndex are
  /// positions in `dynamic`), then rebuilds the registry in the new order.
  Future<void> _reorderBlocks(
    List<int> dynamic,
    int oldIndex,
    int newIndex,
  ) async {
    if (oldIndex == newIndex) return;
    final order = dynamic.toList();
    final moved = order.removeAt(oldIndex);
    order.insert(newIndex, moved);
    // Recreate only the LIVE blocks in the dragged order (tombstones compact to the end).
    final liveOrder = order
        .where((i) => isDynamicType(_blockMetas?[i]?.meta.type ?? -1))
        .map((i) => _blockMetas![i]!.inst)
        .toList();
    final ok = await _client.reorderDynamicBlocks(liveOrder);
    _snack(ok ? 'Blocks reordered' : 'Reorder failed');
    await _refreshAll();
  }

  /// Moves a dynamic block to a chosen registry index (dialogue).
  Future<void> _moveBlock(
    ({int type, int inst, ValueInfo meta, String name})? block,
  ) async {
    if (block == null || !mounted) return;
    final target = await _promptIntIndex(
      context,
      title: 'Move block to index',
      initial: '${block.inst}',
    );
    if (target == null || target < 0 || target == block.inst) return;
    final ok = await _client.moveDynamicBlockTo(block.inst, target);
    _snack(ok ? 'Block moved' : 'Move failed');
    await _refreshAll();
  }

  Future<void> _editScriptEntry(
    int blockType,
    int inst,
    int field,
    int key,
    ({ValueInfo meta, List<int> value}) entry,
    ({int type, int inst, ValueInfo meta, String name})? block,
  ) async {
    final next = await showValueEditor(
      context,
      entry.meta.dataType,
      entry.value,
      typeCode: entry.meta.type,
    );
    if (next == null || !mounted) return;
    final meta = entry.meta.withSize(next.length);
    final ok = await _client.writeBlockField(
      blockType,
      inst,
      field,
      key,
      meta,
      next,
    );
    _snack(ok != null ? 'Written' : 'Write failed');
    if (block != null) {
      await _loadBlockFields(blockType, inst, block, forceRefresh: true);
      if (mounted) setState(() {});
    }
  }
}
