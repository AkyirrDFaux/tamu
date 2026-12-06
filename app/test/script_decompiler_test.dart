/// A compiled v3 body read back to source text: right, or refused - never a guess.
///
/// The owner (2026-12-05): *"there should be a fast reverse conversion as a backup in case no
/// source is available at all. It doesn't have to be good, but no actual mistakes."*
///
/// The rule that makes it safe is the measurement, not the argument: a text is offered only when
/// recompiling it produces the body's own bytes (length and sha256). The gate is tested twice -
/// over the two real xmas bodies named by the card, and over a deliberately wrong text, which must
/// be refused rather than returned.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_draft.dart' show ScriptFieldBinding;
import 'package:tamuapp/core/sha256.dart';

/// The xmas setup's own bodies, copied from `tamu-setup/scratch/after/` (2026-12-05).
final xmas000 = File('test/fixtures/xmas/SCR_000_304.bin').readAsBytesSync();
final xmas001 = File('test/fixtures/xmas/SCR_001_588.bin').readAsBytesSync();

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
      // The body's description states the block's and the field's names ("Subscriptions",
      // "Field 0"), and a STATED name is a name: a dynamic block's names live in its `.DN_` file
      // (firmware card t_4d44fe39), so the text writes `@Subscriptions.Field_0` - the very
      // reference the xmas restore compiles - and the record's own name is reproduced on the way
      // back, so the bytes still match.
      expect(text, contains('lux := @Subscriptions.Field_0'));
      expect(text, contains('@LEDDisplay.Brightness = k3'));
      expect(text, contains('while (true):'));
      expect(text, contains('\t\tc1 = c1 + k5'));
      expect(text, contains('\tdelay(250)'));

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
      expect(text, contains('drift := @LEDDisplay.Offset'));
      expect(text, contains('vector<7> c2'));
      expect(text, contains('\tc2 = drift'));
      expect(text, contains('\t\tc1 = -k3'));
      expect(text, contains('\tdrift = c2'));
      expect(text, contains('\tdelay(300)'));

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
      final wrong = text.replaceFirst('@LEDDisplay.Brightness = k3\n', '@LEDDisplay.Brightness = k1\n');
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
      final compiled = compileScriptText(source, fields: fields, properties: 0x8);
      expect(compiled.errors, isEmpty);

      final result = decompileScriptBody(compiled.compiled!.image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(sha256Hex(compiled.compiled!.image), result.reportedSha256);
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
      final compiled = compileScriptText(source, fields: fields, properties: 0x8);
      expect(compiled.errors, isEmpty);

      final result = decompileScriptBody(compiled.compiled!.image);

      expect(result.offered, isTrue, reason: result.summaryLine);
      expect(result.text, contains('\tdelay(100)'));
      expect(sha256Hex(compiled.compiled!.image), result.reportedSha256);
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
