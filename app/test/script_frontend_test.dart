/// The front end's tests (`Docs/Services/Script Language.md`).
///
/// Three corpora drive it: [scriptValidCorpus] must parse with no diagnostic at all,
/// [scriptRefusalCorpus] must produce its named error on its line, and [scriptWarningCorpus] must
/// warn while still returning a tree. The shape assertions below check that a short-circuit chain
/// stays a tree of operands rather than being flattened, and that the tree keeps the spellings a
/// printer needs.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_frontend.dart';

import 'support/script_frontend_corpus.dart';

/// The top-level variable declaration named [name], wherever the grammar puts it.
ScriptVarDecl scriptVar(ScriptProgram program, String name) {
  for (final declaration in program.declarations) {
    if (declaration is ScriptVarDecl && declaration.name == name) {
      return declaration;
    }
  }
  for (final statement in program.statements) {
    if (statement is ScriptVarDecl && statement.name == name) {
      return statement;
    }
  }
  fail('no variable declaration named `$name`');
}

ScriptProgram parseValid(ScriptSnippet snippet) {
  final result = parseScriptText(snippet.text);
  expect(
    result.diagnostics,
    isEmpty,
    reason: '${snippet.name} must parse clean:\n${result.report}',
  );
  expect(result.program, isNotNull, reason: snippet.name);
  expect(result.ok, isTrue, reason: snippet.name);
  return result.program!;
}

void main() {
  group('the valid corpus', () {
    test('covers at least fifteen snippets', () {
      expect(scriptValidCorpus.length, greaterThanOrEqualTo(15));
    });

    for (final snippet in scriptValidCorpus) {
      test('${snippet.name}: parses with zero diagnostics', () {
        final program = parseValid(snippet);
        final lines = snippet.text.split('\n').length;
        // Every node points inside the file it came from.
        for (final declaration in program.declarations) {
          expect(declaration.line, inInclusiveRange(1, lines));
          expect(declaration.column, greaterThan(0));
        }
        for (final statement in program.statements) {
          expect(statement.line, inInclusiveRange(1, lines));
          expect(statement.column, greaterThan(0));
        }
      });
    }
  });

  group('the refusal corpus', () {
    test('has one entry for every error name it reports', () {
      final names = scriptRefusalCorpus.map((entry) => entry.diagnostic).toSet();
      expect(names, contains(ScriptDiagnostics.spaceIndent));
      expect(names, contains(ScriptDiagnostics.indent));
      expect(names, contains(ScriptDiagnostics.missingColon));
      expect(names, contains(ScriptDiagnostics.assignInCondition));
      expect(names, contains(ScriptDiagnostics.malformedNumber));
      expect(names, contains(ScriptDiagnostics.chainedComparison));
      expect(names, contains(ScriptDiagnostics.unknownType));
      expect(names, contains(ScriptDiagnostics.structFieldType));
      expect(names, contains(ScriptDiagnostics.declarationOrder));
      expect(names, contains(ScriptDiagnostics.callArity));
      expect(names, contains(ScriptDiagnostics.noFunction));
      expect(names, contains(ScriptDiagnostics.returnCount));
      expect(names, contains(ScriptDiagnostics.vectorLength));
      expect(names, contains(ScriptDiagnostics.structFields));
      expect(names, contains(ScriptDiagnostics.indexRange));
      expect(names, contains(ScriptDiagnostics.bindingType));
      expect(names, contains(ScriptDiagnostics.breakOutsideLoop));
      expect(names, contains(ScriptDiagnostics.recursion));
      expect(names, contains(ScriptDiagnostics.noBackEdge));
      expect(names, contains(ScriptDiagnostics.conditionType));
      expect(names, contains(ScriptDiagnostics.readOnlyName));
      expect(names, contains(ScriptDiagnostics.unexpectedToken));
    });

    for (final entry in scriptRefusalCorpus) {
      test('${entry.name}: ${entry.diagnostic} at line ${entry.line}', () {
        final result = parseScriptText(
          entry.text,
          blockKeys: entry.blockKeys,
        );
        expect(result.program, isNull, reason: 'an error refuses the file');
        expect(
          result.errors,
          isNotEmpty,
          reason: '${entry.name} must be refused:\n${result.report}',
        );
        final named = result.errors.where(
          (diagnostic) =>
              diagnostic.name == entry.diagnostic && diagnostic.line == entry.line,
        );
        expect(
          named,
          isNotEmpty,
          reason:
              '${entry.name}: expected ${entry.diagnostic} at line ${entry.line}, '
              'got\n${result.report}',
        );
        for (final diagnostic in result.diagnostics) {
          expect(diagnostic.column, greaterThan(0));
          expect(diagnostic.message, isNotEmpty);
        }
      });
    }

    test('the recursion refusal names the cycle', () {
      final entry = scriptRefusalCorpus.firstWhere(
        (case_) => case_.diagnostic == ScriptDiagnostics.recursion,
      );
      final result = parseScriptText(entry.text);
      expect(result.errors.single.message, contains('ping -> pong -> ping'));
    });

    test('the condition refusal points at the `=` and names `==`', () {
      final entry = scriptRefusalCorpus.firstWhere(
        (case_) => case_.diagnostic == ScriptDiagnostics.assignInCondition,
      );
      final result = parseScriptText(entry.text);
      final diagnostic = result.errors.first;
      // `if (x = 1)` puts the `=` on column 7 of line 2.
      expect(diagnostic.line, 2);
      expect(diagnostic.column, 7);
      expect(diagnostic.message, contains('=='));
    });
  });

  group('the warning corpus', () {
    for (final entry in scriptWarningCorpus) {
      test('${entry.name}: warns and still returns the tree', () {
        final result = parseScriptText(entry.text);
        expect(result.errors, isEmpty, reason: result.report);
        expect(result.program, isNotNull, reason: result.report);
        final named = result.warnings.where(
          (diagnostic) =>
              diagnostic.name == entry.diagnostic && diagnostic.line == entry.line,
        );
        expect(named, isNotEmpty, reason: result.report);
      });
    }

    test('an undecidable loop is recorded on the node, not only in the list', () {
      final result = parseScriptText(scriptWarningCorpus.first.text);
      final loop = result.program!.statements.whereType<ScriptWhile>().single;
      expect(loop.termination, ScriptLoopTermination.undecidable);
    });
  });

  group('a bound the compile can read', () {
    // `Script Language.md:133`: "A `for` whose bound the compile can read, so it is proven and runs
    // to completion in one pass." The document's own example binds that bound to `index n = 4`, so a
    // name holding a literal the compile knows is a bound it can read.
    test('the document\'s bounded-loop example proves its `for`', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.contains('bounded-loop example'),
      );
      final program = parseValid(snippet);
      final loop = program.statements.whereType<ScriptForIndex>().single;
      expect(loop.condition, isA<ScriptBinary>());
      expect((loop.condition as ScriptBinary).right, isA<ScriptNameRef>());
      expect(loop.termination, ScriptLoopTermination.proven);
    });

    test('a `const` whose value is a literal is a bound the compile can read', () {
      final result = parseScriptText(
        'const index LIMIT = 4\n'
        'number total = 0\n'
        'for (index i = 0, i < LIMIT, i = i + 1):\n'
        '\ttotal = total + i\n',
      );
      expect(result.diagnostics, isEmpty, reason: result.report);
      final loop = result.program!.statements.whereType<ScriptForIndex>().single;
      expect(loop.termination, ScriptLoopTermination.proven);
    });

    // A `const` is not the only holder of a name: `_lookup` is scope-first, so a name a scope
    // holds is that scope's value. The document does not define shadowing, so the conservative
    // rule applies - the compile may read only the declaration's own literal, never through a
    // shadowing name to the const of the same name (`Script Language.md:133`).
    test('a parameter that shadows a `const` is not a bound the compile can read', () {
      final result = parseScriptText(
        'const index LIMIT = 4\n'
        'number total = 0\n'
        '() fn f(index LIMIT):\n'
        '\tfor (index i = 0, i < LIMIT, i = i + 1):\n'
        '\t\ttotal = total + i\n',
      );
      expect(result.errors, isEmpty, reason: result.report);
      final loop = result.program!.functions.single.body
          .whereType<ScriptForIndex>()
          .single;
      expect(loop.termination, ScriptLoopTermination.undecidable);
      expect(
        result.warnings.map((diagnostic) => diagnostic.name),
        [ScriptDiagnostics.tripCount],
        reason: result.report,
      );
    });

    test('a block name that shadows a `const` is not a bound the compile can read', () {
      final result = parseScriptText(
        'const index LIMIT = 4\n'
        'number total = 0\n'
        'if (total == 0):\n'
        '\tindex LIMIT = time()\n'
        '\tfor (index i = 0, i < LIMIT, i = i + 1):\n'
        '\t\ttotal = total + i\n',
      );
      expect(result.errors, isEmpty, reason: result.report);
      final branch = result.program!.statements.whereType<ScriptIf>().single;
      final loop = branch.branches.single.body.whereType<ScriptForIndex>().single;
      expect(loop.termination, ScriptLoopTermination.undecidable);
      expect(
        result.warnings.map((diagnostic) => diagnostic.name),
        [ScriptDiagnostics.tripCount],
        reason: result.report,
      );
    });

    test('a name the program stores into is not a bound the compile can read', () {
      final result = parseScriptText(
        'index n = 4\n'
        'number total = 0\n'
        'n = 5\n'
        'for (index i = 0, i < n, i = i + 1):\n'
        '\ttotal = total + i\n',
      );
      expect(result.errors, isEmpty, reason: result.report);
      final loop = result.program!.statements.whereType<ScriptForIndex>().single;
      expect(loop.termination, ScriptLoopTermination.undecidable);
      expect(
        result.warnings.map((diagnostic) => diagnostic.name),
        contains(ScriptDiagnostics.tripCount),
      );
    });

    test('a member bound keeps warning: the compile cannot read `Board.Count`', () {
      final entry = scriptWarningCorpus.firstWhere(
        (case_) => case_.name.startsWith('for: a bound whose name holds no literal'),
      );
      final result = parseScriptText(entry.text);
      final loop = result.program!.statements.whereType<ScriptForIndex>().single;
      expect(loop.termination, ScriptLoopTermination.undecidable);
      expect(
        result.warnings.map((diagnostic) => diagnostic.name),
        contains(ScriptDiagnostics.tripCount),
      );
    });
  });

  group('the tree', () {
    test('a short-circuit chain stays a tree of its operands', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('expression: a short-circuit'),
      );
      final program = parseValid(snippet);
      final both = scriptVar(program, 'both').initializer!;
      // `a && b && c` binds left to right: ((a && b) && c).
      expect(both, isA<ScriptBinary>());
      final outer = both as ScriptBinary;
      expect(outer.op, ScriptBinaryOp.and);
      expect(outer.left, isA<ScriptBinary>());
      expect((outer.left as ScriptBinary).op, ScriptBinaryOp.and);
      expect((outer.left as ScriptBinary).left, isA<ScriptNameRef>());
      expect(outer.right, isA<ScriptNameRef>());

      final either = scriptVar(program, 'either').initializer!;
      expect((either as ScriptBinary).op, ScriptBinaryOp.or);
      expect(either.left, isA<ScriptBinary>());
    });

    test('precedence: `&&` binds tighter than `||`, and `!` takes the comparison', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('expression: precedence'),
      );
      final program = parseValid(snippet);
      final t = scriptVar(program, 't').initializer! as ScriptBinary;
      expect(t.op, ScriptBinaryOp.or);
      final left = t.left as ScriptBinary;
      expect(left.op, ScriptBinaryOp.and);
      expect((left.left as ScriptBinary).op, ScriptBinaryOp.less);
      expect((left.right as ScriptBinary).op, ScriptBinaryOp.less);
      final right = t.right as ScriptUnary;
      expect(right.op, ScriptUnaryOp.not);
      expect((right.operand as ScriptBinary).op, ScriptBinaryOp.equal);

      final r = scriptVar(program, 'r').initializer! as ScriptBinary;
      // `a + b * c - a / b` is ((a + (b * c)) - (a / b)).
      expect(r.op, ScriptBinaryOp.subtract);
      expect((r.left as ScriptBinary).op, ScriptBinaryOp.add);
      expect((r.left as ScriptBinary).right as ScriptBinary, isNotNull);
    });

    test('the two `for` forms keep their parts', () {
      final indexed = parseValid(
        scriptValidCorpus.firstWhere(
          (snippet) => snippet.name.startsWith('for, indexed'),
        ),
      );
      final loop = indexed.statements.whereType<ScriptForIndex>().single;
      expect(loop.counter, 'i');
      expect(loop.start, isA<ScriptLiteral>());
      expect((loop.start as ScriptLiteral).number, 0);
      expect(loop.condition, isA<ScriptBinary>());
      expect(loop.stepTarget.name.name, 'i');
      expect(loop.stepValue, isA<ScriptBinary>());
      expect(loop.termination, ScriptLoopTermination.proven);

      final selector = parseValid(
        scriptValidCorpus.firstWhere(
          (snippet) => snippet.name.startsWith('for, selector'),
        ),
      );
      final selected = selector.statements
          .whereType<ScriptForSelector>()
          .single;
      expect(selected.element, 't');
      expect(selected.index, 'i');
      expect(selected.elementType, const ScriptType.number());
      expect(selected.source, isA<ScriptNameRef>());
      expect(selected.termination, ScriptLoopTermination.proven);
    });

    test('a results-assignment keeps every target, `-` included', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('results-assignment'),
      );
      final program = parseValid(snippet);
      final assignments = program.statements
          .whereType<ScriptResultAssign>()
          .toList();
      expect(assignments, hasLength(2));
      expect(assignments.first.targets, hasLength(2));
      expect(assignments.first.targets.every((t) => t is ScriptLvalue), isTrue);
      expect(assignments.last.targets.first, isA<ScriptLvalue>());
      expect(assignments.last.targets.last, isA<ScriptDiscard>());
    });

    test('a proven never-ending loop records its verdict', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('while: proven'),
      );
      final program = parseValid(snippet);
      final loop = program.statements.whereType<ScriptWhile>().single;
      expect(loop.termination, ScriptLoopTermination.neverEnds);
      expect(loop.condition, isA<ScriptLiteral>());
      expect((loop.condition as ScriptLiteral).boolean, isTrue);
    });

    test('the struct declaration keeps its fields in order', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('struct: typed fields'),
      );
      final program = parseValid(snippet);
      final struct = program.structs.single;
      expect(struct.name, 'Sample');
      expect(
        struct.fields.map((field) => field.name),
        ['x', 'y', 'z'],
      );
      expect(struct.fields.first.type, const ScriptType.number());
      final assignment = program.statements.whereType<ScriptAssign>().single;
      expect(assignment.target.name.name, 's');
      expect(assignment.target.name.member, 'y');
    });

    test('a function states its results before its parameters', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('function: results first'),
      );
      final program = parseValid(snippet);
      final ends = program.functions.first;
      expect(ends.name, 'ends');
      expect(ends.results.map((result) => result.name), ['lo', 'hi']);
      expect(ends.parameters.single.name, 'v');
      expect(ends.parameters.single.type, const ScriptType.vector(3));
      expect(ends.body.single, isA<ScriptReturn>());
      expect((ends.body.single as ScriptReturn).values, hasLength(2));
      expect(program.functions.last.results, isEmpty);
    });

    test('a subscript keeps its written index', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('subscript'),
      );
      final program = parseValid(snippet);
      final assignment = program.statements.whereType<ScriptAssign>().single;
      expect(assignment.target.index, 0);
      expect(assignment.target.indexSource, '0');
      final read = scriptVar(program, 'first').initializer! as ScriptIndex;
      expect(read.index, 1);
      expect(read.indexSource, '1');
      expect(read.target, isA<ScriptNameRef>());
    });

    test('a literal keeps the spelling the source wrote', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('literal:'),
      );
      final program = parseValid(snippet);
      final hex = scriptVar(program, 'h').initializer! as ScriptLiteral;
      expect(hex.kind, ScriptLiteralKind.hex);
      expect(hex.source, '0xFF');
      expect(hex.number, 255);
      final negative = scriptVar(program, 'm').initializer!;
      expect(negative, isA<ScriptUnary>());
      expect((negative as ScriptUnary).op, ScriptUnaryOp.negate);
      expect((negative.operand as ScriptLiteral).source, '1');
      final fraction = scriptVar(program, 'd').initializer! as ScriptLiteral;
      expect(fraction.source, '1.5');
      expect(fraction.number, 1.5);
      final yes = scriptVar(program, 'yes').initializer! as ScriptLiteral;
      expect(yes.kind, ScriptLiteralKind.boolean);
      expect(yes.boolean, isTrue);
    });

    test('a constant keeps a negative literal whole', () {
      final snippet = scriptValidCorpus.firstWhere(
        (snippet) => snippet.name.startsWith('constant:'),
      );
      final program = parseValid(snippet);
      final neg = program.declarations
          .whereType<ScriptConstDecl>()
          .firstWhere((constant) => constant.name == 'NEG');
      final value = neg.value as ScriptLiteral;
      expect(value.source, '-3');
      expect(value.number, -3);
      final mask = program.declarations
          .whereType<ScriptConstDecl>()
          .firstWhere((constant) => constant.name == 'MASK');
      expect((mask.value as ScriptLiteral).source, '0xFF');
    });

    test('`vector<n>` prints as the language writes it', () {
      expect(const ScriptType.vector(3).text, 'vector<3>');
      expect(const ScriptType.index().text, 'index');
      expect(ScriptType.named('Sample').text, 'Sample');
    });
  });

  group('robustness', () {
    test('a truncated script is refused, never thrown', () {
      for (final snippet in scriptValidCorpus) {
        final lines = snippet.text.split('\n');
        for (var take = 0; take <= lines.length; take++) {
          final prefix = lines.take(take).join('\n');
          expect(
            () => parseScriptText(prefix),
            returnsNormally,
            reason: '${snippet.name} truncated to $take line(s)',
          );
        }
      }
    });

    test('garbage is refused, never thrown', () {
      for (final text in ['', '\t', ')))(((', ':', '[', '{', '0x', '&&&']) {
        expect(() => parseScriptText(text), returnsNormally, reason: text);
      }
    });
  });
}
