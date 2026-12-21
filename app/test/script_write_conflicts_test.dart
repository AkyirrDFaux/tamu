/// The setup's writer map: two scripts writing one field is a WARNING, and it never refuses.
///
/// Akyirr's rule (2026-12-06): *"only thing that could happen is the app warning you that there is a
/// possible conflict between two scripts writing to a same field... but no prevention"*. These
/// cases pin both halves: the fact is found and said with the field, the scripts and the line in
/// each, and the compile and the upload path run exactly as they do without it.
///
/// The false positives that would make the warning ignorable have a case each: two dictionary keys
/// of one field, two blocks' fields of one name, one script writing a field twice, and a script
/// that only reads.
library;

import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_source_store.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/script_write_conflicts.dart';
import 'package:tamuapp/ui/script_widgets.dart';

/// The device metadata the compile resolves a field against (`Script Language.md:104`).
///
/// The writer map itself never reads this - it compares the names the texts write - but the
/// "nothing is prevented" case compiles the conflicting pair, and a compile needs the device's
/// fields.
const Map<String, ScriptFieldBinding> deviceFields = {
  'Panel.Lux': ScriptFieldBinding(
    target: 0x01820200, // type 6 (Panel), instance 2, field 2, key 0
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Slider.Lux': ScriptFieldBinding(
    target: 0x018A0200, // type 6, instance 10 (another block of the same type), field 2
    name: 'Lux',
    type: 0x06,
    size: 4,
  ),
  'Left Eye.Field 10[3]': ScriptFieldBinding(
    target: 0x018A0303, // Texture, the entry named Size
    name: 'Field 10',
    type: 0x06,
    size: 4,
  ),
  'Left Eye.Field 10[4]': ScriptFieldBinding(
    target: 0x018A0304, // the entry named Colour 1
    name: 'Field 10',
    type: 0x06,
    size: 4,
  ),
};

ScriptWriterSource _source(int slot, String name, String text) =>
    ScriptWriterSource(slot: slot, name: name, text: text);

/// Two scripts of one setup that both write `@Panel.Lux`: slot 2 with an alias, slot 3 inline.
const ScriptWriterSource fan = ScriptWriterSource(
  slot: 2,
  name: 'Fan',
  text: 'lux := @Panel.Lux\nlux = 1\n',
);
const ScriptWriterSource fan2 = ScriptWriterSource(
  slot: 3,
  name: 'Fan 2',
  text: 'number n\nn = 2\n@Panel.Lux = n\n',
);

void main() {
  group('the writer map', () {
    test('a real conflict warns, naming the field, both slots and both lines', () {
      final map = buildScriptWriterMap([fan, fan2]);
      expect(map.conflicts, hasLength(1));
      final conflict = map.conflicts.single;
      expect(conflict.field.text, 'Panel.Lux');
      expect(conflict.writers.map((w) => w.writer.slot), [2, 3]);
      expect(conflict.writers.map((w) => w.site.line), [2, 3]);
      expect(
        conflict.text,
        'SCRIPT_WRITE_CONFLICT: @Panel.Lux is written by 2 scripts: '
        'slot 2 "Fan" (line 2), slot 3 "Fan 2" (line 3). A possible conflict and advice only: '
        'the file still compiles and the upload proceeds.',
      );
    });

    test('the editor of either script sees the conflict and names the other', () {
      final map = buildScriptWriterMap([fan, fan2]);
      expect(map.conflictsOf(2), hasLength(1));
      expect(map.conflictsOf(3), hasLength(1));
      expect(map.othersOf(2), ['slot 3 "Fan 2" (line 3)']);
      expect(map.othersOf(3), ['slot 2 "Fan" (line 2)']);
      // A script that is in no conflict is offered no card at all.
      expect(map.conflictsOf(7), isEmpty);
    });

    test('two dictionary keys of one field are two fields, not a conflict', () {
      final map = buildScriptWriterMap([
        _source(2, 'Eyes', '@Left_Eye.Field_10.Size = 1\n'),
        _source(3, 'Glow', 'c := @Left_Eye.Field_10.Colour_1\nc = 2\n'),
      ]);
      expect(map.writers.every((w) => w.mapped), isTrue);
      expect(
        map.writers.first.writes.single.field.text,
        'Left Eye.Field 10.Size',
      );
      expect(
        map.writers.last.writes.single.field.text,
        'Left Eye.Field 10.Colour 1',
      );
      expect(map.conflicts, isEmpty, reason: 'one entry each, not the field');

      // The same with keys written as the address' last component: `.3` and `.4` are two addresses
      // (the subscript spelling `[3]`/`[4]` is refused, card t_10773674).
      final byIndex = buildScriptWriterMap([
        _source(2, 'Eyes', '@Left_Eye.Field_10.3 = 1\n'),
        _source(3, 'Glow', '@Left_Eye.Field_10.4 = 2\n'),
      ]);
      expect(byIndex.conflicts, isEmpty);
    });

    test('two blocks\' fields of one name are two fields', () {
      final map = buildScriptWriterMap([
        _source(2, 'Fan', 'lux := @Panel.Lux\nlux = 1\n'),
        _source(3, 'Sliders', 'lux := @Slider.Lux\nlux = 2\n'),
      ]);
      expect(map.writers.map((w) => w.writes.single.field.text),
          ['Panel.Lux', 'Slider.Lux']);
      expect(map.conflicts, isEmpty);
    });

    test('one script writing the same field twice is its own business', () {
      final map = buildScriptWriterMap([
        _source(2, 'Fan', 'lux := @Panel.Lux\nlux = 1\nlux = 2\n'),
      ]);
      final writer = map.writers.single;
      expect(writer.writes, hasLength(2), reason: 'both stores are in the map');
      expect(writer.writes.map((w) => w.line), [2, 3]);
      expect(map.conflicts, isEmpty);
    });

    test('a script that only reads a field writes nothing', () {
      // `double` reads the alias; only `report` stores, and into a local.
      final map = buildScriptWriterMap([
        fan,
        _source(
          3,
          'Mirror',
          'lux := @Panel.Lux\nnumber doubled\ndoubled = (lux * 2)\n',
        ),
      ]);
      final mirror = map.writers.last;
      expect(mirror.mapped, isTrue);
      expect(mirror.writes, isEmpty, reason: 'a read is not a write');
      expect(map.conflicts, isEmpty);
    });

    test('a script whose text does not parse is said, not counted as clean', () {
      final map = buildScriptWriterMap([
        fan2,
        _source(4, 'Broken', 'lux := @Panel.Lux\nlux = \n'),
      ]);
      final broken = map.writers.last;
      expect(broken.mapped, isFalse);
      expect(map.unmapped.map((w) => w.slot), [4]);
      expect(
        map.unmapped.single.unmapped,
        contains('SCRIPT_PARSE'),
        reason: 'the parser\'s own name is the reason, never a guess',
      );
    });

    test('a script the app holds no text for is unmapped, never "writes nothing"', () {
      final map = buildScriptWriterMap([fan2, _source(4, 'Foreign', '   ')]);
      expect(map.unmapped.single.unmapped,
          'its text is empty, so the app holds no document for it');
    });
  });

  group('nothing is prevented', () {
    test('the conflicting pair compiles, and the upload path is not refused', () async {
      final map = buildScriptWriterMap([fan, fan2]);
      expect(map.conflicts, hasLength(1), reason: 'the warning is real');

      // The compile each script's own save runs (`script_write.dart`): the same door, with the
      // device's fields. A conflict is not among its inputs.
      final first = compileScriptDocument(fan.text, fields: deviceFields);
      final second = compileScriptDocument(fan2.text, fields: deviceFields);
      expect(first.ok, isTrue, reason: first.refusalText);
      expect(second.ok, isTrue, reason: second.refusalText);
      expect(first.errors, isEmpty);
      expect(second.errors, isEmpty);

      // And the write path: the image goes to the device, once, with the warning standing.
      final sent = <int>[];
      final write = await writeScriptText(
        fan.text,
        fields: deviceFields,
        write: (image) async {
          sent.add(image.length);
          return true;
        },
      );
      expect(write.ok, isTrue);
      expect(write.written, isTrue, reason: 'the upload proceeds');
      expect(sent, hasLength(1));
      expect(write.image, isNotNull);

      // The compile result the handoff quotes beside the warning.
      // ignore: avoid_print
      print(
        'conflict: ${map.conflicts.single.text}\n'
        'compile slot 2: ${first.report!.budgetLine}, ${first.image!.length} B, '
        'links ${first.links}\n'
        'compile slot 3: ${second.report!.budgetLine}, ${second.image!.length} B, '
        'links ${second.links}\n'
        'write: ok=${write.ok} written=${write.written} image=${write.image!.length} B',
      );
    });
  });

  group('the source store is where the other scripts come from', () {
    test('recordsFor returns this device\'s sources by file name', () async {
      final dir = await Directory.systemTemp.createTemp('writers');
      final file = File('${dir.path}/script_sources.json');
      final record = ScriptSourceRecord.fromText(
        fan2.text,
        bodyHash: 1,
        slot: 3,
        functionName: 'Fan 2',
      )!;
      await file.writeAsString(
        jsonEncode({
          'version': scriptSourceStoreVersion,
          'sources': {
            'serial:TAMU1|SCR_003': record.toJson(),
            'serial:OTHER|SCR_004': record.toJson(),
          },
        }),
      );
      final store = ScriptSourceStore(file: file);
      await store.load();
      final records = store.recordsFor('serial:TAMU1');
      expect(records.keys, ['SCR_003']);
      expect(records['SCR_003']!.text, fan2.text);

      // The map over a setup one script of whose texts the app holds finds the conflict.
      final map = buildScriptWriterMap([
        fan,
        for (final entry in records.entries)
          ScriptWriterSource(
            slot: entry.value.slot,
            name: entry.key,
            text: entry.value.text,
          ),
      ]);
      expect(map.conflicts.single.text, contains('slot 2 "Fan" (line 2), slot 3'));
      dir.deleteSync(recursive: true);
    });
  });

  group('what the owner sees', () {
    Future<void> pumpList(WidgetTester tester, Widget child) async {
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: SingleChildScrollView(child: child))),
      );
      await tester.pump();
    }

    testWidgets('the Scripts page card shows the warning sentence', (tester) async {
      final map = buildScriptWriterMap([fan, fan2]);
      await pumpList(
        tester,
        ScriptConflictList(
          conflicts: map.conflicts,
          scanned: map.writers.length,
          unmapped: map.unmapped,
          showWhenClean: true,
        ),
      );
      // ignore: avoid_print
      print('Scripts page card:\n${_cardText(tester)}');
      // The shared section label renders its title in capitals (`SectionLabel`), so this is what
      // the owner reads.
      expect(find.text('POSSIBLE CONFLICTS'), findsOneWidget);
      expect(find.text(map.conflicts.single.text), findsOneWidget);
      expect(
        find.textContaining('Nothing is blocked'),
        findsOneWidget,
        reason: 'the owner is told this is advice, not a refusal',
      );
    });

    testWidgets('a clean setup says what was checked', (tester) async {
      final map = buildScriptWriterMap([fan, fan2]);
      await pumpList(
        tester,
        ScriptConflictList(
          conflicts: const [],
          scanned: map.writers.length,
          showWhenClean: true,
        ),
      );
      expect(find.text('No two of the 2 scripts write the same field.'),
          findsOneWidget);
    });
  });
}

/// Every `Text` the pumped card renders, in wire order - what a screenshot would show.
String _cardText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((t) => t.data ?? '')
    .where((s) => s.isNotEmpty)
    .join('\n');
