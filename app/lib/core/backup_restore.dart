part of 'backup.dart';

class LiveEntry {
  final int field;
  final int key;
  final String fieldName;
  final String keyName;
  final ValueInfo meta;
  final FieldInfo? info;

  /// The value bytes as the walk read them. A field read answers meta AND value
  /// (`RegisterClient.readField`/`readBlockField`/`readDynamicField`), so carrying it costs no
  /// extra bus request - and it is what a restore plan compares an archive entry against
  /// ([RestorePlan.classify]).
  ///
  /// Empty when an entry was built by hand without bytes; such an entry cannot compare equal to
  /// a value-carrying write, so it reads as a difference rather than as "identical".
  final List<int> value;

  LiveEntry({
    required this.field,
    required this.key,
    required this.fieldName,
    required this.keyName,
    required this.meta,
    this.info,
    this.value = const [],
  });

  bool get readOnly => meta.readOnly;
}

/// The live entry matching a semantic (field/key) address: by field/key NAME first, then by
/// the raw field/key INDEX. Shared by [LiveDevice.resolveRef] and [RestorePlan._matchEntry] so
/// the two cannot drift.
LiveEntry? _matchLiveEntry(
  List<LiveEntry> entries, {
  required String fieldName,
  required String keyName,
  required int field,
  required int key,
}) {
  for (final e in entries) {
    if (e.fieldName == fieldName && e.keyName == keyName) return e;
  }
  for (final e in entries) {
    if (e.field == field && e.key == key) return e;
  }
  return null;
}

/// The register address an archive ref names, encoded from the ARCHIVE's own block map.
///
/// A restore creates dynamic blocks and their entries as it writes, so a live snapshot taken
/// before those writes does not yet carry them and a ref into a dynamic block fails to resolve.
/// The item is then dropped as "Address not found" with no failure recorded, which silently
/// loses subscriptions - and whole eye blocks - when restoring onto a device that was empty.
/// The archive carries the address in full, so encode it from there; callers fall back to the
/// live lookup for anything the archive does not describe.
///
/// A structural row resolves here exactly like a value-carrying one: the address is built from the
/// row's identity (block type/instance, field, key), never from its value. That is why a dynamic
/// block's non-persistent rows stay in the archive without their values.
int? archiveRefReg(BackupDevice device, BackupBlockRef ref) {
  BackupBlock? block = device.blocks
      .where((b) => b.typeIndex == ref.typeIndex && b.instance == ref.instance)
      .firstOrNull;
  block ??= device.blocks
      .where((b) => b.type == ref.block && b.instance == ref.instance)
      .firstOrNull;
  block ??= device.blocks.where((b) => b.type == ref.block).firstOrNull;
  if (block == null) return null;
  BackupEntry? entry = block.entries
      .where(
        (e) => e.fieldIndex == ref.fieldIndex && e.keyIndex == ref.keyIndex,
      )
      .firstOrNull;
  entry ??= block.entries
      .where((e) => e.field == ref.field && e.key == ref.key)
      .firstOrNull;
  if (entry == null) return null;
  return makeBlockInfo(
    block.typeIndex,
    block.instance,
    entry.fieldIndex,
    entry.keyIndex,
  );
}

class LiveBlock {
  final int type;
  final int instance;
  final String name;
  final bool isDynamic;
  final List<LiveEntry> entries;

  /// Why this dynamic block's rows carry no names (a `.DN_` file for another table revision, or
  /// one that could not be read), from [VisitedBlock.nameFault]. Null when the names applied or
  /// the block has no name file at all.
  final String? nameFault;

  LiveBlock({
    required this.type,
    required this.instance,
    required this.name,
    required this.isDynamic,
    required this.entries,
    this.nameFault,
  });

  String get typeWord => blockTypeDisplayName(type);
}

/// A live device snapshot for restore matching.
class LiveDevice {
  final int id;
  final String name;
  final String? serial;
  final int capabilities;
  final List<LiveBlock> blocks;

  /// The block types whose instance metadata read was lost, so this snapshot cannot say whether
  /// the device carries them ([BlocksRead.unreadTypes]). Such a type is UNREAD, not absent: a
  /// plan must not read it as the wrong device shape.
  final Set<int> unreadTypes;

  LiveDevice({
    required this.id,
    required this.name,
    this.serial,
    this.capabilities = 0,
    required this.blocks,
    this.unreadTypes = const {},
  });

  LiveBlock? findBlock(BackupBlock source) {
    if (source.typeIndex == systemBlockTypeValue) {
      return blocks.where((b) => b.type == systemBlockTypeValue).firstOrNull;
    }
    final sameType = blocks.where((b) => b.type == source.typeIndex).toList();
    if (sameType.isEmpty) return null;
    // The archive states a banked block's LOCAL instance; the live walk reports its GLOBAL index
    // (`readBlocks`: "the dynamic bank's `inst` is the global index too"). Comparing the two raw
    // numbers matches only bank 0 and then fell through to the name - which a dynamic block no
    // longer stores - so a bank-1 block resolved to the lowest instance of its bank.
    final global = globalIndexFor(source.typeIndex, source.instance);
    return sameType.where((b) => b.instance == global).firstOrNull ??
        sameType
            .where((b) => b.name.toLowerCase() == source.name.toLowerCase())
            .firstOrNull ??
        sameType.first;
  }

  /// Resolves a semantic subscription address to a live BlockInfo, or null.
  int? resolveRef(BackupBlockRef ref) {
    // Match the type AND the instance: a bank of blocks shares one type (the DAS's resistive
    // channels, the eyes), so matching the type alone always resolves to the first instance. A
    // banked block's instance is the archive's LOCAL number and the live walk's GLOBAL index
    // ([findBlock]), so it goes through `globalIndexFor` too - otherwise a bank-1 block reads as
    // "not on this rig" and a healthy subscription is refused.
    final global = globalIndexFor(ref.typeIndex, ref.instance);
    var block = blocks
        .where((b) => b.type == ref.typeIndex && b.instance == global)
        .firstOrNull;
    // A ref may name a banked block by its service word (a capture made before the banked
    // types, or a descriptor carrying the app's marker): match the word AND the instance, so
    // two blocks of one kind - the two eyes - never swap.
    block ??= blocks
        .where((b) => b.typeWord == ref.block && b.instance == ref.instance)
        .firstOrNull;
    block ??= blocks.where((b) => b.typeWord == ref.block).firstOrNull;
    if (block == null) return null;
    final entry = _matchLiveEntry(
      block.entries,
      fieldName: ref.field,
      keyName: ref.key,
      field: ref.fieldIndex,
      key: ref.keyIndex,
    );
    if (entry == null) return null;
    return makeBlockInfo(block.type, block.instance, entry.field, entry.key);
  }
}

/// The live device a subscription's provider address names, or null.
///
/// The stored `provider` is a WIRE address (net << 10 | node), while [LiveDevice.id] is the
/// database id, whose low 10 bits carry the same node number - so the two must be compared as
/// node numbers. Comparing the raw values never matches: node 3 against address 1027 ("1.3").
LiveDevice? providerDeviceFor(List<LiveDevice> live, String providerAddress) {
  final id = idFromString(providerAddress);
  if (id == null) return null;
  final node = idDevice(id);
  return live.where((d) => idDevice(d.id) == node).firstOrNull;
}

/// The live device id an archive address names, or null.
///
/// Addressing is local or exact, not an archive-private space. `0.N` is LOCAL: it names arc N on
/// the local net - the net the rig being restored onto actually runs - so one archive restores
/// onto a rig of any NetID. A `net.arc` address is EXACT, and is what a reference crossing a net
/// boundary has to use; it passes through unchanged. Local is the preferable form, so it must
/// resolve even when the archive does not carry the device it names.
int? resolveArchiveAddress(RestorePlan plan, String address) {
  final id = idFromString(address);
  if (id == null) return null;
  if (idNet(id) != 0) return id;
  // Net 0 is the local-net placeholder, never a real NetID: the System block's NetID trigger
  // rejects 0 outright. The local net is the one the plan's targets are on.
  final node = idDevice(id);
  final local = plan.deviceTargets.values.firstOrNull;
  if (node == 0 || local == null) return null;
  return (idNet(local.id) << 10) | node;
}

/// The identity of one requester entry: the provider's NODE, the source register on that provider
/// and the target register here.
///
/// A requester entry is keyed on the wire by its TRID, which a restore allocates and which nothing
/// in the archive carries - so TRID cannot answer "does the archive name this entry?". What the
/// archive does describe is the subscription itself, and these three fields are its identity. The
/// provider's ADDRESS carries the net it was written under while the firmware re-qualifies it at
/// every use (`SubscriptionsRequester.h`, RequesterProviderAddr), so the node is what identifies
/// the provider: comparing addresses would miss every entry set before a net change.
///
/// The restore writes and the prune read through this one helper, so "named by the archive" and
/// "written by this restore" cannot drift apart.
String requesterKey(int providerAddr, int sourceReg, int targetReg) =>
    '${idDevice(providerAddr)}:$sourceReg:$targetReg';

/// Why a live node has no snapshot, and who it said it was.
///
/// A node that answered its identity but not its block list is NOT absent from the rig: [reason]
/// names the read that failed, and [name]/[serial] are the identity it answered with. Carrying the
/// identity is what lets a plan recognise the archive device the node belongs to when the
/// archive's ADDRESS differs from the live one - a device re-addressed since the archive was
/// captured is the same device, and its unread snapshot must not read as a different rig.
typedef UnreadNode = ({String name, String? serial, String reason});

/// One device's live read: the snapshot, and - when the device answered but its block list did
/// not - why there is no snapshot, along with the identity it answered.
///
/// [device] is null both when the device did not answer a ping (it is not on the bus) and when
/// it answered its identity but not its block list. The two are not the same thing: only the
/// second carries [unread], so a plan can say "the block list was not read" instead of "the
/// target carries no `<Type>` block".
typedef LiveRead = ({LiveDevice? device, UnreadNode? unread});

/// Reads a live device's identity and block/entry layout (metadata only, no values).
///
/// The identity comes from the device itself, so a snapshot does not depend on the app's device
/// database having been refreshed first - and a `dart run` tool with no database at all reads
/// the same snapshot.
Future<LiveRead> readLiveDevice(int deviceId) async {
  const attempts = RegisterClient.snapshotReadAttempts;
  final identity = await readDeviceIdentity(deviceId, readAttempts: attempts);
  // No ping answer: the device is not on the bus, which is not a lost read.
  if (identity == null) return (device: null, unread: null);
  final reg = RegisterClient(deviceId: deviceId, readAttempts: attempts);
  final walked = await walkDeviceBlocks(reg);
  if (walked == null) {
    return (
      device: null,
      unread: (
        name: identity.name,
        serial: identity.serial,
        reason:
            'the target ${idToString(deviceId)} did not answer its block list read '
            '($attempts attempts)',
      ),
    );
  }
  final live = [for (final b in walked.blocks) liveBlockFromVisited(b)];
  return (
    device: LiveDevice(
      id: deviceId,
      name: identity.name,
      serial: identity.serial,
      capabilities: identity.capabilities,
      blocks: live,
      unreadTypes: walked.unreadTypes,
    ),
    unread: null,
  );
}

/// Resolves the bytes to write for a source entry against a live target entry,
/// or null when the target is incompatible (wrong type, unknown enum name, ...).
///
/// [allowTypeChange] is for a DYNAMIC block's row: its type and length are the row's own (a
/// dynamic block has no compile-time schema, unlike a static one), so an archive row whose type
/// differs from the live row's RE-CREATES the row in the archive's type. That is the repair path
/// for a row an earlier zero-length write poisoned - the write sets the row's Size to 0, a scalar
/// read of it then lands as `SCRIPT_ERR_TYPE` (`ScriptService::AssignResolved`), and a restore that
/// skipped the row because its type no longer matched would leave the address dead. A STATIC
/// block's type comes from the firmware's schema, so a different type there is still refused.
///
/// [warnings] collects every hex string this row read with a digit left over (see
/// `hex_bytes.dart`): the import stays lenient - an archive that restores today keeps restoring -
/// but the plan no longer loses a nibble invisibly.
List<int>? resolveEntryBytes(
  BackupEntry source,
  LiveEntry target, {
  bool allowTypeChange = false,
  List<HexTruncation>? warnings,
}) {
  final sourceType = dataTypeFromWord(source.type);
  if (sourceType == null) return null;
  final targetType = target.meta.dataType;
  // The whole type code the archive states, so a container's shape survives the import: a vector's
  // is its declared size, a matrix's is the one its semantic value carries. Null means the archive
  // does not say, and the live row's own code is used.
  final declaredCode = archiveEntryTypeCode(
    source.type,
    source.size,
    source.value,
  );
  final text = _isCharacterType(sourceType) && _isCharacterType(targetType);
  final retype = !text && sourceType != targetType;
  if (retype && !allowTypeChange) return null;
  // The length hint decides how many bytes the write carries, and the two sides own it for
  // different reasons:
  //
  //  * a CHARACTER field's width is the DEVICE's: the firmware's fixed-width string is padded or
  //    truncated to the live row's size (B10), so a short `hello` reaches an 8-byte Filename as
  //    eight bytes and never shrinks the field;
  //  * every other type's width is its OWN, so a live row whose size is not the declared one is
  //    the damaged row this has to give a size back to - measured on the rig 2026-10-25,
  //    `Dynamic[0]` field 4 key 0 holds `Number` at size 1 where a Number is 4, and the emote
  //    selector's read of it lands as SCRIPT_ERR_TYPE. Repairing with the live width (1) would
  //    write the same damage back.
  final int hint;
  if (text) {
    hint = target.meta.size > 0 ? target.meta.size : source.size;
  } else if (retype) {
    hint = source.size;
  } else {
    hint = source.size > 0 ? source.size : target.meta.size;
  }
  return decodeSemantic(
    retype ? sourceType : targetType,
    source.value,
    info: target.info,
    size: hint > 0 ? hint : null,
    typeCode: retype ? declaredCode : target.meta.type,
    warnings: warnings,
  );
}

/// One of the CHARACTER shapes the firmware stores as a fixed-width string: `Text`, `Name` (16
/// characters) and `Filename`. Their widths and encodings are interchangeable on the way in - the
/// device's own row decides both (B10) - so they never re-type one another.
bool _isCharacterType(DataType type) =>
    type == DataType.text || type == DataType.name || type == DataType.filename;

/// The type ONE value write carries, for the archive row [entry] and the live row it addresses.
///
/// A DYNAMIC block's row carries its OWN type - there is no compile-time schema - so the archive's
/// declared type is what a write has to assert. A live row of another type is device state an
/// earlier write can have left wrong, and writing the live type back would re-assert that damage on
/// every run: measured on the rig 2026-10-25, `Dynamic[0]` field 4 key 0 stayed a `Number` at 1 byte
/// where the archive declares `Bool` at 1, so the emote selector's register read of it landed as
/// `SCRIPT_ERR_TYPE` however often the archive was restored. A STATIC block's field type is the
/// firmware's schema, so the live row's code is the fact there and is kept - the WHOLE code, shape
/// included (`0x0212`), never the family base the [DataType] enum states (`0x0200`): the bytes of
/// the same write are built for the live row's shape ([resolveEntryBytes] passes
/// `target.meta.type`), and the base over a shaped payload is a write the device refuses
/// (measured on the rig 2026-12-07: a static 2x3 matrix row at 24 B, `0x0200` refused /
/// `0x0212` accepted).
///
/// The two exceptions are the ones [resolveEntryBytes] already makes about the BYTES, so the type
/// and the bytes of one write can never disagree:
///  * two character shapes (`Name` vs `Text`) do not re-type each other - the device's width and
///    encoding decide the bytes, and a restore must not turn a `Name` row into a `Text` one;
///  * a row the archive types as `None`/`Undefined` declares no type (a delete or a placeholder),
///    so the live type stays.
int entryWriteType(bool isDynamic, BackupEntry entry, LiveEntry target) {
  final declared = dataTypeFromWord(entry.type);
  final live = target.meta.dataType;
  // A static row, or one whose archive type word names no type: the live row's whole code is the
  // only type that can be written, because it is the one the bytes were built for.
  if (!isDynamic || declared == null) return target.meta.type;
  if (declared == DataType.none || declared == DataType.undefined) {
    return live.value;
  }
  if (_isCharacterType(declared) && _isCharacterType(live)) return live.value;
  // The whole code, never the family base: a container's SHAPE is in its type (`0x0212`), and the
  // archive states it in the row's size (a vector) or its semantic value (a matrix). An archive
  // that does not state one falls back to the live row's code rather than writing a bare base,
  // which the device refuses as "bad shape".
  return archiveEntryTypeCode(entry.type, entry.size, entry.value) ?? live.value;
}

/// The passive flag bits ONE value write carries, for the archive row [entry] and the live row
/// [target] it addresses.
///
/// The firmware takes the whole `ValueInfo` a CID 3 write carries as the row's new descriptor:
/// `DynamicBlockDescriptor::SetEntry` (`firmware/src/Core/Functions/MemoryBlocks.h`) stores
/// `Info = Desc`, masks only the static-only Trigger bit, and moves the value between the
/// persistent and volatile spaces when the Persistent bit differs (`RebuildSpaces`). A write
/// carrying flags 0 therefore CLEARS a dynamic row's Persistent bit and drops its value out of
/// `.DV_<hex2>` - and a restore that sent the live row's flags would re-assert exactly the damage
/// an earlier flagless write left (measured on the rig 2026-12-21: `xmas Controls` rows read flags
/// 0 while the archive declares `Persistent`, and the restore ended with `.DV_02` gone).
///
/// So a DYNAMIC row's flags are the archive's declared ones, like its type ([entryWriteType]):
/// the archive is the state the restore asserts. A STATIC field's flags are the firmware's
/// compile-time layout, so the live row's are the fact there and are kept.
int entryWriteFlags(bool isDynamic, BackupEntry entry, LiveEntry target) =>
    isDynamic ? flagsFromWords(entry.flags) : target.meta.flags;

// ---------------------------------------------------------------------------
// Restore plan
// ---------------------------------------------------------------------------

enum RestoreKind { entry, script, subscription, sndb, file }

// ---------------------------------------------------------------------------
// Diff classification
// ---------------------------------------------------------------------------

/// What a restore would do to one row, measured against the live device.
///
/// The archive and the device are two snapshots of the same state, and this is the difference
/// between them (Akyirr, 2026-10-23: the plan page is a diff viewer, not a checkbox list):
///
///  * [add] - the archive carries it and the device does not;
///  * [change] - both carry it and its value differs (the restore REPLACES it);
///  * [same] - both carry it and its value is identical (nothing to do);
///  * [remove] - the device carries it and the archive does not (the restore DELETEs it).
///
/// A row that cannot be PLACED at all (no target device, no compatible block, an undecodable
/// value) is not classified: there is nothing to compare it against, and its issue says so.
enum DiffKind {
  add('Add'),
  change('Replace'),
  same('Same'),
  remove('Delete');

  const DiffKind(this.word);

  /// The action word a row prints, so a ticked `change` row reads as REPLACE and a ticked
  /// `remove` row reads as DELETE rather than as a nameless checkbox.
  final String word;
}

/// A view filter over a plan: [diff] is everything that is not [DiffKind.same], and is the
/// default - a restore plan exists to show what it would change.
enum PlanFilter {
  all('All'),
  diff('Diff'),
  add('Add'),
  remove('Delete'),
  change('Replace');

  const PlanFilter(this.label);

  final String label;

  /// Whether a row of [kind] is shown by this filter. A row with NO classification (one the plan
  /// cannot place at all) is shown by [all] and by [diff] and by neither of the single-class
  /// modes: it is not "the same", so a diff view that hid it would hide a problem - and it is not
  /// one of the four classes either, so an `Add`-only view must not claim it.
  bool shows(DiffKind? kind) => switch (this) {
    // `all` is every row, the untouched ones included - it is the way to see what a restore
    // would leave alone.
    PlanFilter.all => true,
    PlanFilter.diff => kind != DiffKind.same,
    PlanFilter.add => kind == DiffKind.add,
    PlanFilter.remove => kind == DiffKind.remove,
    PlanFilter.change => kind == DiffKind.change,
  };
}

/// What a live device holds beyond the metadata walk, for classifying a plan against it: the
/// files it stores, the script slots it runs, the requester entries it carries and the SNDB
/// roster the core names.
///
/// The walk itself ([readLiveDevice]) is unchanged and already reads every entry's value with
/// its metadata, so a register entry costs no extra request. The tables here cost one request
/// each, and a file's bytes are read only when this device's table names a file the plan writes
/// ([_readInventories]).
///
/// A NULL table means the device did not return it. "Could not look" is not "holds nothing", so
/// an item that needs an unread table is classified [DiffKind.change] with its reason in
/// [RestoreItem.diffNote] - never [DiffKind.add], which would claim the device is missing
/// something nobody checked - and never [DiffKind.same], which would hide a real difference.
class LiveInventory {
  /// The names the device's file table lists, normalized and upper-cased; null when the table
  /// could not be read.
  final Set<String>? fileNames;

  /// The size each listed file records, by normalized upper-case name. The table settles a
  /// differing size without reading the file at all.
  final Map<String, int> fileSizes;

  /// The bytes of the files this plan writes, by normalized upper-case name. A name the table
  /// lists but that is absent from here is one whose bytes were not read (it is larger than
  /// [diffReadLimit], or the read failed) - the row's note says which.
  final Map<String, List<int>> files;

  /// The loaded script slots as slot -> `SCR_XXX` file id; null when the device did not return
  /// its slot map.
  final Map<int, int>? loadedSlots;

  /// The requester entries the device carries; null when it did not return its table.
  final List<RequesterSubscription>? requesters;

  /// The SNDB roster, or null when the core could not be read.
  final List<({int id, String serial})>? sndb;

  const LiveInventory({
    this.fileNames,
    this.fileSizes = const {},
    this.files = const {},
    this.loadedSlots,
    this.requesters,
    this.sndb,
  });

  /// True when the device's file table names [name].
  bool holds(String name) => fileNames?.contains(name.toUpperCase()) ?? false;

  /// The size the table records for [name], or null when the table does not list it.
  int? sizeOf(String name) => fileSizes[name.toUpperCase()];

  /// The bytes of [name], or null when the device does not carry it or they were not read.
  List<int>? bytesOf(String name) => files[name.toUpperCase()];
}

/// The largest file a plan reads back to compare byte for byte. A bigger one is compared by the
/// size its file table records: a plan is built before the user has decided anything, and reading
/// a 128 KiB file over the 64-byte Storage fragments would cost ~2000 requests to answer one row.
const int diffReadLimit = 16 * 1024;

/// A live row a restore would DELETE because the archive does not carry it: a loaded script slot,
/// or a requester entry.
///
/// The two mirrors a restore applies (`pruneScriptSlots`, `pruneRequesterTable`) are deletions,
/// so a plan carries them as rows of their own instead of leaving them to the apply: the viewer
/// shows them, counts them apart from the writes, and an unticked one is KEPT - by the apply and
/// by its report, not silently dropped from the page.
///
/// [identity] is what the apply matches on (a slot number, or [requesterKey]), not the object, so
/// a selection survives the table being re-read at apply time.
class RestoreRemoval {
  /// [RestoreKind.script] (a loaded slot), [RestoreKind.subscription] (a requester entry) or
  /// [RestoreKind.file] (a stored `SCR_XXX` file no script in the archive needs).
  final RestoreKind kind;

  /// The source device section this row belongs to.
  final BackupDevice device;

  /// The live node that holds the row.
  final LiveDevice target;

  /// The loaded slot, for a script removal.
  final int? slot;

  /// The `SCR_XXX` file id that slot holds, for a script removal.
  final int? fileId;

  /// The storage file name, for a file removal.
  final String? fileName;

  /// The size the device's file table records for [fileName], for a file removal.
  final int? fileSize;

  /// The TRID of the entry, for a requester removal.
  final int? trid;

  /// The requester identity ([requesterKey]), for a requester removal.
  final String? key;

  /// The fact that makes this row a deletion, when it is not the plain "the archive does not
  /// carry it" case - a second copy of an archive script, say.
  final String? why;

  bool selected;

  RestoreRemoval({
    required this.kind,
    required this.device,
    required this.target,
    this.slot,
    this.fileId,
    this.fileName,
    this.fileSize,
    this.trid,
    this.key,
    this.why,
    this.selected = true,
  });

  DiffKind get diff => DiffKind.remove;

  /// What the apply matches this row on: the slot, the requester identity, or the file name.
  String get identity => switch (kind) {
    RestoreKind.script => 'script:${target.id}:$slot',
    RestoreKind.file => 'file:${target.id}:${fileName!.toUpperCase()}',
    _ => 'requester:${target.id}:$key',
  };

  /// The row's title: what the device would stop running, serving or holding.
  String get label => switch (kind) {
    RestoreKind.script => 'Script slot $slot (${scriptFileName(fileId!)})',
    RestoreKind.file => 'Script file $fileName (${fileSize ?? 0} B)',
    _ => 'Requester entry 0x${(trid ?? 0).toRadixString(16)}',
  };

  /// The row's detail: the fact that makes it a deletion.
  String get detail => switch (kind) {
    RestoreKind.script => why ?? 'loaded on the device, not in the archive',
    RestoreKind.file => why ?? 'stored on the device, not in the archive',
    _ => why ?? 'in the device table, not named by the archive ($key)',
  };
}

/// One filter's view of a plan: the rows it shows and the counts its footer prints.
///
/// The plan owns this (not the widget) so a tool, a test and the page all read the same numbers,
/// and so "the footer follows the filter and the selection" is one rule in one place.
class PlanView {
  const PlanView({
    required this.filter,
    required this.items,
    required this.removals,
  });

  final PlanFilter filter;

  /// The archive rows this filter shows.
  final List<RestoreItem> items;

  /// The deletions this filter shows.
  final List<RestoreRemoval> removals;

  /// Rows on screen: writes plus deletions.
  int get shown => items.length + removals.length;

  /// Rows on screen that the restore will act on.
  int get selected =>
      items.where((i) => i.selected && i.ready).length +
      removals.where((r) => r.selected).length;

  /// Deletions on screen, and how many of them are ticked - the destructive half, counted apart
  /// from the writes so a default that deletes cannot be mistaken for a restore that only adds.
  int get deletes => removals.length;
  int get deletesSelected => removals.where((r) => r.selected).length;

  /// Archive rows on screen that cannot be written (no target, no compatible block, an
  /// undecodable value).
  int get unavailable => items.where((i) => i.issue != null).length;

  /// True when nothing is shown.
  bool get isEmpty => shown == 0;
}

/// True when a backup file has no semantic form and must be written back from its raw bytes.
///
/// The requester-subscription table has its own semantic form (`RestoreKind.subscription`), a
/// Script file whose slot also carries a semantic script is rebuilt from `RestoreKind.script`, and
/// an LED layout whose file also carries a semantic layout is rebuilt from that layout - for all
/// three, the raw bytes are not the authoritative copy. Every other file is restored as-is,
/// including a Script or a layout whose image failed to parse: it has no semantic form, so its
/// bytes are the only copy and were being dropped.
bool restoresAsRawFile(BackupDevice device, BackupFile file) {
  if (isSubscriptionTable(file.name)) return false;
  if (device.layouts.any((l) => _sameFile(l.file, file.name))) return false;
  if (file.kind != 'Script') return true;
  final slot = scriptFileId(file.name);
  return slot == null || !device.scripts.any((s) => s.slot == slot);
}

/// True when two names are the same storage file, ignoring the 8-byte wire padding a device-side
/// name may carry (`LAY_1` vs `LAY_1   ` vs `LAY_1\0\0\0`).
bool _sameFile(String a, String b) =>
    normalizeFileName(a).toUpperCase() == normalizeFileName(b).toUpperCase();

/// The issue text for an entry the restore skips BY DESIGN - a read-only register the device owns
/// (its identity, its live readings). It is informational, not a lost item, so the apply never
/// counts it as a failure; every other issue means an item the restore was asked to write.
const readOnlyIssue = 'Read Only';

/// The issue text for an archive entry whose address the target does not carry at all. Under the
/// diff model this is an ADD ("the archive has it, the device does not"), but it stays unready:
/// `prepareDynamicBlocks` creates a dynamic block's missing structure while the restore runs, so
/// the row is written at apply time - and an item the apply could not write must not be tickable
/// before it starts.
const noEntryIssue = 'No matching entry';

/// The issue text for an archive entry whose whole block the target does not carry. An add for
/// the same reason as [noEntryIssue], and unready for the same reason.
const noBlockIssue = 'No compatible block';

/// True when a captured entry declares NO VALUE of its own: a STRUCTURAL row (the archive carries
/// no `value` key at all) or one whose declared `size` is 0.
///
/// Such a row is not a value the device can be given, and the correct behaviour is to send
/// NOTHING to it. The firmware refuses every write whose value has no bytes
/// (`ValueUpdateApplicable`, `Core/Functions/MemoryTypes.h`): storing one would set the entry's
/// Size to 0 and every later write to that address would be dropped until a write carrying a size
/// comes along. A zero-length write is therefore not a refusal the app may collect and report as
/// one failure among the rest - it is a write the app must never send.
///
/// The rows this covers are real and common: a keyed dictionary's key 0 is a MARKER - "its entry
/// has DataType::Geometry and no value of its own, so a reader can tell this field is a geometry
/// dictionary" (`Blocks/Render.h`; `Docs/Data Formats.md` "Dictionaries": "a length of 0 ... which
/// makes it a marker"). The LED display's eye blocks are a row of such markers per field, so a
/// restore that wrote them sent nine poisoning writes per eye and reported them as failures.
bool entryDeclaresNoValue(BackupEntry entry) =>
    entry.structural || entry.size == 0;

/// True when a captured entry is a row the restore PLANS a value write for.
///
/// Two kinds of row are not: a row that declares no value ([entryDeclaresNoValue]) - a structural
/// row or a zero-length marker - and a reserved placeholder, which carries neither a type nor a
/// value. Neither is a restore item: such a row is STRUCTURE, and the ledgers of what the restore
/// did carry it as a structural skip ([RestoreSkip]) rather than as a failure. Shared with the
/// tools that reproduce the plan's item list, so a tool cannot drift from the plan.
bool restoresEntryValue(BackupEntry entry) =>
    !entryDeclaresNoValue(entry) &&
    !(entry.value == null && dataTypeFromWord(entry.type) == DataType.none);

/// A resolved restore target for one source item.
class RestoreItem {
  final RestoreKind kind;
  final BackupDevice device;
  final BackupBlock? block;
  final BackupEntry? entry;
  final BackupScript? script;
  final BackupRequesterSubscription? subscription;
  final BackupSndbEntry? sndbEntry;
  final BackupFile? file;

  bool selected;
  LiveDevice? targetDevice;
  LiveBlock? targetBlock;
  LiveEntry? targetEntry;
  String? issue;

  /// What the restore would do to this row, measured against the live device
  /// ([RestorePlan.classify]); null when the row cannot be placed and there is nothing to
  /// compare it against.
  DiffKind? diff;

  /// Why this row is a difference, in the words the page prints under it: the value that differs,
  /// or the read that could not be made.
  String? diffNote;

  /// The validated write payload computed during [RestorePlan.resolve] and reused at write
  /// time; cleared whenever the plan re-resolves. The computation is deterministic, so caching
  /// it cannot change the result.
  List<int>? resolvedBytes;

  /// The v3 body a script item writes, compiled during [RestorePlan.resolve] and reused by the
  /// classification, so the plan, the diff and the apply all read the same bytes. Null for every
  /// other kind, and for a script whose compile refused - [issue] names that refusal.
  ScriptCompiled? compiledScript;

  /// The whole compile, kept for the one thing [compiledScript] cannot carry: the text that
  /// compiled when an old archive's address had to be re-spelled (`compileArchivedDocument`), so
  /// the app records the text the device's body actually came from.
  ScriptDocumentCompile? compiledDocument;

  /// How this row's archive text was READ, one sentence per address re-spelled because the old
  /// form wrote a row's LABEL where the language now writes its number. Empty for a text that
  /// compiled as written, and derived per resolve so a re-resolve cannot leave a stale line.
  final List<String> textNotes = [];

  /// The hex strings this row's value was read from with a digit left over, each already
  /// attributed to the row (`hex_bytes.dart`, Akyirr's ruling 2026-11-12). Empty for every row
  /// whose value is not hex-encoded or whose digits pair up.
  ///
  /// It lives on the ITEM so a re-resolve cannot leave a stale line behind: [_resolveItems] clears
  /// it for every row it places, and the plan's list is derived, never accumulated.
  final List<HexTruncation> hexWarnings = [];

  RestoreItem({
    required this.kind,
    required this.device,
    this.block,
    this.entry,
    this.script,
    this.subscription,
    this.sndbEntry,
    this.file,
    this.selected = true,
  });

  bool get ready => issue == null;
}

/// A restore plan: every source item with a resolved live target and an optional
/// issue explaining why it cannot be restored.
class RestorePlan {
  final List<BackupDevice> devices;
  final List<LiveDevice> liveDevices;
  final List<RestoreItem> items;
  final Map<int, LiveDevice> deviceTargets; // source device id -> live device
  final Map<String, LiveBlock>
  blockTargets; // "deviceId:type:instance" -> live block

  /// The live nodes that answered their identity but not their block list, by live node id: why
  /// there is no snapshot, and the identity each one answered with. A source device that matches
  /// one of these was NOT absent from the rig - its snapshot is incomplete, and a plan must say
  /// that rather than let the missing target read as the wrong device shape.
  final Map<int, UnreadNode> unreadDevices;

  /// What each live device holds beyond its block walk (its files, the slots it runs, its
  /// requester entries), by live node id. The classification compares against this; a device
  /// with no entry here is one the plan could not look at ([RestoreItem.diffNote] says so).
  final Map<int, LiveInventory> inventories;

  /// The DELETIONS the plan carries: a loaded script slot and a requester entry the archive does
  /// not name. Rebuilt by [classify] on every [resolve], keeping the user's per-row choice.
  final List<RestoreRemoval> removals;

  /// Block types the CURRENT LINK cannot write, each with the sentence a row that targets one
  /// reports - see `linkWriteRefusals` in `ble_security.dart`.
  ///
  /// The firmware's rule is `BleWriteAllowed` (`firmware/src/Blocks/BleWritePolicy.h`): a USB
  /// frame, or a BLE frame on a secured session. Every link this app holds is secured, so this map
  /// is normally empty and a restore over Bluetooth writes the block like any other row. A link
  /// that genuinely cannot write it (a BLE link that is not a secured session) makes those rows
  /// unplaceable (not selected, never sent, with the reason) instead of sending writes the
  /// firmware answers FAIL to.
  final Map<int, String> linkRefusedBlocks;

  /// The selection each removal had before the last [classify], by [RestoreRemoval.identity], so
  /// re-pointing a source device at another target does not silently re-tick a delete the user
  /// turned off.
  final Map<String, bool> _removalChoices = {};

  /// The rows [prepareDynamicBlocks] created on a target during this run, by address identity
  /// ([createdRowKey]).
  ///
  /// A report must not say the device "keeps the value it already holds" for a row the run itself
  /// brought into existence: the structure phase creates a missing row zero-filled, so there is no
  /// value before it and none carried over. The set is what lets [structuralSkips] tell the two
  /// apart. It is keyed on the SOURCE device, not the live one: the create is made for a source
  /// block, and the structure phase re-reads and re-points the plan afterwards, which can hand the
  /// source a snapshot whose live id differs.
  final Set<String> createdStructure = {};

  /// The rows [prepareDynamicBlocks] RE-CREATED on a target during this run, by address identity
  /// ([createdRowKey]): addresses the device carried in a `(type, size)` the archive contradicts.
  ///
  /// A dynamic row carries its own type and length, so a row the device holds as a `Number` where
  /// the archive declares a `Bool` is not a row a value write may fill - the write would carry the
  /// row's type back and the device would keep contradicting the archive for ever (the emote
  /// selector's read of it lands as `SCRIPT_ERR_TYPE`). It is re-created in the declared shape
  /// instead. Kept apart from [createdStructure] because the report says which of the two happened,
  /// and because a re-created row existed before the run.
  final Set<String> recreatedStructure = {};

  /// Every structure row this run made, in the order it made them, for the report
  /// ([RestoreStructureRow]): created and re-created rows, with the shape each was made as and the
  /// shape the device held before it.
  final List<RestoreStructureRow> structureRows = [];

  /// Every hex value in this plan that was read with a digit left over, in item order
  /// ([RestoreItem.hexWarnings], Akyirr's ruling 2026-11-12).
  ///
  /// Derived from the items on every read rather than accumulated through [resolve], so a plan that
  /// is resolved twice reports one line per row and not two.
  List<HexTruncation> get hexWarnings => [
    for (final item in items) ...item.hexWarnings,
  ];

  /// How this plan READ the archive's script texts, one sentence per address it had to re-spell
  /// because the old address form wrote a row's LABEL (`compileArchivedDocument`).
  ///
  /// Derived from the items like [hexWarnings], so a re-resolve reports what it read now. A row
  /// whose text compiled as written contributes nothing.
  List<String> get scriptTextNotes => [
    for (final item in items) ...item.textNotes,
  ];

  RestorePlan({
    required this.devices,
    required this.liveDevices,
    required this.items,
    required this.deviceTargets,
    required this.blockTargets,
    this.unreadDevices = const {},
    this.inventories = const {},
    this.linkRefusedBlocks = const {},
    List<RestoreRemoval>? removals,
  }) : removals = removals ?? [];

  /// Why [source]'s live node did not answer its block list, or null when no node that answered
  /// its identity is [source].
  ///
  /// The ladder is [matchLiveDevice]'s as far as an unread node can support it: the serial, then
  /// the address, then the name. An unread node carries no blocks, so there is no block-type step
  /// - and no "any remaining device" last resort either, because blaming a node that is not
  /// [source] would name the wrong read. The identity steps are the point: an archive captured at
  /// one address and restored onto the same device at another (re-addressed since the capture)
  /// printed `NO TARGET` for a node that had just answered, which is the same misdiagnosis of a
  /// failed read as a wrong shape that the unread reason exists to remove.
  String? unreadReasonFor(BackupDevice source) {
    if (source.serial != null) {
      for (final node in unreadDevices.values) {
        if (node.serial == source.serial) return node.reason;
      }
    }
    final byAddress = unreadDevices[source.id];
    if (byAddress != null) return byAddress.reason;
    for (final node in unreadDevices.values) {
      if (node.name.toLowerCase() == source.name.toLowerCase()) {
        return node.reason;
      }
    }
    return null;
  }

  static String blockKey(int deviceId, BackupBlock block) =>
      '$deviceId:${block.typeIndex}:${block.instance}';

  List<LiveBlock> compatibleBlocks(LiveDevice device, BackupBlock source) =>
      device.blocks.where((b) => b.type == source.typeIndex).toList();

  int get selectedCount => items.where((i) => i.selected && i.ready).length;
  int get issueCount => items.where((i) => i.issue != null).length;

  /// Every script entry the plan carries.
  ///
  /// A script's inputs and outputs are links to fields the register already holds (owner,
  /// 2026-12-06: *"script output is a link to an existing register field/block"*), so an entry
  /// declares no rows for a plan to state. The list is kept for the callers that walk it, and the
  /// only thing a pre-text entry still contributes is the hint at where its rows used to be
  /// (`scriptArchiveDraft`).
  List<BackupScript> get archivedScripts =>
      items.map((item) => item.script).whereType<BackupScript>().toList(growable: false);

  /// Re-resolves every item against the current [deviceTargets], then re-classifies the whole
  /// plan against what those targets hold ([classify]).
  ///
  /// Classification is part of resolving on purpose: the two device dropdowns re-point a source
  /// device (or one block) at another live node, and a plan that read "same" against the old
  /// target would be lying about the new one. It re-reads nothing from the bus - the live
  /// snapshot and the inventories are the plan's own facts - so re-pointing stays instant.
  void resolve() {
    // A row the archive carries for the device it describes is not a row at all: it is dropped
    // before anything is placed or classified (see [_dropSelfSndb]).
    _dropSelfSndb();
    _resolveItems(items);
    // The rows are placed; what they would DO is a comparison against the target, and it belongs
    // to the same pass (see [classify]).
    classify();
  }

  /// How many rows one slice of [resolveChunked] costs. Measured on this host's debug VM: a
  /// 12,288-row plan resolves + classifies in ~87 ms as one synchronous block
  /// (`test/long_wait_hitch_test.dart`), so a slice of 256 rows keeps a single hitch inside one
  /// frame instead of dropping four.
  static const int resolveSlice = 256;

  /// [resolve], cut into slices with a yield between them.
  ///
  /// A restore plan is built while its page is on screen, and the classification of a big archive
  /// (a display with a running script carries thousands of rows) is far past one frame of work.
  /// Yielding between slices is what turns that freeze into a bar that moves: the caller shows
  /// [onProgress] as *items scanned of N*.
  Future<void> resolveChunked({RestoreProgressCallback? onProgress}) async {
    _dropSelfSndb();
    final total = items.length;
    for (var start = 0; start < total; start += resolveSlice) {
      final end = start + resolveSlice < total ? start + resolveSlice : total;
      _resolveItems(items.sublist(start, end));
      onProgress?.call(
        RestoreProgress(
          phase: 'resolve',
          label: 'Comparing against the device',
          completed: end,
          total: total,
        ),
      );
      await _yieldFrame();
    }
    for (var start = 0; start < total; start += resolveSlice) {
      final end = start + resolveSlice < total ? start + resolveSlice : total;
      _classifyItems(items.sublist(start, end));
      onProgress?.call(
        RestoreProgress(
          phase: 'classify',
          label: 'Classifying changes',
          completed: end,
          total: total,
        ),
      );
      await _yieldFrame();
    }
    _buildRemovals();
  }

  /// Places a slice of rows against their targets (the body of [resolve]'s loop).
  void _resolveItems(Iterable<RestoreItem> slice) {
    for (final item in slice) {
      item.targetDevice = deviceTargets[item.device.id];
      item.targetBlock = null;
      item.targetEntry = null;
      item.resolvedBytes = null;
      item.compiledScript = null;
      item.compiledDocument = null;
      item.textNotes.clear();
      item.issue = null;
      item.hexWarnings.clear();
      final target = item.targetDevice;
      if (target == null) {
        item.issue = 'No target device';
        continue;
      }
      switch (item.kind) {
        case RestoreKind.entry:
          final entry = item.entry!;
          if (entry.readOnly) {
            item.issue = readOnlyIssue;
            break;
          }
          final override = blockTargets[blockKey(item.device.id, item.block!)];
          item.targetBlock = override ?? target.findBlock(item.block!);
          if (item.targetBlock == null) {
            item.issue = noBlockIssue;
            break;
          }
          // A block the LINK cannot write (BLE Settings over Bluetooth) is unplaceable however
          // well the row matches: the firmware refuses the write before it looks at the value.
          final refused = linkRefusedBlocks[item.block!.typeIndex];
          if (refused != null) {
            item.issue = refused;
            break;
          }
          item.targetEntry = _matchEntry(entry, item.targetBlock!);
          if (item.targetEntry == null) {
            item.issue = noEntryIssue;
          } else if (item.targetEntry!.readOnly) {
            item.issue = readOnlyIssue;
          } else {
            // Validate the value now and keep the bytes for the write, so `applyRestorePlan`
            // does not recompute the same decode.
            final rowWarnings = <HexTruncation>[];
            final bytes = resolveEntryBytes(
              entry,
              item.targetEntry!,
              allowTypeChange: item.block!.isDynamic,
              warnings: rowWarnings,
            );
            // A hex value read with a digit left over is still written (the import stays lenient),
            // and the line travels with the row so the report can name it.
            for (final warning in rowWarnings) {
              item.hexWarnings.add(warning.at(restoreItemSubject(item)));
            }
            if (bytes == null) {
              item.issue = 'Incompatible value';
            } else {
              item.resolvedBytes = bytes;
            }
          }
        case RestoreKind.script:
          if (target.capabilities & Capability.scripts == 0) {
            item.issue = 'No script support';
            break;
          }
          // The archive's script is COMPILED here, so an entry the compile cannot turn into a v3
          // body is refused by name before the plan can offer it: the row stays unticked, the file
          // sweep keeps the files an archive script needs, and the apply never asks the storage for
          // a write. The compile runs on the archive's TEXT with the TARGET's own walk
          // (`scriptFieldsForLive`), and names what it refused: a parse or check diagnostic, a
          // field the target does not carry, a row of a pre-text entry the target has no field
          // for, a text whose sha256 does not match the archive's.
          try {
            final compile = compileArchivedScript(
              item.script!,
              fields: scriptFieldsForLive(target, names: item.device),
            );
            final compiled = compile.compiled;
            if (compiled != null) {
              item.compiledScript = compiled;
              item.compiledDocument = compile;
            } else {
              item.issue = 'Cannot compile: ${compile.refusalText}';
            }
            // How the text was READ, when an address the old form wrote as a row's label had to be
            // re-spelled: on the item, so the plan page and the report can say it, and so the
            // source record keeps the text this body came from.
            item.textNotes.addAll(compile.notes);
          } on ScriptCompileRefused catch (refusal) {
            item.issue = 'Cannot compile: ${refusal.text}';
          } on ScriptEmitRefused catch (refusal) {
            item.issue = 'Cannot compile: ${refusal.text}';
          } on FormatException catch (error) {
            item.issue = 'Cannot rebuild the script: ${error.message}';
          }
        case RestoreKind.subscription:
          if (target.capabilities & Capability.subscriptionRequest == 0) {
            item.issue = 'No subscription support';
          } else {
            // A requester entry's source lives on the PROVIDER device and its target on the
            // requester, so each ref resolves against its own device.
            final s = item.subscription!;
            final provider = providerDeviceFor(liveDevices, s.provider);
            // The target sits on the requester, inside a dynamic block the restore itself is
            // about to fill, so the live snapshot can predate it and the lookup fails.
            final targetReg =
                target.resolveRef(s.target) ??
                archiveRefReg(item.device, s.target);
            if (provider == null ||
                provider.resolveRef(s.source) == null ||
                targetReg == null) {
              item.issue = 'Address not found';
            }
          }
        case RestoreKind.sndb:
          if (target.capabilities & Capability.core == 0) {
            item.issue = 'Not a core';
          }
        case RestoreKind.file:
          // Every device has storage files, so there is nothing to gate on - except a render
          // buffer's own file. `.RD_XX` is the render service's (Docs/Services/Render.md
          // "Initialisation"), and a device whose cap word does not state that service has no
          // stack to put the bytes into: the row is left alone and says which device it is,
          // rather than writing a picture nothing on the device can draw.
          if (isRenderBufferFile(item.file!.name) &&
              target.capabilities & Capability.render == 0) {
            item.issue = renderServiceAbsenceText;
          }
          break;
      }
    }
  }

  /// Drops the archive's SNDB row(s) for the device it describes, and for the device it is being
  /// restored onto: the SNDB maps serials to addresses on the BUS, so a core does not address
  /// itself and a checkbox that writes a device's own address back into its own table can never
  /// be right.
  ///
  /// An archive captured before 2026-10-23 still carries such a row (`bambi/bambi_setup.zip`'s
  /// first row is `0.1`, the core describing itself), and the archive on disk is NOT rewritten:
  /// this reader tolerates it by dropping the row before the plan is built, so an old archive
  /// plans the same rows a fresh capture would. The row is dropped from `items` outright rather
  /// than shown unready: a row nothing can write is not a row to put in front of a user.
  void _dropSelfSndb() {
    if (items.isEmpty) return;
    bool isSelf(RestoreItem item) {
      if (item.kind != RestoreKind.sndb) return false;
      final entry = item.sndbEntry!;
      if (isSelfSndbEntry(item.device.id, item.device.serial, entry)) {
        return true;
      }
      // Re-pointed at a node that is the row's own address: writing it would put the target's own
      // address in its table, which the firmware refuses.
      final target = deviceTargets[item.device.id];
      return target != null && isSelfSndbEntry(target.id, target.serial, entry);
    }

    if (!items.any(isSelf)) return;
    items.removeWhere(isSelf);
  }

  LiveEntry? _matchEntry(BackupEntry entry, LiveBlock block) => _matchLiveEntry(
    block.entries,
    fieldName: entry.field,
    keyName: entry.key,
    field: entry.fieldIndex,
    key: entry.keyIndex,
  );

  // -------------------------------------------------------------------------
  // Diff classification and the view filters
  // -------------------------------------------------------------------------

  /// Classifies every row against the live device it is pointed at, and re-derives the plan's
  /// deletions ([removals]).
  ///
  /// Called from [resolve], so a device or block remap re-classifies without touching the bus:
  /// the live snapshot and the inventories are the plan's own facts.
  void classify() {
    _classifyItems(items);
    _buildRemovals();
  }

  /// Classifies a slice of rows against their targets (the body of [classify]).
  void _classifyItems(Iterable<RestoreItem> slice) {
    for (final item in slice) {
      item.diff = null;
      item.diffNote = null;
      _classifyItem(item);
    }
  }

  /// This plan seen through [filter]: the rows it shows and the counts its footer prints.
  ///
  /// The filter is a VIEW: it never changes what is selected, so switching from `diff` to `all`
  /// and back leaves every tick where the user put it.
  PlanView view([PlanFilter filter = PlanFilter.diff]) => PlanView(
    filter: filter,
    items: [
      for (final item in items)
        if (_shows(item, filter)) item,
    ],
    removals: [
      for (final removal in removals)
        if (filter.shows(removal.diff)) removal,
    ],
  );

  /// Whether [item] belongs in [filter]'s view.
  ///
  /// One row is not a difference even though it is not the same either: a READ-ONLY entry, which
  /// the device owns and a restore never writes ([readOnlyIssue]). It is shown by `all` - where
  /// the point is to see everything - and kept out of `diff`, which would otherwise put rows
  /// nothing can be done about in front of every plan.
  bool _shows(RestoreItem item, PlanFilter filter) =>
      filter == PlanFilter.diff && item.issue == readOnlyIssue
      ? false
      : filter.shows(item.diff);

  /// The rows of [kind] the plan carries, deletion rows included under [DiffKind.remove].
  int classCount(DiffKind kind) => kind == DiffKind.remove
      ? removals.length
      : items.where((i) => i.diff == kind).length;

  /// True when every tickable row of [kind] is ticked - the class toggle's on state.
  bool classSelected(DiffKind kind) {
    if (kind == DiffKind.remove) {
      return removals.isNotEmpty && removals.every((r) => r.selected);
    }
    final rows = items.where((i) => i.diff == kind && i.ready).toList();
    return rows.isNotEmpty && rows.every((i) => i.selected);
  }

  /// Ticks or unticks every row of [kind] - the class toggle in the filter bar.
  ///
  /// Unticking a class is not a hidden preference: the rows stay on the page with their boxes
  /// clear, and the apply acts on what is ticked - a script slot or a requester entry whose
  /// delete is unticked is kept, and reported as kept by selection.
  void setClassSelected(DiffKind kind, bool selected) {
    if (kind == DiffKind.remove) {
      for (final removal in removals) {
        removal.selected = selected;
      }
      return;
    }
    for (final item in items) {
      if (item.diff != kind) continue;
      item.selected = selected && item.ready;
    }
  }

  /// The loaded slots of [targetId] whose deletion the plan says to KEEP (the row is unticked),
  /// which is what `pruneScriptSlots` reads: an unticked delete is the user keeping a running
  /// script, not a row that quietly vanished.
  Set<int> untickedScriptSlots(int targetId) => {
    for (final r in removals)
      if (r.kind == RestoreKind.script &&
          r.target.id == targetId &&
          !r.selected)
        r.slot!,
  };

  /// The requester identities of [targetId] whose deletion the plan says to KEEP, which is what
  /// `pruneRequesterTable` reads.
  Set<String> untickedRequesterKeys(int targetId) => {
    for (final r in removals)
      if (r.kind == RestoreKind.subscription &&
          r.target.id == targetId &&
          !r.selected)
        r.key!,
  };

  /// The `SCR_XXX` file ids of [targetId] whose deletion the plan says to KEEP (the row is
  /// unticked), which is what `pruneScriptFiles` reads - the file-table mirror of
  /// [untickedScriptSlots].
  Set<int> untickedScriptFiles(int targetId) => {
    for (final r in removals)
      if (r.kind == RestoreKind.file && r.target.id == targetId && !r.selected)
        if (scriptFileId(r.fileName!) != null) scriptFileId(r.fileName!)!,
  };

  /// Classifies one row against its target (see [DiffKind] for what the four classes mean).
  ///
  /// The comparison per kind, stated once:
  ///
  ///  * an ENTRY compares the VALUE BYTES the restore would write ([RestoreItem.resolvedBytes])
  ///    against the bytes the walk read for that address - no extra request;
  ///  * a SEMANTIC SCRIPT compares the v3 IMAGE the restore would write (the compiled archive
  ///    script) against the bytes the device holds, so a body the write would not change is the
  ///    same and a previous-generation or differently-compiled one is a replace;
  ///  * a RAW FILE compares its bytes against the device's;
  ///  * a SUBSCRIPTION compares its identity ([requesterKey]) and then its trigger and timing;
  ///  * an SNDB entry compares the serial's address in the roster.
  void _classifyItem(RestoreItem item) {
    final target = item.targetDevice;
    if (target == null) return;
    final inventory = inventories[target.id];
    switch (item.kind) {
      case RestoreKind.entry:
        // "The device does not carry this address" is an ADD - the archive has it and the device
        // does not. It stays unready (`prepareDynamicBlocks` creates a dynamic block's missing
        // structure while the restore runs), so it is shown and counted, not ticked.
        if (item.issue == noEntryIssue || item.issue == noBlockIssue) {
          item.diff = DiffKind.add;
          item.diffNote = 'the device carries no such entry';
          return;
        }
        if (item.issue != null) return;
        final bytes = item.resolvedBytes;
        final live = item.targetEntry;
        if (bytes == null || live == null) return;
        // A row the device holds with NO value (Size 0), a length the archive does not declare, or
        // another type, is a row an earlier write left in the WRONG SHAPE - a dynamic row carries
        // its own type and length, so the write re-creates it in the archive's shape
        // (`resolveEntryBytes`). Such a row is never "same": measured on the rig 2026-10-25,
        // `Dynamic[0]` field 4 key 0 holds `Number` at size 1 where a Number is 4 bytes, and the
        // emote selector's read of it lands as SCRIPT_ERR_TYPE until a write gives it the right size.
        final declared = dataTypeFromWord(item.entry!.type);
        if (bytes.isNotEmpty && live.meta.size != bytes.length) {
          item.diff = DiffKind.change;
          item.diffNote =
              "the device's row holds ${live.meta.size} byte(s) where this "
              'write carries ${bytes.length}: the write gives the address the '
              'size its type needs';
          return;
        }
        if (item.block!.isDynamic &&
            declared != null &&
            declared != live.meta.dataType) {
          item.diff = DiffKind.change;
          item.diffNote =
              'the device holds ${dataTypeWord(live.meta.dataType)} where the '
              'archive declares ${dataTypeWord(declared)}: the write re-creates '
              'the row in the archive\'s type';
          return;
        }
        if (sameBytes(bytes, live.value)) {
          item.diff = DiffKind.same;
          return;
        }
        item.diff = DiffKind.change;
        item.diffNote = live.value.isEmpty
            ? "the device did not return this entry's value, so it cannot "
                  'compare as the same'
            : 'the device holds a different value';
      case RestoreKind.script:
        if (item.issue != null) return;
        final script = item.script!;
        // A script with no slot has no file to compare with (it is written but never loaded).
        if (script.slot < 0) return;
        final name = scriptFileName(script.slot);
        if (inventory == null || inventory.fileNames == null) {
          item.diff = DiffKind.change;
          item.diffNote =
              'the device did not return its file table, so $name cannot be '
              'compared';
          return;
        }
        if (!inventory.holds(name)) {
          item.diff = DiffKind.add;
          item.diffNote = 'the device holds no $name';
          return;
        }
        final held = inventory.bytesOf(name);
        if (held == null) {
          item.diff = DiffKind.change;
          item.diffNote = 'the bytes of $name could not be read back';
          return;
        }
        final same = sameScript(script, held, compiled: item.compiledScript);
        if (same == null) return; // the archive's own script cannot be compiled
        if (same) {
          item.diff = DiffKind.same;
          return;
        }
        item.diff = DiffKind.change;
        item.diffNote = 'the device holds a different $name';
      case RestoreKind.subscription:
        if (item.issue != null) return;
        final requesters = inventory?.requesters;
        if (requesters == null) {
          item.diff = DiffKind.change;
          item.diffNote =
              'the device did not return its requester table, so this entry '
              'cannot be compared';
          return;
        }
        final identity = archiveRequesterIdentity(item);
        if (identity == null) return; // an address does not resolve here
        final live = requesters
            .where(
              (e) =>
                  requesterKey(e.providerAddr, e.sourceReg, e.targetReg) ==
                  identity,
            )
            .firstOrNull;
        if (live == null) {
          item.diff = DiffKind.add;
          item.diffNote = 'the device carries no entry for this subscription';
          return;
        }
        if (sameSubscription(item.subscription!, live)) {
          item.diff = DiffKind.same;
          return;
        }
        item.diff = DiffKind.change;
        item.diffNote =
            'the device carries the entry with a different trigger or timing';
      case RestoreKind.sndb:
        if (item.issue != null) return;
        final entry = item.sndbEntry!;
        final roster = inventory?.sndb;
        if (roster == null) {
          item.diff = DiffKind.change;
          item.diffNote =
              'the SNDB roster could not be read, so this record cannot be '
              'compared';
          return;
        }
        final id = idFromString(entry.address);
        final record = roster
            .where((r) => r.serial == entry.serial)
            .firstOrNull;
        if (record == null) {
          item.diff = DiffKind.add;
          item.diffNote = 'the SNDB carries no record for this serial';
          return;
        }
        if (id != null && record.id == id) {
          item.diff = DiffKind.same;
          return;
        }
        item.diff = DiffKind.change;
        item.diffNote =
            'the SNDB names this serial at ${idToString(record.id)}';
      case RestoreKind.file:
        final file = item.file!;
        // The apply skips the file table itself, so it is not a difference to show.
        if (file.name == '.TABLE') return;
        if (inventory == null || inventory.fileNames == null) {
          item.diff = DiffKind.change;
          item.diffNote =
              'the device did not return its file table, so ${file.name} cannot '
              'be compared';
          return;
        }
        if (!inventory.holds(file.name)) {
          item.diff = DiffKind.add;
          item.diffNote = 'the device holds no ${file.name}';
          return;
        }
        final held = inventory.bytesOf(file.name);
        if (held == null) {
          // The bytes were not read back (the file is larger than [diffReadLimit], or the read
          // failed), so the size its table records is the fact there is - and it is a real
          // comparison when it differs.
          final size = inventory.sizeOf(file.name);
          if (size == null) {
            item.diff = DiffKind.change;
            item.diffNote =
                'the file table records no size for ${file.name}, so it cannot '
                'be compared';
            return;
          }
          if (size != file.bytes.length) {
            item.diff = DiffKind.change;
            item.diffNote =
                'the device holds $size B, the archive '
                '${file.bytes.length} B';
            return;
          }
          item.diff = DiffKind.same;
          item.diffNote =
              'compared by size ($size B on both): it is larger than '
              '${diffReadLimit ~/ 1024} KiB, so a plan does not read it back';
          return;
        }
        if (sameBytes(held, file.bytes)) {
          item.diff = DiffKind.same;
          return;
        }
        item.diff = DiffKind.change;
        item.diffNote =
            'the device holds a different ${file.name} '
            '(${held.length} B on the device, ${file.bytes.length} B in the '
            'archive)';
    }
  }

  /// The identity ([requesterKey]) the archive names for a subscription item, resolved exactly as
  /// the apply resolves it, or null when one of its addresses does not resolve here.
  String? archiveRequesterIdentity(RestoreItem item) {
    final s = item.subscription!;
    final target = item.targetDevice;
    if (target == null) return null;
    final provider = resolveArchiveAddress(this, s.provider);
    final providerDev = providerDeviceFor(liveDevices, s.provider);
    final source = providerDev?.resolveRef(s.source);
    final targetReg =
        target.resolveRef(s.target) ?? archiveRefReg(item.device, s.target);
    if (provider == null || source == null || targetReg == null) return null;
    return requesterKey(provider, source, targetReg);
  }

  /// Re-derives the plan's deletions: the loaded script slots and the requester entries a target
  /// holds that the archive does not name.
  ///
  /// The predicates are the ones the apply's two sweeps act on (`pruneScriptSlots`,
  /// `pruneRequesterTable`), stated against the plan's own read so the page shows what the apply
  /// would do - a loaded slot is settled only when it holds the archive's script in the slot the
  /// archive names for it, and a requester entry is settled only when the archive names its
  /// identity.
  ///
  /// This is a SNAPSHOT taken before the restore runs: the sweep re-reads both tables and decides
  /// again (a sole off-slot copy of an archive script is kept, and named), so this list is what
  /// the plan expects to delete and the run's report is what it did.
  void _buildRemovals() {
    for (final removal in removals) {
      _removalChoices[removal.identity] = removal.selected;
    }
    removals.clear();
    final seen = <String>{};
    final slotsByTarget = _scriptSlotsByTarget();
    // Pass 1: the slot rows for EVERY source. A file row asks whether the slot holding that file
    // still holds it after this run's slot phase, so it must be built against the finished set -
    // two sources restored onto one node share one slot table and one file table.
    for (final source in devices) {
      final target = deviceTargets[source.id];
      if (target == null) continue;
      _buildScriptRemovals(
        source,
        target,
        inventories[target.id],
        slotsByTarget[target.id],
        seen,
      );
    }
    // Pass 2: the file-table mirror of the slot sweep - a stored `SCR_XXX` no script of the
    // archive needs is stale, and stays loadable until it is deleted (that is how `SCR_000`
    // survived bambi's restore) - and the requester entries, which depend on neither.
    for (final source in devices) {
      final target = deviceTargets[source.id];
      if (target == null) continue;
      final inventory = inventories[target.id];
      _buildScriptFileRemovals(source, target, inventory, seen);
      _buildRequesterRemovals(source, target, inventory, seen);
    }
  }

  /// The archive's script slots per live TARGET: the slots the archive names ([named]) and the
  /// ones it names but this run does not restore ([leftOut] - an unticked, or unplaceable, row).
  ///
  /// Per target, not per source: slots belong to the node, so two archive devices remapped onto
  /// one node share one slot table and their sets are unioned - exactly as `pruneScriptSlots`
  /// unions them. Decided per source instead, each archive would read the other archive's script
  /// as a leftover, and the page would print DELETE rows for scripts the run keeps: the one claim
  /// this viewer exists to make truthfully.
  Map<int, ({Set<int> named, Set<int> leftOut})> _scriptSlotsByTarget() {
    final named = <int, Set<int>>{};
    final leftOut = <int, Set<int>>{};
    for (final item in items) {
      final target = deviceTargets[item.device.id];
      if (target == null) continue;
      final slot = _scriptIdOf(item);
      if (slot == null) continue;
      named.putIfAbsent(target.id, () => <int>{}).add(slot);
      if (!item.selected || !item.ready) {
        leftOut.putIfAbsent(target.id, () => <int>{}).add(slot);
      }
    }
    return {
      for (final MapEntry(key: id, value: slots) in named.entries)
        id: (named: slots, leftOut: leftOut[id] ?? const <int>{}),
    };
  }

  /// The loaded slots of a target the sweep would unload, read against the archive's slots for
  /// that TARGET ([archiveSlots], unioned over every source restored onto it).
  ///
  /// A slot is NOT a deletion when it holds the archive's script in the slot the archive names
  /// for it (the shape the restore is after), when the archive names the file but the archive's
  /// own slot does not hold it (the sweep keeps the sole surviving copy, and names it), or when
  /// the slot belongs to a row the user unticked.
  ///
  /// The section the row is listed under is the first source restored onto the target; the row
  /// itself belongs to the NODE, so [_addRemoval] keeps it to one row however many sources share
  /// the target.
  void _buildScriptRemovals(
    BackupDevice source,
    LiveDevice target,
    LiveInventory? inventory,
    ({Set<int> named, Set<int> leftOut})? archiveSlots,
    Set<String> seen,
  ) {
    if (target.capabilities & Capability.scripts == 0) return;
    final loaded = inventory?.loadedSlots;
    // The slot map was not read: nothing may be claimed about what the target runs.
    if (loaded == null) return;
    final named = archiveSlots?.named ?? const <int>{};
    final leftOut = archiveSlots?.leftOut ?? const <int>{};
    for (final e in loaded.entries) {
      final slot = e.key;
      final fileId = e.value;
      // The archive's script, in the slot the archive names for it.
      if (slot == fileId && named.contains(fileId)) continue;
      // "Not selected", not "not in the archive".
      if (leftOut.contains(slot) || leftOut.contains(fileId)) continue;
      String? why;
      if (named.contains(fileId)) {
        // The archive names this file, so the slot is a second copy of it - unless the archive's
        // own slot does not hold it, in which case this is the sole surviving copy and the sweep
        // keeps it rather than delete the script.
        if (loaded[fileId] != fileId) continue;
        why =
            'a second copy of ${scriptFileName(fileId)} (the archive names '
            'slot $fileId)';
      }
      _addRemoval(
        RestoreRemoval(
          kind: RestoreKind.script,
          device: source,
          target: target,
          slot: slot,
          fileId: fileId,
          why: why,
        ),
        seen,
      );
    }
  }

  /// The stored `SCR_XXX` files of one source's target that no script the archive for that target
  /// needs - the file-table mirror of [_buildScriptRemovals], built from the same predicate the
  /// sweep acts on ([archiveScriptFiles]) so the page and the apply cannot disagree.
  ///
  /// A file is NOT a deletion when the archive's scripts need it, when its row is unticked in the
  /// archive ([archiveScriptFiles.leftOut] - unselected, not stale), when its DELETE row is
  /// unticked on the page, or when a slot that THIS RUN LEAVES LOADED still holds it
  /// ([_filesStillHeldByASlot]) - the slot sweep owns that row. A slot this run unloads is not
  /// protection: `pruneScriptSlots` runs first, so by the time the file sweep reads the slot map
  /// the slot no longer holds the file, and a stale `SCR_000` behind an unloaded slot is exactly
  /// the file that survived bambi's restore. The sweep's own post-phase read is the safety net.
  void _buildScriptFileRemovals(
    BackupDevice source,
    LiveDevice target,
    LiveInventory? inventory,
    Set<String> seen,
  ) {
    if (target.capabilities & Capability.scripts == 0) return;
    final names = inventory?.fileNames;
    // The table was not read: nothing may be claimed about what the target holds.
    if (names == null) return;
    final archive = archiveScriptFiles(this, target.id);
    // This run is not the whole of the target's scripts, so nothing can be told from stale.
    if (archive.uncovered.isNotEmpty) return;
    final unticked = untickedScriptFiles(target.id);
    final held = _filesStillHeldByASlot(target.id, inventory?.loadedSlots);
    final sorted = names.toList()..sort();
    for (final name in sorted) {
      final id = scriptFileId(name);
      if (id == null) continue;
      if (archive.needed.contains(id)) continue;
      if (archive.leftOut.contains(id)) continue;
      if (unticked.contains(id)) continue;
      if (held.contains(id)) continue;
      _addRemoval(
        RestoreRemoval(
          kind: RestoreKind.file,
          device: source,
          target: target,
          fileName: name,
          fileSize: inventory?.sizeOf(name),
        ),
        seen,
      );
    }
  }

  /// The `SCR_XXX` file ids a loaded slot still holds AFTER this run's slot phase.
  ///
  /// A loaded slot is released by the slot sweep unless the plan keeps it: a slot with no DELETE
  /// row (the archive's own script in the archive's slot, or a sole off-slot copy the sweep
  /// declines to unload) and a slot whose row the user unticked both survive, and the file behind
  /// them is the slot sweep's business, not the file sweep's. A slot with a SELECTED DELETE row is
  /// unloaded before [pruneScriptFiles] reads the map, so its file is stale and must be planned -
  /// the plan-time mirror of the sweep's live read.
  Set<int> _filesStillHeldByASlot(int targetId, Map<int, int>? loaded) {
    if (loaded == null || loaded.isEmpty) return const {};
    final unloading = <int>{
      for (final r in removals)
        if (r.kind == RestoreKind.script &&
            r.target.id == targetId &&
            r.selected)
          r.slot!,
    };
    return {
      for (final e in loaded.entries)
        if (!unloading.contains(e.key)) e.value,
    };
  }

  /// The requester entries one source's target holds that the archive does not name.
  void _buildRequesterRemovals(
    BackupDevice source,
    LiveDevice target,
    LiveInventory? inventory,
    Set<String> seen,
  ) {
    if (target.capabilities & Capability.subscriptionRequest == 0) return;
    final held = inventory?.requesters;
    // The table was not read (or the archive names an entry that does not resolve here, which is
    // the case the prune declines on): nothing to say about what the target carries.
    if (held == null) return;
    final archive = archiveRequesterKeys(this, source);
    final wanted = archive.wanted;
    if (wanted == null) return;
    for (final entry in held) {
      final key = requesterKey(
        entry.providerAddr,
        entry.sourceReg,
        entry.targetReg,
      );
      if (wanted.contains(key)) continue;
      _addRemoval(
        RestoreRemoval(
          kind: RestoreKind.subscription,
          device: source,
          target: target,
          trid: entry.trid,
          key: key,
        ),
        seen,
      );
    }
  }

  /// Adds [removal], restoring the choice the user made before the last classification re-derived
  /// the list, and never listing the same live row twice (two source devices can share a target).
  void _addRemoval(RestoreRemoval removal, Set<String> seen) {
    if (!seen.add(removal.identity)) return;
    final choice = _removalChoices[removal.identity];
    if (choice != null) removal.selected = choice;
    removals.add(removal);
  }
}

/// The `SCR_XXX` file id a script item addresses: the slot a semantic script loads into, or the
/// id a raw script file's name carries - null for any other kind, and for a semantic script the
/// archive could not place in a slot.
///
/// One predicate for both readers of the script files (the slot sweep's per-target sets and the
/// file-table mirror of it, [archiveScriptFiles]), so "which file does this item own" cannot mean
/// two different things.
int? _scriptIdOf(RestoreItem item) => switch (item.kind) {
  RestoreKind.script => item.script!.slot >= 0 ? item.script!.slot : null,
  RestoreKind.file => scriptFileId(item.file!.name),
  _ => null,
};

/// The script FILES a run needs on live node [targetId], the ones it was told to leave out, and
/// the archive scripts no item of this run accounts for.
///
/// One function for both readers - the plan's deletion rows (`_buildScriptFileRemovals`) and the
/// apply's file sweep (`pruneScriptFiles`) - so "the archive needs this file" cannot mean two
/// different things. The file-table mirror of the slot sweep's predicate: a `SCR_XXX` file's id IS
/// the slot it backs (`SCR_004` -> slot 4), so the archive's scripts and the file ids are one set.
///
/// * [needed] - the ids this run restores: every archive script whose item is selected and ready,
///   plus every FUNCTION LIBRARY such a script's image references. A library the archive carries
///   is one of those scripts; a library it does not carry is still needed, because deleting the
///   file a restored script calls into would break the script this run just installed.
/// * [leftOut] - the ids of archive scripts whose item is unticked or unplaceable, plus the
///   library files those scripts name. Not selected, so not stale: the file stays and the report
///   names it as kept by selection. A script the compile refused is still the script the device
///   may be running, so its libraries are kept for the same reason.
/// * [uncovered] - archive script ids with NO item at all. Non-empty means this run is not the
///   whole of the target's scripts, and both readers decline: nothing can be told from stale.
///
/// Per TARGET, not per source: files belong to the node, so two archive devices remapped onto one
/// target share one file table and their sets are unioned.
({Set<int> needed, Set<int> leftOut, Set<int> uncovered}) archiveScriptFiles(
  RestorePlan plan,
  int targetId,
) {
  final needed = <int>{};
  final leftOut = <int>{};
  final uncovered = <int>{};
  for (final source in plan.devices) {
    if (plan.deviceTargets[source.id]?.id != targetId) continue;
    final covered = <int>{};
    for (final item in plan.items) {
      if (item.device.id != source.id) continue;
      final id = _scriptIdOf(item);
      if (id == null) continue;
      covered.add(id);
      if (item.selected && item.ready) {
        needed.add(id);
        needed.addAll(scriptLibrariesOf(item));
      } else {
        leftOut.add(id);
        // The account this run cannot write is still on the device: an unticked script keeps
        // running, and one the compile refused keeps the old file it held. Deleting a library it
        // calls into would break that script, so its libraries are left out with it.
        leftOut.addAll(scriptLibrariesOf(item));
      }
    }
    for (final script in source.scripts) {
      if (script.slot >= 0 && !covered.contains(script.slot)) {
        uncovered.add(script.slot);
      }
    }
    for (final file in source.files) {
      final id = scriptFileId(file.name);
      if (id != null && !covered.contains(id)) uncovered.add(id);
    }
  }
  return (needed: needed, leftOut: leftOut, uncovered: uncovered);
}

/// The `SCR_XXX` file ids a script item's image references as a function library - the files a
/// restore must not delete, because a script this run installs calls into them.
///
/// A semantic script carries its function reservations (`BackupFunction.library`, the global
/// ones); a raw `SCR_XXX` carries them in its bytes, which is the same read the reload phase
/// makes (`linkedLibraries`). No image is rebuilt here: the plan must not pay for encoding every
/// script to answer a file-table question.
Set<int> scriptLibrariesOf(RestoreItem item) => switch (item.kind) {
  RestoreKind.script => {
    for (final f in item.script!.functions)
      if (f.isGlobal && f.library != 0) f.library,
  },
  RestoreKind.file => {
    for (final link
        in linkedLibraries(item.file!.bytes) ?? const <ScriptLibraryLink>[])
      if (link.library != 0) link.library,
  },
  _ => const <int>{},
};

/// The live device a source device restores into: serial first (exact identity), then the
/// id, the name, a device carrying the source's first block type, and finally any live device.
LiveDevice? matchLiveDevice(BackupDevice source, List<LiveDevice> live) {
  if (source.serial != null) {
    final bySerial = live.where((d) => d.serial == source.serial).firstOrNull;
    if (bySerial != null) return bySerial;
  }
  return live.where((d) => d.id == source.id).firstOrNull ??
      live
          .where((d) => d.name.toLowerCase() == source.name.toLowerCase())
          .firstOrNull ??
      live
          .where(
            (d) => d.blocks.any(
              (b) => b.type == source.blocks.firstOrNull?.typeIndex,
            ),
          )
          .firstOrNull ??
      live.firstOrNull;
}

/// The ids of every device on the bus: the directly connected core, plus every node its SNDB
/// roster names (id 0 is the unassigned marker, never a device).
Future<List<int>> _networkNodeIds() async {
  final ids = <int>{coreId};
  for (final entry in await sndbEntries()) {
    if (entry.id != 0) ids.add(entry.id);
  }
  return ids.toList()..sort();
}

/// Walks every device on the bus into a live snapshot, in address order.
///
/// Read off the wire rather than from the app's device database, so a plan describes the rig as
/// it is now (and a `dart run` tool can build one). Sequential on purpose: the RS bus is
/// half-duplex and the connection layer serialises requests, so concurrent reads would not
/// overlap.
///
/// A node that answered its identity but not its block list is reported in `unread` instead of
/// being dropped from `live`: dropping it would make a live device look like one that is not on
/// the rig at all.
Future<({List<LiveDevice> live, Map<int, UnreadNode> unread})>
_readLiveDevices({RestoreProgressCallback? onProgress}) async {
  final live = <LiveDevice>[];
  final unread = <int, UnreadNode>{};
  final ids = await _networkNodeIds();
  for (var i = 0; i < ids.length; i++) {
    final id = ids[i];
    onProgress?.call(
      RestoreProgress(
        phase: 'scan',
        label: 'Scanning ${idToString(id)}',
        completed: i,
        total: ids.length,
      ),
    );
    final read = await readLiveDevice(id);
    final snapshot = read.device;
    if (snapshot != null) {
      live.add(snapshot);
    } else if (read.unread != null) {
      unread[id] = read.unread!;
    }
    onProgress?.call(
      RestoreProgress(
        phase: 'scan',
        label: 'Scanning ${idToString(id)}',
        completed: i + 1,
        total: ids.length,
      ),
    );
  }
  return (live: live, unread: unread);
}

/// Builds a restore plan for [devices] against the currently known devices: the live snapshot,
/// then what each device holds beyond it, then [planFromSnapshot].
///
/// The extra reads this costs (one file table, one slot map and one requester table per live
/// device, plus one file read per archive file the table names) are what let the plan classify
/// every row as add / replace / same / delete. A register entry costs nothing extra: the walk
/// already read its value with its metadata.
Future<RestorePlan> buildRestorePlan(
  List<BackupDevice> devices, {
  RestoreProgressCallback? onProgress,
  Map<int, String> linkRefusedBlocks = const {},
}) async {
  final read = await _readLiveDevices(onProgress: onProgress);
  final inventories = await _readInventories(
    read.live,
    devices,
    onProgress: onProgress,
  );
  return planFromSnapshotChunked(
    devices: devices,
    live: read.live,
    unread: read.unread,
    inventories: inventories,
    linkRefusedBlocks: linkRefusedBlocks,
    onProgress: onProgress,
  );
}

/// Builds a plan from a snapshot the caller already holds.
///
/// This is the shape [buildRestorePlan] ends in, and the one a test or a `dart run` tool uses to
/// classify an archive against a synthetic device without a rig. [inventories] is what the live
/// devices hold beyond their block walk; a device without one is classified as "could not
/// compare" rather than as an empty device.
RestorePlan planFromSnapshot({
  required List<BackupDevice> devices,
  required List<LiveDevice> live,
  Map<int, UnreadNode> unread = const {},
  Map<int, LiveInventory> inventories = const {},
  Map<int, String> linkRefusedBlocks = const {},
}) {
  final targets = _matchTargets(devices, live);
  final items = <RestoreItem>[];
  for (final device in devices) {
    _planDeviceItems(device, items);
  }
  final plan = _assemblePlan(
    devices: devices,
    live: live,
    items: items,
    targets: targets,
    unread: unread,
    inventories: inventories,
    linkRefusedBlocks: linkRefusedBlocks,
  );
  plan.resolve();
  _tickRestorable(plan);
  return plan;
}

/// [planFromSnapshot], with a bar that moves.
///
/// The same plan, built and classified in slices with a frame between them: a big archive's
/// classification is ~90 ms of pure CPU as one block, which is four dropped frames on the page that
/// is showing it. [onProgress] is called with *items scanned of N* - the real row count, not an
/// estimate.
Future<RestorePlan> planFromSnapshotChunked({
  required List<BackupDevice> devices,
  required List<LiveDevice> live,
  Map<int, UnreadNode> unread = const {},
  Map<int, LiveInventory> inventories = const {},
  Map<int, String> linkRefusedBlocks = const {},
  RestoreProgressCallback? onProgress,
}) async {
  final targets = _matchTargets(devices, live);
  final items = <RestoreItem>[];
  for (var i = 0; i < devices.length; i++) {
    _planDeviceItems(devices[i], items);
    onProgress?.call(
      RestoreProgress(
        phase: 'plan',
        label: 'Planning ${devices[i].name}',
        completed: i + 1,
        total: devices.length,
      ),
    );
    await _yieldFrame();
  }
  final plan = _assemblePlan(
    devices: devices,
    live: live,
    items: items,
    targets: targets,
    unread: unread,
    inventories: inventories,
    linkRefusedBlocks: linkRefusedBlocks,
  );
  await plan.resolveChunked(onProgress: onProgress);
  _tickRestorable(plan);
  return plan;
}

/// The live device each archived device restores onto, by source device id.
Map<int, LiveDevice> _matchTargets(
  List<BackupDevice> devices,
  List<LiveDevice> live,
) {
  final targets = <int, LiveDevice>{};
  for (final source in devices) {
    final match = matchLiveDevice(source, live);
    if (match != null) targets[source.id] = match;
  }
  return targets;
}

/// One archived device's rows, in the order a restore writes them.
void _planDeviceItems(BackupDevice device, List<RestoreItem> items) {
  for (final block in device.blocks) {
    for (final entry in block.entries) {
      // A reserved placeholder carries neither a type nor a value, so there is nothing to
      // write; planning it would report it as an unready item on every restore forever.
      // A structural row (a dynamic block's non-persistent entry) is planned the same way -
      // not at all: it carries no value, its only job is the structure that
      // `prepareDynamicBlocks` rebuilds from these same rows.
      if (!restoresEntryValue(entry)) continue;
      items.add(
        RestoreItem(
          kind: RestoreKind.entry,
          device: device,
          block: block,
          entry: entry,
        ),
      );
    }
  }
  for (final script in device.scripts) {
    items.add(
      RestoreItem(kind: RestoreKind.script, device: device, script: script),
    );
  }
  for (final sub in device.requesterSubscriptions) {
    items.add(
      RestoreItem(
        kind: RestoreKind.subscription,
        device: device,
        subscription: sub,
      ),
    );
  }
  // The provider entries the device serves are NOT restored: a provider entry is created by
  // the requester that owns it, and the restored requester re-registers itself (CID 0x01 Change
  // on the first tick after it is written, and again at boot), so the node's provider table is
  // rebuilt by that mechanism. Writing it here as well duplicated the work and its read-back
  // verification raced with the node's own table churn (B34).
  for (final sndb in device.sndb) {
    items.add(
      RestoreItem(kind: RestoreKind.sndb, device: device, sndbEntry: sndb),
    );
  }
  // A layout has a semantic form, so its bytes are rebuilt from the semantic map and written
  // through the SAME file item the raw path uses: the layout file is written before the block
  // entries, and the display's LayoutFile entry (an ordinary entry item) is written after it, so
  // the field's trigger loads the layout as it lands. A layout the rebuild cannot describe is
  // reported and skipped rather than written as a truncated map; the capture never produces one
  // (it only stores what the decoder accepted), so this is an edited-archive case.
  for (final layout in device.layouts) {
    try {
      items.add(
        RestoreItem(
          kind: RestoreKind.file,
          device: device,
          file: BackupFile(
            name: layout.file,
            kind: 'LED layout',
            data: base64Encode(layout.toImage()),
          ),
        ),
      );
    } on FormatException catch (error) {
      AppDiagnostics.log(
        'backup',
        'layout ${layout.file} of ${device.name} cannot be rebuilt: $error',
      );
    }
  }
  for (final file in device.files) {
    // A file is skipped only when it has a semantic form: a Script rebuilt from
    // `RestoreKind.script`, a layout rebuilt from `device.layouts`, or the requester-subscription
    // table from `RestoreKind.subscription` (the device regenerates its own `.SUBREQ` when it
    // saves). A Script or layout whose image failed to parse has no semantic form and is written
    // back from its raw bytes - which is how an archive captured before layouts had a semantic
    // form still restores its `LAY_1`.
    if (!restoresAsRawFile(device, file)) continue;
    items.add(RestoreItem(kind: RestoreKind.file, device: device, file: file));
  }
}

/// The plan object itself, before it is resolved against its targets.
RestorePlan _assemblePlan({
  required List<BackupDevice> devices,
  required List<LiveDevice> live,
  required List<RestoreItem> items,
  required Map<int, LiveDevice> targets,
  required Map<int, UnreadNode> unread,
  required Map<int, LiveInventory> inventories,
  Map<int, String> linkRefusedBlocks = const {},
}) => RestorePlan(
  devices: devices,
  liveDevices: live,
  items: items,
  deviceTargets: targets,
  blockTargets: {},
  unreadDevices: unread,
  inventories: inventories,
  linkRefusedBlocks: linkRefusedBlocks,
);

/// Default selection: restorable items - adds, replaces AND deletes, because a restore makes the
/// device match the archive - while read-only entries and rows that cannot be placed stay
/// informational. Untouched rows are ticked too: writing an identical value is a no-op, and the
/// load a script needs to run comes from the bring-up, which only walks the rows this run writes.
/// What is ticked is therefore unchanged from before the diff view existed.
void _tickRestorable(RestorePlan plan) {
  for (final item in plan.items) {
    item.selected = item.ready;
  }
}

/// Reads what each live device holds beyond its block walk, for the plan's diff: its file table
/// and the bytes of the files the archive writes, the script slots it runs, and the requester
/// entries it carries. The SNDB roster is read once - it is the core's, not a node's.
///
/// At most four requests per device (table, file bytes per archive file the table names, slot map,
/// requester table), and only the ones its roles call for: a device without the script role has no
/// slot map to read and one without the requester role has no table.
///
/// A read that does not answer leaves its entry NULL - "could not look" is not "holds nothing",
/// and the classification says so in the row's note instead of claiming the device is empty.
Future<Map<int, LiveInventory>> _readInventories(
  List<LiveDevice> live,
  List<BackupDevice> devices, {
  RestoreProgressCallback? onProgress,
}) async {
  final sndb = await readSndbEntries();
  final wanted = _filesThePlanWrites(devices);
  final out = <int, LiveInventory>{};
  for (var i = 0; i < live.length; i++) {
    final device = live[i];
    onProgress?.call(
      RestoreProgress(
        phase: 'inventory',
        label: 'Reading what ${device.name} holds',
        completed: i,
        total: live.length,
      ),
    );
    final storage = StorageClient(deviceId: device.id);
    final table = await storage.readFileTable();
    Set<String>? names;
    final sizes = <String, int>{};
    final files = <String, List<int>>{};
    if (table != null) {
      names = <String>{};
      for (final record in table) {
        // The table's own record (index 0) names the table, not a file.
        if (record.isFiletable) continue;
        final name = normalizeFileName(record.name);
        if (name.isEmpty) continue;
        names.add(name.toUpperCase());
        sizes[name.toUpperCase()] = record.size;
      }
      for (final name in wanted) {
        if (!names.contains(name.toUpperCase())) continue;
        // Only a file this plan would write, and only one small enough to compare byte for byte
        // without turning the plan into a long read.
        if ((sizes[name.toUpperCase()] ?? 0) > diffReadLimit) continue;
        final bytes = await storage.readFile(name);
        if (bytes != null) files[name.toUpperCase()] = bytes;
      }
    }
    Map<int, int>? loaded;
    if (device.capabilities & Capability.scripts != 0) {
      loaded = await ScriptClient(deviceId: device.id).readLoadedSlotMap();
    }
    List<RequesterSubscription>? requesters;
    if (device.capabilities & Capability.subscriptionRequest != 0) {
      requesters = await SubscriptionClient(
        deviceId: device.id,
      ).readRequesterSubscriptions();
    }
    out[device.id] = LiveInventory(
      fileNames: names,
      fileSizes: sizes,
      files: files,
      loadedSlots: loaded,
      requesters: requesters,
      sndb: sndb,
    );
    onProgress?.call(
      RestoreProgress(
        phase: 'inventory',
        label: 'Reading what ${device.name} holds',
        completed: i + 1,
        total: live.length,
      ),
    );
  }
  return out;
}

/// The storage file names the archive writes: every semantic script's `SCR_XXX`, every layout's
/// file, and every file with no semantic form (which travels as raw bytes). A file that has a
/// semantic form is named too - its rebuild is what the plan compares against the bytes the device
/// holds - while `.SUBREQ` is not: it is restored through the requester table, never as a file.
Set<String> _filesThePlanWrites(List<BackupDevice> devices) {
  final names = <String>{};
  for (final device in devices) {
    for (final script in device.scripts) {
      if (script.slot >= 0) names.add(scriptFileName(script.slot));
    }
    for (final layout in device.layouts) {
      names.add(layout.file);
    }
    for (final file in device.files) {
      if (restoresAsRawFile(device, file)) names.add(file.name);
    }
  }
  return names;
}

/// The identity of one archive row's ADDRESS, for [RestorePlan.createdStructure]: the source
/// device, the block it belongs to and the field/key it names.
///
/// The structure phase creates rows by (block type, instance, field, key) for a source block, and
/// [structuralSkips] asks about exactly those coordinates - so the two cannot drift about which row
/// they mean. The source device id is part of the key because an archive can describe several
/// devices and the same address exists on each of them.
String createdRowKey(
  BackupDevice source,
  BackupBlock block,
  BackupEntry entry,
) =>
    '${source.id}:${block.typeIndex}:${block.instance}:'
    '${entry.fieldIndex}:${entry.keyIndex}';

/// The plan's STRUCTURAL rows: addresses the archive carries with NO VALUE of their own, which a
/// restore leaves as structure and never writes ([entryDeclaresNoValue]).
///
/// They are not plan items (see [restoresEntryValue]) and they are not failures. A keyed
/// dictionary's key 0 is the case: it declares a field as a `Geometry` or `Texture` dictionary and
/// "has no value of its own" (`Blocks/Render.h`), and every eye block carries nine of them. Such a
/// row has no VALUE to write, so sending one as a value turned the archive's own structure into a
/// page of FAIL lines - 18 of them, none of which was a write that could ever have landed. What the
/// row does need is its CREATE where the device lacks it, which the structure phase makes
/// ([prepareDynamicBlocks]: an empty write of a dictionary type is a marker create). The run reports
/// these rows one line each instead, with what the device state makes of the row, so `0 failed`
/// cannot be read as "nothing was left out".
///
/// Each reason says BOTH why the archive carries no value for the row
/// ([_noValueSource]) and what the device state makes of it ([_noValueOutcome]): a dictionary
/// marker is not the same fact as a volatile row the capture leaves out, and a row the archive
/// does not carry a value for may well hold a value on the device.
///
/// A row THIS RUN created has no earlier value at all, so the two devices are not the same case
/// either: [RestorePlan.createdStructure] names what the structure phase made, and such a row is
/// reported as created rather than as a value the device kept.
List<RestoreSkip> structuralSkips(RestorePlan plan) {
  final out = <RestoreSkip>[];
  for (final source in plan.devices) {
    final target = plan.deviceTargets[source.id];
    for (final block in source.blocks) {
      for (final entry in block.entries) {
        if (!entryDeclaresNoValue(entry)) continue;
        final type = dataTypeFromWord(entry.type);
        // A reserved placeholder carries neither a type nor a value: it is not a row at all.
        if (type == null || type == DataType.none) continue;
        final live = target?.findBlock(block);
        final row = live == null
            ? null
            : _matchLiveEntry(
                live.entries,
                fieldName: entry.field,
                keyName: entry.key,
                field: entry.fieldIndex,
                key: entry.keyIndex,
              );
        // A dictionary marker declares no length and sits beside the keys that carry the value:
        // its type is what makes the field a keyed dictionary, and it holds nothing else.
        final marker = entry.size == 0 && isDictionaryMarkerType(type);
        // A row the structure phase made during THIS run did not exist before it, so the report
        // must not describe the device as holding a value for it ([RestorePlan.createdStructure]);
        // a row it RE-created held something else, so that is said instead
        // ([RestorePlan.recreatedStructure]).
        final key = createdRowKey(source, block, entry);
        final created = plan.createdStructure.contains(key);
        final recreated = plan.recreatedStructure.contains(key);
        final reason =
            '${_noValueSource(entry, marker: marker)}; '
            '${_noValueOutcome(entry, marker: marker, hasTarget: target != null, hasBlock: live != null, hasRow: row != null, created: created, recreated: recreated)}';
        out.add(
          RestoreSkip(
            archive: source.name,
            target: target == null
                ? 'no target'
                : '${target.name} (${idToString(target.id)})',
            targetId: target?.id,
            kindWord: 'block field',
            subject: restoreEntrySubject(block, entry),
            reason: reason,
          ),
        );
      }
    }
  }
  return out;
}

/// Why the archive carries no value for one structural row: the first half of a
/// [RestoreSkip.reason].
///
/// [entryDeclaresNoValue] folds two different facts together, and one sentence for both is what a
/// reader got wrong: a row whose declared length is 0 carries nothing BY DESIGN (a dictionary
/// marker, or a row the firmware keeps empty), while a row the capture drops the value of
/// (`structural`) is a volatile row - it may hold a perfectly good value on the device, and what it
/// lacks is a value in the archive (`backupBlockFromVisited` in `backup.dart`: a dynamic block's
/// non-persistent row keeps its identity, type, flags and size, and only its value is dropped).
String _noValueSource(BackupEntry entry, {required bool marker}) {
  if (entry.size == 0) {
    return marker
        ? "key ${entry.keyIndex} is the field's dictionary marker: it declares "
              'the type and holds no value of its own'
        : 'the row declares no length (size 0), so there is no value to write '
              'to it';
  }
  return 'the archive carries no value for it: the row is volatile, so its '
      'value is runtime state and only its structure is restored';
}

/// What the device state makes of one structural row: the second half of a
/// [RestoreSkip.reason].
///
/// It never claims the device's row is empty: a structural row with a declared length can hold its
/// own value, and the structure phase creates a missing one zero-filled
/// ([prepareDynamicBlocks], which carries the declared type and size). A dictionary MARKER is the
/// one row WITH no length that a host write can create - an empty write of a dictionary type is its
/// create (`ValueMarkerCreatable`) - so only a zero-length row of any OTHER type says "cannot be
/// created".
///
/// [created] is the case where the row did not exist before this run and [prepareDynamicBlocks]
/// made it: there is no earlier value then, so the reason says what the run did instead of
/// crediting the device with a value it never had. It is answered FIRST, because the structure
/// phase re-reads the target after creating and that snapshot decides the rest of this function: a
/// row the run created by definition did exist on the device once the create landed.
String _noValueOutcome(
  BackupEntry entry, {
  required bool marker,
  required bool hasTarget,
  required bool hasBlock,
  required bool hasRow,
  required bool created,
  bool recreated = false,
}) {
  if (created) {
    // A marker is made as a size-0 row, not zero-filled: there are no bytes to fill.
    return entry.size == 0
        ? 'the structure phase created the marker this run, and no value was '
              'written'
        : 'the structure phase created it zero-filled this run, and no value '
              'was written';
  }
  if (recreated) {
    return 'the structure phase re-created it in the declared type and size '
        'this run, and no value was written';
  }
  if (!hasTarget) {
    return 'this rig carries no target device for the archive, so nothing was '
        'sent to it';
  }
  if (!hasBlock) {
    if (entry.size == 0) {
      return marker
          ? 'the device carries no such block; the structure phase builds the '
                'block and this marker, and no value is written to it'
          : 'the device carries no such block, and a row with no length cannot '
                'be created: the firmware refuses a write with no bytes';
    }
    return 'the device carries no such block; the structure phase builds the '
        'block and this row zero-filled, and no value is written to it';
  }
  if (!hasRow) {
    if (entry.size == 0) {
      return marker
          ? 'the device carries no such row; the structure phase creates the '
                'marker, and no value is written to it'
          : 'the device carries no such row, and a row with no length cannot be '
                'created: the firmware refuses a write with no bytes';
    }
    return 'the device carries no such row; the structure phase creates a row '
        'with a declared length zero-filled, and no value is written to it';
  }
  if (marker) return 'the device carries the row';
  return entry.size == 0
      ? 'the device carries the row, which holds no bytes of its own'
      : 'the device carries the row and keeps the value it already holds';
}

/// One line per dynamic block whose name file could not be applied, for the run's report.
///
/// The reason lives on the block the walk read ([LiveBlock.nameFault]): a `.DN_` written for
/// another table revision, one that could not be read, or one that is not a name file. It is not a
/// failure - every row was still written - but a run that stayed silent would leave a nameless
/// block unexplained, so it is named with the block it belongs to.
List<String> dynamicNameNotes(RestorePlan plan) => [
  for (final target in plan.deviceTargets.values)
    for (final block in target.blocks)
      if (block.nameFault != null)
        '${target.name} (${idToString(target.id)}) '
            '${block.typeWord} #${block.instance}: ${block.nameFault}',
];

/// The name a restore may hand to the DEVICE for a row: [archiveName] when it is a real name a
/// script could write, and '' otherwise.
///
/// An archive keeps a display LABEL for a row that has no name - `Field 5` for a dynamic row the
/// block's `.DN_` file left unnamed (`backup.dart` `visitedFieldLabel`), `Key 3` for a key -
/// because a backup written before names became the address language's business had nothing else
/// to say about the row, and an archive that may carry it stays readable. A label is not a name:
/// "a field has a name or it has a number, never a name that is a number in disguise" (owner,
/// 2026-12-06). Written into `.DN_<hex2>` it would become a stored name no script can write
/// (`@X.Field_5` is not an address, `@X.5` is) and that a later capture could not tell apart from
/// a name the user typed. So the label is display only, and this is the one place that decides it:
/// the `.DN_` handover ([rememberRestoredRowNames]) and the compile's name table
/// ([scriptFieldsFromSites], [scriptFieldsForLive]) both read their name through here.
String deviceRowName(String archiveName) =>
    scriptAddressNameWritable(archiveName) && !scriptNameIsSynthetic(archiveName)
    ? archiveName
    : '';

/// Hands one dynamic block's row names to [DynamicNameCache] - the names `saveDynamicNames` writes
/// into the block's `.DN_<hex2>` file after the next Save All.
///
/// The archive's own entry string may be a display label (`Field 5`), so each one passes
/// [deviceRowName] first: a row stated only as a label is NOT remembered, and the row then stays
/// nameless on the device. Not remembering is not the same as blanking - `writeDynamicBlockNames`
/// keeps the name the file already states for a row this write does not name, so a restore never
/// takes a name away.
///
/// The block's own name needs no such guard: an archive's dynamic block name is the device's own
/// name, read from this same file (or the app's cache before it can be written), never a label
/// made for a row.
void rememberRestoredRowNames(int deviceId, int globalIndex, BackupBlock block) {
  for (final entry in block.entries) {
    final rowName = deviceRowName(entry.field);
    if (rowName.isEmpty) continue;
    DynamicNameCache.instance.rememberEntry(
      deviceId,
      globalIndex,
      entry.fieldIndex,
      entry.keyIndex,
      rowName,
    );
  }
}

/// Creates the dynamic structure a plan's targets are missing - the blocks when absent, and the
/// entries the backup carries that the device does not - so their values can then be restored: a
/// restore writes entries into a structure that must already exist. A device wiped by a full
/// flash carries none of its dynamic blocks; one brought up by the firmware carries the blocks
/// but only the fields that firmware creates. Without this, an entry at a field the device never
/// made has no live counterpart to match and is dropped as "No matching entry" with no failure
/// recorded.
///
/// The rows it creates are every row the archive carries for a dynamic block - a persistent one
/// (whose value is then written) AND a structural one (whose value the archive does not carry and
/// which therefore only ever lands as the entry's own default). A size-0 dictionary MARKER is made
/// as an empty write, which is the firmware's marker create: the row holds no bytes, but its TYPE is
/// the only thing that tells the renderer what the field's part is (`Blocks/Vysi1Render.h`), so a
/// field appended to a block is classified as nothing - and never paints - without it. The structure
/// is the persistent part of a dynamic block: its table is device state (`.DT_<hex2>`), so a restore
/// onto a wiped target has to build it from these rows or the block's addresses do not exist at all.
///
/// Re-reads the live devices and re-points the plan afterwards, so it resolves against the
/// structure that now exists; newly restorable items join the default selection. A structure that
/// cannot be created is left alone (its entries stay unready). Returns how many were created.
///
/// Every row it does create is recorded in [RestorePlan.createdStructure]: a structural row then
/// exists only because this phase made it, and the report must say that instead of describing the
/// device as keeping a value the row never held.
Future<int> prepareDynamicBlocks(RestorePlan plan) async {
  // The sets describe what THIS run's structure phase created: a plan applied a second time must
  // not carry the previous run's creations into the new report, where the row is now one the
  // device holds.
  plan.createdStructure.clear();
  plan.recreatedStructure.clear();
  plan.structureRows.clear();
  var created = 0;
  for (final source in plan.devices) {
    final target = plan.deviceTargets[source.id];
    if (target == null) continue;
    final reg = RegisterClient(deviceId: target.id);
    for (final block in source.blocks) {
      if (!isDynamicType(block.typeIndex)) continue;
      final existing = target.findBlock(block);
      final global =
          ((block.typeIndex - dynamicTypeBase) << 6) | block.instance;
      final dyn = DynBlock(
        index: global,
        meta: ValueInfo(type: block.typeIndex),
        name: block.name,
      );
      // The names this restore is about to give the block live in its `.DN_<hex2>` file, and
      // that file is written beside the table Save All writes (`RegisterClient.saveAll` ->
      // `saveDynamicNames`). Hand them over here, where every archive row of every target is
      // already being walked, so the file names the rows the run writes and not just the block.
      DynamicNameCache.instance.rememberBlock(target.id, global, block.name);
      // A row the archive states only as a LABEL (`Field 5`) stays nameless on the device: the
      // label is what a view prints, never a name written into the file (see
      // [rememberRestoredRowNames]).
      rememberRestoredRowNames(target.id, global, block);
      if (existing == null) {
        if (await reg.createDynamicBlock(block.name, index: global) == null) {
          continue;
        }
      }
      // Only what the device is MISSING is created here: the block when it is absent, and any
      // entry the backup carries that the device does not. A device brought up by the firmware
      // carries just the fields that firmware creates, so an entry at a low field - the
      // subscription outputs at field 0, the eyes at fields 0-2 - has no live counterpart to
      // match and the ordinary entry write drops it as "No matching entry" with no failure
      // recorded. Values are still written by the restore proper; this only makes the addresses
      // exist so they can be.
      //
      // The live row is keyed to its own shape as well as its address, because a row that is
      // there in the WRONG shape is not structure this run can use: a row whose Size is 0 is one an
      // earlier zero-length write poisoned (the address resolves to no data and a scalar read of it
      // lands as SCRIPT_ERR_TYPE), and a row of another type holds something else entirely. Both are
      // re-created below - `SetEntry` gives the address a size again as soon as a write carries one.
      final present = <String, LiveEntry>{
        for (final e in existing?.entries ?? const <LiveEntry>[])
          '${e.field}:${e.key}': e,
      };
      // Recreate the block's field/key structure. `appendDynamicEntry` writes through a
      // BlockInfo whose key is always 0, so it creates one entry per FIELD; a keyed entry
      // (the eyes have several keys per field) has to go through `writeDynamicEntry`, which
      // carries the key in its address.
      final seen = <String>{};
      final entries = [...block.entries]
        ..sort(
          (a, b) => a.fieldIndex == b.fieldIndex
              ? a.keyIndex.compareTo(b.keyIndex)
              : a.fieldIndex.compareTo(b.fieldIndex),
        );
      for (final entry in entries) {
        if (!seen.add('${entry.fieldIndex}:${entry.keyIndex}')) continue;
        final type = dataTypeFromWord(entry.type);
        if (type == null) continue;
        final live = present['${entry.fieldIndex}:${entry.keyIndex}'];
        // Already there in the declared shape: nothing to build. For a dictionary MARKER this is
        // the ordinary case - the row the device carries is the one the renderer reads.
        if (live != null &&
            live.meta.dataType == type &&
            live.meta.size == entry.size) {
          continue;
        }
        // A row that declares NO length carries no value for a create to send. The one exception is
        // a dictionary MARKER: an empty write of a dictionary type is its CREATE, and the renderer
        // learns a field's kind only from the type on that key-0 row (`Blocks/Vysi1Render.h`), so a
        // field appended to a block - `Left Eye`'s Geometry/Texture parts - has to be given one or
        // the part is classified as nothing and never paints. The firmware refuses every OTHER empty
        // write, and refuses one over a row that already holds bytes (an empty write cannot empty a
        // value row), so a marker create is attempted only where the device holds no bytes.
        final marker = entry.size == 0 && isDictionaryMarkerType(type);
        if (entry.size == 0) {
          if (!marker || (live != null && live.meta.size != 0)) continue;
        }
        final meta = ValueInfo(
          type: type.value,
          key: entry.keyIndex,
          size: entry.size,
          // The flags decide whether the value reaches the .DV persistent space (and so
          // survives the boot recall): dropping them restores the structure but loses every
          // value on the next reboot.
          flags: flagsFromWords(entry.flags),
        );
        final zero = List<int>.filled(entry.size, 0);
        final added = marker
            ? await reg.createDictionaryMarker(
                dyn,
                entry.fieldIndex,
                entry.keyIndex,
                meta,
              )
            : entry.keyIndex == 0
            ? await reg.appendDynamicEntry(
                dyn,
                meta,
                zero,
                index: entry.fieldIndex,
              )
            : await reg.writeDynamicEntry(
                dyn,
                entry.fieldIndex,
                entry.keyIndex,
                meta,
                zero,
              );
        if (added == null) {
          // The entry the backup carries could not be created, so its value has no address to
          // land at either; leaving the item unready makes the apply report it as a failure,
          // instead of the failed create counting as a success and the entry vanishing.
          AppDiagnostics.log(
            'backup',
            'dynamic entry ${block.name}/${entry.field}[${entry.key}] '
                'not created',
          );
          continue;
        }
        created++;
        // Bookkeeping only: the report must say this row was CREATED this run rather than that
        // the device kept a value it never held ([RestorePlan.createdStructure]), and it must say
        // which of the two happened - a row the device held in another (type, size) was
        // RE-CREATED in the declared one, which is the repair a contradicting row needs.
        final key = createdRowKey(source, block, entry);
        if (live == null) {
          plan.createdStructure.add(key);
        } else {
          plan.recreatedStructure.add(key);
        }
        plan.structureRows.add(
          RestoreStructureRow(
            archive: source.name,
            target: '${target.name} (${idToString(target.id)})',
            targetId: target.id,
            kindWord: 'block field',
            subject: restoreEntrySubject(block, entry),
            shape: '${dataTypeWord(type)}, ${entry.size} byte(s)',
            held: live == null
                ? null
                : '${dataTypeWord(live.meta.dataType)}, '
                      '${live.meta.size} byte(s)',
          ),
        );
      }
    }
  }
  if (created == 0) return 0;

  final read = await _readLiveDevices();
  final live = read.live;
  plan.liveDevices
    ..clear()
    ..addAll(live);
  plan.deviceTargets.clear();
  for (final source in plan.devices) {
    final match = matchLiveDevice(source, live);
    if (match != null) plan.deviceTargets[source.id] = match;
  }
  final readyBefore = {for (final item in plan.items) item: item.ready};
  plan.resolve();
  for (final item in plan.items) {
    if (item.ready && !(readyBefore[item] ?? false)) item.selected = true;
  }
  return created;
}

/// How the restore's final **Save All** is bounded, and when it may be re-sent.
///
/// Save All is one forwarded transaction that writes every block to flash; the core's 64-slot
/// orphan cleanup and page erases can hold it for far longer than any other request, so its
/// window is its own. After a window expires the save may still be RUNNING on the node, and a
/// second save launched on top of it competes for the one link - so the timeout alone is not
/// evidence that the save was lost (see [_saveOneDevice]).
class RestoreSavePolicy {
  const RestoreSavePolicy({
    this.window = const Duration(seconds: 25),
    this.settle = const Duration(seconds: 2),
    this.probeWindow = const Duration(seconds: 2),
    this.resendWindow = const Duration(seconds: 5),
  });

  /// How long the first Save All waits for its reply (a real save may need all of it).
  final Duration window;

  /// How long to let a save that did not answer settle before asking the node anything.
  final Duration settle;

  /// The window of the one light read that asks whether the node is answering at all.
  final Duration probeWindow;

  /// The window of the re-send, which only happens once the node has answered that read.
  final Duration resendWindow;
}

/// The policy in force. A test installs a fast one; nothing in the app changes it.
RestoreSavePolicy restoreSavePolicy = const RestoreSavePolicy();

/// Saves every device a restore has written to, and reports the ones that never confirmed it.
///
/// A write sits in RAM until the device is told to save. Without this the whole run works until
/// the next power cycle and then vanishes: the core recalls requester entries pointing at
/// providers the nodes no longer carry, a node forgets the provider entry that fed one, and a
/// device that carried no subscription entries at all loses every value it was just given. So
/// every device the run touched is saved, not only the ones that carried subscription tables.
///
/// **A save that does not answer is not automatically re-sent.** The old policy was "25 s, then
/// 250 ms later 5 s more": a second Save All launched while the first was very likely still
/// running on the node, both of them through one link. A timeout says the REPLY was lost, not
/// that the save was - so the policy is now: wait for the node to go quiet, ASK it with one
/// light read, and re-send only if it answers. A node that answers is not busy, so its save is
/// not still running; a node that does not answer is either still saving or gone, and in both
/// cases a second save is the wrong thing to send. Either way the run is TOLD (a progress step
/// names the wait, and the failure names which of the two it was), because a single Save All can
/// hold one of the link's eight request slots for the whole window.
///
/// **The saves go one device at a time.** The device forwards ONE request at a time
/// (`request_gate.dart`; measured on the rig 2026-11-05 as the reason a burst loses frames), and
/// a save's window starts when the request is ADMITTED to the link, not when the node starts
/// programming flash. Four saves launched together therefore spend three of the four windows
/// queued: the fourth expires with its frame still behind the others, then waits [RestoreSavePolicy.settle]
/// and asks a node that is itself queued for a light read, gets nothing, and reports "it did not
/// answer a light read afterwards" - which reaches the user as "everything this run wrote to it is
/// in its RAM only" for a save that ran and finished (the review's finding). The premise that
/// "at once it costs the slowest of them" is false on a serialized bus: it costs the SUM, and the
/// sum does not fit one window. So the phase is sequential and its bound is
/// `ids.length` x (window + settle + probeWindow + resendWindow), i.e. 4 x 34 s = 136 s at the
/// shipped 25/2/2/5 s, with every window meaning one save on the wire.
Future<List<RestoreFailure>> _persistWrites(
  RestorePlan plan,
  Set<int> deviceIds, {
  RestoreProgressCallback? onProgress,
  UnsavedSettings? store,
}) async {
  if (deviceIds.isEmpty) return const <RestoreFailure>[];
  final ids = deviceIds.toList()..sort();
  final policy = restoreSavePolicy;
  onProgress?.call(
    RestoreProgress(
      phase: 'save',
      label:
          'Saving ${ids.length} device(s), one at a time - Save All writes every block to flash '
          'and the link carries one request at a time, so each may hold it for up to '
          '${policy.window.inSeconds} s',
      completed: 0,
      total: ids.length,
    ),
  );
  // Sequential on purpose (see above): a window is the time ONE save may be on the wire.
  final failures = <RestoreFailure>[];
  var done = 0;
  for (final id in ids) {
    final failure = await _saveOneDevice(plan, id, policy, store: store);
    if (failure != null) failures.add(failure);
    done++;
    onProgress?.call(
      RestoreProgress(
        phase: 'save',
        label: 'Saved $done/${ids.length} device(s)',
        completed: done,
        total: ids.length,
      ),
    );
  }
  return failures;
}

/// Saves one device, and says which way it failed when it did.
///
/// Returns null when the save was confirmed, and a [RestoreFailure] naming what the node did
/// otherwise: answered nothing at all (so the save may still be running and was not re-sent), or
/// answered a light read and then did not answer the re-send either.
///
/// A save that lands also **confirms the device's pending settings**: the save this run just sent
/// is the same CID 5 a settings panel's own "Save all" sends, and the restore writes the same
/// fields, so a panel's write can be durable now while its entry still says "Not saved". The
/// read-back is what decides - [confirmPendingSettings] drops only the fields the device holds,
/// exactly as the register view's button does after its own Save All. A save that failed or timed
/// out never reaches it, so the entry stays where it is.
Future<RestoreFailure?> _saveOneDevice(
  RestorePlan plan,
  int id,
  RestoreSavePolicy policy, {
  UnsavedSettings? store,
}) async {
  final client = RegisterClient(deviceId: id);
  client.trace.clear();
  var saved = await client.saveAll(timeout: policy.window);
  var outcome =
      'it answered a light read afterwards, so it was re-sent, and did not '
      'answer the re-send either';
  if (!saved) {
    // Give a save that is still programming flash the chance to finish before asking anything:
    // a node in the middle of a save does not answer, and reading it too early would itself be
    // the evidence that "the node is gone".
    await Future<void>.delayed(policy.settle);
    final answers = await _answersAStatusRead(client, policy.probeWindow);
    if (answers) {
      // The node is answering, so the save it never acknowledged is not still running: either it
      // finished and its reply was lost, or it never started. One re-send is the right ask.
      saved = await client.saveAll(timeout: policy.resendWindow);
    } else {
      outcome =
          'it did not answer a light read afterwards, so the save may still be running '
          'and it was not re-sent';
    }
  }
  if (saved) {
    // The save is the panels' save too: confirm the writes they are holding rather than assume.
    await confirmPendingSettings(client, deviceId: id, store: store);
    return null;
  }
  final target = plan.liveDevices
      .where((device) => device.id == id)
      .firstOrNull;
  return RestoreFailure.device(
    target ?? LiveDevice(id: id, name: idToString(id), blocks: const []),
    kindWord: 'save all',
    subject: 'Save All (Register CID 5)',
    meaning:
        'the device never confirmed Save All, so everything this run wrote to it is '
        'in its RAM only and will be lost at the next power cycle; $outcome',
    fault: client.trace.fault,
    clientReason: client.trace.fault == null
        ? 'Save All did not answer within ${policy.window.inSeconds} s; $outcome'
        : null,
  );
}

/// Whether the node answers one light register read: the yes/no that tells "slow" from "lost"
/// after a Save All timed out.
///
/// One send, deliberately: this is a liveness question, not a read whose value matters, so a
/// reply that never comes must cost one window rather than a retry policy's worth of them.
Future<bool> _answersAStatusRead(RegisterClient client, Duration window) async {
  final reply = await client.request(
    RegisterCid.read,
    // System block, field 0 (the device name): present on every target the app talks to.
    payload: blockInfoBytes(systemBlockTypeValue, 0, 0, 0),
    timeout: window,
  );
  return reply != null;
}

/// Whether a restored script is a function library.
///
/// A library is a FILE other scripts call into, not a program the device runs on its own: the
/// firmware links a global call by reading that file when the USING script loads
/// (`ScriptProgram.h`, link stage: `FileExists` + `ReadFromFile` + `ScriptPropFunctionLib`), and
/// `Docs/Services/Script.md` "Functions and Macros" asks only that the file be present on the
/// target. So a library never needs a slot, and must never hold one.
bool _isFunctionLibrary(RestoreItem item) =>
    item.script!.properties.contains('Function library');

/// A state the device reports for a slot that holds a script and is doing its job.
///
/// [ScriptState.waiting] is not a fault. A script that depends on its input - a switch reading a
/// light sensor - parks there between passes, and a check that called that "not running" reported
/// a clean upload as three failed writes (card t_e48f60d7, the xmas rebuild).
bool _scriptStateIsLive(int? state) =>
    state == ScriptState.running || state == ScriptState.waiting;

/// True when a state means the slot's load did not produce a runnable script.
bool _scriptStateIsFault(int? state, bool hasError) =>
    hasError ||
    state == ScriptState.error ||
    state == ScriptState.loadFailed ||
    state == ScriptState.reservedNotReady;

/// What the device says about one slot, read AFTER a command whose reply was not an ack.
///
/// A reply forwarded through the core can arrive without its flags while the device acted on the
/// command (xmas, 2026-12-05: the unload and both loads answered without an ack, and the slots were
/// loaded afterwards). So the slot's own record is the evidence, not the missing flag: [answered]
/// is false when the slot map itself did not come back, and then nothing is known about the slot.
typedef SlotObservation = ({
  bool answered,
  int? holds,
  int? state,
  bool faulted,
});

Future<SlotObservation> _observeSlot(ScriptClient client, int slot) async {
  final map = await client.readLoadedSlotMap();
  if (map == null) {
    return (answered: false, holds: null, state: null, faulted: false);
  }
  final report = await client.readState(slot);
  return (
    answered: true,
    holds: map[slot],
    state: report?.state,
    faulted: _scriptStateIsFault(report?.state, report?.hasError ?? false),
  );
}

/// A state a slot report names as a fault, for a sentence: `Load failed (7)`. Null when the device
/// did not answer its report record at all.
String? _slotStateText(int? state) =>
    state == null ? null : '${ScriptState.label(state)} ($state)';

/// One script the bring-up phase settled: what it is, why it failed (null when the slot holds it
/// and it is doing its job), and what the device reported about the slot.
///
/// [state] is the slot's own report when the load's reply was not an ack and the slot had to be
/// read back; null when the device acked the load (nothing needed proving) or would not say.
typedef ScriptBringUp = ({
  RestoreItem item,
  String? reason,
  RequestFault? fault,
  int? state,
  bool verified,
});

/// Brings up the scripts a restore wrote and reports each one's outcome.
///
/// A restored script is only a stored file: the device runs what it loads, not what it holds. The
/// load-on-boot scripts come back at the next boot, and a script that faulted earlier STAYS in
/// Error until it is explicitly started - a restore does not reboot, so without this a restored
/// rig sits with its automation dead while the restore reports success. So a script this run wrote
/// that the target does NOT already hold in its own slot is loaded, after the libraries are
/// written, and the ones marked to run on load are started.
///
/// A slot that already holds THIS file is left alone: [reloadChangedScripts] has already reloaded
/// it when the image this run wrote differs from the one the device held, and when it does not, the
/// running script is exactly what the archive asks for - a restore must not stop an animation
/// nothing in it changed. That is also why this phase is not a blanket "unload and reload every
/// script": an unchanged loaded script keeps its slot, its state and its place in a running
/// sequence.
///
/// A function library is not loaded at all: it is used through its FILE (see
/// [_isFunctionLibrary]), so it is written and left as a file, and a slot one occupies - put
/// there by an earlier build that loaded every item, or by a user - is released, so the run
/// converges on "file present, slot empty" instead of leaving the library occupying a slot. The
/// items are the scripts THIS run wrote, so a script the user left out is never loaded over
/// whatever the device already holds; and a load that fails is returned with its reason, so the
/// apply can count it rather than let the file write stand for a script that never runs.
///
/// A failed load or start also carries the [RequestFault] behind it (the FAIL flag the device set,
/// or the lost reply), because "script 4 would not load" is a symptom and the code is the cause.
///
/// A reply is not the evidence that a load landed. The nets this app drives forward the script
/// service through the core, and a forwarded reply can arrive without its flags while the device
/// acted on the command - the xmas upload's unload and both loads did. So when a command does not
/// answer an ack, the slot map and the slot's report record are read and decide: a slot that holds
/// the file and reports Running(1) or Waiting(3) is loaded, and Waiting is reported as waiting, not
/// as an error (card t_e48f60d7).
Future<List<ScriptBringUp>> _bringUpScripts(List<RestoreItem> items) async {
  final byDevice = <int, List<RestoreItem>>{};
  for (final item in items) {
    byDevice.putIfAbsent(item.targetDevice!.id, () => []).add(item);
  }
  final results = <ScriptBringUp>[];
  for (final group in byDevice.entries) {
    final client = ScriptClient(deviceId: group.key);
    // Libraries first, so a user script loaded afterwards links against the file as it now
    // stands rather than against an older library the device happened to hold.
    final ordered = [
      ...group.value.where(_isFunctionLibrary),
      ...group.value.where((i) => !_isFunctionLibrary(i)),
    ];
    for (final item in ordered) {
      final slot = item.script!.slot;
      // A script whose slot is unknown was written but cannot be loaded; there is no slot to load
      // it into, which is not a failure of the restore.
      if (slot < 0) {
        results.add((
          item: item,
          reason: null,
          fault: null,
          state: null,
          verified: false,
        ));
        continue;
      }
      final loaded = await client.loadedSlotMap();
      if (_isFunctionLibrary(item)) {
        // NEVER loaded: the file is what the using scripts read. Any slot that already holds this
        // file id is released, which is the state the archive asks for - and the one a run on a
        // rig left dirty by an older build has to reach, not leave behind.
        for (final entry in loaded.entries) {
          if (entry.value == slot) await client.unload(entry.key);
        }
        results.add((
          item: item,
          reason: null,
          fault: null,
          state: null,
          verified: false,
        ));
        continue;
      }
      // Unload and reload so the script links against the library as it now stands. A script the
      // device loaded at boot did so before the library file was replaced, and a stale link leaves
      // its global-function calls dead while the script itself reports no error. The file id and
      // the loaded slot are independent; a restored file sits at its own slot.
      //
      // A slot that already holds THIS file is left alone: [reloadChangedScripts] has already
      // reloaded it when the image this run wrote differs from the one the device held, and when
      // it does not, the running script is exactly what the archive asks for - a restore must not
      // stop an animation nothing in it changed.
      if (loaded[slot] == slot) {
        results.add((
          item: item,
          reason: null,
          fault: null,
          state: null,
          verified: false,
        ));
        continue;
      }
      // The slot is held by a DIFFERENT file - an earlier setup's script the sweep has not
      // reached yet. The archive's script belongs in its own slot, so the occupant goes.
      if (loaded.containsKey(slot)) {
        await client.unload(slot);
      }
      client.trace.clear();
      var start = item.script!.properties.contains('Run on load');
      int? seen;
      var verified = false;
      if (!await client.load(slot, slot)) {
        // The reply is not proof that the load did not land: a forwarded reply can arrive without
        // its flags. Ask the slot what it holds and what it is doing, and let that decide.
        final now = await _observeSlot(client, slot);
        if (!now.answered) {
          results.add((
            item: item,
            reason:
                'script $slot would not load, and the device did not answer its '
                'slot map to say what the slot holds',
            fault: client.trace.fault,
            state: null,
            verified: false,
          ));
          continue;
        }
        if (now.holds != slot || now.faulted) {
          final state = _slotStateText(now.state);
          results.add((
            item: item,
            reason: now.holds == slot
                ? 'script $slot would not load: the slot holds '
                      '${scriptFileName(slot)} and reports '
                      '${state ?? 'a record that could not be read'}'
                : 'script $slot would not load, and the slot holds '
                      '${now.holds == null ? 'nothing' : scriptFileName(now.holds!)}',
            fault: client.trace.fault,
            state: now.state,
            verified: true,
          ));
          continue;
        }
        seen = now.state;
        verified = true;
        // A slot that is already doing its job - Running, or Waiting on its input - holds this
        // run's file and needs no start; starting it would only send it back to its first
        // instruction.
        if (_scriptStateIsLive(seen)) start = false;
      }
      if (start) {
        client.trace.clear();
        if (!await client.setAction(slot, ScriptAction.start)) {
          final now = await _observeSlot(client, slot);
          if (!(now.answered && now.holds == slot && _scriptStateIsLive(now.state))) {
            final state = _slotStateText(now.state);
            results.add((
              item: item,
              reason:
                  'script $slot loaded but the device would not start it'
                  '${state == null ? '' : ', and the slot reports $state'}',
              fault: client.trace.fault,
              state: now.state,
              verified: now.answered,
            ));
            continue;
          }
          seen = now.state;
          verified = true;
        }
      }
      results.add((
        item: item,
        reason: null,
        fault: null,
        state: seen,
        verified: verified,
      ));
    }
  }
  return results;
}

/// One linked global function as a script FILE records it: the library's file id, and (for a
/// previous-generation reservation record) the offsets inside that library the function was
/// assembled into. A v3 body links a library by FILE (`Script.md:226`, `:273`), so its link carries
/// the id and no per-function offsets - null there, and the report prints the file alone.
typedef ScriptLibraryLink = ({
  int library,
  int? memoryOffset,
  int? instructionOffset,
});

/// The links a script IMAGE carries into function libraries.
///
/// A v3 body (`Script.md` "File Format") carries them in its library table: `LibraryCount` 16-bit
/// file ids, in link order. A file written by the previous generation carries one 16-byte
/// reservation record per referenced global function instead, whose first `u16` is the library's
/// file id ([BackupFunctionReservation.of]).
///
/// `null` means the bytes could not be read as a script file of either generation (a raw `SCR_XXX`
/// whose image never parsed, which is why it travels as bytes). That is a different answer from
/// "carries no link", and the reload phase words its report from the difference rather than
/// claiming a link it never saw.
List<ScriptLibraryLink>? linkedLibraries(List<int> image) {
  final ScriptImageHeader? header = ScriptDisassembler.tryReadHeader(image);
  if (header != null) {
    return [
      for (var i = 0; i < header.libraryCount; i++)
        (
          library: u16FromBytes(image, header.libraryOffset + 2 * i),
          memoryOffset: null,
          instructionOffset: null,
        ),
    ];
  }
  final ScriptFileData data;
  try {
    data = ScriptFileData.parse(image);
  } on FormatException {
    return null;
  }
  final records = data.functionReservations;
  return [
    for (
      var offset = 0;
      offset + scriptFunctionReservationSize <= records.length;
      offset += scriptFunctionReservationSize
    )
      _linkOf(records.sublist(offset, offset + scriptFunctionReservationSize)),
  ];
}

ScriptLibraryLink _linkOf(List<int> record) {
  final reservation = BackupFunctionReservation.of(record);
  return (
    library: reservation.library,
    memoryOffset: reservation.memoryOffset,
    instructionOffset: reservation.instructionOffset,
  );
}

/// One measured link as a report reads it: the library's file name, and - when the record states
/// them - the offsets the reservation record carries, so the claim names the bytes it came from.
String _linkText(ScriptLibraryLink link) {
  final memory = link.memoryOffset;
  final instruction = link.instructionOffset;
  if (memory == null || instruction == null) {
    return scriptFileName(link.library);
  }
  return '${scriptFileName(link.library)} (memory 0x'
      '${memory.toRadixString(16)}, instruction 0x'
      '${instruction.toRadixString(16)})';
}

/// What a restore MEASURED about the script files it wrote: per target, the script file ids whose
/// stored image differs from the image this run wrote, and why it judged them different.
///
/// A reload is a disturbance - it stops whatever was running in that slot and a reloaded script
/// comes back stopped - so the reload phase must never treat "the restore wrote this file" as
/// "this file changed". The image the device holds is read BEFORE the write and compared with the
/// image about to be written; only a real difference lands here. That is what lets a second
/// identical restore leave every running script alone, and it is a measured fact rather than an
/// assumption, as the rule requires.
class ScriptChanges {
  final Map<int, Map<int, String>> _changed = {};

  /// The links each written script IMAGE carried, per target: file id -> [linkedLibraries] of the
  /// bytes the write put there (`null` when those bytes are not readable as a script file).
  ///
  /// Recorded for every script file written, not only the changed ones: a script that did not
  /// change can still be running a stale link into a library that did, and that link is exactly
  /// what this measurement has to see. Nothing here is inferred from the archive's semantic form -
  /// it is read back out of the image, which is what the device will load.
  final Map<int, Map<int, List<ScriptLibraryLink>?>> _links = {};

  /// Notes that script file [fileId] on [targetId] is about to hold different bytes than it did,
  /// with [why] as the evidence the report quotes.
  void note(int targetId, int fileId, String why) => _changed
      .putIfAbsent(targetId, () => <int, String>{})
      .putIfAbsent(fileId, () => why);

  /// Records what the image this run wrote for script file [fileId] on [targetId] links against.
  void noteLinks(int targetId, int fileId, List<ScriptLibraryLink>? links) =>
      _links.putIfAbsent(targetId, () => {})[fileId] = links;

  /// The changed script file ids of [targetId], as file id -> why.
  Map<int, String> forTarget(int targetId) => _changed[targetId] ?? const {};

  /// The measured links of the script images this run wrote on [targetId], as file id -> links
  /// (`null` when that image cannot be read as a script file). A file id that is absent was not
  /// written by this run, so its links are not this run's to judge.
  Map<int, List<ScriptLibraryLink>?> linksForTarget(int targetId) =>
      _links[targetId] ?? const {};
}

/// The text one archive entry IS: the document it carries, or the one-time conversion of an entry
/// written before the text form (`toDraft` -> paren source). Null when the old structured form holds
/// something the language cannot state, so the caller keeps the form's own compile rather than
/// losing the script.
String? archivedScriptText(BackupScript script, {List<HexTruncation>? warnings}) {
  final text = script.text;
  if (text != null) return text;
  try {
    return archivedDocumentText(script.toDraft(warnings: warnings));
  } on ScriptDocumentRefusal {
    return null;
  } on FormatException {
    return null;
  }
}

/// [draft] written as the language's text, or null when the language cannot state it.
///
/// The one place the conversion's two refusal paths are swallowed: a caller that keeps the
/// structured form's own compile needs a null, not an exception, while a caller that has already
/// bound the draft's rows (`scriptArchiveDraft`) passes the same document the resolve produced.
String? archivedDocumentText(ScriptDraft draft) {
  try {
    final converted = printScriptDraft(draft);
    return converted.isEmpty ? null : converted;
  } on ScriptDocumentRefusal {
    return null;
  } on FormatException {
    return null;
  }
}

/// One field a `Block.Field` may name, from any device snapshot: the block's type, instance and
/// name, and the field's own index, key, written name and read metadata.
typedef ScriptFieldSite = ({
  int blockType,
  int instance,
  String blockName,
  int field,
  int key,
  String fieldName,
  ValueInfo meta,
});

/// The compile's `fields` map from [sites]: each written `Block.Field` and each numeric `@T.F`
/// form, both pointing at the one binding the metadata states.
///
/// `Script Language.md:104` makes the device's metadata the only authority a field reference may be
/// resolved against, so every caller builds the map from a device read, never from a table of
/// known blocks. One entry per field name: a multi-key field's keys are that field's cells, and the
/// compile takes the lowest key for a name (`_resolveField`).
///
/// A field that is a store of KEYED ROWS also carries one entry per key - `Name[key]` and
/// `@T.F[key]`, each its own `BlockInfo` - so a keyed reference (`.Name` or `.4`, card t_579e5b5e;
/// the subscript `[k]` is the spelling the compile refuses, card t_10773674) resolves to that
/// key's address, byte length and type. A field holds keyed rows when its block is a dynamic block
/// (every `(field, key)` is its own row with its own `ValueInfo`), when a device still answers a
/// loaded script's rows (an image written before firmware card t_0f9e4c89; a script has no field
/// of its own any more, card t_537d3062), or when it answered more than one key. A single-value
/// field of a static block - `Panel.Lux`, one record at key 0 - has NO keyed entry: the compile
/// reads that absence as "there is no key to choose" and refuses the key
/// (`ScriptCompileFault.keyOnSingleValue`) instead of quietly reading the field.
Map<String, ScriptFieldBinding> scriptFieldsFromSites(
  Iterable<ScriptFieldSite> sites,
) {
  final all = sites.toList(growable: false);
  final keysByName = <String, Set<int>>{};
  final keyedNames = <String>{};
  for (final site in all) {
    // A label is not a name ([deviceRowName]): an unnamed row groups under its block's name
    // alone, which is the key the block's own existence is registered with.
    final name = '${site.blockName}.${deviceRowName(site.fieldName)}';
    (keysByName[name] ??= <int>{}).add(site.key);
    if (isDynamicType(site.blockType) || isScriptType(site.blockType)) {
      keyedNames.add(name);
    }
  }
  for (final entry in keysByName.entries) {
    if (entry.value.length > 1) keyedNames.add(entry.key);
  }
  final out = <String, ScriptFieldBinding>{};
  final byName = <String>{};
  final byNumeric = <String>{};
  for (final site in all) {
    // A row the metadata does not name has NO name: `Block.` is not an address, so only the
    // numeric spelling below stands for it. That is the owner's rule - an unnamed field is
    // addressed by its number - and the reason a label is never folded into a key here. A display
    // LABEL is not a name either ([deviceRowName]): `Field 5` read out of an archive entry for a
    // row its setup never named never enters this map, so `@Block.Field_5` refuses and `@Block.5`
    // is how that row is written.
    final fieldName = deviceRowName(site.fieldName);
    final named = fieldName.isNotEmpty;
    final name = '${site.blockName}.$fieldName';
    final numeric = '@${site.blockType}.${site.field}';
    final binding = ScriptFieldBinding(
      target: makeBlockInfo(
        site.blockType,
        site.instance,
        site.field,
        site.key,
      ),
      name: fieldName,
      type: site.meta.type,
      size: site.meta.size,
      readOnly: site.meta.readOnly,
    );
    if (named && keyedNames.contains(name)) {
      out.putIfAbsent('$name[${site.key}]', () => binding);
    }
    if (keyedNames.contains(name)) {
      out.putIfAbsent('$numeric[${site.key}]', () => binding);
    }
    if (named && byName.add(name)) {
      out[name] = binding;
    } else if (!named) {
      // The block's name still stands when the ROW has none: the compiler reads the block's names
      // out of these keys, so the base spelling `Block.` registers the block while its empty field
      // component is skipped (an empty name is not writable). `@Block.Field_7` on that row then
      // refuses - it names a field the metadata does not state - which is the owner's rule.
      out.putIfAbsent(name, () => binding);
    }
    if (byNumeric.add(numeric)) out[numeric] = binding;
  }
  return out;
}

/// The Register field index of a loaded script's inputs and outputs
/// (`Core/Services/ScriptDefs.h`, `SCRIPT_FIELD_INPUT`/`SCRIPT_FIELD_OUTPUT`).
///
/// Only a PRE-TEXT archive still names these rows. The register no longer carries a script's I/O
/// (firmware card t_0f9e4c89), so the field index survives for one job: saying where an old
/// archive's row used to be written, so a row can be located on a target that carries it and
/// reported by name on a target that does not ([scriptArchiveRowBinding]).
const int scriptInputField = 1;
const int scriptOutputField = 2;

/// The written block name a loaded script slot had in the register: `Script 2`, written
/// `Script_2`.
///
/// Used only to NAME a pre-text archive's row (in a report) and to look it up in a target's own
/// field map - never to make a block or a field.
String scriptRowBlockName(int slot) => 'Script $slot';

/// One row a pre-text archive declares: the Register field index it was written to
/// (`Input`/`Output`), its key, and the name the archive gave the row.
typedef ScriptArchiveRow = ({int field, int key, String fieldName, String rowName});

/// The rows [script] declares in the previous generation's structured form.
///
/// A TEXT entry declares none: its I/O are the `@Block.Field` links its document writes, and
/// nothing else is stored. These rows are only ever a HINT at where an old entry's field was.
List<ScriptArchiveRow> scriptArchiveRows(BackupScript script) => [
  for (var i = 0; i < script.inputs.length; i++)
    (
      field: scriptInputField,
      key: i,
      fieldName: 'Input',
      rowName: script.inputs[i].name,
    ),
  for (var i = 0; i < script.outputs.length; i++)
    (
      field: scriptOutputField,
      key: i,
      fieldName: 'Output',
      rowName: script.outputs[i].name,
    ),
];

/// The field a pre-text archive's [row] was written to, resolved in [fields] - the TARGET's own
/// walk map - or null when the target has no field at that address.
///
/// This is all that survives of the row model (card t_537d3062, item 2b): the row LOCATES a field
/// the target already has. It never makes one - a target without it is a missing field, reported
/// by name ([scriptArchiveRowText]), not a site invented for it.
///
/// The lookup is by the name the register gave such a row - `Script 3.Output[1]` - which is the
/// key `scriptFieldsFromSites` builds for a loaded slot's row on a device that still carries one.
ScriptFieldBinding? scriptArchiveRowBinding(
  int slot,
  ScriptArchiveRow row,
  Map<String, ScriptFieldBinding> fields,
) => fields['${scriptRowBlockName(slot)}.${row.fieldName}[${row.key}]'];

/// How a row a target has no field for is named in a report:
/// `Script 0.Input[0] "Target temperature"`.
String scriptArchiveRowText(int slot, ScriptArchiveRow row) =>
    '${scriptRowBlockName(slot)}.${row.fieldName}[${row.key}] "${row.rowName}"';

/// [script]'s structured form as a draft, with every row the archive did not itself bind bound to
/// the field the target carries at the row's own address, plus the rows it does not carry.
///
/// A row that already names a field ([BackupScriptValue.binding]) keeps that binding: the archive
/// stated the field, so there is nothing to hint at. Only a row written before the binding
/// existed needs to be located - and a row that cannot be is a missing field by name, never a
/// field invented for it (card t_537d3062, item 4).
({ScriptDraft draft, List<String> missing}) scriptArchiveDraft(
  BackupScript script,
  Map<String, ScriptFieldBinding> fields, {
  List<HexTruncation>? warnings,
}) {
  final draft = script.toDraft(warnings: warnings);
  final missing = <String>[];
  void bind(List<ScriptDraftValue> values, int field, String fieldName) {
    for (var i = 0; i < values.length; i++) {
      if (values[i].binding != null) continue;
      final row = (
        field: field,
        key: i,
        fieldName: fieldName,
        rowName: values[i].name,
      );
      final binding = scriptArchiveRowBinding(script.slot, row, fields);
      if (binding == null) {
        missing.add(scriptArchiveRowText(script.slot, row));
      } else {
        values[i].binding = binding;
      }
    }
  }

  bind(draft.inputs, scriptInputField, 'Input');
  bind(draft.outputs, scriptOutputField, 'Output');
  return (draft: draft, missing: missing);
}

/// The Register fields a text compile resolves a document's `@Block.Field` against, from the
/// TARGET device's own snapshot: its static and dynamic blocks with the `ValueInfo` each field
/// was read with.
///
/// Both written forms are keys - `@12.2` for a numeric reference and `Block.Field` (stored names,
/// folded) for a named one - so a document is compiled the same way whichever form it writes.
///
/// The map is the target's WALK and nothing else (card t_537d3062, item 1). A script declares no
/// fields of its own any more, so no entry is added here for one: a document names the fields it
/// uses and the compile resolves each against this map, refusing a field the target does not have.
///
/// [names] is the ARCHIVE device whose rows this restore is about to write, and it supplies the
/// names a dynamic block's `.DN_` file does not (yet): the register holds no dynamic name at all
/// (firmware card t_4d44fe39), so a device whose names live only in the file being written would
/// refuse `@Subscriptions.Field_0` on its own metadata. The archive's block and row names are
/// exactly what the restore writes into `.DN_`, so compiling against them is compiling against
/// the file this run is about to put there - never a name the app invented. A live name from a
/// matching `.DN_` still wins: the file on the device is the source the card names.
Map<String, ScriptFieldBinding> scriptFieldsForLive(
  LiveDevice device, {
  BackupDevice? names,
}) => scriptFieldsFromSites([
  for (final block in device.blocks)
    for (final entry in block.entries)
      (
        blockType: block.type,
        instance: block.instance,
        blockName: _archiveOrLiveBlockName(block, names),
        field: entry.field,
        key: entry.key,
        fieldName: _archiveOrLiveFieldName(block, entry, names),
        meta: entry.meta,
      ),
]);

/// The block name a compile resolves against: the device's own (its `.DN_` file) when it has one,
/// otherwise the archive's for the same type + instance.
String _archiveOrLiveBlockName(LiveBlock block, BackupDevice? names) {
  if (block.name.isNotEmpty) return block.name;
  if (names == null || !block.isDynamic) return block.name;
  for (final b in names.blocks) {
    if (b.typeIndex == block.type && b.instance == block.instance) {
      return b.name;
    }
  }
  return block.name;
}

/// The row name a compile resolves against: the device's own `.DN_` name for that (field, key)
/// when it has one, otherwise the archive's row at the same index.
///
/// Both strings pass [deviceRowName], because this is the COMPILE's name, not a label: a `.DN_`
/// row that states `Field 5`, or an archive entry carrying that label for a row its setup never
/// named, gives '' - so the row is addressable only by its number (`@Block.5`), which is the
/// owner's rule. A view that wants to print `Field 5` takes it from the walk
/// (`backup.dart` `visitedFieldLabel`), which never hands it to a compile.
String _archiveOrLiveFieldName(
  LiveBlock block,
  LiveEntry entry,
  BackupDevice? names,
) {
  final live = deviceRowName(entry.fieldName);
  if (live.isNotEmpty) return live;
  if (names == null || !block.isDynamic) return live;
  for (final b in names.blocks) {
    if (b.typeIndex != block.type || b.instance != block.instance) continue;
    for (final e in b.entries) {
      if (e.fieldIndex == entry.field && e.keyIndex == entry.key) {
        return deviceRowName(e.field);
      }
    }
  }
  return live;
}

/// The same map from a device WALK (`walkDeviceBlocks`), which is what a page has.
///
/// A script opened from its OWN RECORD carries text and no draft, so the editor has no
/// declarations to read bindings from: it resolves the document's links against the device's
/// metadata exactly as a restore does, through the one walk that decides which fields a device has
/// and how they are named.
Map<String, ScriptFieldBinding> scriptFieldsForWalk(DeviceWalk walk) =>
    scriptFieldsFromSites([
      for (final block in walk.blocks)
        for (final field in block.fields)
          (
            blockType: block.type,
            instance: block.instance,
            blockName: block.name,
            field: field.field,
            key: field.key,
            fieldName: field.fieldName,
            meta: field.meta,
          ),
    ]);

/// Compiles an ARCHIVED script: its text, through the app's one compile door
/// (`compileScriptDocument`), never the previous generation's encoder and never the image.
///
/// The input is the setup archive's own document ([BackupScript.text]), compiled with the target
/// device's field metadata ([scriptFieldsForLive]) and the Properties word the archive records.
/// The field map is the TARGET's own walk: the document names the fields it uses (`@Block.Field`,
/// `@Block.Field.Key`) and each one resolves there or is refused by name - there is no
/// `inputs`/`outputs` array and no site is synthesised (card t_537d3062, item 1).
///
/// An archive written before the text form is converted once from its structured form. Its rows
/// are HINTS: each locates the field the row was written to on the target ([scriptArchiveDraft]),
/// and a row the target has no field for is refused by [ScriptArchiveFaults.missingRow], naming
/// the block, the field, the key and the archive's own row name - never bound to a field that does
/// not exist (item 4). When the language cannot state that program the old structured form is
/// compiled exactly as it always was, so an old archive never becomes unreadable.
///
/// The result carries the image the restore writes and its report. A refusal is the DOCUMENT's own
/// named kind ([ScriptDocumentCompile.refusalText]) - a parse or check diagnostic, a layout fault,
/// a text whose sha256 does not match the archive's, or a program the language cannot state - so a
/// caller reports one kind and writes nothing.
ScriptDocumentCompile compileArchivedScript(
  BackupScript script, {
  Map<String, ScriptFieldBinding> fields = const {},
  List<HexTruncation>? warnings,
}) {
  final fault = script.textFaultText;
  if (fault != null) {
    return ScriptDocumentCompile(
      text: script.text ?? '',
      refusal: ScriptDocumentRefusal(
        name: ScriptArchiveFaults.textHash,
        line: 0,
        message: fault.substring(fault.indexOf(': ') + 2),
      ),
    );
  }
  if (script.text != null) {
    return compileArchivedDocument(
      script.text!,
      fields: fields,
      properties: script.propertiesWord,
    );
  }
  // The previous generation's structured form. Its rows are located on the target before anything
  // is compiled, so a row with no counterpart is reported as a missing field by name.
  final hints = scriptArchiveDraft(script, fields, warnings: warnings);
  final missing = hints.missing;
  if (missing.isNotEmpty) {
    return ScriptDocumentCompile(
      text: '',
      refusal: ScriptDocumentRefusal(
        name: ScriptArchiveFaults.missingRow,
        line: 0,
        message:
            'the archive declares ${missing.length} row(s) this target has no field for: '
            '${missing.join('; ')}. A script\'s inputs and outputs are links to fields that '
            'already exist (Script.md, "A script has no fields of its own"), so each row has to '
            'be re-homed to the register field it should read or write',
      ),
    );
  }
  final draft = hints.draft;
  final text = archivedDocumentText(draft);
  if (text != null) {
    return compileArchivedDocument(
      text,
      fields: fields,
      properties: script.propertiesWord,
    );
  }
  // The old structured form's own compile, for a program the language cannot state.
  try {
    final compiled = compileScript(
      draft,
      functions: scriptCompileFunctions(draft),
    );
    return ScriptDocumentCompile(text: '', compiled: compiled);
  } on ScriptCompileRefused catch (refusal) {
    return ScriptDocumentCompile(
      text: '',
      refusal: ScriptDocumentRefusal(
        name: refusal.fault.name,
        line: 0,
        // The old form's refusal text without its leading name: the kind is the refusal's own
        // `name`, and the item is what tells two refusals of one kind apart.
        message:
            '(${refusal.codeName}/${refusal.fault.refusalCode}) item ${refusal.item}: '
            '${refusal.problem}',
      ),
    );
  } on ScriptEmitRefused catch (refusal) {
    return ScriptDocumentCompile(
      text: '',
      refusal: ScriptDocumentRefusal(
        name: refusal.codeName,
        line: 0,
        message: '(${refusal.code}) with item ${refusal.item} - ${refusal.problem}',
      ),
    );
  }
}

/// The source [script] is kept as, once its body is on the device: the archive's own text when it
/// has one ([BackupScript.text]), otherwise the ONE conversion of its old structured form
/// ([archivedScriptText]) - the archive migration, applied to a restore.
///
/// Null when the archive states no document and the language cannot write one (a function table, a
/// `wait`, a raw call): the app's store keeps one shape, so such a script records no source and the
/// editor falls back to the read-only body view of its image.
///
/// [bodyHash] is taken from the bytes the storage write accepted, never recomputed from the text:
/// the hash has to describe the file the device now holds.
ScriptSourceRecord? archiveSourceRecord(
  BackupScript script, {
  required int bodyHash,
  List<HexTruncation>? warnings,
  String? text,
}) {
  if (script.text != null) {
    // The text that COMPILED, when the archive door had to re-spell an address the old form wrote
    // as a row's label (`compileArchivedDocument`): the record must open as the document whose
    // bytes the device holds, and the archive's own spelling no longer compiles.
    final document = text ?? script.text!;
    if (document != script.text) {
      return ScriptSourceRecord.fromText(
        document,
        bodyHash: bodyHash,
        slot: script.slot,
        functionName: script.functionName,
        properties: script.propertiesWord,
        links: script.links,
      );
    }
    return ScriptSourceRecord.fromArchive(script, bodyHash: bodyHash);
  }
  // The old structured form: its text is converted HERE (`archivedScriptText`), and that is also
  // where a hex value read short is counted, so the `text` override (which only ever carries a
  // re-spelled ARCHIVE TEXT) has no meaning on this path.
  final converted = archivedScriptText(script, warnings: warnings);
  if (converted == null) return null;
  return ScriptSourceRecord.fromText(
    converted,
    bodyHash: bodyHash,
    slot: script.slot,
    functionName: script.functionName,
    properties: script.propertiesWord,
    links: script.links,
  );
}

/// One script of an OPENED archive: the source record its text became for the target, or the
/// reason it did not become one. The [fileName] always names the script, so a refusal can be said
/// in words that identify it.
class ScriptSourceAdoption {
  const ScriptSourceAdoption({
    required this.deviceId,
    required this.serial,
    required this.fileName,
    this.record,
    this.refusal,
  });

  final int deviceId;
  final String? serial;
  final String fileName;

  /// The record the archive's text becomes, or null when it was refused.
  final ScriptSourceRecord? record;

  /// Why the text was not recorded, naming what stopped it - or null when it was.
  final String? refusal;

  bool get adopted => record != null;
}

/// The source records an opened archive can become for THIS install: one per script whose text
/// compiles to the body the target device holds.
///
/// The rule is the store's own - a record is used only while its body hash is the stored file's
/// hash (`Docs/Services/Script.md` "Description Block") - so adoption compares the archive's
/// compiled image with the bytes on the device by `scriptBodyHash`. A script whose body differs is
/// NOT recorded: the archive's text is not what produced that file, and keeping it would let the
/// editor save a different script over it. Every script that is not adopted appears with its own
/// [ScriptSourceAdoption.refusal], so opening an archive says which script it could not give a
/// source for, by name.
List<ScriptSourceAdoption> archiveSourceAdoptions(RestorePlan plan) {
  final out = <ScriptSourceAdoption>[];
  for (final item in plan.items) {
    if (item.kind != RestoreKind.script) continue;
    final script = item.script;
    if (script == null) continue;
    final target = item.targetDevice;
    if (target == null) continue; // no target on this rig: nothing to compare it against
    final slot = script.slot;
    if (slot < 0) continue; // a script with no file has no name to key a source by
    final name = scriptFileName(slot);
    ScriptSourceAdoption refuse(String reason) => ScriptSourceAdoption(
      deviceId: target.id,
      serial: target.serial,
      fileName: name,
      refusal: reason,
    );
    final compiled = item.compiledScript;
    if (compiled == null) {
      out.add(
        refuse(
          'the archive\'s text does not compile, so there is no body to compare it '
          'with',
        ),
      );
      continue;
    }
    final inventory = plan.inventories[target.id];
    if (inventory == null || inventory.fileNames == null) {
      out.add(refuse('the device did not return its file table'));
      continue;
    }
    if (!inventory.holds(name)) {
      out.add(refuse('the device holds no $name'));
      continue;
    }
    final held = inventory.bytesOf(name);
    if (held == null) {
      out.add(refuse('the bytes of $name could not be read back'));
      continue;
    }
    final int heldHash;
    final int archiveHash;
    try {
      heldHash = scriptBodyHash(held);
      archiveHash = scriptBodyHash(compiled.image);
    } on ScriptImageRefused {
      out.add(refuse('the device or the archive body is not a v3 image'));
      continue;
    }
    if (heldHash != archiveHash) {
      out.add(
        refuse(
          'the device holds a different body (its hash is 0x'
          '${heldHash.toRadixString(16).padLeft(8, '0')}, the archive\'s text compiles to '
          '0x${archiveHash.toRadixString(16).padLeft(8, '0')})',
        ),
      );
      continue;
    }
    final record = archiveSourceRecord(
      script,
      bodyHash: heldHash,
      text: item.compiledDocument?.text,
    );
    if (record == null) {
      out.add(
        refuse(
          'the archive carries no text form for it, so there is nothing to keep as a '
          'source',
        ),
      );
      continue;
    }
    out.add(
      ScriptSourceAdoption(
        deviceId: target.id,
        serial: target.serial,
        fileName: name,
        record: record,
      ),
    );
  }
  return out;
}

/// Adopts [archiveSourceAdoptions]' records into [store], and answers every row it looked at.
///
/// The device key is the target's serial once the live read carried one, otherwise its address -
/// the same key the editor looks a script up by. Every refusal is logged with its script's name,
/// so "the device holds a different SCR_001" is a line a reader can act on rather than a count.
Future<List<ScriptSourceAdoption>> adoptArchiveSources(
  RestorePlan plan, {
  required ScriptSourceStore store,
}) async {
  final adoptions = archiveSourceAdoptions(plan);
  for (final adoption in adoptions) {
    final record = adoption.record;
    if (record == null) {
      AppDiagnostics.log(
        'backup',
        'no source kept for ${adoption.fileName}: ${adoption.refusal}',
      );
      continue;
    }
    await store.put(
      scriptSourceDeviceKey(
        deviceId: adoption.deviceId,
        serial: adoption.serial,
      ),
      adoption.fileName,
      record,
    );
  }
  return adoptions;
}

/// Whether [held] already IS the body a restore writes for [script], byte for byte; null when the
/// archive's script cannot be compiled at all (the plan reports that as the row's own issue, so
/// there is nothing to classify).
///
/// The comparison is [what the restore writes][compileArchivedScript] - the compiled v3 image -
/// against the bytes the device holds, never the previous generation's encoder on either side. The
/// emitter is deterministic, so one document always compiles to one image: a device body equal to
/// it is a file the write would not change, and anything else (a previous-generation file, a body
/// with a different operand, a padded copy the write would shorten) is a difference this restore
/// leaves behind. A script that is written again is reloaded, so classifying it "the same" when the
/// write does change bytes would under-report a real disturbance.
bool? sameScript(
  BackupScript script,
  List<int> held, {
  ScriptCompiled? compiled,
  Map<String, ScriptFieldBinding> fields = const {},
}) {
  final List<int> archive;
  if (compiled != null) {
    archive = compiled.image;
  } else {
    final compile = compileArchivedScript(script, fields: fields);
    final image = compile.image;
    if (image == null) return null;
    archive = image;
  }
  return sameBytes(held, archive);
}

/// Whether a live requester entry carries the trigger and timing the archive names.
///
/// The identity (provider node, source register, target register) is what makes it the SAME
/// subscription - [requesterKey] - and these are the values that make it a different one.
bool sameSubscription(
  BackupRequesterSubscription archived,
  RequesterSubscription live,
) {
  final trigger = TriggerType.fromWord(archived.trigger);
  return live.trigger == trigger &&
      live.periodMs == archived.periodMs &&
      live.minTimeMs == archived.minTimeMs &&
      (live.deadzone - archived.deadzone).abs() < 1e-6;
}

/// One script the bring-up phase settled in a loaded slot: which script, where, and what the
/// device said its slot is doing.
///
/// The line is the record the upload prints so a slot parked on its input reads as `Waiting`
/// instead of disappearing behind a count (card t_e48f60d7). [state] is null when the device acked
/// the load (nothing needed reading back) or would not answer its report record; [verified] says a
/// read-back - not the command's reply - is what proved the slot holds the script.
class ScriptBringUpReport {
  final int deviceId;
  final String deviceName;
  final int slot;
  final String scriptName;
  final int? state;
  final bool verified;

  const ScriptBringUpReport({
    required this.deviceId,
    required this.deviceName,
    required this.slot,
    required this.scriptName,
    this.state,
    this.verified = false,
  });

  /// `slot 0 (SCR_000 "Darkness switch"): loaded, state=3 Waiting (read back: the load's reply was
  /// not an ack)` - loaded first, so a waiting slot never reads as a failure.
  String get line {
    final where = 'slot $slot (${scriptFileName(slot)} "$scriptName")';
    final what = state == null
        ? 'loaded'
        : 'loaded, state=$state ${ScriptState.label(state!)}';
    return verified ? '$where: $what (read back: the load\'s reply was not an ack)' : '$where: $what';
  }
}

/// One target's loaded script slots as a restore leaves them, when the question is not "which
/// slots are stale" (that is [ScriptSlotPrune]) but "what does the device RUN now".
///
/// [reloaded] carries the slots this run unloaded and loaded again, each with the measured fact
/// that made it necessary; [leftAlone] carries the loaded slots whose script the archive carries
/// and this run did not change, so the report says out loud that a running script was not
/// disturbed. A reload the device refuses is in [refused] and in the run's failures - a reload
/// that did not happen is not a success.
class ScriptReloadReport {
  /// The live node id of the target.
  final int deviceId;

  /// The target's name, for a report a person reads.
  final String deviceName;

  /// The script file ids whose image this run changed on the target, as file id -> why.
  final Map<int, String> changed;

  /// The slots unloaded and loaded again, in the order it happened, with the file each holds and
  /// what forced the reload.
  final Map<int, ({int fileId, String why})> reloaded;

  /// The loaded slots left untouched, with the file each holds: the archive carries that script in
  /// that slot, this run did not change it, so the device keeps the state it is in - running,
  /// paused or stopped, exactly as the user left it, which is the point of not disturbing it.
  final Map<int, int> leftAlone;

  /// The slots the device would not unload or would not load again, with the file each held.
  final Map<int, int> refused;

  /// True when no reload phase ran; [reason] says why.
  final bool skipped;
  final String? reason;

  const ScriptReloadReport({
    required this.deviceId,
    required this.deviceName,
    this.changed = const {},
    this.reloaded = const {},
    this.leftAlone = const {},
    this.refused = const {},
    this.skipped = false,
    this.reason,
  });

  String get changedText => changed.isEmpty
      ? '-'
      : changed.entries
            .map((e) => '${scriptFileName(e.key)} (${e.value})')
            .join(', ');

  String get reloadedText => reloaded.isEmpty
      ? '-'
      : reloaded.entries
            .map(
              (e) =>
                  'slot ${e.key} (${scriptFileName(e.value.fileId)}): ${e.value.why}',
            )
            .join(', ');

  String get leftAloneText => ScriptSlotPrune.slotText(leftAlone);

  String get refusedText => ScriptSlotPrune.slotText(refused);
}

/// The live targets a restore's script phases work on, grouped per target node.
///
/// A slot and a file belong to the NODE, so two archive devices remapped onto one target share
/// one slot table and one file table, and a phase that walks sources has to union their needs
/// against that target. A source with no target is not swept at all (the plan already reported
/// its items as unplaceable), and a target without the script role has no slots or files to
/// sweep. [reloadChangedScripts], [pruneScriptSlots] and [pruneScriptFiles] all start from this
/// map, so the grouping (and what it leaves out) is decided in one place.
({Map<int, List<BackupDevice>> sourcesByTarget, Map<int, LiveDevice> targets})
scriptTargets(RestorePlan plan) {
  final sourcesByTarget = <int, List<BackupDevice>>{};
  final targets = <int, LiveDevice>{};
  for (final source in plan.devices) {
    final target = plan.deviceTargets[source.id];
    if (target == null) continue;
    if (target.capabilities & Capability.scripts == 0) continue;
    targets[target.id] = target;
    sourcesByTarget.putIfAbsent(target.id, () => []).add(source);
  }
  return (sourcesByTarget: sourcesByTarget, targets: targets);
}

/// The failure a phase reports when the read its decision rests on did not answer.
///
/// Every sweep and reload phase below declines on a table or a slot map it could not read -
/// "could not look" is not "holds nothing" - and the row it declines with has the same shape:
/// the node, the read as its subject, and no code from the device. [kindWord] names what was
/// being read and [meaning] says what the caller could not decide without it.
RestoreFailure _failedRead(
  LiveDevice target,
  String kindWord,
  RequestTrace trace,
  String meaning,
) => RestoreFailure.device(
  target,
  kindWord: kindWord,
  subject: 'read',
  fault: trace.fault,
  meaning: meaning,
);

/// Reloads every loaded script slot whose backing script this restore changed, and reports what it
/// did with every loaded slot - reloaded, refused, or deliberately left alone.
///
/// A loaded script is a RUNNING script: the device executes the image it loaded, not the file on
/// flash. So a restore that rewrites `SCR_XXX` while a slot holds the old image leaves the rig
/// running stale code - the file is right, the behaviour is not - which is why a changed script has
/// to be unloaded and loaded again. A raw `SCR_XXX` file write is no exception: a script whose
/// image did not parse travels as bytes, and the slot that holds it runs the old bytes just the
/// same.
///
/// The rule this phase acts on, stated once: it reloads a loaded slot only when the script that
/// slot holds CHANGED in this restore ([ScriptChanges], measured before the write), or - the same
/// fact one step removed - when the script's own file carries a function-reservation record naming
/// a function library that changed, because a global call is resolved by reading the library FILE
/// when the using script loads, so an untouched script still holds calls into the old library.
/// That link is MEASURED, not assumed: [linkedLibraries] parses the image this run wrote, and one
/// reservation record per global call names the library's file id, so a script that references
/// nothing (or a library that did not change) is not disturbed by another script's library
/// changing. When the image cannot be read as a script file at all, the report says the link could
/// not be determined instead of claiming one. Anything else is left running, and reported as left
/// alone rather than silently skipped: stopping an animation nothing changed would be a
/// disturbance of its own.
///
/// A loaded slot in Error is reloaded too, with that as the reason: a faulted script stays in
/// Error until it is explicitly started, and a restore does not reboot, so leaving it would report
/// success over automation that is dead (the case [_bringUpScripts] exists for).
///
/// A reload takes the script back to its first instruction, so what was running has to be started
/// again or the rig sits idle. What it was doing is read from the device's report record before
/// the unload - `Running` and `Waiting` are started again, a paused/stopped/finished one is not
/// disturbed further - and a script the archive marks `Run on load` is started regardless, which is
/// the rule [_bringUpScripts] already applies to every script it loads. A library is never loaded
/// (see [_isFunctionLibrary]), so a slot holding one is left to the bring-up, which releases it.
///
/// A slot that holds its script in a slot the archive does not name for it is left to the other two
/// phases as well: the bring-up loads the archive's own slot and [pruneScriptSlots] releases the
/// extra copy, so reloading it here would restart a script that is about to go - or leave the same
/// script running twice.
///
/// Runs BEFORE [_bringUpScripts] on purpose: that phase loads the scripts a target does not hold,
/// so a slot it is about to load is not in the loaded map here and cannot be loaded twice. A target
/// whose slot map cannot be read is reported as a skipped phase and a failure, never as "nothing
/// changed".
Future<({List<ScriptReloadReport> reports, List<RestoreFailure> failures})>
reloadChangedScripts(RestorePlan plan, ScriptChanges changes) async {
  final reports = <ScriptReloadReport>[];
  final failures = <RestoreFailure>[];

  final (:sourcesByTarget, :targets) = scriptTargets(plan);

  for (final group in sourcesByTarget.entries) {
    final target = targets[group.key]!;
    // The script file ids this run restores on the target ([restoring]), the ones the archive
    // marks as a function library (never loaded, so never reloaded here) and the ones marked to
    // run on load (what a reload starts when the device will not say what the slot was doing).
    final restoring = <int>{};
    final libraries = <int>{};
    final runOnLoad = <int>{};
    for (final source in group.value) {
      for (final item in plan.items) {
        if (item.device.id != source.id) continue;
        if (!item.selected || !item.ready) continue;
        if (item.kind == RestoreKind.script) {
          final slot = item.script!.slot;
          if (slot < 0) continue;
          if (_isFunctionLibrary(item)) {
            libraries.add(slot);
            continue;
          }
          restoring.add(slot);
          if (item.script!.properties.contains('Run on load')) {
            runOnLoad.add(slot);
          }
        } else if (item.kind == RestoreKind.file) {
          // A script whose image did not parse is written back as bytes; its file id is the slot
          // its name names, so it is part of the archive's script set like any other.
          final fileId = scriptFileId(item.file!.name);
          if (fileId != null) restoring.add(fileId);
        }
      }
    }
    // No script of this target is part of the run, so there is nothing to compare or report.
    if (restoring.isEmpty) continue;

    final changed = changes.forTarget(target.id);
    final client = ScriptClient(deviceId: target.id);
    final loaded = await client.readLoadedSlotMap();
    if (loaded == null) {
      reports.add(
        ScriptReloadReport(
          deviceId: target.id,
          deviceName: target.name,
          skipped: true,
          reason: 'the target did not return its slot map',
        ),
      );
      failures.add(
        _failedRead(
          target,
          'script slots',
          client.trace,
          'the target did not return its slot map, so a script this run '
              'changed may still run its old image',
        ),
      );
      continue;
    }

    // A changed library invalidates every link into it (see above), so its file ids are quoted in
    // the reason the other slots were reloaded. Which scripts actually hold such a link is not
    // assumed from "this is one of the archive's scripts" - it is read out of the image this run
    // wrote ([linkedLibraries], recorded in [changes]): the v3 library table, or a
    // previous-generation reservation record per global call.
    final librariesChanged = [
      for (final id in changed.keys)
        if (libraries.contains(id)) id,
    ]..sort();
    final links = changes.linksForTarget(target.id);

    final reloaded = <int, ({int fileId, String why})>{};
    final leftAlone = <int, int>{};
    final refused = <int, int>{};

    for (final entry in loaded.entries) {
      final slot = entry.key;
      final fileId = entry.value;
      // A library's slot is the bring-up's to release, never this phase's to load.
      if (libraries.contains(fileId)) continue;
      final why = changed[fileId];
      // A slot that is not the one the archive names for the file it holds is somebody else's to
      // settle: the bring-up loads the archive's slot, and the sweep releases the extra copy. A
      // reload here would either duplicate the script or restart one that is about to go.
      if (slot != fileId) continue;
      // Not one of the archive's scripts and not changed: a leftover, and the sweep owns it.
      if (why == null && !restoring.contains(fileId)) continue;
      // What the slot was doing, read before the reload; null when the device will not say.
      final state = (await client.readState(slot))?.state;
      final faulted =
          state == ScriptState.error || state == ScriptState.loadFailed;
      // The links THIS image carries into a library that changed - measured from the file's
      // function-reservation records, not inferred from the script being part of the run. A script
      // with no such record links nothing, so no library change can invalidate it.
      final measured = links[fileId];
      final staleLinks = measured == null
          ? const <ScriptLibraryLink>[]
          : [
              for (final link in measured)
                if (librariesChanged.contains(link.library)) link,
            ];
      String? reason;
      if (why != null) {
        reason = 'its image changed ($why)';
      } else if (staleLinks.isNotEmpty) {
        reason =
            'its file links ${staleLinks.map(_linkText).join(', ')}, whose '
            'image changed';
      } else if (measured == null && librariesChanged.isNotEmpty) {
        // The image cannot be read as a script file, so its reservations cannot be inspected. Run
        // nothing stale rather than claim a link that was never seen - and say why.
        reason =
            'its file cannot be read as a script file, so whether it references '
            '${librariesChanged.map(scriptFileName).join(', ')}, whose image '
            'changed, cannot be determined; reloaded rather than risk a stale link';
      } else if (faulted) {
        reason =
            'it is in ${ScriptState.label(state!)}, and a faulted script '
            'stays there until it is started';
      }
      if (reason == null) {
        // Nothing about this slot changed, so it keeps running: this is the "do not disturb a
        // running animation for no reason" half of the rule, and it is reported, not silent.
        leftAlone[slot] = fileId;
        continue;
      }

      // The state read above goes through this same client, so a read that failed would otherwise
      // be reported as the code for the unload - the reader would chase the wrong cause. Clear
      // here, immediately before the operation whose failure is reported.
      client.trace.clear();
      if (!await client.unload(slot)) {
        // A reply that is not an ack does not prove the unload did not land: a forwarded reply can
        // arrive without its flags while the device acted on the command. The slot map decides -
        // an empty slot HAS been unloaded - so read it before calling this a refusal.
        final after = await client.readLoadedSlotMap();
        if (after == null || after.containsKey(slot)) {
          refused[slot] = fileId;
          failures.add(
            RestoreFailure.device(
              target,
              kindWord: 'script slot',
              subject: '$slot (${scriptFileName(fileId)})',
              fault: client.trace.fault,
              meaning: after == null
                  ? 'reloading failed: the device refused the unload, and then did '
                        'not answer its slot map, so whether the old image still '
                        'runs cannot be told ($reason)'
                  : state == ScriptState.loadFailed
                  ? 'reloading failed: the device kept the slot\'s load-failed '
                        'reservation (${ScriptState.label(state!)} ($state)), and a '
                        'load into an occupied slot is refused, so the slot was '
                        'not reloaded ($reason)'
                  : 'reloading failed: the device refused the unload, so it still '
                        'runs the image it held ($reason)',
            ),
          );
          continue;
        }
      }
      client.trace.clear();
      var startedByTheLoad = false;
      if (!await client.load(fileId, slot)) {
        // The same rule for the load: the slot record is the evidence, not the missing ack.
        final now = await _observeSlot(client, slot);
        if (!now.answered || now.holds != fileId || now.faulted) {
          refused[slot] = fileId;
          final reported = _slotStateText(now.state);
          failures.add(
            RestoreFailure.device(
              target,
              kindWord: 'script slot',
              subject: '$slot (${scriptFileName(fileId)})',
              fault: client.trace.fault,
              meaning: !now.answered
                  ? 'reloading failed: the file would not load again, and the '
                        'device did not answer its slot map to say what the slot '
                        'holds ($reason)'
                  : now.holds == fileId
                  ? 'reloading failed: the file would not load again - the slot '
                        'holds ${scriptFileName(fileId)} and reports '
                        '${reported ?? 'a record that could not be read'} ($reason)'
                  : 'reloading failed: the file would not load again, and the slot '
                        'holds ${now.holds == null ? 'nothing' : scriptFileName(now.holds!)} '
                        '($reason)',
            ),
          );
          continue;
        }
        startedByTheLoad = _scriptStateIsLive(now.state);
      }
      // A fresh load starts at the first instruction, so a script that was running has to be
      // started again, and a faulted one is started to clear the error - that is what reloading it
      // is FOR. The archive's `Run on load` is the bring-up's own rule and is honoured either way.
      // Anything else (paused, stopped, finished) is not disturbed further. A load the device
      // already took to Running/Waiting (read back above) needs no start of its own.
      final wasActive =
          state == ScriptState.running || state == ScriptState.waiting;
      final start =
          (wasActive || faulted || runOnLoad.contains(fileId)) && !startedByTheLoad;
      var outcome = start ? 'started again' : 'left stopped';
      if (startedByTheLoad) outcome = 'the load itself put it back to work';
      if (start) {
        client.trace.clear();
      }
      if (start && !await client.setAction(slot, ScriptAction.start)) {
        final now = await _observeSlot(client, slot);
        final running = now.answered && now.holds == fileId &&
            _scriptStateIsLive(now.state);
        if (!running) {
          outcome = 'reloaded, but the device refused to start it';
          final reported = _slotStateText(now.state);
          failures.add(
            RestoreFailure.device(
              target,
              kindWord: 'script slot',
              subject: '$slot (${scriptFileName(fileId)})',
              fault: client.trace.fault,
              meaning:
                  'the slot was reloaded but would not start, so the script is '
                  'not running${reported == null ? '' : ' (the slot reports $reported)'}',
            ),
          );
        } else {
          outcome = 'the start was not acknowledged, and the slot reports '
              '${ScriptState.label(now.state!)}';
        }
      }
      reloaded[slot] = (fileId: fileId, why: '$reason; $outcome');
    }

    reports.add(
      ScriptReloadReport(
        deviceId: target.id,
        deviceName: target.name,
        changed: changed,
        reloaded: reloaded,
        leftAlone: leftAlone,
        refused: refused,
      ),
    );
  }
  return (reports: reports, failures: failures);
}

/// One target's script slots as a restore leaves them: the slots it unloaded because the archive
/// does not name their script, the ones the target would not unload, and the ones it left because
/// this run was not asked to restore them.
///
/// An unload is a DELETION - the device stops running that script - so it is reported with the
/// slot and the file id it held rather than applied silently, exactly as [RequesterPrune] reports
/// the TRIDs it cancels: `before` / `unloaded` / `remaining`, read from the device and not assumed.
class ScriptSlotPrune {
  /// The live node id of the target that was swept.
  final int deviceId;

  /// The target's name, for a report a person reads.
  final String deviceName;

  /// The slots the target held loaded when the sweep read it - after the archive's scripts were
  /// written and loaded - as slot -> `SCR_XXX` file id.
  final Map<int, int> before;

  /// The slots unloaded, in the order they were unloaded, with the file id each held.
  final Map<int, int> unloaded;

  /// The slots unloaded because they held a SECOND copy of one of the archive's scripts, in a slot
  /// the archive does not name for that script, while the archive's own slot held it too: slot ->
  /// the file, and the slot the archive actually names for it (`slot 0 -> SCR_004 at slot 4`).
  ///
  /// The same script loaded twice runs twice - an animation loop or a fan curve twice over - so a
  /// duplicate is a deletion too, and is named here instead of hiding inside [unloaded].
  final Map<int, ({int fileId, int canonical})> duplicates;

  /// The loaded slots that hold an archive script in a slot the archive does not name for it, kept
  /// because the archive's own slot does NOT hold that script (this run's load of it failed).
  /// Deleting the sole surviving copy would delete the script, so it is reported and kept - never
  /// passed off as a clean device, and never unloaded on a guess.
  final Map<int, int> offSlot;

  /// The slots the target would not unload: the command answered FAIL or nothing, so that script
  /// is STILL loaded. Reported as a failure rather than counted as done.
  final Map<int, int> refused;

  /// The slots left loaded because this run was not asked to restore their script (its item is
  /// unticked in the plan, or could not be placed), or because the plan's DELETE row for the slot
  /// was unticked. Those slots are "not selected", NOT "not in the archive", so the sweep names
  /// them instead of unloading them.
  final Map<int, int> keptBySelection;

  /// The slots the target still held loaded after the unloads - read back from the device, not
  /// assumed. Empty when [confirmed] is false, which means the slots could not be read back at
  /// all.
  final Map<int, int> remaining;

  /// True when [remaining] is a real read of the target. False means what the target now runs is
  /// unknown, which is reported rather than passed off as a clean sweep.
  final bool confirmed;

  /// True when no sweep ran; [reason] says why.
  final bool skipped;
  final String? reason;

  const ScriptSlotPrune({
    required this.deviceId,
    required this.deviceName,
    this.before = const {},
    this.unloaded = const {},
    this.duplicates = const {},
    this.offSlot = const {},
    this.refused = const {},
    this.keptBySelection = const {},
    this.remaining = const {},
    this.confirmed = true,
    this.skipped = false,
    this.reason,
  });

  /// A set of slots as a report reads it (`slot 0 (SCR_000), slot 5 (SCR_005)`), or `-` for none.
  static String slotText(Map<int, int> slots) => slots.isEmpty
      ? '-'
      : [
          for (final e in slots.entries)
            'slot ${e.key} (${scriptFileName(e.value)})',
        ].join(', ');

  String get beforeText => slotText(before);
  String get unloadedText => slotText(unloaded);
  String get refusedText => slotText(refused);
  String get keptText => slotText(keptBySelection);

  /// The duplicates as a report reads them, naming the slot the archive actually names for the
  /// script as well as the copy that went: `slot 0 (SCR_004, also loaded at slot 4)`.
  String get duplicatesText => duplicates.isEmpty
      ? '-'
      : [
          for (final e in duplicates.entries)
            'slot ${e.key} (${scriptFileName(e.value.fileId)}, also loaded at '
                'slot ${e.value.canonical})',
        ].join(', ');

  /// The kept off-slot copies, with the slot the archive names for each: they are still loaded and
  /// the device is not in the archive's shape, so the report says so rather than looking clean.
  String get offSlotText => offSlot.isEmpty
      ? '-'
      : [
          for (final e in offSlot.entries)
            'slot ${e.key} (${scriptFileName(e.value)}, the archive names slot '
                '${e.value})',
        ].join(', ');

  /// The still-loaded slots as a report reads them, or `unconfirmed` when the device could not be
  /// read back - never an empty map standing in for "I could not look".
  String get remainingText => confirmed ? slotText(remaining) : 'unconfirmed';
}

/// Unloads every loaded script slot the archive for that target does not name, then reports each
/// one, so the device runs the archive's scripts and nothing else.
///
/// [_bringUpScripts] walks the ARCHIVE's scripts only: it unloads and reloads each of those slots
/// and releases a slot a function library occupies. A slot holding a script the archive does not
/// carry is therefore never even looked at, and a loaded script is a RUNNING script - which is how
/// the rig kept running an akyirr-era `Temperature regulation` after bambi's archive (slots 1, 2,
/// 3, 4 and 10, no such script) was restored over it. The archive was right; the restore was
/// additive. This is the mirror rule [pruneRequesterTable] applies to the requester table.
///
/// What the archive NAMES is a slot: a stored script's identity on the device is its `SCR_XXX`
/// file id and the restore loads file N into slot N, so the archive names a slot for every script
/// it carries - as a semantic script, and as a raw `SCR_XXX` file whose image did not parse and is
/// written back as bytes. A loaded copy of an archive script in some OTHER slot is therefore not
/// the archive's shape either: it is a duplicate of the copy this run just loaded, and the sweep
/// settles it (see the predicate below) rather than leave one script running from two slots.
///
/// The predicate this phase acts on, stated once: it unloads a loaded slot unless that slot holds
/// the archive's script IN THE SLOT THE ARCHIVE NAMES FOR IT - i.e. the slot number equals the
/// `SCR_XXX` file id sitting in it, and that file id is one this run restores. Everything else the
/// target holds is either
///
/// * a leftover from an earlier setup (neither the slot nor the file is in the archive's set), or
/// * a SECOND copy of one of the archive's scripts, in a slot the archive does not name for it
///   (`scripts_page.dart` loads into the lowest FREE slot, so SCR_004 can sit in slot 0), which
///   the archive's own slot may also hold - and two slots running one script run it twice, so the
///   extra copy goes and is named in [ScriptSlotPrune.duplicates].
///
/// Two loaded states are kept instead, and each is named in the report:
///
/// * a slot behind an unticked checkbox - "not selected", not "not in the archive"
///   ([ScriptSlotPrune.keptBySelection]) - otherwise unticking one script box would unload the
///   very script the user meant to keep, which is precisely the kind of silent deletion this
///   reporting exists to rule out;
/// * the only loaded copy of an archive script in a slot the archive does not name for it, when
///   the archive's own slot does not hold it either (this run's load failed): deleting the
///   surviving copy would delete the script, so it is reported
///   ([ScriptSlotPrune.offSlot]) rather than unloaded on a guess.
///
/// The phase also declines outright, with a reason, on a target whose plan carries no item for an
/// archive script: then this run is not the whole of that device's scripts and there is nothing to
/// compare against.
///
/// The sweep is per TARGET NODE, not per archive device: slots belong to the node, so two archive
/// devices remapped onto one target share one slot table and their sets are unioned - sweeping per
/// source device would let the first pass unload a slot the second one's archive names. Nothing
/// here touches another target's slots, and a function library is untouched too: it is named by
/// the archive, so it is one of the slots this run restores, and [_bringUpScripts] already
/// released the slot it had wrongly occupied.
///
/// A target whose slot map cannot be read is reported as a skipped sweep, not as a clean device:
/// "could not look" is not "holds nothing", and that is the read this whole phase rests on.
Future<({List<ScriptSlotPrune> prunes, List<RestoreFailure> failures})>
pruneScriptSlots(RestorePlan plan) async {
  final prunes = <ScriptSlotPrune>[];
  final failures = <RestoreFailure>[];

  // The archive's script slots per device, split three ways: the ones the plan carries an item for
  // at all ([covered]), the ones this run restores ([restored]) and the ones it was told to leave
  // out - an unticked, or unplaceable, item ([leftOut]). The split IS the predicate: "restored"
  // is the set a loaded slot has to be outside of to be a leftover, and "leftOut" is what stops an
  // unticked script from reading as one.
  final covered = <int, Set<int>>{};
  final restored = <int, Set<int>>{};
  final leftOut = <int, Set<int>>{};
  void note(int deviceId, int slot, {required bool restoring}) {
    covered.putIfAbsent(deviceId, () => <int>{}).add(slot);
    final into = restoring ? restored : leftOut;
    into.putIfAbsent(deviceId, () => <int>{}).add(slot);
  }

  for (final item in plan.items) {
    final restoring = item.selected && item.ready;
    if (item.kind == RestoreKind.script) {
      note(item.device.id, item.script!.slot, restoring: restoring);
    } else if (item.kind == RestoreKind.file && item.file!.kind == 'Script') {
      // A script whose image did not parse travels as a raw file and is written back as bytes; it
      // still sits at the slot its name names, so it counts as one of the archive's scripts.
      final slot = scriptFileId(item.file!.name);
      if (slot != null) note(item.device.id, slot, restoring: restoring);
    }
  }

  final (:sourcesByTarget, :targets) = scriptTargets(plan);

  for (final group in sourcesByTarget.entries) {
    final target = targets[group.key]!;
    // The archive's script slots for this target, the ones this run restores and the ones it was
    // told to leave out - unioned over every source device restored onto this node.
    final restoring = <int>{};
    final leavingOut = <int>{};
    final uncovered = <int>{};
    for (final source in group.value) {
      final slots = <int>{for (final script in source.scripts) script.slot};
      for (final file in source.files) {
        if (file.kind != 'Script') continue;
        final slot = scriptFileId(file.name);
        if (slot != null) slots.add(slot);
      }
      for (final slot in slots) {
        // Every archive script must be accounted for by an item. One that is not means this run
        // is not the whole of that device's scripts, and sweeping would be a guess about slots
        // nothing in this run decided.
        if (!(covered[source.id] ?? const <int>{}).contains(slot)) {
          uncovered.add(slot);
        }
      }
      restoring.addAll(restored[source.id] ?? const <int>{});
      leavingOut.addAll(leftOut[source.id] ?? const <int>{});
    }
    if (uncovered.isNotEmpty) {
      final missing = uncovered.toList()..sort();
      prunes.add(
        ScriptSlotPrune(
          deviceId: target.id,
          deviceName: target.name,
          skipped: true,
          reason:
              'the plan carries no item for script slot(s) '
              '${missing.join(', ')} the archive holds, so this run is not the '
              "whole of the target's scripts",
        ),
      );
      continue;
    }

    final client = ScriptClient(deviceId: target.id);
    final before = await client.readLoadedSlotMap();
    if (before == null) {
      prunes.add(
        ScriptSlotPrune(
          deviceId: target.id,
          deviceName: target.name,
          confirmed: false,
          skipped: true,
          reason: 'the target did not return its slot map',
        ),
      );
      failures.add(
        _failedRead(
          target,
          'script slots',
          client.trace,
          'the target did not return its slot map (no reply or FAIL), so a '
              'script the archive does not carry may still be loaded and running',
        ),
      );
      continue;
    }

    // What each loaded entry is, by the predicate above: the archive's script in the archive's slot
    // (nothing to do), a copy in the wrong slot, an unticked script the user kept, a slot whose
    // DELETE row the user unticked, or a leftover.
    final unticked = plan.untickedScriptSlots(target.id);
    final kept = <int, int>{};
    final doomed = <int, int>{};
    final duplicates = <int, ({int fileId, int canonical})>{};
    final offSlot = <int, int>{};
    for (final e in before.entries) {
      final slot = e.key;
      final fileId = e.value;
      // The slot the archive names for this file, or null when the archive does not carry it.
      final namedSlot = restoring.contains(fileId) ? fileId : null;
      // The archive's script, in the slot the archive names for it: that is the shape this run is
      // after, so there is nothing to settle.
      if (namedSlot == slot) continue;
      // A slot the user left out (or one holding a file they left out) is "not selected", not
      // "not in the archive": naming it is all this phase may do.
      if (leavingOut.contains(slot) || leavingOut.contains(fileId)) {
        kept[slot] = fileId;
        continue;
      }
      // The plan showed this slot as a DELETE and the user turned it off, so it is kept and
      // named - the same rule as an unticked item, one step further out.
      if (unticked.contains(slot)) {
        kept[slot] = fileId;
        continue;
      }
      if (namedSlot != null) {
        if (before[namedSlot] == namedSlot) {
          // The archive's own slot holds this script too: this one is a duplicate, and two slots
          // running one script run it twice.
          duplicates[slot] = (fileId: fileId, canonical: namedSlot);
          doomed[slot] = fileId;
        } else {
          // The archive's slot does NOT hold it (this run's load of that slot failed), so this is
          // the only copy running: keep it and say so, never delete the script on a guess.
          offSlot[slot] = fileId;
        }
        continue;
      }
      // Neither the slot nor the file is one this run restores: an earlier setup's leftover.
      doomed[slot] = fileId;
    }
    if (doomed.isEmpty) {
      // Nothing to unload, so nothing to read back: a second restore of the same archive is a
      // no-op, and one that unticks a script issues no unload for it either.
      prunes.add(
        ScriptSlotPrune(
          deviceId: target.id,
          deviceName: target.name,
          before: before,
          keptBySelection: kept,
          offSlot: offSlot,
          remaining: before,
        ),
      );
      continue;
    }

    final unloaded = <int, int>{};
    final refused = <int, int>{};
    for (final e in doomed.entries) {
      client.trace.clear();
      if (await client.unload(e.key)) {
        unloaded[e.key] = e.value;
      } else {
        refused[e.key] = e.value;
        failures.add(
          RestoreFailure.device(
            target,
            kindWord: 'script slot',
            subject: '${e.key} (${scriptFileName(e.value)})',
            fault: client.trace.fault,
            meaning:
                'unloading failed (the device refused it or did not answer), so '
                'that script is still loaded and running',
          ),
        );
      }
    }

    // Read back rather than assume: the point of reporting is to catch an unload the device did
    // not actually apply. A read-back that does not answer is a failure too - what the target now
    // runs would otherwise be reported as known when nobody managed to look.
    client.trace.clear();
    final after = await client.readLoadedSlotMap();
    if (after == null) {
      failures.add(
        RestoreFailure.device(
          target,
          kindWord: 'script slots',
          subject: 'read-back',
          fault: client.trace.fault,
          meaning:
              'the slot map could not be read back after ${unloaded.length} '
              'unload(s), so what the target now runs is unknown',
        ),
      );
    } else {
      for (final e in unloaded.entries) {
        if (after.containsKey(e.key)) {
          failures.add(
            RestoreFailure.device(
              target,
              kindWord: 'script slot',
              subject: '${e.key} (${scriptFileName(e.value)})',
              clientReason: 'the slot map still names it after the unload',
              meaning:
                  'the slot is still loaded after the unload, so the device did '
                  'not apply it',
            ),
          );
        }
      }
    }
    prunes.add(
      ScriptSlotPrune(
        deviceId: target.id,
        deviceName: target.name,
        before: before,
        unloaded: unloaded,
        duplicates: duplicates,
        offSlot: offSlot,
        refused: refused,
        keptBySelection: kept,
        remaining: after ?? const {},
        confirmed: after != null,
      ),
    );
  }
  return (prunes: prunes, failures: failures);
}

/// One target's script FILES as a restore leaves them: the stored `SCR_XXX` files it deleted,
/// what it kept, and why.
///
/// [pruneScriptSlots] settles the SLOTS a target runs; this is the file table behind them. A
/// stale script is not gone until its FILE is gone: `SCR_000` stayed stored after bambi's restore
/// (Akyirr, 2026-10-23), so the slot was unloaded, the file stayed loadable, and any later "load
/// all" brought the script back. A deletion is reported with the file name, its size and the slot
/// it backed (`SCR_000 (4 B, slot 0)`), the way the slot sweep reports slots.
class ScriptFilePrune {
  /// The live node id of the target that was swept.
  final int deviceId;

  /// The target's name, for a report a person reads.
  final String deviceName;

  /// The `SCR_XXX` files the target held when the sweep read it, as upper-case name -> size.
  final Map<String, int> before;

  /// The files deleted, in the order they went, as name -> size.
  final Map<String, int> deleted;

  /// The files left because an item of the archive for them is unticked or unplaceable: "not
  /// selected", not "not in the archive", so they are named rather than deleted.
  final Map<String, int> keptBySelection;

  /// The files left because the DELETE row for them was unticked on the plan page.
  final Map<String, int> keptByRow;

  /// The files left because a slot still holds them (the slot sweep could not unload it, or it
  /// was kept by selection): deleting the file behind a running script would break the script.
  final Map<String, int> keptLoaded;

  /// The files the target would not delete: the command answered FAIL or nothing, so the file is
  /// STILL stored. Reported as a failure rather than counted as done.
  final Map<String, int> refused;

  /// The `SCR_XXX` files the target still holds after the deletes - read back from the device,
  /// not assumed. Empty when [confirmed] is false, which means the table could not be read back.
  final Set<String> remaining;

  /// True when [remaining] is a real read of the target. False means what the target now stores
  /// is unknown, which is reported rather than passed off as a clean table.
  final bool confirmed;

  /// True when no file sweep ran; [reason] says why.
  final bool skipped;
  final String? reason;

  const ScriptFilePrune({
    required this.deviceId,
    required this.deviceName,
    this.before = const {},
    this.deleted = const {},
    this.keptBySelection = const {},
    this.keptByRow = const {},
    this.keptLoaded = const {},
    this.refused = const {},
    this.remaining = const {},
    this.confirmed = true,
    this.skipped = false,
    this.reason,
  });

  /// The files as a report reads them: `SCR_000 (4 B, slot 0), SCR_007 (96 B, slot 7)`, or `-`.
  static String fileText(Map<String, int> files) => files.isEmpty
      ? '-'
      : [
          for (final e in files.entries)
            '${e.key} (${e.value} B, slot ${scriptFileId(e.key)})',
        ].join(', ');

  static String _nameText(Set<String> names) =>
      names.isEmpty ? '-' : (names.toList()..sort()).join(', ');

  String get beforeText => fileText(before);
  String get deletedText => fileText(deleted);
  String get refusedText => fileText(refused);
  String get keptText => fileText(keptBySelection);
  String get keptRowText => fileText(keptByRow);
  String get keptLoadedText => fileText(keptLoaded);

  /// The names still stored, or `unconfirmed` when the table could not be read back - never an
  /// empty set standing in for "I could not look".
  String get remainingText => confirmed ? _nameText(remaining) : 'unconfirmed';
}

/// Deletes every stored `SCR_XXX` file the archive for that target does not need, then reports
/// each one, so a script the archive does not carry cannot be loaded back onto the device.
///
/// The predicate is [archiveScriptFiles], the one the plan's DELETE rows are built from, and the
/// scope is the slot sweep's: the sweep runs only when this run is the WHOLE of the target's
/// scripts ([archiveScriptFiles.uncovered] empty), a file whose item is unticked is "not
/// selected" and is named instead of deleted, and a file a slot still holds is kept. That last
/// rule matters because this phase runs AFTER [pruneScriptSlots]: a slot the target refused to
/// unload is still running that file, and deleting the file under it would be worse than leaving
/// a stale one.
///
/// The read this rests on is the target's own file table: a table that does not answer is a
/// skipped sweep and a reported failure, not a clean device - "could not look" is never "holds
/// nothing".
Future<({List<ScriptFilePrune> prunes, List<RestoreFailure> failures})>
pruneScriptFiles(RestorePlan plan) async {
  final prunes = <ScriptFilePrune>[];
  final failures = <RestoreFailure>[];

  final (:sourcesByTarget, :targets) = scriptTargets(plan);

  for (final group in sourcesByTarget.entries) {
    final target = targets[group.key]!;
    final archive = archiveScriptFiles(plan, target.id);
    if (archive.uncovered.isNotEmpty) {
      final missing = archive.uncovered.toList()..sort();
      prunes.add(
        ScriptFilePrune(
          deviceId: target.id,
          deviceName: target.name,
          skipped: true,
          reason:
              'the plan carries no item for script file(s) '
              '${missing.map(scriptFileName).join(', ')} the archive holds, so this run '
              "is not the whole of the target's scripts",
        ),
      );
      continue;
    }

    final storage = StorageClient(deviceId: target.id);
    final table = await storage.readFileTable();
    if (table == null) {
      prunes.add(
        ScriptFilePrune(
          deviceId: target.id,
          deviceName: target.name,
          confirmed: false,
          skipped: true,
          reason: 'the target did not return its file table',
        ),
      );
      failures.add(
        _failedRead(
          target,
          'script files',
          storage.trace,
          'the target did not return its file table (no reply or FAIL), so a '
              'stored script the archive does not carry may still be loadable',
        ),
      );
      continue;
    }

    // The script files the target holds, by the name the table records (normalized and
    // upper-cased, as a `SCR_XXX` always is).
    final before = <String, int>{};
    for (final record in table) {
      if (record.isFiletable) continue;
      final name = normalizeFileName(record.name).toUpperCase();
      if (scriptFileId(name) == null) continue;
      before[name] = record.size;
    }

    // What the target still runs: the file behind a loaded slot is never a candidate, whatever
    // this run thinks of it. A slot map that does not answer is a skipped sweep, not a guess.
    final scripts = ScriptClient(deviceId: target.id);
    final loaded = await scripts.readLoadedSlotMap();
    if (loaded == null) {
      prunes.add(
        ScriptFilePrune(
          deviceId: target.id,
          deviceName: target.name,
          before: before,
          confirmed: false,
          skipped: true,
          reason: 'the target did not return its slot map',
        ),
      );
      failures.add(
        _failedRead(
          target,
          'script files',
          scripts.trace,
          'the target did not return its slot map, so a file a slot still '
              'holds cannot be told from a stale one',
        ),
      );
      continue;
    }

    final unticked = plan.untickedScriptFiles(target.id);
    final kept = <String, int>{};
    final keptRow = <String, int>{};
    final keptLoaded = <String, int>{};
    final doomed = <String, int>{};
    for (final e in before.entries) {
      final id = scriptFileId(e.key)!;
      // A script this run restores: its file is the archive's, not a leftover.
      if (archive.needed.contains(id)) continue;
      // An unticked item: "not selected", not "not in the archive".
      if (archive.leftOut.contains(id)) {
        kept[e.key] = e.value;
        continue;
      }
      // The plan showed this file as a DELETE and the user turned it off.
      if (unticked.contains(id)) {
        keptRow[e.key] = e.value;
        continue;
      }
      // A slot still holds it: deleting the file would break a running script.
      if (loaded.values.contains(id)) {
        keptLoaded[e.key] = e.value;
        continue;
      }
      doomed[e.key] = e.value;
    }

    if (doomed.isEmpty) {
      prunes.add(
        ScriptFilePrune(
          deviceId: target.id,
          deviceName: target.name,
          before: before,
          keptBySelection: kept,
          keptByRow: keptRow,
          keptLoaded: keptLoaded,
          remaining: before.keys.toSet(),
        ),
      );
      continue;
    }

    final deleted = <String, int>{};
    final refused = <String, int>{};
    for (final e in doomed.entries) {
      storage.trace.clear();
      if (await storage.deleteFile(e.key)) {
        deleted[e.key] = e.value;
      } else {
        refused[e.key] = e.value;
        failures.add(
          RestoreFailure.device(
            target,
            kindWord: 'script file',
            subject: '${e.key} (${e.value} B, slot ${scriptFileId(e.key)})',
            fault: storage.trace.fault,
            meaning:
                'deleting failed (the device refused it or did not answer), so '
                'that script is still stored and still loadable',
          ),
        );
      }
    }

    // Read back rather than assume: a delete the device did not apply is exactly what a report
    // exists to catch.
    storage.trace.clear();
    final after = await storage.readFileTable();
    Set<String> remaining;
    if (after == null) {
      failures.add(
        RestoreFailure.device(
          target,
          kindWord: 'script files',
          subject: 'read-back',
          fault: storage.trace.fault,
          meaning:
              'the file table could not be read back after ${deleted.length} '
              'delete(s), so what the target now stores is unknown',
        ),
      );
      remaining = const {};
    } else {
      remaining = {
        for (final record in after)
          if (!record.isFiletable)
            if (scriptFileId(normalizeFileName(record.name).toUpperCase()) !=
                null)
              normalizeFileName(record.name).toUpperCase(),
      };
      for (final name in deleted.keys) {
        if (remaining.contains(name)) {
          failures.add(
            RestoreFailure.device(
              target,
              kindWord: 'script file',
              subject: '$name (${deleted[name]} B, slot ${scriptFileId(name)})',
              clientReason: 'the file table still names it after the delete',
              meaning:
                  'the file is still stored after the delete, so the device did '
                  'not apply it',
            ),
          );
        }
      }
    }
    prunes.add(
      ScriptFilePrune(
        deviceId: target.id,
        deviceName: target.name,
        before: before,
        deleted: deleted,
        keptBySelection: kept,
        keptByRow: keptRow,
        keptLoaded: keptLoaded,
        refused: refused,
        remaining: remaining,
        confirmed: after != null,
      ),
    );
  }
  return (prunes: prunes, failures: failures);
}

/// One target's requester table as a restore leaves it: the entries it cancelled, what the target
/// held before and after, and why the table was left alone when it was.
///
/// A restore result carries one of these per target, because a cancellation is a DELETION: it is
/// reported with its TRIDs rather than applied silently, so a table that lost rows shows it.
class RequesterPrune {
  /// The live node id of the target that was pruned.
  final int deviceId;

  /// The target's name, for a report a person reads.
  final String deviceName;

  /// The TRIDs the target held before the prune.
  final List<int> before;

  /// The TRIDs cancelled, in the order they were cancelled.
  final List<int> cancelled;

  /// The TRIDs the target still holds after the save - read back from the device, not assumed.
  /// Empty when [confirmed] is false, which means the table could not be read back at all.
  final List<int> remaining;

  /// The TRIDs KEPT because the plan's delete row for them was unticked: the user was shown the
  /// deletion and turned it off, so it is named here rather than left to look like an entry the
  /// archive names.
  final List<int> kept;

  /// True when [remaining] is a real read of the target. False means the read-back itself failed,
  /// so what the target now holds is unknown: the prune is reported as unconfirmed rather than as
  /// a clean table.
  final bool confirmed;

  /// True when the table was left untouched; [reason] says why.
  final bool skipped;
  final String? reason;

  const RequesterPrune({
    required this.deviceId,
    required this.deviceName,
    this.before = const [],
    this.cancelled = const [],
    this.remaining = const [],
    this.kept = const [],
    this.confirmed = true,
    this.skipped = false,
    this.reason,
  });

  /// The cancelled TRIDs as a report reads them (`0x1000, 0x1002`).
  String get cancelledText => _tridText(cancelled);

  /// The TRIDs the target held before the prune, as a report reads them.
  String get beforeText => _tridText(before);

  /// The remaining TRIDs as a report reads them, or `unconfirmed` when the table could not be read
  /// back - never an empty list standing in for "I could not look".
  String get remainingText => confirmed ? _tridText(remaining) : 'unconfirmed';

  /// The TRIDs kept because their delete was unticked, as a report reads them.
  String get keptText => _tridText(kept);

  static String _tridText(List<int> trids) => trids.isEmpty
      ? '-'
      : trids.map((t) => '0x${t.toRadixString(16)}').join(', ');
}

/// The requester identities ([requesterKey]) the archive names for [source], resolved exactly as
/// a restore resolves them, or the address that does not resolve here.
///
/// One function for both readers - the plan's diff (`_buildRequesterRemovals`) and the apply's
/// prune - so "the archive names this entry" cannot mean two different things. A null [wanted]
/// means the archive names a subscription that does not resolve on this rig, which is the case
/// the prune declines on: without that identity a live entry cannot be told from a stale one.
({Set<String>? wanted, String? unresolved}) archiveRequesterKeys(
  RestorePlan plan,
  BackupDevice source,
) {
  final wanted = <String>{};
  for (final sub in source.requesterSubscriptions) {
    final provider = resolveArchiveAddress(plan, sub.provider);
    final providerDev = providerDeviceFor(plan.liveDevices, sub.provider);
    final sourceReg = providerDev?.resolveRef(sub.source);
    final target = plan.deviceTargets[source.id];
    final targetReg =
        target?.resolveRef(sub.target) ?? archiveRefReg(source, sub.target);
    if (provider == null || sourceReg == null || targetReg == null) {
      return (wanted: null, unresolved: 'from ${sub.provider}');
    }
    wanted.add(requesterKey(provider, sourceReg, targetReg));
  }
  return (wanted: wanted, unresolved: null);
}

/// Cancels every requester entry the plan's targets hold that the archive does not name, then makes
/// that durable, so the target's requester table equals the archive's the moment the restore
/// finishes instead of at the next boot (Docs/App/Backup.md).
///
/// The two tools are the device's own (Docs/Services/Subscriptions.md "Requester commands"):
///  * Set subscription (CID 0x11) with a None trigger cancels one entry by TRID
///    ([SubscriptionClient.cancelRequesterSubscription], `RequesterSubscription.cancel`).
///  * Save all subscriptions (CID 0x13) rewrites `.SUBREQ` from the live table, so a reboot cannot
///    recall a row this run cancelled. The firmware's cancel path rewrites the file too
///    (`SubscriptionsControl.h`), so the save is the explicit durability step rather than the only
///    one - and it is the one whose own result is checked and reported.
/// Recall all (CID 0x12) is deliberately NOT used: it reads `.SUBREQ` over the live table, which
/// is the opposite direction and would undo the cancels.
///
/// What is "named by the archive" is decided by [requesterKey] over the identities the archive
/// carries, resolved exactly as the writes resolve them - not by TRID, which the archive does not
/// carry. So an entry the same restore just created is IN the wanted set and survives, and a second
/// restore of the same archive finds nothing to cancel (and issues no save).
///
/// A device whose archive names a subscription that does not resolve here (its provider is off the
/// bus, say) is left alone and reported: without that identity the live entry it would match cannot
/// be told apart from a stale one, and a delete on a guess is exactly what the previous "never
/// prune" rule existed to prevent.
///
/// The same goes for a table that cannot be READ: "could not look" is not "holds nothing". A target
/// that does not return its requester table (no link, timeout, FAIL) is reported as a skipped prune
/// with no cancels and no save, and one whose table cannot be read back after the save is reported
/// as unconfirmed - never as a clean, empty table.
Future<({List<RequesterPrune> prunes, List<RestoreFailure> failures})>
pruneRequesterTable(RestorePlan plan) async {
  final prunes = <RequesterPrune>[];
  final failures = <RestoreFailure>[];

  for (final source in plan.devices) {
    final target = plan.deviceTargets[source.id];
    if (target == null) continue;
    // A device without the requester role has no table to prune; every subscription item was
    // already reported as unsupported.
    if (target.capabilities & Capability.subscriptionRequest == 0) continue;

    final archive = archiveRequesterKeys(plan, source);
    final wanted = archive.wanted;
    final unresolved = archive.unresolved;
    if (wanted == null) {
      prunes.add(
        RequesterPrune(
          deviceId: target.id,
          deviceName: target.name,
          skipped: true,
          reason:
              "the archive names a subscription that does not resolve "
              '($unresolved)',
        ),
      );
      failures.add(
        RestoreFailure.device(
          target,
          kindWord: 'requester table',
          subject: 'archive address $unresolved',
          clientReason:
              'the archive names a subscription that does not resolve '
              'on this rig, so the entries it does not name cannot be told from '
              'the ones it does',
          meaning:
              'cancelling the entries the archive does not name was skipped: the '
              'archive names a subscription that does not resolve here '
              '($unresolved)',
        ),
      );
      continue;
    }

    final subs = SubscriptionClient(deviceId: target.id);
    final held = await subs.readRequesterSubscriptions();
    if (held == null) {
      // A table the target would not return is NOT an empty table. Pruning against an unread one
      // would cancel nothing, issue no save and report `before=[] cancelled=[] remaining=[]` -
      // a clean-looking restore that leaves exactly the stale rows this exists to remove. So the
      // device is left alone and the failure is reported.
      prunes.add(
        RequesterPrune(
          deviceId: target.id,
          deviceName: target.name,
          confirmed: false,
          skipped: true,
          reason: 'the target did not return its requester table',
        ),
      );
      failures.add(
        _failedRead(
          target,
          'requester table',
          subs.trace,
          'the target did not return its requester table (no reply or '
              'FAIL), so the entries the archive does not name are still there',
        ),
      );
      continue;
    }
    final before = [for (final e in held) e.trid];
    // The deletions the page showed the user, minus the ones they turned off: an unticked row is
    // "not selected", not "not in the archive", and cancelling it anyway would be the silent
    // deletion the plan page exists to make visible.
    final unticked = plan.untickedRequesterKeys(target.id);
    final kept = <int>[];
    final doomed = <RequesterSubscription>[];
    for (final e in held) {
      final key = requesterKey(e.providerAddr, e.sourceReg, e.targetReg);
      if (wanted.contains(key)) continue;
      if (unticked.contains(key)) {
        kept.add(e.trid);
        continue;
      }
      doomed.add(e);
    }
    if (doomed.isEmpty) {
      // Nothing to cancel, so nothing to save: a second restore of the same archive is a no-op.
      prunes.add(
        RequesterPrune(
          deviceId: target.id,
          deviceName: target.name,
          before: before,
          kept: kept,
          remaining: before,
        ),
      );
      continue;
    }

    final cancelled = <int>[];
    for (final entry in doomed) {
      subs.trace.clear();
      if (await subs.cancelRequesterSubscription(entry.trid)) {
        cancelled.add(entry.trid);
      } else {
        failures.add(
          RestoreFailure.device(
            target,
            kindWord: 'requester row',
            subject:
                '0x${entry.trid.toRadixString(16)} '
                '(from ${idToString(entry.providerAddr)} '
                '${entry.sourceReg} -> ${entry.targetReg})',
            fault: subs.trace.fault,
            meaning:
                'cancelling requester entry '
                '0x${entry.trid.toRadixString(16)} failed (the device refused it '
                'or did not answer), so the entry the archive does not name is '
                'still in the table',
          ),
        );
      }
    }
    // The save comes AFTER every cancel, and only when at least one landed: it states the table as
    // it now stands, so it can never be what re-adds an entry.
    if (cancelled.isNotEmpty) {
      subs.trace.clear();
      if (!await subs.saveRequesterSubscriptions()) {
        failures.add(
          RestoreFailure.device(
            target,
            kindWord: 'requester table',
            subject: 'save-all',
            fault: subs.trace.fault,
            meaning:
                'the save after ${cancelled.length} cancel(s) failed, so a '
                'reboot may recall the cancelled entries',
          ),
        );
      }
    }

    // Read back rather than assume: the point of reporting is to catch a cancel the device did not
    // actually apply. A read-back that does not answer is a failure too - reporting `remaining=[]`
    // for a table nobody managed to read would make the "still present" check below vacuous.
    subs.trace.clear();
    final after = await subs.readRequesterSubscriptions();
    if (after == null) {
      failures.add(
        RestoreFailure.device(
          target,
          kindWord: 'requester table',
          subject: 'read-back',
          fault: subs.trace.fault,
          meaning:
              'the table could not be read back after ${cancelled.length} '
              'cancel(s) (no reply or FAIL), so what the target now holds is '
              'unknown',
        ),
      );
    }
    final remaining = after == null
        ? const <int>[]
        : [for (final e in after) e.trid];
    if (after != null) {
      for (final trid in cancelled) {
        if (remaining.contains(trid)) {
          failures.add(
            RestoreFailure.device(
              target,
              kindWord: 'requester row',
              subject: '0x${trid.toRadixString(16)}',
              clientReason:
                  'the requester table still names it after the '
                  'cancel and the save',
              meaning:
                  'the entry is still in the table after the cancel and the '
                  'save, so the device did not apply it',
            ),
          );
        }
      }
    }
    prunes.add(
      RequesterPrune(
        deviceId: target.id,
        deviceName: target.name,
        before: before,
        cancelled: cancelled,
        remaining: remaining,
        kept: kept,
        confirmed: after != null,
      ),
    );
  }
  return (prunes: prunes, failures: failures);
}

/// Records the source a restored script was written from, keyed by the TARGET's identity and the
/// file name - the same key the editor looks a script up by when it opens it.
///
/// [record] is the archive's own document ([archiveSourceRecord]) whose text compiled to [bodyHash]:
/// a reopen compiles the same text to the same bytes. The device key is the serial once the live
/// read carried one (a serial IS the device, and survives a re-address), otherwise the address.
///
/// A store that cannot be written does not fail the restore: the file is on the device and can
/// still be read as bytecode; only the reopen falls back to the read-only body view. It is logged
/// rather than dropped silently, like the editor's own `_rememberSource`.
Future<void> _rememberRestoredSource(
  ScriptSourceStore store,
  LiveDevice target,
  String fileName,
  ScriptSourceRecord record,
) async {
  try {
    await store.put(
      scriptSourceDeviceKey(deviceId: target.id, serial: target.serial),
      fileName,
      record,
    );
  } catch (error) {
    AppDiagnostics.log(
      'backup',
      'could not keep the source of $fileName: $error. Reopening it will '
          'refuse the body by name.',
    );
  }
}

/// Applies the ready + selected items of [plan], and returns what the run did - the [RestoreReport],
/// whose every failure carries the reason it failed (device, target, kind, address, the code the
/// device answered with and what that means).
///
/// A run reports each failure as it happens rather than only counting them: a count without a cause
/// is what Akyirr's card is about, and a truncated list would be the same defect wearing a smaller
/// number. Nothing is capped, and the successes stay out of the report entirely.
///
/// [unsavedStore] is where the settings panels keep the writes they have not saved. The run's final
/// Save All is the same command their own "Save all" sends, so a save that lands confirms their
/// entries ([confirmPendingSettings]); the app's singleton is used when none is given.
///
/// [sourceStore] is where a script's SOURCE is kept, so a restored script can be reopened for
/// editing instead of being refused by name as a compiled body. A write accepted by the device is
/// recorded against the bytes it now holds - the archive's own draft, which is what the body was
/// compiled from (`backup_script.dart`), so no new file format and no device-side sidecar is
/// needed. Null means "this caller keeps no source" (a tool that restores and exits); the app's
/// windows pass [ScriptSourceStore.instance].
Future<RestoreReport> applyRestorePlan(
  RestorePlan plan, {
  RestoreProgressCallback? onProgress,
  bool Function()? isCancelled,
  UnsavedSettings? unsavedStore,
  ScriptSourceStore? sourceStore,
}) async {
  // A dynamic block's values can only be written into a block that exists.
  onProgress?.call(
    const RestoreProgress(
      phase: 'structure',
      label: 'Making the rows the archive needs',
    ),
  );
  await prepareDynamicBlocks(plan);

  // The rows that are STRUCTURE and never a write (see [structuralSkips]). Collected after the
  // structure phase, so it reports what the device holds now rather than what the plan found.
  final skipped = structuralSkips(plan);
  var written = 0;
  final reasons = <RestoreFailure>[];
  // The SNDB is written once per record, through a free function rather than a client: give it a
  // trace of its own so a refused row is reported with its code like every other kind.
  final sndbTrace = RequestTrace();
  // The hex values this run read SHORT while writing (the SNDB serial and a script's constants,
  // whose decodes happen here rather than in the plan). The plan's own rows are already on
  // `plan.hexWarnings`.
  final runWarnings = <HexTruncation>[];
  // What this run measured about the script images it wrote (see [ScriptChanges]): the reload phase
  // acts on the difference between what the device HELD and what was written, not on the fact that
  // a restore wrote it.
  final changes = ScriptChanges();
  final register = <int, RegisterClient>{};
  final storage = <int, StorageClient>{};
  final subscriptions = <int, SubscriptionClient>{};
  final sndbWritten = <String>{};

  /// Set when the user stopped the run; [notRun] then counts what was never written.
  var cancelled = false;
  var notRun = 0;
  // The devices this run has actually written to. A write sits in RAM until the device is told to
  // save, so the run saves every device it touched at the end (B15).
  final writtenDevices = <int>{};
  // Script items whose FILE is written but whose outcome is decided by the load at the end: the
  // load runs after the values are in place, so the item is counted only once it has loaded.
  final scriptItems = <RestoreItem>[];
  // TRIDs this run has handed out. The table read can lag the writes made moments before it, so
  // trusting the read alone lets two items choose the same TRID and the second silently replaces
  // the first - which loses an entry when restoring onto a wiped device.
  final allocatedTrids = <int>{};
  // One write per distinct (provider, source, target): an archive can carry the same
  // subscription twice (a device that already held a duplicate captures it), and writing both
  // leaves two entries racing for one source with the second never firing. The identity is
  // `requesterKey`'s, the same one the prune compares against, so a collapsed duplicate and an
  // archived one are the same subscription to both.
  final seenSubKeys = <String>{};

  // One item could not be written; record what it was, where, and why.
  //
  // [meaning] is the one human sentence the report prints; [fault] is what the request layer saw
  // (the FAIL flag, the lost reply); [clientReason] is the app's own refusal, which has no device
  // code and says so instead of leaving the field blank.
  void failItem(
    RestoreItem item,
    String meaning, {
    RequestFault? fault,
    String? clientReason,
  }) {
    reasons.add(
      RestoreFailure.item(
        item,
        meaning: meaning,
        fault: fault,
        clientReason: clientReason,
      ),
    );
  }

  void done(
    bool ok,
    RestoreItem item, {
    RequestFault? fault,
    required String meaning,
    String? clientReason,
  }) {
    if (ok) {
      written++;
      writtenDevices.add(item.targetDevice!.id);
    } else {
      failItem(item, meaning, fault: fault, clientReason: clientReason);
    }
  }

  // Files first: an entry may name one (the LED display's layout file name is only accepted
  // once the file exists), then the block entries, then the rest.
  int order(RestoreKind kind) => switch (kind) {
    RestoreKind.file => 0,
    RestoreKind.sndb => 1,
    RestoreKind.script => 2,
    RestoreKind.entry => 3,
    RestoreKind.subscription => 4,
  };
  final ordered = [...plan.items]
    ..sort((a, b) => order(a.kind).compareTo(order(b.kind)));

  // The target's requester table is pruned after the items are written (see
  // `pruneRequesterTable`): every entry the archive does not name is cancelled and the result
  // saved, so the table equals the archive's when this returns rather than at the next boot. The
  // prune runs LAST on purpose - an entry this run just created is then already in the table AND
  // in the archive's identity set, so it is not a candidate; and it is skipped, with a reported
  // failure, for a device whose archive names a subscription that does not resolve (the case the
  // previous "never prune" rule guarded against, now reported instead of silently tolerated).

  for (var index = 0; index < ordered.length; index++) {
    final item = ordered[index];
    // The user's stop: a restore writes item by item, so it can always stop between two writes.
    // What is left is reported (never silently dropped), and the sweeps below are skipped - they
    // DELETE things the archive does not carry, which is not a decision to make on a partial run.
    if (isCancelled?.call() ?? false) {
      cancelled = true;
      notRun = ordered.length - index;
      break;
    }
    onProgress?.call(
      RestoreProgress(
        phase: 'write',
        label: 'Writing item ${index + 1} of ${ordered.length}',
        completed: index,
        total: ordered.length,
      ),
    );
    // An unready item is never written, so if it is skipped here it is counted in neither
    // `written` nor `failed` - a caller reading `failed 0` cannot tell it was dropped, which is
    // how a restore reported success while losing entries. Only the by-design read-only skip is
    // not a loss; every other issue means an item the restore was asked to write.
    if (!item.ready) {
      if (item.issue != readOnlyIssue) {
        failItem(
          item,
          'the restore refused this row before sending anything, so the device '
          'was never asked for it',
          clientReason: item.issue,
        );
      }
      continue;
    }
    if (!item.selected) continue;
    final target = item.targetDevice!;
    switch (item.kind) {
      case RestoreKind.entry:
        final reg = register.putIfAbsent(
          target.id,
          () => RegisterClient(deviceId: target.id),
        );
        // The bytes were validated during resolve() and cached on the item.
        final bytes = item.resolvedBytes;
        if (bytes == null) {
          failItem(
            item,
            "the restore has no validated bytes for this entry, so there was "
            "nothing to send",
            clientReason: 'the value could not be encoded for the target',
          );
          break;
        }
        // The type the write carries is the ARCHIVE's declared one for a dynamic block's row, and
        // the live row's for a static one - see [entryWriteType] for why the live type is not a
        // constraint on a dynamic row, and for why the live code is taken whole (a container's
        // shape is in it). It is the same choice `resolveEntryBytes` already made for the BYTES,
        // so the two halves of one write cannot disagree. The flags follow the same rule
        // ([entryWriteFlags]): a dynamic row's Persistent bit is the archive's, never the live
        // row's read-back, because a write carries the whole ValueInfo and a flags-0 write would
        // clear that bit and drop the value out of `.DV_<hex2>`.
        final block = item.targetBlock!;
        final meta = ValueInfo(
          type: entryWriteType(block.isDynamic, item.entry!, item.targetEntry!),
          flags: entryWriteFlags(block.isDynamic, item.entry!, item.targetEntry!),
          key: item.targetEntry!.key,
          size: bytes.length,
        );
        // A row whose value encodes to NO bytes is structure, not a write: the firmware refuses a
        // write with an empty value, and sending it would report a FAIL for a row that was never a
        // value to begin with. It is reported as a structural skip, like the archive's own
        // zero-length rows (see [structuralSkips]); `resolve` already keeps those out of the items,
        // so reaching this is an archive whose value decodes to nothing.
        if (bytes.isEmpty) {
          skipped.add(
            RestoreSkip(
              archive: item.device.name,
              target: '${target.name} (${idToString(target.id)})',
              targetId: target.id,
              kindWord: 'block field',
              subject: restoreEntrySubject(item.block!, item.entry!),
              reason:
                  "the archive's value encodes to no bytes, and the firmware "
                  'refuses a write with an empty value',
            ),
          );
          break;
        }
        reg.trace.clear();
        if (block.isDynamic) {
          final dyn = DynBlock(
            index: block.instance,
            meta: ValueInfo(type: block.type),
            name: block.name,
          );
          done(
            await reg.writeDynamicEntry(
                  dyn,
                  item.targetEntry!.field,
                  item.targetEntry!.key,
                  meta,
                  bytes,
                ) !=
                null,
            item,
            fault: reg.trace.fault,
            meaning:
                'the write did not land, so the device keeps the value it held '
                'for this entry',
          );
        } else {
          done(
            await reg.writeBlockField(
                  block.type,
                  block.instance,
                  item.targetEntry!.field,
                  item.targetEntry!.key,
                  meta,
                  bytes,
                ) !=
                null,
            item,
            fault: reg.trace.fault,
            meaning:
                'the write did not land, so the device keeps the value it held '
                'for this entry',
          );
        }
      case RestoreKind.script:
        final store = storage.putIfAbsent(
          target.id,
          () => StorageClient(deviceId: target.id),
        );
        final slot = item.script!.slot;
        final name = scriptFileName(slot);
        try {
          final scriptWarnings = <HexTruncation>[];
          // The BODY is the image the PLAN compiled from the archive's text
          // (`compileArchivedScript`), so what this write uploads is exactly what the plan
          // compared with the device's file - never a second compile that could disagree. A plan
          // applied without being resolved has no image yet; the same door compiles it here, before
          // the device is read or written, and a refusal reports the named kind and stops.
          final List<int> image;
          final script = item.script!;
          final planned = item.compiledScript?.image;
          if (planned != null) {
            image = planned;
          } else {
            final compile = compileArchivedScript(
              script,
              fields: scriptFieldsForLive(target, names: item.device),
              warnings: scriptWarnings,
            );
            final compiled = compile.image;
            if (compiled == null) {
              failItem(
                item,
                'the archived script cannot be compiled, so nothing was written '
                'and the device keeps the file it held',
                clientReason: compile.refusalText,
              );
              break;
            }
            image = compiled;
          }
          // A script value read with a hex digit left over still becomes the bytes it always did
          // (the import stays lenient), and the dropped digit is now a report line naming this
          // script's slot and the value - the same treatment the SNDB serial gets below.
          // Measure BEFORE the write, so "changed" is a fact about this device rather than an
          // assumption about restores: what it held now against what is about to be written.
          final held = await store.readFile(name);
          store.trace.clear();
          final written = await store.writeFile(name, image);
          if (!written) {
            failItem(
              item,
              'the script file could not be written, so the device does not '
              'hold this script and cannot load it',
              fault: store.trace.fault,
            );
            break;
          }
          // The source this write compiled, kept so the editor reopens a restored script as its
          // document instead of refusing the app's own v3 body by name. A program the language
          // cannot state as a text records nothing (logged): the store keeps one shape, and the
          // body stays readable read-only. Recorded only after the storage write accepted the
          // image, so the hash kept is the one of the bytes the device holds.
          final source = archiveSourceRecord(
            script,
            bodyHash: scriptBodyHash(image),
            warnings: scriptWarnings,
            text: item.compiledDocument?.text,
          );
          // Collected after every pass that can add one (the compile above, and the archive's own
          // hex decode), so a warning is reported once and not dropped.
          runWarnings.addAll(scriptWarnings);
          if (sourceStore != null && slot >= 0) {
            if (source != null) {
              await _rememberRestoredSource(sourceStore, target, name, source);
            } else {
              AppDiagnostics.log(
                'backup',
                'the archive carries no text for $name: no source recorded, so '
                    'reopening it falls back to the read-only body view',
              );
            }
          }
          if (slot >= 0) {
            // Measured from the bytes this write put there, for EVERY script (changed or not): a
            // loaded script that did not change can still hold a link into a library that did.
            changes.noteLinks(target.id, slot, linkedLibraries(image));
            final heldImage = held;
            if (heldImage == null) {
              changes.note(
                target.id,
                slot,
                'the device did not return $name, so its old image is unknown',
              );
            } else if (!sameBytes(heldImage, image)) {
              changes.note(
                target.id,
                slot,
                'the device held ${heldImage.length} byte(s), this run wrote '
                '${image.length}',
              );
            }
          }
        } on ScriptCompileRefused catch (refusal) {
          // A plan is compiled when it is resolved, so an unready row never reaches this; a plan
          // applied without resolving does, and it must still report the refusal by name and write
          // nothing - never an old-format fallback.
          failItem(
            item,
            'the archived script cannot be compiled, so nothing was written '
            'and the device keeps the file it held',
            clientReason: refusal.text,
          );
          break;
        } on ScriptEmitRefused catch (refusal) {
          failItem(
            item,
            'the archived script cannot be emitted, so nothing was written '
            'and the device keeps the file it held',
            clientReason: refusal.text,
          );
          break;
        } catch (error) {
          AppDiagnostics.log(
            'backup',
            'script ${item.script!.functionName} failed: $error',
          );
          failItem(item, 'the script could not be written: $error');
          break;
        }
        writtenDevices.add(target.id);
        // The file is only half of a script: the device runs what it LOADS, and the load happens
        // last, after the values are in place so the script reads them. Account for the item there,
        // so a load that fails is reported instead of hidden behind the successful write.
        scriptItems.add(item);
      case RestoreKind.subscription:
        final sub = subscriptions.putIfAbsent(
          target.id,
          () => SubscriptionClient(deviceId: target.id),
        );
        final s = item.subscription!;
        // The provider address is archive-side and follows the local-vs-exact model: a local
        // `0.N` names arc N on the net this rig runs - net 0 is the placeholder and no device
        // sits on it (`resolveArchiveAddress`) - while an exact `net.arc` passes through. It keys
        // BOTH the requester entry's provider address and the provider entry's requester address,
        // so a literal `0.2` here would install both against a provider on net 0. The provider
        // DEVICE is still matched by node (ignoring the net), which is what resolves the provider.
        final provider = resolveArchiveAddress(plan, s.provider);
        final providerDev = providerDeviceFor(plan.liveDevices, s.provider);
        final source = providerDev?.resolveRef(s.source);
        final targetReg =
            target.resolveRef(s.target) ?? archiveRefReg(item.device, s.target);
        if (source == null || targetReg == null || provider == null) {
          failItem(
            item,
            'one of the subscription\'s addresses does not resolve on this rig, '
            'so the restore could not build the requester entry',
            clientReason: [
              if (provider == null) 'provider ${s.provider} is not on the bus',
              if (source == null)
                'source ${s.source.block} / '
                    '${s.source.field} is not on the provider',
              if (targetReg == null)
                'target ${s.target.block} / '
                    '${s.target.field} is not on the requester',
            ].join('; '),
          );
          break;
        }
        // One entry per distinct identity: the archive can name the same subscription twice
        // (captured from a device that already held a duplicate), and a second entry would sit
        // inert behind the first.
        if (!seenSubKeys.add(requesterKey(provider, source, targetReg))) {
          written++;
          break;
        }
        // A requester entry's identity is its TRID, so allocate it here instead of leaving it
        // to the client: the client picks "the lowest free" from a read of the table, and in a
        // restore that read does not yet show the entries written moments before, so every
        // entry would take the same TRID and overwrite the one before it.
        // A restore is a snapshot, so it must not stack a second entry beside an identical
        // one: an archive subscription naming the same (provider, source, target) reuses the
        // target's own entry and TRID. Writing a fresh TRID instead left two subscriptions
        // racing for one source, with one of them inert.
        final mine = await sub.getRequesterSubscriptions();
        final match = mine
            .where(
              (e) =>
                  idDevice(e.providerAddr) == idDevice(provider) &&
                  e.sourceReg == source &&
                  e.targetReg == targetReg,
            )
            .firstOrNull;
        // A TRID the device does not already use. It keys requester entries by TRID, so a blind
        // local counter collides with the entries the device carries and the writes then
        // overwrite one another - a restore silently replaces subscriptions instead of adding
        // them, and the replaced ones look like subscriptions that never update.
        final usedTrids = <int>{...mine.map((e) => e.trid), ...allocatedTrids};
        var freeTrid = tridSubBase;
        while (usedTrids.contains(freeTrid) && freeTrid < tridSubMax) {
          freeTrid++;
        }
        allocatedTrids.add(freeTrid);
        final index = match?.index ?? mine.length;
        final entry = RequesterSubscription(
          index: index,
          providerAddr: provider,
          trid: match?.trid ?? freeTrid,
          targetReg: targetReg,
          sourceReg: source,
          trigger: TriggerType.fromWord(s.trigger) ?? TriggerType.periodic,
          periodMs: s.periodMs,
          minTimeMs: s.minTimeMs,
          deadzone: s.deadzone,
        );
        // The table read above rides the same client and trace, so a failed read would be
        // reported as the code for this write - and the next item would inherit this item's
        // fault. Clear here, immediately before the operation whose failure is reported.
        sub.trace.clear();
        final ok = await sub.setRequesterSubscription(index, entry: entry);
        if (!ok) {
          failItem(
            item,
            'the device did not accept the requester entry, so this subscription '
            'is not feeding anything',
            fault: sub.trace.fault,
            clientReason: sub.trace.fault == null
                ? 'the write returned no acceptance'
                : null,
          );
          break;
        }
        writtenDevices.add(target.id);
        written++;
      case RestoreKind.sndb:
        final e = item.sndbEntry!;
        final key = '${e.serial}:${e.address}';
        if (!sndbWritten.add(key)) {
          break; // the SNDB is global; write each entry once
        }
        final id = idFromString(e.address);
        // A device is not an entry in its own SNDB (the firmware refuses it), so skip the
        // target's own row rather than counting it as a failure.
        if (id == null || id == target.id) break;
        sndbTrace.clear();
        // The serial is hex in the archive and it is read LENIENTLY, like every other import value:
        // an older archive whose serial has a digit left over must still restore, and the dropped
        // digit is reported instead of vanishing (Akyirr's ruling, 2026-11-12).
        final serial = parseHexBytes(e.serial, strict: false);
        for (final warning in serial.warnings) {
          runWarnings.add(warning.at(restoreItemSubject(item)));
        }
        done(
          await sndbWrite(serial.bytes!, id, trace: sndbTrace),
          item,
          fault: sndbTrace.fault,
          meaning:
              'the core did not record this serial, so the roster does not carry '
              'the device at this address',
        );
      case RestoreKind.file:
        final store = storage.putIfAbsent(
          target.id,
          () => StorageClient(deviceId: target.id),
        );
        if (item.file!.name == '.TABLE') break;
        if (isRenderBufferFile(item.file!.name)) {
          // A render buffer travels as a FILE in the archive (`.RD_XX`, exactly as `.DN_` and
          // `.DI` do) but it is written as a STACK: writing the file alone leaves the display
          // drawing whatever it had until the next power cut, so `restoreBuffer` creates the
          // buffer, writes every byte as one operation and saves the file back - which is what
          // makes a fresh device show the same picture.
          final render = RenderClient(
            deviceId: target.id,
            capabilities: target.capabilities,
          );
          final restored = await render.restoreBuffer(
            renderFileIndex(item.file!.name)!,
            item.file!.bytes,
          );
          done(
            restored.ok,
            item,
            fault: render.trace.fault,
            meaning: restored.refusal != null
                ? 'the device refused it: ${restored.refusal!.text}, so it '
                      'keeps the picture it had'
                : 'the buffer did not land, so the display keeps the picture it '
                      'had',
            clientReason: restored.fault,
          );
          break;
        }
        try {
          // A raw `SCR_XXX` is a script too: its image did not parse, so it travels as bytes, but
          // the slot that holds it runs whatever this write put there. Measure the same way the
          // semantic path does, so the reload phase can act on a raw-file rewrite as well.
          final fileId = scriptFileId(item.file!.name);
          final held = fileId == null
              ? null
              : await store.readFile(item.file!.name);
          store.trace.clear();
          final wrote = await store.writeFile(
            item.file!.name,
            item.file!.bytes,
          );
          if (wrote && fileId != null) {
            // The bytes are the image: read its links the same way the semantic path does, so a
            // raw `SCR_XXX` that does reference a library is reloaded on a library change too.
            changes.noteLinks(
              target.id,
              fileId,
              linkedLibraries(item.file!.bytes),
            );
            if (held == null) {
              changes.note(
                target.id,
                fileId,
                'the device did not return ${item.file!.name}, so its old '
                'image is unknown',
              );
            } else if (!sameBytes(held, item.file!.bytes)) {
              changes.note(
                target.id,
                fileId,
                'the device held ${held.length} byte(s), this run wrote '
                '${item.file!.bytes.length}',
              );
            }
          }
          done(
            wrote,
            item,
            fault: store.trace.fault,
            meaning: 'the file did not land, so the device does not hold it',
          );
        } catch (error) {
          AppDiagnostics.log(
            'backup',
            'file ${item.file!.name} failed: $error',
          );
          failItem(item, 'the file could not be written: $error');
        }
    }
  }
  // A stopped run does not go on to the sweeps: pruning deletes rows the archive does not name, and
  // deciding that on a half-written device is not what "stop" means. What was written is saved -
  // those bytes sit in RAM, so leaving them unsaved would lose the work the user did allow.
  if (cancelled) {
    reasons.addAll(
      await _persistWrites(
        plan,
        writtenDevices,
        onProgress: onProgress,
        store: unsavedStore,
      ),
    );
    final stopped = RestoreReport(
      at: DateTime.now(),
      written: written,
      reasons: reasons,
      cancelled: true,
      notRun: notRun,
      skipped: skipped,
      structure: [...plan.structureRows],
      hexWarnings: [...plan.hexWarnings, ...runWarnings],
      dynamicNameNotes: dynamicNameNotes(plan),
    );
    RestoreSession.record(stopped);
    return stopped;
  }
  // The requester table is part of the snapshot, so it is brought to the archive's before the
  // device is saved: every entry the archive does not name is cancelled through the device's own
  // Set-with-None command and then persisted with its Save-all. A cancel that fails, a save that
  // fails and a cancelled TRID still in the table afterwards are all reported - a delete that
  // cannot be seen is the failure mode this exists to remove.
  final pruned = await pruneRequesterTable(plan);
  reasons.addAll(pruned.failures);
  // Every device this run wrote to is saved - the writes sit in RAM until then - and the scripts
  // are loaded last, so they read the values the restore has just written. A device whose save
  // never answered is reported, because a restore that stays in RAM is not a restore.
  reasons.addAll(
    await _persistWrites(
      plan,
      writtenDevices,
      onProgress: onProgress,
      store: unsavedStore,
    ),
  );
  // Then the reload rule: a script this run CHANGED is unloaded and loaded again, because the
  // device runs the image it loaded rather than the file on flash - a restore that only rewrote the
  // file would leave the rig on stale code. It runs BEFORE the bring-up so a slot the bring-up is
  // about to fill is not loaded twice, and it reloads nothing it has not measured as changed, so a
  // running script the archive did not touch is left alone.
  final reloadedScripts = await reloadChangedScripts(plan, changes);
  reasons.addAll(reloadedScripts.failures);
  final broughtUp = <ScriptBringUpReport>[];
  for (final brought in await _bringUpScripts(scriptItems)) {
    if (brought.reason == null) {
      written++;
      final target = brought.item.targetDevice;
      final slot = brought.item.script!.slot;
      if (target != null && slot >= 0) {
        // What the device says the slot does, so the report can show a parked slot as Waiting
        // rather than let a count imply it never loaded.
        broughtUp.add(
          ScriptBringUpReport(
            deviceId: target.id,
            deviceName: target.name,
            slot: slot,
            scriptName: brought.item.script!.functionName,
            state: brought.state,
            verified: brought.verified,
          ),
        );
      }
    } else {
      failItem(
        brought.item,
        'the script file is on the device but it was not brought up: '
        '${brought.reason}',
        fault: brought.fault,
        clientReason: brought.fault == null
            ? 'the load was not acknowledged, and the slot does not hold the '
                  'script in a state that runs it'
            : null,
      );
    }
  }
  // Then the mirror of the bring-up: a slot holding a script the archive does not carry is
  // unloaded, so the device runs the archive's scripts and nothing else. It runs AFTER the reload
  // phase and the bring-up on purpose - the slots those phases put the archive's own scripts in are
  // then already occupied by them, so only an earlier setup's leftovers are candidates - and every
  // unload is reported, because an unload is a deletion and a silent one is as bad as a silent
  // delete of a requester entry.
  final swept = await pruneScriptSlots(plan);
  reasons.addAll(swept.failures);
  // Then the file table behind those slots: a stale script is not gone while its FILE is stored,
  // so `SCR_000` stayed loadable after bambi's restore even though its slot had been unloaded.
  // It runs after the slot sweep on purpose - a slot the target refused to unload still runs its
  // file, and the file sweep keeps that file rather than break a running script.
  final sweptFiles = await pruneScriptFiles(plan);
  reasons.addAll(sweptFiles.failures);
  final report = RestoreReport(
    at: DateTime.now(),
    written: written,
    reasons: reasons,
    skipped: skipped,
    structure: [...plan.structureRows],
    requesterPrune: pruned.prunes,
    scriptSlots: swept.prunes,
    scriptFiles: sweptFiles.prunes,
    scriptReload: reloadedScripts.reports,
    scriptBringUp: broughtUp,
    hexWarnings: [...plan.hexWarnings, ...runWarnings],
    dynamicNameNotes: dynamicNameNotes(plan),
  );
  // The reasons outlive the page: the backup page can reopen this run, and every failure is also
  // in the diagnostics ring the Logs page dumps.
  RestoreSession.record(report);
  return report;
}
