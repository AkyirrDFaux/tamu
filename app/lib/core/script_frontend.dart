/// The script language's front end: text in, a [ScriptProgram] and named diagnostics out.
///
/// `Docs/Services/Script Language.md` is the specification; this is the one entry point that turns
/// a script's text into the tree the compile step lowers. It runs the three passes in order - the
/// lexical pass, the parser, the checks - and returns every diagnostic each of them raised.
///
/// [ScriptParseResult.program] is non-null only when no pass raised an error, because
/// `Script Language.md:184` and `:119` refuse rather than write. A warning never suppresses it: the
/// app shows warnings and still writes the file.
///
/// Nothing here throws for bad input: every refusal is a [ScriptDiagnostic] carrying a name, a line
/// and a column.
library;

import 'script_analysis.dart';
import 'script_ast.dart';
import 'script_diagnostics.dart';
import 'script_lexer.dart';
import 'script_parser.dart';

export 'script_analysis.dart'
    show ScriptAnalysis, ScriptBlockField, ScriptBlockKeys, analyseScript;
export 'script_ast.dart';
export 'script_diagnostics.dart';
export 'script_lexer.dart'
    show
        ScriptLexResult,
        ScriptSourceLine,
        ScriptToken,
        ScriptTokenKind,
        lexScript,
        scriptBoolLiteralNames,
        scriptIntValue,
        scriptNumberValue,
        scriptReservedWords,
        scriptScalarTypeNames,
        scriptTypeNamed,
        scriptTypeNames;
export 'script_parser.dart' show ScriptParseTree, parseScriptLines;

/// What one parse produced.
class ScriptParseResult {
  const ScriptParseResult({required this.program, required this.diagnostics});

  /// The tree, or null when an error refuses the file.
  final ScriptProgram? program;

  /// Every error and warning, in the order the passes raised them.
  final List<ScriptDiagnostic> diagnostics;

  /// The refusals: the file is not to be written.
  List<ScriptDiagnostic> get errors => diagnostics
      .where((diagnostic) => diagnostic.severity == ScriptDiagnosticSeverity.error)
      .toList(growable: false);

  /// The warnings: shown, and the file is still written (`Script Language.md:186`).
  List<ScriptDiagnostic> get warnings => diagnostics
      .where((diagnostic) => diagnostic.severity == ScriptDiagnosticSeverity.warning)
      .toList(growable: false);

  /// Whether the text is a whole program: no error, and a tree to show.
  bool get ok => errors.isEmpty && program != null;

  /// One line per diagnostic, for a test failure or a log.
  String get report => diagnostics.map((diagnostic) => diagnostic.text).join('\n');
}

/// Parses and checks [text].
///
/// [blockKeys] is the device's block metadata when the caller has read it; a struct binding is
/// compared with it (`Script Language.md:102`), and a binding whose block is absent is left alone
/// rather than guessed at.
ScriptParseResult parseScriptText(
  String text, {
  List<ScriptBlockKeys> blockKeys = const [],
}) {
  final lexed = lexScript(text);
  final diagnostics = <ScriptDiagnostic>[...lexed.diagnostics];
  final tree = parseScriptLines(
    lines: lexed.lines,
    structNames: scriptStructNames(lexed.lines),
  );
  diagnostics.addAll(tree.diagnostics);
  final program = tree.program;
  if (program == null) {
    return ScriptParseResult(
      program: null,
      diagnostics: List.unmodifiable(diagnostics),
    );
  }
  final analysis = analyseScript(program, blockKeys: blockKeys);
  diagnostics.addAll(analysis.diagnostics);
  final hasError = diagnostics.any(
    (diagnostic) => diagnostic.severity == ScriptDiagnosticSeverity.error,
  );
  return ScriptParseResult(
    program: hasError ? null : program,
    diagnostics: List.unmodifiable(diagnostics),
  );
}
