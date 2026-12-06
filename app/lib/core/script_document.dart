/// The document layer: a draft the picker built, written as the language's text
/// (`Docs/Services/Script Language.md`), so the one compile path the app has - text in, image out
/// (`lib/core/script_write.dart`) - also serves the editor.
///
/// `Script Language.md:1` is what makes this the whole document: "A script is a text the app
/// compiles into a script file. The text is the whole definition: its aliases, constants,
/// variables, structs, functions and body, and nothing outside it is part of the program." A
/// picker edit is therefore not a second source of truth: it is a way of writing the same text, and
/// [printScriptDraft] is the one place a draft becomes that text.
///
/// What the text can state, and what it cannot:
///
///  * a declaration keeps its role - a constant is `const`, a variable is a typed name, and an
///    input or output bound to a Register field is the `name := @Block.Field` alias the language
///    has for it (`:92`); an unbound input or output has no textual form, because the language
///    binds a name to a field or declares a variable, and nothing else;
///  * a field the body names is written by number (`@12.2`, `:96`), which the compile resolves
///    against the device metadata exactly as it resolves a name - so this layer never invents a
///    block or field name the device did not report;
///  * the draft's operand stream is left to right (`script_instructions.dart`, `expressionOps`)
///    while the language binds `*` above `+` (`:106-114`), so every operation is parenthesised and the
///    grouping is stated rather than left to the reader;
///  * an operator the language has no spelling for (`%`, `^`, xor, the prefix math functions) is
///    refused by name, never written as something else: the device would run a different program;
///  * an instruction with no statement form (`wait until`, `start`/`stop`/`pause`/`resume`,
///    `error`, `report info`, `nop`, an authored `jump`, a raw `call`) is refused by name;
///  * a function body is refused: the draft's function table keeps a name and a body, and the
///    language's `fn` states its results and parameters (`:174`), which the draft does not hold.
///
/// Every refusal is a [ScriptDocumentRefusal] carrying the app's stable name and the line it came
/// from, so the editor shows the kind and the place instead of "invalid script".
library;

import 'dart:typed_data';

import 'name_fold.dart';
import 'script_draft.dart';
import 'script_instructions.dart';
import 'script_printer.dart' show scriptQ16Text;
import 'types.dart';

/// The stable names this layer reports, in the same vocabulary as the front end's diagnostics
/// (`script_diagnostics.dart`) and the compile's faults (`script_compiler.dart`).
abstract final class ScriptDocumentFaults {
  /// The draft holds an instruction the language has no statement for.
  static const noText = 'SCRIPT_DOCUMENT_NO_TEXT';

  /// The draft holds an operator the language has no spelling for.
  static const noOperator = 'SCRIPT_DOCUMENT_NO_OPERATOR';

  /// A declared input or output binds no field, so the language cannot state what it mirrors.
  static const unbound = 'SCRIPT_DOCUMENT_UNBOUND';

  /// A declaration has no written name, or two share one.
  static const name = 'SCRIPT_DOCUMENT_NAME';

  /// The block structure of the line list does not match.
  static const blocks = 'SCRIPT_DOCUMENT_BLOCKS';

  /// A function body (the language's `fn` states a signature the draft does not carry).
  static const noSignature = 'SCRIPT_DOCUMENT_NO_SIGNATURE';
}

/// One refusal from the document layer: the app's stable name, the line it came from, and one
/// sentence. `line` is 1-based and 0 when the refusal is not about one line.
class ScriptDocumentRefusal implements Exception {
  const ScriptDocumentRefusal({
    required this.name,
    required this.line,
    required this.message,
  });

  final String name;
  final int line;
  final String message;

  /// `NAME (line N): message`, or `NAME: message` when no line applies.
  String get text => line > 0 ? '$name (line $line): $message' : '$name: $message';

  @override
  String toString() => text;
}

/// Writes [draft] as the language's text, one declaration or statement to a line.
///
/// The text is the compile's whole input: it ends with a newline, its blocks are one tab deeper
/// than their headers, and it re-reads as the program the draft described. Throws a
/// [ScriptDocumentRefusal] for anything the language cannot state (see the library documentation).
String printScriptDraft(ScriptDraft draft) => _DraftPrinter(draft).run();

// -------------------------------------------------------------------------------------------------
// Implementation
// -------------------------------------------------------------------------------------------------

class _DraftPrinter {
  _DraftPrinter(this.draft);

  final ScriptDraft draft;
  final List<String> _lines = [];

  /// The written name of every declaration, by its category and index.
  final Map<(ScriptValueCategory, int), String> _name = {};

  int _depth = 0;

  String run() {
    _nameDeclarations();
    _printDeclarations();
    _printLines(draft.lines);
    if (_depth != 0) {
      throw const ScriptDocumentRefusal(
        name: ScriptDocumentFaults.blocks,
        line: 0,
        message:
            'the program ends inside a block: an `if` or `while` has no `End block` line, so the '
            'text has no closing line to write',
      );
    }
    return _lines.isEmpty ? '' : '${_lines.join('\n')}\n';
  }

  // -- declarations -------------------------------------------------------------------------------

  void _nameDeclarations() {
    void add(ScriptValueCategory category, List<ScriptDraftValue> values) {
      for (var i = 0; i < values.length; i++) {
        final written = writeScriptName(values[i].name);
        if (!_isIdentifier(written)) {
          throw ScriptDocumentRefusal(
            name: ScriptDocumentFaults.name,
            line: 0,
            message:
                'the ${category.label} "${values[i].name}" has no written form: a script name is an '
                'identifier, and this one is empty or holds a character an identifier cannot '
                '(Script Language.md:7)',
          );
        }
        String? clash;
        for (final entry in _name.entries) {
          if (entry.value == written) {
            clash = entry.key.$1.label;
            break;
          }
        }
        if (clash != null) {
          throw ScriptDocumentRefusal(
            name: ScriptDocumentFaults.name,
            line: 0,
            message:
                'the ${category.label} "${values[i].name}" reads as "$written", which the $clash '
                'already uses once every underscore stands for a space (Register.md): one written '
                'name cannot stand for both',
          );
        }
        _name[(category, i)] = written;
      }
    }

    add(ScriptValueCategory.input, draft.inputs);
    add(ScriptValueCategory.output, draft.outputs);
    add(ScriptValueCategory.variable, draft.variables);
    add(ScriptValueCategory.constant, draft.constants);
  }

  static bool _isIdentifier(String text) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(text) && text != '_';

  void _printDeclarations() {
    if (draft.functions.isNotEmpty) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noSignature,
        line: 0,
        message:
            'the draft declares ${draft.functions.length} function(s), and the language states a '
            'signature with them - its results and parameters (`Script Language.md:174`) - which '
            'the draft does not carry: a body without one cannot be written, and writing the lines '
            'without it would run a different program',
      );
    }
    for (var i = 0; i < draft.constants.length; i++) {
      final c = draft.constants[i];
      if (c.type == DataType.blockInfo) {
        // A field address is not a constant the language has: the text names the field where it
        // is used (`:96`).
        continue;
      }
      _lines.add(
        'const ${_typeName(c.type, c.size, c.value)} ${_name[(ScriptValueCategory.constant, i)]} = '
        '${_valueText(c.type, c.value)}',
      );
    }
    _printAliases(draft.inputs, ScriptValueCategory.input, 'input');
    _printAliases(draft.outputs, ScriptValueCategory.output, 'output');
    for (var i = 0; i < draft.variables.length; i++) {
      final v = draft.variables[i];
      final name = _name[(ScriptValueCategory.variable, i)];
      final type = _typeName(v.type, v.size, v.value);
      _lines.add(
        v.value.isEmpty ? '$type $name' : '$type $name = ${_valueText(v.type, v.value)}',
      );
    }
  }

  /// An input or output, as the alias the language binds a name to a field with (`:92`).
  void _printAliases(
    List<ScriptDraftValue> values,
    ScriptValueCategory category,
    String label,
  ) {
    for (var i = 0; i < values.length; i++) {
      final v = values[i];
      final binding = v.binding;
      if (binding == null) {
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.unbound,
          line: 0,
          message:
              'the $label "${v.name}" binds no Register field: the language states an input or '
              'output as its `name := @Block.Field` alias (Script Language.md:92), so there is '
              'nothing to write for this declaration',
        );
      }
      _lines.add(
        '${_name[(category, i)]} := ${_fieldText(binding.target)}'
        // A declaration is the register field it names, and an input's default is that field's
        // starting value (card t_7724fe14): the text states it after the field, and the compile
        // carries it in the image's input-default block. An output has no default
        // (`script_draft.dart` keeps a value for constants and inputs).
        '${category != ScriptValueCategory.input || v.value.isEmpty ? '' : ' = ${_valueText(v.type, v.value)}'}',
      );
    }
  }

  // -- statements ---------------------------------------------------------------------------------

  void _printLines(List<ScriptLine> lines) {
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final at = i + 1;
      final def = line.def;
      if (def == null) {
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: at,
          message: "the line's instruction is not one the app knows",
        );
      }
      if (def.category == catFlow) {
        _printFlow(def, line, at);
      } else {
        _lines.add('${'\t' * _depth}${_statement(line, at)}');
      }
    }
  }

  void _printFlow(ScriptInstructionDef def, ScriptLine line, int at) {
    switch (def.op) {
      case 0: // If
        _lines.add('${'\t' * _depth}if (${_conditionText(line.operands, at)}):');
        _depth++;
      case 1: // While
        _lines.add('${'\t' * _depth}while (${_conditionText(line.operands, at)}):');
        _depth++;
      case 2: // End block
        if (_depth == 0) {
          throw ScriptDocumentRefusal(
            name: ScriptDocumentFaults.blocks,
            line: at,
            message: 'this `End block` closes no `if` or `while`, so the text has no block for it',
          );
        }
        _depth--;
      case 6: // Halt
        _lines.add('${'\t' * _depth}end');
      default:
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: at,
          message:
              'the `${def.label}` instruction has no statement in the language '
              '(Script Language.md:30-34), so writing it as anything else would run a different '
              'program',
        );
    }
  }

  String _statement(ScriptLine line, int at) {
    final def = line.def!;
    switch ((def.category, def.op)) {
      case (catMath, 0): // Set
        return '${_destination(line, at)} = ${_expressionText(line.operands, at)}';
      case (catMath, 6): // Minimum
        return '${_destination(line, at)} = min(${_arguments(line.operands, at)})';
      case (catMath, 7): // Maximum
        return '${_destination(line, at)} = max(${_arguments(line.operands, at)})';
      case (catMath, 9): // Absolute
        return '${_destination(line, at)} = abs(${_arguments(line.operands, at)})';
      case (catMath, 10): // Limit
        return '${_destination(line, at)} = limit(${_arguments(line.operands, at)})';
      case (catLogic, 12): // Select
        return '${_destination(line, at)} = select(${_arguments(line.operands, at)})';
      case (catTime, 0): // Delay
        if (line.operands.length != 1) {
          throw ScriptDocumentRefusal(
            name: ScriptDocumentFaults.noText,
            line: at,
            message: '`Delay` takes one span, and this line carries ${line.operands.length}',
          );
        }
        return 'delay(${_literalText(line.operands.single, at)})';
      case (catTime, 2): // Get time
        return '${_destination(line, at)} = time()';
      case (catService, 0): // Log
        return 'log(${_arguments(line.operands, at)})';
      case (catService, 1): // Register read
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: at,
          message:
              'the language reads a field through the alias it is declared as (`lux := '
              '@Block.Field`, Script Language.md:92), so a line that copies a field into a '
              'variable has no statement: writing it as an alias would make every read live',
        );
      case (catService, 2): // Register write
        return '${_fieldOfLine(line, at)} = '
            '${_expressionText(line.operands.skip(1).toList(), at)}';
      default:
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: at,
          message:
              'the `${def.label}` instruction has no statement in the language '
              '(Script Language.md:30-34), so writing it as anything else would run a different '
              'program',
        );
    }
  }

  String _destination(ScriptLine line, int at) {
    if (line.destinations.length != 1) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message:
            'the line stores into ${line.destinations.length} destinations and the language states '
            'one target per assignment (Script Language.md:37)',
      );
    }
    return _symbolText(line.destinations.single, at);
  }

  /// The field a `Register read`/`Register write` line names, written by number (`:96`).
  String _fieldOfLine(ScriptLine line, int at) {
    if (line.operands.isEmpty) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'the field access names no field on this line',
      );
    }
    return _fieldText(_blockInfoOf(line.operands.first, at));
  }

  int _blockInfoOf(ScriptSymbol symbol, int at) {
    if (symbol.type == symConstant) {
      if (symbol.value < 0 || symbol.value >= draft.constants.length) {
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: at,
          message: 'the line names constant ${symbol.value}, which the draft does not hold',
        );
      }
      return uint32FromBytes(draft.constants[symbol.value].value);
    }
    if (symbol.type == symPredefine &&
        (symbol.subtype == preIndex || symbol.subtype == preNumber)) {
      return symbol.value;
    }
    throw ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noText,
      line: at,
      message: 'the field access names no field constant, so the text cannot spell it',
    );
  }

  /// `@Block.Field` by the metadata's own indices (`Script Language.md:96`).
  /// A field reference as the language writes one: `@type.instance.field`, and the key when the
  /// binding names one - `@12.2.5.4`. A key is a COMPONENT of the address, never a subscript
  /// (`Script Language.md:27`, owner 2026-12-06), so a conversion that dropped it would print a
  /// document that reads key 0 instead of the row it means, and one that printed `@12.2[5]` would
  /// print a spelling the parser refuses (card t_10773674).
  String _fieldText(int info) {
    final type = (info >> 22) & 0x3FF;
    final instance = (info >> 16) & 0x3F;
    final field = (info >> 8) & 0xFF;
    final key = info & 0xFF;
    final base = '@$type.$instance.$field';
    return key == 0 ? base : '$base.$key';
  }

  // -- expressions --------------------------------------------------------------------------------

  String _expressionText(List<ScriptSymbol> tokens, int at) {
    if (tokens.isEmpty) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'the line carries no value where the language needs one',
      );
    }
    return _ExpressionReader(tokens, at, _symbolText, _symbolCompound).read().print();
  }

  /// A condition: the header's own parentheses are the group, so the root operator needs none.
  String _conditionText(List<ScriptSymbol> tokens, int at) {
    if (tokens.isEmpty) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'a branch needs a condition',
      );
    }
    return _ExpressionReader(tokens, at, _symbolText, _symbolCompound)
        .read()
        .printBare();
  }

  /// Whether [symbol] holds a container - a vector or a matrix.
  ///
  /// The draft's `Set` line is one instruction whether its operands are scalars or containers
  /// (`script_instructions.dart`, `Set`: "scalar/vector/matrix, element-wise with scalar
  /// broadcast"), so the printer needs the operand's declared type to write the element-wise
  /// operator (`Script Language.md:124-128`) rather than a product the language refuses.
  bool _symbolCompound(ScriptSymbol symbol) {
    switch (symbol.type) {
      case symInput:
        return _isCompound(_declaredType(draft.inputs, symbol.value));
      case symOutput:
        return _isCompound(_declaredType(draft.outputs, symbol.value));
      case symVariable:
        return _isCompound(_declaredType(draft.variables, symbol.value));
      case symConstant:
        return _isCompound(_declaredType(draft.constants, symbol.value));
      case symPredefine:
        return false;
    }
    return false;
  }

  static DataType? _declaredType(List<ScriptDraftValue> values, int index) =>
      index >= 0 && index < values.length ? values[index].type : null;

  static bool _isCompound(DataType? type) =>
      type == DataType.vector || type == DataType.matrix;

  String _arguments(List<ScriptSymbol> tokens, int at) =>
      [for (final symbol in tokens) _symbolText(symbol, at)].join(', ');

  String _literalText(ScriptSymbol symbol, int at) => _symbolText(symbol, at);

  /// One operand symbol as the language writes it.
  String _symbolText(ScriptSymbol symbol, int at) {
    switch (symbol.type) {
      case symInput:
        return _declaredName(ScriptValueCategory.input, symbol.value, at);
      case symOutput:
        return _declaredName(ScriptValueCategory.output, symbol.value, at);
      case symVariable:
        return _declaredName(ScriptValueCategory.variable, symbol.value, at);
      case symConstant:
        return _declaredName(ScriptValueCategory.constant, symbol.value, at);
      case symPredefine:
        switch (symbol.subtype) {
          case preNumber:
            // A predefine Number is a Q8.8 literal; the text states Q16.16 (`:86`).
            return scriptQ16Text(_signExtend16(symbol.value) * 256);
          case preIndex:
            return '${_signExtend16(symbol.value)}';
          case preBool:
            return symbol.value == 0 ? 'false' : 'true';
          case preMathOp:
            throw ScriptDocumentRefusal(
              name: ScriptDocumentFaults.noOperator,
              line: at,
              message:
                  'an operator stands where the language states a value '
                  '(Script Language.md:51-69)',
            );
          default:
            throw ScriptDocumentRefusal(
              name: ScriptDocumentFaults.noText,
              line: at,
              message:
                  'a ${ScriptSymbol.predefineName(symbol.subtype)} predefine has no literal in the '
                  'language (Script Language.md:69)',
            );
        }
    }
    throw ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noText,
      line: at,
      message: 'the operand is not a value the language can write',
    );
  }

  String _declaredName(ScriptValueCategory category, int index, int at) {
    final name = _name[(category, index)];
    if (name == null) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'the line names ${category.label} $index, which the draft does not declare',
      );
    }
    return name;
  }

  // -- values and types ---------------------------------------------------------------------------

  String _valueText(DataType type, Uint8List bytes) {
    switch (type) {
      case DataType.number:
        return scriptQ16Text(_int32(bytes));
      case DataType.integer:
        return '${_int32(bytes)}';
      case DataType.uint32:
        // A `uint32` cell is the field's raw 32-bit word, so the value is read UNSIGNED: an
        // `_int32` reading would print 4294967295 as -1 and the text would then refuse it as a
        // negative literal (card t_537d3062, G3).
        return '${uint32FromBytes(bytes)}';
      case DataType.bool_:
        return _int32(bytes) == 0 ? 'false' : 'true';
      case DataType.colour:
        // One cell, R in its lowest byte (`Script Language.md:79`), written back as the
        // `0xAARRGGBB` spelling a colour literal has.
        final word = uint32FromBytes(bytes);
        final argb =
            (((word >> 24) & 0xFF) << 24) |
            ((word & 0xFF) << 16) |
            (((word >> 8) & 0xFF) << 8) |
            ((word >> 16) & 0xFF);
        return '0x${argb.toRadixString(16).toUpperCase().padLeft(8, '0')}';
      case DataType.vector:
        final cells = bytes.length ~/ 4;
        return '[${[
          for (var i = 0; i < cells; i++) scriptQ16Text(_int32(bytes, i * 4)),
        ].join(', ')}]';
      case DataType.matrix:
        final shape = _matrixShape(bytes.length, bytes);
        if (shape == null) {
          throw ScriptDocumentRefusal(
            name: ScriptDocumentFaults.noText,
            line: 0,
            message:
                'the draft holds a ${bytes.length}-byte matrix value with no row and column '
                'count, and a matrix literal is bracketed rows of the declared shape '
                '(Script Language.md:136)',
          );
        }
        final (rows, columns) = shape;
        return '[${[
          for (var row = 0; row < rows; row++)
            '[${[
              for (var column = 0; column < columns; column++)
                scriptQ16Text(_int32(bytes, 4 + (row * columns + column) * 4)),
            ].join(', ')}]',
        ].join(', ')}]';
      default:
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: 0,
          message:
              'a ${type.name} value has no literal in the language (Script Language.md:69), so this '
              'declaration cannot be written as text',
        );
    }
  }

  String _typeName(DataType type, int sizeBytes, [Uint8List? value]) {
    switch (type) {
      case DataType.number:
        return 'number';
      case DataType.integer:
        return 'index';
      case DataType.uint32:
        return 'uint32';
      case DataType.bool_:
        return 'bool';
      case DataType.colour:
        return 'colour';
      case DataType.vector:
        return 'vector<${sizeBytes ~/ 4}>';
      case DataType.matrix:
        // A matrix states its shape, and the draft's value carries it as the wire does: u16 rows,
        // u16 columns, then the numbers row-major. A value-less matrix is the wire's own default,
        // 2 x 3 (`script_file.dart`, `defaultSizeForType`); anything else states no shape and is
        // refused rather than guessed.
        final shape = _matrixShape(sizeBytes, value ?? Uint8List(0));
        if (shape == null) {
          throw ScriptDocumentRefusal(
            name: ScriptDocumentFaults.noText,
            line: 0,
            message:
                'the draft declares a $sizeBytes-byte matrix, and a matrix states its rows and '
                'columns (Script Language.md:134-136): a cell count alone does not say the shape, '
                'so the declaration cannot be written as text',
          );
        }
        return 'matrix<${shape.$1}, ${shape.$2}>';
      default:
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: 0,
          message:
              'the language states number, index, bool, colour, vector<n>, matrix<r, c> and a '
              'declared struct (Script Language.md:24-26); a ${type.name} has no spelling',
        );
    }
  }

  /// The rows and columns a draft's matrix value states, or null when it states none.
  ///
  /// A matrix value's wire form is `u16 rows | u16 columns` and then `rows x columns` Q16.16
  /// words, row-major (`script_file.dart`). A value-less matrix keeps the wire's default, 2 x 3.
  static (int, int)? _matrixShape(int sizeBytes, Uint8List bytes) {
    if (bytes.length >= 4) {
      final rows = bytes[0] | (bytes[1] << 8);
      final columns = bytes[2] | (bytes[3] << 8);
      if (rows > 0 &&
          columns > 0 &&
          bytes.length >= 4 + rows * columns * 4) {
        return (rows, columns);
      }
    }
    if (bytes.isEmpty && sizeBytes == 28) return (2, 3);
    return null;
  }

  static int _int32(Uint8List bytes, [int offset = 0]) {
    if (bytes.length < offset + 4) return 0;
    final raw = uint32FromBytes(bytes, offset);
    return raw >= 0x80000000 ? raw - 0x100000000 : raw;
  }
}

/// The flat operand list a line carries, read left to right exactly as the compiler's own
/// `_parseExpression` reads it (`script_compiler.dart`), so the text states the same tree.
class _ExpressionReader {
  _ExpressionReader(this.tokens, this.at, this.symbolText, this.symbolCompound);

  final List<ScriptSymbol> tokens;
  final int at;
  final String Function(ScriptSymbol, int) symbolText;
  final bool Function(ScriptSymbol) symbolCompound;
  int _index = 0;

  _ExpressionNode read() {
    final node = _expression();
    if (_index != tokens.length) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'symbols stand after the value the line ends with',
      );
    }
    return node;
  }

  _ExpressionNode _expression() {
    var left = _unary();
    while (_index < tokens.length && _isOperator(tokens[_index])) {
      final op = tokens[_index].value;
      _index++;
      final right = _unary();
      left = _ExpressionNode(
        op: op,
        left: left,
        right: right,
        compound: left.compound || right.compound,
      );
    }
    return left;
  }

  _ExpressionNode _unary() {
    if (_index >= tokens.length) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'the value ends early',
      );
    }
    final token = tokens[_index];
    if (_isOperator(token) && (token.value == _opSub || token.value == _opNot)) {
      _index++;
      return _ExpressionNode(op: token.value, left: _unary());
    }
    if (_isOperator(token) && token.value == _openParen) {
      _index++;
      final inner = _expression();
      if (_index >= tokens.length ||
          !_isOperator(tokens[_index]) ||
          tokens[_index].value != _closeParen) {
        throw ScriptDocumentRefusal(
          name: ScriptDocumentFaults.noText,
          line: at,
          message: 'the value has an unclosed parenthesis',
        );
      }
      _index++;
      return inner;
    }
    if (_isOperator(token)) {
      throw ScriptDocumentRefusal(
        name: ScriptDocumentFaults.noText,
        line: at,
        message: 'an operator stands where a value is expected',
      );
    }
    _index++;
    return _ExpressionNode(
      text: symbolText(token, at),
      compound: symbolCompound(token),
    );
  }

  static bool _isOperator(ScriptSymbol symbol) =>
      symbol.type == symPredefine && symbol.subtype == preMathOp;

  static const int _opSub = 1;
  static const int _opNot = 9;
  static const int _openParen = mathOpOpenParen;
  static const int _closeParen = mathOpCloseParen;
}

/// One node of the expression a line carries: a value, or an operator over its operands.
class _ExpressionNode {
  _ExpressionNode({
    this.text,
    this.op,
    this.left,
    this.right,
    this.compound = false,
  });

  final String? text;
  final int? op;
  final _ExpressionNode? left;
  final _ExpressionNode? right;

  /// Whether the value is a container: a vector or a matrix.
  final bool compound;

  /// The node as the language writes it.
  ///
  /// Every operation is parenthesised: the draft's stream is left to right and the language binds
  /// `*` above `+` (`Script Language.md:106-114`), so the grouping is stated rather than left to the
  /// reader. `(a + b) * c` and `a + (b * c)` both survive the round trip that way.
  String print() {
    final text = this.text;
    if (text != null) return text;
    return _printWith(outside: true);
  }

  /// The same text where the caller's own parentheses are the group (a header's condition).
  String printBare() {
    final text = this.text;
    if (text != null) return text;
    return _printWith(outside: false);
  }

  String _printWith({required bool outside}) {
    final op = this.op!;
    final left = this.left!.print();
    final right = this.right;
    final elementwise =
        right != null &&
        (op == _opMultiply || op == _opDivide) &&
        this.left!.compound &&
        right.compound;
    final operatorText = elementwise
        ? (op == _opMultiply ? '.*' : './')
        : _operatorText(op);
    final body = right == null
        ? '$operatorText$left'
        : '$left $operatorText ${right.print()}';
    return outside ? '($body)' : body;
  }

  static const int _opMultiply = 2;
  static const int _opDivide = 3;

  static String _operatorText(int op) => switch (op) {
    0 => '+',
    1 => '-',
    2 => '*',
    3 => '/',
    4 => throw const ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noOperator,
      line: 0,
      message:
          'the `%` operator has no spelling in the language (Script Language.md:57 states `*`, `/`, '
          '`.*` and `./`); `Modulo` is not a statement the text can carry',
    ),
    5 => throw const ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noOperator,
      line: 0,
      message:
          'the `^` operator has no spelling in the language (Script Language.md:57); `pow(a, b)` '
          'is the builtin that states it',
    ),
    6 => '&&',
    7 => '||',
    8 => throw const ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noOperator,
      line: 0,
      message: 'the xor operator has no spelling in the language (Script Language.md:51-69)',
    ),
    9 => '!',
    12 => '==',
    13 => '!=',
    14 => '<',
    15 => '<=',
    16 => '>',
    17 => '>=',
    20 || 21 || 22 || 23 => throw const ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noOperator,
      line: 0,
      message:
          'a prefix math function has no spelling in the language; a value builtin is a member call '
          '(Script Language.md:137-144)',
    ),
    _ => throw ScriptDocumentRefusal(
      name: ScriptDocumentFaults.noOperator,
      line: 0,
      message: 'the operator $op has no spelling in the language (Script Language.md:51-69)',
    ),
  };
}

int _signExtend16(int value) => (value & 0x8000) != 0 ? value - 0x10000 : value;
