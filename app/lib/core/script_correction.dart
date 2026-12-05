/// What the editor offers to fix - and never rewrites by itself.
///
/// A correction is an *offer*: a range, the text that would replace it, and one sentence saying
/// why. Nothing in this file touches the document; the pane shows the reason and applies a
/// replacement only when the reader asks for it. That is the difference the card draws between
/// completion and correction, and it is also why [ScriptCorrection.replacement] is nullable: a
/// document can be wrong in a way no one-token rewrite repairs (an out-of-range subscript), and
/// then the offer is the sentence and the bound, with nothing to apply.
///
/// | rule | `Script Language.md` | correction |
/// | --- | --- | --- |
/// | `=` where `:=` belongs | `:88` "`:=` links a name to a field of the device's Register"; `:89` a store needs no alias | `SCRIPT_CORRECT_LINK_NOT_STORE` |
/// | `:=` where `=` belongs | `:88` an alias carries no type, because it is the field and not a copy | `SCRIPT_CORRECT_STORE_NOT_LINK` |
/// | `and`/`or`/`not` | `:110` "`&&`, `||` and `!` are symbols" | `SCRIPT_CORRECT_WORD_OPERATOR` |
/// | a number where an index is required | `:177` "nothing narrows a Q16.16 value"; `:134` `.floor()` is the whole number below | `SCRIPT_CORRECT_INDEX_WHOLE` |
/// | an out-of-range literal index | `:176` "An index at or above the vector's n ... is an error, and nothing is written" | `SCRIPT_CORRECT_INDEX_RANGE` (no replacement: the bound is the message) |
/// | a name one keystroke from a declared one | `:12` names are declared above the caret | `SCRIPT_CORRECT_NEAR_NAME` (suggest, never replace) |
library;

import 'script_ast.dart';
import 'script_lexer.dart';
import 'script_scope.dart';

/// The stable names a correction reports, in the front end's vocabulary.
abstract final class ScriptCorrectionNames {
  /// `name = @Block.Field`: the line stores into a name nothing declares and its right side is a
  /// block field, so the operator is the one that links (`Script Language.md:87-89`).
  static const linkNotStore = 'SCRIPT_CORRECT_LINK_NOT_STORE';

  /// `name := value`: `:=` links a name to a field, and this right side is a value.
  static const storeNotLink = 'SCRIPT_CORRECT_STORE_NOT_LINK';

  /// A word form of a logical operator; the language writes symbols (`Script Language.md:110`).
  static const wordOperator = 'SCRIPT_CORRECT_WORD_OPERATOR';

  /// A `number` written where an index is required: `.floor()` states the whole number below
  /// (`Script Language.md:134,177`).
  static const indexWhole = 'SCRIPT_CORRECT_INDEX_WHOLE';

  /// A subscript at or above the value's own bound (`Script Language.md:117,176`).
  static const indexRange = 'SCRIPT_CORRECT_INDEX_RANGE';

  /// A name the script does not declare, one keystroke away from one it does (`:12`).
  static const nearName = 'SCRIPT_CORRECT_NEAR_NAME';
}

/// One offer: a range in the document, the text that could replace it, and the reason in the
/// language of a non-programmer.
class ScriptCorrection {
  const ScriptCorrection({
    required this.name,
    required this.start,
    required this.end,
    required this.line,
    required this.column,
    required this.reason,
    this.replacement,
  });

  /// The stable name ([ScriptCorrectionNames]).
  final String name;

  /// The range [replacement] would stand in for: one token, never a line.
  final int start;
  final int end;

  /// The 1-based place of [start], for a row and a selection.
  final int line;
  final int column;

  /// One sentence saying what was written and why the other form is meant - never "invalid".
  final String reason;

  /// The text that would replace the range, or null when the correction is a refusal with a bound
  /// and nothing may be rewritten for it.
  final String? replacement;

  /// Whether applying this correction is a rewrite at all.
  bool get applies => replacement != null;

  /// [text] with the correction applied, or [text] itself when there is nothing to write.
  String applied(String text) =>
      replacement == null ? text : text.replaceRange(start, end, replacement!);

  @override
  String toString() =>
      '$name [$start,$end) -> ${replacement ?? 'nothing'} ($line:$column) $reason';
}

/// Every correction [text] invites, in source order.
///
/// The scan is pure and reads the lexer's own lines, so a document with a syntax error elsewhere
/// still gets its corrections: the caret line is not privileged, because the pane shows the offers
/// of the line the caret is on and the tests pin the offers of a whole document.
List<ScriptCorrection> scriptCorrections(
  String text, {
  ScriptSetup setup = const ScriptSetup(),
}) {
  final lexed = lexScript(text);
  final starts = _lineStarts(text);
  final declared = scriptDeclarations(lexed);
  final out = <ScriptCorrection>[];
  final seen = <String>{};

  int offsetOf(int line, ScriptToken token) =>
      starts[line - 1] + token.column - 1;

  bool declaredOnItsOwnLine(int line, String name) {
    for (final entry in declared) {
      if (entry.line == line && entry.name == name) return true;
    }
    return false;
  }

  for (final source in lexed.lines) {
    final tokens = source.tokens;
    if (tokens.isEmpty) continue;
    final names = scriptVisibleNames(declared, source.number);
    final values = [
      for (final entry in names)
        if (entry.isValue) entry,
    ];

    void offer(
      String name,
      ScriptToken token,
      String reason, {
      String? replacement,
    }) {
      final start = offsetOf(source.number, token);
      final key = '$name@$start';
      if (!seen.add(key)) return;
      out.add(
        ScriptCorrection(
          name: name,
          start: start,
          end: start + token.text.length,
          line: source.number,
          column: token.column,
          reason: reason,
          replacement: replacement,
        ),
      );
    }

    // ---------------------------------------------------------------------------------------------
    // `=` and `:=`
    // ---------------------------------------------------------------------------------------------
    final first = tokens[0];
    if (first.kind == ScriptTokenKind.identifier &&
        !declaredOnItsOwnLine(source.number, first.text) &&
        !names.any((entry) => entry.name == first.text)) {
      if (tokens.length >= 3 &&
          tokens[1].isSymbol('=') &&
          tokens[2].isSymbol('@')) {
        offer(
          ScriptCorrectionNames.linkNotStore,
          tokens[1],
          '`=` stores a value into a name that already exists, and nothing here declares '
          '`${first.text}`. `:=` is the form that links the name to the block field on the right, '
          'so the name and the field become one.',
          replacement: ':=',
        );
      }
    }
    if (tokens.length >= 3 &&
        tokens[0].kind == ScriptTokenKind.identifier &&
        tokens[1].isSymbol(':=') &&
        !tokens[2].isSymbol('@')) {
      offer(
        ScriptCorrectionNames.storeNotLink,
        tokens[1],
        '`:=` links a name to a block field, and this right side is a value, not a field. `=` is '
        'the form that stores a value into a name.',
        replacement: '=',
      );
    }

    // ---------------------------------------------------------------------------------------------
    // `and` / `or` / `not`
    // ---------------------------------------------------------------------------------------------
    const symbols = {
      'and': '&&',
      'or': '||',
      'not': '!',
    };
    for (var i = 0; i < tokens.length; i++) {
      final token = tokens[i];
      if (token.kind != ScriptTokenKind.identifier) continue;
      final symbol = symbols[token.text];
      if (symbol == null) continue;
      if (declaredOnItsOwnLine(source.number, token.text)) continue;
      final before = i == 0 ? null : tokens[i - 1];
      final where = token.text == 'not'
          ? _startsOperand(before, i)
          : _endsValue(before);
      if (!where) continue;
      offer(
        ScriptCorrectionNames.wordOperator,
        token,
        'the language has no word forms: `&&`, `||` and `!` are symbols '
        '(Script Language.md, "Values and Operators"). `$symbol` is what '
        '`${token.text}` means here.',
        replacement: symbol,
      );
    }

    // ---------------------------------------------------------------------------------------------
    // A number where an index is required
    // ---------------------------------------------------------------------------------------------
    for (var i = 0; i + 3 < tokens.length; i++) {
      if (!tokens[i].isName('index')) continue;
      if (tokens[i + 1].kind != ScriptTokenKind.identifier) continue;
      if (!tokens[i + 2].isSymbol('=')) continue;
      final value = tokens[i + 3];
      if (value.kind == ScriptTokenKind.decimal && value.text.contains('.')) {
        // A member call hangs off a name (`Script Language.md:136`: a member takes the value to
        // its left), and a literal is not one - so the literal's own whole part is the legal
        // rewrite, and `.floor()` is named as the member that gives it for a computed value.
        final whole = value.text.split('.').first;
        offer(
          ScriptCorrectionNames.indexWhole,
          value,
          'an index is a whole count, and ${value.text} is a fraction. $whole is the whole '
          'number below it - the member `${value.text}.floor()` is how a computed number states '
          'the same thing - and nothing narrows a fraction into an index (Script Language.md, '
          '"Compile-Time Checks").',
          replacement: whole,
        );
        continue;
      }
      if (value.kind == ScriptTokenKind.identifier &&
          !_startsOperand(value, i)) {
        final type = _typeOfName(values, value.text, setup);
        if (type != null && type.kind == ScriptTypeKind.number) {
          offer(
            ScriptCorrectionNames.indexWhole,
            value,
            'an index is a whole count, and `number` does not narrow into one. '
            '`${value.text}.floor()` states the whole number below.',
            replacement: '${value.text}.floor()',
          );
        }
      }
    }

    // ---------------------------------------------------------------------------------------------
    // An out-of-range literal index
    // ---------------------------------------------------------------------------------------------
    for (var i = 1; i + 1 < tokens.length; i++) {
      if (!tokens[i].isSymbol('[')) continue;
      if (tokens[i - 1].kind != ScriptTokenKind.identifier) continue;
      final subject = _typeOfName(values, tokens[i - 1].text, setup);
      if (subject == null) continue;
      // A vector takes one index; a matrix takes its row and then its column.
      if (subject.kind == ScriptTypeKind.matrix) {
        final row = tokens[i + 1];
        if (row.kind == ScriptTokenKind.decimal) {
          _offerRange(
            offer: offer,
            type: subject,
            literal: row,
            bound: subject.matrixRows ?? 0,
            what: 'the row',
          );
        }
        if (i + 3 < tokens.length &&
            tokens[i + 2].isSymbol(',') &&
            tokens[i + 3].kind == ScriptTokenKind.decimal) {
          _offerRange(
            offer: offer,
            type: subject,
            literal: tokens[i + 3],
            bound: subject.matrixColumns ?? 0,
            what: 'the column',
          );
        }
        continue;
      }
      if (subject.kind != ScriptTypeKind.vector) continue;
      final literal = tokens[i + 1];
      if (literal.kind != ScriptTokenKind.decimal) continue;
      _offerRange(
        offer: offer,
        type: subject,
        literal: literal,
        bound: subject.vectorLength ?? 0,
        what: 'the subscript',
      );
    }

    // ---------------------------------------------------------------------------------------------
    // A name one keystroke from a declared one
    // ---------------------------------------------------------------------------------------------
    for (var i = 0; i < tokens.length; i++) {
      final token = tokens[i];
      if (token.kind != ScriptTokenKind.identifier) continue;
      if (_isStructuralWord(token.text)) continue;
      if (declaredOnItsOwnLine(source.number, token.text)) continue;
      if (names.any((entry) => entry.name == token.text)) continue;
      final before = i == 0 ? null : tokens[i - 1];
      final after = i + 1 < tokens.length ? tokens[i + 1] : null;
      if (before != null && (before.isSymbol('@') || before.isSymbol('.'))) {
        continue;
      }
      if (after != null && after.isSymbol(':')) continue;
      final candidates = <String>[
        for (final entry in declared)
          if (_oneKeystrokeAway(token.text, entry.name)) entry.name,
      ];
      final unique = candidates.toSet().toList()..sort();
      if (unique.length != 1) continue;
      offer(
        ScriptCorrectionNames.nearName,
        token,
        'the script declares no `${token.text}`. `${unique.single}` is one keystroke away, so '
        'this may be it - the name is suggested, and nothing is replaced unless you ask.',
        replacement: unique.single,
      );
    }
  }
  out.sort((a, b) => a.start.compareTo(b.start));
  return List.unmodifiable(out);
}

/// Offers the refused index of a vector or a matrix, with the bound in the sentence.
///
/// A fraction is not an index and no rewrite may narrow one (`Script Language.md:177`), so the
/// literal's own whole part is offered as [ScriptCorrectionNames.indexWhole] - a member call hangs
/// off a name, never a literal (`:136`), which is why `.floor()` is only named for a computed
/// value. A whole literal at or above the bound is [ScriptCorrectionNames.indexRange] with no
/// replacement. The fractional case is guarded by [scriptIsWholeDecimal] before [scriptIntValue]
/// reads it: the lexer's `decimal` kind spells `1.5`, and a caret inside `v[1.` must not end the
/// pane in an exception.
void _offerRange({
  required void Function(
    String name,
    ScriptToken token,
    String reason, {
    String? replacement,
  })
  offer,
  required ScriptType type,
  required ScriptToken literal,
  required int bound,
  required String what,
}) {
  if (!scriptIsWholeDecimal(literal)) {
    final wholeText = literal.text.split('.').first;
    final whole = int.tryParse(wholeText);
    if (whole == null) return;
    if (whole >= bound) {
      offer(
        ScriptCorrectionNames.indexRange,
        literal,
        '$what ${literal.text} is a fraction, and its whole part $whole is outside '
        '`${type.text}`: the last index is ${bound - 1}, and an index at or above the count is an '
        'error (Script Language.md, "Compile-Time Checks"). Nothing is written until it is in '
        'range.',
      );
      return;
    }
    offer(
      ScriptCorrectionNames.indexWhole,
      literal,
      'an index is a whole count, and ${literal.text} is a fraction. $wholeText is the whole '
      'number below it - a computed number states the same thing with the member `.floor()` - and '
      'nothing narrows a fraction into an index (Script Language.md, "Compile-Time Checks").',
      replacement: wholeText,
    );
    return;
  }
  if (scriptIntValue(literal) < bound) return;
  offer(
    ScriptCorrectionNames.indexRange,
    literal,
    '$what ${literal.text} is outside `${type.text}`: the last index is ${bound - 1}, and an '
    'index at or above the count is an error (Script Language.md, "Compile-Time Checks"). '
    'Nothing is written until it is in range.',
  );
}

/// The type [name] holds among [values] (the names readable at this line), from the setup.
ScriptType? _typeOfName(
  List<ScriptDeclaredName> values,
  String name,
  ScriptSetup setup,
) {
  for (final entry in values) {
    if (entry.name == name) return scriptTypeOfName(entry, setup);
  }
  return null;
}

/// Whether [token] ends a value, so the next word is an operator position.
bool _endsValue(ScriptToken? token) {
  if (token == null) return false;
  return token.kind == ScriptTokenKind.identifier ||
      token.kind == ScriptTokenKind.decimal ||
      token.kind == ScriptTokenKind.hex ||
      token.isSymbol(')') ||
      token.isSymbol(']');
}

/// Whether a word at [at], with [before] its predecessor, starts an operand: the place a unary
/// `!` belongs.
bool _startsOperand(ScriptToken? before, int at) {
  if (before == null) return true;
  if (before.isSymbol('(') ||
      before.isSymbol(',') ||
      before.isSymbol('=') ||
      before.isSymbol(':=') ||
      before.isSymbol('[')) {
    return true;
  }
  const operators = {
    '==', '!=', '<', '<=', '>', '>=', '+', '-', '*', '/', '.*', './', '&&', '||', '!',
  };
  if (operators.contains(before.text)) return true;
  return before.isName('return') || before.isName('case');
}

/// Whether [word] is the language's own, so it is no misspelt name.
bool _isStructuralWord(String word) =>
    scriptReservedWords.contains(word) ||
    scriptTypeNames.contains(word) ||
    word == 'vector' ||
    word == 'matrix' ||
    scriptBoolLiteralNames.contains(word) ||
    word == 'index' ||
    word == 'case' ||
    word == 'default';

/// Whether [written] is one keystroke from [declared]: one substitution, insertion, deletion or
/// transposition of adjacent characters.
bool _oneKeystrokeAway(String written, String declared) {
  if (written == declared) return false;
  final a = written.codeUnits;
  final b = declared.codeUnits;
  if (a.length == b.length) {
    var differences = 0;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) differences++;
    }
    if (differences == 1) return true;
    for (var i = 0; i + 1 < a.length; i++) {
      if (a[i] == b[i + 1] && a[i + 1] == b[i]) {
        final rest = [...a]..removeAt(i + 1);
        final swapped = [...b]..removeAt(i);
        return _sameFrom(rest, swapped, i);
      }
    }
    return false;
  }
  if ((a.length - b.length).abs() != 1) return false;
  final longer = a.length > b.length ? a : b;
  final shorter = a.length > b.length ? b : a;
  var i = 0;
  while (i < shorter.length && longer[i] == shorter[i]) {
    i++;
  }
  return _sameFrom(longer, shorter, i + 1, shift: 1);
}

/// Whether [long] and [short] agree from [at] on, with [shift] the shorter list's offset.
bool _sameFrom(
  List<int> long,
  List<int> short,
  int at, {
  int shift = 0,
}) {
  for (var i = at; i < long.length; i++) {
    final j = i - shift;
    if (j < 0 || j >= short.length || long[i] != short[j]) return false;
  }
  return true;
}

/// Where each line begins in [text].
List<int> _lineStarts(String text) {
  final out = <int>[0];
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) == 0x0A) out.add(i + 1);
  }
  return out;
}
