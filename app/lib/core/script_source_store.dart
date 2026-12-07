/// The app's own record of a script's SOURCE, keyed by device identity + file name, so a script
/// the app wrote can be reopened for editing.
///
/// `Docs/Services/Script.md` (Model) says a script's "types exist only in the app's metadata", and
/// the description block's section says the block's hash "covers the file's bytes from offset 0
/// through the last binding record, so a body edited outside the app no longer matches the
/// metadata the app holds". The block's payload fields are still OPEN in that doc, and the
/// constraint on this card is app-side persistence only, so the source lives here - beside the
/// app's other persisted settings, never on the device and never inside the compiled body.
///
/// What a record carries is the DOCUMENT and the facts outside it: the script's text
/// (`Docs/Services/Script Language.md:1` - the text is the whole definition), the slot it is
/// loaded into, its Properties words, and the Register links it declares by the names the text
/// writes. That is exactly the shape a setup archive's script entry carries ([BackupScript]), so
/// one reader serves both files - and a record is what the editor compiles, not a second model of
/// the program that could drift from the archive's. Beside it travels [ScriptSourceRecord.bodyHash]:
/// the body hash of the image the text produced, which is the only thing an archive does not
/// carry and the app cannot re-derive off the device.
///
/// A record is only ever used when [scriptBodyHash] of the bytes the device now holds equals the
/// hash recorded when the app wrote them. That is `Script.md`'s own invalidation rule: a body
/// changed outside the app, or a foreign body, no longer matches, and the editor refuses it by
/// kind ([ScriptSourceFaults.stale]) instead of showing a stale source that a later save would
/// recompile into a different script.
///
/// A file with NO record at all is not a stale source - it is a body this phone did not write.
/// [readOnlyScriptBody] decodes such a body and asks the reverse interpreter for its text
/// ([decompileScriptBody]): the editor shows that text read-only, or - when the interpreter
/// refuses - the refusal by name with [ScriptReadable]'s structural rendering as the labelled
/// fallback. A body whose parts genuinely do not decode is refused by
/// [ScriptDraft.fromStoredImage] by name instead: a v3 body is never half-read into an editable
/// draft, and a previous-generation body is decoded by the old parser and compiles to v3 on save.
///
/// A store written by the FIRST form (the editable draft: declarations, function table and lines)
/// still opens: [ScriptSourceStore.load] converts each such record ONCE to the document form
/// ([BackupScript.fromDocument], the same conversion the archive migration uses) and re-saves the
/// file in this form. A draft the language cannot state - a declared function table, a `wait`, a
/// raw call - has no text, so such a record becomes no record (logged) and its script falls back
/// to the read-only body view; there is never a second shape kept beside the text.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'backup_script.dart';
import 'diagnostics.dart';
import 'platform_caps.dart';
import 'script_decompiler.dart' show ScriptDecompile, decompileScriptBody;
import 'script_description.dart';
import 'script_disassembler.dart';
import 'script_draft.dart';
import 'script_file.dart';
import 'script_instructions.dart';
import 'script_readable.dart';
import 'types.dart';

/// The store file's own layout version: the document form.
///
/// A file written by a later version is not half-read: an unreadable record yields no record,
/// which falls back to the by-name refusal. [scriptSourceStoreLegacyVersion] is the previous
/// form, which [ScriptSourceStore.load] converts and rewrites.
const int scriptSourceStoreVersion = 2;

/// The store's first form: the editable draft (`bodyHash`, `functionName`, `properties` as a
/// word, the declaration lists, the function table and `lines`). Read once and never written.
const int scriptSourceStoreLegacyVersion = 1;

/// The stable names this store reports, in the same vocabulary as the compile's faults.
abstract final class ScriptSourceFaults {
  /// The stored body is not the one the record's source compiled to.
  static const stale = 'SCRIPT_SOURCE_STALE';

  /// A record whose text no longer hashes to the digest recorded beside it.
  static const textHash = ScriptArchiveFaults.textHash;
}

/// The identity a device's scripts are keyed by: its serial when the app has read one, otherwise
/// the bus address it is known by.
///
/// A serial is the device's own identity and survives an address change; the address is only the
/// fallback for a device whose System block has not been read yet, and it still keeps two devices'
/// scripts apart. Both forms are prefixed, so an address can never collide with a serial.
String scriptSourceDeviceKey({required int deviceId, String? serial}) {
  final s = (serial ?? '').trim().toUpperCase();
  return s.isEmpty ? 'id:${idToString(deviceId)}' : 'serial:$s';
}

/// One script's source as the app keeps it: the DOCUMENT (text plus the facts outside it) and the
/// body hash that proves the stored file is still the one this source compiled to.
///
/// [script] is the archive's own script entry ([BackupScript]) - `slot`, `function`, `properties`
/// words, `text`, `textSha256` and `links` - so a setup archive's record and the app's can be
/// read, compared and written by one reader. Only a text entry is a source: an archive's old
/// structured form is not, because keeping two shapes of one script is how they drift apart.
class ScriptSourceRecord {
  const ScriptSourceRecord({required this.bodyHash, required this.script});

  /// `scriptBodyHash` of the image the app wrote (`Script.md` "Description Block"): CRC-32 over
  /// the file's bytes from offset 0 through the last binding record.
  final int bodyHash;

  /// The script as a setup archive states it: the document plus the facts it cannot state.
  final BackupScript script;

  /// The document - the whole definition of the program.
  String get text => script.text!;

  /// The sha256 of [text]'s UTF-8 bytes, as recorded.
  String? get textSha256 => script.textSha256;

  /// The `SCR_XXX` file id / slot this source is loaded into, or -1 when the entry names none.
  ///
  /// It is the slot the header's Properties word carries (bits 8-15), which is what the compile
  /// reads: a source record has to reproduce the body it describes, so the slot it states is the
  /// one that body was compiled with. The FILE a record belongs to is the store key's own name,
  /// never this field - an app-compiled script may load on boot into a slot other than its file
  /// id, and a setup archive records the file id itself.
  int get slot => script.slot;

  String get functionName => script.functionName;

  /// The Properties words the entry carries ([scriptPropertyWords]); the slot is separate.
  List<String> get properties => script.properties;

  /// The header Properties word the compile takes: the words plus the slot in bits 8-15.
  int get propertiesWord => script.propertiesWord;

  /// The Register links the document declares, by the names it writes.
  List<BackupScriptLink> get links => script.links;

  /// Why this record's text is not the document it claims, in the app's `NAME: sentence` form, or
  /// null when it is intact.
  String? get textFaultText => script.textFaultText;

  /// The slot the compiled header carries, out of a Properties [word] (bits 8-15).
  ///
  /// This is the value a record stores: the compile reads the slot from here, so a record that
  /// stated any other one would recompile a different body.
  static int slotOfProperties(int word) =>
      (word >> ScriptProperties.slotShift) & 0xFF;

  /// The record of [text] as the app compiled it to [bodyHash].
  ///
  /// Null when [text] is not a document (empty), so a caller cannot keep a record that opens as
  /// nothing. The text is stored VERBATIM: it is what the compile read, and a re-save has to read
  /// the same bytes.
  static ScriptSourceRecord? fromText(
    String text, {
    required int bodyHash,
    int slot = -1,
    String functionName = '',
    int properties = 0,
    List<BackupScriptLink> links = const [],
  }) {
    if (text.trim().isEmpty) return null;
    return ScriptSourceRecord(
      bodyHash: bodyHash,
      script: BackupScript.fromText(
        slot,
        text,
        functionName: functionName,
        properties: scriptPropertiesOf(properties),
        // The slot lives in the Properties WORD, which `BackupScript.propertiesWord` rebuilds
        // from the entry's own slot; the words are what the entry states.
        links: links,
      ),
    );
  }

  /// The record of the archive's own entry, when that entry states a document.
  static ScriptSourceRecord? fromArchive(
    BackupScript entry, {
    required int bodyHash,
  }) {
    if (entry.text == null || entry.textFault != null) return null;
    return ScriptSourceRecord(bodyHash: bodyHash, script: entry);
  }

  /// The record of [draft], when the language can state it as a document.
  ///
  /// The conversion is [BackupScript.fromDocument], the same one a capture and the archive
  /// migration use: a draft with a function table, a `wait` or a raw call has no text and answers
  /// null rather than a source that would compile a different script.
  static ScriptSourceRecord? fromDraft(
    ScriptDraft draft, {
    required int bodyHash,
    int slot = -1,
  }) {
    final entry = BackupScript.fromDocument(slot, draft);
    if (entry.text == null) return null;
    return ScriptSourceRecord(bodyHash: bodyHash, script: entry);
  }

  /// The store's own JSON: the archive's entry, flattened, plus the body hash.
  Map<String, Object?> toJson() => {'bodyHash': bodyHash, ...script.toJson()};

  /// The record [json] carries, or null when it cannot be read exactly.
  ///
  /// Read whole or not at all, like the description block's payload: a record this store cannot
  /// decode yields NO source, so the caller falls back to the read-only body view instead of
  /// opening a document that is half the file. A record whose text no longer hashes to the digest
  /// beside it is not read either ([ScriptSourceFaults.textHash] is the entry it would name).
  static ScriptSourceRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    final bodyHash = json['bodyHash'];
    if (bodyHash is! int) return null;
    final entry = BackupScript.fromJson(Map<String, dynamic>.from(json));
    if (entry.text == null || entry.textFault != null) return null;
    return ScriptSourceRecord(bodyHash: bodyHash, script: entry);
  }
}

/// The app's persisted script sources, one file for every device the app has written to.
///
/// The location follows the app's other settings (`settings.dart`): the user's config directory
/// on desktop, the process's private temp directory on mobile, RAM only when neither exists. A
/// corrupt file is ignored rather than fatal - every entry simply falls back to the by-name
/// refusal.
class ScriptSourceStore {
  ScriptSourceStore({File? file}) : _file = file ?? scriptSourceStoreFile();

  /// The app's one store. A test builds its own with an explicit [file].
  static final ScriptSourceStore instance = ScriptSourceStore();

  final File? _file;
  final Map<String, ScriptSourceRecord> _records = {};
  bool _loaded = false;

  /// How many records the last [load] converted from [scriptSourceStoreLegacyVersion]. The file
  /// is rewritten in this form when it is non-zero, so the old shape is never kept.
  int get convertedFromLegacy => _converted;
  int _converted = 0;

  /// Reads the store from disk. Idempotent: [lookup], [put] and [remove] load on first use, so a
  /// caller can never write over entries it has not read.
  ///
  /// A file in the previous form is converted once ([_legacyRecord]) and written back in this one.
  /// A legacy record the language cannot state as a document is dropped, with a log line naming
  /// it: the store keeps one shape, and that script's body stays readable through the read-only
  /// body view.
  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    _loaded = true;
    _records.clear();
    _converted = 0;
    final file = _file;
    if (file == null || !file.existsSync()) return;
    try {
      final data = jsonDecode(file.readAsStringSync());
      if (data is! Map) return;
      final sources = data['sources'];
      if (sources is! Map) return;
      final version = data['version'];
      if (version == scriptSourceStoreVersion) {
        for (final entry in sources.entries) {
          final key = entry.key;
          if (key is! String) continue;
          final record = ScriptSourceRecord.fromJson(entry.value);
          if (record != null) _records[key] = record;
        }
        return;
      }
      if (version == scriptSourceStoreLegacyVersion) {
        for (final entry in sources.entries) {
          final key = entry.key;
          if (key is! String) continue;
          final fileName = _fileNameOfKey(key);
          final record = fileName == null
              ? null
              : _legacyRecord(entry.value, fileName);
          if (record == null) {
            AppDiagnostics.log(
              'app',
              'the source this app kept for ${fileName ?? key} is the old draft form, and the '
                  'language cannot state it as a text: dropped. The body stays readable from '
                  'its image.',
            );
            continue;
          }
          _records[key] = record;
          _converted++;
        }
        // Converted ONCE: the file is rewritten in this form, so the old one is gone - including
        // when no record could be converted (a store holding only shapes the language cannot
        // state is left with no sources, not with the old ones it cannot read).
        await save();
      }
      // A version this store does not know is not half-read: no record means the read-only body.
    } catch (_) {
      // A corrupt store is ignored: no record means the by-name refusal, never half a draft.
      _records.clear();
    }
  }

  /// [device]'s saved source for [fileName], or null when the app never wrote one.
  ScriptSourceRecord? lookup(String device, String fileName) =>
      _records[_key(device, fileName)];

  /// The saved source for [fileName] of the body [image] is - the record whose `bodyHash` is that
  /// body's own hash, whoever it was filed under.
  ///
  /// The BODY is the key here, not the identity. A record is filed under whatever the app knew
  /// when it wrote it ([scriptSourceDeviceKey]): the serial once the Register's System block has
  /// answered, the bus address before that. Both name the same device - and the serial identity
  /// arrives a second or so after connecting, from a request that is still in flight when a script
  /// is opened, so a load that looked the record up by identity opened the first script of a
  /// session as a compiled body with no source and found the document on the second try.
  /// [scriptBodyHash] is the identity-free fact both the record and the bytes carry (it is the
  /// hash `Script.md` makes the description block's authority), so a load that has the bytes in
  /// hand asks by it and a record filed under either form answers. Nothing is guessed: a record
  /// whose hash is not this body's is not returned, so a stale source can still never open.
  ///
  /// [deviceKey], when given, is preferred over a matching record of another device: two devices
  /// can hold the same bytes under the same file name, and the document written by THIS one is the
  /// one to open.
  ScriptSourceRecord? lookupBody(
    String fileName, {
    required List<int> image,
    String? deviceKey,
  }) {
    final int hash;
    try {
      hash = scriptBodyHash(image);
    } on ScriptImageRefused {
      // A body that is not this generation's image carries no description block, so no record
      // describes it: a record is only written for a body the app compiled.
      return null;
    }
    final name = fileName.toUpperCase();
    final suffix = '|$name';
    final own = deviceKey == null ? null : _key(deviceKey, fileName);
    ScriptSourceRecord? any;
    for (final entry in _records.entries) {
      if (!entry.key.endsWith(suffix)) continue;
      if (entry.value.bodyHash != hash) continue;
      if (own != null && entry.key == own) return entry.value;
      any ??= entry.value;
    }
    return any;
  }

  /// Every source [device] has, keyed by the file name it describes (`SCR_010`).
  ///
  /// A writer map over a setup needs the OTHER scripts' texts, not one source by name: whether two
  /// scripts write one field is a fact about the set (`script_write_conflicts.dart`), and the texts
  /// are what the app keeps here. A record for another device is not this setup's and is not
  /// returned. A record this load could not decode is absent, exactly as [lookup] treats it.
  Map<String, ScriptSourceRecord> recordsFor(String device) {
    final prefix = '$device|';
    final out = <String, ScriptSourceRecord>{};
    for (final entry in _records.entries) {
      if (!entry.key.startsWith(prefix)) continue;
      final name = _fileNameOfKey(entry.key);
      if (name == null) continue;
      out[name.toUpperCase()] = entry.value;
    }
    return out;
  }

  /// Records [record] as the source [fileName] was written from on [device], and persists it.
  Future<void> put(
    String device,
    String fileName,
    ScriptSourceRecord record,
  ) async {
    await load();
    _records[_key(device, fileName)] = record;
    await save();
  }

  /// Drops [fileName]'s source on [device]: the file is gone, so the source describes nothing.
  Future<void> remove(String device, String fileName) async {
    await load();
    if (_records.remove(_key(device, fileName)) != null) await save();
  }

  /// Writes the whole store to [_file]. A store with nowhere to persist stays in RAM.
  Future<void> save() async {
    final file = _file;
    if (file == null) return;
    try {
      file.createSync(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'version': scriptSourceStoreVersion,
          'sources': {
            for (final entry in _records.entries)
              entry.key: entry.value.toJson(),
          },
        }),
      );
    } catch (_) {
      // A store that cannot be written keeps working for this run; nothing is corrupted.
    }
  }

  static String _key(String device, String fileName) =>
      '$device|${fileName.toUpperCase()}';

  /// The file name a stored key names (`device|SCR_010`), or null when it names none.
  static String? _fileNameOfKey(String key) {
    final at = key.lastIndexOf('|');
    if (at < 0 || at == key.length - 1) return null;
    return key.substring(at + 1);
  }

  /// The persisted location. Mirrors `settings.dart`: mobile has no HOME, so it uses the
  /// process's app-private temp directory; desktop keeps `~/.config/tamuapp` beside the settings.
  static File? scriptSourceStoreFile() {
    try {
      if (isMobile) {
        return File('${Directory.systemTemp.path}/script_sources.json');
      }
      final home =
          Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
      if (home == null || home.isEmpty) return null;
      return File('$home/.config/tamuapp/script_sources.json');
    } catch (_) {
      return null;
    }
  }
}

/// Reopens a stored `SCR_XXX` from the source the app kept for it.
///
/// * A record whose [ScriptSourceRecord.bodyHash] is [image]'s own body hash is the source the app
///   wrote this body from, and is returned - its [ScriptSourceRecord.text] is the document the
///   editor opens.
/// * A record that exists but does not match is refused by [fileName] under
///   [ScriptSourceFaults.stale]: the stored bytes are not what the app wrote, so the source is
///   stale and a save from it would silently replace the file with a different script. This covers
///   a body edited outside the app and a foreign body.
/// * No record means this phone did not write the body: null is the answer, and the caller shows
///   [readOnlyScriptBody] (read-only, structure and no save) or decodes a previous-generation file
///   with [ScriptDraft.fromStoredImage].
///
/// Throws [FormatException] naming [fileName] for the stale case, so the editor shows one kind of
/// load error.
ScriptSourceRecord? reopenStoredSource({
  required List<int> image,
  required String fileName,
  required ScriptSourceRecord? record,
}) {
  if (record == null) return null;
  final int bodyHash;
  try {
    bodyHash = scriptBodyHash(image);
  } on ScriptImageRefused {
    // The app wrote a v3 body under this name; these bytes are not one.
    throw FormatException(_stale(fileName, record.bodyHash, null));
  }
  if (bodyHash != record.bodyHash) {
    throw FormatException(_stale(fileName, record.bodyHash, bodyHash));
  }
  return record;
}

String _stale(String fileName, int recorded, int? actual) {
  final actualText = actual == null
      ? 'these bytes are not a v3 script image at all'
      : 'this file hashes to 0x${_hex8(actual)}';
  return '${ScriptSourceFaults.stale}: the source this app saved for $fileName no longer '
      'describes the stored file: the app recorded body hash 0x${_hex8(recorded)} when it wrote '
      'the file, but $actualText. The file was changed or written outside the app, so the editor '
      'will not open a stale source that a save would recompile over it. The file is still '
      'readable as bytecode from the Scripts page.';
}

String _hex8(int value) => value.toRadixString(16).padLeft(8, '0');

/// A stored script this phone holds no SOURCE for, decoded as the body it is.
///
/// `Script.md` (Model) keeps a script's types in the app's own metadata, so a v3 body written by
/// another machine carries no names, no input UI specification and no function table: there is no
/// source to open, and inventing one would upload a different script on the first save. What the
/// body does carry - its instruction stream, its links, its data words and, when the file has one,
/// a description block - is exactly what the device runs, and it is readable.
///
/// This is that view: [decompiled] is the reverse interpreter's own text for the body
/// ([decompileScriptBody]) - offered only when recompiling it reproduces the bytes - and
/// [readable] is the structural rendering, kept as the fallback for a body the language cannot
/// state. The editor shows one of them read-only.
class StoredScriptBody {
  const StoredScriptBody({
    required this.image,
    required this.bodyHash,
    required this.disassembly,
    required this.description,
    required this.readable,
    required this.decompiled,
  });

  /// The file's bytes, exactly as the device served them.
  final List<int> image;

  /// `scriptBodyHash` of [image] (`Script.md` "Description Block").
  final int bodyHash;

  final ScriptDisassembly disassembly;

  /// The description block, when the file carries one that decodes. It may be unverified; the
  /// [readable] view already refuses its names then, and this is here for the counts.
  final ScriptDescription? description;

  final ScriptReadable readable;

  /// The reverse interpreter's text for this body, or the refusal that says why it has none
  /// ([decompileScriptBody]). A structural rendering is only its fallback; see [readable].
  final ScriptDecompile decompiled;

  /// `Docs/Services/Script.md` calls the block's CRC "the body hash"; the editor prints it the
  /// way the card records it - lowercase hex, eight digits.
  String get bodyHashText => '0x${bodyHash.toRadixString(16).padLeft(8, '0')}';

  int get instructionCount => disassembly.instructions.length;
  int get cellCount => disassembly.header.cellCount;
  int get linkCount => disassembly.links.length;
}

/// The read-only view of [image] when the app holds no source for it, or null when the body is
/// not this generation's image at all.
///
/// A body the file table says is a v3 image but whose parts do not fit the file is REFUSED here,
/// by [fileName]: it is the one case where the truth is neither "show it" nor "let the old parser
/// try", and a length complaint from the previous format's parser would name neither the file nor
/// the generation. Null keeps `ScriptDraft.fromStoredImage`'s own path for everything else - a
/// previous-generation body is decoded there and compiles to v3 on save.
///
/// [fieldTypes] and [dictTypes] are the one fact the body does not carry - a field's own
/// `ValueInfo` type and a dictionary field's dict type - and the caller takes them from the live
/// register (the same map a text compile resolves against for this device:
/// [scriptFieldsForWalk] / [scriptFieldsForLive] through [decompilerTypeMaps]). Without them the
/// text addresses fields by number and declares an untyped value `unknown`; it is still exact,
/// because the round trip is the gate.
StoredScriptBody? readOnlyScriptBody(
  List<int> image, {
  required String fileName,
  Map<int, int> fieldTypes = const {},
  Map<int, int> dictTypes = const {},
}) {
  // A body that is not this generation's image is the old parser's business (and its refusal).
  if (ScriptDisassembler.tryReadHeader(image) == null) {
    if (!_declaresV3(image)) return null;
    throw FormatException(_undecodable(fileName, image));
  }
  final ScriptDisassembly disassembly;
  try {
    disassembly = ScriptDisassembler.disassemble(image);
  } on ScriptImageRefused {
    // A v3 header whose instruction stream runs past the end of the file.
    throw FormatException(_undecodable(fileName, image));
  }
  final int bodyHash;
  try {
    bodyHash = scriptBodyHash(image);
  } on ScriptImageRefused {
    throw FormatException(_undecodable(fileName, image));
  }
  ScriptDescription? description;
  try {
    description = ScriptDescription.read(image);
  } on ScriptImageRefused {
    description = null;
  }
  return StoredScriptBody(
    image: image,
    bodyHash: bodyHash,
    disassembly: disassembly,
    description: description,
    readable: ScriptReadable.build(
      image: image,
      disassembly: disassembly,
      allowStructure: true,
    ),
    decompiled: decompileScriptBody(
      image,
      dictTypes: dictTypes,
      fieldTypes: fieldTypes,
    ),
  );
}

/// True when [image] declares this generation's encoding, even if its parts do not fit.
///
/// The encoding bit is the header's own statement about what the file is (`Script.md`, "Header");
/// a truncated v3 body has it set, so the previous format's parser must not be handed the file.
bool _declaresV3(List<int> image) =>
    image.length >= 2 &&
    ((image[0] | (image[1] << 8)) & ScriptImageProperties.encoding) != 0;

/// Why a body that says it is a v3 image cannot be decoded, with the decoder's own sentence.
String _undecodable(String fileName, List<int> image) {
  var reason = 'its header and parts do not fit the file';
  try {
    ScriptDisassembler.readHeader(image);
  } on ScriptImageRefused catch (refusal) {
    reason = refusal.text;
  }
  return '$fileName is a v3 script image, but its body does not decode, so there is nothing '
      'this editor can show and no source draft to open: $reason';
}

// ---------------------------------------------------------------------------
// The store's first form: the editable draft. Read once by [ScriptSourceStore.load] and converted
// to the document form; never written. A field this file cannot decode yields no record.
// ---------------------------------------------------------------------------

/// The document-form record [json] converts to, or null when it cannot be converted.
///
/// The conversion is the archive's own (`BackupScript.fromDocument`), so a converted record and a
/// captured archive entry for the same script say the same thing. The body hash is carried, not
/// recomputed: it describes the bytes the device holds, and the converted text has to open THAT
/// body rather than one this install would compile today.
ScriptSourceRecord? _legacyRecord(Object? json, String fileName) {
  if (json is! Map) return null;
  final bodyHash = json['bodyHash'];
  if (bodyHash is! int) return null;
  if (scriptFileId(fileName) == null) return null;
  final draft = _legacyDraft(json);
  if (draft == null) return null;
  // The slot is the one the draft's Properties word carried - the value the body was compiled
  // with - never the file id: a load-on-boot script may sit in a slot other than its file's.
  final entry = BackupScript.fromDocument(
    ScriptSourceRecord.slotOfProperties(draft.properties),
    draft,
  );
  if (entry.text == null) return null;
  return ScriptSourceRecord(bodyHash: bodyHash, script: entry);
}

/// The draft a first-form record describes, or null when it cannot be read exactly.
ScriptDraft? _legacyDraft(Map json) {
  final functionName = json['functionName'];
  final properties = json['properties'];
  if (functionName is! String || properties is! int) return null;
  final inputs = _decodeValues(json['inputs']);
  final outputs = _decodeValues(json['outputs']);
  final variables = _decodeValues(json['variables']);
  final constants = _decodeValues(json['constants']);
  final functions = _decodeFunctions(json['functions']);
  final lines = _decodeLines(json['lines']);
  if (inputs == null ||
      outputs == null ||
      variables == null ||
      constants == null ||
      functions == null ||
      lines == null) {
    return null;
  }
  return ScriptDraft(
    functionName: functionName,
    properties: properties,
    inputs: inputs,
    outputs: outputs,
    variables: variables,
    constants: constants,
    functions: functions,
    lines: lines,
  );
}

List<ScriptDraftValue>? _decodeValues(Object? json) {
  if (json is! List) return null;
  final out = <ScriptDraftValue>[];
  for (final entry in json) {
    final value = _decodeValue(entry);
    if (value == null) return null;
    out.add(value);
  }
  return out;
}

ScriptDraftValue? _decodeValue(Object? json) {
  if (json is! Map) return null;
  final name = json['name'];
  final type = json['type'];
  final size = json['size'];
  final value = json['value'];
  if (name is! String || type is! int || size is! int || value is! String) {
    return null;
  }
  final dataType = _dataTypeOf(type);
  if (dataType == null) return null;
  final List<int> bytes;
  try {
    bytes = base64Decode(value);
  } catch (_) {
    return null;
  }
  final ScriptInputSpec spec;
  final specJson = json['spec'];
  if (specJson == null) {
    spec = const ScriptInputSpec();
  } else {
    final decoded = _decodeSpec(specJson);
    if (decoded == null) return null;
    spec = decoded;
  }
  ScriptFieldBinding? binding;
  final bindingJson = json['binding'];
  if (bindingJson != null) {
    binding = _decodeBinding(bindingJson);
    if (binding == null) return null;
  }
  return ScriptDraftValue(
    name: name,
    type: dataType,
    size: size,
    value: Uint8List.fromList(bytes),
    spec: spec,
    binding: binding,
  );
}

ScriptFieldBinding? _decodeBinding(Object? json) {
  if (json is! Map) return null;
  final target = json['target'];
  final name = json['name'];
  final type = json['type'];
  final size = json['size'];
  final readOnly = json['readOnly'];
  if (target is! int ||
      name is! String ||
      type is! int ||
      size is! int ||
      readOnly is! bool) {
    return null;
  }
  return ScriptFieldBinding(
    target: target,
    name: name,
    type: type,
    size: size,
    readOnly: readOnly,
  );
}

ScriptInputSpec? _decodeSpec(Object? json) {
  if (json is! Map) return null;
  final uiType = json['uiType'];
  final min = json['min'];
  final max = json['max'];
  final step = json['step'];
  final options = json['options'];
  if (uiType is! int ||
      min is! num ||
      max is! num ||
      step is! num ||
      options is! List) {
    return null;
  }
  final names = <String>[];
  for (final option in options) {
    if (option is! String) return null;
    names.add(option);
  }
  return ScriptInputSpec(
    uiType: uiType,
    min: min.toDouble(),
    max: max.toDouble(),
    step: step.toDouble(),
    options: names,
  );
}

/// The declared type [value] names, or null for a value the enum does not carry.
DataType? _dataTypeOf(int value) {
  for (final type in DataType.values) {
    if (type.value == value) return type;
  }
  return null;
}

ScriptSymbol? _decodeSymbol(Object? json) {
  if (json is! Map) return null;
  final type = json['type'];
  final subtype = json['subtype'];
  final value = json['value'];
  if (type is! int || subtype is! int || value is! int) return null;
  return ScriptSymbol(type, subtype, value);
}

List<ScriptLine>? _decodeLines(Object? json) {
  if (json is! List) return null;
  final out = <ScriptLine>[];
  for (final entry in json) {
    final line = _decodeLine(entry);
    if (line == null) return null;
    out.add(line);
  }
  return out;
}

ScriptLine? _decodeLine(Object? json) {
  if (json is! Map) return null;
  final instruction = _decodeSymbol(json['instruction']);
  final destinations = _decodeSymbols(json['destinations']);
  final operands = _decodeSymbols(json['operands']);
  final target = json['functionTarget'];
  if (instruction == null ||
      destinations == null ||
      operands == null ||
      (target != null && target is! int)) {
    return null;
  }
  return ScriptLine(
    destinations: destinations,
    instruction: instruction,
    operands: operands,
    functionTarget: target as int?,
  );
}

List<ScriptSymbol>? _decodeSymbols(Object? json) {
  if (json is! List) return null;
  final out = <ScriptSymbol>[];
  for (final entry in json) {
    final symbol = _decodeSymbol(entry);
    if (symbol == null) return null;
    out.add(symbol);
  }
  return out;
}

List<ScriptFunction>? _decodeFunctions(Object? json) {
  if (json is! List) return null;
  final out = <ScriptFunction>[];
  for (final entry in json) {
    final function = _decodeFunction(entry);
    if (function == null) return null;
    out.add(function);
  }
  return out;
}

ScriptFunction? _decodeFunction(Object? json) {
  if (json is! Map) return null;
  final name = json['name'];
  final kind = json['kind'];
  final body = _decodeLines(json['body']);
  final fileId = json['globalFileId'];
  final memOffset = json['globalMemOffset'];
  final instrOffset = json['globalInstrOffset'];
  if (name is! String ||
      kind is! int ||
      body == null ||
      fileId is! int ||
      memOffset is! int ||
      instrOffset is! int) {
    return null;
  }
  return ScriptFunction(
    name: name,
    kind: ScriptFunctionKind.fromCode(kind),
    body: body,
    globalFileId: fileId,
    globalMemOffset: memOffset,
    globalInstrOffset: instrOffset,
  );
}
