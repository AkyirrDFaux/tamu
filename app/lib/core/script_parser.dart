/// The script language's parser: lines -> [ScriptProgram] (`Docs/Services/Script Language.md`
/// "Grammar").
///
/// The grammar is recursive descent, one function per production, and it is read from the document
/// rather than approximated:
///  * `program = declaration* statement*`, so a `const`, a binding, a struct or a function after the
///    body's first statement is refused ([ScriptDiagnostics.declarationOrder]); a `variable` is the
///    one production that may sit either side (`Script Language.md:12,72`);
///  * a block is the run of lines exactly one tab deeper than its header (`:4`), and a header ends
///    in `:` (`:5`);
///  * `block = INDENT statement+ DEDENT`, so a header with no deeper line is refused;
///  * a condition is an expression, so `if (x = 1)` is refused with the message pointing at `==`
///    (`[ScriptDiagnostics.assignInCondition]`);
///  * comparisons do not chain (`:116`), and a comparison is not an operand of another one.
///
/// Every refusal is a [ScriptDiagnostic]; no input reaches an exception. A line that fails is
/// dropped and the file keeps parsing, so one mistake does not hide the rest.
library;

import 'script_ast.dart';
import 'script_diagnostics.dart';
import 'script_lexer.dart';

/// The parser's output: the tree when the source is grammatical, and every diagnostic it raised.
class ScriptParseTree {
  const ScriptParseTree({required this.program, required this.diagnostics});

  /// The tree, or null when the source raised an error.
  final ScriptProgram? program;

  final List<ScriptDiagnostic> diagnostics;
}

/// The `struct` names a source declares, so a line that begins with one is read as a declaration.
///
/// `Script Language.md:12` puts every declaration before the body, so one scan of the declaration
/// lines is enough to know every type name the file uses.
Set<String> scriptStructNames(List<ScriptSourceLine> lines) {
  final names = <String>{};
  for (final line in lines) {
    final tokens = line.tokens;
    if (line.depth != 0 || tokens.length < 2) continue;
    if (tokens[0].isName('struct') && tokens[1].kind == ScriptTokenKind.identifier) {
      names.add(tokens[1].text);
    }
  }
  return names;
}

/// Parses [lines] with the declared [structNames] in scope.
ScriptParseTree parseScriptLines({
  required List<ScriptSourceLine> lines,
  required Set<String> structNames,
}) {
  final parser = _ScriptParser(lines, structNames);
  final program = parser.parse();
  final hasError = parser.diagnostics.any(
    (diagnostic) => diagnostic.severity == ScriptDiagnosticSeverity.error,
  );
  return ScriptParseTree(
    program: hasError ? null : program,
    diagnostics: List.unmodifiable(parser.diagnostics),
  );
}

/// Thrown to abandon the line or header being parsed; the callers catch it and skip the line.
class _Abort implements Exception {
  const _Abort();
}

/// A cursor over one line's tokens. Every grammar function works on one line, because
/// `Script Language.md:3` has no continuation.
class _Line {
  _Line(this.line);

  final ScriptSourceLine line;
  int _at = 0;

  List<ScriptToken> get tokens => line.tokens;
  bool get done => _at >= tokens.length;

  ScriptToken? peek([int ahead = 0]) {
    final index = _at + ahead;
    return index < tokens.length ? tokens[index] : null;
  }

  ScriptToken? take() => done ? null : tokens[_at++];

  bool at(String text) => !done && tokens[_at].text == text;

  bool match(String text) {
    if (!at(text)) return false;
    _at++;
    return true;
  }

  /// The text of every remaining token, for a diagnostic that quotes the tail of a line.
  String get rest => tokens.skip(_at).map((token) => token.text).join(' ');
}

class _ScriptParser {
  _ScriptParser(this._lines, this._structNames);

  final List<ScriptSourceLine> _lines;
  final Set<String> _structNames;
  final List<ScriptDiagnostic> diagnostics = [];
  int _at = 0;

  // ---------------------------------------------------------------------------------------------
  // Entry
  // ---------------------------------------------------------------------------------------------

  ScriptProgram parse() {
    final declarations = <ScriptDeclaration>[];
    final statements = <ScriptStatement>[];
    var inBody = false;
    while (_at < _lines.length) {
      final line = _lines[_at];
      if (line.depth > 0) {
        _report(
          ScriptDiagnostics.indent,
          line.number,
          line.tokens.first.column,
          'this line is indented, but no block header opens here: one tab is one level '
          '(Script Language.md:4)',
        );
        _at++;
        continue;
      }
      final start = _at;
      try {
        final declaration = _parseDeclaration(line);
        if (declaration != null) {
          if (inBody && declaration is! ScriptVarDecl) {
            _report(
              ScriptDiagnostics.declarationOrder,
              line.number,
              line.tokens.first.column,
              'a declaration comes before the body: `program = declaration* statement*` '
              '(Script Language.md:12)',
            );
          }
          // `variable` is the one production in both places (`Script Language.md:72`).
          if (inBody && declaration is ScriptVarDecl) {
            statements.add(declaration);
          } else {
            declarations.add(declaration);
          }
        } else {
          final statement = _parseStatement(0);
          statements.add(statement);
          if (statement is! ScriptVarDecl) inBody = true;
        }
      } on _Abort {
        _at = start + 1;
        while (_at < _lines.length && _lines[_at].depth > 0) {
          _at++;
        }
      }
      if (_at == start) _at++;
    }
    return ScriptProgram(
      declarations: List.unmodifiable(declarations),
      statements: List.unmodifiable(statements),
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Declarations
  // ---------------------------------------------------------------------------------------------

  /// A declaration line, or null when the line is a statement. Advances [_at].
  ScriptDeclaration? _parseDeclaration(ScriptSourceLine line) {
    final cursor = _Line(line);
    final first = line.tokens.first;
    if (first.kind == ScriptTokenKind.identifier) {
      switch (first.text) {
        case 'const':
          return _constant(cursor);
        case 'struct':
          return _struct(cursor);
      }
      // `Script Language.md:72`: "A line that begins with a name is an alias when the token after
      // the name is `:=`".
      if (_looksLikeAlias(line)) return _alias(cursor);
      if (_isTypeStart(line)) {
        final declaration = _variable(cursor);
        _at++;
        return declaration;
      }
    }
    if (first.isSymbol('(') && _isFunctionHeader(line)) {
      return _function(cursor);
    }
    return null;
  }

  /// `alias = IDENT ":=" register ( "=" expression )?` (`Script Language.md:92`).
  ///
  /// The optional `= value` is the declared input's default (card t_7724fe14): a declaration is
  /// the register field it names, and the default is the value that field starts at. It travels in
  /// the image's input-default block; a declaration cannot state one without naming a field,
  /// because the field IS the declaration.
  ScriptAliasDecl _alias(_Line cursor) {
    final nameToken = _name(cursor, 'the alias\'s name');
    _expectSymbol(
      cursor,
      ':=',
      '`:=` between the alias\'s name and the field it names (Script Language.md:92)',
    );
    final address = _address(cursor);
    if (address.field == null) {
      _failAtLine(
        cursor,
        'an alias names a Register field, and ${address.render!.written} is one operand word of '
        'a render instruction: a render word is written where it is used, as `x = '
        '${address.render!.written}` or `${address.render!.written} = value` '
        '(Script Language.md:92,96)',
      );
    }
    final field = address.field!;
    final defaultValue = cursor.match('=') ? _expression(cursor) : null;
    _finish(cursor);
    _at++;
    return ScriptAliasDecl(
      nameToken.line,
      nameToken.column,
      name: nameToken.text,
      field: field,
      defaultValue: defaultValue,
    );
  }

  /// An `@` address: a register field or a render word (`Script Language.md:27,96`).
  ///
  /// The two spaces do not overlap in kind: a register address names a block, a render word's
  /// head is `r` followed by the buffer index. The whole form is
  /// `@r<index>.<handle>.<word>`, three numbers, so a register address whose block is NAMED
  /// `r<number>` and whose field and key are both numbers is the one spelling the two would
  /// share - and the compile refuses a block of that name (the language doc says so), which
  /// keeps this route total.
  ({ScriptFieldRef? field, ScriptRenderWord? render}) _address(_Line cursor) {
    final at = cursor.peek();
    if (at == null || !at.isSymbol('@')) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        at ?? _lineEnd(cursor),
        'a field is written `@Block.Field`, `@Type[0].Field` or `@type.instance.field.key` '
        '(Script Language.md:96)',
      );
    }
    cursor.take();
    final first = cursor.peek();
    if (first == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        _lineEnd(cursor),
        '`@` names a field: `@Block.Field`, `@Type[0].Field` or `@type.instance.field.key` '
        '(Script Language.md:96)',
      );
    }
    if (first.kind == ScriptTokenKind.identifier) {
      final index = scriptRenderIndex(first.text);
      if (index != null) {
        final word = _renderWord(cursor, index);
        if (word != null) return (field: null, render: word);
      }
    }
    return (field: _field(cursor, at), render: null);
  }

  /// `"." NUMBER "." NUMBER` after `r<index>`: the instruction's handle and its operand word.
  ///
  /// Three numbers or none: a text that is not exactly `r<n>.<n>.<n>` rewinds the cursor and is
  /// read as a register address to a block of that name, which the compile then refuses (no block
  /// may be named `r<number>`). That is what keeps `@r0.Pupil` - a name, not a number - out of
  /// the render space.
  ///
  /// The lexical pass reads `8.2` as one decimal, because a decimal's fraction is part of the
  /// number (`Script Language.md:7`), so the handle and the word usually arrive as ONE token and
  /// are split at the point.
  ScriptRenderWord? _renderWord(_Line cursor, int index) {
    final start = cursor._at;
    cursor.take();
    final first = cursor.match('.') ? cursor.peek() : null;
    final handle = first == null ? null : _renderNumber(first);
    if (first == null || handle == null) {
      cursor._at = start;
      return null;
    }
    cursor.take();
    final point = first.text.indexOf('.');
    if (point >= 0) {
      final word = _renderNumber(first, after: point + 1);
      if (word == null) _renderForm(first);
      return ScriptRenderWord(index, handle, word);
    }
    if (!cursor.match('.')) _renderForm(first);
    final last = cursor.peek();
    final word = last == null ? null : _renderNumber(last);
    if (last == null || word == null) _renderForm(last ?? first);
    cursor.take();
    return ScriptRenderWord(index, handle, word);
  }

  /// The whole number [token] states - its integer part, or the part when [after] points past the
  /// point - or null when it is not a run of digits.
  int? _renderNumber(ScriptToken token, {int after = 0}) {
    final text = after == 0 ? token.text : token.text.substring(after);
    final point = text.indexOf('.');
    return scriptDigitRun(point < 0 ? text : text.substring(0, point));
  }

  /// A `r<index>` address whose handle and word are not two whole numbers: named, because the
  /// text is in the render space's spelling and the register space is not what it meant.
  Never _renderForm(ScriptToken at) {
    _fail(
      ScriptDiagnostics.unexpectedToken,
      at,
      'a render word is `@r<index>.<handle>.<word>` - three numbers: the buffer index, the '
      'instruction\'s handle and the operand word (`@r0.8.2`, Script Language.md:27)',
    );
  }

  /// `register = "@" block "." field ( "." key )?` (owner, 2026-12-06), read with the `@` already
  /// taken by [_address].
  ///
  /// Three routes to one address, and any component may take either route independently:
  ///  * a block's own NAME - `@LeftEye.Pupil.Size`, `@LeftEye.5.Size`;
  ///  * a static block written `Type[instance]` - `@Fan[0].Value`, `@Fan[0].5.4`;
  ///  * numbers - `@type.instance.field.key` (`@0.1.5.4`).
  ///
  /// A field and a key may each be a name or a number: `@LeftEye.Pupil.Size`, `@LeftEye.10.4`,
  /// `@0.1.Value`. A component that starts with a digit is an INDEX and anything else is a NAME,
  /// so the two routes cannot be confused - and a name that begins with a numeral is therefore
  /// unrepresentable, refused where names are loaded rather than reinterpreted here.
  ///
  /// The lexical pass reads `12.2` as one decimal, because a decimal's fraction is part of the
  /// number (`Script Language.md:7`). That is why a numeric field-and-key pair (`@LeftEye.10.4`)
  /// arrives as one token and is split at the point here. A single decimal directly after `@`
  /// states no block instance, and the numeric route is `type.instance.field.key`, so it is
  /// refused rather than read as the older two-number `@type.field` (card t_10773674).
  ScriptFieldRef _field(_Line cursor, ScriptToken at) {
    final first = cursor.peek();
    if (first == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        _lineEnd(cursor),
        '`@` names a field: `@Block.Field`, `@Type[0].Field` or `@type.instance.field.key` '
        '(Script Language.md:96)',
      );
    }
    if (first.kind == ScriptTokenKind.identifier) {
      cursor.take();
      final instance = _blockInstance(cursor);
      _expectSymbol(
        cursor,
        '.',
        '`.` between the block and the field (Script Language.md:96)',
      );
      final written = _fieldAndKey(cursor);
      // `Type[instance]` names a STATIC block by its type; a block's own name carries no instance
      // in the text, because the instance is part of the name's identity in the setup.
      return ScriptFieldRef.addressed(
        at.line,
        at.column,
        block: instance == null ? first.text : null,
        typeName: instance == null ? null : first.text,
        instance: instance,
        field: written.field,
        fieldIndex: written.index,
        key: written.key,
        keySource: written.keySource,
        dictName: written.dictName,
        keyIndex: written.keyIndex,
      );
    }
    if (first.kind == ScriptTokenKind.decimal && first.text.contains('.')) {
      cursor.take();
      final point = first.text.indexOf('.');
      final type = int.tryParse(first.text.substring(0, point));
      final second = int.tryParse(first.text.substring(point + 1));
      final next = cursor.peek();
      if (next != null && next.isSymbol('.')) {
        // `type.instance` followed by the field component: the four-number form.
        cursor.take();
        final written = _fieldAndKey(cursor);
        return ScriptFieldRef.addressed(
          at.line,
          at.column,
          blockType: type,
          instance: second,
          field: written.field,
          fieldIndex: written.index,
          key: written.key,
          keySource: written.keySource,
          dictName: written.dictName,
          keyIndex: written.keyIndex,
        );
      }
      // `@type.field` - a block type and a field with no instance between them - is the older
      // two-number form the language does not have: a block is its own name, `Type[instance]` or
      // `type.instance`, so this spelling states no address and is refused (card t_10773674).
      _fail(
        ScriptDiagnostics.unexpectedToken,
        first,
        '`@${first.text}` states a block type and a field with no instance between them, and a '
        'block is written as its own name, as `Type[instance]` or as `type.instance` '
        '(Script Language.md:27): the numeric route is `type.instance.field.key` '
        '(`@1008.1.5.4`)',
      );
    }
    _fail(
      ScriptDiagnostics.unexpectedToken,
      first,
      'a field is written `@Block.Field`, `@Type[0].Field` or `@type.instance.field.key` '
      '(Script Language.md:96)',
    );
  }

  /// `"[" whole-number "]"` after a block's name: a static block's instance (`@Fan[0].Value`).
  /// Null when the block is named with no instance.
  int? _blockInstance(_Line cursor) {
    final open = cursor.peek();
    if (open == null || !open.isSymbol('[')) return null;
    cursor.take();
    final token = cursor.peek();
    final value = token == null ? null : scriptWholeIntValue(token);
    if (token == null || value == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        token ?? _lineEnd(cursor),
        'a static block is written `Type[instance]`, and the instance is a whole number '
        '(Script Language.md:96)',
      );
    }
    cursor.take();
    _expectSymbol(
      cursor,
      ']',
      '`]` after the block instance (Script Language.md:96)',
    );
    return value;
  }

  /// The field component, and the key the text may write after it.
  ///
  /// A field and a key are each a NAME or a NUMBER, independently: `Pupil.Size`, `10.4`,
  /// `Pupil.4`, `10.Size`. A numeric field and a numeric key that the lexical pass read as one
  /// decimal (`10.4`) are split at the point.
  ({
    String? field,
    int? index,
    ScriptExpression? key,
    String? keySource,
    int? keyIndex,
    String? dictName,
  })
  _fieldAndKey(_Line cursor) {
    final token = cursor.peek();
    if (token == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        _lineEnd(cursor),
        '`.` is followed by the field\'s name or index (Script Language.md:96)',
      );
    }
    if (token.kind == ScriptTokenKind.identifier) {
      cursor.take();
      final key = _keyAfter(cursor);
      return (
        field: token.text,
        index: null,
        key: key.key,
        keySource: key.keySource,
        keyIndex: key.keyIndex,
        dictName: key.dictName,
      );
    }
    if (token.kind == ScriptTokenKind.decimal) {
      cursor.take();
      if (token.text.contains('.')) {
        final point = token.text.indexOf('.');
        final field = int.tryParse(token.text.substring(0, point));
        final key = int.tryParse(token.text.substring(point + 1));
        final next = cursor.peek();
        if (next != null && (next.isSymbol('.') || next.isSymbol('['))) {
          _fail(
            ScriptDiagnostics.unexpectedToken,
            next,
            '`${token.text}` is the field `$field` and the key `$key` already, so the '
            'reference takes no further component',
          );
        }
        return (
          field: null,
          index: field,
          key: null,
          keySource: null,
          keyIndex: key,
          dictName: null,
        );
      }
      final field = scriptWholeIntValue(token);
      final key = _keyAfter(cursor);
      return (
        field: null,
        index: field,
        key: key.key,
        keySource: key.keySource,
        keyIndex: key.keyIndex,
        dictName: key.dictName,
      );
    }
    _fail(
      ScriptDiagnostics.unexpectedToken,
      token,
      'a field is a name or a whole number (Script Language.md:96)',
    );
  }

  /// The key a field may name after it: `.Name` (a dictionary entry) or `.4` (the key's index), the
  /// two components a key is written as (owner, 2026-12-06). Nothing when the reference names the
  /// field itself.
  ///
  /// A `[` here is the SUBSCRIPT spelling (`@Block.Field[COLOUR_1]`), which the language does not
  /// have: a key is a component of the address, and the one bracket there is names a static block's
  /// instance (`@Fan[0]`). It is read into the reference so the compile can refuse it naming the
  /// entry the text meant - which dictionary the field holds is a fact about the device, and the
  /// parser has no device (card t_10773674).
  ({
    ScriptExpression? key,
    String? keySource,
    int? keyIndex,
    String? dictName,
  })
  _keyAfter(_Line cursor) {
    final next = cursor.peek();
    if (next == null) {
      return (
        key: null,
        keySource: null,
        keyIndex: null,
        dictName: null,
      );
    }
    if (next.isSymbol('[')) {
      // A key as a subscript: refused by the compile, which names the component form
      // (`SCRIPT_COMPILE_KEY_SUBSCRIPT`).
      final key = _fieldKey(cursor);
      return (
        key: key?.$1,
        keySource: key?.$2,
        keyIndex: null,
        dictName: null,
      );
    }
    if (!next.isSymbol('.')) {
      return (
        key: null,
        keySource: null,
        keyIndex: null,
        dictName: null,
      );
    }
    cursor.take();
    final component = cursor.peek();
    if (component == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        _lineEnd(cursor),
        '`.` after a field is followed by the key\'s name or index (Script Language.md:96)',
      );
    }
    if (component.kind == ScriptTokenKind.identifier) {
      cursor.take();
      final after = cursor.peek();
      if (after != null && after.isSymbol('[')) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          after,
          '`@Block.Field.${component.text}` names one dictionary entry by its name, so it takes '
          'no key: a reference names either the entry\'s name or its index, never both',
        );
      }
      return (
        key: null,
        keySource: null,
        keyIndex: null,
        dictName: component.text,
      );
    }
    if (component.kind == ScriptTokenKind.decimal &&
        !component.text.contains('.')) {
      cursor.take();
      final value = scriptWholeIntValue(component);
      final after = cursor.peek();
      if (after != null && (after.isSymbol('.') || after.isSymbol('['))) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          after,
          'the key is the last component of a field reference (Script Language.md:96)',
        );
      }
      return (
        key: null,
        keySource: null,
        keyIndex: value,
        dictName: null,
      );
    }
    _fail(
      ScriptDiagnostics.unexpectedToken,
      component,
      'a key is a name or a whole number (Script Language.md:96)',
    );
  }

  /// `key = "[" expression "]"`: the key a reference writes as a SUBSCRIPT, with the text it was
  /// written as.
  ///
  /// No compile resolves it: a key is a component of the address, and this spelling is refused
  /// naming the component form (`SCRIPT_COMPILE_KEY_SUBSCRIPT`, card t_10773674). It is read at all
  /// so the refusal can quote the key the text gave and name the dictionary entry it meant.
  ///
  /// The written text is rebuilt from the tokens' own columns, so the spacing inside a computed key
  /// (`[1 + 2]`) survives exactly and the symbolic view's atom still matches the line it came from.
  (ScriptExpression, String)? _fieldKey(_Line cursor) {
    final open = cursor.peek();
    if (open == null || !open.isSymbol('[')) return null;
    cursor.take();
    final start = cursor._at;
    final key = _expression(cursor);
    final close = cursor.peek();
    if (close == null || !close.isSymbol(']')) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        close ?? _lineEnd(cursor),
        'a key is written between `[` and `]`, and this one has no `]`',
      );
    }
    cursor.take();
    return (key, _writtenRun(cursor.tokens.sublist(start, cursor._at - 1)));
  }

  /// The tokens [run] as the line wrote them, spacing taken from their own columns.
  String _writtenRun(List<ScriptToken> run) {
    final out = StringBuffer(run.first.text);
    for (var i = 1; i < run.length; i++) {
      final gap = run[i].column - (run[i - 1].column + run[i - 1].text.length);
      if (gap > 0) out.write(' ' * gap);
      out.write(run[i].text);
    }
    return out.toString();
  }

  /// `field-store = register "=" expression` (`Script Language.md:96`): a store with no alias.
  ///
  /// A render word is an address of the second space and stores the same way:
  /// `@r0.8.2 = sway` (`Script Language.md:96`, the render-word paragraph).
  ScriptStatement _fieldStore(_Line cursor) {
    final at = cursor.peek();
    final address = _address(cursor);
    _expectSymbol(cursor, '=', '`=` before the stored expression');
    final value = _expression(cursor);
    _finish(cursor);
    final render = address.render;
    if (render != null) {
      return ScriptRenderWordStore(
        at!.line,
        at.column,
        word: render,
        value: value,
      );
    }
    final field = address.field!;
    return ScriptFieldStore(
      field.line,
      field.column,
      field: field,
      value: value,
    );
  }

  /// `constant = "const" type IDENT "=" constant-value eol`.
  ScriptConstDecl _constant(_Line cursor) {
    final constToken = cursor.take()!;
    final type = _type(cursor);
    final nameToken = _name(cursor, 'the constant\'s name');
    _expectSymbol(cursor, '=', '`=` before the constant\'s value');
    final value = _constantValue(cursor);
    _finish(cursor);
    _at++;
    return ScriptConstDecl(
      constToken.line,
      constToken.column,
      type: type,
      name: nameToken.text,
      value: value,
    );
  }

  /// `constant-value = "-"? literal | bracketed`.
  ScriptExpression _constantValue(_Line cursor) {
    final token = cursor.peek();
    if (token == null) {
      _failAtLine(cursor, 'a constant needs a literal or a bracketed literal');
    }
    if (token.isSymbol('[')) return _bracket(cursor);
    final negative = token.isSymbol('-');
    if (negative) cursor.take();
    final literal = cursor.peek();
    if (literal == null ||
        (literal.kind != ScriptTokenKind.decimal &&
            literal.kind != ScriptTokenKind.hex)) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        literal ?? _lineEnd(cursor),
        'a constant holds a literal or a bracketed literal (Script Language.md:17)',
      );
    }
    cursor.take();
    final literalValue = scriptNumberValue(literal);
    return ScriptLiteral(
      token.line,
      token.column,
      kind: literal.kind == ScriptTokenKind.hex
          ? ScriptLiteralKind.hex
          : ScriptLiteralKind.decimal,
      source: negative ? '-${literal.text}' : literal.text,
      number: negative ? -literalValue : literalValue,
    );
  }

  /// `struct = "struct" IDENT ":" eol INDENT ( scalar-type IDENT eol )+ DEDENT`.
  ScriptStructDecl _struct(_Line cursor) {
    final structToken = cursor.take()!;
    final nameToken = _name(cursor, 'the struct\'s name');
    _expectColon(cursor);
    _finish(cursor);
    _at++;
    final header = _lines[_at - 1];
    final fields = <ScriptStructField>[];
    const depth = 1;
    while (_at < _lines.length && _lines[_at].depth == depth) {
      final line = _lines[_at];
      final start = _at;
      try {
        final fieldCursor = _Line(line);
        final first = fieldCursor.peek()!;
        if (first.kind == ScriptTokenKind.identifier &&
            first.text != 'vector' &&
            _structNames.contains(first.text)) {
          _fail(
            ScriptDiagnostics.structFieldType,
            first,
            'a struct\'s fields are scalar types, so no struct holds another '
            '(Script Language.md:90)',
          );
        }
        final type = _type(fieldCursor, scalarOnly: true);
        final fieldName = _name(fieldCursor, 'the field\'s name');
        _finish(fieldCursor);
        fields.add(
          ScriptStructField(
            first.line,
            first.column,
            type: type,
            name: fieldName.text,
          ),
        );
        _at++;
      } on _Abort {
        _at = start + 1;
      }
    }
    if (fields.isEmpty) {
      _report(
        ScriptDiagnostics.indent,
        header.number,
        header.tokens.last.column,
        'a struct holds at least one `scalar-type IDENT` line one tab deeper '
        '(Script Language.md:19)',
      );
    }
    return ScriptStructDecl(
      structToken.line,
      structToken.column,
      name: nameToken.text,
      fields: List.unmodifiable(fields),
    );
  }

  /// `function = "(" parameters? ")" "fn" IDENT "(" parameters? ")" ":" eol block`.
  ScriptFunctionDecl _function(_Line cursor) {
    final open = cursor.take()!;
    final results = _parameters(cursor);
    _expectSymbol(cursor, ')', '`)` after the results');
    if (!cursor.match('fn')) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        cursor.peek() ?? open,
        'a result list is followed by `fn` (Script Language.md:20,174)',
      );
    }
    final nameToken = _name(cursor, 'the function\'s name');
    _expectSymbol(cursor, '(', '`(` before the parameter list');
    final parameters = _parameters(cursor);
    _expectSymbol(cursor, ')', '`)` after the parameters');
    _expectColon(cursor);
    _finish(cursor);
    _at++;
    final body = _block(0, _lines[_at - 1]);
    return ScriptFunctionDecl(
      open.line,
      open.column,
      name: nameToken.text,
      results: List.unmodifiable(results),
      parameters: List.unmodifiable(parameters),
      body: List.unmodifiable(body),
    );
  }

  /// `parameters = parameter ( "," parameter )*`, an empty list when `)` comes next.
  List<ScriptParam> _parameters(_Line cursor) {
    final parameters = <ScriptParam>[];
    if (cursor.at(')')) return parameters;
    do {
      final start = cursor.peek();
      if (start == null) _failAtLine(cursor, 'the parameter list is not closed');
      final type = _type(cursor);
      final nameToken = _name(cursor, 'the parameter\'s name');
      parameters.add(
        ScriptParam(
          start.line,
          start.column,
          type: type,
          name: nameToken.text,
        ),
      );
    } while (cursor.match(','));
    return parameters;
  }

  /// `variable = type IDENT ( "=" expression )? eol`.
  ScriptVarDecl _variable(_Line cursor) {
    final start = cursor.peek()!;
    final type = _type(cursor);
    final nameToken = _name(cursor, 'the variable\'s name');
    final initializer = cursor.match('=') ? _expression(cursor) : null;
    _finish(cursor);
    return ScriptVarDecl(
      start.line,
      start.column,
      type: type,
      name: nameToken.text,
      initializer: initializer,
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Statements
  // ---------------------------------------------------------------------------------------------

  /// One statement at [depth]; every path advances [_at] past the lines it used.
  ScriptStatement _parseStatement(int depth) {
    final line = _lines[_at];
    final first = line.tokens.first;
    if (first.isName('if')) return _if(depth);
    if (first.isName('while')) return _while(depth);
    if (first.isName('for')) return _for(depth);
    if (first.isName('switch')) return _switch(depth);
    final statement = _simpleStatement(line);
    _at++;
    return statement;
  }

  ScriptStatement _simpleStatement(ScriptSourceLine line) {
    final cursor = _Line(line);
    final first = cursor.peek()!;
    if (first.isSymbol('@')) return _fieldStore(cursor);
    if (_isTypeStart(line)) return _variable(cursor);
    if (first.kind == ScriptTokenKind.identifier) {
      if (first.text == 'else') {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          first,
          '`else` must follow an `if` block at its level (Script Language.md:45)',
        );
      }
      if (first.text == 'break' && line.tokens.length == 1) {
        return ScriptBreak(first.line, first.column);
      }
      if (first.text == 'yield' && line.tokens.length == 1) {
        return ScriptYield(first.line, first.column);
      }
      if (first.text == 'end' && line.tokens.length == 1) {
        return ScriptEnd(first.line, first.column);
      }
      if (first.text == 'return') return _return(cursor);
      if (line.tokens.length == 2 &&
          (line.tokens[1].isSymbol('++') || line.tokens[1].isSymbol('--'))) {
        return _increment(line);
      }
      if (line.tokens.length > 1 && line.tokens[1].isSymbol(':=')) {
        _fail(
          ScriptDiagnostics.declarationOrder,
          first,
          '`${first.text} :=` is an alias, a declaration, and a declaration comes before the '
          'body: `program = declaration* statement*` (Script Language.md:12,92)',
        );
      }
      if (_looksLikeAssignment(line)) return _assignment(cursor);
      if (_looksLikeCall(line)) {
        final call = _call(cursor);
        _finish(cursor);
        return ScriptCallStmt(call.line, call.column, call);
      }
      final second = line.tokens.length > 1 ? line.tokens[1] : null;
      if (second != null && second.kind == ScriptTokenKind.identifier) {
        if (scriptReservedWords.contains(first.text)) {
          _fail(
            ScriptDiagnostics.unexpectedToken,
            first,
            '`${first.text}` opens a declaration, and a block holds statements; a `variable` is '
            'the one declaration a block may hold (Script Language.md:30,72)',
          );
        }
        _fail(
          ScriptDiagnostics.unknownType,
          first,
          '`${first.text}` is not a type: the scalar types are number, index, bool, colour, uint32, '
          'unknown and vector<n>, and a declared struct is the only other (Script Language.md:24-25)',
        );
      }
    }
    if (first.isSymbol('(')) return _resultAssignment(cursor);
    _fail(
      ScriptDiagnostics.unexpectedToken,
      first,
      'this line is not a statement the language has (Script Language.md:30-33)',
    );
  }

  /// `increment = IDENT ( "++" | "--" )` (`Script Language.md:36,170`).
  ///
  /// It is no expression - `x = i++` and `f(i++)` are refused - so it reads as the store it is:
  /// `i = i + 1` or `i = i - 1`, over the name's own place. The add is integer, because the name
  /// holds a `number` or an `index` and `++` adds one to what it holds.
  ScriptAssign _increment(ScriptSourceLine line) {
    final nameToken = line.tokens.first;
    final op = line.tokens[1];
    final name = ScriptNameRef(nameToken.line, nameToken.column, nameToken.text);
    final one = ScriptLiteral(
      op.line,
      op.column,
      kind: ScriptLiteralKind.decimal,
      source: '1',
      number: 1,
    );
    return ScriptAssign(
      nameToken.line,
      nameToken.column,
      target: ScriptLvalue(nameToken.line, nameToken.column, name: name),
      value: ScriptBinary(
        op.line,
        op.column,
        op: op.isSymbol('++') ? ScriptBinaryOp.add : ScriptBinaryOp.subtract,
        left: name,
        right: one,
      ),
    );
  }

  ScriptAssign _assignment(_Line cursor) {
    final target = _lvalue(cursor);
    _expectSymbol(cursor, '=', '`=` before the stored expression');
    final value = _expression(cursor);
    _finish(cursor);
    return ScriptAssign(
      target.line,
      target.column,
      target: target,
      value: value,
    );
  }

  ScriptResultAssign _resultAssignment(_Line cursor) {
    final open = cursor.take()!;
    final targets = <ScriptTarget>[_target(cursor)];
    while (cursor.match(',')) {
      targets.add(_target(cursor));
    }
    _expectSymbol(cursor, ')', '`)` after the result targets');
    if (targets.length < 2) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        open,
        'a results-assignment takes two or more targets: `(lo, hi) = ends(v)` '
        '(Script Language.md:37,176)',
      );
    }
    _expectSymbol(cursor, '=', '`=` after the result targets');
    final call = _call(cursor);
    _finish(cursor);
    return ScriptResultAssign(
      open.line,
      open.column,
      targets: List.unmodifiable(targets),
      call: call,
    );
  }

  ScriptReturn _return(_Line cursor) {
    final token = cursor.take()!;
    final values = <ScriptExpression>[];
    if (!cursor.done) {
      values.add(_expression(cursor));
      while (cursor.match(',')) {
        values.add(_expression(cursor));
      }
    }
    _finish(cursor);
    return ScriptReturn(token.line, token.column, List.unmodifiable(values));
  }

  /// `if "(" expression ")" ":" eol block else-part?`.
  ScriptIf _if(int depth) {
    final line = _lines[_at];
    final cursor = _Line(line);
    final ifToken = cursor.take()!;
    final branches = <ScriptIfBranch>[
      ScriptIfBranch(
        ifToken.line,
        ifToken.column,
        condition: _condition(cursor),
        body: const [],
      ),
    ];
    _expectColon(cursor);
    _finish(cursor);
    _at++;
    branches[0] = ScriptIfBranch(
      ifToken.line,
      ifToken.column,
      condition: branches[0].condition,
      body: _block(depth, line),
    );
    List<ScriptStatement>? elseBody;
    while (_at < _lines.length &&
        _lines[_at].depth == depth &&
        _lines[_at].tokens.first.isName('else')) {
      final elseLine = _lines[_at];
      final elseCursor = _Line(elseLine);
      final elseToken = elseCursor.take()!;
      if (elseCursor.match('if')) {
        final condition = _condition(elseCursor);
        _expectColon(elseCursor);
        _finish(elseCursor);
        _at++;
        branches.add(
          ScriptIfBranch(
            elseToken.line,
            elseToken.column,
            condition: condition,
            body: _block(depth, elseLine),
          ),
        );
        continue;
      }
      _expectColon(elseCursor);
      _finish(elseCursor);
      _at++;
      elseBody = _block(depth, elseLine);
      break;
    }
    return ScriptIf(
      ifToken.line,
      ifToken.column,
      branches: List.unmodifiable(branches),
      elseBody: elseBody == null ? null : List.unmodifiable(elseBody),
    );
  }

  /// `switch "(" expression ")" ":" case+` (`Script Language.md:42,154`).
  ///
  /// A `case` line carries a literal - negative included - and a `default` line carries none
  /// (`:43,166`): no expression stands in a `case` line, so it is read here rather than as one.
  ScriptSwitch _switch(int depth) {
    final line = _lines[_at];
    final cursor = _Line(line);
    final token = cursor.take()!;
    final selector = _condition(cursor);
    _expectColon(cursor);
    _finish(cursor);
    _at++;
    final cases = <ScriptCase>[];
    while (_at < _lines.length && _lines[_at].depth == depth + 1) {
      final caseLine = _lines[_at];
      final caseCursor = _Line(caseLine);
      final word = caseCursor.take()!;
      if (word.isName('case')) {
        final value = _caseLiteral(caseCursor);
        _expectColon(caseCursor);
        _finish(caseCursor);
        _at++;
        cases.add(
          ScriptCase(
            word.line,
            word.column,
            value: value,
            body: List.unmodifiable(_block(depth + 1, caseLine)),
          ),
        );
        continue;
      }
      if (word.isName('default')) {
        _expectColon(caseCursor);
        _finish(caseCursor);
        _at++;
        cases.add(
          ScriptCase(
            word.line,
            word.column,
            body: List.unmodifiable(_block(depth + 1, caseLine)),
          ),
        );
        continue;
      }
      _fail(
        ScriptDiagnostics.unexpectedToken,
        word,
        'a `switch` body holds `case <literal>:` and `default:` lines '
        '(Script Language.md:42-43)',
      );
    }
    if (cases.isEmpty) {
      _report(
        ScriptDiagnostics.indent,
        line.number,
        line.tokens.last.column,
        'a `switch` opens a block of cases, so the next line is one tab deeper '
        '(Script Language.md:4-5,42)',
      );
    }
    return ScriptSwitch(
      token.line,
      token.column,
      selector: selector,
      cases: List.unmodifiable(cases),
    );
  }

  /// `case`'s value: `"-"? literal` (`Script Language.md:43`).
  ScriptLiteral _caseLiteral(_Line cursor) {
    final sign = cursor.match('-');
    final token = cursor.peek();
    final isNumber =
        token != null &&
        (token.kind == ScriptTokenKind.decimal ||
            token.kind == ScriptTokenKind.hex);
    final isBool =
        token != null &&
        token.kind == ScriptTokenKind.identifier &&
        scriptBoolLiteralNames.contains(token.text);
    if (sign && !isNumber) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        token ?? _lineEnd(cursor),
        'a case is a literal the compile reads, negative included: no expression stands in a '
        '`case` line (Script Language.md:166)',
      );
    }
    if (isBool) {
      cursor.take();
      return ScriptLiteral(
        token.line,
        token.column,
        kind: ScriptLiteralKind.boolean,
        source: token.text,
        boolean: token.text == 'true',
      );
    }
    if (!isNumber) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        token ?? _lineEnd(cursor),
        'a case is a literal the compile reads: no expression stands in a `case` line '
        '(Script Language.md:166)',
      );
    }
    cursor.take();
    final value = scriptNumberValue(token);
    return ScriptLiteral(
      token.line,
      token.column,
      kind: token.kind == ScriptTokenKind.hex
          ? ScriptLiteralKind.hex
          : ScriptLiteralKind.decimal,
      source: sign ? '-${token.text}' : token.text,
      number: sign ? -value : value,
    );
  }

  /// `while "(" expression ")" ":" block`.
  ScriptWhile _while(int depth) {
    final line = _lines[_at];
    final cursor = _Line(line);
    final token = cursor.take()!;
    final condition = _condition(cursor);
    _expectColon(cursor);
    _finish(cursor);
    _at++;
    return ScriptWhile(
      token.line,
      token.column,
      condition: condition,
      body: List.unmodifiable(_block(depth, line)),
    );
  }

  /// `for "(" ( for-index | for-selector ) ")" ":" eol block`.
  ScriptStatement _for(int depth) {
    final line = _lines[_at];
    final cursor = _Line(line);
    final token = cursor.take()!;
    _expectSymbol(cursor, '(', '`(` after `for`');
    final indexed =
        (cursor.peek()?.isName('index') ?? false) &&
        (cursor.peek(1)?.kind == ScriptTokenKind.identifier) &&
        (cursor.peek(2)?.isSymbol('=') ?? false);
    if (indexed) {
      cursor.take();
      final counter = _name(cursor, 'the counter\'s name');
      _expectSymbol(cursor, '=', '`=` after the counter\'s name');
      final start = _expression(cursor);
      _expectSymbol(cursor, ',', '`,` after the counter\'s start');
      final condition = _expression(cursor);
      _expectSymbol(cursor, ',', '`,` after the loop\'s condition');
      final stepTarget = _lvalue(cursor);
      _expectSymbol(cursor, '=', '`=` before the step\'s value');
      final stepValue = _expression(cursor);
      _expectSymbol(cursor, ')', '`)` to close the loop header');
      _expectColon(cursor);
      _finish(cursor);
      _at++;
      return ScriptForIndex(
        token.line,
        token.column,
        counter: counter.text,
        counterLine: counter.line,
        counterColumn: counter.column,
        start: start,
        condition: condition,
        stepTarget: stepTarget,
        stepValue: stepValue,
        body: List.unmodifiable(_block(depth, line)),
      );
    }
    final elementType = _type(cursor);
    final element = _name(cursor, 'the element\'s name');
    _expectSymbol(cursor, ',', '`,` after the element\'s name');
    if (!cursor.match('index')) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        cursor.peek() ?? element,
        'the selector form binds its position with `index` (Script Language.md:49,150)',
      );
    }
    final indexName = _name(cursor, 'the position\'s name');
    _expectSymbol(cursor, ',', '`,` after the position\'s name');
    final source = _expression(cursor);
    _expectSymbol(cursor, ')', '`)` to close the loop header');
    _expectColon(cursor);
    _finish(cursor);
    _at++;
    return ScriptForSelector(
      token.line,
      token.column,
      elementType: elementType,
      element: element.text,
      index: indexName.text,
      source: source,
      body: List.unmodifiable(_block(depth, line)),
    );
  }

  /// A block after a header: `INDENT statement+ DEDENT` (`Script Language.md:29`).
  List<ScriptStatement> _block(int headerDepth, ScriptSourceLine header) {
    final body = <ScriptStatement>[];
    if (_at >= _lines.length || _lines[_at].depth <= headerDepth) {
      _report(
        ScriptDiagnostics.indent,
        header.number,
        header.tokens.last.column,
        'a block header opens a block, so the next line is one tab deeper '
        '(Script Language.md:4-5,29)',
      );
      return body;
    }
    final depth = headerDepth + 1;
    while (_at < _lines.length) {
      final line = _lines[_at];
      if (line.depth < depth) break;
      if (line.depth > depth) {
        _report(
          ScriptDiagnostics.indent,
          line.number,
          line.tokens.first.column,
          'this line is more than one tab deeper than its block: one tab is one level '
          '(Script Language.md:4)',
        );
        _at++;
        continue;
      }
      final start = _at;
      try {
        body.add(_parseStatement(depth));
      } on _Abort {
        _at = start + 1;
        while (_at < _lines.length && _lines[_at].depth > depth) {
          _at++;
        }
      }
      if (_at == start) _at++;
    }
    return body;
  }

  /// A condition: `"(" expression ")"`, with the store-instead-of-compare mistake named.
  ScriptExpression _condition(_Line cursor) {
    _expectSymbol(cursor, '(', '`(` before the condition (Script Language.md:5)');
    final condition = _expression(cursor);
    final token = cursor.peek();
    if (token != null && token.isSymbol('=')) {
      _fail(
        ScriptDiagnostics.assignInCondition,
        token,
        'a condition is an expression and `=` is not one: write `==` for a comparison '
        '(Script Language.md:44,106)',
      );
    }
    _expectSymbol(cursor, ')', '`)` after the condition');
    return condition;
  }

  // ---------------------------------------------------------------------------------------------
  // Expressions (`Script Language.md:51-69`, tightest binding last in this file's order)
  // ---------------------------------------------------------------------------------------------

  ScriptExpression _expression(_Line cursor) => _or(cursor);

  ScriptExpression _or(_Line cursor) {
    var left = _and(cursor);
    while (cursor.at('||')) {
      final token = cursor.take()!;
      left = ScriptBinary(
        token.line,
        token.column,
        op: ScriptBinaryOp.or,
        left: left,
        right: _and(cursor),
      );
    }
    return left;
  }

  ScriptExpression _and(_Line cursor) {
    var left = _equality(cursor);
    while (cursor.at('&&')) {
      final token = cursor.take()!;
      left = ScriptBinary(
        token.line,
        token.column,
        op: ScriptBinaryOp.and,
        left: left,
        right: _equality(cursor),
      );
    }
    return left;
  }

  ScriptExpression _equality(_Line cursor) {
    final left = _relational(cursor);
    final token = cursor.peek();
    if (token == null || !(token.isSymbol('==') || token.isSymbol('!='))) {
      return left;
    }
    cursor.take();
    final right = _relational(cursor);
    _refuseChain(left, right, token);
    _refuseTrailingChain(cursor);
    return ScriptBinary(
      token.line,
      token.column,
      op: token.isSymbol('==') ? ScriptBinaryOp.equal : ScriptBinaryOp.notEqual,
      left: left,
      right: right,
    );
  }

  ScriptExpression _relational(_Line cursor) {
    final left = _additive(cursor);
    final token = cursor.peek();
    if (token == null ||
        !(token.isSymbol('<') ||
            token.isSymbol('<=') ||
            token.isSymbol('>') ||
            token.isSymbol('>='))) {
      return left;
    }
    cursor.take();
    final right = _additive(cursor);
    _refuseChain(left, right, token);
    _refuseTrailingChain(cursor);
    final op = switch (token.text) {
      '<' => ScriptBinaryOp.less,
      '<=' => ScriptBinaryOp.lessEqual,
      '>' => ScriptBinaryOp.greater,
      _ => ScriptBinaryOp.greaterEqual,
    };
    return ScriptBinary(
      token.line,
      token.column,
      op: op,
      left: left,
      right: right,
    );
  }

  /// `Script Language.md:116`: "A comparison yields a `bool`, which no comparison takes as an
  /// operand, so comparisons do not chain".
  void _refuseChain(
    ScriptExpression left,
    ScriptExpression right,
    ScriptToken operator,
  ) {
    final chained =
        (left is ScriptBinary && left.isComparison) ||
        (right is ScriptBinary && right.isComparison);
    if (!chained) return;
    _fail(
      ScriptDiagnostics.chainedComparison,
      operator,
      'a comparison yields a `bool`, which no comparison takes as an operand, so '
      'comparisons do not chain (Script Language.md:116)',
    );
  }

  /// A second comparison operator left on the line, as `a < b < c` leaves after `b`.
  void _refuseTrailingChain(_Line cursor) {
    final token = cursor.peek();
    if (token == null || !_isComparison(token)) return;
    _fail(
      ScriptDiagnostics.chainedComparison,
      token,
      'a comparison yields a `bool`, which no comparison takes as an operand, so '
      'comparisons do not chain (Script Language.md:116)',
    );
  }

  bool _isComparison(ScriptToken token) =>
      token.isSymbol('<') ||
      token.isSymbol('<=') ||
      token.isSymbol('>') ||
      token.isSymbol('>=') ||
      token.isSymbol('==') ||
      token.isSymbol('!=');

  ScriptExpression _additive(_Line cursor) {
    var left = _multiplicative(cursor);
    while (cursor.at('+') || cursor.at('-')) {
      final token = cursor.take()!;
      left = ScriptBinary(
        token.line,
        token.column,
        op: token.isSymbol('+')
            ? ScriptBinaryOp.add
            : ScriptBinaryOp.subtract,
        left: left,
        right: _multiplicative(cursor),
      );
    }
    return left;
  }

  ScriptExpression _multiplicative(_Line cursor) {
    var left = _unary(cursor);
    while (cursor.at('*') ||
        cursor.at('/') ||
        cursor.at('%') ||
        cursor.at('.*') ||
        cursor.at('./')) {
      final token = cursor.take()!;
      // `.*` and `./` are element-wise on two operands of one shape
      // (`Script Language.md:124-128`); the difference from `*`/`/` is the operator, so the tree
      // keeps it and the lowering refuses `*`/`/` between two compounds rather than reading them
      // as a product.
      final op = switch (token.text) {
        '*' => ScriptBinaryOp.multiply,
        '.*' => ScriptBinaryOp.multiplyElementwise,
        '/' => ScriptBinaryOp.divide,
        '%' => ScriptBinaryOp.modulo,
        _ => ScriptBinaryOp.divideElementwise,
      };
      left = ScriptBinary(
        token.line,
        token.column,
        op: op,
        left: left,
        right: _unary(cursor),
      );
    }
    return left;
  }

  ScriptExpression _unary(_Line cursor) {
    final token = cursor.peek();
    if (token != null && (token.isSymbol('-') || token.isSymbol('!'))) {
      cursor.take();
      return ScriptUnary(
        token.line,
        token.column,
        token.isSymbol('-') ? ScriptUnaryOp.negate : ScriptUnaryOp.not,
        _unary(cursor),
      );
    }
    return _postfix(cursor);
  }

  /// `postfix = primary ( "[" NUMBER ("," NUMBER)? "]" )*` (`Script Language.md:59,69`).
  ScriptExpression _postfix(_Line cursor) {
    var expression = _primary(cursor);
    while (true) {
      final open = cursor.peek();
      if (open == null || !open.isSymbol('[')) return expression;
      cursor.take();
      final subscript = _subscript(cursor);
      expression = ScriptIndex(
        open.line,
        open.column,
        target: expression,
        index: subscript.$1,
        indexSource: subscript.$2,
        secondIndex: subscript.$3,
        secondIndexSource: subscript.$4,
      );
    }
  }

  /// The whole number a `vector`/`matrix` shape or a subscript writes, or null when the token is
  /// not one.
  ///
  /// [scriptWholeIntValue] is the total reader for a decimal: a fraction (`1.5`) and a literal past
  /// `int` (`99999999999999999999`) both answer null where [scriptIntValue] ran `int.parse` on the
  /// text and threw. A subscript also accepts a hex literal (`v[0x2]`), which is whole by
  /// construction and has its own radix, so it is read in radix 16; `int.tryParse` answers null
  /// there too when the digits do not fit an `int`.
  int? _wholeNumberOf(ScriptToken token) => token.kind == ScriptTokenKind.hex
      ? int.tryParse(token.text.substring(2), radix: 16)
      : scriptWholeIntValue(token);

  /// `subscript = "[" NUMBER ("," NUMBER)? "]"` (`Script Language.md:40,69`).
  ///
  /// Both indices are written whole numbers, because "a vector element and a matrix element are
  /// compile-time cells" (`:184`); the matrix's row comes first and its column second (`:134`).
  /// A fraction (`v[1.5]`) and a literal past `int` are refused with the same kind as a computed
  /// index, quoting the literal, because neither is a number the text writes.
  (int, String, int?, String?) _subscript(_Line cursor) {
    final index = cursor.peek();
    if (index == null ||
        (index.kind != ScriptTokenKind.decimal &&
            index.kind != ScriptTokenKind.hex)) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        index ?? _lineEnd(cursor),
        'a subscript\'s index is a number written in the text, not a computed value '
        '(Script Language.md:184)',
      );
    }
    cursor.take();
    final first = _wholeNumberOf(index);
    if (first == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        index,
        'a subscript\'s index is a whole number written in the text, and `${index.text}` is not '
        'one (Script Language.md:184)',
      );
    }
    int? second;
    String? secondSource;
    if (cursor.match(',')) {
      final column = cursor.peek();
      if (column == null ||
          (column.kind != ScriptTokenKind.decimal &&
              column.kind != ScriptTokenKind.hex)) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          column ?? _lineEnd(cursor),
          'a matrix subscript takes its row first and its column second, each a number '
          'written in the text (Script Language.md:134)',
        );
      }
      cursor.take();
      second = _wholeNumberOf(column);
      if (second == null) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          column,
          'a matrix subscript takes its row first and its column second, each a whole number '
          'written in the text, and `${column.text}` is not one (Script Language.md:134)',
        );
      }
      secondSource = column.text;
    }
    _expectSymbol(cursor, ']', '`]` after the index');
    return (first, index.text, second, secondSource);
  }

  ScriptExpression _primary(_Line cursor) {
    final token = cursor.peek();
    if (token == null) {
      _failAtLine(cursor, 'an expression is missing here');
    }
    if (token.kind == ScriptTokenKind.decimal ||
        token.kind == ScriptTokenKind.hex) {
      cursor.take();
      final value = scriptNumberValue(token);
      return ScriptLiteral(
        token.line,
        token.column,
        kind: token.kind == ScriptTokenKind.hex
            ? ScriptLiteralKind.hex
            : ScriptLiteralKind.decimal,
        source: token.text,
        number: value,
      );
    }
    if (token.kind == ScriptTokenKind.identifier) {
      if (scriptBoolLiteralNames.contains(token.text)) {
        cursor.take();
        return ScriptLiteral(
          token.line,
          token.column,
          kind: ScriptLiteralKind.boolean,
          source: token.text,
          boolean: token.text == 'true',
        );
      }
      final name = _nameRef(cursor);
      if (cursor.match('(')) {
        final arguments = <ScriptExpression>[];
        if (!cursor.match(')')) {
          arguments.add(_expression(cursor));
          while (cursor.match(',')) {
            arguments.add(_expression(cursor));
          }
          _expectSymbol(cursor, ')', '`,` or `)` in the argument list');
        }
        return ScriptCall(
          name.line,
          name.column,
          name,
          List.unmodifiable(arguments),
        );
      }
      return name;
    }
    if (token.isSymbol('(')) {
      cursor.take();
      final expression = _expression(cursor);
      _expectSymbol(cursor, ')', '`)` to close the group');
      return expression;
    }
    if (token.isSymbol('[')) return _bracket(cursor);
    if (token.isSymbol('{')) return _structLiteral(cursor);
    if (token.isSymbol('@')) {
      // A render word is read where it stands: `x = @r0.8.2` (`Script Language.md:96`). A
      // Register field is read through an alias, so the plain form stays refused here.
      final address = _address(cursor);
      final word = address.render;
      if (word == null) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          token,
          'a Register field is read through an alias (`x := @Block.Field`, then `x`), and a '
          'render word is read where it stands: `@r0.8.2` (Script Language.md:92,96)',
        );
      }
      return ScriptRenderWordRead(token.line, token.column, word);
    }
    _fail(
      ScriptDiagnostics.unexpectedToken,
      token,
      '`${token.text}` cannot start an expression (Script Language.md:60)',
    );
  }

  /// `struct-literal = "{" field-init ( "," field-init )* "}"` with
  /// `field-init = IDENT ":" expression` (`Script Language.md:66-67,130-132`).
  ///
  /// Braces appear only in a struct literal (`:132`), so this is the one place a `{` is read.
  ScriptStructLiteral _structLiteral(_Line cursor) {
    final open = cursor.take()!;
    final fields = <ScriptFieldInit>[];
    if (!cursor.match('}')) {
      do {
        final name = _name(cursor, 'the field a struct literal fills');
        _expectSymbol(
          cursor,
          ':',
          '`:` between a field name and its value (Script Language.md:67)',
        );
        final value = _expression(cursor);
        fields.add(
          ScriptFieldInit(
            name.line,
            name.column,
            name: name.text,
            value: value,
          ),
        );
      } while (cursor.match(','));
      _expectSymbol(cursor, '}', '`,` or `}` in the struct literal');
    }
    return ScriptStructLiteral(open.line, open.column, List.unmodifiable(fields));
  }

  /// `bracketed = "[" expression ( "," expression )* "]"`.
  ScriptBracket _bracket(_Line cursor) {
    final open = cursor.take()!;
    final elements = <ScriptExpression>[_expression(cursor)];
    while (cursor.match(',')) {
      elements.add(_expression(cursor));
    }
    _expectSymbol(cursor, ']', '`,` or `]` in the bracketed literal');
    return ScriptBracket(open.line, open.column, List.unmodifiable(elements));
  }

  /// `qualified = IDENT ( "." IDENT )?`.
  ScriptNameRef _nameRef(_Line cursor) {
    final name = _name(cursor, 'a name');
    String? member;
    if (cursor.match('.')) {
      member = _name(cursor, 'the member\'s name').text;
    }
    return ScriptNameRef(name.line, name.column, name.text, member: member);
  }

  /// `call = qualified "(" expressions? ")"`.
  ScriptCall _call(_Line cursor) {
    final callee = _nameRef(cursor);
    if (!cursor.match('(')) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        cursor.peek() ?? _lineEnd(cursor),
        'a call needs `(` after its name (Script Language.md:62)',
      );
    }
    final arguments = <ScriptExpression>[];
    if (!cursor.match(')')) {
      arguments.add(_expression(cursor));
      while (cursor.match(',')) {
        arguments.add(_expression(cursor));
      }
      _expectSymbol(cursor, ')', '`,` or `)` in the argument list');
    }
    return ScriptCall(
      callee.line,
      callee.column,
      callee,
      List.unmodifiable(arguments),
    );
  }

  /// `target = lvalue | "_"` (`Script Language.md:38-39`): `_` is one result position and no value.
  ///
  /// `-` was this app's spelling before the document settled on `_`; it is kept as the same
  /// discard, so a text written against the earlier document still reads.
  ScriptTarget _target(_Line cursor) {
    final token = cursor.peek();
    if (token != null && token.isSymbol('-')) {
      cursor.take();
      return ScriptDiscard(token.line, token.column);
    }
    if (token != null && token.kind == ScriptTokenKind.identifier && token.text == '_') {
      cursor.take();
      return ScriptDiscard(token.line, token.column);
    }
    return _lvalue(cursor);
  }

  /// `lvalue = qualified ( "[" NUMBER ("," NUMBER)? "]" )?` (`Script Language.md:39,69`).
  ScriptLvalue _lvalue(_Line cursor) {
    final name = _nameRef(cursor);
    int? index;
    String? indexSource;
    int? secondIndex;
    String? secondIndexSource;
    if (cursor.match('[')) {
      final subscript = _subscript(cursor);
      index = subscript.$1;
      indexSource = subscript.$2;
      secondIndex = subscript.$3;
      secondIndexSource = subscript.$4;
    }
    return ScriptLvalue(
      name.line,
      name.column,
      name: name,
      index: index,
      indexSource: indexSource,
      secondIndex: secondIndex,
      secondIndexSource: secondIndexSource,
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Types and tokens
  // ---------------------------------------------------------------------------------------------

  /// `type = scalar-type | IDENT` (`Script Language.md:24`).
  ScriptType _type(_Line cursor, {bool scalarOnly = false}) {
    final token = cursor.peek();
    if (token == null || token.kind != ScriptTokenKind.identifier) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        token ?? _lineEnd(cursor),
        'a type is missing here (Script Language.md:24-25)',
      );
    }
    cursor.take();
    if (token.text == 'vector') {
      _expectSymbol(cursor, '<', '`<` after `vector`');
      final length = cursor.peek();
      if (length != null && length.isName('unknown')) {
        _fail(
          ScriptDiagnostics.unknownShape,
          length,
          '`vector<unknown>` is refused: a vector is n `number` cells, and `unknown` is one cell '
          'whose type is not known - it states no size a shape could hold (card t_e3198576)',
        );
      }
      if (length == null || length.kind != ScriptTokenKind.decimal) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          length ?? token,
          '`vector` takes a decimal length: `vector<3>` (Script Language.md:25)',
        );
      }
      cursor.take();
      final count = _wholeNumberOf(length);
      if (count == null) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          length,
          '`vector<n>` takes a whole-number length, and `${length.text}` is not one '
          '(Script Language.md:25)',
        );
      }
      _expectSymbol(cursor, '>', '`>` after the vector\'s length');
      // The length is the type code's low byte (0x0100 | n), so it has its own bounds: a count the
      // wire cannot state is refused by NAME here rather than masked into a smaller vector
      // (owner, 2026-12-06: the shape is in the type).
      if (count < 1 || count > 255) {
        _fail(
          ScriptDiagnostics.vectorLength,
          length,
          'a vector of $count element(s) states no wire shape: the element count is the type '
          "code's low byte (`0x0100 | n`), so a vector is 1..255 elements "
          '(Script Language.md:25)',
        );
      }
      return ScriptType.vector(count);
    }
    if (token.text == 'matrix') {
      _expectSymbol(cursor, '<', '`<` after `matrix`');
      final rows = cursor.peek();
      if (rows != null && rows.isName('unknown')) {
        _fail(
          ScriptDiagnostics.unknownShape,
          rows,
          '`matrix<unknown, c>` is refused: a matrix is r rows of c `number` cells, and `unknown` '
          'is one cell whose type is not known - it states no size a shape could hold '
          '(card t_e3198576)',
        );
      }
      if (rows == null || rows.kind != ScriptTokenKind.decimal) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          rows ?? token,
          '`matrix` takes a row count and a column count: `matrix<2, 3>` '
          '(Script Language.md:26,134-136)',
        );
      }
      cursor.take();
      final rowsValue = _wholeNumberOf(rows);
      if (rowsValue == null) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          rows,
          '`matrix<r, c>` takes a whole-number row count, and `${rows.text}` is not one '
          '(Script Language.md:26,134-136)',
        );
      }
      _expectSymbol(
        cursor,
        ',',
        '`,` between the rows and the columns of a matrix (Script Language.md:26)',
      );
      final columns = cursor.peek();
      if (columns != null && columns.isName('unknown')) {
        _fail(
          ScriptDiagnostics.unknownShape,
          columns,
          '`matrix<r, unknown>` is refused: a matrix is r rows of c `number` cells, and `unknown` '
          'is one cell whose type is not known - it states no size a shape could hold '
          '(card t_e3198576)',
        );
      }
      if (columns == null || columns.kind != ScriptTokenKind.decimal) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          columns ?? token,
          '`matrix<r, c>` takes a decimal column count after the row count '
          '(Script Language.md:26,134-136)',
        );
      }
      cursor.take();
      final columnsValue = _wholeNumberOf(columns);
      if (columnsValue == null) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          columns,
          '`matrix<r, c>` takes a whole-number column count, and `${columns.text}` is not one '
          '(Script Language.md:26,134-136)',
        );
      }
      _expectSymbol(cursor, '>', '`>` after the columns of a matrix');
      final r = rowsValue;
      final c = columnsValue;
      if (r < 1 || c < 1) {
        _fail(
          ScriptDiagnostics.unexpectedToken,
          rows,
          'a matrix is `matrix<r, c>` of r rows and c columns, and neither is zero '
          '(Script Language.md:134)',
        );
      }
      // `0x0200 | (r-1) << 4 | (c-1)` gives each of rows and columns four bits, so 1..16 apiece:
      // a 17th row would have to be masked into the first, which is a different matrix.
      if (r > 16 || c > 16) {
        _fail(
          ScriptDiagnostics.vectorLength,
          rows,
          '`matrix<$r, $c>` states no wire shape: the type code (`0x0200 | (r-1) << 4 | (c-1)`) '
          'gives rows and columns four bits each, so a matrix is 1..16 x 1..16 '
          '(Script Language.md:134-136)',
        );
      }
      return ScriptType.matrix(r, c);
    }
    final type = scriptTypeNamed(token.text, _structNames);
    if (type == null) {
      _fail(
        ScriptDiagnostics.unknownType,
        token,
        '`${token.text}` is not a type: the scalar types are number, index, bool, colour, uint32, '
        'unknown and vector<n>, matrix<r, c> is the grid, and a declared struct is the only other '
        '(Script Language.md:24-25)',
      );
    }
    if (scalarOnly && !type.isScalar) {
      _fail(
        ScriptDiagnostics.structFieldType,
        token,
        'a struct\'s fields are scalar types, so no struct holds another '
        '(Script Language.md:90)',
      );
    }
    return type;
  }

  /// An identifier, or a refusal that quotes the token that stood there instead.
  ScriptToken _name(_Line cursor, String what) {
    final token = cursor.peek();
    if (token == null || token.kind != ScriptTokenKind.identifier) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        token ?? _lineEnd(cursor),
        'expected $what (Script Language.md:7)',
      );
    }
    if (token.text == '_') {
      _fail(
        ScriptDiagnostics.underscoreName,
        token,
        '`_` is one result position and no value: it stands only in a result list, so a '
        'declaration, an argument, an initialiser and an operand each refuse it '
        '(Script Language.md:182)',
      );
    }
    cursor.take();
    return token;
  }

  void _expectSymbol(_Line cursor, String text, String why) {
    final token = cursor.peek();
    if (token == null) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        _lineEnd(cursor),
        'the line ends before $why',
      );
    }
    if (!token.isSymbol(text)) {
      _fail(
        ScriptDiagnostics.unexpectedToken,
        token,
        'expected `$text`: $why, found `${token.text}`',
      );
    }
    cursor.take();
  }

  void _expectColon(_Line cursor) {
    final token = cursor.peek();
    if (token == null || !token.isSymbol(':')) {
      _fail(
        ScriptDiagnostics.missingColon,
        token ?? _lineEnd(cursor),
        'a header ends in `:` (Script Language.md:5)',
      );
    }
    cursor.take();
  }

  /// Refuses anything left on the line: `Script Language.md:3` has one statement to a line.
  void _finish(_Line cursor) {
    final token = cursor.peek();
    if (token == null) return;
    _fail(
      ScriptDiagnostics.unexpectedToken,
      token,
      'one declaration or statement to a line, and the line\'s end ends it '
      '(Script Language.md:3): `${token.text}` has no place here',
    );
  }

  /// A token standing for the end of a line, so a refusal there has a place to point at.
  ScriptToken _lineEnd(_Line cursor) {
    final last = cursor.tokens.isEmpty ? null : cursor.tokens.last;
    return ScriptToken(
      kind: ScriptTokenKind.symbol,
      text: 'end of line',
      line: cursor.line.number,
      column: last == null ? 1 : last.column + last.text.length,
    );
  }

  Never _fail(String name, ScriptToken at, String message) {
    _report(name, at.line, at.column, message);
    throw const _Abort();
  }

  Never _failAtLine(_Line cursor, String message) {
    final at = _lineEnd(cursor);
    _fail(ScriptDiagnostics.unexpectedToken, at, message);
  }

  void _report(String name, int line, int column, String message) {
    diagnostics.add(
      ScriptDiagnostic(
        name: name,
        severity: ScriptDiagnosticSeverity.error,
        line: line,
        column: column,
        message: message,
      ),
    );
  }

  // ---------------------------------------------------------------------------------------------
  // Shape tests
  // ---------------------------------------------------------------------------------------------

  /// `Script Language.md:72`: "A line that begins with a type is a `variable` declaration,
  /// wherever it sits."
  bool _isTypeStart(ScriptSourceLine line) {
    final tokens = line.tokens;
    if (tokens.length < 2) return false;
    final first = tokens[0];
    if (first.kind != ScriptTokenKind.identifier) return false;
    if (first.text == 'vector') return tokens[1].isSymbol('<');
    if (first.text == 'matrix') return tokens[1].isSymbol('<');
    if (scriptScalarTypeNames.contains(first.text) ||
        _structNames.contains(first.text)) {
      return tokens[1].kind == ScriptTokenKind.identifier;
    }
    return false;
  }

  /// `Script Language.md:72`: "A line that begins with a name is an alias when the token after the
  /// name is `:=`".
  bool _looksLikeAlias(ScriptSourceLine line) {
    final tokens = line.tokens;
    return tokens.length > 1 &&
        tokens[0].kind == ScriptTokenKind.identifier &&
        tokens[1].isSymbol(':=');
  }

  /// `Script Language.md:72`: an assignment when the token after the name is `=`.
  bool _looksLikeAssignment(ScriptSourceLine line) {
    final tokens = line.tokens;
    var at = 0;
    if (at >= tokens.length || tokens[at].kind != ScriptTokenKind.identifier) {
      return false;
    }
    at++;
    if (at < tokens.length && tokens[at].isSymbol('.')) {
      if (at + 1 >= tokens.length ||
          tokens[at + 1].kind != ScriptTokenKind.identifier) {
        return false;
      }
      at += 2;
    }
    if (at < tokens.length && tokens[at].isSymbol('[')) {
      if (at + 2 < tokens.length &&
          tokens[at + 1].kind == ScriptTokenKind.decimal &&
          tokens[at + 2].isSymbol(']')) {
        at += 3;
      } else if (at + 4 < tokens.length &&
          tokens[at + 1].kind == ScriptTokenKind.decimal &&
          tokens[at + 2].isSymbol(',') &&
          tokens[at + 3].kind == ScriptTokenKind.decimal &&
          tokens[at + 4].isSymbol(']')) {
        // `m[1, 0] = 3` (`Script Language.md:40,134`).
        at += 5;
      } else {
        return false;
      }
    }
    return at < tokens.length && tokens[at].isSymbol('=');
  }

  /// `Script Language.md:72`: a call when the token after the name is `(`.
  bool _looksLikeCall(ScriptSourceLine line) {
    final tokens = line.tokens;
    var at = 1;
    if (at < tokens.length && tokens[at].isSymbol('.')) at += 2;
    return at < tokens.length && tokens[at].isSymbol('(');
  }

  /// Whether the line is `"(" parameters? ")" "fn" ...`, the only shape a function starts with.
  bool _isFunctionHeader(ScriptSourceLine line) {
    final tokens = line.tokens;
    var depth = 0;
    for (var at = 0; at < tokens.length; at++) {
      final token = tokens[at];
      if (token.isSymbol('(')) {
        depth++;
      } else if (token.isSymbol(')')) {
        depth--;
        if (depth == 0) {
          return at + 1 < tokens.length && tokens[at + 1].isName('fn');
        }
      }
    }
    return false;
  }
}
