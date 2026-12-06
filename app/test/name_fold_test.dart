/// The one naming rule: an underscore in a written name is a space in the stored name.
///
/// `Docs/Services/Register.md:29` states the rule where names are made and
/// `Docs/Services/Script Language.md:100` states it for `@Block.Field`. This file asserts the three
/// situations the card names, through the one function in `lib/core/name_fold.dart`:
///
///  * a stored `Lux value` is reached by a written `Lux_value`;
///  * `a__b` reaches a stored `a  b` and NOT a stored `a b` - the fold collapses nothing;
///  * a block holding both `Lux value` and `Lux_value` is refused by name, at the table that
///    offers or compiles the names, and a reference to either is refused rather than picked.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/name_fold.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/types.dart' show ValueInfo;
import 'package:tamuapp/ui/block_info_picker.dart';
import 'package:tamuapp/ui/subscriptions_dialog.dart' show BlockSelection;

/// `BlockInfo`: type 10 bits, instance 6, field 8, key 8 (`Script.md:315`).
int blockInfo(int type, int instance, int field, [int key = 0]) =>
    ((type & 0x3FF) << 22) |
    ((instance & 0x3F) << 16) |
    ((field & 0xFF) << 8) |
    (key & 0xFF);

void main() {
  group('the fold', () {
    test('reads every underscore as a space', () {
      expect(foldScriptName('Lux_value'), 'Lux value');
      expect(foldScriptName('Light_sensor.Value'), 'Light sensor.Value');
    });

    test('collapses nothing, so a double underscore is two spaces', () {
      expect(foldScriptName('a__b'), 'a  b');
      expect(foldScriptName('a__b'), isNot('a b'));
    });

    test('the written form is the fold of the stored form', () {
      expect(writeScriptName('Lux value'), 'Lux_value');
      expect(foldScriptName(writeScriptName('a  b')), 'a  b');
    });
  });

  group('the compile resolves a written name through the fold', () {
    test('a written Lux_value names the stored Lux value', () {
      const fields = {
        // The stored spelling, with the space the device holds.
        'Panel.Lux value': ScriptFieldBinding(
          target: 0x01820200,
          name: 'Lux value',
          type: 0x06,
          size: 4,
        ),
      };
      final compiled = compileScriptText(
        'lux := @Panel.Lux_value\nnumber x\nx = lux\n',
        fields: fields,
      ).compiled;
      expect(
        compiled,
        isNotNull,
        reason: 'an exact entry lookup would miss the stored space',
      );
      final aliases = ScriptDescription.read(compiled!.image)!.fieldAliases;
      expect(aliases[0x01820200]?.fieldName, 'Lux value');
      expect(aliases[0x01820200]?.atLabel, '@Panel.Lux value');
    });

    test('a written a__b names a stored a  b and not a stored a b', () {
      const twoSpaces = {
        'Panel.a  b': ScriptFieldBinding(
          target: 0x01820200,
          name: 'a  b',
          type: 0x06,
          size: 4,
        ),
      };
      final compiled = compileScriptText(
        'v := @Panel.a__b\nnumber x\nx = v\n',
        fields: twoSpaces,
      ).compiled;
      expect(compiled, isNotNull);
      expect(
        ScriptDescription.read(
          compiled!.image,
        )!.fieldAliases[0x01820200]?.fieldName,
        'a  b',
      );

      const oneSpace = {
        'Panel.a b': ScriptFieldBinding(
          target: 0x01820200,
          name: 'a b',
          type: 0x06,
          size: 4,
        ),
      };
      expect(
        () => compileScriptText(
          'v := @Panel.a__b\nnumber x\nx = v\n',
          fields: oneSpace,
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.unresolvedBinding,
              )
              .having((e) => e.text, 'text', contains('@Panel.a__b')),
        ),
      );
    });
  });

  group('two stored names that fold alike are refused by name', () {
    test('the table refuses the second and names both stored names', () {
      try {
        scriptNameTable(const [
          ScriptNameEntry(block: 'Panel', field: 'Lux value', value: 1),
          ScriptNameEntry(block: 'Panel', field: 'Lux_value', value: 2),
        ]);
        fail(
          'the table held two stored names one written name cannot tell apart',
        );
      } on ScriptNameClash catch (clash) {
        expect(clash.written, 'Panel.Lux_value');
        expect(clash.first, 'Panel.Lux value');
        expect(clash.second, 'Panel.Lux_value');
        expect(clash.text, contains('"Panel.Lux value"'));
        expect(clash.text, contains('"Panel.Lux_value"'));
      }
    });

    test('a compile handed both refuses the reference, naming both', () {
      const both = {
        'Panel.Lux_value': ScriptFieldBinding(
          target: 0x01820200,
          name: 'Lux value',
          type: 0x06,
          size: 4,
        ),
        'Panel.Lux value': ScriptFieldBinding(
          target: 0x01820500,
          name: 'Lux_value',
          type: 0x06,
          size: 4,
        ),
      };
      expect(
        () => compileScriptText(
          'lux := @Panel.Lux_value\nnumber x\nx = lux\n',
          fields: both,
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.ambiguousName)
              .having(
                (e) => e.text,
                'first stored name',
                contains('Panel.Lux value'),
              )
              .having(
                (e) => e.text,
                'second stored name',
                contains('Panel.Lux_value'),
              ),
        ),
      );
    });
  });

  group('the picker offers the written form', () {
    test(
      'a stored space is offered as an underscore, and the label stays stored',
      () {
        final picked = PickedField(
          target: blockInfo(6, 2, 2),
          name: 'Lux value',
          meta: const ValueInfo(type: 0x06, size: 4),
          block: const BlockSelection(
            type: 6,
            inst: 2,
            name: 'Light sensor',
            label: 'Light sensor [2]',
          ),
          field: 2,
          key: 0,
        );
        expect(picked.scriptName, '@Light_sensor.Lux_value');
        expect(picked.label, 'Light sensor · Lux value');
      },
    );
  });
}
