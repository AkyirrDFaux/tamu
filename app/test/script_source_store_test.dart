/// Reopening a script the app wrote (`lib/core/script_source_store.dart`).
///
/// A v3 body is a COMPILED body: it carries no source lines, function names or input
/// specification (`Docs/Services/Script.md` Model: a script's types "exist only in the app's
/// metadata"), so save -> reopen used to lose the script entirely
/// (`ScriptDraft.fromStoredImage` refuses a v3 body by name). The app now keeps the source beside
/// its other settings, keyed by device identity + file name, and only trusts it while the body
/// hash it recorded is still the stored file's own hash - `Script.md` "Description Block": the
/// hash "covers the file's bytes from offset 0 through the last binding record, so a body edited
/// outside the app no longer matches the metadata the app holds".
///
/// The cases this file pins, one test each:
///   * draft -> write -> reopen gives the same lines and declarations, and a second write is
///     byte-identical;
///   * a v3 body whose bytes are not the ones the app wrote is refused by name - a changed body
///     is never shown as a stale draft;
///   * a v3 body with no record at all keeps today's by-name refusal, and a previous-generation
///     body still decodes;
///   * the store survives a fresh instance (a reload from disk), including the entries it had to
///     read before writing.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_draft.dart';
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

ScriptLine _return() =>
    ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 5));

/// One authored script with every part a reopen has to recover: a function name and properties,
/// an input with a UI specification and its Register field, an output with its field, a variable,
/// a valued constant, a declared local function and a three-line program that calls it.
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
  functions: [ScriptFunction(name: 'bump', body: [_return()])],
  lines: [_set([_out(0)], [_in(0)]), ScriptLine.callTo(0), _halt()],
);

class _RecordingWriter {
  final calls = <Uint8List>[];

  Future<bool> call(Uint8List image) async {
    calls.add(image);
    return true;
  }
}

/// Writes [draft] and answers the image the app would have put on the device.
Future<Uint8List> _write(ScriptDraft draft) async {
  final writer = _RecordingWriter();
  final result = await writeScriptDraft(draft, write: writer.call);
  expect(result.written, isTrue);
  expect(writer.calls, hasLength(1), reason: 'one write, after one compile');
  return result.image;
}

void _expectSameValues(
  List<ScriptDraftValue> actual,
  List<ScriptDraftValue> expected,
  String what,
) {
  expect(actual, hasLength(expected.length), reason: '$what count');
  for (var i = 0; i < expected.length; i++) {
    final a = actual[i];
    final e = expected[i];
    expect(a.name, e.name, reason: '$what[$i] name');
    expect(a.type, e.type, reason: '$what[$i] type');
    expect(a.size, e.size, reason: '$what[$i] size');
    expect(a.value, equals(e.value), reason: '$what[$i] value');
    expect(a.spec.uiType, e.spec.uiType, reason: '$what[$i] ui type');
    expect(a.spec.min, e.spec.min, reason: '$what[$i] min');
    expect(a.spec.max, e.spec.max, reason: '$what[$i] max');
    expect(a.spec.step, e.spec.step, reason: '$what[$i] step');
    expect(a.spec.options, e.spec.options, reason: '$what[$i] options');
    expect(
      a.binding == null,
      e.binding == null,
      reason: '$what[$i] has a field binding',
    );
    if (e.binding != null) {
      expect(a.binding!.target, e.binding!.target, reason: '$what[$i] field');
      expect(a.binding!.name, e.binding!.name, reason: '$what[$i] field name');
      expect(a.binding!.type, e.binding!.type, reason: '$what[$i] field type');
      expect(a.binding!.size, e.binding!.size, reason: '$what[$i] field size');
      expect(
        a.binding!.readOnly,
        e.binding!.readOnly,
        reason: '$what[$i] field read-only flag',
      );
    }
  }
}

void _expectSameLines(
  List<ScriptLine> actual,
  List<ScriptLine> expected,
  String what,
) {
  String symbol(ScriptSymbol s) => '${s.type}/${s.subtype}/${s.value}';
  expect(actual, hasLength(expected.length), reason: '$what line count');
  for (var i = 0; i < expected.length; i++) {
    final a = actual[i];
    final e = expected[i];
    expect(
      [for (final d in a.destinations) symbol(d)],
      [for (final d in e.destinations) symbol(d)],
      reason: '$what[$i] destinations',
    );
    expect(symbol(a.instruction), symbol(e.instruction), reason: '$what[$i] instruction');
    expect(
      [for (final o in a.operands) symbol(o)],
      [for (final o in e.operands) symbol(o)],
      reason: '$what[$i] operands',
    );
    expect(a.functionTarget, e.functionTarget, reason: '$what[$i] call target');
  }
}

void _expectSameDraft(ScriptDraft actual, ScriptDraft expected) {
  expect(actual.functionName, expected.functionName);
  expect(actual.properties, expected.properties);
  _expectSameValues(actual.inputs, expected.inputs, 'inputs');
  _expectSameValues(actual.outputs, expected.outputs, 'outputs');
  _expectSameValues(actual.variables, expected.variables, 'variables');
  _expectSameValues(actual.constants, expected.constants, 'constants');
  expect(actual.functions, hasLength(expected.functions.length));
  for (var i = 0; i < expected.functions.length; i++) {
    expect(actual.functions[i].name, expected.functions[i].name);
    expect(actual.functions[i].kind, expected.functions[i].kind);
    _expectSameLines(
      actual.functions[i].body,
      expected.functions[i].body,
      'function ${expected.functions[i].name}',
    );
  }
  _expectSameLines(actual.lines, expected.lines, 'program');
}

void main() {
  final v3 = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();
  final legacy = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();

  group('a script the app wrote reopens as its own source', () {
    test('draft -> write -> reopen yields the same lines and declarations, and the '
        'second write is byte-identical', () async {
      final draft = _authoredDraft();
      final first = await _write(draft);
      final record = ScriptSourceRecord.of(
        draft,
        bodyHash: scriptBodyHash(first),
      );

      final reopened = reopenStoredScript(
        image: first,
        fileName: _file,
        record: record,
      );
      _expectSameDraft(reopened, draft);

      final second = await _write(reopened);
      expect(
        second,
        equals(first),
        reason: 'the same source compiles to the same body',
      );
    });

    test('the record is a snapshot: editing the open draft does not move it', () async {
      final draft = _authoredDraft();
      final first = await _write(draft);
      final record = ScriptSourceRecord.of(
        draft,
        bodyHash: scriptBodyHash(first),
      );
      draft.lines.clear();
      draft.inputs.first.name = 'edited';

      final reopened = reopenStoredScript(
        image: first,
        fileName: _file,
        record: record,
      );
      expect(reopened.inputs.first.name, 'level');
      expect(reopened.lines, hasLength(3));
    });
  });

  group('a body that is not the one the app wrote is refused by name', () {
    test('a changed v3 body is refused, never opened as a stale draft', () async {
      final draft = _authoredDraft();
      final first = await _write(draft);
      final record = ScriptSourceRecord.of(
        draft,
        bodyHash: scriptBodyHash(first),
      );
      // One byte inside the body: the header still parses, so this is exactly the case the hash
      // exists for - the stored file is a valid v3 image the app did not write.
      final changed = Uint8List.fromList(first);
      changed[40] = changed[40] ^ 0xFF;
      expect(scriptBodyHash(changed), isNot(record.bodyHash));

      expect(
        () => reopenStoredScript(
          image: changed,
          fileName: _file,
          record: record,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains(_file),
              contains('no longer describes the stored file'),
              contains('changed or written outside the app'),
              isNot(contains('cannot recover a source draft')),
            ),
          ),
        ),
      );
    });

    test('a record for another body is refused too', () async {
      // The record describes the app's authored body; the file on the device is a different,
      // perfectly valid v3 image (xmas's frozen access-form body).
      final record = ScriptSourceRecord.of(
        _authoredDraft(),
        bodyHash: scriptBodyHash(await _write(_authoredDraft())),
      );
      expect(
        () => reopenStoredScript(image: v3, fileName: _file, record: record),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(contains(_file), contains('no longer describes the stored file')),
          ),
        ),
      );
    });

    test('a foreign v3 body with no record keeps the by-name refusal', () {
      expect(
        () => reopenStoredScript(image: v3, fileName: 'SCR_000', record: null),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('SCR_000'),
              contains('v3 script image'),
              contains('cannot recover a source draft'),
            ),
          ),
        ),
      );
    });

    test('a previous-generation body with no record still decodes', () async {
      final draft = reopenStoredScript(
        image: legacy,
        fileName: 'SCR_000',
        record: null,
      );
      expect(draft.lines, isNotEmpty);
      expect(await _write(draft), equals(v3));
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
      final draft = _authoredDraft();
      final image = await _write(draft);
      final record = ScriptSourceRecord.of(
        draft,
        bodyHash: scriptBodyHash(image),
      );

      await ScriptSourceStore(file: file).put(_device, _file, record);
      expect(file.existsSync(), isTrue, reason: 'the source is on disk');
      final onDisk = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(onDisk['version'], scriptSourceStoreVersion);

      final reopened = ScriptSourceStore(file: file);
      await reopened.load();
      final loaded = reopened.lookup(_device, _file);
      expect(loaded, isNotNull, reason: 'a fresh instance reads what was saved');
      expect(loaded!.bodyHash, record.bodyHash);
      _expectSameDraft(
        reopenStoredScript(image: image, fileName: _file, record: loaded),
        draft,
      );
      // Another device, or another file name, is a different source.
      expect(reopened.lookup(_device, _otherFile), isNull);
      expect(
        reopened.lookup(scriptSourceDeviceKey(deviceId: 3), _file),
        isNull,
      );
    });

    test('a write reads the stored entries first, so it cannot drop them', () async {
      final draft = _authoredDraft();
      final record = ScriptSourceRecord.of(
        draft,
        bodyHash: scriptBodyHash(v3),
      );
      await ScriptSourceStore(file: file).put(_device, _file, record);

      // A fresh, unloaded instance: put() has to load the file before adding its entry.
      await ScriptSourceStore(file: file).put(_device, _otherFile, record);

      final check = ScriptSourceStore(file: file);
      await check.load();
      expect(check.lookup(_device, _file), isNotNull);
      expect(check.lookup(_device, _otherFile), isNotNull);
    });

    test('a removal is persisted, and a record this version cannot read is no '
        'record at all', () async {
      final draft = _authoredDraft();
      final record = ScriptSourceRecord.of(
        draft,
        bodyHash: scriptBodyHash(v3),
      );
      final store = ScriptSourceStore(file: file);
      await store.put(_device, _file, record);
      await store.remove(_device, _file);
      final reloaded = ScriptSourceStore(file: file);
      await reloaded.load();
      expect(reloaded.lookup(_device, _file), isNull);

      // A store written by a later version is not half-read: the entry yields nothing, and the
      // reopening path then refuses the body by name exactly as it did before the store existed.
      file.writeAsStringSync(
        jsonEncode({
          'version': scriptSourceStoreVersion + 1,
          'sources': {'$_device|$_file': record.toJson()},
        }),
      );
      final unreadable = ScriptSourceStore(file: file);
      await unreadable.load();
      expect(unreadable.lookup(_device, _file), isNull);
      expect(
        () => reopenStoredScript(
          image: v3,
          fileName: _file,
          record: unreadable.lookup(_device, _file),
        ),
        throwsA(isA<FormatException>()),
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
