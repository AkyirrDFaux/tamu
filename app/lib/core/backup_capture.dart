part of 'backup.dart';

/// True when a captured file's bytes are read from the device into the raw archive list.
///
/// A file of a kind that has a semantic form (a script, an LED layout) is read whatever the
/// caller's "include device files" choice, because it is semantic data rather than a raw device
/// file - dropping it there would lose a script or the layout from the archive entirely. A raw
/// device file is read only when the caller asked for it.
bool readCapturedFile(String name, {required bool includeFiles}) =>
    includeFiles || hasSemanticForm(backupFileKind(name));

/// True when a captured file is dropped from the raw archive list.
///
/// A file the semantic pass already archived (a parsed script or layout), the requester-subscription
/// table and the device's own persistence files all have a semantic form, so a raw copy would only
/// let a foreign device's bytes overwrite a target. "Include device files" off drops the raw device
/// files too - but never a file whose kind has a semantic form: a parsed one is rebuilt from its
/// semantic entry, and one whose image failed to parse keeps its bytes as the only copy.
bool dropCapturedFile(
  String name, {
  required bool includeFiles,
  required bool archivedSemantically,
}) =>
    archivedSemantically ||
    isSubscriptionTable(name) ||
    isDevicePersistence(name) ||
    (!includeFiles && !hasSemanticForm(backupFileKind(name)));

/// True when [entry] is the device's record of ITSELF, which an archive must never carry.
///
/// The SNDB maps serials to addresses on the bus, so a core does not address itself: a row naming
/// its own address can never be meaningful. `bambi/bambi_setup.zip`'s `1_Tamu_v2.0A.json` carried
/// three rows where the first was `0.1` - the core describing itself - because the capture copied
/// every roster row unconditionally.
///
/// Two conditions, because either one alone is a real shape on the wire: the address is the
/// device's own bus address ([deviceId]), OR the serial is the device's own serial (a
/// re-addressed core can hold its old record under another address, and the row is still the
/// device describing itself). The serial compares as the 28-hex-character string both
/// [serialNumberToHex] and [DeviceIdentity.serial] already use, so the two cannot disagree about
/// what "the same serial" is.
bool isSelfSndbEntry(
  int deviceId,
  String? deviceSerial,
  BackupSndbEntry entry,
) {
  final address = idFromString(entry.address);
  if (address != null && address == deviceId) return true;
  final own = deviceSerial?.trim().toUpperCase();
  if (own == null || own.isEmpty) return false;
  return entry.serial.trim().toUpperCase() == own;
}

/// The SNDB rows an archive carries for the device at [deviceId]: the core's roster without the
/// core's own record(s), as [isSelfSndbEntry] settles "its own".
///
/// A device whose roster holds only itself therefore archives no SNDB rows at all
/// (`BackupDevice.toJson` writes `"sndb": []`), and the rest of the roster is copied exactly as
/// read - no address or serial is rewritten here.
List<BackupSndbEntry> archiveSndbEntries(
  int deviceId,
  List<({int id, String serial})> roster, {
  String? serial,
}) => [
  for (final entry in roster)
    if (!isSelfSndbEntry(
      deviceId,
      serial,
      BackupSndbEntry(serial: entry.serial, address: idToString(entry.id)),
    ))
      BackupSndbEntry(serial: entry.serial, address: idToString(entry.id)),
];

Future<BackupDevice?> captureDevice(
  int deviceId, {
  bool includeFiles = true,
  int maxFileBytes = defaultMaxFileBytes,
  ScriptSourceStore? sourceStore,
}) async {
  // The identity is read off the device, so a capture describes the device itself rather than
  // whatever the app's device database last saw.
  final identity = await readDeviceIdentity(
    deviceId,
    readAttempts: RegisterClient.snapshotReadAttempts,
  );
  final reg = RegisterClient(
    deviceId: deviceId,
    readAttempts: RegisterClient.snapshotReadAttempts,
  );
  final captured = <BackupBlock>[];

  final walked = await walkDeviceBlocks(reg);
  if (walked != null) {
    for (final b in walked.blocks) {
      final block = backupBlockFromVisited(b);
      if (block.entries.isNotEmpty) captured.add(block);
    }
  }

  // Scripts are semantic, so the file read always runs; the "include device files" option is
  // applied below to the raw files only. A mutable copy: the semantic pass drops entries, and
  // `_captureFiles` returns a const list when the file table is empty, which cannot be modified.
  final files = <BackupFile>[
    ...await _captureFiles(deviceId, maxFileBytes, includeFiles: includeFiles),
  ];

  // Scripts: decode every SCR_XXX file into the semantic form and DROP the binary copy. A file is
  // archived only when it has no semantic form; the restore rebuilds it from that form with the
  // compiler (`BackupScript.toDraft()` -> `compileArchivedScript`) and skips a matching file item,
  // so keeping both would store the same script twice and let one overwrite the other. A file that
  // fails to parse keeps its bytes, which is the right fallback: the binary is then the last good
  // copy. A v3 body this app wrote is such a file today - the app has no v3-to-draft decoder
  // (`Issues.md` E102 gap 4), so it is archived as its own bytes and restored unchanged.
  final scripts = <BackupScript>[];
  final semanticallyArchived = <String>{};
  // The app's own record of the source it wrote a file from, when the capture was given the
  // store: a v3 body carries no source, and this is where the text of an app-authored script comes
  // from. The record is used only while its body hash still describes the bytes on the device, the
  // same rule a reopen applies - a body written outside the app keeps its bytes instead.
  final sourceKey = scriptSourceDeviceKey(
    deviceId: deviceId,
    serial: identity?.serial,
  );
  // The store loads on first use; `lookup` is a map read, so a capture that did not load would
  // silently see no source at all.
  await sourceStore?.load();
  for (final file in files) {
    if (file.kind != 'Script') continue;
    final slot = scriptFileId(file.name);
    if (slot == null) continue;
    try {
      final record = sourceStore?.lookup(sourceKey, file.name);
      final source = recordedScriptSource(file, record);
      scripts.add(
        source ?? BackupScript.fromImage(slot, file.bytes),
      );
      semanticallyArchived.add(file.name);
    } catch (error) {
      AppDiagnostics.log('backup', 'script ${file.name} parse failed: $error');
    }
  }
  // LED layouts: the same rule as the scripts. A layout file that decodes into the semantic map is
  // dropped from the raw list and rebuilt on restore, so the archive never carries the same layout
  // twice. The fallback is the bytes: a file the decoder rejects - an older 2-byte-header layout (its
  // map starts where this format reads the height), a size that does not match its header, a table
  // past the firmware's limit - has no semantic form, so the binary is its only copy and stays.
  final layouts = <BackupLayout>[];
  for (final file in files) {
    if (file.kind != 'LED layout') continue;
    try {
      layouts.add(BackupLayout.fromImage(file.name, file.bytes));
      semanticallyArchived.add(file.name);
    } catch (error) {
      AppDiagnostics.log('backup', 'layout ${file.name} parse failed: $error');
    }
  }
  // Keep only files that have no semantic form. Device-owned persistence (a dotted name - `.SV`,
  // `.SNREG`, `.DT_xx`/`.DV_xx`, `.TABLE`) is dropped too: the firmware writes it itself and the
  // restore rebuilds it semantically, so a raw copy would let a foreign device's persistent space
  // be written over a target. User files have no semantic form and are still archived.
  files.removeWhere(
    (f) => dropCapturedFile(
      f.name,
      includeFiles: includeFiles,
      archivedSemantically: semanticallyArchived.contains(f.name),
    ),
  );

  // Subscriptions. The archive mirrors the persistence-giving files, and of the two tables only
  // the REQUESTER table has one: `Docs/Services/Subscriptions.md` - the requester table
  // "re-activates after boot and recalls its values from a file in Storage, a 1:1 copy of the
  // table except for the timeout value", while the PROVIDER table is "active until cancelled; the
  // information is not persistent on this side" (RAM only). So the requester table is captured
  // (and restored), and the provider table is NOT: it is rebuilt by the requesters that own it
  // when they re-register after boot. A provider entry in the archive would be state with no
  // persistence file behind it - the one thing the semantic archive must not carry.
  final subClient = SubscriptionClient(deviceId: deviceId);
  final requesters = <BackupRequesterSubscription>[];
  try {
    for (final s in await subClient.getRequesterSubscriptions()) {
      requesters.add(
        BackupRequesterSubscription(
          provider: idToString(s.providerAddr),
          trigger: s.trigger.label,
          periodMs: s.periodMs,
          minTimeMs: s.minTimeMs,
          deadzone: s.deadzone,
          source: _blockRef(s.sourceReg),
          target: _blockRef(s.targetReg),
        ),
      );
    }
  } catch (error) {
    AppDiagnostics.log('backup', 'requester subscriptions read failed: $error');
  }

  // SNDB lives on cores - and never carries the core's own record: the roster maps serials to
  // addresses on the bus, and a core does not address itself (see [isSelfSndbEntry]). The DAS
  // devices have no roster at all, so this branch is theirs to skip.
  final isCore =
      deviceId == coreId ||
      (identity?.capabilities ?? 0) & Capability.core != 0;
  final sndb = isCore
      ? archiveSndbEntries(
          deviceId,
          await sndbEntries(),
          serial: identity?.serial,
        )
      : const <BackupSndbEntry>[];

  if (captured.isEmpty &&
      files.isEmpty &&
      scripts.isEmpty &&
      layouts.isEmpty &&
      requesters.isEmpty &&
      sndb.isEmpty) {
    return null;
  }

  return BackupDevice(
    created: DateTime.now().toIso8601String(),
    type: (identity?.type ?? DeviceType.unknown).label,
    typeId: (identity?.type ?? DeviceType.unknown).value,
    id: deviceId,
    name: identity?.name ?? 'Device ${idToString(deviceId)}',
    serial: identity?.serial,
    blocks: captured,
    scripts: scripts,
    layouts: layouts,
    requesterSubscriptions: requesters,
    sndb: sndb,
    files: files,
  );
}

/// The archive entry the app recorded for [file], when the record still describes the bytes on the
/// device: the same body-hash rule a reopen applies (`script_source_store.dart`), so a body
/// written or edited outside the app keeps its raw bytes instead of being archived from a stale
/// source.
///
/// This is where the TEXT of an app-authored v3 script comes from: a v3 body carries no source,
/// and the record IS the archive's own script entry (the document plus the facts outside it), so
/// the archive carries exactly what the app compiled.
BackupScript? recordedScriptSource(BackupFile file, ScriptSourceRecord? record) {
  if (record == null) return null;
  try {
    if (scriptBodyHash(file.bytes) != record.bodyHash) return null;
  } on ScriptImageRefused {
    return null;
  }
  // The record states the slot its body was compiled with; the ARCHIVE names the file its entry
  // restores, so the entry takes this file's own id.
  final slot = scriptFileId(file.name);
  return slot == null ? record.script : record.script.withSlot(slot);
}

Future<List<BackupFile>> _captureFiles(
  int deviceId,
  int maxFileBytes, {
  bool includeFiles = true,
}) async {
  final storage = StorageClient(deviceId: deviceId);
  final table = await storage.readFileTable();
  if (table == null) return const [];
  final files = <BackupFile>[];
  final seen = <String>{};
  for (final record in table) {
    final name = normalizeFileName(record.name);
    if (name.isEmpty || name == '.TABLE') continue;
    // The file table can hold several records with the same name (a stale record is
    // not always zeroed); capture each file once.
    if (!seen.add(name)) continue;
    // A script is read whatever the file option says; a raw device file is not read when the
    // caller did not ask for device files.
    if (!readCapturedFile(name, includeFiles: includeFiles)) continue;
    if (record.size > maxFileBytes) {
      AppDiagnostics.log(
        'backup',
        'skipping large file $name (${record.size} B)',
      );
      continue;
    }
    try {
      final bytes = await storage.readFile(name, size: record.size);
      if (bytes == null) continue;
      files.add(
        BackupFile(
          name: name,
          kind: backupFileKind(name),
          data: base64Encode(bytes),
        ),
      );
    } catch (error) {
      AppDiagnostics.log('backup', 'file $name read failed: $error');
    }
  }
  return files;
}

// ---------------------------------------------------------------------------
// Archive zip (one JSON per device, no aggregate manifest)
// ---------------------------------------------------------------------------

/// Adds a UTF-8 JSON entry with the CORRECT uncompressed size. `ArchiveFile.string`
/// stores UTF-8 bytes but sizes by UTF-16 code units, so any non-ASCII character
/// (e.g. the "±" in the accelerometer range labels) yields a wrong size field and
/// strict unzippers reject the archive with a CRC error. Build the entry from the
/// encoded bytes instead.
void _addJsonEntry(Archive archive, String name, String content) {
  final bytes = Uint8List.fromList(utf8.encode(content));
  archive.addFile(ArchiveFile(name, bytes.length, bytes));
}

Uint8List buildBackupZip(List<BackupDevice> devices) {
  if (devices.isEmpty) {
    throw const FormatException('Nothing to back up');
  }
  final zip = Archive();
  final used = <String>{};
  for (final device in devices) {
    var name = device.fileName;
    var n = 1;
    while (!used.add(name)) {
      name = '${device.id}_${n}_${device.fileName}';
      n++;
    }
    _addJsonEntry(zip, name, const JsonEncoder().convert(device.toJson()));
  }
  return Uint8List.fromList(ZipEncoder().encode(zip));
}

/// Parses a backup zip into its devices (one JSON per device).
List<BackupDevice> parseBackupZip(List<int> zipBytes) {
  final archive = ZipDecoder().decodeBytes(zipBytes);
  final devices = <BackupDevice>[];
  for (final file in archive.files) {
    final name = file.name;
    if (name.endsWith('/') || !name.toLowerCase().endsWith('.json')) continue;
    final text = utf8.decode(file.content as List<int>);
    final json = jsonDecode(text) as Map<String, dynamic>;
    devices.add(BackupDevice.fromJson(json));
  }
  if (devices.isEmpty) {
    throw const FormatException('Not a Tamu backup (no device files)');
  }
  return devices;
}

// ---------------------------------------------------------------------------
// Live device snapshot (target matching)
// ---------------------------------------------------------------------------

/// One live register entry of a device, used to resolve a restore target.
