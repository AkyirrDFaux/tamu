/// The app's one write-side path for an authored script: a [ScriptDraft] is COMPILED to a v3 body
/// (`Docs/Services/Script.md`) and only then handed to the storage write.
///
/// The editor used to serialise its draft with the previous generation's encoder. A core with the
/// v3 loader refuses such a body at load (`SCRIPT_REFUSE_HEADER`), so an old-format file is not a
/// fallback: it is a script the device will not run. Every write therefore goes through
/// [writeScriptDraft], which compiles first and throws before [write] is called when the compile
/// refuses - never a silent downgrade.
library;

import 'dart:typed_data';

import 'script_compiler.dart';
import 'script_draft.dart';
import 'script_instructions.dart';
import 'types.dart';

/// One successful write: the compiled body that went out, and whether the device took it.
class ScriptWrite {
  const ScriptWrite({required this.image, required this.written, required this.report});

  /// The v3 image `write` was handed.
  final Uint8List image;

  /// The storage write's own result.
  final bool written;

  /// What the compile proved about the image (budgets, frames, peak).
  final ScriptCompileReport report;
}

/// The function bodies a compile lays out from [draft]'s own declarations.
///
/// The draft's function table indexes every `Call` line's `functionTarget`, so the list keeps the
/// draft's order and length. A local or macro body is laid out; a global function has no body in
/// this file (it is linked through a reservation record, which this compile does not write), so a
/// `Call` naming one is refused rather than laid out as an empty body.
List<ScriptCompileFunction> scriptCompileFunctions(ScriptDraft draft) {
  _refuseGlobalCalls(draft.lines, 'the main program', draft);
  for (var i = 0; i < draft.functions.length; i++) {
    final f = draft.functions[i];
    if (!f.hasBody) continue;
    _refuseGlobalCalls(f.body, 'function "${f.name}"', draft);
  }
  return [
    for (final f in draft.functions)
      ScriptCompileFunction(
        name: f.name,
        body: f.hasBody ? f.body : const <ScriptLine>[],
      ),
  ];
}

void _refuseGlobalCalls(List<ScriptLine> lines, String where, ScriptDraft draft) {
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (!line.isCall) continue;
    final target = line.functionTarget;
    if (target == null || target < 0 || target >= draft.functions.length) {
      continue; // the compile names an out-of-range target itself
    }
    final function = draft.functions[target];
    if (function.hasBody) continue;
    throw ScriptCompileRefused(
      ScriptCompileFault.unresolvedCall,
      target,
      '$where calls the global function "${function.name}" on line $i; the compile lays '
          'out the bodies of this file, and a global function is linked, not compiled here',
    );
  }
}

/// Compiles [draft] and hands the proven v3 body to [write].
///
/// [bindings] resolves the draft's declared inputs and outputs to fields. Omitted, it is
/// [scriptDraftBindings] of the draft itself - the fields the editor recorded on the declarations -
/// so a draft with an input or output and no binding is refused with
/// [ScriptCompileFault.unresolvedBinding] naming it. [fieldTypes] and [fieldCells] describe the
/// field a constant names, for the read/write conversions; a constant with no entry is `Number`,
/// one cell.
///
/// Throws [ScriptCompileRefused] (or [ScriptEmitRefused]) BEFORE [write] runs, so a script that
/// does not compile leaves the device's file exactly as it was.
Future<ScriptWrite> writeScriptDraft(
  ScriptDraft draft, {
  required Future<bool> Function(Uint8List image) write,
  List<ScriptCompileBinding>? bindings,
  Map<int, DataType> fieldTypes = const {},
  Map<int, int> fieldCells = const {},
}) async {
  final compiled = compileScript(
    draft,
    bindings: bindings,
    functions: scriptCompileFunctions(draft),
    fieldTypes: fieldTypes,
    fieldCells: fieldCells,
  );
  final written = await write(compiled.image);
  return ScriptWrite(
    image: compiled.image,
    written: written,
    report: compiled.report,
  );
}
