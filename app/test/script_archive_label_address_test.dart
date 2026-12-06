/// The ARCHIVE door reads an address the old form wrote as a row's LABEL.
///
/// The one address form (`4b1b8fa`) reads an address component that starts with a digit as an
/// INDEX, and a name is what the setup's names say: `@Left_Eye.Field_5` is refused, `@Left_Eye.5`
/// is that row. A text captured BEFORE that form writes the label the app printed for an unnamed
/// row (`backup.dart` `visitedFieldLabel`), so restoring the xmas setup onto xmas refused a healthy
/// script (2026-12-06):
///
///   not ready: script script slot 0 -> Cannot compile: SCRIPT_COMPILE_NO_BINDING (line 13):
///   the field the alias "lux" names, @Subscriptions.Field_0, names the field "Field_0" of
///   "Subscriptions", and that block holds f0 ...
///
/// These tests pin the three halves of the fix: the label IS re-spelled when the setup states no
/// such name, a label that IS a stored name is left alone, and a re-spelling that does not resolve
/// keeps the refusal - with the attempt named, so nothing is claimed about a guessed address.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

/// The global index of the dynamic block `Subscriptions`: dynamic bank 0, instance 0.
const int _subscriptions = dynamicTypeBase;

/// The fields map `scriptFieldsFromSites` builds for a dynamic block whose field 0 is UNNAMED: the
/// block's name spelling (with an empty field component) and the numeric route, and no name for
/// the row.
Map<String, ScriptFieldBinding> _unnamedFieldZero() => {
  'Subscriptions.': _binding(name: ''),
  '@$_subscriptions.0': _binding(name: ''),
};

ScriptFieldBinding _binding({required String name}) => ScriptFieldBinding(
  target: makeBlockInfo(_subscriptions, 0, 0, 0),
  name: name,
  type: DataType.number.value,
  size: 4,
);

/// The program the xmas archive carries, cut to the line that refused: an alias to the row the
/// block's `.DN_` does not name, and a store that uses it.
const String _oldFormText = 'lux := @Subscriptions.Field_0\n'
    'number total = 0\n'
    'total = total + lux\n';

void main() {
  group('a label address in an archive text', () {
    test('is re-spelled to the row number when the setup states no such name', () {
      final respelled = respellLegacyLabelAddresses(
        _oldFormText,
        _unnamedFieldZero(),
      );

      expect(respelled.respelled, hasLength(1));
      expect(
        respelled.text,
        contains('lux := @Subscriptions.0\n'),
        reason: 'a label is not a name: the row it labels is field 0',
      );
      expect(
        respelled.text,
        isNot(contains('Field_0')),
        reason: 'the only address field 0 has on this setup is its number',
      );
      expect(respelled.respelled.single, contains('line 1'));
      expect(respelled.respelled.single, contains('LABEL of Subscriptions field 0'));
    });

    test('the typed door refuses it, which is why the archive door re-spells it', () {
      final typed = compileScriptDocument(
        _oldFormText,
        fields: _unnamedFieldZero(),
      );

      expect(typed.ok, isFalse);
      expect(typed.refusalText, contains('SCRIPT_COMPILE_NO_BINDING'));
      expect(typed.refusalText, contains('@Subscriptions.Field_0'));
    });

    test('compiles through the archive door, and says what it read', () {
      final compiled = compileArchivedDocument(
        _oldFormText,
        fields: _unnamedFieldZero(),
      );

      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      expect(compiled.image, isNotNull);
      expect(compiled.notes, hasLength(1));
      expect(compiled.text, contains('lux := @Subscriptions.0'));
      expect(
        compiled.text,
        isNot(contains('Field_0')),
        reason:
            'the text kept is the one that compiled - the source record opens as the '
            'document whose bytes the device holds',
      );
    });

    test('a label that IS a stored name is left exactly as it is', () {
      // A `.DN_` may state the name "Field 0" itself, and a stored name is a name whatever it
      // reads. The map is the whole authority for that (`Script Language.md:104`).
      final fields = {
        'Subscriptions.Field_0': _binding(name: 'Field_0'),
        '@$_subscriptions.0': _binding(name: 'Field_0'),
      };
      final respelled = respellLegacyLabelAddresses(_oldFormText, fields);
      expect(respelled.respelled, isEmpty);
      expect(respelled.text, _oldFormText);

      final compiled = compileArchivedDocument(_oldFormText, fields: fields);
      expect(compiled.ok, isTrue, reason: compiled.refusalText);
      expect(compiled.notes, isEmpty);
      expect(compiled.text, _oldFormText);
    });

    test('a re-spelling that does not resolve keeps the refusal and names the attempt', () {
      // No row at field 0 on this setup: the label cannot be resolved by number either, so the
      // archive really does name a field the target does not hold.
      final fields = <String, ScriptFieldBinding>{
        'Subscriptions.Lux': ScriptFieldBinding(
          target: makeBlockInfo(_subscriptions, 0, 3, 0),
          name: 'Lux',
          type: DataType.number.value,
          size: 4,
        ),
        '@$_subscriptions.3': ScriptFieldBinding(
          target: makeBlockInfo(_subscriptions, 0, 3, 0),
          name: 'Lux',
          type: DataType.number.value,
          size: 4,
        ),
      };
      final respelled = respellLegacyLabelAddresses(_oldFormText, fields);
      expect(
        respelled.respelled,
        hasLength(1),
        reason: 'the label is re-spelled so the compile can answer with the number',
      );

      final compiled = compileArchivedDocument(_oldFormText, fields: fields);
      expect(compiled.ok, isFalse);
      expect(
        compiled.refusalText,
        contains('SCRIPT_COMPILE_NO_BINDING'),
        reason: 'the ORIGINAL refusal stands - it is about the archive\'s own text',
      );
      expect(
        compiled.notes.single,
        contains('the re-spelled text was refused too'),
        reason: 'a note that says what was tried, so a real failure is explained',
      );
    });

    test('a label inside a comment is never touched', () {
      const text = '// lux := @Subscriptions.Field_0\n'
          'number total = 0\n';
      final respelled = respellLegacyLabelAddresses(text, _unnamedFieldZero());
      expect(respelled.respelled, isEmpty);
      expect(respelled.text, text);
    });

    test('only the two canonical labels are read as numbers', () {
      expect(legacyLabelIndex('Field_7'), 7);
      expect(legacyLabelIndex('Key_3'), 3);
      expect(legacyLabelIndex('Field_07'), isNull);
      expect(legacyLabelIndex('Field_size'), isNull);
      expect(legacyLabelIndex('Field'), isNull);
      expect(legacyLabelIndex('Lux'), isNull);
    });
  });
}
