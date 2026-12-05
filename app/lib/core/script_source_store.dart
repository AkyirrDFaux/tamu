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
/// What is stored is the editable draft: the file's function name and properties, every declared
/// input/output/variable/constant with its name, type, size, value and input UI specification, the
/// declared function table, and the program's lines. What is NOT stored is anything the compile
/// derives (cells, constants' data words, instruction encodings, function reservations): a reopen
/// re-derives all of it from the same source, which is what makes a re-save byte-identical.
///
/// A record is only ever used when [scriptBodyHash] of the bytes the device now holds equals the
/// hash recorded when the app wrote them. That is `Script.md`'s own invalidation rule: a body
/// changed outside the app, or a foreign body, no longer matches, and the editor refuses it by
/// name instead of showing a stale draft that a later save would recompile into a different
/// script.
///
/// A file with NO record at all is not a stale draft - it is a body this phone did not write.
/// [readOnlyScriptBody] decodes such a body, so the editor shows it read-only (placeholder names,
/// real structure) or, when it genuinely cannot be decoded, [ScriptDraft.fromStoredImage] refuses
/// it by name: a v3 body is never half-read into an editable draft, and a previous-generation body
/// is decoded by the old parser and compiles to v3 on save.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'platform_caps.dart';
import 'script_description.dart';
import 'script_disassembler.dart';
import 'script_draft.dart';
import 'script_file.dart';
import 'script_instructions.dart';
import 'script_readable.dart';
import 'types.dart';

/// The store file's own layout version. A file written by a later version is not half-read: an
/// unreadable record yields no record, which falls back to the by-name refusal.
const int scriptSourceStoreVersion = 1;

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

/// One script's source as the app keeps it: everything the editor needs to reopen it, plus the
/// body hash that proves the stored file is still the one this source compiled to.
class ScriptSourceRecord {
  const ScriptSourceRecord({
    required this.bodyHash,
    required this.functionName,
    required this.properties,
    required this.inputs,
    required this.outputs,
    required this.variables,
    required this.constants,
    required this.functions,
    required this.lines,
  });

  /// `scriptBodyHash` of the image the app wrote (`Script.md` "Description Block"): CRC-32 over
  /// the file's bytes from offset 0 through the last binding record.
  final int bodyHash;

  final String functionName;
  final int properties;
  final List<ScriptDraftValue> inputs;
  final List<ScriptDraftValue> outputs;
  final List<ScriptDraftValue> variables;
  final List<ScriptDraftValue> constants;
  final List<ScriptFunction> functions;
  final List<ScriptLine> lines;

  /// The record of [draft] as the app wrote [bodyHash] and [image].
  ///
  /// [bodyHash] is taken from the image the write path handed to the storage write, never
  /// recomputed from the draft: the hash has to describe the bytes the device now holds.
  ///
  /// The declarations are COPIED, not shared: the record describes the file on the device, so a
  /// later edit in the open editor must not move it, or a record kept in RAM would claim a body
  /// hash for source that never produced it.
  static ScriptSourceRecord of(ScriptDraft draft, {required int bodyHash}) =>
      ScriptSourceRecord(
        bodyHash: bodyHash,
        functionName: draft.functionName,
        properties: draft.properties,
        inputs: [for (final v in draft.inputs) _copyValue(v)],
        outputs: [for (final v in draft.outputs) _copyValue(v)],
        variables: [for (final v in draft.variables) _copyValue(v)],
        constants: [for (final v in draft.constants) _copyValue(v)],
        functions: [for (final f in draft.functions) f.copy()],
        lines: [for (final l in draft.lines) l.clone()],
      );

  /// The editable draft this record describes: the same lines and declarations the app saved.
  ///
  /// The record holds copies, so the reopened draft and the one that was written cannot alias
  /// each other.
  ScriptDraft toDraft() => ScriptDraft(
    functionName: functionName,
    properties: properties,
    inputs: [for (final v in inputs) _copyValue(v)],
    outputs: [for (final v in outputs) _copyValue(v)],
    variables: [for (final v in variables) _copyValue(v)],
    constants: [for (final v in constants) _copyValue(v)],
    functions: [for (final f in functions) f.copy()],
    lines: [for (final l in lines) l.clone()],
  );

  Map<String, Object?> toJson() => {
    'bodyHash': bodyHash,
    'functionName': functionName,
    'properties': properties,
    'inputs': [for (final v in inputs) _encodeValue(v)],
    'outputs': [for (final v in outputs) _encodeValue(v)],
    'variables': [for (final v in variables) _encodeValue(v)],
    'constants': [for (final v in constants) _encodeValue(v)],
    'functions': [for (final f in functions) _encodeFunction(f)],
    'lines': [for (final l in lines) _encodeLine(l)],
  };

  /// The record [json] carries, or null when it cannot be read exactly.
  ///
  /// Read whole or not at all, like the description block's payload: a record this store cannot
  /// decode yields NO source, so the caller falls back to the by-name refusal instead of opening
  /// a draft that is half the file.
  static ScriptSourceRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    try {
      final bodyHash = json['bodyHash'];
      final functionName = json['functionName'];
      final properties = json['properties'];
      if (bodyHash is! int || functionName is! String || properties is! int) {
        return null;
      }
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
      return ScriptSourceRecord(
        bodyHash: bodyHash,
        functionName: functionName,
        properties: properties,
        inputs: inputs,
        outputs: outputs,
        variables: variables,
        constants: constants,
        functions: functions,
        lines: lines,
      );
    } catch (_) {
      return null;
    }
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

  /// Reads the store from disk. Idempotent: [lookup], [put] and [remove] load on first use, so a
  /// caller can never write over entries it has not read.
  Future<void> load({bool force = false}) async {
    if (_loaded && !force) return;
    _loaded = true;
    _records.clear();
    final file = _file;
    if (file == null || !file.existsSync()) return;
    try {
      final data = jsonDecode(file.readAsStringSync());
      if (data is! Map || data['version'] != scriptSourceStoreVersion) return;
      final sources = data['sources'];
      if (sources is! Map) return;
      for (final entry in sources.entries) {
        final key = entry.key;
        if (key is! String) continue;
        final record = ScriptSourceRecord.fromJson(entry.value);
        if (record != null) _records[key] = record;
      }
    } catch (_) {
      // A corrupt store is ignored: no record means the by-name refusal, never half a draft.
      _records.clear();
    }
  }

  /// [device]'s saved source for [fileName], or null when the app never wrote one.
  ScriptSourceRecord? lookup(String device, String fileName) =>
      _records[_key(device, fileName)];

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

/// Reopens a stored `SCR_XXX` for editing.
///
/// * A record whose [ScriptSourceRecord.bodyHash] is [image]'s own body hash is the source the app
///   wrote this body from, and becomes the draft.
/// * A record that exists but does not match is refused by [fileName]: the stored bytes are not
///   what the app wrote, so the source is stale and a save from it would silently replace the file
///   with a different script. This covers a body edited outside the app and a foreign body.
/// * No record means this phone did not write the body: [readOnlyScriptBody] is the caller's
///   fallback (the editor shows it read-only). A caller that only wants a draft still reaches
///   [ScriptDraft.fromStoredImage], where a v3 body is refused by name and a
///   previous-generation body is decoded and compiles to v3 on save.
///
/// Throws [FormatException] naming [fileName] for every refusal, the same way the by-name v3
/// refusal does, so the editor shows one kind of load error.
ScriptDraft reopenStoredScript({
  required List<int> image,
  required String fileName,
  required ScriptSourceRecord? record,
}) {
  if (record == null) return ScriptDraft.fromStoredImage(image, fileName: fileName);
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
  return record.toDraft();
}

String _stale(String fileName, int recorded, int? actual) {
  final actualText = actual == null
      ? 'these bytes are not a v3 script image at all'
      : 'this file hashes to 0x${_hex8(actual)}';
  return 'The source this app saved for $fileName no longer describes the stored file: the app '
      'recorded body hash 0x${_hex8(recorded)} when it wrote the file, but $actualText. The file '
      'was changed or written outside the app, so the editor will not open a stale draft that a '
      'save would recompile over it. The file is still readable as bytecode from the Scripts page.';
}

String _hex8(int value) => value.toRadixString(16).padLeft(8, '0');

/// A stored script this phone holds no SOURCE for, decoded as the body it is.
///
/// `Script.md` (Model) keeps a script's types in the app's own metadata, so a v3 body written by
/// another machine carries no names, no input UI specification and no function table: there is no
/// draft to open, and inventing one would upload a different script on the first save. What the
/// body does carry - its instruction stream, its links, its data words and, when the file has one,
/// a description block - is exactly what the device runs, and it is readable.
///
/// This is that view: [readable] in [ScriptReadableMode.structural] (placeholder names, real
/// structure), plus the counts the description card prints. The editor shows it read-only.
class StoredScriptBody {
  const StoredScriptBody({
    required this.image,
    required this.bodyHash,
    required this.disassembly,
    required this.description,
    required this.readable,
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
StoredScriptBody? readOnlyScriptBody(List<int> image, {required String fileName}) {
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
// JSON shapes. Readable and versioned by [scriptSourceStoreVersion]; a field this file does not
// write is a record this file cannot read.
// ---------------------------------------------------------------------------

ScriptDraftValue _copyValue(ScriptDraftValue v) => ScriptDraftValue(
  name: v.name,
  type: v.type,
  size: v.size,
  value: Uint8List.fromList(v.value),
  spec: v.spec,
  binding: v.binding?.copy(),
);

Map<String, Object?> _encodeValue(ScriptDraftValue v) {
  final spec = v.spec;
  final custom =
      spec.uiType != ScriptUiType.auto ||
      spec.min != 0 ||
      spec.max != 0 ||
      spec.step != 0 ||
      spec.options.isNotEmpty;
  final binding = v.binding;
  return {
    'name': v.name,
    'type': v.type.value,
    'size': v.size,
    'value': base64Encode(v.value),
    if (custom)
      'spec': {
        'uiType': spec.uiType,
        'min': spec.min,
        'max': spec.max,
        'step': spec.step,
        'options': spec.options,
      },
    // The Register field an input or output mirrors. It is part of the source: the compile writes
    // one binding record per bound declaration, so a reopen without it would refuse the draft by
    // name on its next save.
    if (binding != null)
      'binding': {
        'target': binding.target,
        'name': binding.name,
        'type': binding.type,
        'size': binding.size,
        'readOnly': binding.readOnly,
      },
  };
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

Map<String, Object?> _encodeSymbol(ScriptSymbol s) => {
  'type': s.type,
  'subtype': s.subtype,
  'value': s.value,
};

ScriptSymbol? _decodeSymbol(Object? json) {
  if (json is! Map) return null;
  final type = json['type'];
  final subtype = json['subtype'];
  final value = json['value'];
  if (type is! int || subtype is! int || value is! int) return null;
  return ScriptSymbol(type, subtype, value);
}

Map<String, Object?> _encodeLine(ScriptLine line) => {
  'destinations': [for (final d in line.destinations) _encodeSymbol(d)],
  'instruction': _encodeSymbol(line.instruction),
  'operands': [for (final o in line.operands) _encodeSymbol(o)],
  if (line.functionTarget != null) 'functionTarget': line.functionTarget,
};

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

Map<String, Object?> _encodeFunction(ScriptFunction f) => {
  'name': f.name,
  'kind': f.kind.code,
  'body': [for (final l in f.body) _encodeLine(l)],
  'globalFileId': f.globalFileId,
  'globalMemOffset': f.globalMemOffset,
  'globalInstrOffset': f.globalInstrOffset,
};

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
