/// The script language's printer: a [ScriptProgram] back to the language's text
/// (`Docs/Services/Script Language.md` "Grammar").
///
/// One declaration or statement to a line, one tab per level, `:` on every block header and no
/// terminator of any kind, because `Script Language.md:3-5` has none. A condition keeps its
/// parentheses, so `if (true):` prints as the document writes it.
///
/// What the text keeps, and what it does not:
///  * a bracketed literal prints `[a, b, c]`, a matrix literal prints its bracketed rows,
///    `[[1, 2, 3], [4, 5, 6]]`, and a struct literal prints its named entries, `{x: 0, y: 1}`
///    (`Script Language.md:68,66-67,136`);
///  * a number prints in the shortest form that re-reads as the same Q16.16 word
///    (`Script Language.md:66,86`): `1.50` prints `1.5`, and a hex literal prints in decimal
///    because decimal is always the shorter of the two (`0xFF` prints `255`). The tree's
///    `ScriptLiteral.source` and `ScriptLiteralKind.hex` are a spelling, and the printer states
///    the value instead;
///  * a number that is not a whole number of 1/65536 has no exact Q16.16 form, so the printer
///    refuses it with a [ScriptPrintRefusal] rather than rounding it silently. The lexical pass
///    accepts such a literal, and `Script Language.md:86` has a literal round to the nearest
///    1/65536; that rounding is the compile step's, so a value like `0.1` cannot be printed;
///  * a comment, the blank lines between statements, the spaces between tokens and the shape of a
///    redundant pair of parentheses are not in the tree, so the printer cannot reproduce them.
///    `(a)` prints `a`, while `(a + b) * c` keeps the pair the precedence needs.
///
/// The tree is expected to come from [parseScriptText]; a `bool` literal's spelling, a subscript's
/// written index and a negative constant's folded `-` are all re-derived from the node, not copied.
library;

import 'script_ast.dart';

/// The one refusal the printer owns: a written number the printer cannot state as a Q16.16 word.
///
/// `Script Language.md:86` has a literal round to the nearest 1/65536, so the lexical pass accepts
/// `0.1`; this layer refuses to print it, because printing it back would mean choosing a rounding
/// the tree does not record.
const String scriptPrintInexactNumber = 'SCRIPT_PRINT_INEXACT_NUMBER';

/// A refusal from the printer: the tree holds a value the language's text cannot state exactly.
class ScriptPrintRefusal implements Exception {
  const ScriptPrintRefusal({
    required this.name,
    required this.line,
    required this.column,
    required this.message,
  });

  /// The stable name, in the app's vocabulary (`SCRIPT_PRINT_INEXACT_NUMBER`).
  final String name;

  /// The 1-based line of the literal that could not be printed.
  final int line;

  /// The 1-based column of the literal that could not be printed.
  final int column;

  /// One sentence naming what was refused and why.
  final String message;

  /// `NAME (line:column): message`.
  String get text => '$name ($line:$column): $message';

  @override
  String toString() => text;
}

/// Prints [program] as the language's text, one line per declaration or statement.
///
/// The text ends with a newline, and it parses back to the same tree: every statement is followed
/// by its line's end, every block header by its `:` and every body line by one more tab. Throws a
/// [ScriptPrintRefusal] for a number with no exact Q16.16 form.
String printScript(ScriptProgram program) =>
    _ScriptPrinter().printProgram(program);

// The expression levels, loosest first, exactly as `Script Language.md:106-114` binds them.
const int _precOr = 1;
const int _precAnd = 2;
const int _precEquality = 3;
const int _precRelational = 4;
const int _precAdditive = 5;
const int _precMultiplicative = 6;
const int _precUnary = 7;
const int _precPostfix = 8;
const int _precPrimary = 9;

class _ScriptPrinter {
  final StringBuffer _out = StringBuffer();

  String printProgram(ScriptProgram program) {
    for (final declaration in program.declarations) {
      _declaration(declaration, 0);
    }
    for (final statement in program.statements) {
      _statement(statement, 0);
    }
    return _out.toString();
  }

  // ---------------------------------------------------------------------------------------------
  // Lines
  // ---------------------------------------------------------------------------------------------

  void _line(int depth, String text) {
    for (var level = 0; level < depth; level++) {
      _out.write('\t');
    }
    _out.writeln(text);
  }

  void _block(List<ScriptStatement> body, int depth) {
    for (final statement in body) {
      _statement(statement, depth + 1);
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Declarations
  // ---------------------------------------------------------------------------------------------

  void _declaration(ScriptDeclaration declaration, int depth) {
    if (declaration is ScriptAliasDecl) {
      final declared = declaration.defaultValue;
      _line(
        depth,
        '${declaration.name} := ${declaration.field.writtenAt}'
        '${declared == null ? '' : ' = ${_expression(declared)}'}',
      );
      return;
    }
    if (declaration is ScriptConstDecl) {
      _line(
        depth,
        'const ${declaration.type.text} ${declaration.name} = '
        '${_expression(declaration.value)}',
      );
      return;
    }
    if (declaration is ScriptStructDecl) {
      _line(depth, 'struct ${declaration.name}:');
      for (final field in declaration.fields) {
        _line(depth + 1, '${field.type.text} ${field.name}');
      }
      return;
    }
    if (declaration is ScriptFunctionDecl) {
      _line(
        depth,
        '(${_parameters(declaration.results)}) fn ${declaration.name}'
        '(${_parameters(declaration.parameters)}):',
      );
      _block(declaration.body, depth);
      return;
    }
    if (declaration is ScriptVarDecl) {
      _line(depth, _variable(declaration));
      return;
    }
    throw StateError('the printer has no text for $declaration');
  }

  String _parameters(List<ScriptParam> parameters) => parameters
      .map((parameter) => '${parameter.type.text} ${parameter.name}')
      .join(', ');

  String _variable(ScriptVarDecl declaration) {
    final initializer = declaration.initializer;
    final head = '${declaration.type.text} ${declaration.name}';
    return initializer == null ? head : '$head = ${_expression(initializer)}';
  }

  // ---------------------------------------------------------------------------------------------
  // Statements (`Script Language.md:30-33`)
  // ---------------------------------------------------------------------------------------------

  void _statement(ScriptStatement statement, int depth) {
    if (statement is ScriptFieldStore) {
      _line(
        depth,
        '${statement.field.writtenAt} = ${_expression(statement.value)}',
      );
      return;
    }
    if (statement is ScriptRenderWordStore) {
      _line(depth, '${statement.word.written} = ${_expression(statement.value)}');
      return;
    }
    if (statement is ScriptVarDecl) {
      _line(depth, _variable(statement));
      return;
    }
    if (statement is ScriptAssign) {
      _line(
        depth,
        '${_lvalue(statement.target)} = ${_expression(statement.value)}',
      );
      return;
    }
    if (statement is ScriptResultAssign) {
      final targets = statement.targets.map(_target).join(', ');
      _line(depth, '($targets) = ${_expression(statement.call)}');
      return;
    }
    if (statement is ScriptCallStmt) {
      _line(depth, _expression(statement.call));
      return;
    }
    if (statement is ScriptBreak) {
      _line(depth, 'break');
      return;
    }
    if (statement is ScriptReturn) {
      final values = statement.values
          .map((value) => _expression(value))
          .join(', ');
      _line(depth, values.isEmpty ? 'return' : 'return $values');
      return;
    }
    if (statement is ScriptYield) {
      _line(depth, 'yield');
      return;
    }
    if (statement is ScriptEnd) {
      _line(depth, 'end');
      return;
    }
    if (statement is ScriptIf) {
      for (var at = 0; at < statement.branches.length; at++) {
        final branch = statement.branches[at];
        final header = at == 0 ? 'if' : 'else if';
        _line(depth, '$header (${_expression(branch.condition)}):');
        _block(branch.body, depth);
      }
      final elseBody = statement.elseBody;
      if (elseBody != null) {
        _line(depth, 'else:');
        _block(elseBody, depth);
      }
      return;
    }
    if (statement is ScriptWhile) {
      _line(depth, 'while (${_expression(statement.condition)}):');
      _block(statement.body, depth);
      return;
    }
    if (statement is ScriptForIndex) {
      _line(
        depth,
        'for (index ${statement.counter} = ${_expression(statement.start)}, '
        '${_expression(statement.condition)}, '
        '${_lvalue(statement.stepTarget)} = ${_expression(statement.stepValue)}):',
      );
      _block(statement.body, depth);
      return;
    }
    if (statement is ScriptForSelector) {
      _line(
        depth,
        'for (${statement.elementType.text} ${statement.element}, '
        'index ${statement.index}, ${_expression(statement.source)}):',
      );
      _block(statement.body, depth);
      return;
    }
    if (statement is ScriptSwitch) {
      _line(depth, 'switch (${_expression(statement.selector)}):');
      for (final arm in statement.cases) {
        final value = arm.value;
        _line(depth + 1, value == null ? 'default:' : 'case ${_expression(value)}:');
        _block(arm.body, depth + 1);
      }
      return;
    }
    throw StateError('the printer has no text for $statement');
  }

  String _lvalue(ScriptLvalue lvalue) {
    final index = lvalue.index;
    if (index == null) return lvalue.name.text;
    final second = lvalue.secondIndex;
    final subscript = second == null ? '$index' : '$index, $second';
    return '${lvalue.name.text}[$subscript]';
  }

  String _target(ScriptTarget target) {
    if (target is ScriptDiscard) return '-';
    return _lvalue(target as ScriptLvalue);
  }

  // ---------------------------------------------------------------------------------------------
  // Expressions (`Script Language.md:51-69`)
  // ---------------------------------------------------------------------------------------------

  /// [expression]'s text, parenthesised when the place it sits in binds tighter than it does.
  String _expression(
    ScriptExpression expression, {
    int parentPrecedence = 0,
    bool rightOfEqual = false,
  }) {
    final own = _precedence(expression);
    final text = _bare(expression);
    final needsParens =
        own < parentPrecedence || (own == parentPrecedence && rightOfEqual);
    return needsParens ? '($text)' : text;
  }

  int _precedence(ScriptExpression expression) {
    if (expression is ScriptBinary) return _binaryPrecedence(expression.op);
    if (expression is ScriptUnary) return _precUnary;
    if (expression is ScriptIndex) return _precPostfix;
    return _precPrimary;
  }

  int _binaryPrecedence(ScriptBinaryOp op) => switch (op) {
    ScriptBinaryOp.or => _precOr,
    ScriptBinaryOp.and => _precAnd,
    ScriptBinaryOp.equal || ScriptBinaryOp.notEqual => _precEquality,
    ScriptBinaryOp.less ||
    ScriptBinaryOp.lessEqual ||
    ScriptBinaryOp.greater ||
    ScriptBinaryOp.greaterEqual => _precRelational,
    ScriptBinaryOp.add || ScriptBinaryOp.subtract => _precAdditive,
    ScriptBinaryOp.multiply ||
    ScriptBinaryOp.multiplyElementwise ||
    ScriptBinaryOp.divide ||
    ScriptBinaryOp.modulo ||
    ScriptBinaryOp.divideElementwise => _precMultiplicative,
  };

  String _bare(ScriptExpression expression) {
    if (expression is ScriptLiteral) return _literal(expression);
    if (expression is ScriptRenderWordRead) return expression.word.written;
    if (expression is ScriptNameRef) return expression.text;
    if (expression is ScriptCall) {
      final arguments = expression.arguments
          .map((argument) => _expression(argument))
          .join(', ');
      return '${expression.callee.text}($arguments)';
    }
    if (expression is ScriptIndex) {
      final target = _expression(
        expression.target,
        parentPrecedence: _precPostfix,
      );
      final second = expression.secondIndex;
      final subscript = second == null
          ? '${expression.index}'
          : '${expression.index}, $second';
      return '$target[$subscript]';
    }
    if (expression is ScriptBracket) {
      final elements = expression.elements
          .map((element) => _expression(element))
          .join(', ');
      return '[$elements]';
    }
    if (expression is ScriptStructLiteral) {
      final fields = expression.fields
          .map((field) => '${field.name}: ${_expression(field.value)}')
          .join(', ');
      return '{$fields}';
    }
    if (expression is ScriptUnary) {
      final operand = expression.operand;
      // `-(-1)` rather than `--1`: the language has no `--`, so its two halves would read as one
      // operator that does not exist.
      final doubledNegation =
          expression.op == ScriptUnaryOp.negate &&
          operand is ScriptUnary &&
          operand.op == ScriptUnaryOp.negate;
      final text = _expression(
        operand,
        parentPrecedence: _precUnary,
        rightOfEqual: doubledNegation,
      );
      return '${expression.opText}$text';
    }
    if (expression is ScriptBinary) {
      final op = _binaryPrecedence(expression.op);
      final left = _expression(expression.left, parentPrecedence: op);
      final right = _expression(
        expression.right,
        parentPrecedence: op,
        rightOfEqual: true,
      );
      return '$left ${expression.opText} $right';
    }
    throw StateError('the printer has no text for $expression');
  }

  // ---------------------------------------------------------------------------------------------
  // Numbers
  // ---------------------------------------------------------------------------------------------

  String _literal(ScriptLiteral literal) {
    if (literal.kind == ScriptLiteralKind.boolean) {
      final value = literal.boolean;
      return value == null ? literal.source : (value ? 'true' : 'false');
    }
    final word = _q16_16Word(literal.source);
    if (word == null) {
      throw ScriptPrintRefusal(
        name: scriptPrintInexactNumber,
        line: literal.line,
        column: literal.column,
        message:
            '`${literal.source}` is not a whole number of 1/65536, so it has no exact 16.16 '
            'form: the printer refuses it rather than rounding it (Script Language.md:66,86)',
      );
    }
    if (!word.isValidInt) {
      throw ScriptPrintRefusal(
        name: scriptPrintInexactNumber,
        line: literal.line,
        column: literal.column,
        message:
            '`${literal.source}` is larger than the 16.16 word this printer states '
            '(Script Language.md:66)',
      );
    }
    return _q16_16Text(word.toInt());
  }

  /// The Q16.16 word [source] names exactly, or null when it is not a whole number of 1/65536.
  ///
  /// The arithmetic is on the written digits, not on a `double`, so `1.50` is 98304 and `0.1` is
  /// refused instead of becoming the nearest word a floating-point parse happens to reach.
  BigInt? _q16_16Word(String source) {
    var text = source;
    var negative = false;
    if (text.startsWith('-')) {
      negative = true;
      text = text.substring(1);
    }
    final BigInt numerator;
    final BigInt denominator;
    if (text.startsWith('0x') || text.startsWith('0X')) {
      numerator = BigInt.parse(text.substring(2), radix: 16);
      denominator = BigInt.one;
    } else {
      final point = text.indexOf('.');
      if (point < 0) {
        numerator = BigInt.parse(text);
        denominator = BigInt.one;
      } else {
        numerator = BigInt.parse(
          text.substring(0, point) + text.substring(point + 1),
        );
        denominator = BigInt.from(10).pow(text.length - point - 1);
      }
    }
    final scaled = numerator * BigInt.from(65536);
    if (scaled % denominator != BigInt.zero) return null;
    final word = scaled ~/ denominator;
    return negative ? -word : word;
  }

  /// [raw] as the shortest decimal that names exactly that Q16.16 value.
  ///
  /// Every 16.16 value is a whole number of 2^-16, and 1/2^16 has a 16-digit decimal expansion
  /// (`5^16 / 10^16`), so the fraction is that product with its trailing zeros dropped: `1.5` for
  /// 98304, `0.100006103515625` for 6554.
  String _q16_16Text(int raw) => scriptQ16Text(raw);
}

/// [raw] as the shortest decimal that names exactly that Q16.16 value.
///
/// The one implementation of the format, shared by this printer and the document layer
/// (`script_document.dart`, which writes a draft's constant and predefine words as text): a value
/// that is a whole number of 1/65536 always has a finite decimal, and the shortest of them is what
/// re-reads as the same word (`Script Language.md:66,86`).
String scriptQ16Text(int raw) {
  final sign = raw < 0 ? '-' : '';
  final magnitude = raw.abs();
  final whole = magnitude >> 16;
  final fraction = magnitude & 0xFFFF;
  if (fraction == 0) return '$sign$whole';
  final digits =
      (fraction * 152587890625) // 5^16
          .toString()
          .padLeft(16, '0')
          .replaceFirst(RegExp(r'0+$'), '');
  return '$sign$whole.$digits';
}
