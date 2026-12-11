/// The script language's lexical pass (`Docs/Services/Script Language.md` "Lexical").
///
/// A script is one declaration or statement to a line, so the pass produces *lines* rather than a
/// loose token stream: each [ScriptSourceLine] carries its 1-based source number, its indentation
/// depth in tabs, and its tokens. Blank lines and comment-only lines are dropped, because
/// `Script Language.md:6` gives a comment the rest of its line and `:4` makes a blank line free.
///
/// The refusals this pass owns are the two the document states in words:
///  * `Script Language.md:4`: "A space in a line's leading run is refused";
///  * `Script Language.md:7`: a decimal has no leading zero and "a point takes a digit on both
///    sides", so `007`, `1.` and `.5` are not numbers.
library;

import 'script_ast.dart' show ScriptType;
import 'script_diagnostics.dart';

/// The two values `true` and `false` (`Script Language.md:7`).
const Set<String> scriptBoolLiteralNames = {'true', 'false'};

/// The scalar type names (`Script Language.md:25`), `vector<n>` excluded because it needs a length.
///
/// `unknown` is one of them: it is a type a declaration may state, not a decompiler internal
/// (card t_e3198576).
const Set<String> scriptScalarTypeNames = {
  'number',
  'index',
  'bool',
  'colour',
  'uint32',
  'unknown',
};

/// Every type name that starts a `variable` line, `vector` included.
const Set<String> scriptTypeNames = {...scriptScalarTypeNames, 'vector'};

/// The words the grammar quotes as syntax rather than as names (`Script Language.md:15-41`).
///
/// A name the parser meets where one of these belongs is a refusal, not a declaration called `if`.
/// `input`, `output` and `sync` are NOT here: the language has no binding keyword, and an alias is
/// a name followed by `:=` (`Script Language.md:92`).
const Set<String> scriptReservedWords = {
  'const',
  'struct',
  'fn',
  'if',
  'else',
  'while',
  'for',
  'index',
  'break',
  'return',
  'yield',
  'end',
};

/// A token's kind. Punctuation and operators are one kind, because the grammar quotes their text.
enum ScriptTokenKind { identifier, decimal, hex, symbol }

/// One token with its place on the line.
class ScriptToken {
  const ScriptToken({
    required this.kind,
    required this.text,
    required this.line,
    required this.column,
  });

  final ScriptTokenKind kind;

  /// The token exactly as written: `value`, `12`, `0xFF`, `:=`.
  final String text;
  final int line;
  final int column;

  /// Whether the token is the identifier [text].
  bool isName(String text) =>
      kind == ScriptTokenKind.identifier && this.text == text;

  /// Whether the token is the symbol [text].
  bool isSymbol(String text) =>
      kind == ScriptTokenKind.symbol && this.text == text;

  @override
  String toString() => '$text@$line:$column';
}

/// One source line that holds a declaration or a statement.
class ScriptSourceLine {
  const ScriptSourceLine({
    required this.number,
    required this.depth,
    required this.tokens,
    required this.text,
  });

  /// The 1-based source line.
  final int number;

  /// The indentation, one per tab. `Script Language.md:4`: "One tab is one level".
  final int depth;

  final List<ScriptToken> tokens;

  /// The line's text after its comment, trimmed of the leading run, for diagnostics.
  final String text;
}

/// What the lexical pass produced.
class ScriptLexResult {
  const ScriptLexResult({
    required this.lines,
    required this.diagnostics,
    this.indents = const [],
    this.comments = const [],
  });

  final List<ScriptSourceLine> lines;
  final List<ScriptDiagnostic> diagnostics;

  /// Every line's leading run, with its absolute offset in [lexScript]'s text.
  ///
  /// The parser reads a line's indentation as [ScriptSourceLine.depth] and never needs this; a
  /// view of the text paints it, and it is recorded here rather than re-scanned so the two cannot
  /// disagree about where a line starts.
  final List<ScriptSpan> indents;

  /// Every `//` comment, with its absolute offset and the run to the line's end.
  ///
  /// `Script Language.md:6` gives a comment the rest of its line and the parser drops it; a view
  /// paints it, and a comment-only line - which the parser also drops - is exactly the line a
  /// reader looks for, so its span is recorded even though no [ScriptSourceLine] carries it.
  final List<ScriptSpan> comments;
}

/// A place in the document's text: an absolute UTF-16 offset and a length, the coordinates a text
/// view paints in and a selection uses.
class ScriptSpan {
  const ScriptSpan({required this.offset, required this.length});

  final int offset;
  final int length;

  int get end => offset + length;

  @override
  String toString() => '$offset+$length';
}

/// Splits [text] into lines and tokens, reporting layout and number refusals as diagnostics.
///
/// A line whose leading run holds a space is refused and dropped: the rest of the file keeps
/// parsing, so one bad line does not hide the others.
ScriptLexResult lexScript(String text) {
  final diagnostics = <ScriptDiagnostic>[];
  final lines = <ScriptSourceLine>[];
  final indents = <ScriptSpan>[];
  final comments = <ScriptSpan>[];
  final raw = text.split('\n');
  // Where each line begins in [text]: a token's column is 1-based within its line, so the absolute
  // offset a view paints at is the line's start plus the column less one.
  var lineStart = 0;
  for (var index = 0; index < raw.length; index++) {
    final number = index + 1;
    var content = raw[index];
    final at = lineStart;
    lineStart += raw[index].length + 1;
    if (content.endsWith('\r')) {
      content = content.substring(0, content.length - 1);
    }
    if (content.trim().isEmpty) continue;
    final leading = _leadingRun(content);
    // The leading run and the comment are recorded for EVERY line with content, including the
    // lines the parser drops below: a view of the text paints them, and a comment-only line is
    // one the reader still sees.
    if (leading.isNotEmpty) {
      indents.add(ScriptSpan(offset: at, length: leading.length));
    }
    final comment = content.indexOf('//');
    if (comment >= 0) {
      comments.add(
        ScriptSpan(offset: at + comment, length: content.length - comment),
      );
    }
    final afterRun = content.substring(leading.length);
    // A comment-only line is free, whether or not its comment is indented.
    if (afterRun.startsWith('//')) continue;
    final space = _spaceInLeadingRun(leading);
    if (space != null) {
      diagnostics.add(
        ScriptDiagnostic(
          name: ScriptDiagnostics.spaceIndent,
          severity: ScriptDiagnosticSeverity.error,
          line: number,
          column: space + 1,
          message:
              'a space in the leading run is refused: one tab is one level '
              '(Script Language.md:4)',
        ),
      );
      continue;
    }
    final tokens = <ScriptToken>[];
    _tokenize(content, number, leading.length, tokens, diagnostics);
    if (tokens.isEmpty) continue;
    lines.add(
      ScriptSourceLine(
        number: number,
        depth: leading.length,
        tokens: List.unmodifiable(tokens),
        text: afterRun.split('//').first.trimRight(),
      ),
    );
  }
  return ScriptLexResult(
    lines: List.unmodifiable(lines),
    diagnostics: List.unmodifiable(diagnostics),
    indents: List.unmodifiable(indents),
    comments: List.unmodifiable(comments),
  );
}

/// The leading run of tabs and spaces, without the line's content.
String _leadingRun(String line) {
  var at = 0;
  while (at < line.length && (line[at] == '\t' || line[at] == ' ')) {
    at++;
  }
  return line.substring(0, at);
}

/// The offset of the first space in [run], or null when the run is tabs only.
int? _spaceInLeadingRun(String run) {
  final at = run.indexOf(' ');
  return at < 0 ? null : at;
}

/// The two-character symbols, longest first so `:=` wins over `:` and `==` over `=`.
const List<String> _longSymbols = [
  ':=',
  '==',
  '!=',
  '<=',
  '>=',
  '&&',
  '||',
  '++',
  '--',
  '.*',
  './',
];

/// The one-character symbols the grammar quotes.
///
/// `@` opens a register reference: `lux := @Block.Frame` and `@Block.Field = value`
/// (`Script Language.md:92-96`).
const Set<String> _shortSymbols = {
  '@',
  '=',
  '<',
  '>',
  '+',
  '-',
  '*',
  '/',
  '%',
  '!',
  '(',
  ')',
  '[',
  ']',
  ':',
  ',',
  '.',
  '{',
  '}',
};

/// Splits one line into tokens from [start], appending refusals to [diagnostics].
void _tokenize(
  String line,
  int number,
  int start,
  List<ScriptToken> tokens,
  List<ScriptDiagnostic> diagnostics,
) {
  var at = start;
  while (at < line.length) {
    final char = line[at];
    if (char == ' ' || char == '\t') {
      at++;
      continue;
    }
    if (char == '/' && at + 1 < line.length && line[at + 1] == '/') {
      return;
    }
    if (_isDigit(char)) {
      at = _number(line, number, at, tokens, diagnostics);
      continue;
    }
    if (char == '.' &&
        at + 1 < line.length &&
        _isDigit(line[at + 1]) &&
        !_followsAddressComponent(tokens)) {
      // `Script Language.md:7`: "a point takes a digit on both sides", so `.5` is not a number.
      // A point that follows a NAME or a NUMBER is the address form's separator instead
      // (`@LeftEye.10`, `@0.1.5.4`, owner 2026-12-06), so it is a symbol there and the parser
      // decides what the component after it means.
      diagnostics.add(
        ScriptDiagnostic(
          name: ScriptDiagnostics.malformedNumber,
          severity: ScriptDiagnosticSeverity.error,
          line: number,
          column: at + 1,
          message: 'a point takes a digit on both sides (Script Language.md:7)',
        ),
      );
      at++;
      while (at < line.length && _isDigit(line[at])) {
        at++;
      }
      continue;
    }
    if (_isNameStart(char)) {
      var end = at + 1;
      while (end < line.length && _isNamePart(line[end])) {
        end++;
      }
      tokens.add(
        ScriptToken(
          kind: ScriptTokenKind.identifier,
          text: line.substring(at, end),
          line: number,
          column: at + 1,
        ),
      );
      at = end;
      continue;
    }
    final long = _longAt(line, at);
    if (long != null) {
      tokens.add(
        ScriptToken(
          kind: ScriptTokenKind.symbol,
          text: long,
          line: number,
          column: at + 1,
        ),
      );
      at += long.length;
      continue;
    }
    if (_shortSymbols.contains(char)) {
      // `++`, `--` and `+=` are not operators the language has, so each half is its own symbol and
      // the parser refuses the line as unexpected tokens rather than this pass inventing one.
      tokens.add(
        ScriptToken(
          kind: ScriptTokenKind.symbol,
          text: char,
          line: number,
          column: at + 1,
        ),
      );
      at++;
      continue;
    }
    diagnostics.add(
      ScriptDiagnostic(
        name: ScriptDiagnostics.unexpectedCharacter,
        severity: ScriptDiagnosticSeverity.error,
        line: number,
        column: at + 1,
        message: '`$char` is not a character the language has',
      ),
    );
    at++;
  }
}

/// The two-character symbol at [at], when one starts there.
String? _longAt(String line, int at) {
  for (final symbol in _longSymbols) {
    if (line.startsWith(symbol, at)) return symbol;
  }
  return null;
}

/// Reads one number literal at [at] and returns the offset past it.
///
/// A decimal is digits with an optional fraction; a hex literal is `0x` and hex digits. A leading
/// zero, a point without a digit on either side, and a `0x` with no digits are all refused, and no
/// token is added, so the parser reports the missing operand as well.
int _number(
  String line,
  int number,
  int at,
  List<ScriptToken> tokens,
  List<ScriptDiagnostic> diagnostics,
) {
  final start = at;
  void refuse(String message) {
    diagnostics.add(
      ScriptDiagnostic(
        name: ScriptDiagnostics.malformedNumber,
        severity: ScriptDiagnosticSeverity.error,
        line: number,
        column: start + 1,
        message: message,
      ),
    );
  }

  if (line[at] == '0' &&
      at + 1 < line.length &&
      (line[at + 1] == 'x' || line[at + 1] == 'X')) {
    var end = at + 2;
    while (end < line.length && _isHexDigit(line[end])) {
      end++;
    }
    if (end == at + 2) {
      refuse('`0x` needs a hex digit after it (Script Language.md:7)');
      return end;
    }
    tokens.add(
      ScriptToken(
        kind: ScriptTokenKind.hex,
        text: line.substring(at, end),
        line: number,
        column: at + 1,
      ),
    );
    return end;
  }
  var end = at;
  while (end < line.length && _isDigit(line[end])) {
    end++;
  }
  if (end - at > 1 && line[at] == '0') {
    refuse('a decimal has no leading zero (Script Language.md:7)');
    return end;
  }
  if (end < line.length && line[end] == '.') {
    final fraction = end + 1;
    var stop = fraction;
    while (stop < line.length && _isDigit(line[stop])) {
      stop++;
    }
    if (stop == fraction) {
      // A point with no digit after it is not a fraction. In an ADDRESS the point introduces the
      // next component instead (`@Block.3.Colour_1` - a numeric field and a named key, owner
      // 2026-12-06; card t_10773674), so the number ends here and the point is a symbol the parser
      // reads; anywhere else it is the malformed number `Script Language.md:7` refuses.
      if (!_inAddressComponent(tokens)) {
        refuse('a point takes a digit on both sides (Script Language.md:7)');
        return stop;
      }
    } else {
      end = stop;
    }
  }
  tokens.add(
    ScriptToken(
      kind: ScriptTokenKind.decimal,
      text: line.substring(at, end),
      line: number,
      column: at + 1,
    ),
  );
  return end;
}

bool _isDigit(String char) =>
    char.codeUnitAt(0) >= 0x30 && char.codeUnitAt(0) <= 0x39;

/// Whether the line's last token can be an address component, so a point after it is the address
/// form's own separator (`@LeftEye.10`, `@PWM[0].9`) rather than a malformed number's point (`.5`).
bool _followsAddressComponent(List<ScriptToken> tokens) {
  if (tokens.isEmpty) return false;
  final last = tokens.last;
  return last.kind == ScriptTokenKind.identifier ||
      last.kind == ScriptTokenKind.decimal ||
      last.isSymbol(']');
}

/// Whether the number being read is a COMPONENT of a register address: the token before it is the
/// `@` or the `.` that introduces a component (`@0.1.5.4`, `@Block.3.Colour_1`).
///
/// The difference matters where a point follows the number: in an address it separates the next
/// component, and anywhere else it is a malformed fraction (`Script Language.md:7`).
bool _inAddressComponent(List<ScriptToken> tokens) {
  if (tokens.isEmpty) return false;
  final last = tokens.last;
  return last.isSymbol('@') || last.isSymbol('.');
}

bool _isHexDigit(String char) {
  final code = char.codeUnitAt(0);
  return _isDigit(char) ||
      (code >= 0x41 && code <= 0x46) ||
      (code >= 0x61 && code <= 0x66);
}

bool _isNameStart(String char) {
  final code = char.codeUnitAt(0);
  return char == '_' ||
      (code >= 0x41 && code <= 0x5A) ||
      (code >= 0x61 && code <= 0x7A);
}

bool _isNamePart(String char) => _isNameStart(char) || _isDigit(char);

/// The integer value of a decimal or hex token. A subscript's index and a `vector<n>` length are
/// whole numbers, so this is the reader for them.
///
/// It throws on a fractional decimal (`1.5`), which the lexer's `decimal` kind also spells, so a
/// caller that has not checked [scriptIsWholeDecimal] first is a caller that can end the front end
/// in an exception. Ask that predicate before reading the value.
int scriptIntValue(ScriptToken token) => token.kind == ScriptTokenKind.hex
    ? int.parse(token.text.substring(2), radix: 16)
    : int.parse(token.text);

/// Whether [token] is a decimal literal whose value is a whole number an `int` can hold.
///
/// [scriptIntValue] runs `int.parse` on the token's text, which throws on two shapes the lexer's
/// `decimal` kind spells: a fraction (`1.5`) and a literal past `int`'s range
/// (`99999999999999999999`). Every caller that reads an integer asks this first. A
/// `vector<n>`/`matrix<r, c>` length and a literal subscript are whole-number positions, and
/// neither a fraction nor an oversized literal is a value the language has: the answer there is
/// "no integer", never an exception out of the completion or the correction.
bool scriptIsWholeDecimal(ScriptToken token) => scriptWholeIntValue(token) != null;

/// The value of [token] as a whole number, or null when it is not one.
///
/// This is the total reader behind [scriptIsWholeDecimal]: null for a non-decimal token, for a
/// fraction, and for a literal too large for `int`. The editor asks these readers on every caret
/// move (`v[1.`, `vector<99999999999999999999>`), so an unreadable literal must answer "no
/// integer" here rather than throw; a compile states the refusal by name.
int? scriptWholeIntValue(ScriptToken token) =>
    token.kind == ScriptTokenKind.decimal ? int.tryParse(token.text) : null;

/// The buffer index a render word's head names: `r0` is buffer 0, and `r` followed by anything
/// else is no head at all (null).
///
/// The render space's spelling is `@r<index>.<handle>.<word>` (`Script Language.md:27`), and this
/// is the one place the head is read, so the parser and the compile's "no block is named
/// `r<number>`" rule cannot disagree about which names belong to it.
int? scriptRenderIndex(String name) {
  if (name.length < 2 || !name.startsWith('r')) return null;
  return scriptDigitRun(name.substring(1));
}

/// [text] as a non-negative whole number, or null when it is not a run of decimal digits.
///
/// A render word's three numbers are written as digits, so `scriptWholeIntValue` (which reads a
/// token) cannot answer for the halves of one decimal token: `8.2` is ONE token whose two numbers
/// the point splits.
int? scriptDigitRun(String text) {
  if (text.isEmpty) return null;
  for (final unit in text.codeUnits) {
    if (unit < 0x30 || unit > 0x39) return null;
  }
  return int.tryParse(text);
}

/// The value of a decimal or hex token, fraction included, so `1.5` stays a `number`.
num scriptNumberValue(ScriptToken token) {
  if (token.kind == ScriptTokenKind.hex) {
    return int.parse(token.text.substring(2), radix: 16);
  }
  return token.text.contains('.')
      ? double.parse(token.text)
      : int.parse(token.text);
}

/// The type a written name spells, or null when the program declares no such type.
ScriptType? scriptTypeNamed(String name, Set<String> structNames) {
  switch (name) {
    case 'number':
      return const ScriptType.number();
    case 'index':
      return const ScriptType.index();
    case 'bool':
      return const ScriptType.bool();
    case 'colour':
      return const ScriptType.colour();
    case 'uint32':
      return const ScriptType.uint32();
    case 'unknown':
      return const ScriptType.unknown();
  }
  if (structNames.contains(name)) return ScriptType.named(name);
  return null;
}
