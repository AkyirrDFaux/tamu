/// The document's alias spelling, end to end: `Script Language.md:92-96` states `lux := @Block.Frame`,
/// an inline store `@Block.Field = value` and a field named by number `@12.2`, and this is the one
/// text this app compiles from it.
///
/// The card's four acceptance items are asserted here:
///
///  * one text, compiled through the document's spelling, carries a scalar alias, a four-cell alias
///    and an inline-only store, and `ScriptDescription.read` shows all three;
///  * both views print `@Block.Field` for each of the three from that compiled image, and with the
///    description stripped they fall back to the numeric form and throw nothing;
///  * `parse(print(parse(text)))` round-trips an alias-and-inline-store text;
///  * the front end accepts both spellings and resolves the field against the metadata, never a
///    guessed `BlockInfo`.
library;

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_frontend.dart';
import 'package:tamuapp/core/script_printer.dart';
import 'package:tamuapp/core/script_readable.dart';

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

final int luxInfo = blockInfo(6, 2, 2);
final int sampleInfo = blockInfo(6, 2, 3);
final int brightnessInfo = blockInfo(6, 2, 4);

/// The device's metadata the compile is given: one scalar, one field of four cells and one field
/// the text only ever writes inline.
const Map<String, ScriptFieldBinding> panel = {
  'Panel.Lux': ScriptFieldBinding(
    target: 0x01820200,
    name: 'Lux',
    type: 0x06, // Number
    size: 4,
  ),
  'Panel.Sample': ScriptFieldBinding(
    target: 0x01820300,
    name: 'Sample',
    type: 0x0104, // vector<4>: the shape is in the type code
    size: 16,
  ),
  'Panel.Brightness': ScriptFieldBinding(
    target: 0x01820400,
    name: 'Brightness',
    type: 0x06,
    size: 4,
  ),
  'Panel.Count': ScriptFieldBinding(
    target: 0x01820500,
    name: 'Count',
    type: 0x05, // Index
    size: 4,
  ),
  'Panel.Locked': ScriptFieldBinding(
    target: 0x01820600,
    name: 'Locked',
    type: 0x06,
    size: 4,
    readOnly: true,
  ),
};

/// The card's one text, in the document's own spelling: a scalar alias, a four-cell alias and a
/// store with no alias at all.
const String aliasText =
    'lux := @Panel.Lux\n'
    'sample := @Panel.Sample\n'
    'number total = 0\n'
    'total = lux\n'
    'sample[0] = total\n'
    '@Panel.Brightness = 100\n';

void main() {
  group('a text compiled through the document\'s spelling', () {
    test('records a scalar alias, a four-cell alias and an inline-only store', () {
      final compiled = compileScriptText(aliasText, fields: panel).compiled!;
      final block = ScriptDescription.read(compiled.image)!;
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');
      expect(block.version, scriptDescriptionVersion);

      final aliases = block.fieldAliases;
      for (final entry in aliases.values) {
        debugPrint(
          'alias record: blockInfo 0x${entry.index.toRadixString(16)}, '
          'name "${entry.name}", ${entry.length} cell(s), field '
          '"${entry.fieldName}", block "${entry.blockName}", at ${entry.atLabel}',
        );
      }

      // The scalar: the name the text used, one cell.
      expect(aliases[luxInfo]?.name, 'lux');
      expect(aliases[luxInfo]?.length, 1);
      expect(aliases[luxInfo]?.fieldName, 'Lux');
      expect(aliases[luxInfo]?.atLabel, '@Panel.Lux');

      // The four-cell field: the same name, and its own length.
      expect(aliases[sampleInfo]?.name, 'sample');
      expect(aliases[sampleInfo]?.length, 4);
      expect(aliases[sampleInfo]?.atLabel, '@Panel.Sample');

      // The inline-only store: no name in the text, the field's stored name, one cell.
      expect(aliases[brightnessInfo]?.name, isEmpty);
      expect(aliases[brightnessInfo]?.length, 1);
      expect(aliases[brightnessInfo]?.fieldName, 'Brightness');
      expect(aliases[brightnessInfo]?.atLabel, '@Panel.Brightness');

      expect(aliases, hasLength(3));
    });

    test('the body carries one field access per name, and one link per field', () {
      final compiled = compileScriptText(aliasText, fields: panel).compiled!;
      // An alias is the field's address, not a copy of it (`Script Language.md:92`):
      // every use is an access against a link, and nothing refreshes a mirror.
      expect(compiled.source.bindings, isNotEmpty);
      expect(compiled.source.bindings.first.target, luxInfo);
      final readLinks = [
        for (final instruction in compiled.instructions)
          if (instruction.label == 'ReadField') instruction.parameter >> 8,
      ];
      final writeLinks = [
        for (final instruction in compiled.instructions)
          if (instruction.label == 'WriteField') instruction.parameter >> 8,
      ];
      // `total = lux` reads Lux; `sample[0] = total` writes Sample's first
      // element through its own link; the inline store writes Brightness. No
      // access carries a status word, and a multi-cell access is one word with
      // its count in the low byte.
      expect(readLinks, hasLength(1));
      expect(compiled.source.bindings[readLinks.single].target, luxInfo);
      expect(
        writeLinks.map((index) => compiled.source.bindings[index].target).toList(),
        [sampleInfo, brightnessInfo],
      );
      for (final instruction in compiled.instructions) {
        if (instruction.label != 'ReadField' &&
            instruction.label != 'WriteField') {
          continue;
        }
        final count = instruction.parameter & 0xFF;
        expect(count, greaterThanOrEqualTo(1));
        expect(
          compiled.source.bindings[instruction.parameter >> 8].cells,
          greaterThanOrEqualTo(count),
        );
      }
    });

    test('a store into a read-only field is refused, by name', () {
      // Script Language.md:104: a store to a field that refuses one is refused with the name.
      expect(
        () => compileScriptText(
          'locked := @Panel.Locked\nlocked = 1\n',
          fields: panel,
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((r) => r.fault, 'fault', ScriptCompileFault.readOnlyBinding)
              .having((r) => r.text, 'text', contains('"locked"')),
        ),
      );
      expect(
        () => compileScriptText('@Panel.Locked = 1\n', fields: panel),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (r) => r.fault,
            'fault',
            ScriptCompileFault.readOnlyBinding,
          ),
        ),
      );
      // Reading it is fine: only the write cannot succeed.
      final reads = compileScriptText(
        'locked := @Panel.Locked\nnumber n = 0\nn = locked\n',
        fields: panel,
      );
      expect(
        reads.compiled,
        isNotNull,
        reason: reads.diagnostics.map((d) => d.text).join('\n'),
      );
    });
  });

  group('both views print the field by name', () {
    late ScriptReadable named;
    late ScriptReadable bare;

    setUpAll(() {
      final compiled = compileScriptText(aliasText, fields: panel).compiled!;
      named = ScriptReadable.build(
        image: compiled.image,
        disassembly: ScriptDisassembler.disassemble(compiled.image),
      );
      // The same body with the description stripped: the block cut off and `DescriptionLength`
      // (a uint32 at offset 20) zeroed, so the file is a whole image that carries none.
      final stripped = compileScriptText(aliasText, fields: panel).compiled!;
      final header = ScriptDisassembler.readHeader(stripped.image);
      expect(header.descriptionLength, greaterThan(0));
      final body = Uint8List.fromList(
        stripped.image.sublist(0, header.descriptionOffset),
      );
      for (var at = 20; at < 24; at++) {
        body[at] = 0;
      }
      bare = ScriptReadable.build(
        image: body,
        disassembly: ScriptDisassembler.disassemble(body),
      );
    });

    test('the readable view names each of the three fields', () {
      final text = [for (final line in named.lines) line.text];
      debugPrint('readable lines: $text');
      expect(named.mode, ScriptReadableMode.named);
      expect(text, contains('read @Panel.Lux → 1 value'));
      // The value written reaches the field straight from the read: the cell the compile used
      // to hold it is dead (nothing reads it again), and the peephole drops the store and the
      // reload, so the readable view names the read as the source.
      expect(text, contains('write @Panel.Sample ← [@Panel.Lux[0]]'));
      expect(text, contains('write @Panel.Brightness ← [#0]'));
      expect(named.nameOfField(luxInfo), '@Panel.Lux');
      expect(named.nameOfField(sampleInfo), '@Panel.Sample');
      expect(named.nameOfField(brightnessInfo), '@Panel.Brightness');
    });

    test('the raw bytecode table labels every field parameter', () {
      final labels = named.fieldLabelsByOffset;
      debugPrint('raw table field labels: $labels');
      expect(labels.values, containsAll(['@Panel.Lux', '@Panel.Sample']));
      expect(labels, hasLength(3));
    });

    test('with the description stripped both fall back to the numeric form', () {
      expect(bare.mode, ScriptReadableMode.rawOnly);
      expect(bare.lines, isEmpty);
      expect(bare.fieldLabelsByOffset, isEmpty);
      // The numeric form: block type, instance, field, key (`block6.f2` is the card's own
      // example, block 6 field 2 key 0).
      expect(bare.nameOfField(luxInfo), 'block6.f2.2.0');
      expect(bare.nameOfField(luxInfo), startsWith('block6.f2'));
      expect(bare.nameOfField(sampleInfo), 'block6.f3.2.0');
      expect(bare.nameOfField(brightnessInfo), 'block6.f4.2.0');
      expect(bare.reason, contains('no description block'), reason: bare.reason ?? '');
    });
  });

  group('the text keeps its spelling', () {
    test('parse(print(parse(text))) is the same tree', () {
      final first = parseScriptText(aliasText);
      expect(first.diagnostics, isEmpty, reason: first.report);
      final printed = printScript(first.program!);
      debugPrint('printed back:\n$printed');
      final second = parseScriptText(printed);
      expect(second.diagnostics, isEmpty, reason: second.report);
      // The printed text is a fixpoint: `print(parse(print(t)))` is `print(t)`.
      expect(printScript(second.program!), printed);
      // And the aliases survive as aliases, the inline store as a store.
      expect(
        [
          for (final declaration in second.program!.declarations)
            if (declaration is ScriptAliasDecl)
              '${declaration.name} := ${declaration.field.atText}',
        ],
        ['lux := @Panel.Lux', 'sample := @Panel.Sample'],
      );
      expect(
        [
          for (final statement in second.program!.statements)
            if (statement is ScriptFieldStore) statement.field.atText,
        ],
        ['@Panel.Brightness'],
      );
    });

    test('a field named by number is written back as a number', () {
      const text = 'count := @18.0.5\ncount = 1\n@18.0.6 = 2\n';
      final result = parseScriptText(text);
      expect(result.diagnostics, isEmpty, reason: result.report);
      final printed = printScript(result.program!);
      debugPrint('numbered fields print back as:\n$printed');
      expect(printed, contains('count := @18.0.5'));
      expect(printed, contains('@18.0.6 = 2'));
      final again = parseScriptText(printed);
      expect(again.diagnostics, isEmpty, reason: again.report);
    });

    test('a numbered field resolves against the metadata, never a guessed BlockInfo', () {
      // `@18.0.4` is block type 18, instance 0, field 4: the metadata holds no such block.
      expect(
        () => compileScriptText('v := @18.0.4\n'),
        throwsA(
          isA<ScriptCompileRefused>().having(
            (refused) => refused.fault,
            'fault',
            ScriptCompileFault.unresolvedBinding,
          ),
        ),
      );
      // With the metadata in hand it resolves, and the record carries the metadata's own name.
      final compiled = compileScriptText(
        'count := @6.2.5\nnumber n = 0\nn = count\n',
        fields: panel,
      ).compiled!;
      final block = ScriptDescription.read(compiled.image)!;
      expect(block.fieldAliases[blockInfo(6, 2, 5)]?.name, 'count');
      // The record carries the setup's own block and field names, so a view prints an address the
      // language can read back; a numerically written reference is recorded by those names.
      expect(block.fieldAliases[blockInfo(6, 2, 5)]?.atLabel, '@Panel.Count');
    });
  });
}
