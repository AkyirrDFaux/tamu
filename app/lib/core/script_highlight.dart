/// The script editor's syntax colouring: the parser's own tokens, placed on the document's text.
///
/// There is ONE tokenizer - `script_lexer.dart`, the pass the parser reads - and this library adds
/// nothing to it but a classification. A second, hand-written highlighter would be a second opinion
/// about where a token starts and what it is, and the two opinions would drift: the text would be
/// painted one way and compiled another. So every span here comes from a [ScriptToken] the lexer
/// produced (or from the two regions the lexer records beside its tokens: a line's leading run and
/// its comment), and the only decisions this file makes are which of the language's words is a
/// keyword, a type name or a name, and which symbol is an operator rather than punctuation.
///
/// The kinds are the ones `Docs/Services/Script Language.md` "Lexical" and "Grammar" name:
///
///  * [ScriptHighlightKind.keyword] - a word the grammar quotes as syntax (`const`, `if`, `while`,
///    `end`, ...) and the two bool literals (`:7`);
///  * [ScriptHighlightKind.typeName] - a type the language spells (`number`, `index`, `bool`,
///    `colour`, `vector`, `matrix`; `:24-26`);
///  * [ScriptHighlightKind.name] - any other identifier: a declared name, a call, a struct field;
///  * [ScriptHighlightKind.alias] - a block field: the name a `:=` links to a field (`:92`) and the
///    name inside a `@Block.Field` reference (`:96`);
///  * [ScriptHighlightKind.integer], [ScriptHighlightKind.decimal], [ScriptHighlightKind.hex] - the
///    three number literals (`:7`);
///  * [ScriptHighlightKind.operator] - a symbol that acts (`+`, `*`, `.*`, `&&`, `=`, `:=`, ...);
///  * [ScriptHighlightKind.punctuation] - a symbol that groups or separates (`(`, `,`, `[`, `:`,
///    `@`, ...);
///  * [ScriptHighlightKind.comment] - `//` to the line's end (`:6`);
///  * [ScriptHighlightKind.tab] - a line's leading run (`:4`: one tab is one level).
///
/// Highlighting never rewrites the document: every span is an offset and a length into the string
/// the caller passed, and nothing here produces text.
library;

import 'script_diagnostics.dart';
import 'script_lexer.dart';

/// What a run of the document's text is, for the purpose of colouring it.
enum ScriptHighlightKind {
  keyword,
  typeName,
  name,
  alias,
  integer,
  decimal,
  hex,
  operator,
  punctuation,
  comment,
  tab,
}

/// One painted run: the kind, and where it sits in the document.
class ScriptHighlightSpan {
  const ScriptHighlightSpan({
    required this.offset,
    required this.length,
    required this.kind,
  });

  final int offset;
  final int length;
  final ScriptHighlightKind kind;

  int get end => offset + length;

  @override
  String toString() => '$kind@$offset+$length';

  @override
  bool operator ==(Object other) =>
      other is ScriptHighlightSpan &&
      other.offset == offset &&
      other.length == length &&
      other.kind == kind;

  @override
  int get hashCode => Object.hash(offset, length, kind);
}

/// The symbols that act: the arithmetic, comparison, logical and assignment operators of
/// `Docs/Services/Script Language.md` "Values and Operators", the elementwise pair of "Elementwise
/// Arithmetic", `++`/`--` and the `:=` link.
///
/// Everything else in `_shortSymbols` groups or separates and is punctuation. The two sets are
/// exhaustive over the lexer's symbol table, so a symbol the lexer learns later is punctuation
/// until it is named here.
const Set<String> scriptOperatorSymbols = {
  '+',
  '-',
  '*',
  '/',
  '.*',
  './',
  '<',
  '<=',
  '>',
  '>=',
  '==',
  '!=',
  '&&',
  '||',
  '!',
  '=',
  ':=',
  '++',
  '--',
};

/// The type names a `variable` or a declaration can start with. `index` is in the lexer's reserved
/// words too, because a name may not stand where one belongs; it is classified as a TYPE here,
/// which is how the grammar writes it (`scalar-type`).
const Set<String> _typeNames = {...scriptTypeNames, 'matrix'};

/// Every painted run of [text], in document order.
///
/// The list covers the tokens the parser consumed, the comments it dropped and the indentation it
/// read as a depth; a character none of them covers - a space between two tokens, the remainder of
/// a line the lexer refused - is painted with the base style, because it is not a token.
List<ScriptHighlightSpan> scriptHighlightSpans(String text) {
  if (text.isEmpty) return const [];
  final lexed = lexScript(text);
  final lineStarts = scriptLineStarts(text);
  final spans = <ScriptHighlightSpan>[
    for (final run in lexed.indents)
      ScriptHighlightSpan(
        offset: run.offset,
        length: run.length,
        kind: ScriptHighlightKind.tab,
      ),
    for (final comment in lexed.comments)
      ScriptHighlightSpan(
        offset: comment.offset,
        length: comment.length,
        kind: ScriptHighlightKind.comment,
      ),
  ];

  // The tokens, in the order the parser reads them, with the two contexts the classification
  // needs: the token after a name (an alias is a name followed by `:=`) and whether the walk is
  // inside a `@Block.Field` reference (both names there are the block's field).
  final tokens = <ScriptToken>[
    for (final line in lexed.lines) ...line.tokens,
  ];
  var inRegister = false;
  var previousLine = -1;
  for (var index = 0; index < tokens.length; index++) {
    final token = tokens[index];
    final offset = _offsetOf(token, lineStarts);
    if (offset == null) continue;
    // A `@Block.Field` reference never runs across a line's end: a line is a statement
    // (`Script Language.md:4`), so the next line starts outside it.
    if (token.line != previousLine) {
      inRegister = false;
      previousLine = token.line;
    }
    // A render word is ONE address (`Script Language.md:27`): `@r<index>.<handle>.<word>` is
    // painted as one span of the address kind, because its numbers are addresses and not number
    // literals. The parser reads the same run (`script_parser.dart` `_renderWord`).
    final renderEnd = _renderAddressEnd(tokens, index);
    if (renderEnd != null) {
      final last = tokens[renderEnd];
      final lastOffset = _offsetOf(last, lineStarts);
      if (lastOffset != null) {
        spans.add(
          ScriptHighlightSpan(
            offset: offset,
            length: lastOffset + last.text.length - offset,
            kind: ScriptHighlightKind.alias,
          ),
        );
        inRegister = false;
        index = renderEnd;
        continue;
      }
    }
    final next =
        index + 1 < tokens.length && tokens[index + 1].line == token.line
        ? tokens[index + 1]
        : null;
    spans.add(
      ScriptHighlightSpan(
        offset: offset,
        length: token.text.length,
        kind: _kindOf(token, next: next, inRegister: inRegister),
      ),
    );
    // `@` opens a register reference (`Script Language.md:96`) and the names and dots after it are
    // the field's; anything else ends it.
    if (token.isSymbol('@')) {
      inRegister = true;
    } else if (!(inRegister &&
        (token.kind == ScriptTokenKind.identifier || token.isSymbol('.')))) {
      inRegister = false;
    }
  }
  spans.sort((a, b) => a.offset.compareTo(b.offset));
  return List.unmodifiable(spans);
}

/// The index of the last token of a render address that starts at [at], or null when the tokens
/// there are not one.
///
/// The head is `@` followed by `r<digits>` ([scriptRenderIndex]); after it come `.` and a number
/// for the handle and the word, the last pair possibly inside ONE decimal token (`8.2`, because
/// the lexer reads a fraction as part of the number). A form being typed (`@r0`, `@r0.`) is
/// still one address, so a head alone or a trailing dot counts.
int? _renderAddressEnd(List<ScriptToken> tokens, int at) {
  if (at + 1 >= tokens.length) return null;
  final open = tokens[at];
  if (!open.isSymbol('@')) return null;
  final head = tokens[at + 1];
  if (head.line != open.line || head.kind != ScriptTokenKind.identifier) return null;
  if (scriptRenderIndex(head.text) == null) return null;
  var end = at + 1;
  while (end + 1 < tokens.length) {
    final dot = tokens[end + 1];
    if (dot.line != open.line || !dot.isSymbol('.')) break;
    if (end + 2 < tokens.length &&
        tokens[end + 2].line == open.line &&
        tokens[end + 2].kind == ScriptTokenKind.decimal) {
      end = end + 2;
      continue;
    }
    if (end + 2 >= tokens.length || tokens[end + 2].line != open.line) {
      // A trailing dot the writer is still typing.
      end = end + 1;
    }
    break;
  }
  return end;
}

/// The kind of [token]; [next] is the token after it and [inRegister] says whether a `@` reference
/// is open.
ScriptHighlightKind _kindOf(
  ScriptToken token, {
  required ScriptToken? next,
  required bool inRegister,
}) {
  switch (token.kind) {
    case ScriptTokenKind.identifier:
      if (inRegister) return ScriptHighlightKind.alias;
      if (_typeNames.contains(token.text)) return ScriptHighlightKind.typeName;
      if (scriptReservedWords.contains(token.text) ||
          scriptBoolLiteralNames.contains(token.text)) {
        return ScriptHighlightKind.keyword;
      }
      if (next != null && next.isSymbol(':=')) return ScriptHighlightKind.alias;
      return ScriptHighlightKind.name;
    case ScriptTokenKind.decimal:
      return token.text.contains('.')
          ? ScriptHighlightKind.decimal
          : ScriptHighlightKind.integer;
    case ScriptTokenKind.hex:
      return ScriptHighlightKind.hex;
    case ScriptTokenKind.symbol:
      return scriptOperatorSymbols.contains(token.text)
          ? ScriptHighlightKind.operator
          : ScriptHighlightKind.punctuation;
  }
}

/// The absolute offset of [token] in the document whose lines begin at [lineStarts], or null when
/// the token's line is outside the text (which cannot happen for a token the lexer produced).
int? _offsetOf(ScriptToken token, List<int> lineStarts) {
  final line = token.line - 1;
  if (line < 0 || line >= lineStarts.length) return null;
  return lineStarts[line] + token.column - 1;
}

/// Where each line of [text] begins, 1-based line N at index N-1.
///
/// This is the document's own indexing, not a tokenizer: the lexer reports a token's place as a
/// 1-based line and column, and a text view paints at an absolute offset.
List<int> scriptLineStarts(String text) {
  final starts = <int>[0];
  for (var at = 0; at < text.length; at++) {
    if (text.codeUnitAt(at) == 0x0A) starts.add(at + 1);
  }
  return starts;
}

/// One diagnostic, placed on the document's text.
///
/// The range is the range of the TOKEN the diagnostic's line and column point at - the same span
/// the highlighter paints - so the underline and the colouring cannot disagree about where a
/// refusal is. A diagnostic that points at no token (the end of a line, a space) is one character
/// wide, and one past the end of the document has no span at all and is not placed.
class ScriptDiagnosticSpan {
  const ScriptDiagnosticSpan({
    required this.diagnostic,
    required this.offset,
    required this.length,
  });

  final ScriptDiagnostic diagnostic;
  final int offset;
  final int length;

  int get end => offset + length;

  @override
  String toString() =>
      '${diagnostic.name}@$offset+$length (${diagnostic.line}:${diagnostic.column})';
}

/// Every [diagnostic] placed on [text], in document order.
///
/// [spans] is the highlight of the same text when the caller already has it; passing it (rather
/// than recomputing) is what makes the two ranges the same list.
List<ScriptDiagnosticSpan> scriptDiagnosticSpans(
  String text,
  Iterable<ScriptDiagnostic> diagnostics, {
  List<ScriptHighlightSpan>? spans,
}) {
  final placed = <ScriptDiagnosticSpan>[];
  if (text.isEmpty) return placed;
  final highlight = spans ?? scriptHighlightSpans(text);
  final lineStarts = scriptLineStarts(text);
  for (final diagnostic in diagnostics) {
    final line = diagnostic.line - 1;
    if (line < 0 || line >= lineStarts.length) continue;
    final at = lineStarts[line] + diagnostic.column - 1;
    if (at < 0 || at > text.length) continue;
    final token = _spanAt(highlight, at);
    if (token != null) {
      placed.add(
        ScriptDiagnosticSpan(
          diagnostic: diagnostic,
          offset: token.offset,
          length: token.length,
        ),
      );
      continue;
    }
    if (at == text.length) continue;
    placed.add(
      ScriptDiagnosticSpan(diagnostic: diagnostic, offset: at, length: 1),
    );
  }
  placed.sort((a, b) => a.offset.compareTo(b.offset));
  return placed;
}

/// The span of [spans] that covers [at], preferring the one that starts at it.
ScriptHighlightSpan? _spanAt(List<ScriptHighlightSpan> spans, int at) {
  ScriptHighlightSpan? inside;
  for (final span in spans) {
    if (span.offset == at) return span;
    if (at > span.offset && at < span.end) inside = span;
    if (span.offset > at) break;
  }
  return inside;
}
