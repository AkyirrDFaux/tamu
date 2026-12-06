/// A compiled v3 body read back to source text: right, or refused - never a guess.
///
/// The owner (2026-12-05): *"there should be a fast reverse conversion as a backup in case no
/// source is available at all. It doesn't have to be good, but no actual mistakes."*
/// Owner (2026-12-06): *"Currently the de-compiled source looks nothing like the language / no
/// const, no types, bindings are wierd, flow statements too"* - so a constant is named for its
/// role rather than `k0`, a declaration carries its initial value, a `for` comes back as a `for`,
/// an `else` arm that opens an `If` is one `else if`, and a block ends by dedent rather than `end`.
///
/// The rule that makes it safe is the measurement, not the argument: a text is offered only when
/// recompiling it produces the body's own bytes (length and sha256). The readable form is measured
/// first; when it does not reproduce the body the plain form is measured and the verdict says what
/// was demoted. The gate is tested three ways - over the two real xmas bodies, over a deliberately
/// wrong text that must be refused rather than returned, and over a loop whose `for` header cannot
/// be stated, which must be demoted with a note naming the instruction.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/script_lexer.dart' show scriptTypeNamed;
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart' show DataType;

/// The xmas setup's own bodies, copied from `tamu-setup/scratch/after/` (2026-12-05).
final xmas000 = File('test/fixtures/xmas/SCR_000_304.bin').readAsBytesSync();
final xmas001 = File('test/fixtures/xmas/SCR_001_588.bin').readAsBytesSync();

/// Whether the language accepts the `unknown` declaration type yet (card t_e3198576). A recovered
/// value whose type the stream does not fix is declared `unknown` when it does, and `number` with
/// a note saying why when it does not.
final bool unknownAccepted = scriptTypeNamed('unknown', const {}) != null;
final String untyped = unknownAccepted ? 'unknown' : 'number';

/// One body the app's own compiler wrote, for the flow cases the xmas bodies do not carry.
List<int> compiled(
  String source, {
  Map<String, ScriptFieldBinding> fields = const {},
}) {
  final outcome = compileScriptText(source, fields: fields, properties: 0x8);
  expect(outcome.errors, isEmpty, reason: outcome.errors.map((e) => e.text).join('\n'));
  return outcome.compiled!.image;
}

final panelFields = {
  'Panel.Tint': const ScriptFieldBinding(
    target: 0x1800100,
    name: 'Tint',
    type: 0x06,
    size: 4,
  ),
  'Panel.Lux': const ScriptFieldBinding(
    target: 0x1800200,
    name: 'Lux',
    type: 0x06,
    size: 4,
  ),
};

void main() {
  group('the xmas bodies come back as text that compiles to the same bytes', () {
    test('SCR_000, 304 B', () {
      expect(xmas000.length, 304);
      expect(
        sha256Hex(xmas000),
        '495867a0ad588672645ebed1ae306af5d8388a5e92f8b205314cd6dad956be66',
      );

      final result = decompileScriptBody(xmas000);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.reportedSha256, sha256Hex(xmas000));
      expect(result.reproducedBy, ScriptDecompileDoor.lowering);
      final text = result.text!;
      // ignore: avoid_print
      print('--- SCR_000 text:\n$text');

      // The document as it reads now, whole: a constant is named for the role its use gives it,
      // the two cells are declared with their initial values, the binding states the block's own
      // name, and no `end` closes the body - a block is indentation.
      expect(text, '''
const number luxCeiling = 15
const number luxFloor = 50
const number passStreakCeiling = 8
const number brightnessHigh = 100
const number brightnessLow = 0
const number passStreakStep = 1
$untyped previousLux = 0
$untyped passStreak = 0
lux := @Subscriptions.Field_0
@LEDDisplay.Brightness = brightnessHigh
while (true):
\tif (lux == previousLux):
\t\tpassStreak = passStreak + passStreakStep
\telse:
\t\tpassStreak = 0
\tpreviousLux = lux
\tif (passStreak < passStreakCeiling):
\t\tif (lux <= luxCeiling):
\t\t\t@LEDDisplay.Brightness = brightnessHigh
\t\tif (lux >= luxFloor):
\t\t\t@LEDDisplay.Brightness = brightnessLow
\tdelay(250)
''');
      // The four contrasts the card asks for, one line each.
      expect(text, isNot(contains('k0'))); // `k0` -> a name
      expect(text, contains('lux := @Subscriptions.Field_0')); // `@1008.0` -> the name
      expect(text, isNot(contains('\nend\n'))); // `end` gone
      expect(text, contains('previousLux = 0')); // initialised at the declaration
      // The type of both cells is not fixed by the stream, and the text SAYS so rather than
      // pretending to know it. The declaration spells `unknown` (card t_e3198576); while the
      // language had no such type the verdict said it in a note instead. Either way no `number` is
      // guessed for a cell the stream does not type.
      if (unknownAccepted) {
        expect(text, contains('unknown previousLux'));
        expect(result.notes.join('\n'), isNot(contains('does not fix the type')));
      } else {
        expect(
          result.notes.join('\n'),
          contains('does not fix the type of previousLux, passStreak'),
        );
      }

      // The claim, measured again from the text alone: this is the acceptance's own recompile.
      // `optimize: false` is the door the verdict names - the text's own lowering. The optimising
      // door is measured separately below, because a pass that rewrites the stream (a const
      // propagation into an immediate) changes the bytes and the verdict says so.
      final again = compileScriptText(
        text,
        fields: _fieldsOf(xmas000),
        properties: 0xb,
        optimize: false,
      );
      expect(again.errors, isEmpty);
      expect(again.compiled, isNotNull);
      expect(again.compiled!.image.length, xmas000.length);
      expect(sha256Hex(again.compiled!.image), sha256Hex(xmas000));
    });

    test('SCR_001, 588 B', () {
      expect(xmas001.length, 588);
      expect(
        sha256Hex(xmas001),
        'bd7c811713e097e238735c67b2d70ae47019905f1b639eb73ccd629795410cab',
      );

      final result = decompileScriptBody(xmas001);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.reportedSha256, sha256Hex(xmas001));
      final text = result.text!;
      // ignore: avoid_print
      print('--- SCR_001 text:\n$text');

      expect(text, '''
const number driftValueScale = 0.999664306640625
const number directionScale = 0.02618408203125
const number phaseFloor = 6
const number directionLevel = 1
$untyped phase = 0
$untyped direction = directionLevel
vector<7> driftValue
$untyped directionTerm
$untyped driftValueElement1
$untyped driftValueElement2
$untyped driftValueElement3
$untyped driftValueElement4
$untyped driftValueElement5
$untyped driftValueElement6
drift := @LEDDisplay.Offset
while (true):
\tdriftValue = drift
\tif (phase >= phaseFloor):
\t\tdirection = -directionLevel
\tif (phase <= -phaseFloor):
\t\tdirection = directionLevel
\tdirectionTerm = directionScale * direction
\tdriftValueElement1 = driftValue[1]
\tdriftValueElement2 = driftValue[2]
\tdriftValueElement3 = driftValue[3]
\tdriftValueElement4 = driftValue[4]
\tdriftValueElement5 = driftValue[5]
\tdriftValueElement6 = driftValue[6]
\tdriftValue[1] = driftValueScale * driftValueElement1 + directionTerm * driftValueElement4
\tdriftValue[2] = driftValueScale * driftValueElement2 + directionTerm * driftValueElement5
\tdriftValue[3] = driftValueScale * driftValueElement3 + directionTerm * driftValueElement6
\tdriftValue[4] = driftValueScale * driftValueElement4 - directionTerm * driftValueElement1
\tdriftValue[5] = driftValueScale * driftValueElement5 - directionTerm * driftValueElement2
\tdriftValue[6] = driftValueScale * driftValueElement6 - directionTerm * driftValueElement3
\tphase = phase + direction
\tif (phase == 0):
\t\tdriftValue[1] = directionLevel
\t\tdriftValue[2] = 0
\t\tdriftValue[3] = 0
\t\tdriftValue[4] = 0
\t\tdriftValue[5] = directionLevel
\t\tdriftValue[6] = 0
\tdrift = driftValue
\tdelay(300)
''');
      // The 7-cell field stays flat, which the Owner accepted (2026-12-06: "i'm not even talking
      // about matricies... the syntax is all off"), and every numbered temporary is gone: each
      // cell is named for what it holds.
      expect(text, isNot(contains('c2')));
      expect(text, isNot(contains('k0')));
      expect(text, contains('drift := @LEDDisplay.Offset'));
      expect(text, isNot(contains('\nend\n')));

      final again = compileScriptText(
        text,
        fields: _fieldsOf(xmas001),
        properties: 0x10b,
        optimize: false,
      );
      expect(again.errors, isEmpty);
      expect(sha256Hex(again.compiled!.image), sha256Hex(xmas001));
      expect(again.compiled!.image.length, xmas001.length);
    });
  });

  group('a body the language cannot state is refused by name and offset', () {
    test('one byte short is refused as a decode fault, and no text is offered', () {
      final short = xmas000.sublist(0, xmas000.length - 1);

      final result = decompileScriptBody(short);

      expect(result.offered, isFalse);
      expect(result.text, isNull);
      expect(result.refusal!.name, ScriptDecompileRefusal.decode);
      expect(result.refusal!.text, contains('303 B'));
      expect(result.refusal!.text, contains('304 B'));
    });

    test('an unassigned opcode names the instruction and its byte offset', () {
      final patched = Uint8List.fromList(xmas000);
      // Instruction 10 (Equal) starts at codeOffset 32 + 10 * 4; its opcode byte is the second.
      patched[32 + 10 * 4 + 1] = 0xFF;

      final result = decompileScriptBody(patched);

      expect(result.offered, isFalse);
      expect(result.refusal!.name, ScriptDecompileRefusal.decode);
      expect(result.refusal!.instruction, 10);
      expect(result.refusal!.byteOffset, 72);
      expect(result.refusal!.text, contains('opcode 0xff is unassigned'));
      expect(result.refusal!.text, contains('instruction 10 at byte 72'));
    });

    test('a linked library call is refused, and its offset is named', () {
      final callLib = File('test/fixtures/script/SCR_call_lib_v3.bin').readAsBytesSync();

      final result = decompileScriptBody(callLib);

      expect(result.offered, isFalse);
      expect(result.text, isNull);
      expect(result.refusal!.name, ScriptDecompileRefusal.unsupported);
      expect(result.refusal!.instruction, 2);
      expect(result.refusal!.byteOffset, 44);
      expect(result.refusal!.text, contains('CallLib'));
    });

    test('a read of a field the description names with no alias is refused', () {
      final xmas = File('test/fixtures/xmas/SCR_xmas_v3.bin').readAsBytesSync();

      final result = decompileScriptBody(xmas);

      expect(result.offered, isFalse);
      expect(result.refusal!.name, ScriptDecompileRefusal.unsupported);
      expect(result.refusal!.text, contains('no alias name'));
    });
  });

  group('the round-trip gate itself', () {
    test('a text that compiles to different bytes is refused, with the divergence', () {
      final text = decompileScriptBody(xmas000).text!;
      // One field value changed: the same program shape, one different data word.
      final wrong = text.replaceFirst(
        '@LEDDisplay.Brightness = brightnessHigh\n',
        '@LEDDisplay.Brightness = brightnessLow\n',
      );
      expect(wrong, isNot(text));

      final gate = verifyScriptRoundTrip(
        image: xmas000,
        text: wrong,
        fields: _fieldsOf(xmas000),
        properties: 0xb,
      );

      expect(gate.matches, isFalse);
      expect(gate.compiledSha256, isNot(sha256Hex(xmas000)));
      expect(gate.firstDivergence, isNotNull);
      expect(gate.firstDivergence, 4);
    });

    test('the decompiler offers no text when its own candidate fails the gate', () {
      // The gate is what the decompiler runs; this asserts the two agree on the good candidate,
      // so a regression in either shows up here rather than in the acceptance quotes.
      final text = decompileScriptBody(xmas000).text!;
      final gate = verifyScriptRoundTrip(
        image: xmas000,
        text: text,
        fields: _fieldsOf(xmas000),
        properties: 0xb,
      );
      expect(gate.matches, isTrue);
      expect(gate.compiledSha256, sha256Hex(xmas000));
      expect(gate.firstDivergence, isNull);
    });

    test('the optimising door is reported when it writes a different body', () {
      final result = decompileScriptBody(xmas001);

      expect(result.offered, isTrue);
      // The folding pass turns the body's two `-k3` negations into pooled constants, so the
      // editor's Save writes a smaller image; the verdict says so instead of hiding it.
      expect(result.optimizedSha256, isNotNull);
      expect(result.optimizedSha256, isNot(sha256Hex(xmas001)));
      final optimized = compileScriptText(
        result.text!,
        fields: _fieldsOf(xmas001),
        properties: 0x10b,
      );
      expect(sha256Hex(optimized.compiled!.image), result.optimizedSha256);
    });
  });

  group('the flow the source wrote is the flow the text states', () {
    test('a counted loop comes back as `for`, not as `while` with its jumps', () {
      final image = compiled(
        'number total = 0\n'
        'lux := @Panel.Lux\n'
        'for (index i = 0, i < lux, i = i + 1):\n'
        '\ttotal = total + i\n',
        fields: panelFields,
      );

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      final text = result.text!;
      // ignore: avoid_print
      print('--- for text:\n$text');
      expect(
        text,
        contains('for (index loopIndex = 0, loopIndex < lux, loopIndex = loopIndex + 1):'),
      );
      expect(text, isNot(contains('while')));
      // The counter's declaration is the header's, so it is not declared twice.
      expect(text, isNot(contains('\nindex loopIndex\n')));
      expect(sha256Hex(image), result.reportedSha256);
    });

    test('an `else` arm that opens an `If` is one `else if`', () {
      final image = compiled(
        'number a = 0\n'
        'number b = 0\n'
        'bool up = a > b\n'
        'if (up):\n'
        '\ta = 1\n'
        'else if (a == b):\n'
        '\ta = 2\n'
        'else:\n'
        '\ta = 3\n',
        fields: panelFields,
      );

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      final text = result.text!;
      // ignore: avoid_print
      print('--- else if text:\n$text');
      expect(text, contains('else if ('));
      // Two arm headers at one level, not an `else:` wrapping an `if`.
      expect(text, isNot(contains('else:\n\tif (')));
      expect(sha256Hex(image), result.reportedSha256);
    });

    test('a loop whose counter cannot be a `for` header is demoted with a note', () {
      // The counter is cell 1 of 3, and a `for` header declares its own counter: suppressing the
      // top-level declaration would move `tail`'s cell, so the loop is written as a `while`.
      final image = compiled(
        'number total = 0\n'
        'lux := @Panel.Lux\n'
        'for (index i = 0, i < lux, i = i + 1):\n'
        '\ttotal = total + i\n'
        'number tail = 0\n'
        'tail = total\n',
        fields: panelFields,
      );

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('while ('));
      expect(
        result.notes.join('\n'),
        contains('is a `for` in the source, and its counter is not the body\'s last cell'),
      );
      // The demotion never costs the gate: the text still compiles to the body.
      expect(sha256Hex(image), result.reportedSha256);
    });

    test('a body that ends without `end` keeps no `end`', () {
      final image = compiled(
        'number n = 3\n'
        'lux := @Panel.Tint\n'
        'while (n >= 0):\n'
        '\tlux = n\n'
        '\tn = n - 1\n'
        '\tdelay(100)\n',
        fields: panelFields,
      );

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, isNot(contains('\nend\n')));
      expect(result.text, contains('delay(100)'));
      expect(sha256Hex(image), result.reportedSha256);
    });
  });

  group('a type comes from the binding, and never from a guess', () {
    test('a cell assigned from a colour field is declared `colour`', () {
      final image = compiled(
        'number a\n'
        'tint := @Panel.Tint\n'
        'a = tint\n',
        fields: panelFields,
      );

      // The field's own `ValueInfo`: Panel.Tint is a colour.
      final result = decompileScriptBody(
        image,
        fieldTypes: {0x1800100: DataType.colour.value},
      );

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('colour tintValue'));
      expect(result.text, isNot(contains('$untyped tintValue')));
      // The type is a compile-time view of the cell, so the bytes are unchanged.
      expect(sha256Hex(image), result.reportedSha256);
    });

    test('a value the stream does not type is declared unknown, or number with a note', () {
      final image = compiled(
        'number a = 0\n'
        'number b = 0\n'
        'a = b + 1\n',
        fields: panelFields,
      );

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('$untyped '));
      if (!unknownAccepted) {
        // The honest spelling is `unknown`; said in notes, not hidden behind a guess.
        expect(result.notes.join('\n'), contains('does not accept `unknown` yet'));
      }
    });
  });

  group('a body the compiler itself wrote comes back unchanged', () {
    test('straight-line arithmetic and a field store', () {
      const source = 'const number k0 = 7\n'
          'number a = 0\n'
          'number b = 0\n'
          'tint := @Panel.Tint\n'
          'a = k0 * k0\n'
          'b = a - k0\n'
          '@Panel.Tint = b\n';
      final fields = {
        'Panel.Tint': const ScriptFieldBinding(
          target: 0x1800100,
          name: 'Tint',
          type: 0x06,
          size: 4,
        ),
      };
      final image = compiled(source, fields: fields);

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(sha256Hex(image), result.reportedSha256);
      // The constant is named for what it is: a level `Panel.Tint` is set to, and a factor in the
      // product, whichever site the body states first.
      expect(result.text, isNot(contains('k0')));
      expect(result.text, contains('tint := @Panel.Tint'));
    });

    test('a countdown loop with a delay and a field write', () {
      const source = 'number n = 3\n'
          'lux := @Panel.Tint\n'
          'while (n >= 0):\n'
          '\tlux = n\n'
          '\tn = n - 1\n'
          '\tdelay(100)\n';
      final fields = {
        'Panel.Tint': const ScriptFieldBinding(
          target: 0x1800100,
          name: 'Tint',
          type: 0x06,
          size: 4,
        ),
      };
      final image = compiled(source, fields: fields);

      final result = decompileScriptBody(image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('\tdelay(100)'));
      expect(sha256Hex(image), result.reportedSha256);
    });
  });
}

/// The `fields` map a hand recompile of a fixture needs: one entry per alias record, keyed by the
/// stored `Block.Field` and by `@type.field`, built from the image's own description block (never
/// from the decompiler, so the assertion is not circular).
Map<String, ScriptFieldBinding> _fieldsOf(List<int> image) {
  final out = <String, ScriptFieldBinding>{};
  final description = ScriptDescription.read(image);
  if (description == null || !description.isVerified) return out;
  for (final entry in description.entries) {
    if (entry.kind != ScriptDescriptionKind.alias) continue;
    final binding = ScriptFieldBinding(
      target: entry.index,
      name: entry.fieldLabel,
      type: 0x06,
      size: entry.length * 4,
    );
    if (entry.blockName.isNotEmpty && entry.fieldName.isNotEmpty) {
      out['${entry.blockName}.${entry.fieldName}'] = binding;
    }
    final type = (entry.index >> 22) & 0x3FF;
    final field = (entry.index >> 8) & 0xFF;
    out['@$type.$field'] = binding;
  }
  return out;
}
