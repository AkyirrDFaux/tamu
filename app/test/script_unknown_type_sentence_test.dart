/// Both unknown-type refusals list the same scalar types, in the same order.
///
/// Card `t_c140e402`. The parser refuses an unknown type in two places - the statement-start
/// branch (`script_parser.dart` `_statement`: a line that opens with two names, so it looks like a
/// declaration, and the first one is not a type) and the declaration-side `_type` - and both cite
/// the same production, `Script Language.md:25-26`. The statement-start sentence used to list FOUR
/// of the six scalar types (`number, index, bool, colour and vector<n>`), so two refusals citing
/// one production disagreed.
///
/// The list below is the language's own order (`Script Language.md:25`) and `scriptScalarTypeNames`
/// is the lexer's set of the same names; a seventh scalar type must move both, and this test says
/// so.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_diagnostics.dart';
import 'package:tamuapp/core/script_lexer.dart';
import 'package:tamuapp/core/script_parser.dart' show parseScriptLines;

/// The scalar type names in the order the page and the two refusals print them.
const List<String> scalarTypes = <String>[
  'number',
  'index',
  'bool',
  'colour',
  'uint32',
  'unknown',
];

/// The clause both refusals must carry, `vector<n>` being the shape rather than a scalar name.
const String scalarTypeList =
    'the scalar types are number, index, bool, colour, uint32, unknown and vector<n>';

/// The `SCRIPT_PARSE_UNKNOWN_TYPE` refusal [text] raises.
ScriptDiagnostic refusedType(String text) {
  final tree = parseScriptLines(
    lines: lexScript(text).lines,
    structNames: const {},
  );
  for (final diagnostic in tree.diagnostics) {
    if (diagnostic.name == ScriptDiagnostics.unknownType) return diagnostic;
  }
  fail(
    '`${text.trim().replaceAll('\n', ' | ')}` raised no '
    '${ScriptDiagnostics.unknownType}: '
    '${tree.diagnostics.map((diagnostic) => diagnostic.text).join(' | ')}',
  );
}

void main() {
  test('the lexer holds exactly the six scalar names', () {
    expect(scriptScalarTypeNames.toSet(), scalarTypes.toSet());
  });

  test('the statement-start branch names all six scalar types', () {
    // `foo bar` as a block's statement: two names in a row, and `foo` is not a type, so the
    // statement-start refusal is the one that fires (not the declaration-side `_type`).
    final refusal = refusedType('number p = 0\nif (p == 0):\n\tfoo bar\n');
    // ignore: avoid_print
    print('--- in a body: ${refusal.text}');
    expect(refusal.line, 3);
    expect(refusal.column, 2);
    expect(refusal.message, contains(scalarTypeList));
    expect(refusal.message, endsWith('(Script Language.md:25-26)'));
  });

  test('a top-level `foo bar` prints the same sentence', () {
    final refusal = refusedType('foo bar\n');
    // ignore: avoid_print
    print('--- top level: ${refusal.text}');
    expect(refusal.line, 1);
    expect(refusal.message, contains(scalarTypeList));
  });

  test('the declaration-side refusal lists the same types', () {
    // `const foo K = 0` reaches `_type`, the sibling refusal.
    final refusal = refusedType('const foo K = 0\n');
    // ignore: avoid_print
    print('--- declaration side: ${refusal.text}');
    expect(refusal.message, contains(scalarTypeList));
    expect(refusal.message, endsWith('(Script Language.md:25-26)'));
  });
}
