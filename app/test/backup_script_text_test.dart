/// A setup archive carries a script's TEXT, and a restore compiles it (`Docs/App/Backup.md`
/// "Script Entry", `Docs/Services/Script Language.md:1`).
///
/// The cases this file pins, one group each:
///
///  * the hash the archive keeps is SHA-256 (two published vectors, so every equality below means
///    something);
///  * a text authored once -> archive -> read -> compile gives the SAME image sha256, both quoted,
///    and the archive carries the document, its slot, its Properties words and the link names as
///    written - never the image, never the old line tables;
///  * a restore compiles that text and writes exactly the image the plan compared, byte for byte;
///  * an archive written BEFORE the text form opens, its structured model is converted to text
///    once (quoted), it is re-saved as a text archive, and the image before/after is quoted - the
///    one difference is the code generator, not the program;
///  * the xmas archive's script (which names a Register read the language has no statement for)
///    keeps its structured form and restores to exactly the bytes it always did;
///  * a text edited by hand in the archive is refused by kind before anything is written.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/backup_script.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart' show scriptBodyHash;
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_document.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart';

import 'support/restore_core.dart';
import 'support/restore_script_fixtures.dart';

/// The device metadata the compile resolves a `@Panel.Lux` against (`Script Language.md:104`):
/// two scalar fields, `@6.2.2` and `@6.2.4` (type 6, instance 2, fields 2 and 4).
const Map<String, ScriptFieldBinding> panel = {
  'Panel.Lux': ScriptFieldBinding(
    target: 0x01820200, // type 6, instance 2, field 2, key 0
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Panel.Brightness': ScriptFieldBinding(
    target: 0x01820400, // type 6, instance 2, field 4
    name: 'Brightness',
    type: 0x06,
    size: 4,
  ),
};

/// The document the round trip is about: an alias, a counter, a loop that stores a brightness into
/// the field. Written by hand in the language (`Script Language.md:92-104`).
const String authoredText =
    'lux := @Panel.Lux\n'
    'number steps\n'
    'steps = 0\n'
    'while (lux < 10):\n'
    '\tsteps = (steps + 1)\n'
    '@Panel.Brightness = (lux * 10)\n'
    'end\n';

/// The same document with the links named the way a converted archive writes them: by number
/// (`script_document.dart`'s `_fieldText`). The restore compiles THIS, so a link that moved on the
/// target is refused by name rather than resolved to whatever field sits at that index.
const String numberedText =
    'lux := @6.2.2\n'
    'number steps\n'
    'steps = 0\n'
    'while (lux < 10):\n'
    '\tsteps = (steps + 1)\n'
    '@6.2.4 = (lux * 10)\n'
    'end\n';

/// The archive entry an authoring session saves: the document plus the facts outside it.
BackupScript authoredArchive({String text = authoredText}) => BackupScript.fromText(
  3,
  text,
  functionName: 'Panel sweep',
  properties: const ['Run on load'],
  links: const [
    BackupScriptLink(name: 'lux', target: '@Panel.Lux'),
  ],
);

/// A structured archive written before the text form: one variable and two statements, exactly
/// the JSON shape a capture of that generation produced.
Map<String, dynamic> oldFormArchive() => {
  'slot': 5,
  'function': 'Lamp',
  'properties': <String>[],
  'inputs': <Object>[],
  'outputs': <Object>[],
  'variables': [
    {'name': 'a', 'type': 'Number', 'size': 4},
  ],
  'constants': <Object>[],
  'lines': [
    {
      'destinations': [
        {'kind': 'variable', 'value': 0},
      ],
      'instruction': {'kind': 'instruction', 'category': 'Math', 'value': 0},
      'operands': [
        {'kind': 'predefine', 'subtype': 'Number', 'value': 256},
      ],
    },
    {
      'destinations': <Object>[],
      'instruction': {'kind': 'instruction', 'category': 'Flow', 'value': 6},
      'operands': <Object>[],
    },
  ],
};

/// A fake core with the file table and whole-file reads modelled: the write stages, fragments and
/// renames, and a run reads the old bytes back before it overwrites them.
class _FakeCore extends RestoreCore {
  _FakeCore()
    : super(
        modelsFileTable: true,
        answersFileReads: true,
        throwOnUnknown: true,
      );
}

RestorePlan _plan(BackupScript script, LiveDevice live) => planFromSnapshot(
  devices: [scriptArchive(id: idFromString('39.1')!, scripts: [script])],
  live: [live],
  inventories: {live.id: const LiveInventory()},
);

/// The live target carrying the two fields the document names, as a Register walk reports them:
/// the same metadata [panel] states, reached through the device rather than the editor's map.
LiveDevice panelTarget(int id) => LiveDevice(
  id: id,
  name: 'Tamu',
  capabilities: Capability.scripts,
  blocks: [
    LiveBlock(
      type: 6,
      instance: 2,
      name: 'Panel',
      isDynamic: false,
      entries: [
        LiveEntry(
          field: 2,
          key: 0,
          fieldName: 'Lux',
          keyName: 'Key 0',
          meta: const ValueInfo(type: 0x06, size: 4),
        ),
        LiveEntry(
          field: 4,
          key: 0,
          fieldName: 'Brightness',
          keyName: 'Key 0',
          meta: const ValueInfo(type: 0x06, size: 4),
        ),
      ],
    ),
  ],
);

String _sha(List<int> image) => sha256Hex(image);

/// An image's body as one line, for a diff a person can read: `PushConst const 0; Halt`.
String _body(List<int> image) =>
    _instructionText(ScriptDisassembler.disassemble(image).instructions);

String _instructionText(List<ScriptInstruction> instructions) => instructions
    .map(
      (i) => i.parameterText.isEmpty ? i.mnemonic : '${i.mnemonic} ${i.parameterText}',
    )
    .join('; ');

void main() {
  late RequestChannel? previous;

  setUp(() => previous = requestChannel);
  tearDown(() => installRequestChannel(previous));

  group('the hash the archive keeps', () {
    test('is SHA-256: the two published vectors', () {
      final empty = sha256Hex(const []);
      final abc = sha256Hex('abc'.codeUnits);
      debugPrint('sha256(""):  $empty');
      debugPrint('sha256("abc"): $abc');
      expect(empty, 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
      expect(abc, 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(sha256OfText('abc'), abc, reason: 'the archive hashes the text\'s UTF-8 bytes');
    });
  });

  group('a document round-trips: author -> archive -> read -> compile', () {
    test('the archive carries the text and the facts outside it, never the image', () {
      final archive = authoredArchive();
      final json = archive.toJson();
      debugPrint('archive script entry: ${jsonEncode(json)}');
      expect(json['text'], authoredText);
      expect(json['textSha256'], sha256OfText(authoredText));
      expect(json['slot'], 3);
      expect(json['properties'], ['Run on load']);
      expect(json['links'], [
        {'name': 'lux', 'target': '@Panel.Lux'},
      ]);
      // The old source of truth is gone, and no image travels.
      for (final key in [
        'inputs',
        'outputs',
        'variables',
        'constants',
        'lines',
        'functions',
        'image',
        'bytes',
      ]) {
        expect(json.containsKey(key), isFalse, reason: 'a text entry carries no $key');
      }

      final read = BackupScript.fromJson(
        jsonDecode(jsonEncode(json)) as Map<String, dynamic>,
      );
      expect(read.text, authoredText);
      expect(read.textFault, isNull);
      expect(read.links.single.name, 'lux');
      expect(read.links.single.target, '@Panel.Lux');
    });

    test('compile -> archive -> read -> compile is the same image sha256', () {
      final archive = authoredArchive();
      // The editor compiles the document with the file's Properties word, so the archive compiles
      // the same document the same way.
      final first = compileScriptDocument(
        authoredText,
        fields: panel,
        properties: archive.propertiesWord,
      );
      expect(first.ok, isTrue, reason: first.refusalText);
      final firstImage = first.image!;

      final read = BackupScript.fromJson(
        jsonDecode(jsonEncode(archive.toJson())) as Map<String, dynamic>,
      );
      final second = compileArchivedScript(read, fields: panel);
      expect(second.ok, isTrue, reason: second.refusalText);
      final secondImage = second.image!;

      debugPrint('archive text sha256: ${sha256OfText(authoredText)}');
      debugPrint('authored  image ${firstImage.length} B sha256 ${_sha(firstImage)}');
      debugPrint('archived  image ${secondImage.length} B sha256 ${_sha(secondImage)}');
      expect(
        _sha(secondImage),
        _sha(firstImage),
        reason: 'the document an archive carries compiles to the image it was saved from',
      );
      expect(secondImage, equals(firstImage));

      // The links as written travel beside the document, and the compile proves the same two
      // fields (the alias and the inline store).
      debugPrint('links: ${read.links.map((l) => '${l.name}=${l.target}').join(', ')}');
      expect(second.links, 2);
      // The slot and the Properties words are the setup's, and they are in the image header (the
      // compile adds the encoding bit the format sets, `Script.md` Properties bit 3).
      expect(
        ScriptDisassembler.readHeader(secondImage).properties,
        archive.propertiesWord | ScriptImageProperties.encoding,
        reason: 'slot 3 in bits 8-15 and "Run on load" in bit 1',
      );
    });

    test('a restore writes exactly the image the plan compared', () async {
      final archive = authoredArchive();
      final core = _FakeCore();
      // The target carries the fields the document names, which is where a restore's compile
      // resolves a link from (`scriptFieldsForLive`).
      final live = panelTarget(0x2711);
      installRequestChannel(core);

      final plan = _plan(archive, live);
      final item = plan.items.single;
      expect(item.ready, isTrue, reason: item.issue);
      final planned = item.compiledScript!.image;
      final expected = compileScriptDocument(
        authoredText,
        fields: panel,
        properties: archive.propertiesWord,
      );
      debugPrint('planned   image sha256 ${_sha(planned)}');
      debugPrint(
        'text      image sha256 ${_sha(expected.image!)}, '
        'refusal "${expected.refusalText}"',
      );
      expect(planned, equals(expected.image));

      final result = await applyRestorePlan(plan);
      expect(result.failed, 0, reason: result.failures.toString());
      final written = core.files['SCR_003']!;
      debugPrint('written   image sha256 ${_sha(written)}');
      expect(written, equals(planned), reason: 'the write uploaded the compared image');
      // The header a loader checks: a v3 body, at the slot the archive names.
      final header = ScriptDisassembler.readHeader(written);
      expect(header.properties & ScriptImageProperties.encoding, isNot(0));
      expect(
        (header.properties >> 8) & 0xFF,
        3,
        reason: 'the definition\'s slot is the archive\'s, bits 8-15',
      );
    });
  });

  group('an archive written before the text form', () {
    test('opens, converts to text once, and re-saves as a text archive', () {
      final read = BackupScript.fromJson(oldFormArchive());
      expect(read.text, isNull);
      expect(read.hasStructuredForm, isTrue);

      final source = read.convertedText();
      debugPrint('converted source:\n$source--- end ---');
      expect(source, 'number a\na = 1\nend\n');

      final before = compileScript(read.toDraft()).image;
      final after = compileArchivedScript(read).image!;
      debugPrint('before (draft compile) ${before.length} B sha256 ${_sha(before)}');
      debugPrint('after  (text  compile) ${after.length} B sha256 ${_sha(after)}');

      // Re-saved: the same source, as the text form. The old line tables are gone.
      final saved = BackupScript.fromText(read.slot, source);
      final json = saved.toJson();
      expect(json['text'], source);
      expect(json.containsKey('lines'), isFalse);
      final reread = BackupScript.fromJson(json);
      final again = compileArchivedScript(reread).image!;
      debugPrint('re-read (text compile) ${again.length} B sha256 ${_sha(again)}');
      expect(again, equals(after), reason: 'a re-saved archive compiles to its own text\'s image');

      // The image changed by ONE instruction: the document's compile lays out the program the text
      // states, while the draft compile of a previous-generation body carries the `Yield` the old
      // encoder wrote at the back edge. Same program, one fewer instruction; both are v3 bodies.
      expect(before.length - after.length, 4);
      expect(
        ScriptDisassembler.readHeader(after).instructionCount,
        ScriptDisassembler.readHeader(before).instructionCount - 1,
      );
      final oldBody = _body(before);
      final newBody = _body(after);
      debugPrint('before body: $oldBody');
      debugPrint('after  body: $newBody');
      expect(newBody, 'PushConst const 0; Store cell 0; Halt');
      expect(
        oldBody,
        'PushConst const 0; IntToNumber; Store cell 0; Halt',
        reason: 'the draft compile converts the literal for an untyped cell; the text compile '
            'types it from the declaration',
      );
    });

    test('the xmas archive\'s script keeps the model and restores the bytes it always did', () {
      final legacy = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();
      final archived = BackupScript.fromImage(0, legacy);
      debugPrint('xmas entry text: ${archived.text == null ? '(none)' : 'present'}');
      expect(archived.text, isNull, reason: 'the language has no statement for a Register read');
      expect(
        () => archived.convertedText(),
        throwsA(
          isA<ScriptDocumentRefusal>().having(
            (e) => e.name,
            'name',
            ScriptDocumentFaults.noText,
          ),
        ),
      );

      final before = compileScript(archived.toDraft()).image;
      final after = compileArchivedScript(archived).image!;
      debugPrint('xmas before ${before.length} B sha256 ${_sha(before)}');
      debugPrint('xmas after  ${after.length} B sha256 ${_sha(after)}');
      expect(after, equals(before), reason: 'an old archive is not made unreadable');
    });
  });

  group('a text edited by hand in the archive', () {
    test('is refused by kind, and nothing is written', () async {
      final json = authoredArchive().toJson();
      // One digit changed in the archive's own text.
      json['text'] = (json['text'] as String).replaceFirst('steps = 0', 'steps = 1');
      final read = BackupScript.fromJson(json);
      expect(read.textFault, ScriptArchiveFaults.textHash);
      debugPrint('refusal: ${read.textFaultText}');

      final core = _FakeCore();
      installRequestChannel(core);
      final plan = _plan(read, scriptTarget(id: 0x2711));
      final item = plan.items.single;
      debugPrint('plan issue: ${item.issue}');
      expect(item.ready, isFalse);
      expect(item.issue, contains('SCRIPT_ARCHIVE_TEXT_HASH'));
      expect(item.compiledScript, isNull);
      expect(item.selected, isFalse);

      final result = await applyRestorePlan(plan);
      debugPrint('run reason: ${result.reasons.single.code}');
      expect(result.failed, 1);
      expect(result.written, 0);
      expect(result.reasons.single.code, contains('SCRIPT_ARCHIVE_TEXT_HASH'));
      expect(result.reasons.single.subject, contains('SCR_003'));
      // Zero storage writes: no create, no fragment - the archive was refused, not half-restored.
      expect(
        core.sent.where(
          (c) =>
              c.service == ServiceType.storage && (c.cid == 1 || c.cid == 6),
        ),
        isEmpty,
      );
      expect(core.files, isEmpty);
    });
  });

  group('capture', () {
    test('a script the app wrote is archived from its recorded source, as text', () {
      final draft = ScriptDraft(
        functionName: 'Lamp',
        variables: [ScriptDraftValue(name: 'a', type: DataType.number)],
        lines: [
          ScriptLine(
            destinations: [ScriptSymbol.variable(0)],
            instruction: ScriptSymbol.instruction(catMath, 0),
            operands: [ScriptSymbol.predefine(preNumber, 256)],
          ),
          ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6)),
        ],
      );
      // The body the device holds is the TEXT compile's, which is what the editor's save writes
      // and what a source record states: the record and the body have to be one program.
      final text = printScriptDraft(draft);
      final body = compileScriptDocument(text).image!;
      final record = ScriptSourceRecord.fromText(
        text,
        bodyHash: scriptBodyHash(body),
        functionName: draft.functionName,
      );
      expect(record, isNotNull);
      BackupFile file(List<int> bytes) => BackupFile(
        name: 'SCR_005',
        kind: 'Script',
        data: base64Encode(bytes),
      );

      final source = recordedScriptSource(file(body), record);
      expect(source, isNotNull, reason: 'the record still describes these bytes');
      debugPrint('captured from the record:\n${source!.text}--- end ---');
      expect(source.text, 'number a\na = 1\nend\n');
      expect(source.slot, 5, reason: 'the archive names the file it restores');

      // A body whose bytes no longer hash to the record is not archived from it.
      final changed = ScriptDraft(
        functionName: 'Lamp',
        variables: [ScriptDraftValue(name: 'a', type: DataType.number)],
        lines: [
          ScriptLine(
            destinations: [ScriptSymbol.variable(0)],
            instruction: ScriptSymbol.instruction(catMath, 0),
            operands: [ScriptSymbol.predefine(preNumber, 512)],
          ),
          ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6)),
        ],
      );
      final other = compileScriptDocument(printScriptDraft(changed)).image!;
      expect(other, isNot(equals(body)));
      expect(recordedScriptSource(file(other), record), isNull);
      expect(recordedScriptSource(file(body), null), isNull);
    });

    test('a script the language can state is archived as its text', () {
      final draft = ScriptDraft(
        functionName: 'Lamp',
        variables: [ScriptDraftValue(name: 'a', type: DataType.number)],
        lines: [
          ScriptLine(
            destinations: [ScriptSymbol.variable(0)],
            instruction: ScriptSymbol.instruction(catMath, 0),
            operands: [ScriptSymbol.predefine(preNumber, 256)],
          ),
          ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6)),
        ],
      );
      final archived = BackupScript.fromDocument(5, draft);
      debugPrint('captured text:\n${archived.text}--- end ---');
      expect(archived.text, 'number a\na = 1\nend\n');
      expect(archived.textSha256, sha256OfText(archived.text!));
    });

    test('a script the language cannot state keeps the model', () {
      final legacy = File('test/fixtures/xmas/SCR_000.bin').readAsBytesSync();
      final archived = BackupScript.fromImage(0, legacy);
      expect(archived.text, isNull);
      expect(archived.hasStructuredForm, isTrue);
      expect(archived.toJson().containsKey('lines'), isTrue);
    });
  });

  group('the converted document of a numbered archive', () {
    test('compiles to the same program as the one written by name', () {
      // The paren source a converted archive writes uses numbers; the compile resolves a number
      // against the same metadata, so both documents are one program. The images differ only in
      // the description block, which records the names the text used (`script_description.dart`).
      final byName = compileScriptDocument(authoredText, fields: panel);
      final byNumber = compileScriptDocument(numberedText, fields: panel);
      expect(byName.ok, isTrue, reason: byName.refusalText);
      expect(byNumber.ok, isTrue, reason: byNumber.refusalText);
      debugPrint('by name   sha256 ${_sha(byName.image!)}');
      debugPrint('by number sha256 ${_sha(byNumber.image!)}');
      final a = ScriptDisassembler.disassemble(byName.image!);
      final b = ScriptDisassembler.disassemble(byNumber.image!);
      debugPrint('by name   body: ${_instructionText(a.instructions)}');
      debugPrint('by number body: ${_instructionText(b.instructions)}');
      expect(
        _instructionText(b.instructions),
        _instructionText(a.instructions),
      );
      expect(b.dataWords, a.dataWords);
      expect(b.links.length, a.links.length);
    });
  });
}
