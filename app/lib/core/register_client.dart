/// Register service client (Docs/Services/Register.md).
///
/// Uses BlockInfo (Type10|Inst6|Field8|Key8) format instead of BlockIndex.
library;

import 'dart:typed_data';

import 'dynamic_names.dart';
import 'protocol.dart';
import 'request_channel.dart';
import 'service_request.dart';
import 'storage_client.dart';
import 'system_schema.dart';
import 'types.dart';

/// One block instance a device reported: its type, instance, own metadata and name.
typedef ReportedBlock = ({int type, int inst, ValueInfo meta, String name});

/// What [RegisterClient.readBlocks] found: the blocks, and the block types the device did not
/// answer for.
///
/// [unreadTypes] is NOT a list of absent blocks. A type lands there when an instance's metadata
/// read came back with no answer even after the bounded retry, so as far as anyone knows the
/// device still carries it. A caller that decides device SHAPE (a restore's target match) has to
/// read such a type as *unread*, never as *absent*: on 2026-10-22 a healthy rig was refused as
/// "the target carries no Button block" out of exactly that confusion, one lost reply in a block
/// walk that had no retry.
typedef BlocksRead = ({List<ReportedBlock> blocks, Set<int> unreadTypes});

/// One entry of a dynamic block (dynamic/keyed memory is part of the Register service).
class DynField {
  final int index;
  ValueInfo meta;
  List<int> value;

  DynField({required this.index, required this.meta, required this.value});
}

/// A user-created dynamic memory block.
class DynBlock {
  final int index;
  final ValueInfo meta;
  String name;

  /// The names this block's `.DN_<hex2>` file states - the block's own in [name], one per table
  /// entry in [entryNames] - or null when the device holds no file for the table on it.
  ///
  /// This is the register's ONLY source of a dynamic row's name: the register answers an empty
  /// name slot and the `.DT_` table carries none (firmware card t_4d44fe39), so a reader that
  /// skips this file has nothing but the row's address to print.
  final DynamicBlockNames? names;

  /// Why [names] could not be applied, when there was a file that did not fit its table (another
  /// revision, an unreadable file). A NOTE and not an error: the block and its rows are drawn,
  /// addressed by number.
  final String? namesFault;

  DynBlock({
    required this.index,
    required this.meta,
    required this.name,
    this.names,
    this.namesFault,
  });

  BlockType get blockType => meta.blockType;
  int get fieldCount => meta.size;

  /// The stored name of one row, or '' when the file does not name it (never a label: a name is
  /// what the device's file states).
  String nameOf(int field, int key) => names?.nameOf(field, key) ?? '';
}

/// Register service client (Docs/Services/Register.md).
///
/// Uses BlockInfo (Type10|Inst6|Field8|Key8) format instead of BlockIndex.
class RegisterClient {
  final int deviceId;

  RegisterClient({required this.deviceId, this.readAttempts = 1});

  /// How this client reaches the device's FILES for a dynamic block's names.
  ///
  /// A block's name is its `.DN_<hex2>` file (`dynamic_names.dart`), so reading one and writing
  /// one rides the Storage service while every other read here rides the Register service. The
  /// seam exists so a test can serve the files it models; production builds a [StorageClient] on
  /// the same request channel.
  static StorageClient Function(int deviceId) storageFor = (id) =>
      StorageClient(deviceId: id);

  /// The first failure of this client's requests since the caller last cleared it, so a caller that
  /// must report WHY a write did not land can say what the device answered (see [RequestTrace]).
  final RequestTrace trace = RequestTrace();

  /// How many times a READ is re-sent before the caller treats the reply as lost.
  ///
  /// Default 1 - a read is sent once, as it always was, and no timer is scheduled - because the
  /// UI polls a device that may simply be unplugged, and a polling refresh must not slow down
  /// three-fold for a reply that is never going to come.
  ///
  /// A caller that builds a SNAPSHOT (a capture, a restore's live walk) passes
  /// [snapshotReadAttempts] instead, because there a lost reply does not read as "no data": it
  /// reads as a device carrying fewer blocks than it does, or as a device of the wrong type.
  final int readAttempts;

  /// The attempt bound a SNAPSHOT read uses.
  ///
  /// The RS link is half-duplex and a reply can be lost to a collision or to a reset still in
  /// progress. [readBlocks] skips an instance whose metadata read came back null, so a device
  /// that loses one reply looks exactly like a device with a shorter block list - and on
  /// 2026-10-22 a healthy rig was refused as "the target carries no Button block" that way.
  /// The bound is the core ping's order of magnitude (`tool/upload_setup.dart` `_awaitCore`
  /// re-sends 20 times, 250 ms apart, with an 800 ms timeout): 3 attempts of the 2 s request
  /// timeout, the same 250 ms apart, spans at most 3 x 2 s + 2 x 250 ms = 6.5 s.
  static const int snapshotReadAttempts = 3;

  /// The gap between two attempts of [requestRead].
  static const Duration readRetryDelay = Duration(milliseconds: 250);

  Duration get _requestTimeout => const Duration(seconds: 2);

  /// Sends a request to the Register service and returns the reply payload.
  Future<List<int>?> request(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) => serviceRequest(
    deviceId,
    ServiceType.register,
    cid,
    payload: payload,
    timeout: timeout,
    defaultTimeout: _requestTimeout,
    tag: 'register',
    trace: trace,
  );

  /// Sends a READ - a CID that returns data and changes nothing - and re-sends it while no reply
  /// arrives, so one lost reply does not read as empty data. Returns null only when every
  /// attempt went unanswered.
  ///
  /// Writes go through [request] unchanged: a re-sent write is not a safe thing to guess at.
  Future<List<int>?> requestRead(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) async {
    for (var attempt = 1; attempt <= readAttempts; attempt++) {
      final reply = await request(cid, payload: payload, timeout: timeout);
      if (reply != null) return reply;
      if (attempt < readAttempts) await Future<void>.delayed(readRetryDelay);
    }
    return null;
  }

  /// Like [request], but keeps the packet-level SUCCESS/FAIL flags alongside the payload.
  /// The flag-answering commands (dynamic create/set-name/delete, Save/Recall All) report
  /// their status there, not in a payload byte.
  Future<PacketResponse?> requestWithFlags(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) => serviceRequestWithFlags(
    deviceId,
    ServiceType.register,
    cid,
    payload: payload,
    timeout: timeout,
    defaultTimeout: _requestTimeout,
    tag: 'register',
    trace: trace,
  );

  /// True when a flag-answering command replies FLAG_SUCCESS; a transport failure or a
  /// FLAG_FAIL reply is false.
  Future<bool> _requestOk(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) async =>
      (await requestWithFlags(cid, payload: payload, timeout: timeout))?.ok ??
      false;

  /// Slices the value bytes after a ValueInfo header, clamped to the declared size
  /// (the reply may carry service-level padding past the value).
  static List<int> valueSlice(List<int> reply, int size) {
    if (size <= 0) return <int>[];
    final avail = reply.length - 8;
    return reply.sublist(8, 8 + ((size > avail) ? avail : size));
  }

  /// Decodes a block name: a fixed 16-char field, null-padded (the static blocks' own name slot;
  /// a dynamic block's name is its `.DN_` file and its slot answers empty).
  static String _blockName(List<int> bytes) => decodePaddedString(bytes);

  /// The u16 words of a CID 0 stream. The register service emits whole words; a trailing zero
  /// can only ever be padding, because the entries are ordered and a legitimate zero (the System
  /// block, or field 0 key 0) is always *first*.
  static List<int> _streamWords(List<int> reply) {
    final words = <int>[
      for (var i = 0; i + 1 < reply.length; i += 2)
        reply[i] | (reply[i + 1] << 8),
    ];
    if (words.length > 1 && words.last == 0) words.removeLast();
    return words;
  }

  /// The block types currently present, with their highest instance index. Cached for the
  /// session because the static registry is fixed; dynamic mutations call
  /// [invalidateBlockTypes].
  List<({int type, int maxInstance})>? _blockTypesCache;

  /// Enumerate the present block types with their highest instance index (CID 0, empty
  /// request, Docs/Services/Register.md). The reply is a stream of packed words; a type with no
  /// instances is absent (a real type is never 0).
  ///
  /// Static/System types use the normal **10.6** split `(type << 6) | maxInstance`. The banked
  /// dynamic range is a single entry in an **8.8** split: the high byte is the owning bank type's
  /// low byte (0xF0-0xF3) and the low byte the highest occupied global index (0..255).
  Future<List<({int type, int maxInstance})>?> enumerateBlockTypes() async {
    final cached = _blockTypesCache;
    if (cached != null) return cached;
    final reply = await requestRead(
      RegisterCid.enumerateBlocks,
      payload: const [],
    );
    if (reply == null) return null;
    final types = [
      for (final w in _streamWords(reply))
        if ((w >> 8) >= 0xF0) // banked: reconstruct the 0x3F0-0x3F7 type
          (type: 0x300 | (w >> 8), maxInstance: w & 0xFF)
        else
          (type: (w >> 6) & 0x3FF, maxInstance: w & 0x3F),
    ];
    _blockTypesCache = types;
    return types;
  }

  /// Drops the cached block-type enumeration (a dynamic create/delete changes it).
  void invalidateBlockTypes() => _blockTypesCache = null;

  /// The occupied dynamic global indices (0..255), from the banked 8.8 enumerate entry.
  Future<List<int>?> enumerateDynamicIndices() async {
    final types = await enumerateBlockTypes();
    if (types == null) return null;
    for (final t in types) {
      if (isDynamicType(t.type)) {
        return [for (var g = 0; g <= t.maxInstance; g++) g];
      }
    }
    return const [];
  }

  /// The instance indexes of a block type. Static and dynamic blocks are dense
  /// (`0..maxInstance`); scripts are sparse, so their slots come from the Script service
  /// (CID 0 lists the loaded file ids, which equal the loaded slots).
  Future<List<int>?> enumerateInstanceIds(
    int blockType, {
    List<int>? scriptSlots,
  }) async {
    if (isScriptType(blockType)) return scriptSlots ?? const [];
    final types = await enumerateBlockTypes();
    if (types == null) return null;
    for (final t in types) {
      if (t.type == blockType) {
        return [for (var i = 0; i <= t.maxInstance; i++) i];
      }
    }
    return const [];
  }

  /// The block instance's fields and keys (CID 0, packed `(type << 6) | instance`), as a
  /// stream of `Field&Key` words (field in the high byte, key in the low), ascending.
  ///
  /// The reply depends only on the type for static and System blocks (they share a schema),
  /// so those are cached; dynamic blocks and loaded scripts are per instance.
  final Map<int, List<int>> _fieldKeysCache = {};

  Future<List<int>?> enumerateFieldKeys(int blockType, int instance) async {
    final typeInvariant =
        !isDynamicType(blockType) &&
        !isScriptType(blockType) &&
        blockType !=
            systemBlockTypeValue; // the System block's list is fixed too, but it is one instance
    if (typeInvariant && _fieldKeysCache.containsKey(blockType)) {
      return _fieldKeysCache[blockType];
    }
    final packed = ((blockType & 0x3FF) << 6) | (instance & 0x3F);
    final reply = await requestRead(
      RegisterCid.enumerateFields,
      payload: [packed & 0xFF, (packed >> 8) & 0xFF, 0, 0],
    );
    if (reply == null) return null;
    final words = _streamWords(reply);
    if (typeInvariant) _fieldKeysCache[blockType] = words;
    return words;
  }

  /// The distinct field indexes of an instance, in ascending order.
  Future<List<int>?> enumerateFieldIndexes(int blockType, int instance) async {
    final keys = await enumerateFieldKeys(blockType, instance);
    if (keys == null) return null;
    final fields = <int>[];
    for (final fk in keys) {
      final f = fk >> 8;
      if (fields.isEmpty || fields.last != f) fields.add(f);
    }
    return fields;
  }

  /// The keys present at `field` of an instance (key 0 when that field is not keyed).
  Future<List<int>?> enumerateKeys(
    int blockType,
    int instance,
    int field,
  ) async {
    final keys = await enumerateFieldKeys(blockType, instance);
    if (keys == null) return null;
    return [
      for (final fk in keys)
        if ((fk >> 8) == field) fk & 0xFF,
    ];
  }

  // ===== thin wrappers the call sites still use (the enumeration is two requests now) =====

  /// The keys present at (instance, field). An unkeyed field reports `[0]`, which is what the
  /// call sites defaulted to for the old "no keys" reply.
  Future<List<int>?> getBlockKeys(
    int blockType,
    int instance,
    int field,
  ) async => enumerateKeys(blockType, instance, field);

  /// The distinct field indexes of a dynamic block (addressed by its global index).
  Future<List<int>?> getDynamicFields(int global) async =>
      enumerateFieldIndexes(
        dynamicTypeForIndex(global),
        dynamicInstanceForIndex(global),
      );

  /// The keys present at (global, field) of a dynamic block.
  Future<List<int>?> getDynamicKeys(int global, int field) async =>
      enumerateKeys(
        dynamicTypeForIndex(global),
        dynamicInstanceForIndex(global),
        field,
      );

  /// Read block meta + name (CID 1).
  Future<({ValueInfo meta, String name})?> readBlockMeta(
    int blockType,
    int instance,
  ) async {
    // For block meta, we need type|inst|field=0xFF|key=0
    final payload = blockInfoBytes(blockType, instance, 0xFF, 0);
    final reply = await requestRead(RegisterCid.read, payload: payload);
    if (reply == null || reply.length < 8) return null;
    final meta = ValueInfo.fromBytes(reply, 4);
    final name = reply.length > 8 ? _blockName(reply.sublist(8)) : '';
    return (meta: meta, name: name);
  }

  /// Read field value (CID 1) for system block (type=0, inst=0). The struct fields (0, 3, 4, 5)
  /// are read whole at key 0 (the struct position never goes on the wire) and the member the
  /// key selects is sliced out; the scalar fields (1, 2, 6, 7) return as-is.
  Future<({ValueInfo meta, List<int> value})?> readField(
    int field,
    int key,
  ) async {
    final member = systemStructFields[field]?[key];
    final payload = blockInfoBytes(
      systemBlockTypeValue,
      0,
      field,
      member != null ? 0 : key,
    );
    final reply = await requestRead(RegisterCid.read, payload: payload);
    if (reply == null || reply.length < 8) return null;
    final meta = ValueInfo.fromBytes(reply, 4);
    var value = valueSlice(reply, meta.size);
    if (member != null) {
      final off = systemStructOffset(field, key) ?? 0;
      if (off + member.size <= value.length) {
        value = value.sublist(off, off + member.size);
      }
      return (
        meta: ValueInfo(
          type: member.type.value,
          size: member.size,
          flags: meta.flags,
          key: key,
        ),
        value: value,
      );
    }
    return (meta: meta, value: value);
  }

  /// Read field value (CID 1) for a specific block type and instance.
  Future<({ValueInfo meta, List<int> value})?> readBlockField(
    int blockType,
    int instance,
    int field,
    int key,
  ) async {
    final payload = blockInfoBytes(blockType, instance, field, key);
    final reply = await requestRead(RegisterCid.read, payload: payload);
    if (reply == null || reply.length < 8) return null;
    // The wire ValueInfo has no key, so the one we asked with goes back into the meta.
    final meta = ValueInfo.fromBytes(reply, 4, key);
    return (meta: meta, value: valueSlice(reply, meta.size));
  }

  /// Write field value (CID 2) for a specific block type and instance (static/dynamic blocks).
  /// Payload: BlockInfo (4) + ValueInfo (4) + value
  Future<List<int>?> writeBlockField(
    int blockType,
    int instance,
    int field,
    int key,
    ValueInfo meta,
    List<int> value,
  ) => _writeDynamicValue(
    blockInfoBytes(blockType, instance, field, key),
    meta,
    value,
  );

  /// Reads all blocks (static + dynamic) by enumerating types/instances.
  /// The System block (type 0, inst 0) is a virtual block not in the static registry.
  /// The banked dynamic range (0x3F0-0x3F3) is handled separately; a loaded script has no
  /// register block any more (the Scripts range 0x3F4-0x3F7 was removed, firmware t_0f9e4c89).
  Future<BlocksRead?> readBlocks() async {
    final types = await enumerateBlockTypes();
    if (types == null) return null;
    final blocks = <ReportedBlock>[];
    final unread = <int>{};

    // The addresses to read, in the order the blocks are shown in. The reads themselves go out
    // in batches (see [_readBlockMetas]): one round trip per block in sequence is what made the
    // register page - and with it the block/field descriptor list of the LED display's emote
    // blocks - take seconds to open over Bluetooth.
    final addresses = <({int type, int inst, String? name})>[
      // System block (type 0, inst 0): a virtual block not present in the static registry.
      (type: systemBlockTypeValue, inst: 0, name: 'System'),
    ];
    // The type list is the registry's first-seen order, which the static `.SV` layout depends
    // on - keep it, then append the dynamic memory the firmware omits. The type list carries every
    // static type *and* the dynamic memory when it has instances; a loaded script has no register
    // block at all (the Scripts range was removed, firmware t_0f9e4c89).
    for (final t in types) {
      if (t.type == systemBlockTypeValue) {
        continue; // the System block is added above
      }
      if (isDynamicType(t.type)) {
        // The banked range: iterate the global indices; a block's `inst` is its global index.
        for (var g = 0; g <= t.maxInstance; g++) {
          addresses.add((type: dynamicTypeForIndex(g), inst: g, name: null));
        }
        continue;
      }
      // Use the already-fetched type list; static instances are dense (0..maxInstance),
      // so no per-type re-enumeration is needed.
      for (var inst = 0; inst <= t.maxInstance; inst++) {
        addresses.add((type: t.type, inst: inst, name: null));
      }
    }
    // Loaded scripts are NOT addressed here: the Scripts range is gone from the register
    // (firmware card t_0f9e4c89), so a `Script.<slot>` meta read answers nothing and asking for it
    // would put every loaded slot into `unreadTypes` - which a page reads as "the block list did
    // not finish", not as "this device has no such block" (card t_537d3062).

    final metas = await _readBlockMetas(addresses);
    for (var i = 0; i < addresses.length; i++) {
      final a = addresses[i];
      final block = metas[i];
      if (block == null) {
        unread.add(a.type);
        continue;
      }
      // A dynamic block's name is the app's `.DN_<hex2>` file: the register no longer holds one
      // and this meta read answers an empty name slot (firmware card t_4d44fe39). A block whose
      // name file is absent or was written for another table revision stays nameless here, and a
      // view prints it by type + instance; `readDynamicBlockNames` is where the reason lives.
      var name = a.name ?? block.name;
      if (name.isEmpty && isDynamicType(a.type)) {
        final names = await readDynamicBlockNames(
          deviceId: deviceId,
          globalIndex: a.inst,
          storage: storageFor(deviceId),
        );
        name = names.names?.blockName ?? '';
        // A block created or renamed since the last Save All has no `.DT_`, so its name file
        // cannot be written yet: the app carries the name itself (`DynamicNameCache`) and shows
        // it until the save puts it beside the table.
        if (name.isEmpty) {
          name = DynamicNameCache.instance.blockName(deviceId, a.inst) ?? '';
        }
      }
      blocks.add((
        type: a.type,
        inst: a.inst,
        meta: block.meta,
        // The script slot is the global index; the dynamic bank's `inst` is the global index
        // too, while its block type is derived from it.
        name: name,
      ));
    }
    return (blocks: blocks, unreadTypes: unread);
  }

  /// How many block-meta reads are in flight at once. The core dispatches one frame at a time,
  /// so a large batch buys nothing but its receive queue (12 deep) is the limit worth staying
  /// under.
  static const int blockReadBatch = 8;

  /// Reads the meta of every address, in batches, keeping the input order in the result.
  Future<List<({ValueInfo meta, String name})?>> _readBlockMetas(
    List<({int type, int inst, String? name})> addresses,
  ) async {
    final out = List<({ValueInfo meta, String name})?>.filled(
      addresses.length,
      null,
    );
    for (var start = 0; start < addresses.length; start += blockReadBatch) {
      final end = (start + blockReadBatch).clamp(0, addresses.length);
      final batch = [
        for (var i = start; i < end; i++)
          readBlockMeta(addresses[i].type, addresses[i].inst),
      ];
      final results = await Future.wait(batch);
      for (var i = 0; i < results.length; i++) {
        out[start + i] = results[i];
      }
    }
    return out;
  }

  /// The persistent fields of each static block type, read from the device (CID 1 field list
  /// + CID 2 per-field ValueInfo). The `.SV` layout is recomputed from these sizes + the
  /// 32-bit alignment rule, so the app does not mirror the firmware's compile-time table.
  Future<StaticFieldLayout> readStaticFieldLayout() async {
    final out = <int, List<({int field, int size, int type})>>{};
    final types = await enumerateBlockTypes();
    if (types == null) return out;
    for (final t in types) {
      if (t.type == systemBlockTypeValue ||
          isDynamicType(t.type) ||
          isScriptType(t.type)) {
        continue;
      }
      final fields = await enumerateFieldIndexes(t.type, 0) ?? const <int>[];
      if (fields.isEmpty) continue;
      // The per-field ValueInfo reads are independent, so they are batched like the block
      // metas: this layout is what a `.SV` view and the register page's backup view wait on.
      final reads = <({ValueInfo meta, List<int> value})?>[];
      for (var start = 0; start < fields.length; start += blockReadBatch) {
        final end = (start + blockReadBatch).clamp(0, fields.length);
        reads.addAll(
          await Future.wait([
            for (var i = start; i < end; i++)
              readBlockField(t.type, 0, fields[i], 0),
          ]),
        );
      }
      final list = <({int field, int size, int type})>[];
      for (var i = 0; i < fields.length; i++) {
        final r = i < reads.length ? reads[i] : null;
        if (r == null || !r.meta.persistent) continue;
        list.add((field: fields[i], size: r.meta.size, type: r.meta.type));
      }
      if (list.isNotEmpty) out[t.type] = list;
    }
    return out;
  }

  // ===========================================================================
  // Dynamic (and keyed) memory - fully part of the Register service
  // (Docs/Services/Register.md "Dynamic blocks", CIDs 0x10-0x13).
  // ===========================================================================

  // A dynamic block is addressed by its global index (0..255); the bank type is derived.
  static Uint8List _dynBi(int global, int field, [int key = 0]) =>
      blockInfoBytes(
        dynamicTypeForIndex(global),
        dynamicInstanceForIndex(global),
        field,
        key,
      );

  /// Reads the dynamic block list (CID 0 Enum 1 for instances). None/Deleted
  /// blocks are hidden, but their index stays RESERVED: a delete tombstones the
  /// slot and no save compacts it (`DynamicSaveAll`: "positions in the registry
  /// are never touched"), so the bank enumeration keeps reporting `BlockCount - 1`
  /// after the Save All that frees the block's three files. The next create reuses
  /// that slot - the append path stops at the highest live block + 1, and the
  /// firmware fills a tombstone in place. Only a boot clears a trailing reservation:
  /// `LoadAllBackups` recalls against a registry whose `BlockCount` starts at 0, so the list is
  /// rebuilt from the `.DT_` files that exist. A runtime Recall All only tombstones
  /// (`DynamicRecallAll` never shrinks `BlockCount`).
  Future<List<DynBlock>?> readDynamicBlocks() async {
    final indices = await enumerateDynamicIndices();
    if (indices == null) return null;
    final blocks = <DynBlock>[];
    for (final i in indices) {
      final block = await readDynamicBlockMeta(i);
      if (block != null &&
          block.blockType != BlockType.deleted &&
          block.blockType != BlockType.none) {
        blocks.add(block);
      }
    }
    return blocks;
  }

  /// Reads one dynamic block's meta + name. The meta (type + field count) comes from the basic
  /// Read at field `0xFF`; the NAME comes from the block's own `.DN_<hex2>` file
  /// (`dynamic_names.dart`), which is the app's file - the register no longer holds a name and
  /// answers an empty name slot (firmware card t_4d44fe39). That one read also yields the ROWS'
  /// names ([DynBlock.nameOf]), which is why a name file is read here and not only for the block
  /// title. A block whose name file is absent, or was written for another revision of its table,
  /// reads as '' here and is addressed by number; [DynBlock.namesFault] says why, and
  /// `withName: false` skips the name file when only [DynBlock.meta] is needed.
  Future<DynBlock?> readDynamicBlockMeta(
    int block, {
    bool withName = true,
  }) async {
    final reply = await requestRead(
      RegisterCid.read,
      payload: _dynBi(block, 0xFF),
    );
    if (reply == null || reply.length < 8) return null;
    final meta = ValueInfo.fromBytes(reply, 4);

    var name = '';
    DynamicBlockNames? names;
    String? namesFault;
    if (withName) {
      final read = await readDynamicNameFile(block);
      names = read.names;
      namesFault = read.fault;
      name = read.names?.blockName ?? '';
    }
    return DynBlock(
      index: block,
      meta: meta,
      name: name,
      names: names,
      namesFault: namesFault,
    );
  }

  /// Reads one dynamic block's `.DN_<hex2>` name file against the table that is on the device
  /// now - the block's name and one name per table entry, or the reason they cannot be applied.
  ///
  /// The read is [readDynamicBlockNames] itself: the same decode and the same table-hash check a
  /// restore's name write uses, so a name shown on a screen and a name compiled into a script can
  /// never come from two readings of the same file.
  Future<DynamicNameRead> readDynamicNameFile(int globalIndex) =>
      readDynamicBlockNames(
        deviceId: deviceId,
        globalIndex: globalIndex,
        storage: storageFor(deviceId),
      );

  /// Reads one dynamic entry's current value (CID 1) at (field, key).
  Future<DynField?> readDynamicField(
    DynBlock block,
    int field, [
    int key = 0,
  ]) async {
    final reply = await requestRead(
      RegisterCid.read,
      payload: _dynBi(block.index, field, key),
    );
    if (reply == null || reply.length < 8) return null;
    final meta = ValueInfo.fromBytes(reply, 4, key);
    return DynField(
      index: field,
      meta: meta,
      value: valueSlice(reply, meta.size),
    );
  }

  /// Writes a dynamic entry (CID 2). Writing type Deleted marks it for deletion.
  Future<List<int>?> writeDynamicField(
    DynBlock block,
    DynField field,
    List<int> newValue, {
    DataType? newType,
    int? key,
  }) async {
    final meta = ValueInfo(
      type: newType != null ? newType.value : field.meta.type,
      flags: field.meta.flags,
      key: key ?? field.meta.key,
      size: newValue.length,
    );
    return _writeDynamicValue(
      _dynBi(block.index, field.index, key ?? field.meta.key),
      meta,
      newValue,
    );
  }

  /// Writes one (field, key) entry (CID 2), creating/updating it in the sorted table.
  /// Writing DataType.none deletes the entry (docs: "Setting the type to None deletes").
  Future<List<int>?> writeDynamicEntry(
    DynBlock block,
    int field,
    int key,
    ValueInfo meta,
    List<int> value,
  ) async {
    final sized = ValueInfo(
      type: meta.type,
      flags: meta.flags,
      key: key,
      size: value.length,
    );
    return _writeDynamicValue(_dynBi(block.index, field, key), sized, value);
  }

  /// Creates a new dynamic block (CID 0x10). Returns the assigned global index (0..255).
  /// When [index] is null the block is APPENDED right after the last live block (never
  /// at position 0, and ignoring trailing tombstones).
  ///
  /// The payload is the block's index and NOTHING else: the firmware reads `Create Dynamic` as
  /// index-only (firmware card t_4d44fe39) and a block carries no name. [name] is the app's -
  /// it is held in [DynamicNameCache] until a Save All writes the block's `.DT_`, and the
  /// `writeDynamicBlockNames` call that follows a save puts it in `.DN_<hex2>`. There is no
  /// register write that could carry it.
  Future<int?> createDynamicBlock(String name, {int? index}) async {
    var target = index;
    if (target == null) {
      // Append = one past the highest LIVE block (tombstones are skipped).
      final indices = await enumerateDynamicIndices() ?? const [];
      var maxLive = -1;
      for (final i in indices) {
        final m = await readDynamicBlockMeta(i, withName: false);
        if (m != null && m.meta.type != BlockType.none.value) maxLive = i;
      }
      target = maxLive + 1;
    }
    final ok = await _requestOk(
      DynamicCid.create,
      timeout: const Duration(seconds: 5),
      payload: [target & 0xFF, (target >> 8) & 0xFF],
    );
    if (!ok) return null;
    DynamicNameCache.instance.rememberBlock(deviceId, target, name);
    invalidateBlockTypes();
    // The device no longer echoes the BlockIndex; the host already picked the target.
    return target;
  }

  /// Renames a dynamic block. There is no register command for this any more: `Set Name` (CID
  /// 0x13) was retired with the name field (firmware card t_4d44fe39), so a rename is a write of
  /// the block's `.DN_<hex2>` file - and a rename is exactly what that file is for.
  ///
  /// The name file is written for the table that is on the device NOW, whose hash it carries, so
  /// it can never be applied to another revision. A block created since the last Save All has no
  /// `.DT_` yet (Save All is what writes it): the name is then held in [DynamicNameCache] and
  /// written beside the table at the next save, and this returns true - the app carries the name
  /// either way. [type] is a legacy argument the command never carried; it is ignored.
  Future<bool> writeDynamicBlockMeta(
    DynBlock block,
    String name,
    BlockType? type,
  ) async {
    DynamicNameCache.instance.rememberBlock(deviceId, block.index, name);
    final write = await writeDynamicBlockNames(
      deviceId: deviceId,
      globalIndex: block.index,
      blockName: name,
      entryNames: DynamicNameCache.instance.entryNames(deviceId, block.index),
      storage: storageFor(deviceId),
    );
    block.name = name;
    return write.written || write.held;
  }

  /// Appends an entry to a dynamic block (CID 2), or fills the slot at `index`
  /// when given (a None placeholder keeps indexes stable).
  Future<List<int>?> appendDynamicEntry(
    DynBlock block,
    ValueInfo meta,
    List<int> value, {
    int? index,
  }) async {
    final sizedMeta = ValueInfo(
      type: meta.type,
      flags: meta.flags,
      key: meta.key,
      size: value.length,
    );
    final fieldIdx = index ?? block.fieldCount;
    return _writeDynamicValue(
      _dynBi(block.index, fieldIdx),
      sizedMeta,
      value,
      timeout: const Duration(seconds: 4),
    );
  }

  /// Creates a field's key-0 dictionary MARKER (CID 3): an EMPTY write whose type is that field's
  /// dictionary (`Geometry`, `Texture` or `UnknownKeyed`), which the firmware stores as a size-0 row.
  ///
  /// This is the only way a field APPENDED to a block can be told apart by the renderer: a part's
  /// kind comes from the type on its field's key-0 marker and from nowhere else
  /// (`Blocks/Vysi1Render.h`), so a field with value keys but no key-0 row is classified as nothing
  /// and never paints. The firmware accepts exactly this shape (`ValueMarkerCreatable` in
  /// `Core/Functions/MemoryTypes.h`: an empty write of a dictionary type creates the row at Size 0
  /// and keeps the declared type) and treats a re-send over an existing marker as a no-op success,
  /// so a restore that repeats it is idempotent. Every OTHER empty write is refused, and so is one
  /// over a row that already holds bytes - which this client cannot see, so a caller must not use it
  /// to overwrite a value row ([writeDynamicEntry] still refuses every empty write).
  Future<List<int>?> createDictionaryMarker(
    DynBlock block,
    int field,
    int key,
    ValueInfo meta,
  ) => _writeDynamicValue(
    _dynBi(block.index, field, key),
    ValueInfo(type: meta.type, flags: meta.flags, key: key, size: 0),
    const [],
    markerCreate: true,
  );

  /// True when [entries] hold a row with NO value of its own: a keyed dictionary's MARKER
  /// (`Geometry`/`Texture` at key 0 - see `Blocks/Render.h`) or any other zero-length row.
  ///
  /// The one rule behind both the write guard ([_writeDynamicValue]) and the reorder refusals: a
  /// zero-length row is structure the device owns, and no ordinary host write (a value, a moved
  /// address) can carry one across a rebuild - only a marker CREATE can make one
  /// ([createDictionaryMarker]).
  static bool _holdsMarkers(
    Iterable<({int field, int key, ValueInfo meta, List<int> value})> entries,
  ) =>
      entries.any((e) => e.value.isEmpty && e.meta.type != DataType.none.value);

  Future<List<int>?> _writeDynamicValue(
    Uint8List bi,
    ValueInfo meta,
    List<int> value, {
    Duration? timeout,
    bool markerCreate = false,
  }) async {
    // A write carrying NO value bytes is not a value. Storing one would set the row's Size to 0, and
    // a size-0 row resolves to no data - every later write to that address is dropped until a write
    // that carries a size comes along. A refused write answers FLAG_FAIL with no payload, so a caller
    // can only ever report "FAIL". The app spent 18 of those per restore on the eye blocks' dictionary
    // MARKERS, which have no value by design (`Blocks/Render.h`: key 0 "has no value of its own";
    // `Docs/Data Formats.md` "Dictionaries": "a length of 0 ... which makes it a marker").
    //
    // TWO requests are the exception, both meaning something:
    //  - a DELETE travels as type None, which the firmware handles before the length gate;
    //  - a dictionary MARKER's CREATE ([createDictionaryMarker]) is an empty write of a dictionary
    //    type, which the firmware stores as the size-0 row the renderer classifies a part by
    //    (`ValueMarkerCreatable`). It refuses every other type, and it refuses to empty a row that
    //    already holds bytes - which this client cannot see, so the flag is passed explicitly by the
    //    one caller that knows the address carries no value.
    if (value.isEmpty && meta.type != DataType.none.value) {
      final markerType = isDictionaryMarkerType(DataType.fromValue(meta.type));
      if (!markerCreate || !markerType) {
        trace.notSent(
          deviceId,
          service: ServiceType.register,
          cid: RegisterCid.write,
          detail: markerCreate
              ? 'a write with no value bytes only creates a dictionary marker: '
                    'type ${meta.type} is not one, and the firmware refuses it'
              : 'a write with no value bytes is not a value: storing it would '
                    'set the row\'s size to 0 and every later write to it would '
                    'be refused',
        );
        return null;
      }
    }
    // Asked WITH the packet flags on purpose: a register write answers FAIL - and carries no payload
    // at all when it does (`RespondStatus(Frame, false)` in the firmware) - so the flag is the only
    // place the refusal is visible. `request` is this same call minus the flags, so nothing about the
    // accepted path changes; what changes is that a refused write can say so (see [RequestTrace]).
    final response = await requestWithFlags(
      RegisterCid.write,
      payload: [...bi, ...meta.toBytes(), ...value],
      timeout: timeout ?? const Duration(seconds: 4),
    );
    // No link or no reply: the request layer has already recorded which.
    if (response == null) return null;
    final reply = response.payload;
    // The device refused it, and the flag - recorded on the trace - is its answer.
    if (response.fail) return null;
    if (reply.length < 8) {
      // The device echoes the ValueInfo of an accepted write, so an answer with no usable ValueInfo
      // is a refusal the flag did not mark.
      trace.unusable(
        deviceId,
        service: ServiceType.register,
        cid: RegisterCid.write,
        payload: reply,
        detail:
            'an accepted write echoes the ValueInfo; this reply has '
            '${reply.length} byte(s)',
      );
      return null;
    }
    final echoMeta = ValueInfo.fromBytes(reply, 4);
    return valueSlice(reply, echoMeta.size);
  }

  /// Sets the Read-only / Persistent flags of one (field, key) entry in place,
  /// preserving its type and value.
  Future<List<int>?> setDynamicEntryFlags(
    DynBlock block,
    int field,
    int key, {
    bool? readOnly,
    bool? persistent,
  }) async {
    final e = await readDynamicField(block, field, key);
    if (e == null) return null;
    final curRO = (e.meta.flags & ValueFlags.readOnly) != 0;
    final curPer = (e.meta.flags & ValueFlags.persistent) != 0;
    final newRO = readOnly ?? curRO;
    final newPer = persistent ?? curPer;
    if (newRO == curRO && newPer == curPer) return e.value;
    final nf =
        (e.meta.flags & ~(ValueFlags.readOnly | ValueFlags.persistent)) |
        (newRO ? ValueFlags.readOnly : 0) |
        (newPer ? ValueFlags.persistent : 0);
    return writeDynamicEntry(
      block,
      field,
      key,
      ValueInfo(type: e.meta.type, flags: nf, key: key, size: e.value.length),
      e.value,
    );
  }

  /// Deletes a dynamic block (tombstone), a field, or a (field, key) entry.
  ///
  /// The whole block goes through the Dynamic Delete command, whose request is the global
  /// `Index (uint16)` (Docs/Services/Register.md "Dynamic commands"). Entry/field deletion
  /// is the basic Write with type None, the documented way to delete here.
  Future<bool> deleteDynamic({required int block, int? field, int? key}) async {
    if (field == null) {
      // The command reports success through the packet SUCCESS flag, not a payload byte.
      final ok = await _requestOk(
        DynamicCid.delete,
        payload: [block & 0xFF, (block >> 8) & 0xFF],
      );
      if (ok) {
        invalidateBlockTypes();
        // The block's names belong to it and go with it. The firmware also removes all three
        // files on the save that frees the slot; doing it here means a tombstoned block never
        // leaves a name file naming nothing, and it is idempotent.
        await deleteDynamicBlockNames(
          deviceId: deviceId,
          globalIndex: block,
          storage: storageFor(deviceId),
        );
      }
      return ok;
    }
    final dyn = DynBlock(
      index: block,
      meta: ValueInfo(type: dynamicTypeForIndex(block)),
      name: '',
    );
    if (key != null) {
      final e = await readDynamicField(dyn, field, key);
      if (e == null) return false;
      return await writeDynamicField(
            dyn,
            e,
            const [],
            newType: DataType.none,
            key: key,
          ) !=
          null;
    }
    // Delete every key at the field (nothing to delete is a success).
    var ok = true;
    for (final k in await getDynamicKeys(block, field) ?? const <int>[]) {
      final e = await readDynamicField(dyn, field, k);
      if (e == null ||
          await writeDynamicField(
                dyn,
                e,
                const [],
                newType: DataType.none,
                key: k,
              ) ==
              null) {
        ok = false;
      }
    }
    return ok;
  }

  /// Reorders the live dynamic blocks to [newOrder] (the desired order of the live
  /// block indexes) using position ops: reads every block's content, tombstones all
  /// dynamic positions, then recreates them at positions 0..L-1 in the new order
  /// (tombstone slots are filled; leftover tombstones stay at the end).
  ///
  /// Refuses (returns false) when any block holds a row with no value of its own - a keyed
  /// dictionary's MARKER, `Geometry`/`Texture` at key 0. Tombstoning and recreating the block
  /// destroys such a row and no write can put it back: the firmware refuses every write with no
  /// value bytes, so the display would silently stop reading that field as a dictionary. A refusal
  /// is the honest answer; a reorder that quietly loses the structure is not.
  Future<bool> reorderDynamicBlocks(List<int> newOrder) async {
    final live =
        <
          ({
            String name,
            BlockType type,
            List<({int field, int key, ValueInfo meta, List<int> value})>
            entries,
          })
        >[];
    for (final i in newOrder) {
      final meta = await readDynamicBlockMeta(i);
      if (meta == null || meta.meta.type == BlockType.none.value) continue;
      final entries =
          <({int field, int key, ValueInfo meta, List<int> value})>[];
      final block = DynBlock(index: i, meta: meta.meta, name: meta.name);
      for (final f in await getDynamicFields(i) ?? <int>[]) {
        for (final k in await getDynamicKeys(i, f) ?? <int>[0]) {
          final e = await readDynamicField(block, f, k);
          if (e != null) {
            entries.add((field: f, key: k, meta: e.meta, value: e.value));
          }
        }
      }
      live.add((name: meta.name, type: meta.meta.blockType, entries: entries));
    }
    // A marker row cannot survive a rebuild (see the doc comment), so nothing is tombstoned yet.
    if (live.any((b) => _holdsMarkers(b.entries))) {
      trace.notSent(
        deviceId,
        service: ServiceType.register,
        cid: DynamicCid.create,
        detail:
            'the reorder would rebuild a block that holds rows with no value '
            '(dictionary markers), and they cannot be written back',
      );
      return false;
    }
    final count = (await enumerateDynamicIndices())?.length ?? 0;
    for (var i = 0; i < count; i++) {
      await deleteDynamic(block: i);
    }
    for (var pos = 0; pos < live.length; pos++) {
      final entry = live[pos];
      final idx = await createDynamicBlock(entry.name, index: pos);
      if (idx == null) return false;
      final b = DynBlock(
        index: pos,
        meta: ValueInfo(
          type: dynamicTypeForIndex(pos),
          size: entry.entries.length,
        ),
        name: entry.name,
      );
      for (final e in entry.entries) {
        final ok = await writeDynamicEntry(b, e.field, e.key, e.meta, e.value);
        if (ok == null) return false;
      }
    }
    return true;
  }

  /// Reorders a block's FIELDS: [newOrder] is the desired field order (old field
  /// indexes). Reads every entry, deletes all fields, then rewrites each entry under
  /// the remapped field index (position in newOrder).
  ///
  /// Refuses when the block holds a marker row (`Geometry`/`Texture` at key 0): deleting the
  /// fields destroys it and a zero-length write cannot recreate it (see [reorderDynamicBlocks]).
  Future<bool> reorderDynamicFields(DynBlock block, List<int> newOrder) async {
    final all = <({int field, int key, ValueInfo meta, List<int> value})>[];
    for (final f in await getDynamicFields(block.index) ?? <int>[]) {
      for (final k in await getDynamicKeys(block.index, f) ?? <int>[0]) {
        final e = await readDynamicField(block, f, k);
        if (e != null) {
          all.add((field: f, key: k, meta: e.meta, value: e.value));
        }
      }
    }
    if (_holdsMarkers(all)) {
      trace.notSent(
        deviceId,
        service: ServiceType.register,
        cid: DynamicCid.create,
        detail:
            'the reorder would rebuild a field that holds rows with no value '
            '(dictionary markers), and they cannot be written back',
      );
      return false;
    }
    for (final f in await getDynamicFields(block.index) ?? <int>[]) {
      await deleteDynamic(block: block.index, field: f);
    }
    for (var pos = 0; pos < newOrder.length; pos++) {
      final oldField = newOrder[pos];
      for (final e in all.where((e) => e.field == oldField)) {
        final ok = await writeDynamicEntry(block, pos, e.key, e.meta, e.value);
        if (ok == null) return false;
      }
    }
    return true;
  }

  /// Moves the live block at [fromIndex] to [toIndex] (registry positions), shifting
  /// the others. Returns false when either position is invalid.
  Future<bool> moveDynamicBlockTo(int fromIndex, int toIndex) async {
    if (fromIndex == toIndex) return true;
    final indices = await enumerateDynamicIndices() ?? const [];
    final live = <int>[];
    for (final i in indices) {
      final m = await readDynamicBlockMeta(i, withName: false);
      if (m != null && m.meta.type != BlockType.none.value) live.add(i);
    }
    if (!live.contains(fromIndex) || toIndex < 0 || toIndex > live.length) {
      return false;
    }
    live.remove(fromIndex);
    live.insert(toIndex, fromIndex);
    return reorderDynamicBlocks(live);
  }

  /// Re-numbers a field from [oldField] to [newField] (rewrites every entry at the new
  /// index and removes the old). Returns false when newField collides, and when the field holds a
  /// marker row - a zero-length row cannot be rewritten, so re-numbering it would drop it (see
  /// [reorderDynamicBlocks]).
  Future<bool> setDynamicFieldIndex(
    DynBlock block,
    int oldField,
    int newField,
  ) async {
    if (oldField == newField) return true;
    final existing = await getDynamicFields(block.index) ?? <int>[];
    if (existing.contains(newField)) return false;
    final all = <({int field, int key, ValueInfo meta, List<int> value})>[];
    for (final k in await getDynamicKeys(block.index, oldField) ?? <int>[]) {
      final e = await readDynamicField(block, oldField, k);
      if (e != null) {
        all.add((field: oldField, key: k, meta: e.meta, value: e.value));
      }
    }
    if (_holdsMarkers(all)) {
      trace.notSent(
        deviceId,
        service: ServiceType.register,
        cid: DynamicCid.create,
        detail:
            'the field holds a row with no value (a dictionary marker), which '
            'cannot be written under the new index',
      );
      return false;
    }
    for (final e in all) {
      if (await writeDynamicEntry(block, newField, e.key, e.meta, e.value) ==
          null) {
        return false;
      }
    }
    for (final k in await getDynamicKeys(block.index, oldField) ?? <int>[]) {
      await deleteDynamic(block: block.index, field: oldField, key: k);
    }
    return true;
  }

  /// Saves the whole device to its backup (CID 5 "Save All"): the System block's persistent
  /// fields, every static block, and every dynamic block's .DT_/.DV_ files. Per
  /// Docs/Services/Register.md the command carries no BlockInfo; a single field is saved by
  /// rewriting the backup file the app holds (`device_backup.dart` `svSaveField`/`dvSaveField`)
  /// and writing it back, which is the register page's path.
  ///
  /// Once the device confirms, the app's half of a dynamic block is written too: **Save All is
  /// the only thing that writes a `.DT_`**, so the table a name file must be a statement about
  /// exists only now. [saveDynamicNames] writes one `.DN_<hex2>` per live dynamic block from the
  /// table just written, and its notes come back in [lastNameNotes].
  Future<bool> saveAll({Duration timeout = const Duration(seconds: 25)}) async {
    // Writing every dynamic block runs the 64-slot orphan cleanup (flash page erases), which
    // can exceed the default request timeout.
    final ok = await _requestOk(
      RegisterCid.saveAll,
      payload: const [],
      timeout: timeout,
    );
    if (ok) await saveDynamicNames();
    return ok;
  }

  /// The notes [saveDynamicNames] produced in the last [saveAll] (empty when every name file was
  /// written): one sentence per block whose name could not be written, each naming the file.
  List<String> lastNameNotes = const [];

  /// Writes every live dynamic block's `.DN_<hex2>` for the table Save All has just written.
  ///
  /// The names come from [DynamicNameCache] (what the app was told at create/rename, or what a
  /// restore is applying), falling back to the file already on the device for rows the cache does
  /// not name - so saving never blanks a name nobody changed. A block with no name anywhere is
  /// left alone: there is nothing to say, and writing an all-blank file would cost the file table
  /// two records for it.
  ///
  /// Never throws and never fails the save: the table is already on the device, and a missing
  /// name file is a label the app can print by number.
  Future<void> saveDynamicNames() async {
    final notes = <String>[];
    try {
      final indices = await enumerateDynamicIndices();
      if (indices == null) {
        lastNameNotes = const [
          'the dynamic block list could not be read after Save All, so no name '
          'file was written',
        ];
        return;
      }
      final cache = DynamicNameCache.instance;
      for (final i in indices) {
        final meta = await readDynamicBlockMeta(i, withName: false);
        if (meta == null ||
            meta.meta.type == BlockType.none.value ||
            meta.meta.type == BlockType.deleted.value) {
          continue;
        }
        final existing = await readDynamicBlockNames(
          deviceId: deviceId,
          globalIndex: i,
          storage: storageFor(deviceId),
        );
        final blockName = cache.blockName(deviceId, i);
        final entryNames = cache.entryNames(deviceId, i);
        final name = blockName ?? existing.names?.blockName ?? '';
        if (name.isEmpty && entryNames.isEmpty && !existing.named) continue;
        final write = await writeDynamicBlockNames(
          deviceId: deviceId,
          globalIndex: i,
          blockName: name,
          entryNames: entryNames,
          storage: storageFor(deviceId),
        );
        if (!write.written && !write.held) {
          notes.add('${dynamicNamesFileName(i)}: ${write.detail}');
        }
      }
    } catch (error) {
      notes.add('the name files could not be written: $error');
    }
    lastNameNotes = List<String>.unmodifiable(notes);
  }

  /// Recalls the whole device from its backup (CID 4 "Recall All"), the counterpart of
  /// [saveAll]. Partial recall is the app's job (register writes of the stored values).
  Future<bool> recallAll() async {
    return _requestOk(
      RegisterCid.recallAll,
      payload: const [],
      timeout: const Duration(seconds: 25),
    );
  }
}
