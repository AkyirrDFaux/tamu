/// The description block's alias records: what a script called each field, the field's `BlockInfo`,
/// its length in cells and both names as stored (`Docs/Services/Script.md` "Description Block" and
/// `script_description.dart`, which states the payload this app writes).
///
/// Three things are proven here, and each is a rule the card states:
///
///  * **The record is the id, not the name.** A field is keyed by its `BlockInfo` word, so a setup
///    that renames a block or a field still resolves, and the stored names ride along as
///    decoration for the reader.
///  * **One entry per alias.** A `sync` binding writes a read record and a write record but one
///    alias record, because the field is one field and direction no longer decides anything.
///  * **The views degrade, never guess.** With no verified description both views print the
///    numeric form (`block6.f2`), and with one they print `@Block.Field`.
library;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_emitter.dart';
import 'package:tamuapp/core/script_readable.dart';
import 'package:tamuapp/ui/script_bytecode_view.dart';
import 'package:tamuapp/ui/theme.dart';

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) | ((instance & 0x3F) << 16) | ((field & 0xFF) << 8) | (key & 0xFF);

/// The three aliases the card names: a scalar, a four-cell struct and a field the text only ever
/// writes inline, so it has no name of its own.
final int luxInfo = blockInfo(6, 2, 2);
final int sampleInfo = blockInfo(6, 2, 3);
final int windowInfo = blockInfo(6, 2, 4);

List<ScriptDescriptionEntry> threeAliases() => [
  ScriptDescriptionEntry.alias(
    blockInfo: luxInfo,
    count: 1,
    name: 'lux',
    fieldName: 'Lux',
    blockName: 'Panel',
  ),
  ScriptDescriptionEntry.alias(
    blockInfo: sampleInfo,
    count: 4,
    name: 's',
    fieldName: 'Sample',
    blockName: 'Panel',
  ),
  // `@Panel.Brightness = 100` in the text: the field is written where the line stands and never
  // declared, so the record carries the field's name and an empty alias name.
  ScriptDescriptionEntry.alias(
    blockInfo: windowInfo,
    count: 1,
    name: '',
    fieldName: 'Brightness',
    blockName: 'Panel',
  ),
];

/// An image carrying [description] over a body that reads each of the three
/// fields once, through its link.
ScriptSource _source({
  ScriptSourceDescription? description,
  List<ScriptSourceBinding>? bindings,
}) => ScriptSource(
  cellCount: 8,
  localCellCount: 8,
  stackDepth: 8,
  instructions: const [
    // One `ReadField` per field, each carrying its link index and a cell count
    // on the access operand; the value is dropped, which is the shape
    // `script_readable.dart` folds into one `read @Block.Field` line.
    ScriptSourceInstruction(0x81, 0x0001),
    ScriptSourceInstruction(0xC0),
    ScriptSourceInstruction(0x81, 0x0104),
    ScriptSourceInstruction(0xC0),
    ScriptSourceInstruction(0x81, 0x0201),
    ScriptSourceInstruction(0xC0),
    ScriptSourceInstruction(0x46),
  ],
  entryTable: const [],
  bindings:
      bindings ??
      [
        ScriptSourceBinding(target: luxInfo, length: 4),
        ScriptSourceBinding(target: sampleInfo, length: 16),
        ScriptSourceBinding(target: windowInfo, length: 4),
      ],
  libraries: const [],
  loadOnBoot: false,
  runOnLoad: false,
  functionLibrary: false,
  slot: 0,
  constantFileId: scriptNoConstantFile,
  description: description,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the payload', () {
    test('three aliases round-trip, and the bytes they cost are stated', () {
      final payload = ScriptDescription.encodePayload(threeAliases());
      debugPrint('alias payload: ${payload.length} B for three aliases '
          '(record = 10 B + alias name + field name + block name)');
      // One version byte and three records: 10 + 3 + 3 + 5, 10 + 1 + 6 + 5, 10 + 0 + 10 + 5.
      expect(payload.length, 1 + 21 + 22 + 25);

      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.entries(threeAliases())),
      );
      final block = ScriptDescription.read(image);
      expect(block, isNotNull);
      expect(block!.problem, isNull, reason: block.problem ?? '');
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');
      expect(block.version, scriptDescriptionVersion);

      final aliases = block.fieldAliases;
      expect(aliases.keys.toSet(), {luxInfo, sampleInfo, windowInfo});

      final lux = aliases[luxInfo]!;
      expect(lux.name, 'lux');
      expect(lux.fieldName, 'Lux');
      expect(lux.blockName, 'Panel');
      expect(lux.length, 1);
      expect(lux.blockType, 6);
      expect(lux.blockInstance, 2);
      expect(lux.fieldIndex, 2);
      expect(lux.atLabel, '@Panel.Lux');

      final sample = aliases[sampleInfo]!;
      expect(sample.length, 4, reason: 'a four-cell struct alias states its count');
      expect(sample.atLabel, '@Panel.Sample');

      // The inline-only field still has a record: the disassembler has to name the field even
      // when the text never named it.
      final window = aliases[windowInfo]!;
      expect(window.name, isEmpty);
      expect(window.fieldName, 'Brightness');
      expect(window.atLabel, '@Panel.Brightness');
      expect(block.aliasNames.keys, {luxInfo, sampleInfo});
      expect(block.aliasLabels[windowInfo], '@Panel.Brightness');
      expect(block.fieldLengths[sampleInfo], 4);

      // The block itself: the four-byte hash and the payload.
      final header = ScriptDisassembler.readHeader(image);
      debugPrint('description block: ${header.descriptionLength} B');
      expect(header.descriptionLength, 4 + payload.length);
    });

    test('a 256-cell and a 300-cell alias state their true lengths', () {
      final bigInfo = blockInfo(6, 2, 7);
      final largerInfo = blockInfo(6, 2, 8);
      final image = ScriptEmitter.emit(
        _source(
          description: ScriptSourceDescription.entries([
            ScriptDescriptionEntry.alias(
              blockInfo: bigInfo,
              count: 256,
              name: 'big',
              fieldName: 'Big',
              blockName: 'Panel',
            ),
            ScriptDescriptionEntry.alias(
              blockInfo: largerInfo,
              count: 300,
              name: 'larger',
              fieldName: 'Larger',
              blockName: 'Panel',
            ),
          ]),
        ),
      );
      final block = ScriptDescription.read(image)!;
      expect(block.problem, isNull, reason: block.problem ?? '');
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');
      final aliases = block.fieldAliases;
      debugPrint('alias counts decode: 256 -> ${aliases[bigInfo]!.length} cells, '
          '300 -> ${aliases[largerInfo]!.length} cells');
      // A one-byte count wrapped these to 0 and 44; the uint16 states them.
      expect(aliases[bigInfo]!.length, 256);
      expect(aliases[largerInfo]!.length, 300);
      expect(block.fieldLengths[bigInfo], 256, reason: 'the view states the true length');
      expect(block.fieldLengths[largerInfo], 300);
    });

    test('the encoder refuses a count the record cannot state, never clamping it', () {
      expect(
        () => ScriptDescription.encodePayload([
          ScriptDescriptionEntry.alias(
            blockInfo: 0x01820700,
            count: scriptDescriptionAliasMaxCells + 1,
            name: 'tooBig',
            fieldName: 'Too big',
          ),
        ]),
        throwsA(
          isA<ArgumentError>().having(
            (error) => error.message.toString(),
            'message',
            contains('cannot name 65536 cells'),
          ),
        ),
      );
      // The largest count the record states still round-trips: the ceiling is the record's own.
      final maxInfo = blockInfo(6, 2, 9);
      final image = ScriptEmitter.emit(
        _source(
          description: ScriptSourceDescription.entries([
            ScriptDescriptionEntry.alias(
              blockInfo: maxInfo,
              count: scriptDescriptionAliasMaxCells,
              name: 'max',
              fieldName: 'Max',
            ),
          ]),
        ),
      );
      final block = ScriptDescription.read(image)!;
      debugPrint('alias max count decodes: ${block.fieldAliases[maxInfo]!.length} cells');
      expect(block.fieldAliases[maxInfo]!.length, scriptDescriptionAliasMaxCells);
    });

    test('a version-2 payload still reads, and carries no aliases', () {
      final payload = ScriptDescription.encodePayload(const [
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 3,
          name: 'timer',
        ),
      ]);
      // A file the previous app wrote: the same record layout under version 2.
      payload[0] = 2;
      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.payload(payload)),
      );
      final block = ScriptDescription.read(image)!;
      expect(block.problem, isNull, reason: block.problem ?? '');
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');
      expect(block.cellNames[3], 'timer');
      expect(block.fieldAliases, isEmpty);
    });

    test('a version-3 payload with a 255-cell alias still reads', () {
      const blockWord = 0x01820700;
      const aliasName = 'big';
      const fieldName = 'Big';
      const blockName = 'Panel';
      // Exactly the record the app wrote before version 4: kind 5, the `BlockInfo` word, a
      // ONE-byte cell count, then the three name lengths and the names.
      final payload = <int>[
        3,
        5,
        blockWord & 0xFF,
        (blockWord >> 8) & 0xFF,
        (blockWord >> 16) & 0xFF,
        (blockWord >> 24) & 0xFF,
        255,
        aliasName.length,
        fieldName.length,
        blockName.length,
        ...aliasName.codeUnits,
        ...fieldName.codeUnits,
        ...blockName.codeUnits,
      ];
      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.payload(payload)),
      );
      final decoded = ScriptDescription.read(image)!;
      debugPrint('version-3 alias count decodes: '
          '${decoded.fieldAliases[blockWord]!.length} cells');
      expect(decoded.version, 3);
      expect(decoded.problem, isNull, reason: decoded.problem ?? '');
      expect(decoded.isVerified, isTrue, reason: decoded.refusal ?? '');
      expect(decoded.fieldAliases[blockWord]!.length, 255);
      expect(decoded.fieldAliases[blockWord]!.atLabel, '@Panel.Big');
    });

    test('an alias record under version 2 is refused by name, not half read', () {
      final payload = ScriptDescription.encodePayload(threeAliases())..[0] = 2;
      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.payload(payload)),
      );
      final block = ScriptDescription.read(image)!;
      expect(block.problem, contains('version 2 does not carry'));
      expect(block.entries, isEmpty);
      expect(block.isVerified, isFalse);
    });

    test('the hash covers the body below it, so a stale description is detected', () {
      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.entries(threeAliases())),
      );
      final header = ScriptDisassembler.readHeader(image);
      final verified = ScriptDescription.read(image)!;
      expect(verified.isVerified, isTrue);

      // The hash is over the file's bytes through the last binding record (`Script.md:278`), so
      // a body edited after the block was written no longer matches it: the metadata is stale and
      // none of it is used. A block's own bytes are outside its hash by construction - a hash
      // cannot cover itself - so what this proves is that a description can never be trusted for
      // a body it was not written for.
      final bodyEdited = List<int>.of(image);
      bodyEdited[32] ^= 0x01;
      final stale = ScriptDescription.read(bodyEdited)!;
      expect(stale.isVerified, isFalse);
      expect(stale.computedHash, isNot(verified.bodyHash));
      expect(stale.refusal, contains('hashes to'));
      // A view never names anything from a block it cannot trust.
      final staleView = ScriptReadable.build(
        image: bodyEdited,
        disassembly: ScriptDisassembler.disassemble(bodyEdited),
      );
      expect(staleView.mode, ScriptReadableMode.rawOnly);
      expect(staleView.fieldAliases, isEmpty);
      expect(staleView.nameOfField(luxInfo), 'block6.f2.2.0');
      expect(staleView.reason, contains('hashes to'));
      expect(header.descriptionOffset, greaterThan(32));
    });


    test('no description block reads as null, never as empty metadata', () {
      final image = ScriptEmitter.emit(_source());
      expect(ScriptDescription.read(image), isNull);
      expect(ScriptDisassembler.readHeader(image).descriptionLength, 0);
    });

    test('a block with no stored block name still labels the field structurally', () {
      final image = ScriptEmitter.emit(
        _source(
          description: const ScriptSourceDescription.entries([
            ScriptDescriptionEntry.alias(
              blockInfo: 0x01820200,
              count: 1,
              name: 'lux',
              fieldName: 'Lux',
            ),
          ]),
        ),
      );
      final block = ScriptDescription.read(image)!;
      expect(block.aliasLabels[0x01820200], '@block6.2.Lux');
    });
  });

  group('the compile records it', () {
    const fields = {
      'Panel.Lux': ScriptFieldBinding(
        target: 0x01820200,
        name: 'Lux',
        type: 0x06, // Number
        size: 4,
      ),
      'Panel.Lux_value': ScriptFieldBinding(
        target: 0x01820500,
        name: 'Lux value',
        type: 0x06,
        size: 4,
      ),
      'Panel.Gain': ScriptFieldBinding(
        target: 0x01820600,
        name: 'Gain',
        type: 0x06,
        size: 4,
      ),
      'Panel.Sample': ScriptFieldBinding(
        target: 0x01820300,
        name: 'Sample',
        type: 0x0104, // vector<4>: the shape is in the type code
        size: 16,
      ),
    };

    test('a scalar alias and a four-cell struct alias are both recorded', () {
      // Both aliases are USED: a declaration the body never reads or writes has no link, and an
      // alias record with no link to name is not written (the pass at `_usedAliases`).
      const text = 'struct Sample:\n'
          '\tnumber x\n'
          '\tnumber y\n'
          '\tnumber width\n'
          '\tnumber height\n'
          'lux := @Panel.Lux\n'
          's := @Panel.Sample\n'
          'number total\n'
          'total = lux\n'
          's = s\n';
      final compiled = compileScriptText(text, fields: fields).compiled!;
      final block = ScriptDescription.read(compiled.image)!;
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');

      final aliases = block.fieldAliases;
      expect(aliases[0x01820200]?.name, 'lux');
      expect(aliases[0x01820200]?.length, 1);
      expect(aliases[0x01820200]?.atLabel, '@Panel.Lux');
      expect(aliases[0x01820300]?.name, 's');
      expect(aliases[0x01820300]?.length, 4);
      expect(aliases[0x01820300]?.atLabel, '@Panel.Sample');

      // The names as STORED: the underscore in the text is a space on the device.
      // (The compile's own record is what a text is rebuilt from.)
      final stored = compileScriptText(
        'lux := @Panel.Lux_value\nnumber x\nx = lux\n',
        fields: fields,
      ).compiled!;
      final folded = ScriptDescription.read(stored.image)!;
      expect(folded.fieldAliases[0x01820500]?.fieldName, 'Lux value');
      expect(folded.fieldAliases[0x01820500]?.atLabel, '@Panel.Lux value');
    });

    test('an alias the body never uses carries no description entry', () {
      // `spare` is declared and never read or written: no link, no address entry, and no name
      // invented for a field the script does not touch.
      const text = 'lux := @Panel.Lux\n'
          'spare := @Panel.Lux_value\n'
          'number total\n'
          'total = lux\n';
      final compiled = compileScriptText(text, fields: fields).compiled!;
      expect(compiled.source.bindings, hasLength(1), reason: 'one link, for the one use');
      final block = ScriptDescription.read(compiled.image)!;
      expect(block.fieldAliases[0x01820200]?.name, 'lux');
      expect(block.fieldAliases[0x01820500], isNull);

      // The same program with `spare` used records both, so the difference is the reference.
      const used = 'lux := @Panel.Lux\n'
          'spare := @Panel.Lux_value\n'
          'number total\n'
          'total = lux\n'
          'total = spare\n';
      final both = compileScriptText(used, fields: fields).compiled!;
      final bothBlock = ScriptDescription.read(both.image)!;
      expect(bothBlock.fieldAliases[0x01820500]?.name, 'spare');
    });

    test('a binding larger than the alias record can state is refused by name', () {
      const hugeFields = {
        'Panel.Huge': ScriptFieldBinding(
          target: 0x01820900,
          name: 'Huge',
          type: 0x01FF, // vector<255>
          size: 0x40000, // 65,536 cells x 4 B, past what the alias record can state
        ),
      };
      try {
        compileScriptText(
          'huge := @Panel.Huge\nnumber x\nx = 1\n',
          fields: hugeFields,
        );
        fail('the compile wrote an alias record for a 65,536-cell field');
      } on ScriptCompileRefused catch (refused) {
        debugPrint('compile refusal: ${refused.text}');
        expect(refused.fault, ScriptCompileFault.bindingTooLarge);
        expect(refused.item, 1, reason: 'the refusal carries the binding line');
        expect(refused.text, contains('cannot state more than 65535 cells'));
        expect(refused.text, contains('"huge"'));
      }
    });

    test('an alias used to read and to write is one entry over one link', () {
      const text = 'g := @Panel.Gain\nnumber x\ng = 1\nx = g\n';
      final compiled = compileScriptText(text, fields: fields).compiled!;
      // The body carries one access per use of the name, and ONE link: an alias
      // is the field's address, not a copy of it (Script Language.md:92).
      expect(compiled.source.bindings, hasLength(1));
      expect(compiled.source.bindings.single.target, 0x01820600);
      expect(compiled.source.bindings.single.length, 4);
      // The metadata keeps ONE entry: the field is one field.
      final block = ScriptDescription.read(compiled.image)!;
      expect(block.fieldAliases, hasLength(1));
      expect(block.fieldAliases[0x01820600]?.name, 'g');
      // A field the script only reads still has one entry and one link.
      const reads = 'lux := @Panel.Lux\nnumber x\nx = lux\n';
      final readOnly = compileScriptText(reads, fields: fields).compiled!;
      expect(readOnly.source.bindings, hasLength(1));
      expect(ScriptDescription.read(readOnly.image)!.fieldAliases, hasLength(1));
    });
  });

  group('both views print them by name', () {
    late ScriptReadable named;
    late ScriptReadable unnamed;

    setUpAll(() {
      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.entries(threeAliases())),
      );
      named = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
      );
      final bare = ScriptEmitter.emit(_source());
      unnamed = ScriptReadable.build(
        image: bare,
        disassembly: ScriptDisassembler.disassemble(bare),
      );
    });

    test('the readable view names the field it reads', () {
      expect(named.mode, ScriptReadableMode.named);
      final lines = [for (final line in named.lines) line.text];
      debugPrint('readable lines: $lines');
      expect(lines, contains('read @Panel.Lux → 1 value'));
      expect(lines, contains('read @Panel.Sample → 4 values'));
      expect(lines, contains('read @Panel.Brightness → 1 value'));
      expect(named.nameOfField(luxInfo), '@Panel.Lux');
      expect(named.nameOfField(sampleInfo), '@Panel.Sample');
    });

    test('the raw table gets a label per field parameter', () {
      expect(named.fieldLabelsByOffset, {
        0x0001: '@Panel.Lux',
        0x0104: '@Panel.Sample',
        0x0201: '@Panel.Brightness',
      });
    });

    test('with the description gone, both views fall back to the numeric form', () {
      expect(unnamed.mode, ScriptReadableMode.rawOnly);
      expect(unnamed.lines, isEmpty);
      expect(unnamed.fieldLabelsByOffset, isEmpty);
      expect(unnamed.nameOfField(luxInfo), 'block6.f2.2.0');
      expect(
        unnamed.reason,
        contains('no description block'),
        reason: unnamed.reason ?? '',
      );
    });
  });

  group('the raw bytecode table', () {
    Future<void> pump(
      WidgetTester tester, {
      Map<int, String> labels = const {},
    }) async {
      final image = ScriptEmitter.emit(
        _source(description: ScriptSourceDescription.entries(threeAliases())),
      );
      tester.view.physicalSize = const Size(800, 360);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: Insets.page,
              child: ScriptBytecodeView(
                image: image,
                layout: ScriptBytecodeLayout.wide,
                fieldLabels: labels,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('the field parameter carries its @Block.Field label', (tester) async {
      await pump(tester, labels: {0x0001: '@Panel.Lux'});
      expect(tester.takeException(), isNull);
      expect(find.text('link 0, 1 cell (@Panel.Lux)'), findsOneWidget);
    });

    testWidgets('without a label the parameter stays bare', (tester) async {
      await pump(tester);
      expect(tester.takeException(), isNull);
      expect(find.text('link 0, 1 cell'), findsOneWidget);
      expect(find.textContaining('@Panel'), findsNothing);
    });
  });
}
