/// The checks that follow parsing: names, call signatures, shapes, loops and the call graph.
///
/// Every diagnostic here is one sentence of `Docs/Services/Script Language.md` applied to the tree:
///
/// | diagnostic | the document |
/// | --- | --- |
/// | `SCRIPT_COMPILE_READ_ONLY_NAME` | `:104` an `input`'s cells are the body's to read, "a store into one is refused with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name"; `:187` the same for a constant's name |
/// | `SCRIPT_COMPILE_VECTOR_LENGTH` | `:90` "a count that disagrees with the vector's n is refused with `SCRIPT_COMPILE_VECTOR_LENGTH` and the declaration" |
/// | `SCRIPT_COMPILE_STRUCT_FIELDS` | `:90` a bracketed literal "fills ... a struct's fields in order" |
/// | `SCRIPT_COMPILE_INDEX_RANGE` | `:184` "An index at or above the vector's n is an error, and nothing is written" |
/// | `SCRIPT_COMPILE_BINDING_TYPE` | `:102` "A struct that matches in part is refused with `SCRIPT_COMPILE_BINDING_TYPE` and the declaration" |
/// | `SCRIPT_COMPILE_CALL_ARITY` | `:174-176` a signature's parameters and results are what a call and a results-assignment take |
/// | `SCRIPT_COMPILE_NO_FUNCTION` | `:189` a builtin needs no declaration, so every other call needs one |
/// | `SCRIPT_COMPILE_RETURN_COUNT` | `:176` "a body that states results carries every one of them on every path" |
/// | `SCRIPT_COMPILE_BREAK_OUTSIDE_LOOP` | `:152` "`break` leaves the innermost loop" |
/// | `SCRIPT_COMPILE_RECURSION` | `:178` "A call cycle is refused with `SCRIPT_COMPILE_RECURSION`" |
/// | `SCRIPT_COMPILE_NO_BACK_EDGE` | `:186` "A loop proven never to end, with no `yield`, `delay` or `end` in its body, is refused with `SCRIPT_COMPILE_NO_BACK_EDGE` and names the loop" |
/// | `SCRIPT_COMPILE_TRIP_COUNT` | `:186` a loop whose limit cannot be proven warns and still compiles; `:200` "A `for` whose bound the compile can read ... is proven", so a literal bound and a bound that reads a name holding a literal at compile time are both proven |
/// | `SCRIPT_COMPILE_CONDITION_TYPE` | `:146` "A condition is a `bool`" |
/// | `SCRIPT_COMPILE_STRUCT_FIELD_TYPE` | `:90` "A struct's fields are the five scalar types" |
///
/// The analysis writes the loop verdict onto the loop node ([ScriptLoopTermination]) as well as into
/// the diagnostic list, because the app shows a warning without refusing the file.
library;

import 'script_ast.dart';
import 'script_diagnostics.dart';

/// One field the device's block reports, with the type its cells hold.
///
/// `Script Language.md:102`: "A struct binds when its fields match the block's keys exactly, in
/// count, type and order".
class ScriptBlockField {
  const ScriptBlockField(this.name, this.type);

  final String name;
  final ScriptType type;
}

/// One block field the caller knows about, with the keys under it.
///
/// [field] is written the way an alias writes it (`Block.Sample`), so the analysis can give an
/// alias the compile-time view the device's own metadata states without inventing a name form.
class ScriptBlockKeys {
  const ScriptBlockKeys({required this.field, required this.fields});

  /// `Block.Field`, exactly as an alias's `:=` names it.
  final String field;

  /// The keys under that field, in the order the device holds them.
  final List<ScriptBlockField> fields;
}

/// What the checks decided: the diagnostics, and the loop verdicts already written on the tree.
class ScriptAnalysis {
  const ScriptAnalysis(this.diagnostics);

  final List<ScriptDiagnostic> diagnostics;

  List<ScriptDiagnostic> get errors => diagnostics
      .where((d) => d.severity == ScriptDiagnosticSeverity.error)
      .toList(growable: false);

  List<ScriptDiagnostic> get warnings => diagnostics
      .where((d) => d.severity == ScriptDiagnosticSeverity.warning)
      .toList(growable: false);
}

/// A callable's shape, as `Script Language.md:174-176` and the builtin table state it.
class _Signature {
  const _Signature({
    required this.parameters,
    required this.results,
    this.resultType,
    this.minimumArguments,
  });

  final int parameters;
  final int results;
  final ScriptType? resultType;

  /// The least argument count when the callable is variadic (`min`/`max` take two or more).
  final int? minimumArguments;
}

/// `Script Language.md:189-197`, the names the language predeclares.
const Map<String, _Signature> _builtins = {
  'min': _Signature(parameters: 0, results: 1, minimumArguments: 2),
  'max': _Signature(parameters: 0, results: 1, minimumArguments: 2),
  'abs': _Signature(parameters: 1, results: 1),
  'limit': _Signature(parameters: 3, results: 1),
  'select': _Signature(parameters: 3, results: 1),
  'pow': _Signature(parameters: 2, results: 1),
  'colour': _Signature(
    parameters: 4,
    results: 1,
    resultType: ScriptType.colour(),
  ),
  'time': _Signature(parameters: 0, results: 1),
  'delay': _Signature(parameters: 1, results: 0),
  'log': _Signature(parameters: 1, results: 0),
};

/// Runs the checks over [program], with [blockKeys] when the caller knows the device's blocks.
ScriptAnalysis analyseScript(
  ScriptProgram program, {
  List<ScriptBlockKeys> blockKeys = const [],
}) => _Analyzer(program, blockKeys).run();

class _Analyzer {
  _Analyzer(this._program, List<ScriptBlockKeys> blockKeys)
    : _blockKeys = {for (final keys in blockKeys) keys.field: keys};

  final ScriptProgram _program;
  final Map<String, ScriptBlockKeys> _blockKeys;
  final List<ScriptDiagnostic> _diagnostics = [];

  final Map<String, ScriptStructDecl> _structs = {};
  final Map<String, ScriptAliasDecl> _aliases = {};
  final Map<String, ScriptConstDecl> _constants = {};
  final Map<String, ScriptFunctionDecl> _functions = {};
  final List<Map<String, ScriptType>> _scopes = [];

  /// A name whose value is a literal the compile can read: a `const` whose value is a literal, or a
  /// variable declared with a literal initializer and never stored into anywhere in the program
  /// (`Script Language.md:200`: "A `for` whose bound the compile can read ... is proven").
  ///
  /// `:186`'s "a literal" is read as "known at compile time", because the document's own bounded
  /// loop example (`:199-208`) binds its limit to `index n = 4` and calls that proven.
  final Map<String, ScriptLiteral> _literalValues = {};

  /// The literal entries each scope put in place, so `_pop` can restore what a shadowed name held.
  ///
  /// A store clears an entry in this map instead of restoring it at the pop: once a name is written,
  /// no later loop may be proven from the value it held before the write.
  final List<Map<String, ScriptLiteral?>> _literalScopes = [];

  /// Every bare name a function body stores into, collected before any check runs.
  ///
  /// A function body may write a top-level name, and functions are walked in declaration order, so
  /// folding on walk order alone would prove a loop from a value another body had already changed.
  /// For a top-level name the whole program decides instead: any store from any body blocks the fold.
  /// A block-level name is left to walk order, because no other body can see it.
  final Set<String> _storedNames = {};

  int _loopDepth = 0;

  /// The result count of the function being walked, so `return` can be counted.
  int? _resultCount;

  ScriptAnalysis run() {
    // The store set first: a top-level bound is folded only when no body writes its name.
    for (final function in _program.functions) {
      for (final statement in function.body) {
        _collectStores(statement);
      }
    }
    _push();
    for (final declaration in _program.declarations) {
      switch (declaration) {
        case ScriptStructDecl struct:
          _structs[struct.name] = struct;
        case ScriptAliasDecl alias:
          _aliases[alias.name] = alias;
        case ScriptConstDecl constant:
          _constants[constant.name] = constant;
        case ScriptFunctionDecl function:
          _functions[function.name] = function;
        case ScriptVarDecl variable:
          _declare(
            variable.name,
            variable.type,
            literal: _foldedLiteral(variable, topLevel: true),
          );
      }
    }
    // The declarations' own checks, after every name is known so a struct type resolves.
    for (final declaration in _program.declarations) {
      switch (declaration) {
        case ScriptConstDecl constant:
          _checkConstant(constant);
        case ScriptVarDecl variable:
          _checkVariable(variable);
        case ScriptAliasDecl():
        case ScriptStructDecl():
        case ScriptFunctionDecl():
          break;
      }
    }
    for (final statement in _program.statements) {
      _statement(statement, topLevel: true);
    }
    for (final function in _program.functions) {
      _function(function);
    }
    _checkRecursion();
    return ScriptAnalysis(List.unmodifiable(_diagnostics));
  }

  // ---------------------------------------------------------------------------------------------
  // Scopes and types
  // ---------------------------------------------------------------------------------------------

  void _declare(String name, ScriptType type, {ScriptLiteral? literal}) {
    if (_scopes.isEmpty) _push();
    _scopes.last[name] = type;
    _setLiteral(name, literal);
  }

  /// Records [literal] as [name]'s value, or clears the entry, keeping what the scope may restore.
  void _setLiteral(String name, ScriptLiteral? literal) {
    if (_literalScopes.isEmpty) _literalScopes.add({});
    _literalScopes.last.putIfAbsent(name, () => _literalValues[name]);
    if (literal == null) {
      _literalValues.remove(name);
    } else {
      _literalValues[name] = literal;
    }
  }

  void _push() {
    _scopes.add({});
    _literalScopes.add({});
  }

  void _pop() {
    _scopes.removeLast();
    for (final entry in _literalScopes.removeLast().entries) {
      final held = entry.value;
      if (held == null) {
        _literalValues.remove(entry.key);
      } else {
        _literalValues[entry.key] = held;
      }
    }
  }

  ScriptType? _lookup(String name) {
    for (final scope in _scopes.reversed) {
      final type = scope[name];
      if (type != null) return type;
    }
    final alias = _aliases[name];
    if (alias != null) return _aliasType(alias);
    return _constants[name]?.type;
  }

  /// The compile-time view of an alias's field, when the caller's block metadata states it.
  ///
  /// An alias carries no type (`Script Language.md:92`): what a cell holds is the field's own
  /// business, and the app reads it from the Register. With the device's keys in hand the view is
  /// their count and type - one key is a scalar, several are that many number cells - and without
  /// them it is unknown, so no check may refuse on it.
  ///
  /// A KEYED alias (`@Block.Sample.1`, card t_579e5b5e) is the view of THAT key, not of the field:
  /// when the metadata states the key it is the key's own type, and when it does not (a key past
  /// the list it was given) the view is unknown, for the same reason - a check must not refuse on a
  /// type the caller did not state.
  ScriptType? _aliasType(ScriptAliasDecl alias) {
    final keys = _blockKeys[alias.field.text];
    if (keys == null || keys.fields.isEmpty) return null;
    if (alias.field.keyed) {
      final index = _aliasKeyIndex(alias.field);
      if (index == null || index < 0 || index >= keys.fields.length) return null;
      return keys.fields[index].type;
    }
    if (keys.fields.length == 1) return keys.fields.first.type;
    return ScriptType.vector(keys.fields.length);
  }

  /// The key a keyed alias writes, when the analysis can read it: the dotted number component
  /// (`.4`), or a whole-number literal a subscript wrote. Anything else is null - the compile
  /// resolves a dictionary NAME against the device, and the analysis says nothing it cannot prove.
  int? _aliasKeyIndex(ScriptFieldRef field) {
    final component = field.keyIndex;
    if (component != null) return component;
    final key = field.key;
    if (key is ScriptLiteral) {
      final number = key.number;
      if (number == null) return null;
      if (number == number.roundToDouble()) return number.toInt();
      return null;
    }
    if (key is ScriptNameRef && key.member == null) {
      final constant = _constants[key.name];
      if (constant == null) return null;
      final value = constant.value;
      if (value is ScriptLiteral) {
        final number = value.number;
        if (number == null) return null;
        if (number == number.roundToDouble()) return number.toInt();
        return null;
      }
    }
    return null;
  }

  /// The type of [expression], or null where the front end cannot tell and therefore must not
  /// refuse (`Script Language.md:184` is about a shape, not an inferred type).
  ScriptType? _typeOf(ScriptExpression expression) {
    switch (expression) {
      case ScriptLiteral literal:
        return literal.boolean != null
            ? const ScriptType.bool()
            : const ScriptType.number();
      case ScriptBracket():
        return null;
      case ScriptStructLiteral():
        // A struct literal takes its type from the declaration it fills
        // (`Script Language.md:130-132`), so the literal itself names none.
        return null;
      case ScriptNameRef name:
        final base = _lookup(name.name);
        if (name.member == null) return base;
        if (base == null || base.kind != ScriptTypeKind.named) return null;
        final struct = _structs[base.name];
        for (final field in struct?.fields ?? const <ScriptStructField>[]) {
          if (field.name == name.member) return field.type;
        }
        return null;
      case ScriptCall call:
        if (call.callee.member != null) return _memberType(call.callee.member!);
        return _signatureOf(call.callee)?.resultType;
      case ScriptIndex index:
        final target = _typeOf(index.target);
        if (target == null) return null;
        if (target.kind == ScriptTypeKind.vector ||
            target.kind == ScriptTypeKind.matrix) {
          return const ScriptType.number();
        }
        return null;
      case ScriptUnary unary:
        return unary.op == ScriptUnaryOp.not
            ? const ScriptType.bool()
            : _typeOf(unary.operand);
      case ScriptBinary binary:
        if (binary.isComparison ||
            binary.op == ScriptBinaryOp.and ||
            binary.op == ScriptBinaryOp.or) {
          return const ScriptType.bool();
        }
        final left = _typeOf(binary.left);
        if (left?.isCompound ?? false) return left;
        final right = _typeOf(binary.right);
        if (right?.isCompound ?? false) return right;
        // A `uint32` operand keeps the type through `+`, `-` and `%` (the compile refuses what
        // would leave the range); `*` and `/` below are Q16.16 and so are `number` (card
        // t_537d3062, G3).
        if ((binary.op == ScriptBinaryOp.add ||
                binary.op == ScriptBinaryOp.subtract ||
                binary.op == ScriptBinaryOp.modulo) &&
            (left?.kind == ScriptTypeKind.uint32 ||
                right?.kind == ScriptTypeKind.uint32)) {
          return const ScriptType.uint32();
        }
        if (binary.op == ScriptBinaryOp.multiply ||
            binary.op == ScriptBinaryOp.divide ||
            binary.op == ScriptBinaryOp.multiplyElementwise ||
            binary.op == ScriptBinaryOp.divideElementwise) {
          return const ScriptType.number();
        }
        // An `unknown` operand fixes nothing (card t_e3198576): a typed operand gives the
        // arithmetic its meaning, and with none the value is `unknown` - the same rule the compile
        // lowers with, so a Check that passes is a Save that compiles.
        if (left?.kind == ScriptTypeKind.unknown ||
            right?.kind == ScriptTypeKind.unknown) {
          final other = left?.kind == ScriptTypeKind.unknown ? right : left;
          if (other == null || other.kind == ScriptTypeKind.unknown) {
            return const ScriptType.unknown();
          }
        }
        // `%` on two `index` is the integer remainder of two counts, so it stays an `index`
        // (`Script.md:113`); on anything else it is the Q16.16 remainder of two number cells.
        if (binary.op == ScriptBinaryOp.modulo) {
          final right = _typeOf(binary.right);
          if (left?.kind == ScriptTypeKind.indexCell &&
              right?.kind == ScriptTypeKind.indexCell) {
            return const ScriptType.index();
          }
        }
        return const ScriptType.number();
    }
    // Unreachable for a node the switch knows; the class is open so the analyzer asks.
    return null;
  }

  /// The type a member call yields (`Script Language.md:137-144`).
  ///
  /// `v.size()`, `m.rows()` and `m.cols()` are compile-time counts, `v.sum()`, `a.dot(b)` and the
  /// three rounding members are numbers.
  ScriptType? _memberType(String member) => switch (member) {
    'size' || 'rows' || 'cols' => const ScriptType.index(),
    'sum' || 'dot' || 'floor' || 'ceil' || 'round' => const ScriptType.number(),
    _ => null,
  };

  /// Whether [name] is a declaration this program holds.
  bool _isDeclared(String name) {
    for (final scope in _scopes.reversed) {
      if (scope.containsKey(name)) return true;
    }
    return _aliases.containsKey(name) || _constants.containsKey(name);
  }

  _Signature? _signatureOf(ScriptNameRef callee) {
    if (callee.member != null) return null;
    final function = _functions[callee.name];
    if (function != null) {
      return _Signature(
        parameters: function.parameters.length,
        results: function.results.length,
        resultType: function.results.length == 1
            ? function.results.first.type
            : null,
      );
    }
    return _builtins[callee.name];
  }

  // ---------------------------------------------------------------------------------------------
  // Declarations
  // ---------------------------------------------------------------------------------------------

  void _checkConstant(ScriptConstDecl constant) {
    _checkShape(constant.type, constant.value, constant.line, constant.column);
    _expression(constant.value);
  }

  void _checkVariable(ScriptVarDecl variable) {
    final initializer = variable.initializer;
    if (initializer != null) {
      _checkShape(variable.type, initializer, variable.line, variable.column);
      _expression(initializer);
    }
  }

  void _function(ScriptFunctionDecl function) {
    _push();
    for (final parameter in function.parameters) {
      _declare(parameter.name, parameter.type);
    }
    final outerResults = _resultCount;
    _resultCount = function.results.length;
    for (final statement in function.body) {
      _statement(statement);
    }
    _resultCount = outerResults;
    _pop();
  }

  // ---------------------------------------------------------------------------------------------
  // Statements
  // ---------------------------------------------------------------------------------------------

  void _statement(ScriptStatement statement, {bool topLevel = false}) {
    switch (statement) {
      case ScriptVarDecl variable:
        _checkVariable(variable);
        _declare(
          variable.name,
          variable.type,
          literal: _foldedLiteral(variable, topLevel: topLevel),
        );
      case ScriptAssign assignment:
        _checkStore(assignment.target);
        _invalidate(assignment.target);
        final targetType = _lvalueType(assignment.target);
        if (targetType != null) {
          _checkShape(
            targetType,
            assignment.value,
            assignment.line,
            assignment.column,
          );
        }
        _expression(assignment.value);
      case ScriptResultAssign assignment:
        _checkResults(assignment);
        _expression(assignment.call);
        for (final target in assignment.targets) {
          if (target is ScriptLvalue) _invalidate(target);
        }
      case ScriptCallStmt call:
        _expression(call.call);
      case ScriptFieldStore store:
        _checkUnknownFieldStore(store);
        _expression(store.value);
      case ScriptRenderWordStore store:
        // A render word holds `unknown`: any one cell's word goes in unchanged, so there is no
        // unknown-into-typed check to make (`Script Language.md`, "Types").
        _expression(store.value);
      case ScriptIf branch:
        for (final arm in branch.branches) {
          _condition(arm.condition);
          _push();
          for (final inner in arm.body) {
            _statement(inner);
          }
          _pop();
        }
        final elseBody = branch.elseBody;
        if (elseBody != null) {
          _push();
          for (final inner in elseBody) {
            _statement(inner);
          }
          _pop();
        }
      case ScriptWhile loop:
        _condition(loop.condition);
        _push();
        _loopDepth++;
        for (final inner in loop.body) {
          _statement(inner);
        }
        _loopDepth--;
        _pop();
        loop.termination = _whileTermination(loop);
      case ScriptForIndex loop:
        _push();
        _declare(loop.counter, const ScriptType.index());
        _expression(loop.start);
        _condition(loop.condition);
        _checkStore(loop.stepTarget);
        _expression(loop.stepValue);
        _loopDepth++;
        for (final inner in loop.body) {
          _statement(inner);
        }
        _loopDepth--;
        _pop();
        loop.termination = _forIndexTermination(loop);
      case ScriptForSelector loop:
        _push();
        _declare(loop.element, loop.elementType);
        _declare(loop.index, const ScriptType.index());
        _expression(loop.source);
        _loopDepth++;
        for (final inner in loop.body) {
          _statement(inner);
        }
        _loopDepth--;
        _pop();
        loop.termination = _selectorTermination(loop);
      case ScriptBreak broken:
        if (_loopDepth == 0) {
          _error(
            ScriptDiagnostics.breakOutsideLoop,
            broken.line,
            broken.column,
            '`break` leaves the innermost loop, and this `break` is outside one '
            '(Script Language.md:152)',
          );
        }
      case ScriptSwitch selection:
        _switch(selection);
      case ScriptReturn returned:
        final expected = _resultCount ?? 0;
        if (returned.values.length != expected) {
          _error(
            ScriptDiagnostics.returnCount,
            returned.line,
            returned.column,
            'this `return` carries ${returned.values.length} value(s), but the function states '
            '$expected result(s): a body carries every result on every path '
            '(Script Language.md:176)',
          );
        }
        for (final value in returned.values) {
          _expression(value);
        }
      case ScriptYield():
      case ScriptEnd():
        break;
    }
  }

  /// `Script Language.md:187`: a constant is read-only. An alias is the field itself, so whether a
  /// store into it may land is the field's own flag, which only the compile - holding the device's
  /// metadata - can refuse (`SCRIPT_COMPILE_READ_ONLY_NAME`).
  void _checkStore(ScriptLvalue target) {
    final name = target.name.name;
    if (_constants.containsKey(name)) {
      _error(
        ScriptDiagnostics.readOnlyName,
        target.line,
        target.column,
        '`$name` is a constant, so a store to it is refused with '
        '`SCRIPT_COMPILE_READ_ONLY_NAME` (Script Language.md:187)',
      );
      return;
    }
    final declared = _typeOf(target.name);
    final index = target.index;
    if (target.secondIndex != null) {
      if (declared == null || declared.kind != ScriptTypeKind.matrix) {
        _error(
          ScriptDiagnostics.subscriptShape,
          target.line,
          target.column,
          'a second subscript names a matrix column, and `$name` is '
          '${declared == null ? 'no matrix' : '`${declared.text}`'} (Script Language.md:134)',
        );
        return;
      }
      final rows = declared.matrixRows ?? 0;
      final columns = declared.matrixColumns ?? 0;
      if (index! < 0 || index >= rows) {
        _error(
          ScriptDiagnostics.indexRange,
          target.line,
          target.column,
          'the row $index is outside `${declared.text}` (Script Language.md:184,134)',
        );
      }
      if (target.secondIndex! < 0 || target.secondIndex! >= columns) {
        _error(
          ScriptDiagnostics.indexRange,
          target.line,
          target.column,
          'the column ${target.secondIndexSource} is outside `${declared.text}` '
          '(Script Language.md:184,134)',
        );
      }
      return;
    }
    if (declared == null || index == null) return;
    if (declared.kind == ScriptTypeKind.matrix) {
      _error(
        ScriptDiagnostics.subscriptShape,
        target.line,
        target.column,
        '`${declared.text}` takes a row and a column, `m[1, 0] = 3` (Script Language.md:134), and '
        'this store names one index',
      );
      return;
    }
    if (declared.kind == ScriptTypeKind.vector) {
      final length = declared.vectorLength ?? 0;
      if (index < 0 || index >= length) {
        _error(
          ScriptDiagnostics.indexRange,
          target.line,
          target.column,
          'the subscript $index is outside `vector<$length>`: an index at or above n is an error, '
          'and nothing is written (Script Language.md:184)',
        );
      }
    }
  }

  ScriptType? _lvalueType(ScriptLvalue target) {
    final base = _lookup(target.name.name);
    if (base == null) return null;
    final member = target.name.member;
    if (member == null) return target.index == null ? base : _elementOf(base);
    if (base.kind != ScriptTypeKind.named) return null;
    final struct = _structs[base.name];
    for (final field in struct?.fields ?? const <ScriptStructField>[]) {
      if (field.name == member) {
        return target.index == null ? field.type : _elementOf(field.type);
      }
    }
    return null;
  }

  ScriptType? _elementOf(ScriptType type) => type.isCompound
      ? const ScriptType.number()
      : null;

  /// `Script Language.md:174-176`: a results-assignment takes one target per result.
  void _checkResults(ScriptResultAssign assignment) {
    final signature = _signatureOf(assignment.call.callee);
    if (signature == null) return;
    if (signature.results != assignment.targets.length) {
      _error(
        ScriptDiagnostics.callArity,
        assignment.line,
        assignment.column,
        '`${assignment.call.callee.text}` states ${signature.results} result(s), but this takes '
        '${assignment.targets.length}: a `-` in a position drops a result while keeping the count '
        '(Script Language.md:180)',
      );
    }
  }

  /// `switch` (`Script Language.md:153-168`): the selector is a scalar, no case value is written
  /// twice, at most one `default` is written, and every arm's body is walked in its own scope. A
  /// case's body ends at the next case, so nothing falls through.
  void _switch(ScriptSwitch selection) {
    _expression(selection.selector);
    final selector = _typeOf(selection.selector);
    if (selector != null && !selector.isScalar) {
      _error(
        ScriptDiagnostics.switchSelector,
        selection.line,
        selection.column,
        'the selector is `${selector.text}`, and a `switch` takes a scalar: a case compares one '
        'value (Script Language.md:154)',
      );
    }
    final seen = <String>{};
    var sawDefault = false;
    for (final arm in selection.cases) {
      final value = arm.value;
      if (value == null) {
        if (sawDefault) {
          _error(
            ScriptDiagnostics.caseDuplicate,
            arm.line,
            arm.column,
            'a second `default` could never run: at most one is written '
            '(Script Language.md:166)',
          );
        }
        sawDefault = true;
      } else {
        _expression(value);
        final key = value is ScriptLiteral
            ? (value.boolean != null
                  ? 'bool:${value.boolean}'
                  : 'number:${_q16Of(value.number)}')
            : 'value:${value.line}';
        if (!seen.add(key)) {
          _error(
            ScriptDiagnostics.caseDuplicate,
            arm.line,
            arm.column,
            'this case value is written twice, so the second could never run '
            '(Script Language.md:166)',
          );
        }
      }
      _push();
      for (final inner in arm.body) {
        _statement(inner);
      }
      _pop();
    }
  }

  /// A literal's Q16.16 word, so `0` and `0.0` count as one case value.
  static int? _q16Of(num? value) {
    if (value == null) return null;
    return (value * 65536).round();
  }

  void _condition(ScriptExpression condition) {
    _expression(condition);
    final type = _typeOf(condition);
    if (type == null) return;
    if (type.kind != ScriptTypeKind.bool) {
      _error(
        ScriptDiagnostics.conditionType,
        condition.line,
        condition.column,
        'a condition is a `bool`, and this one is `${type.text}` (Script Language.md:146)',
      );
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Expressions
  // ---------------------------------------------------------------------------------------------

  void _expression(ScriptExpression expression) {
    switch (expression) {
      case ScriptLiteral():
      case ScriptNameRef():
        break;
      case ScriptBracket bracket:
        for (final element in bracket.elements) {
          _expression(element);
        }
      case ScriptStructLiteral literal:
        for (final field in literal.fields) {
          _expression(field.value);
        }
      case ScriptUnary unary:
        _expression(unary.operand);
      case ScriptBinary binary:
        _expression(binary.left);
        _expression(binary.right);
        _checkElementwise(binary);
        _checkUint32(binary);
      case ScriptIndex index:
        _expression(index.target);
        final type = _typeOf(index.target);
        if (type != null && type.kind == ScriptTypeKind.vector) {
          if (index.secondIndex != null) {
            _error(
              ScriptDiagnostics.subscriptShape,
              index.line,
              index.column,
              '`${type.text}` takes one subscript, and this one names a row and '
              'a column: a matrix is `matrix<r, c>` (Script Language.md:26,134)',
            );
            break;
          }
          final length = type.vectorLength ?? 0;
          if (index.index < 0 || index.index >= length) {
            _error(
              ScriptDiagnostics.indexRange,
              index.line,
              index.column,
              'the subscript ${index.indexSource} is outside `vector<$length>`: an index at or '
              'above n is an error, and nothing is written (Script Language.md:184)',
            );
          }
        } else if (type != null && type.kind == ScriptTypeKind.matrix) {
          if (index.secondIndex == null) {
            _error(
              ScriptDiagnostics.subscriptShape,
              index.line,
              index.column,
              '`${type.text}` takes a row and a column, `m[1, 0]` (Script Language.md:134), and '
              'this subscript names one index',
            );
            break;
          }
          final rows = type.matrixRows ?? 0;
          final columns = type.matrixColumns ?? 0;
          if (index.index < 0 || index.index >= rows) {
            _error(
              ScriptDiagnostics.indexRange,
              index.line,
              index.column,
              'the row ${index.indexSource} is outside `${type.text}` (Script Language.md:184,134)',
            );
          }
          if (index.secondIndex! < 0 || index.secondIndex! >= columns) {
            _error(
              ScriptDiagnostics.indexRange,
              index.line,
              index.column,
              'the column ${index.secondIndexSource} is outside `${type.text}` '
              '(Script Language.md:184,134)',
            );
          }
        }
      case ScriptCall call:
        _checkCall(call);
        for (final argument in call.arguments) {
          _expression(argument);
        }
    }
  }

  /// Whether two written types are the same affine shape: `matrix<r, r+1>`, the r rows and the
  /// last column the translation. Two of them multiply into one of the same shape, which is what
  /// makes `*` a product there rather than the refused product of two vectors.
  static bool _isAffineProduct(ScriptType left, ScriptType right) {
    if (left.kind != ScriptTypeKind.matrix ||
        right.kind != ScriptTypeKind.matrix) {
      return false;
    }
    final rows = left.matrixRows ?? 0;
    final columns = left.matrixColumns ?? 0;
    return rows > 0 &&
        rows + 1 == columns &&
        right.matrixRows == rows &&
        right.matrixColumns == columns;
  }

  /// `Script Language.md:124-128`: `.*`/`./` are element by element on two operands of one shape,
  /// and `*`/`/` between two compounds are refused because the product of two vectors is no vector.
  void _checkElementwise(ScriptBinary binary) {
    final left = _typeOf(binary.left);
    final right = _typeOf(binary.right);
    if (binary.op == ScriptBinaryOp.modulo) {
      // `%` is a remainder of two cells, so a compound operand has no meaning here: the operand is
      // one value or the expression is refused.
      if ((left?.isCompound ?? false) || (right?.isCompound ?? false)) {
        _error(
          ScriptDiagnostics.compoundProduct,
          binary.line,
          binary.column,
          '`%` takes two single values, and this one names '
          '${left?.isCompound ?? false ? left!.text : right!.text}: a remainder is taken of two '
          'cells, never of a container',
        );
      }
      return;
    }
    if (binary.op == ScriptBinaryOp.multiply ||
        binary.op == ScriptBinaryOp.divide) {
      if (left != null &&
          right != null &&
          left.isCompound &&
          right.isCompound) {
        // A transform is a matrix: the product of two `matrix<r, r+1>` is the affine
        // composition, which is one matrix again, so `*` means it there (`Script Language.md`
        // "Matrix"). Everything else stays the refusal, because the product of two vectors is no
        // vector.
        if (binary.op == ScriptBinaryOp.multiply &&
            _isAffineProduct(left, right)) {
          return;
        }
        _error(
          ScriptDiagnostics.compoundProduct,
          binary.line,
          binary.column,
          '`${binary.opText}` between `${left.text}` and `${right.text}` is refused, because the '
          'product of two vectors is no vector; `.*` and `./` are the element-by-element pair '
          '(Script Language.md:126)',
        );
      }
      return;
    }
    if (!binary.isElementwise) return;
    if (left == null || right == null) return;
    if (!left.isCompound || !right.isCompound || left != right) {
      _error(
        ScriptDiagnostics.elementwiseShape,
        binary.line,
        binary.column,
        '`${binary.opText}` acts on two operands of one shape - two `vector<n>` of one n, or two '
        '`matrix<r, c>` of one r and one c - and this pair is `${left.text}` and `${right.text}` '
        '(Script Language.md:124)',
      );
    }
  }

  /// `uint32` is its own representation (card t_537d3062, G3): this pass refuses the same mixes
  /// and operators the compile refuses, so a Check that passes is a Save that compiles. A literal
  /// operand is untyped - it takes the site's type - so only a typed operand can mix.
  void _checkUint32(ScriptBinary binary) {
    final left = _operandType(binary.left);
    final right = _operandType(binary.right);
    if (left?.kind != ScriptTypeKind.uint32 &&
        right?.kind != ScriptTypeKind.uint32) {
      return;
    }
    final other = left?.kind == ScriptTypeKind.uint32 ? right : left;
    if (other != null && other.kind != ScriptTypeKind.uint32) {
      _error(
        ScriptDiagnostics.uint32Mix,
        binary.line,
        binary.column,
        '`${binary.opText}` mixes `uint32` with `${other.text}`: a `uint32` cell holds a raw '
        '32-bit unsigned word and a `${other.text}` holds its own representation, and no '
        'expression converts between them (`IntToNumber`/`NumberToInt` would change the value). '
        'Both operands must be `uint32` (card t_537d3062)',
      );
      return;
    }
    switch (binary.op) {
      // `+` and `-` are the arithmetic a `uint32` has: the VM computes them in 32-bit twos
      // complement (`ScriptInterp.h:441-442`), which is unsigned add/subtract modulo 2^32, so
      // the result is the type's own value - no check is needed.
      case ScriptBinaryOp.add:
      case ScriptBinaryOp.subtract:
      case ScriptBinaryOp.equal:
      case ScriptBinaryOp.notEqual:
        break;
      case ScriptBinaryOp.modulo:
        _error(
          ScriptDiagnostics.uint32Range,
          binary.line,
          binary.column,
          '`%` between `uint32` values is refused: `Modulo` is the SIGNED 32-bit remainder of '
          'the two cells, so above 2147483647 it is not the unsigned remainder - a `uint32` '
          'holding 3000000001 stores 0xFFFFFFFB (-5) for `% 10` and -6 for `% 7`, with no '
          'fault. `+` and `-` are the arithmetic a `uint32` has (card t_537d3062)',
        );
      case ScriptBinaryOp.less:
      case ScriptBinaryOp.lessEqual:
      case ScriptBinaryOp.greater:
      case ScriptBinaryOp.greaterEqual:
        _error(
          ScriptDiagnostics.uint32Range,
          binary.line,
          binary.column,
          '`${binary.opText}` between `uint32` values is refused: the VM orders cells with a '
          'signed 32-bit comparison, so a value at or above 2147483648 reads as negative. `==` '
          'and `!=` compare the raw words and are exact over 0..4294967295 '
          '(card t_537d3062)',
        );
      case ScriptBinaryOp.multiply:
      case ScriptBinaryOp.divide:
        _error(
          ScriptDiagnostics.uint32Mix,
          binary.line,
          binary.column,
          '`${binary.opText}` between `uint32` values is refused: `Multiply` and `Divide` are '
          'Q16.16, so they would reinterpret the raw 32-bit word. `+` and `-` are the arithmetic '
          'a `uint32` has (card t_537d3062)',
        );
      default:
        break;
    }
  }

  /// The type an expression's VALUE already carries, or null for a literal (which takes the
  /// site's type).
  ScriptType? _operandType(ScriptExpression expression) {
    if (expression is ScriptLiteral) return null;
    if (expression is ScriptUnary && expression.op == ScriptUnaryOp.negate) {
      return _operandType(expression.operand);
    }
    return _typeOf(expression);
  }

  /// A `uint32` site's literal must be a whole value in 0..4294967295 (card t_537d3062, G3).
  void _checkUint32Literal(ScriptExpression value, int line, int column) {
    num? number;
    if (value is ScriptLiteral) {
      number = value.number;
    } else if (value is ScriptUnary && value.op == ScriptUnaryOp.negate) {
      final operand = value.operand;
      if (operand is ScriptLiteral) {
        final inner = operand.number;
        number = inner == null ? null : -inner;
      }
    }
    if (number == null) return;
    if (number < 0 || number != number.truncateToDouble() || number > 0xFFFFFFFF) {
      _error(
        ScriptDiagnostics.uint32Range,
        line,
        column,
        'the literal ${value is ScriptLiteral ? value.source : '$number'} is not a value a '
        '`uint32` cell holds: a `uint32` is a whole 32-bit unsigned value, 0 to 4294967295, and '
        'this one would have to ${number < 0 ? 'wrap below zero' : number != number.truncateToDouble() ? 'round' : 'wrap past the top'} '
        '(card t_537d3062)',
      );
    }
  }

  void _checkCall(ScriptCall call) {
    final callee = call.callee;
    if (callee.member != null) {
      _checkMemberCall(call);
      return;
    }
    final signature = _signatureOf(callee);
    if (signature == null) {
      _error(
        ScriptDiagnostics.noFunction,
        callee.line,
        callee.column,
        '`${callee.name}` is neither a declared function nor a builtin: a builtin needs no '
        'declaration, so every other call needs one (Script Language.md:189)',
      );
      return;
    }
    final minimum = signature.minimumArguments;
    final wrong = minimum != null
        ? call.arguments.length < minimum
        : call.arguments.length != signature.parameters;
    if (wrong) {
      final expects = minimum != null
          ? 'at least $minimum'
          : '${signature.parameters}';
      _error(
        ScriptDiagnostics.callArity,
        callee.line,
        callee.column,
        '`${callee.text}` takes $expects argument(s), and this call passes '
        '${call.arguments.length} (Script Language.md:174-194)',
      );
    }
    // `Script Language.md:178`: "a struct argument fills the parameters a field at a time in field
    // order", so a literal in an argument position is read against the parameter it fills, exactly
    // as a declaration's initializer is (`:129-132`). A literal that names a field the struct does
    // not have, or leaves one out, is refused here rather than reaching the lowering.
    final declaration = _functions[callee.name];
    if (declaration == null) return;
    for (
      var at = 0;
      at < call.arguments.length && at < declaration.parameters.length;
      at++
    ) {
      final argument = call.arguments[at];
      if (argument is ScriptStructLiteral) {
        _checkShape(
          declaration.parameters[at].type,
          argument,
          argument.line,
          argument.column,
        );
      }
    }
  }

  /// `Script Language.md:137-144`: every builtin that acts on a value hangs off the value it acts
  /// on, and "a name that is no member is refused where it stands, because the list above is the
  /// whole of them".
  void _checkMemberCall(ScriptCall call) {
    final callee = call.callee;
    final member = callee.member!;
    if (!_isDeclared(callee.name)) {
      _error(
        ScriptDiagnostics.noFunction,
        callee.line,
        callee.column,
        '`${callee.name}` is not declared, and a member call takes the value to its left as its '
        'subject (Script Language.md:144)',
      );
      return;
    }
    const members = {'size', 'sum', 'dot', 'rows', 'cols', 'floor', 'ceil', 'round'};
    if (!members.contains(member)) {
      _error(
        ScriptDiagnostics.noMember,
        callee.line,
        callee.column,
        '`$member` is no member: `size`, `sum`, `dot`, `rows`, `cols`, `floor`, `ceil` and '
        '`round` are the whole of them (Script Language.md:139-144)',
      );
      return;
    }
    final arity = member == 'dot' ? 1 : 0;
    if (call.arguments.length != arity) {
      _error(
        ScriptDiagnostics.callArity,
        callee.line,
        callee.column,
        '`${callee.text}` takes $arity argument(s), and this call passes '
        '${call.arguments.length} (Script Language.md:139-144)',
      );
    }
    final required = switch (member) {
      'size' || 'sum' || 'dot' => ScriptTypeKind.vector,
      'rows' || 'cols' => ScriptTypeKind.matrix,
      _ => ScriptTypeKind.number,
    };
    final subject = _typeOf(
      ScriptNameRef(callee.line, callee.column, callee.name),
    );
    if (subject != null && subject.kind != required) {
      final what = switch (required) {
        ScriptTypeKind.vector => 'a vector',
        ScriptTypeKind.matrix => 'a matrix',
        _ => 'a number',
      };
      _error(
        ScriptDiagnostics.memberSubject,
        callee.line,
        callee.column,
        '`$member` acts on $what, and `${callee.name}` is `${subject.text}` '
        '(Script Language.md:139-144)',
      );
      return;
    }
    if (member == 'dot' && call.arguments.length == 1) {
      final argument = call.arguments.first;
      final argumentType = _typeOf(argument);
      if (subject != null && argumentType != null) {
        if (argumentType.kind != ScriptTypeKind.vector ||
            argumentType.vectorLength != subject.vectorLength) {
          _error(
            ScriptDiagnostics.dotShape,
            argument.line,
            argument.column,
            '`dot` takes a `vector<n>` of the subject\'s own n, and this pair is '
            '`${subject.text}` and `${argumentType.text}` (Script Language.md:141)',
          );
        }
      }
    }
  }

  /// A store into a field of KNOWN type cannot take a value whose type is not known (card
  /// t_e3198576): `@Block.Number = p` would read a raw word as a `number`, which is the
  /// conversion the type says is not known. A field the caller's metadata does not state, or one
  /// of several cells, is left to the compile - the analysis refuses only what it can prove.
  void _checkUnknownFieldStore(ScriptFieldStore store) {
    final keys = _blockKeys[store.field.text];
    if (keys == null || keys.fields.length != 1) return;
    final type = keys.fields.first.type;
    if (type.kind == ScriptTypeKind.unknown) return;
    if (_typeOf(store.value)?.kind != ScriptTypeKind.unknown) return;
    _error(
      ScriptDiagnostics.unknownAssign,
      store.value.line,
      store.value.column,
      'the value is `unknown` and ${store.field.atText} holds `${type.text}`: an `unknown` cell is '
      'a raw 32-bit word whose meaning is not stated, and the language has no conversion from it - '
      'write the value as a `${type.text}` (Script Language.md "Types", card t_e3198576)',
    );
  }

  /// `Script Language.md:90`: a bracketed literal fills a vector's elements or a struct's fields,
  /// and its count must agree with the declaration.
  void _checkShape(
    ScriptType declared,
    ScriptExpression value,
    int line,
    int column,
  ) {
    if (declared.kind == ScriptTypeKind.uint32) {
      _checkUint32Literal(value, line, column);
      return;
    }
    if (declared.kind == ScriptTypeKind.unknown) {
      _checkUnknownLiteral(value, line, column);
      return;
    }
    // A value whose own type is not known cannot become one of a declared type: the language has
    // no conversion from `unknown`, so the store is refused by kind rather than guessed
    // (card t_e3198576).
    if (_typeOf(value)?.kind == ScriptTypeKind.unknown) {
      _error(
        ScriptDiagnostics.unknownAssign,
        line,
        column,
        'the value is `unknown` and `${declared.text}` is declared here: an `unknown` cell is a '
        'raw 32-bit word whose meaning is not stated, and the language has no conversion from it - '
        'write the value as a `${declared.text}`, or declare the destination `unknown` '
        '(Script Language.md "Types", card t_e3198576)',
      );
      return;
    }
    if (value is ScriptStructLiteral) {
      if (declared.kind != ScriptTypeKind.named) {
        _error(
          ScriptDiagnostics.structFields,
          line,
          column,
          'braces fill a struct\'s fields by name, and `${declared.text}` is no struct '
          '(Script Language.md:130-132)',
        );
        return;
      }
      final struct = _structs[declared.name];
      if (struct == null) return;
      final written = <String>{};
      for (final field in value.fields) {
        if (!struct.fields.any((candidate) => candidate.name == field.name)) {
          _error(
            ScriptDiagnostics.structFields,
            field.line,
            field.column,
            '`${declared.text}` has no field `${field.name}`, so the literal names one the struct '
            'does not have (Script Language.md:132)',
          );
        }
        if (!written.add(field.name)) {
          _error(
            ScriptDiagnostics.structFields,
            field.line,
            field.column,
            'the literal names `${field.name}` twice, and every field of the struct is named once '
            '(Script Language.md:130)',
          );
        }
      }
      for (final field in struct.fields) {
        if (!written.contains(field.name)) {
          _error(
            ScriptDiagnostics.structFields,
            line,
            column,
            '`${declared.text}` states ${struct.fields.length} field(s) and this literal leaves '
            'out `${field.name}`: every field of the struct is named in it '
            '(Script Language.md:130,132)',
          );
        }
      }
      return;
    }
    if (value is! ScriptBracket) return;
    switch (declared.kind) {
      case ScriptTypeKind.vector:
        final length = declared.vectorLength ?? 0;
        if (value.elements.length != length) {
          _error(
            ScriptDiagnostics.vectorLength,
            line,
            column,
            '`${declared.text}` holds $length element(s), and this literal writes '
            '${value.elements.length} (Script Language.md:90)',
          );
        }
      case ScriptTypeKind.matrix:
        final rows = declared.matrixRows ?? 0;
        final columns = declared.matrixColumns ?? 0;
        if (value.elements.length != rows) {
          _error(
            ScriptDiagnostics.vectorLength,
            line,
            column,
            '`${declared.text}` holds $rows row(s), and this literal writes '
            '${value.elements.length} (Script Language.md:90,136)',
          );
          return;
        }
        for (final row in value.elements) {
          if (row is! ScriptBracket) {
            _error(
              ScriptDiagnostics.vectorLength,
              row.line,
              row.column,
              'a `${declared.text}` literal is bracketed rows, `[[1, 2, 3], [4, 5, 6]]`, and this '
              'row is no bracketed list (Script Language.md:136)',
            );
            continue;
          }
          if (row.elements.length != columns) {
            _error(
              ScriptDiagnostics.vectorLength,
              row.line,
              row.column,
              '`${declared.text}` holds $columns column(s) per row, and this row writes '
              '${row.elements.length} (Script Language.md:90,136)',
            );
          }
        }
      case ScriptTypeKind.named:
        final struct = _structs[declared.name];
        if (struct == null) return;
        if (value.elements.length != struct.fields.length) {
          _error(
            ScriptDiagnostics.structFields,
            line,
            column,
            '`${declared.text}` holds ${struct.fields.length} field(s) and this literal writes '
            '${value.elements.length}: a bracketed literal fills the fields in order '
            '(Script Language.md:90)',
          );
        }
      case ScriptTypeKind.number:
      case ScriptTypeKind.indexCell:
      case ScriptTypeKind.bool:
      case ScriptTypeKind.colour:
      case ScriptTypeKind.uint32:
      case ScriptTypeKind.unknown:
        break;
    }
  }

  /// An `unknown` place is one raw 32-bit cell, so a literal filling it must be a whole value the
  /// cell can hold (card t_e3198576): the compile refuses a fraction or a value outside those bits
  /// rather than round or wrap, and Check refuses the same so it never passes what Save rejects.
  void _checkUnknownLiteral(ScriptExpression value, int line, int column) {
    final literal =
        value is ScriptUnary && value.op == ScriptUnaryOp.negate
        ? value.operand
        : value;
    if (literal is ScriptBracket) {
      _error(
        ScriptDiagnostics.unknownLiteral,
        line,
        column,
        'an `unknown` is ONE cell that holds a raw 32-bit word, and this literal writes '
        '${literal.elements.length} element(s): a shape is declared as `vector<n>` '
        '(Script Language.md "Types", card t_e3198576)',
      );
      return;
    }
    if (literal is ScriptStructLiteral) {
      _error(
        ScriptDiagnostics.unknownLiteral,
        line,
        column,
        'an `unknown` is ONE cell that holds a raw 32-bit word, and braces fill a struct\'s fields '
        '(Script Language.md "Types", card t_e3198576)',
      );
      return;
    }
    if (literal is! ScriptLiteral) return;
    final number = literal.number;
    if (number == null) return;
    if (number != number.truncateToDouble() ||
        number < -0x80000000 ||
        number > 0xFFFFFFFF) {
      _error(
        ScriptDiagnostics.unknownLiteral,
        line,
        column,
        'the literal ${literal.source} is no raw 32-bit cell: an `unknown` holds a whole value in '
        '-2147483648 to 4294967295, and rounding or wrapping it would be the conversion the type '
        'says is not known (Script Language.md "Types", card t_e3198576)',
      );
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Loops (`Script Language.md:186`)
  // ---------------------------------------------------------------------------------------------

  ScriptLoopTermination _whileTermination(ScriptWhile loop) {
    if (_isTrueLiteral(loop.condition)) {
      if (!_hasPassEnder(loop.body)) {
        _error(
          ScriptDiagnostics.noBackEdge,
          loop.line,
          loop.column,
          'the `while (true)` on line ${loop.line} is proven never to end, and its body holds no '
          '`yield`, `delay` or `end`, so no pass can end (Script Language.md:186)',
        );
      }
      return ScriptLoopTermination.neverEnds;
    }
    if (_isFalseLiteral(loop.condition)) return ScriptLoopTermination.proven;
    _warnUnproven(loop.line, loop.column, 'the `while` on line ${loop.line}');
    return ScriptLoopTermination.undecidable;
  }

  ScriptLoopTermination _forIndexTermination(ScriptForIndex loop) {
    if (_isTrueLiteral(loop.condition)) {
      if (!_hasPassEnder(loop.body)) {
        _error(
          ScriptDiagnostics.noBackEdge,
          loop.line,
          loop.column,
          'the `for` on line ${loop.line} is proven never to end, and its body holds no `yield`, '
          '`delay` or `end`, so no pass can end (Script Language.md:186)',
        );
      }
      return ScriptLoopTermination.neverEnds;
    }
    final condition = loop.condition;
    if (condition is ScriptBinary &&
        condition.isComparison &&
        _isReadableBound(condition.right)) {
      return ScriptLoopTermination.proven;
    }
    _warnUnproven(loop.line, loop.column, 'the `for` on line ${loop.line}');
    return ScriptLoopTermination.undecidable;
  }

  /// `Script Language.md:200`: "A `for` whose bound the compile can read ... is proven."
  ///
  /// A literal is readable, and so is a name the compile can read through: a `const` whose value is
  /// a literal, or a variable whose declaration wrote a literal and whose value no store has changed
  /// ([:119](`Script Language.md:186`) states the same rule as "bound is a literal"; the document's
  /// own bounded-loop example at `:199-208` gives that `for` a bound read from `index n = 4` and
  /// calls it proven, so "literal" here is the value, not the spelling).
  ///
  /// A name resolves the way [`_lookup`] resolves it - scope first, then a binding, then a `const` -
  /// so a name a scope holds is never read through to a `const` of the same name: the shadowed
  /// `const`'s literal is not the value the loop sees.
  bool _isReadableBound(ScriptExpression expression) {
    switch (expression) {
      case ScriptLiteral():
        return true;
      case ScriptNameRef name:
        if (name.member != null) return false;
        if (_literalValues.containsKey(name.name)) return true;
        // The name resolves the way [_lookup] resolves it: scope first, then a binding, then a
        // `const`. A name a scope holds is that scope's value, so a `const` of the same name is
        // shadowed and the compile may not read through to its literal - only the declaration's
        // own literal is readable. The document does not define shadowing, so this is the
        // conservative reading of `Script Language.md:200`.
        if (_holdsName(name.name) || _aliases.containsKey(name.name)) return false;
        return _constants[name.name]?.value is ScriptLiteral;
      default:
        return false;
    }
  }

  /// Whether a scope the walk is inside holds [name]; [`_lookup`] resolves such a name first.
  bool _holdsName(String name) {
    for (final scope in _scopes.reversed) {
      if (scope.containsKey(name)) return true;
    }
    return false;
  }

  /// The literal a variable's own declaration writes, when a loop bound may read it.
  ///
  /// A top-level name is checked against every function body's stores, because a body may run after
  /// the declaration and before the loop; a block-level name cannot be reached by another body, so
  /// walk order decides through [_invalidate].
  ScriptLiteral? _foldedLiteral(ScriptVarDecl variable, {required bool topLevel}) {
    if (topLevel && _storedNames.contains(variable.name)) return null;
    final initializer = variable.initializer;
    return initializer is ScriptLiteral ? initializer : null;
  }

  /// Forgets a name's literal once a store writes it: no loop after the store reads the old value.
  void _invalidate(ScriptLvalue target) {
    if (target.name.member != null || target.index != null) return;
    _literalValues.remove(target.name.name);
  }

  /// Collects the names [statement] stores into, for the top-level fold check.
  void _collectStores(ScriptStatement statement) {
    switch (statement) {
      case ScriptAssign assignment:
        _storeName(assignment.target);
      case ScriptResultAssign assignment:
        for (final target in assignment.targets) {
          if (target is ScriptLvalue) _storeName(target);
        }
      case ScriptCallStmt():
        break;
      case ScriptIf branch:
        for (final arm in branch.branches) {
          for (final inner in arm.body) {
            _collectStores(inner);
          }
        }
        for (final inner in branch.elseBody ?? const <ScriptStatement>[]) {
          _collectStores(inner);
        }
      case ScriptWhile loop:
        for (final inner in loop.body) {
          _collectStores(inner);
        }
      case ScriptForIndex loop:
        _storeName(loop.stepTarget);
        for (final inner in loop.body) {
          _collectStores(inner);
        }
      case ScriptForSelector loop:
        for (final inner in loop.body) {
          _collectStores(inner);
        }
      case ScriptVarDecl():
        // A declaration is not a store: a body's own local shares a name with nothing outside it.
        break;
      case ScriptReturn():
      case ScriptYield():
      case ScriptEnd():
      case ScriptBreak():
        break;
    }
  }

  void _storeName(ScriptLvalue target) {
    if (target.name.member != null || target.index != null) return;
    _storedNames.add(target.name.name);
  }

  ScriptLoopTermination _selectorTermination(ScriptForSelector loop) {
    final type = _typeOf(loop.source);
    if (type != null && type.kind == ScriptTypeKind.vector) {
      return ScriptLoopTermination.proven;
    }
    _warnUnproven(
      loop.line,
      loop.column,
      'the selector loop on line ${loop.line}',
    );
    return ScriptLoopTermination.undecidable;
  }

  /// `Script Language.md:186`: "A loop whose limit comes from a binding warns that its trip count
  /// cannot be proven, and still compiles."
  void _warnUnproven(int line, int column, String loop) {
    _diagnostics.add(
      ScriptDiagnostic(
        name: ScriptDiagnostics.tripCount,
        severity: ScriptDiagnosticSeverity.warning,
        line: line,
        column: column,
        message:
            '$loop cannot have its trip count proven, so it is a warning and the file is still '
            'written; where its body holds no `yield`, `delay` or `end` it may hold the pass to '
            'the instruction budget (Script Language.md:186)',
      ),
    );
  }

  bool _isTrueLiteral(ScriptExpression expression) =>
      expression is ScriptLiteral && expression.boolean == true;

  bool _isFalseLiteral(ScriptExpression expression) =>
      expression is ScriptLiteral && expression.boolean == false;

  /// Whether [body] can end a pass: a `yield`, an `end`, or a call to the `delay` builtin
  /// (`Script Language.md:152,196`).
  bool _hasPassEnder(List<ScriptStatement> body) {
    for (final statement in body) {
      switch (statement) {
        case ScriptYield():
        case ScriptEnd():
          return true;
        case ScriptCallStmt call:
          final callee = call.call.callee;
          if (callee.member == null && callee.name == 'delay') return true;
        case ScriptIf branch:
          for (final arm in branch.branches) {
            if (_hasPassEnder(arm.body)) return true;
          }
          final elseBody = branch.elseBody;
          if (elseBody != null && _hasPassEnder(elseBody)) return true;
        case ScriptWhile loop:
          if (_hasPassEnder(loop.body)) return true;
        case ScriptForIndex loop:
          if (_hasPassEnder(loop.body)) return true;
        case ScriptForSelector loop:
          if (_hasPassEnder(loop.body)) return true;
        case ScriptVarDecl():
        case ScriptAssign():
        case ScriptFieldStore():
        case ScriptRenderWordStore():
        case ScriptResultAssign():
        case ScriptBreak():
        case ScriptReturn():
          break;
      }
    }
    return false;
  }

  // ---------------------------------------------------------------------------------------------
  // Recursion (`Script Language.md:178`)
  // ---------------------------------------------------------------------------------------------

  void _checkRecursion() {
    final done = <String>{};
    final reported = <String>{};
    for (final function in _program.functions) {
      if (done.contains(function.name)) continue;
      final path = <String>[];
      _walkCalls(function.name, path, done, reported);
    }
  }

  void _walkCalls(
    String name,
    List<String> path,
    Set<String> done,
    Set<String> reported,
  ) {
    final at = path.indexOf(name);
    if (at >= 0) {
      final cycle = [...path.sublist(at), name];
      final key = (cycle.toSet().toList()..sort()).join('|');
      if (reported.add(key)) {
        final first = _functions[cycle.first]!;
        _error(
          ScriptDiagnostics.recursion,
          first.line,
          first.column,
          'the call cycle ${cycle.join(' -> ')} is refused: a frame is never live twice '
          '(Script Language.md:178)',
        );
      }
      return;
    }
    if (done.contains(name)) return;
    final function = _functions[name];
    if (function == null) return;
    path.add(name);
    final calls = <ScriptCall>[];
    for (final statement in function.body) {
      _callsInStatement(statement, calls);
    }
    for (final call in calls) {
      final callee = call.callee;
      if (callee.member != null) continue;
      _walkCalls(callee.name, path, done, reported);
    }
    path.removeLast();
    done.add(name);
  }

  void _callsInStatement(ScriptStatement statement, List<ScriptCall> calls) {
    switch (statement) {
      case ScriptVarDecl variable:
        final initializer = variable.initializer;
        if (initializer != null) _callsInExpression(initializer, calls);
      case ScriptAssign assignment:
        _callsInExpression(assignment.value, calls);
      case ScriptResultAssign assignment:
        _callsInExpression(assignment.call, calls);
      case ScriptCallStmt call:
        _callsInExpression(call.call, calls);
      case ScriptFieldStore store:
        _callsInExpression(store.value, calls);
      case ScriptRenderWordStore store:
        _callsInExpression(store.value, calls);
      case ScriptIf branch:
        for (final arm in branch.branches) {
          _callsInExpression(arm.condition, calls);
          for (final inner in arm.body) {
            _callsInStatement(inner, calls);
          }
        }
        for (final inner in branch.elseBody ?? const <ScriptStatement>[]) {
          _callsInStatement(inner, calls);
        }
      case ScriptWhile loop:
        _callsInExpression(loop.condition, calls);
        for (final inner in loop.body) {
          _callsInStatement(inner, calls);
        }
      case ScriptForIndex loop:
        _callsInExpression(loop.start, calls);
        _callsInExpression(loop.condition, calls);
        _callsInExpression(loop.stepValue, calls);
        for (final inner in loop.body) {
          _callsInStatement(inner, calls);
        }
      case ScriptForSelector loop:
        _callsInExpression(loop.source, calls);
        for (final inner in loop.body) {
          _callsInStatement(inner, calls);
        }
      // The selector is evaluated once and lowered before the arms, so a call written in it is an
      // edge; an arm's body is statements, so a call written there is one too
      // (`Script Language.md:153-168`). An arm's value is a literal (`:43`), never an expression.
      case ScriptSwitch selection:
        _callsInExpression(selection.selector, calls);
        for (final arm in selection.cases) {
          for (final inner in arm.body) {
            _callsInStatement(inner, calls);
          }
        }
      case ScriptReturn returned:
        for (final value in returned.values) {
          _callsInExpression(value, calls);
        }
      case ScriptBreak():
      case ScriptYield():
      case ScriptEnd():
        break;
    }
  }

  void _callsInExpression(ScriptExpression expression, List<ScriptCall> calls) {
    switch (expression) {
      case ScriptLiteral():
      case ScriptNameRef():
        break;
      case ScriptBracket bracket:
        for (final element in bracket.elements) {
          _callsInExpression(element, calls);
        }
      case ScriptStructLiteral literal:
        for (final field in literal.fields) {
          _callsInExpression(field.value, calls);
        }
      case ScriptUnary unary:
        _callsInExpression(unary.operand, calls);
      case ScriptBinary binary:
        _callsInExpression(binary.left, calls);
        _callsInExpression(binary.right, calls);
      case ScriptIndex index:
        _callsInExpression(index.target, calls);
      case ScriptCall call:
        calls.add(call);
        for (final argument in call.arguments) {
          _callsInExpression(argument, calls);
        }
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Reporting
  // ---------------------------------------------------------------------------------------------

  void _error(String name, int line, int column, String message) {
    _diagnostics.add(
      ScriptDiagnostic(
        name: name,
        severity: ScriptDiagnosticSeverity.error,
        line: line,
        column: column,
        message: message,
      ),
    );
  }
}
