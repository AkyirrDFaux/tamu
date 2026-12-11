// Emits the three bodies `run.cpp` loads, as files under `.dart_tool/hermes/renderword/`.
//
// The app's own text compile writes them (`compileScriptText`), and the C++ driver loads them
// through the firmware's real loader, interpreter and render store - so "the text a script
// states turns the picture" is measured across the two halves, not inside one.
//
//   dart run tool/render_word_harness/emit.dart
//   g++ -std=c++17 -O1 -DTAMU_INT32_IS_INT -DUSE_SCRIPTS -I ../firmware/src \
//       -I ../firmware/test/native tool/render_word_harness/run.cpp \
//       -o .dart_tool/hermes/renderword/run
//   .dart_tool/hermes/renderword/run
//
// See `tool/README.md`; card t_49e897e0.
import 'dart:io';

import 'package:tamuapp/core/script_compiler.dart';

final Directory _out = Directory(
  '${Directory.current.path}/.dart_tool/hermes/renderword',
);

void write(String name, String text) {
  final result = compileScriptText(text, optimize: false);
  if (!result.ok) {
    stderr.writeln(
      '$name refused: ${result.diagnostics.map((d) => d.text).join('; ')}',
    );
    exitCode = 1;
    return;
  }
  _out.createSync(recursive: true);
  File('${_out.path}/$name').writeAsBytesSync(result.compiled!.image);
  stdout.writeln('$name: ${result.compiled!.image.length} B');
  for (final instruction in result.compiled!.instructions) {
    stdout.writeln('  ${instruction.label} ${instruction.parameter}');
  }
}

void main() {
  // Buffer 0, handle 16 is the stack's first instruction (`RenderStore::Push` allocates from 16)
  // and word 0 is its first operand: the Transform matrix's M00, a Q16.16 number.
  write('writeM00.bin', '@r0.16.0 = 2\n');
  // Word 9 of a six-word Transform is past the instruction: the compile is handed no buffer, so
  // this text compiles and the renderer answers LINK when it runs.
  write('pastTheWord.bin', '@r0.16.9 = 1\n');
  // A read of the same word into a cell, written back, so the machine has a cell to compare with
  // the store's own answer.
  write('readM00.bin', 'unknown w = 0\nw = @r0.16.0\n@r0.16.0 = w\n');
}
