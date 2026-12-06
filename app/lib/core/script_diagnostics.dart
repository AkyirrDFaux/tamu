/// The front end's diagnostics: a named error or warning with the line and column that produced
/// it (`Docs/Services/Script Language.md` "Compile-Time Checks").
///
/// The names are the app's, as `Docs/Services/Script.md` states for the error model ("the
/// human-readable names are the app's"), and the ones the document quotes are used verbatim:
/// `SCRIPT_COMPILE_VECTOR_LENGTH` (`:75`), `SCRIPT_COMPILE_BINDING_TYPE` (`:81`),
/// `SCRIPT_COMPILE_READ_ONLY_NAME` (`:120`), `SCRIPT_COMPILE_RECURSION` (`:115`) and
/// `SCRIPT_COMPILE_NO_BACK_EDGE` (`:119`). The `SCRIPT_PARSE_*` names are this front end's own,
/// for the lexical and grammatical refusals the document states in words without naming a code.
library;

/// One diagnostic: a stable name, a severity, a place and one sentence.
class ScriptDiagnostic {
  const ScriptDiagnostic({
    required this.name,
    required this.severity,
    required this.line,
    required this.column,
    required this.message,
  });

  /// The stable name the app shows and the tests assert, e.g. `SCRIPT_COMPILE_RECURSION`.
  final String name;

  final ScriptDiagnosticSeverity severity;

  /// The 1-based source line.
  final int line;

  /// The 1-based column of the offending token.
  final int column;

  /// One sentence naming what to do about it.
  final String message;

  /// `NAME (line:column): message`.
  String get text => '$name ($line:$column): $message';

  @override
  String toString() => text;
}

/// An error refuses the file; a warning is shown and the file is still written
/// (`Script Language.md:119`: an undecidable loop "warns that its trip count cannot be proven, and
/// still compiles").
enum ScriptDiagnosticSeverity { error, warning }

/// Every name the front end reports.
///
/// The `SCRIPT_PARSE_*` half belongs to the lexical pass and the parser; the `SCRIPT_COMPILE_*`
/// half is the checks the document names, plus the two it states in words without naming.
abstract final class ScriptDiagnostics {
  // --- layout and syntax -----------------------------------------------------------------------

  /// `Script Language.md:4`: "A space in a line's leading run is refused."
  static const spaceIndent = 'SCRIPT_PARSE_SPACE_INDENT';

  /// `Script Language.md:4`: a block is "the run of lines indented exactly one tab deeper".
  static const indent = 'SCRIPT_PARSE_INDENT';

  /// `Script Language.md:5`: "A header ends in `:`".
  static const missingColon = 'SCRIPT_PARSE_MISSING_COLON';

  /// A token the grammar has no place for.
  static const unexpectedToken = 'SCRIPT_PARSE_UNEXPECTED_TOKEN';

  /// A character outside the language's alphabet.
  static const unexpectedCharacter = 'SCRIPT_PARSE_UNEXPECTED_CHARACTER';

  /// `Script Language.md:7`: a decimal has no leading zero, and "a point takes a digit on both
  /// sides".
  static const malformedNumber = 'SCRIPT_PARSE_MALFORMED_NUMBER';

  /// A `type` the program does not declare (`Script Language.md:25`).
  static const unknownType = 'SCRIPT_PARSE_UNKNOWN_TYPE';

  /// `Script Language.md:75`: "A struct's fields are the five scalar types, so no struct holds
  /// another."
  static const structFieldType = 'SCRIPT_PARSE_STRUCT_FIELD_TYPE';

  /// A shape is written in cells whose type it states: `vector<unknown>` and `matrix<unknown, 3>`
  /// are refused, because `unknown` says the cell's type is NOT known and a shape is a count of
  /// `number` cells. `unknown` is one cell, so it cannot size anything (card t_e3198576).
  static const unknownShape = 'SCRIPT_PARSE_UNKNOWN_SHAPE';

  /// `Script Language.md:95`: "comparisons do not chain: `a < b < c` is refused."
  static const chainedComparison = 'SCRIPT_PARSE_CHAINED_COMPARISON';

  /// A condition is an expression (`Script Language.md:38`), so `=` there is the `==` mistake.
  static const assignInCondition = 'SCRIPT_PARSE_ASSIGN_IN_CONDITION';

  /// `Script Language.md:12`: `program = declaration* statement*`.
  static const declarationOrder = 'SCRIPT_PARSE_DECLARATION_ORDER';

  /// `Script Language.md:172-174`: "`_` is no name either ... a declaration of it, an argument, an
  /// initialiser and an operand each refuse it. `_` stands only in a result list."
  static const underscoreName = 'SCRIPT_PARSE_UNDERSCORE_NAME';

  /// `Script Language.md:146`: "The selector is a scalar, and a compound is refused."
  static const switchSelector = 'SCRIPT_COMPILE_SWITCH_SELECTOR';

  /// `Script Language.md:158`: "Two cases of one value are refused, because the second could never
  /// run, and at most one `default` is written, for the same reason."
  static const caseDuplicate = 'SCRIPT_COMPILE_CASE_DUPLICATE';

  // --- checks the document names ---------------------------------------------------------------

  /// `Script Language.md:75`: "a count that disagrees with the vector's n is refused with
  /// `SCRIPT_COMPILE_VECTOR_LENGTH` and the declaration."
  static const vectorLength = 'SCRIPT_COMPILE_VECTOR_LENGTH';

  /// `Script Language.md:81`: a struct "that matches in part is refused with
  /// `SCRIPT_COMPILE_BINDING_TYPE` and the declaration`.
  ///
  /// The analysis no longer compares a declared struct with a block's keys, because an alias
  /// carries no type to compare (`Script Language.md:87`); the compile raises the same name when
  /// the metadata the caller gives it describes a field a script cannot hold as cells.
  static const bindingType = 'SCRIPT_COMPILE_BINDING_TYPE';

  /// `Script Language.md:120`: a store into a constant's name "is refused with
  /// `SCRIPT_COMPILE_READ_ONLY_NAME` and the name". Whether a store into a field may land is the
  /// field's own read-only flag, which the compile holds and refuses by the same name.
  static const readOnlyName = 'SCRIPT_COMPILE_READ_ONLY_NAME';

  /// `Script Language.md:115`: "A call cycle is refused with `SCRIPT_COMPILE_RECURSION`".
  static const recursion = 'SCRIPT_COMPILE_RECURSION';

  /// `Script Language.md:119`: "A loop proven never to end, with no `yield`, `delay` or `end` in
  /// its body, is refused with `SCRIPT_COMPILE_NO_BACK_EDGE` and names the loop."
  static const noBackEdge = 'SCRIPT_COMPILE_NO_BACK_EDGE';

  /// A literal in a `uint32` site is negative, fractional, or past 4294967295 (card t_537d3062).
  static const uint32Range = 'SCRIPT_COMPILE_UINT32_RANGE';

  /// An expression mixes a `uint32` with another type; no silent promotion exists (card
  /// t_537d3062).
  static const uint32Mix = 'SCRIPT_COMPILE_UINT32_MIX';

  /// A literal in an `unknown` site is fractional or outside the cell's 32 bits, so it has no raw
  /// cell to write (card t_e3198576).
  static const unknownLiteral = 'SCRIPT_COMPILE_UNKNOWN_LITERAL';

  /// A value whose type is not known is put where a known type is declared. `unknown` states the
  /// cell's type is not known; it is no wildcard and no cast, so the store is refused by kind
  /// naming both types (card t_e3198576).
  static const unknownAssign = 'SCRIPT_COMPILE_UNKNOWN_ASSIGN';

  // --- checks the document states without naming a code ----------------------------------------

  /// `Script Language.md:117`: "An index at or above the vector's n is an error, and nothing is
  /// written." The document names no code for it.
  static const indexRange = 'SCRIPT_COMPILE_INDEX_RANGE';

  /// `Script Language.md:109`: "`break` leaves the innermost loop", so a `break` with no loop
  /// around it is refused. The document names no code for it.
  static const breakOutsideLoop = 'SCRIPT_COMPILE_BREAK_OUTSIDE_LOOP';

  /// `Script Language.md:111-113`: a call takes its signature's parameters and a results-assignment
  /// takes one target per result. The document names no code for it.
  static const callArity = 'SCRIPT_COMPILE_CALL_ARITY';

  /// `Script Language.md:122`: "A builtin is a name the language predeclares, so a call to one
  /// needs no declaration" - every other call needs one. The app already names this
  /// `SCRIPT_COMPILE_NO_FUNCTION` (`script_compiler.dart`).
  static const noFunction = 'SCRIPT_COMPILE_NO_FUNCTION';

  /// `Script Language.md:119`: an undecidable loop's warning. The document says the compile warns
  /// "that its trip count cannot be proven" without naming a code.
  static const tripCount = 'SCRIPT_COMPILE_TRIP_COUNT';

  /// `Script Language.md:116`: "`.*` and `./` multiply and divide element by element, on two
  /// operands of one shape: two `vector<n>` of one n, or two `matrix<r, c>` of one r and one c."
  /// A pair that is not one shape is refused here rather than lowered to a different program.
  static const elementwiseShape = 'SCRIPT_COMPILE_ELEMENTWISE_SHAPE';

  /// `Script Language.md:118`: "`*` and `/` between two compounds are refused, because the
  /// product of two vectors is no vector."
  static const compoundProduct = 'SCRIPT_COMPILE_COMPOUND_PRODUCT';

  /// `Script Language.md:126`: "`m[1, 0]` is one element of it, the row first and the column
  /// second." A second subscript on anything but a matrix is a shape refusal.
  static const subscriptShape = 'SCRIPT_COMPILE_SUBSCRIPT_SHAPE';

  /// `Script Language.md:133`: "`a.dot(b)` is the dot product of two `vector<n>` of one n, and a
  /// pair of other lengths is refused."
  static const dotShape = 'SCRIPT_COMPILE_DOT_SHAPE';

  /// `Script Language.md:136`: "A name that is no member is refused where it stands, because the
  /// list above is the whole of them."
  static const noMember = 'SCRIPT_COMPILE_NO_MEMBER';

  /// `Script Language.md:130-136`: a member acts on the kind of value it is written for - `size`,
  /// `sum` and `dot` on a vector, `rows` and `cols` on a matrix, `floor`/`ceil`/`round` on a
  /// number - and a member written on another kind is refused.
  static const memberSubject = 'SCRIPT_COMPILE_MEMBER_SUBJECT';

  /// `Script Language.md:75`: a bracketed literal fills a struct's fields in order, so its count
  /// must equal the field count. The document names a code only for the vector case.
  static const structFields = 'SCRIPT_COMPILE_STRUCT_FIELDS';

  /// `Script Language.md:103`: "A condition is a `bool`". The document names no code for a
  /// condition of another type.
  static const conditionType = 'SCRIPT_COMPILE_CONDITION_TYPE';

  /// `Script Language.md:113`: "`return a, b` leaves the results in declaration order, and a body
  /// that states results carries every one of them on every path." The document names no code for
  /// a `return` whose count disagrees with the result list.
  static const returnCount = 'SCRIPT_COMPILE_RETURN_COUNT';

  // --- the setup-level warning (app-side) -------------------------------------------------------

  /// Two scripts of one setup write the same field.
  ///
  /// This is not a compile diagnostic: no single script can see it, the compile is never given
  /// another script, and nothing is refused (Akyirr, 2026-12-06: "only thing that could happen is
  /// the app warning you that there is a possible conflict between two scripts writing to a same
  /// field... but no prevention"). The warning is advice with the facts in it
  /// (`script_write_conflicts.dart`), shown by the Scripts page and by the editor of a script the
  /// conflict names.
  static const writeConflict = 'SCRIPT_WRITE_CONFLICT';
}
