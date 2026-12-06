/// Emits the keyed-write image the host VM check loads (`keyed_vm_check.cpp`).
///
/// Run inside the app tree: `flutter test --no-pub test/_keyed_emit_test.dart`, then compile the
/// `.cpp` with the firmware headers and run it on the dump. It is an evidence tool, not a gate:
/// the assertions live in `script_keyed_register_test.dart`.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/types.dart';

void main() {
  test('emit the keyed write for the host VM', () {
    final leftEyeType = dynamicTypeForIndex(1);
    final fields = scriptFieldsFromSites([
      for (final row in [
        (key: 0, type: DataType.texture, size: 0),
        (key: 4, type: DataType.colour, size: 4),
        (key: 5, type: DataType.number, size: 4),
      ])
        (
          blockType: leftEyeType,
          instance: 1,
          blockName: 'Left Eye',
          field: 10,
          key: row.key,
          fieldName: 'Field 10',
          meta: ValueInfo(type: row.type.value, size: row.size),
        ),
    ]);
    final literal = compileScriptText(
      'px := @Left_Eye.10.4\npx = 1\n',
      fields: fields,
      optimize: false,
    );
    // A key is a COMPONENT of the address (owner, 2026-12-06; card t_10773674), so the second image
    // is the same field's key 5 written the same way - the subscript form `@Left_Eye.10[4]` is
    // refused, and there is no computed-key image any more.
    final second = compileScriptText(
      'px := @Left_Eye.10.5\npx = 1\n',
      fields: fields,
      optimize: false,
    );
    final owner = compileScriptText(
      'px := @Left_Eye.10.4\n'
      'num := @Left_Eye.10.5\n'
      'px = 1\n'
      'num = 0.5\n',
      fields: fields,
      optimize: false,
    );
    expect(literal.ok, isTrue);
    expect(second.ok, isTrue);
    // A key is a COMPONENT of the address: the subscript spelling is refused, and the refusal names
    // the dotted form. `compileScriptText` throws a refusal rather than answering diagnostics.
    expect(
      () => compileScriptText(
        'const index NOTIFY = 4\npx := @Left_Eye.10[NOTIFY]\npx = 1\n',
        fields: fields,
        optimize: false,
      ),
      throwsA(
        isA<ScriptCompileRefused>().having(
          (refused) => refused.fault,
          'fault',
          ScriptCompileFault.keyAsSubscript,
        ),
      ),
    );
    if (!owner.ok) {
      // ignore: avoid_print
      print('two_keys diagnostics: ${owner.diagnostics.map((d) => d.text).join(' | ')}');
    }
    expect(owner.ok, isTrue);
    final dir = Directory('.dart_tool/hermes/keyed')..createSync(recursive: true);
    File('${dir.path}/literal.bin').writeAsBytesSync(literal.compiled!.image);
    File('${dir.path}/second.bin').writeAsBytesSync(second.compiled!.image);
    File('${dir.path}/two_keys.bin').writeAsBytesSync(owner.compiled!.image);
    // ignore: avoid_print
    print(
      'wrote ${dir.path}/literal.bin (${literal.compiled!.image.length} B), '
      'second.bin (${second.compiled!.image.length} B) and two_keys.bin '
      '(${owner.compiled!.image.length} B); key 4 target '
      '0x${literal.compiled!.source.bindings.single.target.toRadixString(16)}',
    );
  });
}
