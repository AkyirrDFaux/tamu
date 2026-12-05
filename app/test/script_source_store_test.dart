/// The app's own record of a script's SOURCE (`lib/core/script_source_store.dart`).
///
/// A v3 body is a COMPILED body: it carries no source lines, function names or input
/// specification (`Docs/Services/Script.md` Model: a script's types "exist only in the app's
/// metadata"). The app keeps the source beside its other settings, keyed by device identity + file
/// name, and only trusts it while the body hash it recorded is still the stored file's own hash -
/// `Script.md` "Description Block": the hash "covers the file's bytes from offset 0 through the
/// last binding record, so a body edited outside the app no longer matches the metadata the app
/// holds".
///
/// The record is the DOCUMENT and the facts outside it, exactly the shape a setup archive's script
/// entry carries (`BackupScript`): `text`, `slot`, `function` name, `properties` words, the `links`
/// as written, plus the body hash an archive does not need. The cases this file pins, one test each:
///   * the store's own JSON is that entry, quoted, and the text round-trips through the compiler
///     byte for byte;
///   * a store in the FIRST form (the editable draft) converts once to text, and a re-save of the
///     converted record is byte-identical to the body already on the device;
///   * a v3 body whose bytes are not the ones the app wrote is refused BY KIND
///     (`SCRIPT_SOURCE_STALE`) - a changed body is never shown as a stale source;
///   * a v3 body with no record at all yields no source (the read-only body view is the caller's),
///     and a previous-generation body still decodes;
///   * the store survives a fresh instance, reads before it writes, and never half-reads a record.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_document.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_file.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

const String _file = 'SCR_010';
const String _otherFile = 'SCR_011';
const String _serial = 'A1B2C3D4E5F60718293A4B5C6D7E8F90';
const String _device = 'serial:A1B2C3D4E5F60718293A4B5C6D7E8F90';

ScriptSymbol _in(int i) => ScriptSymbol.input(i);
ScriptSymbol _out(int i) => ScriptSymbol.output(i);

ScriptLine _set(List<ScriptSymbol> destination, List<ScriptSymbol> expression) =>
    ScriptLine(
      destinations: destination,
      instruction: ScriptSymbol.instruction(catMath, 0),
      operands: expression,
    );

ScriptLine _halt() => ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6));

/// One authored script with the facts a record has to recover beside the text: a function name
/// and Properties words (load on boot, slot 2), an input bound to a Register field (the link), an
/// output bound beside it, a variable and a two-line program.
///
/// It has no function table: the language states a function as a signature the draft does not
/// carry, so a draft with one has no text (`SCRIPT_DOCUMENT_NO_SIGNATURE`) and the store keeps no
/// record for it - which is the store's own rule, not a gap this file can paper over.
ScriptDraft _authoredDraft() => ScriptDraft(
  functionName: 'Level fade',
  // Load on boot, slot 2 (the bits `Script.md` "File Format" gives the header).
  properties: 0x01 | (2 << 8),
  inputs: [
    ScriptDraftValue(
      name: 'level',
      type: DataType.number,
      spec: const ScriptInputSpec(
        uiType: ScriptUiType.slider,
        min: 0,
        max: 1,
        step: 0.05,
      ),
      binding: ScriptFieldBinding(
        target: 0xFC000000,
        name: 'Ch 1 level',
        type: DataType.number.value,
        size: 4,
      ),
    ),
  ],
  outputs: [
    ScriptDraftValue(
      name: 'lamp',
      type: DataType.number,
      binding: ScriptFieldBinding(
        target: 0x01800000,
        name: 'Lamp',
        type: DataType.number.value,
        size: 4,
      ),
    ),
  ],
  variables: [ScriptDraftValue(name: 'step', type: DataType.number)],
  constants: [
    ScriptDraftValue(
      name: 'MAGIC',
      type: DataType.integer,
      value: Uint8List.fromList(const [0x78, 0x56, 0x34, 0x12]),
    ),
  ],
  lines: [_set([_out(0)], [_in(0)]), _halt()],
);

/// The Register fields [_authoredDraft]'s declarations name, keyed the way the text compile
/// resolves a written `@1008.0` - the same map the Scripts page builds from the draft's bindings.
Map<String, ScriptFieldBinding> _fieldsOf(ScriptDraft draft) => {
  for (final v in [...draft.inputs, ...draft.outputs])
    if (v.binding != null)
      '@${(v.binding!.target >> 22) & 0x3FF}.${(v.binding!.target >> 8) & 0xFF}':
          v.binding!,
};

class _RecordingWriter {
  final calls = <Uint8List>[];

  Future<bool> call(Uint8List image) async {
    calls.add(image);
    return true;
  }
}

/// Writes [text] and answers the body the app would have put on the device.
Future<Uint8List> _writeText(
  String text, {
  Map<String, ScriptFieldBinding> fields = const {},
  int properties = 0,
}) async {
  final writer = _RecordingWriter();
  final result = await writeScriptText(
    text,
    fields: fields,
    properties: properties,
    write: writer.call,
  );
  expect(result.written, isTrue, reason: result.refusalText);
  expect(writer.calls, hasLength(1), reason: 'one write, after one compile');
  return result.image!;
}

/// The record of [_authoredDraft] as a save would write it: the text it prints, compiled.
Future<({ScriptSourceRecord record, Uint8List image, String text})>
_authoredSave() async {
  final draft = _authoredDraft();
  final text = printScriptDraft(draft);
  final image = await _writeText(
    text,
    fields: _fieldsOf(draft),
    properties: draft.properties,
  );
  final record = ScriptSourceRecord.fromText(
    text,
    bodyHash: scriptBodyHash(image),
    slot: ScriptSourceRecord.slotOfProperties(draft.properties),
    functionName: draft.functionName,
    properties: draft.properties,
    links: scriptLinksOf(draft),
  );
  expect(record, isNotNull);
  return (record: record!, image: image, text: text);
}

void main() {
  final v3 = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
  final legacy = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();

  group('the record is the document', () {
    test('its JSON is the archive\'s script entry plus the body hash, and compiles back '
        'to the same body', () async {
      final save = await _authoredSave();
      final json = save.record.toJson();

      // The facts outside the text, exactly as an archive states them, plus the hash an archive
      // does not need (`Docs/App/Backup.md` "Script Entry").
      expect(json['slot'], 2, reason: 'the slot the Properties word names');
      expect(json['function'], 'Level fade');
      expect(json['properties'], ['Load on boot']);
      expect(json['text'], isA<String>());
      expect(json['textSha256'], isNotNull);
      expect(json['links'], [
        {'name': 'level', 'target': '@1008.0'},
        {'name': 'lamp', 'target': '@6.0'},
      ]);
      expect(json['bodyHash'], save.record.bodyHash);
      // It is the archive entry and nothing else: no declaration tables, no lines, no image.
      expect(json.containsKey('inputs'), isFalse);
      expect(json.containsKey('lines'), isFalse);
      expect(json.containsKey('image'), isFalse);

      // What a save actually stores today, quoted: this is the acceptance's JSON.
      // ignore: avoid_print
      print('record JSON: ${const JsonEncoder.withIndent('  ').convert(json)}');

      // The text is the source: compiled again, it is the same body, byte for byte.
      final again = await _writeText(
        save.text,
        fields: _fieldsOf(_authoredDraft()),
        properties: save.record.propertiesWord,
      );
      expect(again, equals(save.image));

      // And the record's Properties word is the one the compile took: words + slot.
      expect(save.record.propertiesWord, _authoredDraft().properties);
    });

    test('reopening a stored body returns its own text, and the text is the document',
        () async {
      final save = await _authoredSave();
      final reopened = reopenStoredSource(
        image: save.image,
        fileName: _file,
        record: save.record,
      );
      expect(reopened, isNotNull);
      expect(reopened!.text, save.text);
      expect(reopened.functionName, 'Level fade');
      expect(reopened.slot, 2);
      expect(reopened.properties, ['Load on boot']);
      expect(reopened.links, hasLength(2));
    });
  });

  group('a body that is not the one the app wrote is refused by kind', () {
    test('a changed v3 body is refused NAME: sentence, never opened as a stale source',
        () async {
      final save = await _authoredSave();
      // One byte inside the body: the header still parses, so this is exactly the case the hash
      // exists for - the stored file is a valid v3 image the app did not write.
      final changed = Uint8List.fromList(save.image);
      changed[40] = changed[40] ^ 0xFF;
      expect(scriptBodyHash(changed), isNot(save.record.bodyHash));

      expect(
        () => reopenStoredSource(
          image: changed,
          fileName: _file,
          record: save.record,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith(ScriptSourceFaults.stale),
              contains(_file),
              contains('no longer describes the stored file'),
              contains('changed or written outside the app'),
            ),
          ),
        ),
      );
    });

    test('a record for another body is refused too', () async {
      final save = await _authoredSave();
      // The record describes the app's authored body; the file on the device is a different,
      // perfectly valid v3 image (xmas's frozen body).
      expect(
        () => reopenStoredSource(image: v3, fileName: _file, record: save.record),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith(ScriptSourceFaults.stale),
              contains(_file),
              contains('no longer describes the stored file'),
            ),
          ),
        ),
      );
    });

    test('a foreign v3 body with no record yields no source, and the read-only view '
        'still shows it', () {
      expect(
        reopenStoredSource(image: v3, fileName: 'SCR_000', record: null),
        isNull,
      );
      final body = readOnlyScriptBody(v3, fileName: 'SCR_000');
      expect(body, isNotNull);
      expect(body!.instructionCount, greaterThan(0));
    });

    test('a previous-generation body with no record still decodes', () async {
      expect(
        reopenStoredSource(image: legacy, fileName: 'SCR_000', record: null),
        isNull,
      );
      final draft = ScriptDraft.fromStoredImage(legacy, fileName: 'SCR_000');
      expect(draft.lines, isNotEmpty);
      // The old body's program reads a field into a variable, which the language has no statement
      // for, so it is re-written by the previous generation's encoder (compiling to v3 on save).
      final second = await writeScriptDraft(draft, write: (bytes) async => true);
      // The frozen 248 B fixture is the pre-optimisation body; the write path ships the
      // optimised one, which is the same compile run on the same draft.
      expect(v3, hasLength(248));
      expect(
        second.image,
        equals(
          compileScript(
            draft,
            fieldTypes: const {0: DataType.number, 1: DataType.number},
          ).image,
        ),
      );
    });
  });

  group('the store survives a fresh instance', () {
    late Directory dir;
    late File file;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('tamu_script_sources');
      file = File('${dir.path}/script_sources.json');
      addTearDown(() => dir.deleteSync(recursive: true));
    });

    test('a record written by one instance is read by the next', () async {
      final save = await _authoredSave();
      await ScriptSourceStore(file: file).put(_device, _file, save.record);
      expect(file.existsSync(), isTrue, reason: 'the source is on disk');
      final onDisk = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(onDisk['version'], scriptSourceStoreVersion);
      expect((onDisk['sources'] as Map).keys, ['$_device|$_file']);

      final reopened = ScriptSourceStore(file: file);
      await reopened.load();
      expect(reopened.convertedFromLegacy, 0);
      final loaded = reopened.lookup(_device, _file);
      expect(loaded, isNotNull, reason: 'a fresh instance reads what was saved');
      expect(loaded!.bodyHash, save.record.bodyHash);
      expect(loaded.text, save.text);
      // Another device, or another file name, is a different source.
      expect(reopened.lookup(_device, _otherFile), isNull);
      expect(reopened.lookup(scriptSourceDeviceKey(deviceId: 3), _file), isNull);
    });

    test('a write reads the stored entries first, so it cannot drop them', () async {
      final save = await _authoredSave();
      await ScriptSourceStore(file: file).put(_device, _file, save.record);
      // A fresh, unloaded instance: put() has to load the file before adding its entry.
      await ScriptSourceStore(file: file).put(_device, _otherFile, save.record);

      final check = ScriptSourceStore(file: file);
      await check.load();
      expect(check.lookup(_device, _file), isNotNull);
      expect(check.lookup(_device, _otherFile), isNotNull);
    });

    test('a removal is persisted, and a record this version cannot read is no record '
        'at all', () async {
      final save = await _authoredSave();
      final store = ScriptSourceStore(file: file);
      await store.put(_device, _file, save.record);
      await store.remove(_device, _file);
      final reloaded = ScriptSourceStore(file: file);
      await reloaded.load();
      expect(reloaded.lookup(_device, _file), isNull);

      // A store written by a later version is not half-read: the entry yields nothing, and the
      // reopening path then answers no source exactly as it did before the store existed.
      file.writeAsStringSync(
        jsonEncode({
          'version': scriptSourceStoreVersion + 1,
          'sources': {'$_device|$_file': save.record.toJson()},
        }),
      );
      final unreadable = ScriptSourceStore(file: file);
      await unreadable.load();
      expect(unreadable.lookup(_device, _file), isNull);
      expect(
        reopenStoredSource(
          image: v3,
          fileName: _file,
          record: unreadable.lookup(_device, _file),
        ),
        isNull,
      );
    });

    test('a store written in the old DRAFT form converts once, and the converted record '
        're-saves the body already on the device byte for byte', () async {
      // The body the device holds was written by the app from this draft; the store that goes
      // with it is the FIRST form (the draft's own fields, `properties` as a word, `lines`).
      final draft = _authoredDraft();
      final image = await _writeText(
        printScriptDraft(draft),
        fields: _fieldsOf(draft),
        properties: draft.properties,
      );
      file.writeAsStringSync(
        jsonEncode({
          'version': scriptSourceStoreLegacyVersion,
          'sources': {
            '$_device|$_file': _legacyJson(draft, scriptBodyHash(image)),
          },
        }),
      );

      final store = ScriptSourceStore(file: file);
      await store.load();
      expect(store.convertedFromLegacy, 1);
      final record = store.lookup(_device, _file);
      expect(record, isNotNull, reason: 'an old-form record still opens');
      // ignore: avoid_print
      print(
        'converted from the old form: '
        '${const JsonEncoder.withIndent('  ').convert(record!.toJson())}',
      );
      expect(record.text, printScriptDraft(draft));
      expect(
        record.bodyHash,
        scriptBodyHash(image),
        reason: 'the hash kept is the one of the body on the device',
      );
      expect(record.propertiesWord, draft.properties);
      expect(
        record.links.map((l) => l.target),
        ['@1008.0', '@6.0'],
        reason: 'the links are read off the draft the conversion printed',
      );

      // Converted ONCE: the file on disk is the document form now, with no draft shape left.
      final onDisk = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(onDisk['version'], scriptSourceStoreVersion);
      final entry =
          (onDisk['sources'] as Map)['$_device|$_file'] as Map<String, dynamic>;
      expect(entry['text'], record.text);
      expect(entry.containsKey('lines'), isFalse);
      expect(entry.containsKey('inputs'), isFalse);

      // And reopening that body with the converted record compiles to the same bytes: the
      // re-save is byte-identical to the file the device already holds.
      final reopened = reopenStoredSource(
        image: image,
        fileName: _file,
        record: record,
      );
      expect(reopened, isNotNull);
      final second = await _writeText(
        reopened!.text,
        fields: _fieldsOf(draft),
        properties: reopened.propertiesWord,
      );
      expect(second, equals(image));
    });

    test('an old-form record the language cannot state as a text is dropped, not kept '
        'in a second shape', () async {
      // The same kind of record with a declared function table: `printScriptDraft` refuses it
      // (`SCRIPT_DOCUMENT_NO_SIGNATURE`), so there is no document to keep.
      final draft = ScriptDraft(
        functionName: 'With a function',
        properties: 0,
        variables: [ScriptDraftValue(name: 'a', type: DataType.number)],
        functions: [ScriptFunction(name: 'bump', body: [_halt()])],
        lines: [ScriptLine.callTo(0), _halt()],
      );
      file.writeAsStringSync(
        jsonEncode({
          'version': scriptSourceStoreLegacyVersion,
          'sources': {
            '$_device|$_file': _legacyJson(draft, 0x11223344),
          },
        }),
      );
      final store = ScriptSourceStore(file: file);
      await store.load();
      expect(store.convertedFromLegacy, 0);
      expect(store.lookup(_device, _file), isNull);
      final onDisk = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(
        (onDisk['sources'] as Map).isEmpty,
        isTrue,
        reason: 'a record with no text is not written in either shape',
      );
    });
  });

  group('the identity a source is keyed by', () {
    test('is the serial when the app has read one, and the address otherwise', () {
      expect(scriptSourceDeviceKey(deviceId: 1, serial: _serial), _device);
      expect(
        scriptSourceDeviceKey(deviceId: 1, serial: _serial.toLowerCase()),
        _device,
        reason: 'the key is case-insensitive, like the file name',
      );
      expect(scriptSourceDeviceKey(deviceId: 1), 'id:0.1');
      expect(scriptSourceDeviceKey(deviceId: 1, serial: '  '), 'id:0.1');
      expect(
        scriptSourceDeviceKey(deviceId: 2, serial: _serial),
        scriptSourceDeviceKey(deviceId: 9, serial: _serial),
        reason: 'a serial is the device, not its address',
      );
    });
  });
}

/// The FIRST form's record for [draft]: the field names the old store wrote
/// (`script_source_store.dart` version 1), so the migration is driven by a real old file.
Map<String, Object?> _legacyJson(ScriptDraft draft, int bodyHash) {
  Map<String, Object?> value(ScriptDraftValue v) => {
    'name': v.name,
    'type': v.type.value,
    'size': v.size,
    'value': base64Encode(v.value),
    if (v.spec.uiType != ScriptUiType.auto)
      'spec': {
        'uiType': v.spec.uiType,
        'min': v.spec.min,
        'max': v.spec.max,
        'step': v.spec.step,
        'options': v.spec.options,
      },
    if (v.binding != null)
      'binding': {
        'target': v.binding!.target,
        'name': v.binding!.name,
        'type': v.binding!.type,
        'size': v.binding!.size,
        'readOnly': v.binding!.readOnly,
      },
  };
  Map<String, Object?> symbol(ScriptSymbol s) => {
    'type': s.type,
    'subtype': s.subtype,
    'value': s.value,
  };
  Map<String, Object?> line(ScriptLine l) => {
    'destinations': [for (final d in l.destinations) symbol(d)],
    'instruction': symbol(l.instruction),
    'operands': [for (final o in l.operands) symbol(o)],
    if (l.functionTarget != null) 'functionTarget': l.functionTarget,
  };
  return {
    'bodyHash': bodyHash,
    'functionName': draft.functionName,
    'properties': draft.properties,
    'inputs': [for (final v in draft.inputs) value(v)],
    'outputs': [for (final v in draft.outputs) value(v)],
    'variables': [for (final v in draft.variables) value(v)],
    'constants': [for (final v in draft.constants) value(v)],
    'functions': [
      for (final f in draft.functions)
        {
          'name': f.name,
          'kind': f.kind.code,
          'body': [for (final l in f.body) line(l)],
          'globalFileId': f.globalFileId,
          'globalMemOffset': f.globalMemOffset,
          'globalInstrOffset': f.globalInstrOffset,
        },
    ],
    'lines': [for (final l in draft.lines) line(l)],
  };
}
