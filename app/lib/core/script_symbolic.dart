/// The script editor's symbolic view: a projection of the document's TEXT, rendered from the
/// parsed tree, whose edits are the smallest text edit that expresses them.
///
/// `Script Language.md:1` makes the text the whole program, so this file owns no second document:
/// [ScriptSymbolicDocument] holds the text it was built from, the parse tree, and one row per
/// declaration and statement with the source lines it occupies. The view renders rows; nothing
/// here re-prints the script, and no operation ever rebuilds the file from the tree. Four
/// consequences the card asks for:
///
///  * **the rest of the file is byte-identical.** Every operation builds the whole text it intends
///    and then [ScriptTextEdit] is cut down to the range that actually differs
///    ([_minimalEdit]), so a literal edit is those digits and an insert is a zero-width span at
///    the line it goes in. The owner's alignment, blank lines and comments are not touched.
///  * **an edit that cannot be said is refused.** [ScriptSymbolicResult.refusal] carries a
///    sentence instead of an edit; a result that does not re-parse is refused with the parser's
///    own named diagnostic, never written and never silently replaced by something else.
///  * **both views re-parse the same text.** Apply an edit and build a new
///    [ScriptSymbolicDocument] from the result: the rows are the tree of the new text, so the
///    symbolic view and the text pane cannot disagree.
///  * **one history.** [ScriptDocumentHistory] holds documents, not gestures: a symbolic edit is
///    one [ScriptDocumentHistory.record], and [scriptShiftOffset] moves the caret across it.
///
/// A row's label is the printer's own line for the node (`script_printer.dart`), so what the view
/// shows is the tree's reading of the line; a value the printer cannot state exactly (an inexact
/// Q16.16 literal) falls back to the line's own text, and the row says so in [row.labelFromText].
library;

import 'dart:math' as math;

import 'script_ast.dart';
import 'script_diagnostics.dart';
import 'script_frontend.dart' show ScriptParseResult, parseScriptText;
import 'script_printer.dart' show ScriptPrintRefusal, printScript;

/// What one row of the symbolic view stands for, for its chip.
enum ScriptSymbolicRowKind {
  alias,
  constant,
  variable,
  struct,
  function,
  fieldStore,
  assign,
  resultAssign,
  call,
  conditional,
  loop,
  switchStatement,
  flow,
}

extension ScriptSymbolicRowKindLabel on ScriptSymbolicRowKind {
  /// The word the row's chip shows.
  String get label => switch (this) {
    ScriptSymbolicRowKind.alias => 'alias',
    ScriptSymbolicRowKind.constant => 'const',
    ScriptSymbolicRowKind.variable => 'var',
    ScriptSymbolicRowKind.struct => 'struct',
    ScriptSymbolicRowKind.function => 'fn',
    ScriptSymbolicRowKind.fieldStore => 'store',
    ScriptSymbolicRowKind.assign => 'set',
    ScriptSymbolicRowKind.resultAssign => 'results',
    ScriptSymbolicRowKind.call => 'call',
    ScriptSymbolicRowKind.conditional => 'if',
    ScriptSymbolicRowKind.loop => 'loop',
    ScriptSymbolicRowKind.switchStatement => 'switch',
    ScriptSymbolicRowKind.flow => 'flow',
  };
}

/// Whether an atom is a written literal or a `@Block.Field` reference.
enum ScriptSymbolicAtomKind { literal, field }

/// One editable atom of a row: a literal's own characters, or a field reference.
///
/// [start] and [end] are absolute UTF-16 offsets in the document's text and cover the atom
/// exactly as it is written ([text]); the slice is checked when the atom is built, so a node the
/// parser synthesised (an increment's implicit `1` sits at the `++`) has no atom and no control.
class ScriptSymbolicAtom {
  const ScriptSymbolicAtom({
    required this.kind,
    required this.start,
    required this.end,
    required this.text,
    required this.rowIndex,
    this.literal,
    this.field,
  });

  final ScriptSymbolicAtomKind kind;

  /// The literal, when [kind] is [ScriptSymbolicAtomKind.literal].
  final ScriptLiteral? literal;

  /// The field reference, when [kind] is [ScriptSymbolicAtomKind.field].
  final ScriptFieldRef? field;

  /// The index of the [ScriptSymbolicRow] the atom stands in.
  final int rowIndex;

  final int start;
  final int end;

  /// The atom exactly as the document writes it: `197`, `0xFF`, `true`, `@Display.Frame`.
  final String text;

  /// The written literal kind, for a literal atom.
  ScriptLiteralKind? get literalKind => literal?.kind;
}

/// One declaration or statement, with the source lines it occupies and the rows nested in it.
class ScriptSymbolicRow {
  const ScriptSymbolicRow({
    required this.node,
    required this.kind,
    required this.label,
    required this.labelFromText,
    required this.depth,
    required this.indent,
    required this.lineStart,
    required this.lineEnd,
    required this.parent,
    required this.blockId,
    required this.indexInBlock,
    required this.blockSize,
    required this.children,
  });

  /// The tree node this row stands for.
  final ScriptNode node;

  final ScriptSymbolicRowKind kind;

  /// The line as the printer states it, trimmed of its indentation (the view indents the row).
  final String label;

  /// Whether [label] is the line's own text because the printer refused the tree's value, so the
  /// view can say so instead of pretending the tree stated it.
  final bool labelFromText;

  /// The nesting level, counted from the document's own leading tabs.
  final int depth;

  /// The exact leading run of [lineStart] in the document (one tab per level).
  final String indent;

  /// The 1-based first line of the row: its header.
  final int lineStart;

  /// The 1-based last line the row occupies, body and `else`/`case` arms included.
  final int lineEnd;

  /// The row this one is nested in, or null at the top level.
  final ScriptSymbolicRow? parent;

  /// The body list this row belongs to: two rows trade places only within one block.
  final int blockId;

  /// This row's place in [blockId], and how many rows that block holds.
  final int indexInBlock;
  final int blockSize;

  /// The rows nested in this one, in document order.
  final List<ScriptSymbolicRow> children;

  /// Whether the row opens a block of its own.
  bool get opensBlock => children.isNotEmpty;

  /// The row's atoms (`atoms` of the document), by index.
  @override
  String toString() => '${kind.label} L$lineStart-$lineEnd $label';
}

/// The document's text and its symbolic projection: rows, atoms and the parse they came from.
///
/// Built by [ScriptSymbolicDocument.parse]; a text that does not parse still yields a document -
/// with its diagnostics and [refusal] - so the page can show WHY the symbolic controls are off
/// instead of an empty box.
class ScriptSymbolicDocument {
  ScriptSymbolicDocument._({
    required this.text,
    required this.parse,
    required this.rows,
    required this.atoms,
    required this.lines,
    required List<int> lineStarts,
  }) : _lineStarts = lineStarts;

  /// Parses [text] and projects it.
  factory ScriptSymbolicDocument.parse(String text) {
    final parse = parseScriptText(text);
    final lines = text.split('\n');
    final lineStarts = <int>[];
    var at = 0;
    for (var i = 0; i < lines.length; i++) {
      lineStarts.add(at);
      at += lines[i].length + 1;
    }
    final builder = _Projection(text, lines);
    final program = parse.program;
    if (program != null) builder.build(program);
    return ScriptSymbolicDocument._(
      text: text,
      parse: parse,
      rows: List.unmodifiable(builder.rows),
      atoms: List.unmodifiable(builder.atoms),
      lines: List.unmodifiable(lines),
      lineStarts: List.unmodifiable(lineStarts),
    );
  }

  /// The document exactly as it stands: this is the truth both views read.
  final String text;

  /// The front end's parse of [text].
  final ScriptParseResult parse;

  /// Every declaration and statement, in document order (a row before the rows it nests).
  final List<ScriptSymbolicRow> rows;

  /// Every editable literal and field reference, in document order.
  final List<ScriptSymbolicAtom> atoms;

  /// The text's lines, `text.split('\n')`: line N is `lines[N - 1]`, and joining them with a
  /// newline reproduces [text] byte for byte (the trailing empty element keeps a final newline).
  final List<String> lines;

  final List<int> _lineStarts;

  /// Whether the text is a whole program: no error, and a tree to project.
  bool get ok => parse.ok;

  /// The first refusal, in the compiler's `NAME (line:column): sentence` form, or null.
  String? get refusal {
    if (ok) return null;
    final errors = parse.errors;
    if (errors.isNotEmpty) return errors.first.text;
    return 'The document does not parse, so it has no symbolic projection.';
  }

  /// The front end's diagnostics, for the view's information line.
  List<ScriptDiagnostic> get diagnostics => parse.diagnostics;

  /// The absolute offset of a 1-based line and column, or null when the place is outside the
  /// document.
  int? offsetOf(int line, int column) {
    if (line < 1 || line > _lineStarts.length) return null;
    final start = _lineStarts[line - 1];
    final end = start + lines[line - 1].length;
    final at = start + column - 1;
    return at < start || at > end ? null : at;
  }

  /// The line at 1-based [line], trimmed of trailing whitespace, or null.
  String? lineText(int line) =>
      line < 1 || line > lines.length ? null : lines[line - 1].trimRight();

  /// The rows that share [row]'s body list, in document order.
  List<ScriptSymbolicRow> siblingsOf(ScriptSymbolicRow row) => [
    for (final other in rows)
      if (other.blockId == row.blockId) other,
  ];

  /// The atoms in [row], in document order.
  List<ScriptSymbolicAtom> atomsIn(ScriptSymbolicRow row) {
    final index = rows.indexOf(row);
    if (index < 0) return const [];
    return [for (final atom in atoms) if (atom.rowIndex == index) atom];
  }

  /// The atom that starts at [offset], when there is one.
  ScriptSymbolicAtom? atomAt(int offset) {
    for (final atom in atoms) {
      if (atom.start == offset) return atom;
    }
    return null;
  }

  /// The document rebuilt from its rows and the lines between them.
  ///
  /// The symbolic view never re-prints the script; this walk is the proof that the projection
  /// covers every byte: each row contributes the lines it occupies, verbatim, and every line no
  /// row covers (a comment, a blank line, an `else:` or `case` line) is emitted as it stands.
  /// Round trip: `symbolicRoundTrip(document) == document.text`.
  String get reassembled {
    final buffer = StringBuffer();
    var line = 1;
    final ordered = [...rows]..sort((a, b) => a.lineStart.compareTo(b.lineStart));
    for (final row in ordered) {
      if (row.lineStart < line) continue;
      _writeLines(buffer, line, row.lineStart - 1);
      _writeLines(buffer, row.lineStart, row.lineEnd);
      line = row.lineEnd + 1;
    }
    _writeLines(buffer, line, lines.length);
    return buffer.toString();
  }

  void _writeLines(StringBuffer buffer, int from, int to) {
    for (var at = from; at <= to; at++) {
      if (at < 1 || at > lines.length) continue;
      buffer.write(lines[at - 1]);
      if (at < lines.length) buffer.write('\n');
    }
  }
}

/// The round trip the card names: text -> symbolic projection -> text, with no edit.
String symbolicRoundTrip(ScriptSymbolicDocument document) => document.reassembled;

/// One text edit: replace `[start, end)` of the document with [replacement].
///
/// It is always the smallest range that expresses the change, which is what keeps an edit from
/// reformatting the rest of the file. [control] names the symbolic control that produced it, and
/// [summary] is the sentence the page logs and the tests quote.
class ScriptTextEdit {
  const ScriptTextEdit({
    required this.start,
    required this.end,
    required this.replacement,
    required this.control,
    required this.summary,
  });

  final int start;
  final int end;
  final String replacement;
  final String control;
  final String summary;

  /// How many characters the document gains (negative for a shrink).
  int get delta => replacement.length - (end - start);

  /// Whether the edit touches no character: still a real insert or delete.
  bool get isInsert => start == end;

  /// Applies this edit to [text].
  String apply(String text) => text.replaceRange(start, end, replacement);

  @override
  String toString() => '$control [$start,$end) -> ${replacement.length} chars';
}

/// What a symbolic control produced: an applied [edit], or the [refusal] that stopped it.
class ScriptSymbolicResult {
  const ScriptSymbolicResult.applied(ScriptTextEdit this.edit) : refusal = null;

  const ScriptSymbolicResult.refused(String this.refusal) : edit = null;

  final ScriptTextEdit? edit;

  /// The sentence a refused control shows, in exactly the words the rule requires.
  final String? refusal;

  bool get ok => edit != null;
}

// ---------------------------------------------------------------------------------------------
// The projection
// ---------------------------------------------------------------------------------------------

/// Walks one program and builds its rows and atoms.
class _Projection {
  _Projection(this.text, this.lines);

  final String text;
  final List<String> lines;
  final List<ScriptSymbolicRow> rows = [];
  final List<ScriptSymbolicAtom> atoms = [];
  int _blocks = 0;

  void build(ScriptProgram program) {
    final declarations = _blockId();
    for (var i = 0; i < program.declarations.length; i++) {
      _row(program.declarations[i], null, declarations, i, program.declarations.length);
    }
    final statements = _blockId();
    for (var i = 0; i < program.statements.length; i++) {
      _row(program.statements[i], null, statements, i, program.statements.length);
    }
  }

  int _blockId() => _blocks++;

  String _leadingRun(int line) {
    if (line < 1 || line > lines.length) return '';
    final content = lines[line - 1];
    var at = 0;
    while (at < content.length && (content[at] == '\t' || content[at] == ' ')) {
      at++;
    }
    return content.substring(0, at);
  }

  String _sourceLine(int line) {
    if (line < 1 || line > lines.length) return '';
    return lines[line - 1].trim();
  }

  /// The row for [node], then the rows nested in it.
  ScriptSymbolicRow _row(
    ScriptNode node,
    ScriptSymbolicRow? parent,
    int blockId,
    int indexInBlock,
    int blockSize,
  ) {
    final indent = _leadingRun(node.line);
    final label = _label(node);
    final row = ScriptSymbolicRow(
      node: node,
      kind: _kindOf(node),
      label: label.$1,
      labelFromText: label.$2,
      depth: indent.length,
      indent: indent,
      lineStart: node.line,
      lineEnd: _lastLine(node),
      parent: parent,
      blockId: blockId,
      indexInBlock: indexInBlock,
      blockSize: blockSize,
      children: const [],
    );
    // The children are built into a mutable list and the row is replaced by one that carries it,
    // so a row is immutable once it is in `rows`.
    final children = <ScriptSymbolicRow>[];
    final placed = ScriptSymbolicRow(
      node: row.node,
      kind: row.kind,
      label: row.label,
      labelFromText: row.labelFromText,
      depth: row.depth,
      indent: row.indent,
      lineStart: row.lineStart,
      lineEnd: row.lineEnd,
      parent: row.parent,
      blockId: row.blockId,
      indexInBlock: row.indexInBlock,
      blockSize: row.blockSize,
      children: children,
    );
    rows.add(placed);
    _children(node, placed, children);
    _collectAtoms(node, rows.length - 1);
    return placed;
  }

  void _children(
    ScriptNode node,
    ScriptSymbolicRow row,
    List<ScriptSymbolicRow> children,
  ) {
    void statements(List<ScriptStatement> body, int depth) {
      if (body.isEmpty) return;
      final blockId = _blockId();
      for (var i = 0; i < body.length; i++) {
        children.add(
          _row(body[i], row, blockId, i, body.length),
        );
      }
    }

    if (node is ScriptFunctionDecl) statements(node.body, row.depth + 1);
    if (node is ScriptIf) {
      for (final branch in node.branches) {
        statements(branch.body, row.depth + 1);
      }
      final elseBody = node.elseBody;
      if (elseBody != null) statements(elseBody, row.depth + 1);
    }
    if (node is ScriptSwitch) {
      for (final arm in node.cases) {
        statements(arm.body, row.depth + 1);
      }
    }
    if (node is ScriptWhile) statements(node.body, row.depth + 1);
    if (node is ScriptForIndex) statements(node.body, row.depth + 1);
    if (node is ScriptForSelector) statements(node.body, row.depth + 1);
  }

  /// The row's label: the printer's own line for the node.
  ///
  /// The printer states the tree's value of every literal, which is what makes this a projection
  /// of the tree rather than of the text. When it refuses (a literal with no exact Q16.16 form)
  /// the line's own text stands in, and the row says the label is the text's.
  (String, bool) _label(ScriptNode node) {
    try {
      final printed = node is ScriptDeclaration
          ? printScript(
              ScriptProgram(declarations: [node], statements: const []),
            )
          : node is ScriptStatement
          ? printScript(
              ScriptProgram(declarations: const [], statements: [node]),
            )
          : '';
      final first = printed.split('\n').first.trimRight();
      if (first.isEmpty) return (_sourceLine(node.line), true);
      return (first, false);
    } on ScriptPrintRefusal {
      return (_sourceLine(node.line), true);
    } on StateError {
      return (_sourceLine(node.line), true);
    }
  }

  static ScriptSymbolicRowKind _kindOf(ScriptNode node) {
    if (node is ScriptAliasDecl) return ScriptSymbolicRowKind.alias;
    if (node is ScriptConstDecl) return ScriptSymbolicRowKind.constant;
    if (node is ScriptStructDecl) return ScriptSymbolicRowKind.struct;
    if (node is ScriptFunctionDecl) return ScriptSymbolicRowKind.function;
    if (node is ScriptVarDecl) return ScriptSymbolicRowKind.variable;
    if (node is ScriptFieldStore) return ScriptSymbolicRowKind.fieldStore;
    if (node is ScriptRenderWordStore) return ScriptSymbolicRowKind.fieldStore;
    if (node is ScriptAssign) return ScriptSymbolicRowKind.assign;
    if (node is ScriptResultAssign) return ScriptSymbolicRowKind.resultAssign;
    if (node is ScriptCallStmt) return ScriptSymbolicRowKind.call;
    if (node is ScriptIf) return ScriptSymbolicRowKind.conditional;
    if (node is ScriptWhile ||
        node is ScriptForIndex ||
        node is ScriptForSelector) {
      return ScriptSymbolicRowKind.loop;
    }
    if (node is ScriptSwitch) return ScriptSymbolicRowKind.switchStatement;
    return ScriptSymbolicRowKind.flow;
  }

  /// The last source line [node] occupies: its own, or its deepest child's.
  static int _lastLine(ScriptNode node) {
    var last = node.line;
    void consider(ScriptNode? child) {
      if (child == null) return;
      last = math.max(last, _lastLine(child));
    }

    if (node is ScriptAliasDecl) consider(node.field);
    if (node is ScriptFieldStore) {
      consider(node.field);
      consider(node.value);
    }
    if (node is ScriptRenderWordStore) consider(node.value);
    if (node is ScriptConstDecl) consider(node.value);
    if (node is ScriptVarDecl) consider(node.initializer);
    if (node is ScriptStructDecl) {
      for (final field in node.fields) {
        consider(field);
      }
    }
    if (node is ScriptFunctionDecl) {
      for (final param in [...node.results, ...node.parameters]) {
        consider(param);
      }
      for (final statement in node.body) {
        consider(statement);
      }
    }
    if (node is ScriptIf) {
      for (final branch in node.branches) {
        consider(branch.condition);
        for (final statement in branch.body) {
          consider(statement);
        }
      }
      final elseBody = node.elseBody;
      if (elseBody != null) {
        for (final statement in elseBody) {
          consider(statement);
        }
      }
    }
    if (node is ScriptSwitch) {
      consider(node.selector);
      for (final arm in node.cases) {
        consider(arm.value);
        for (final statement in arm.body) {
          consider(statement);
        }
      }
    }
    if (node is ScriptWhile) {
      consider(node.condition);
      for (final statement in node.body) {
        consider(statement);
      }
    }
    if (node is ScriptForIndex) {
      consider(node.start);
      consider(node.condition);
      consider(node.stepTarget);
      consider(node.stepValue);
      for (final statement in node.body) {
        consider(statement);
      }
    }
    if (node is ScriptForSelector) {
      consider(node.source);
      for (final statement in node.body) {
        consider(statement);
      }
    }
    if (node is ScriptAssign) {
      consider(node.target);
      consider(node.value);
    }
    if (node is ScriptResultAssign) {
      for (final target in node.targets) {
        consider(target);
      }
      consider(node.call);
    }
    if (node is ScriptCallStmt) consider(node.call);
    if (node is ScriptReturn) {
      for (final value in node.values) {
        consider(value);
      }
    }
    return last;
  }

  // -------------------------------------------------------------------------------------------
  // Atoms
  // -------------------------------------------------------------------------------------------

  int? _offsetOf(int line, int column) {
    if (line < 1 || line > lines.length) return null;
    var at = 0;
    for (var i = 0; i < line - 1; i++) {
      at += lines[i].length + 1;
    }
    return at + column - 1;
  }

  void _collectAtoms(ScriptNode node, int rowIndex) {
    void visit(ScriptExpression? expression) {
      if (expression == null) return;
      if (expression is ScriptLiteral) {
        _literalAtom(expression, rowIndex, visit);
        return;
      }
      if (expression is ScriptBracket) {
        for (final element in expression.elements) {
          visit(element);
        }
        return;
      }
      if (expression is ScriptNameRef) return;
      if (expression is ScriptCall) {
        for (final argument in expression.arguments) {
          visit(argument);
        }
        return;
      }
      if (expression is ScriptIndex) {
        visit(expression.target);
        return;
      }
      if (expression is ScriptUnary) {
        visit(expression.operand);
        return;
      }
      if (expression is ScriptBinary) {
        visit(expression.left);
        visit(expression.right);
        return;
      }
      // An expression form this walker does not know carries no atom; the row still shows it.
    }

    if (node is ScriptFieldRef) _fieldAtom(node, rowIndex);
    if (node is ScriptFieldStore) {
      _fieldAtom(node.field, rowIndex);
      visit(node.value);
    }
    // A render word is an atom-less address for now: the view edits a value at a literal or a
    // `@Block.Field` name, and `@r0.8.2` is neither (`Script Language.md:27`). The row still
    // shows the line, exactly as an expression form this walker does not know does.
    if (node is ScriptRenderWordStore) visit(node.value);
    if (node is ScriptAliasDecl) _fieldAtom(node.field, rowIndex);
    if (node is ScriptConstDecl) visit(node.value);
    if (node is ScriptVarDecl) visit(node.initializer);
    if (node is ScriptAssign) visit(node.value);
    if (node is ScriptResultAssign) visit(node.call);
    if (node is ScriptCallStmt) visit(node.call);
    if (node is ScriptReturn) {
      for (final value in node.values) {
        visit(value);
      }
    }
    if (node is ScriptIf) {
      for (final branch in node.branches) {
        visit(branch.condition);
      }
    }
    if (node is ScriptSwitch) {
      for (final arm in node.cases) {
        visit(arm.value);
      }
    }
    if (node is ScriptWhile) visit(node.condition);
    if (node is ScriptForIndex) {
      visit(node.start);
      visit(node.condition);
      visit(node.stepValue);
    }
    if (node is ScriptForSelector) visit(node.source);
  }

  void _literalAtom(ScriptLiteral literal, int rowIndex, void Function(ScriptExpression?) visit) {
    final start = _offsetOf(literal.line, literal.column);
    if (start != null) {
      final end = start + literal.source.length;
      if (end <= text.length && text.substring(start, end) == literal.source) {
        atoms.add(
          ScriptSymbolicAtom(
            kind: ScriptSymbolicAtomKind.literal,
            start: start,
            end: end,
            text: literal.source,
            rowIndex: rowIndex,
            literal: literal,
          ),
        );
      }
    }
  }

  void _fieldAtom(ScriptFieldRef field, int rowIndex) {
    final start = _offsetOf(field.line, field.column);
    if (start == null) return;
    final written = field.writtenAt;
    final end = start + written.length;
    if (end > text.length || text.substring(start, end) != written) return;
    atoms.add(
      ScriptSymbolicAtom(
        kind: ScriptSymbolicAtomKind.field,
        start: start,
        end: end,
        text: written,
        rowIndex: rowIndex,
        field: field,
      ),
    );
  }
}

// ---------------------------------------------------------------------------------------------
// Edits
// ---------------------------------------------------------------------------------------------

const String _symbolicNothingToChange = 'There is nothing to change:';

/// Rewrites a literal's own characters: `level = 3` becomes `level = 7` and every other byte of
/// the document stays as it is.
///
/// [source] is the literal as the language writes it (`12`, `0xFF`, `true`). A value that would
/// not read back as a literal of the SAME kind at that place is refused: an edit rewrites the
/// digits of the literal, it does not re-type the literal into a different shape.
ScriptSymbolicResult symbolicSetLiteral(
  ScriptSymbolicDocument document,
  ScriptSymbolicAtom atom,
  String source,
) {
  if (!document.ok) return ScriptSymbolicResult.refused(document.refusal!);
  final literal = atom.literal;
  if (literal == null) {
    return const ScriptSymbolicResult.refused(
      'That control edits a literal, and the atom it was handed is a field reference.',
    );
  }
  final written = source.trim();
  if (written.isEmpty) {
    return const ScriptSymbolicResult.refused(
      'A literal is a number or a boolean the text writes, so an empty one cannot be written.',
    );
  }
  if (written == atom.text) {
    return ScriptSymbolicResult.refused(
      '$_symbolicNothingToChange the literal already reads `$written`.',
    );
  }
  final edit = ScriptTextEdit(
    start: atom.start,
    end: atom.end,
    replacement: written,
    control: 'literal',
    summary: 'literal `${atom.text}` -> `$written`',
  );
  return _validated(document, edit, (parsed) {
    final at = parsed.atomAt(atom.start);
    if (at == null || at.kind != ScriptSymbolicAtomKind.literal) {
      return 'The language does not read a literal at that place after the edit, so `$written` '
          'cannot stand in for `${atom.text}`.';
    }
    if (at.text != written) {
      return 'The text reads `${at.text}` at that place, not `$written`: the literal is written '
          'as one token and a space would end it.';
    }
    if (at.literalKind != literal.kind) {
      return 'The literal is a ${_literalKindName(literal.kind)} literal, and `$written` is a '
          '${_literalKindName(at.literalKind!)} literal: an edit rewrites the digits of the '
          'literal, it does not change its kind.';
    }
    return null;
  });
}

/// Rewrites a `@Block.Field` reference's name: `lux := @Display.Frame` becomes
/// `lux := @Display.Level` and the rest of the document is untouched.
///
/// The language writes the reference as `@Block.Field` or `@12.2` (`Script Language.md:96`);
/// [fieldText] is the part after the `@`. A name that does not read back as the same reference is
/// refused with the reason.
ScriptSymbolicResult symbolicSetField(
  ScriptSymbolicDocument document,
  ScriptSymbolicAtom atom,
  String fieldText,
) {
  if (!document.ok) return ScriptSymbolicResult.refused(document.refusal!);
  if (atom.field == null) {
    return const ScriptSymbolicResult.refused(
      'That control chooses a field, and the atom it was handed is a literal.',
    );
  }
  final written = fieldText.trim();
  if (written.isEmpty) {
    return const ScriptSymbolicResult.refused(
      'A field is written `Block.Field` or `12.2` (Script Language.md:96), so an empty name '
      'cannot be written.',
    );
  }
  if (written.startsWith('@')) {
    return const ScriptSymbolicResult.refused(
      'The name is written without its `@`: the `@` stays where it is in the line and the edit '
      'rewrites the name after it.',
    );
  }
  if ('@$written' == atom.text) {
    return ScriptSymbolicResult.refused(
      '$_symbolicNothingToChange the field already reads `@$written`.',
    );
  }
  final edit = ScriptTextEdit(
    start: atom.start + 1,
    end: atom.end,
    replacement: written,
    control: 'field',
    summary: 'field `${atom.text}` -> `@$written`',
  );
  return _validated(document, edit, (parsed) {
    final at = parsed.atomAt(atom.start);
    if (at == null || at.kind != ScriptSymbolicAtomKind.field) {
      return 'The language does not read a field at that place after the edit, so `@$written` '
          'cannot stand in for `${atom.text}`.';
    }
    if (at.text != '@$written') {
      return 'The text reads `${at.text}` at that place, not `@$written`.';
    }
    return null;
  });
}

/// Inserts the statement [statement] after [anchor], one level deeper or as deep as the anchor
/// stands: the document's own indentation is written with it, never the caller's.
///
/// [statement] is one or more statement lines WITHOUT indentation of their own (`Script
/// Language.md:4`: one tab is one level, and the document's own indent is inserted here). The
/// lines go in after the anchor's whole row, so an anchor whose row owns a body is inserted after
/// its body, not into it.
ScriptSymbolicResult symbolicInsertAfter(
  ScriptSymbolicDocument document,
  ScriptSymbolicRow anchor,
  String statement,
) {
  if (!document.ok) return ScriptSymbolicResult.refused(document.refusal!);
  final body = statement.replaceAll('\r\n', '\n');
  if (body.trim().isEmpty) {
    return const ScriptSymbolicResult.refused(
      'There is no statement to insert: the control was handed an empty line.',
    );
  }
  final parts = body.split('\n');
  while (parts.isNotEmpty && parts.last.trim().isEmpty) {
    parts.removeLast();
  }
  for (final part in parts) {
    if (part.isEmpty) continue;
    if (part.startsWith('\t') || part.startsWith(' ')) {
      return const ScriptSymbolicResult.refused(
        'A statement line carries no indentation of its own: one tab is one level '
        '(Script Language.md:4), and the document\'s own indent is inserted with the line.',
      );
    }
  }
  final newLines = <String>[
    ...document.lines.take(anchor.lineEnd),
    for (final part in parts) anchor.indent + part,
    ...document.lines.skip(anchor.lineEnd),
  ];
  final edit = _editFromLines(
    document,
    newLines,
    control: 'insert',
    summary: 'insert ${parts.length} line(s) after L${anchor.lineEnd} at indent '
        '${anchor.indent.length}',
  );
  return _validated(document, edit, (parsed) {
    // The insert must add a row at the anchor's own depth: a statement that opens a block adds
    // its body too, so the count is the insert's own lines, not one.
    final after = parsed.rows.where(
      (row) => row.lineStart == anchor.lineEnd + 1 && row.depth == anchor.depth,
    );
    if (parts.length == 1 && after.isEmpty) {
      return 'The inserted line is not a statement of the block it was put in.';
    }
    return null;
  });
}

/// Removes a row: its header, its body and every line the row owns, and nothing else.
ScriptSymbolicResult symbolicDeleteRow(
  ScriptSymbolicDocument document,
  ScriptSymbolicRow row,
) {
  if (!document.ok) return ScriptSymbolicResult.refused(document.refusal!);
  final newLines = [...document.lines]
    ..removeRange(row.lineStart - 1, row.lineEnd);
  final edit = _editFromLines(
    document,
    newLines,
    control: 'delete',
    summary: 'delete L${row.lineStart}-${row.lineEnd} (`${row.label}`)',
  );
  return _validated(document, edit, null);
}

/// Trades [row] with the row [delta] places from it inside the same block (`-1` up, `+1` down).
///
/// Only a sibling in the same body list can be traded with: a row never moves into another block,
/// because the two lines are separated by a header one of them does not belong to.
ScriptSymbolicResult symbolicMoveRow(
  ScriptSymbolicDocument document,
  ScriptSymbolicRow row,
  int delta,
) {
  if (!document.ok) return ScriptSymbolicResult.refused(document.refusal!);
  if (delta != 1 && delta != -1) {
    return const ScriptSymbolicResult.refused(
      'A row trades places with its neighbour, one place at a time.',
    );
  }
  final siblings = document.siblingsOf(row);
  final target = row.indexInBlock + delta;
  if (target < 0) {
    return ScriptSymbolicResult.refused(
      '`${row.label}` is the first row of its block, so there is no row above it to trade '
      'places with.',
    );
  }
  if (target >= siblings.length) {
    return ScriptSymbolicResult.refused(
      '`${row.label}` is the last row of its block, so there is no row below it to trade '
      'places with.',
    );
  }
  final other = siblings[target];
  final first = delta < 0 ? other : row;
  final second = delta < 0 ? row : other;
  final newLines = <String>[
    ...document.lines.take(first.lineStart - 1),
    ...document.lines.getRange(second.lineStart - 1, second.lineEnd),
    ...document.lines.getRange(first.lineEnd, second.lineStart - 1),
    ...document.lines.getRange(first.lineStart - 1, first.lineEnd),
    ...document.lines.skip(second.lineEnd),
  ];
  final edit = _editFromLines(
    document,
    newLines,
    control: 'reorder',
    summary: 'move `${row.label}` ${delta < 0 ? 'up' : 'down'} past `${other.label}`',
  );
  return _validated(document, edit, null);
}

// ---------------------------------------------------------------------------------------------
// The shared validation: every symbolic edit must leave a document that parses
// ---------------------------------------------------------------------------------------------

/// The edit that turns [document] into [newLines] joined, cut to the range that differs.
ScriptTextEdit _editFromLines(
  ScriptSymbolicDocument document,
  List<String> newLines, {
  required String control,
  required String summary,
}) {
  final newText = newLines.join('\n');
  return _minimalEdit(document.text, newText, control: control, summary: summary);
}

/// The smallest replacement that turns [before] into [after].
///
/// The common prefix and suffix are kept, so an edit touches only what it is about: a literal
/// edit is those characters, an insert is a zero-width span, a swap is the two rows and the lines
/// between them. This is what keeps the owner's alignment, blank lines and comments byte-identical
/// around every symbolic edit.
ScriptTextEdit _minimalEdit(
  String before,
  String after, {
  required String control,
  required String summary,
}) {
  var start = 0;
  final shortest = math.min(before.length, after.length);
  while (start < shortest && before.codeUnitAt(start) == after.codeUnitAt(start)) {
    start++;
  }
  var beforeEnd = before.length;
  var afterEnd = after.length;
  while (beforeEnd > start &&
      afterEnd > start &&
      before.codeUnitAt(beforeEnd - 1) == after.codeUnitAt(afterEnd - 1)) {
    beforeEnd--;
    afterEnd--;
  }
  return ScriptTextEdit(
    start: start,
    end: beforeEnd,
    replacement: after.substring(start, afterEnd),
    control: control,
    summary: summary,
  );
}

/// Applies [edit] and proves the result parses; [check] may refuse it for the control's own rule.
///
/// This is the rule the card states: an edit that cannot be said is REFUSED with its reason. The
/// refusal quotes the parser's own named diagnostic, so a reader sees `SCRIPT_PARSE_* (line:col)`
/// and not a invention of this layer.
ScriptSymbolicResult _validated(
  ScriptSymbolicDocument document,
  ScriptTextEdit edit,
  String? Function(ScriptSymbolicDocument parsed)? check,
) {
  final newText = edit.apply(document.text);
  if (newText == document.text) {
    return ScriptSymbolicResult.refused(
      '$_symbolicNothingToChange `${edit.summary}` leaves the document as it stands.',
    );
  }
  final parsed = ScriptSymbolicDocument.parse(newText);
  if (!parsed.ok) {
    return ScriptSymbolicResult.refused(
      'The edit leaves a document that does not parse, so it is refused: '
      '${parsed.refusal}',
    );
  }
  final problem = check?.call(parsed);
  if (problem != null) return ScriptSymbolicResult.refused(problem);
  return ScriptSymbolicResult.applied(edit);
}

String _literalKindName(ScriptLiteralKind kind) => switch (kind) {
  ScriptLiteralKind.decimal => 'decimal',
  ScriptLiteralKind.hex => 'hex',
  ScriptLiteralKind.boolean => 'boolean',
};

// ---------------------------------------------------------------------------------------------
// The caret and the history
// ---------------------------------------------------------------------------------------------

/// Where [offset] stands after [edit]: before the edit it is unchanged, after it moves by the
/// edit's own delta, and inside the replaced span it lands at the span's end.
///
/// The page keeps the caret where the reader left it across a symbolic edit with this, so the
/// text pane does not jump to the top when the symbolic view changes a literal above the caret.
int scriptShiftOffset(int offset, ScriptTextEdit edit) {
  if (offset <= edit.start) return offset;
  if (offset >= edit.end) return offset + edit.delta;
  return edit.start + edit.replacement.length;
}

/// The documents the editor has held, and where in them the reader stands.
///
/// One history serves both views because it holds DOCUMENTS, not gestures: a symbolic edit is one
/// [record] of the text it produced, and a keystroke burst is one [record] too (the page records
/// the pane's text when typing pauses). [undo] and [redo] return the document to show, so both
/// views re-parse the same text afterwards.
class ScriptDocumentHistory {
  ScriptDocumentHistory({String? initial, this.limit = 100})
    : _entries = <String>[?initial],
      _position = initial == null ? -1 : 0;

  /// How many documents are kept. The oldest is dropped past this, so a long session does not
  /// hold every keystroke of every script.
  final int limit;

  final List<String> _entries;
  int _position;

  /// The document the reader stands on, or null before the first one.
  String? get document =>
      _position < 0 || _position >= _entries.length ? null : _entries[_position];

  bool get canUndo => _position > 0;

  bool get canRedo => _position >= 0 && _position < _entries.length - 1;

  /// How many documents the history holds and where the reader stands, for a test and a log.
  int get length => _entries.length;
  int get position => _position;

  /// Starts a new history at [document], forgetting every earlier one (a script is opened).
  void reset(String? document) {
    _entries.clear();
    if (document != null) _entries.add(document);
    _position = _entries.isEmpty ? -1 : 0;
  }

  /// Records [document] as the state to return to.
  ///
  /// A document identical to the one the reader stands on is not a step (two rebuilds of the same
  /// text are one state), and recording after an undo drops the redos, exactly as an editor's
  /// history does.
  void record(String document) {
    if (document == this.document) return;
    if (_position < _entries.length - 1) {
      _entries.removeRange(_position + 1, _entries.length);
    }
    _entries.add(document);
    _position = _entries.length - 1;
    while (_entries.length > limit) {
      _entries.removeAt(0);
      _position--;
    }
  }

  /// The document before the current one, or null at the oldest.
  String? undo() {
    if (_position <= 0) return null;
    _position--;
    return _entries[_position];
  }

  /// The document the history undid past, or null at the newest.
  String? redo() {
    if (_position < 0 || _position >= _entries.length - 1) return null;
    _position++;
    return _entries[_position];
  }
}
