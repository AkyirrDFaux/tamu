/// The front end's corpora: snippets that must parse clean, snippets that must be refused by name,
/// and snippets that must warn without being refused.
///
/// Every snippet is written in the language of `Docs/Services/Script Language.md`, and the comment
/// above each one names the production it covers. Tabs are written `\t` so the file itself holds no
/// indentation of its own.
library;

import 'package:tamuapp/core/script_frontend.dart';

/// One snippet and the production it covers.
class ScriptSnippet {
  const ScriptSnippet(this.name, this.text);

  final String name;
  final String text;
}

/// One snippet and the refusal it must produce.
class ScriptRefusalCase {
  const ScriptRefusalCase({
    required this.name,
    required this.text,
    required this.diagnostic,
    required this.line,
    this.blockKeys = const [],
  });

  final String name;
  final String text;

  /// The name the refusal must carry, e.g. `SCRIPT_COMPILE_RECURSION`.
  final String diagnostic;

  /// The 1-based line the refusal must point at.
  final int line;

  /// The device metadata the caller knows, for the struct-binding check.
  final List<ScriptBlockKeys> blockKeys;
}

/// The valid corpus: one or more snippets for every production the grammar lists.
const List<ScriptSnippet> scriptValidCorpus = [
  ScriptSnippet(
    'alias: three names linked to fields of a Register block',
    'value := @Block.Field\n'
        'lit := @Block.Light\n'
        'gain := @Block.Gain\n'
        'number scaled = value + gain\n'
        'lit = scaled > 10\n'
        'gain = scaled\n',
  ),
  ScriptSnippet(
    'alias: a field named by number, and an inline store with no alias',
    'twelve := @12.0.2\n'
        'twelve = 1\n'
        '@12.0.3 = 2\n',
  ),
  ScriptSnippet(
    'constant: decimal, hex, negative, fraction and bracketed',
    'const number LOW = 0\n'
        'const number HIGH = 65535\n'
        'const number MASK = 0xFF\n'
        'const number NEG = -3\n'
        'const number HALF = 1.5\n'
        'const vector<3> ORIGIN = [0, 0, 0]\n',
  ),
  ScriptSnippet(
    'variable: with and without an initializer, every scalar type',
    'number total = 0\n'
        'index count\n'
        'bool ready = false\n'
        'colour tint\n'
        'vector<3> v = [1, 2, 3]\n',
  ),
  ScriptSnippet(
    'struct: typed fields, a bracketed literal in field order, member access',
    'struct Sample:\n'
        '\tnumber x\n'
        '\tnumber y\n'
        '\tnumber z\n'
        'Sample s = [1, 2, 3]\n'
        's.y = 5\n'
        'number x = s.x\n',
  ),
  ScriptSnippet(
    'struct: a named literal fills the fields by name, in any order',
    'struct Sample:\n'
        '\tnumber x\n'
        '\tnumber y\n'
        '\tnumber z\n'
        'Sample s = {z: 1, x: 2, y: 3}\n'
        's.y = 5\n',
  ),
  ScriptSnippet(
    'matrix: a typed grid, bracketed rows, a row and a column, and its members',
    'matrix<2, 3> m = [[1, 2, 3], [4, 5, 6]]\n'
        'number e = m[1, 2]\n'
        'index rows = m.rows()\n'
        'index cols = m.cols()\n'
        'm[0, 0] = 7\n',
  ),
  ScriptSnippet(
    'element-wise: `.*` and `./` on two vectors of one length',
    'vector<3> a = [1, 2, 3]\n'
        'vector<3> b = [2, 4, 6]\n'
        'vector<3> c = a .* b\n'
        'c = a ./ b\n',
  ),
  ScriptSnippet(
    'members: size, sum, dot and the rounding members',
    'vector<3> v = [1, 2, 3]\n'
        'vector<3> w = [4, 5, 6]\n'
        'index n = v.size()\n'
        'number s = v.sum()\n'
        'number d = v.dot(w)\n'
        'number f = d.floor()\n'
        'number c = d.ceil()\n'
        'number r = d.round()\n',
  ),
  ScriptSnippet(
    'function: results first, a parameter, and a function with no results',
    '(number lo, number hi) fn ends(vector<3> v):\n'
        '\treturn v[0], v[1]\n'
        '\n'
        '() fn note(number v):\n'
        '\tlog(v)\n',
  ),
  ScriptSnippet(
    'results-assignment: every result, and `-` dropping one while keeping the count',
    '(number lo, number hi) fn ends(vector<3> v):\n'
        '\treturn v[0], v[1]\n'
        '\n'
        'vector<3> v = [1, 2, 3]\n'
        'number lo = 0\n'
        'number hi = 0\n'
        '(lo, hi) = ends(v)\n'
        '(lo, -) = ends(v)\n',
  ),
  ScriptSnippet(
    'if / else if / else, the document\'s own branch example',
    'value := @Block.Field\n'
        'band := @Block.Out\n'
        'if (value < 10):\n'
        '\tband = 1\n'
        'else if (value < 20):\n'
        '\tband = 2\n'
        'else:\n'
        '\tband = 3\n',
  ),
  ScriptSnippet(
    'while: proven never to end, and its body ends the pass',
    'number n = 0\n'
        'while (true):\n'
        '\tn = n + 1\n'
        '\tdelay(250)\n',
  ),
  ScriptSnippet(
    'for, indexed: the document\'s three-part counter',
    'index n = 4\n'
        'number total = 0\n'
        'for (index i = 0, i < 4, i = i + 1):\n'
        '\ttotal = total + i * n\n',
  ),
  ScriptSnippet(
    'for, indexed: the document\'s bounded-loop example, whose bound reads `index n = 4`',
    '// Sum the first n multiples of n.\n'
        'index n = 4\n'
        'number total = 0\n'
        'for (index i = 0, i < n, i = i + 1):\n'
        '\ttotal = total + i * n\n',
  ),
  ScriptSnippet(
    'for, selector: element and position over a vector',
    'vector<3> v = [1, 2, 3]\n'
        'number total = 0\n'
        'for (number t, index i, v):\n'
        '\ttotal = total + t + i\n',
  ),
  ScriptSnippet(
    'break: leaves the innermost loop',
    'for (index i = 0, i < 4, i = i + 1):\n'
        '\tbreak\n',
  ),
  ScriptSnippet(
    'expression: precedence, comparison, arithmetic, unary minus and `!`',
    'number a = 1\n'
        'number b = 2\n'
        'number c = 3\n'
        'number r = a + b * c - a / b\n'
        'bool t = a < b && b < c || !(a == c)\n',
  ),
  ScriptSnippet(
    'expression: a short-circuit chain and its tree',
    'bool a = true\n'
        'bool b = false\n'
        'bool c = true\n'
        'bool both = a && b && c\n'
        'bool either = a || b || c\n',
  ),
  ScriptSnippet(
    'literal: hex, negative, fraction, true and false',
    'number h = 0xFF\n'
        'number m = -1\n'
        'number d = 1.5\n'
        'bool yes = true\n'
        'bool no = false\n',
  ),
  ScriptSnippet(
    'comment: a whole-line comment and a trailing one, with blank lines free',
    '// The alias the body reads.\n'
        'value := @Block.Field // trailing comment\n'
        '\n'
        'number n = 0\n'
        'n = n + 1\n',
  ),
  ScriptSnippet(
    'subscript: an lvalue and an expression index, each a literal',
    'vector<3> v = [1, 2, 3]\n'
        'v[0] = 7\n'
        'number first = v[1]\n'
        'number second = v[2]\n',
  ),
  ScriptSnippet(
    'variable in a block, and an if inside a for',
    'for (index i = 0, i < 4, i = i + 1):\n'
        '\tnumber half = 2\n'
        '\tif (i < 2):\n'
        '\t\thalf = 1\n'
        '\telse:\n'
        '\t\thalf = 2\n',
  ),
  ScriptSnippet(
    'nested loops, each with its own depth',
    'for (index i = 0, i < 2, i = i + 1):\n'
        '\tfor (index j = 0, j < 2, j = j + 1):\n'
        '\t\tbreak\n',
  ),
  ScriptSnippet(
    'end inside a branch, and yield as a statement',
    'number n = 0\n'
        'if (n < 1):\n'
        '\tend\n'
        'yield\n',
  ),
  ScriptSnippet(
    'alias: a field of several cells, read and written by subscript',
    'sample := @Block.Sample\n'
        'sample[0] = 1\n'
        'number first = sample[1]\n',
  ),
  ScriptSnippet(
    'call statement: a declared function called twice',
    '() fn tick():\n'
        '\tlog(1)\n'
        '\n'
        'tick()\n'
        'tick()\n',
  ),
  ScriptSnippet(
    'builtin: select and limit, nested calls',
    'number a = 1\n'
        'number b = 2\n'
        'number c = limit(select(a > b, a, b), 0, 10)\n',
  ),
];

/// The refusal corpus: one snippet per diagnostic the front end reports.
const List<ScriptRefusalCase> scriptRefusalCorpus = [
  ScriptRefusalCase(
    name: 'address: a block type and a field with no instance between them',
    text: 'twelve := @12.2\n',
    diagnostic: ScriptDiagnostics.unexpectedToken,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'layout: a space in the leading run',
    text: 'number n = 1\n  number m = 2\n',
    diagnostic: ScriptDiagnostics.spaceIndent,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'layout: a tab and a space mixed in one level',
    text: 'for (index i = 0, i < 4, i = i + 1):\n\t number m = 2\n',
    diagnostic: ScriptDiagnostics.spaceIndent,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'layout: an indented line with no header above it',
    text: 'number n = 1\n\tnumber m = 2\n',
    diagnostic: ScriptDiagnostics.indent,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'layout: a header whose block is missing',
    text: 'number n = 1\nif (true):\nnumber m = 2\n',
    diagnostic: ScriptDiagnostics.indent,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'layout: a header without its colon',
    text: 'number n = 1\nif (true)\n\tn = 2\n',
    diagnostic: ScriptDiagnostics.missingColon,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'condition: a store where a comparison belongs, pointing at `==`',
    text: 'number x = 0\nif (x = 1):\n\tx = 2\n',
    diagnostic: ScriptDiagnostics.assignInCondition,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'number: a decimal with a leading zero',
    text: 'number n = 007\n',
    diagnostic: ScriptDiagnostics.malformedNumber,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'number: a point without a digit after it',
    text: 'number n = 1.\n',
    diagnostic: ScriptDiagnostics.malformedNumber,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'number: a point without a digit before it',
    text: 'number n = .5\n',
    diagnostic: ScriptDiagnostics.malformedNumber,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'expression: comparisons do not chain',
    text: 'number a = 1\nnumber b = 2\nbool c = a < b < a\n',
    diagnostic: ScriptDiagnostics.chainedComparison,
    line: 3,
  ),
  ScriptRefusalCase(
    name: 'type: a name that is not a declared type',
    text: 'Widget w = 1\n',
    diagnostic: ScriptDiagnostics.unknownType,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'struct: a field that is another struct',
    text:
        'struct Inner:\n'
        '\tnumber x\n'
        '\n'
        'struct Outer:\n'
        '\tInner i\n',
    diagnostic: ScriptDiagnostics.structFieldType,
    line: 5,
  ),
  ScriptRefusalCase(
    name: 'declaration: a constant after the body has started',
    text: 'number n = 1\nn = 2\nconst number K = 1\n',
    diagnostic: ScriptDiagnostics.declarationOrder,
    line: 3,
  ),
  ScriptRefusalCase(
    name: 'call: fewer arguments than the signature states',
    text:
        '(number r) fn one(number a):\n'
        '\treturn a\n'
        '\n'
        'number x = 0\n'
        'x = one()\n',
    diagnostic: ScriptDiagnostics.callArity,
    line: 5,
  ),
  ScriptRefusalCase(
    name: 'call: more result targets than the signature states',
    text:
        '(number a) fn one():\n'
        '\treturn 1\n'
        '\n'
        'number x = 0\n'
        '(x, -) = one()\n',
    diagnostic: ScriptDiagnostics.callArity,
    line: 5,
  ),
  ScriptRefusalCase(
    name: 'call: a name that is neither a function nor a builtin',
    text: 'number n = 0\nn = missing(1)\n',
    diagnostic: ScriptDiagnostics.noFunction,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'call: a member the language does not state',
    text: 'number n = 1\nnumber m = n.nope()\n',
    diagnostic: ScriptDiagnostics.noMember,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'return: fewer values than the function states',
    text: '(number a, number b) fn pair():\n\treturn 1\n',
    diagnostic: ScriptDiagnostics.returnCount,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'vector: a bracketed literal whose count disagrees with n',
    text: 'vector<3> v = [1, 2]\n',
    diagnostic: ScriptDiagnostics.vectorLength,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'struct: a bracketed literal whose count disagrees with the fields',
    text: 'struct Sample:\n\tnumber x\n\tnumber y\n\nSample s = [1]\n',
    diagnostic: ScriptDiagnostics.structFields,
    line: 5,
  ),
  ScriptRefusalCase(
    name: 'subscript: an index at or above the vector\'s n',
    text: 'vector<3> v = [1, 2, 3]\nnumber n = v[3]\n',
    diagnostic: ScriptDiagnostics.indexRange,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'alias: a name linked to a field inside a block is a declaration there',
    text: 'number n = 0\nif (n < 1):\n\tvalue := @Block.Field\n',
    diagnostic: ScriptDiagnostics.declarationOrder,
    line: 3,
  ),
  ScriptRefusalCase(
    name: 'break: outside any loop',
    text: 'number n = 0\nbreak\n',
    diagnostic: ScriptDiagnostics.breakOutsideLoop,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'recursion: a call cycle, naming the cycle',
    text:
        '() fn ping():\n'
        '\tpong()\n'
        '\n'
        '() fn pong():\n'
        '\tping()\n'
        '\n'
        'ping()\n',
    diagnostic: ScriptDiagnostics.recursion,
    line: 1,
  ),
  ScriptRefusalCase(
    name: 'loop: proven never to end with no pass-ender in the body',
    text: 'number n = 0\nwhile (true):\n\tn = n + 1\n',
    diagnostic: ScriptDiagnostics.noBackEdge,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'condition: an `index` where a `bool` is required',
    text: 'index n = 0\nif (n):\n\tn = 1\n',
    diagnostic: ScriptDiagnostics.conditionType,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'alias: the block metadata gives the field an `index`, which no condition takes',
    text: 'n := @Block.Count\nif (n):\n\tn = 1\n',
    diagnostic: ScriptDiagnostics.conditionType,
    line: 2,
    blockKeys: [
      ScriptBlockKeys(
        field: 'Block.Count',
        fields: [ScriptBlockField('Count', ScriptType.index())],
      ),
    ],
  ),
  ScriptRefusalCase(
    name: 'store: a constant\'s name',
    text: 'const number K = 1\nK = 2\n',
    diagnostic: ScriptDiagnostics.readOnlyName,
    line: 2,
  ),
  ScriptRefusalCase(
    // `i++` is a statement (`Script Language.md:170`) and is no expression, so a line that
    // spells it inside one is refused where it stands.
    name: 'statement: `i++` inside an expression',
    text: 'index i = 0\nindex j = 0\nj = i++\n',
    diagnostic: ScriptDiagnostics.unexpectedToken,
    line: 3,
  ),
  ScriptRefusalCase(
    // `Script Language.md:130-132`: a field the struct has that the literal leaves out is refused
    // with `SCRIPT_COMPILE_STRUCT_FIELDS` and the declaration.
    name: 'expression: a struct literal that leaves a field out',
    text: 'struct Sample:\n\tnumber x\n\tnumber y\n\nSample s = {x: 1}\n',
    diagnostic: ScriptDiagnostics.structFields,
    line: 5,
  ),
  ScriptRefusalCase(
    // `switch` is a statement (`Script Language.md:42,153`); its block holds `case` and `default`
    // lines only, so a statement standing there is refused where it stands.
    name: 'statement: a `switch` body line that is no case',
    text: 'number n = 0\nswitch (n):\n\tn = 1\n',
    diagnostic: ScriptDiagnostics.unexpectedToken,
    line: 3,
  ),
  ScriptRefusalCase(
    // `Script Language.md:124`: `.*` acts on two operands of one shape, so a pair that is not one
    // shape is refused by name rather than lowered to a different program.
    name: 'operator: `.*` on two vectors of different lengths',
    text: 'vector<3> a = [1, 2, 3]\nvector<2> b = [1, 2]\nvector<3> c = a .* b\n',
    diagnostic: ScriptDiagnostics.elementwiseShape,
    line: 3,
  ),
  ScriptRefusalCase(
    // `Script Language.md:134,59`: a subscript takes one number, and a second one names a matrix
    // column; on a vector that pair is a shape refusal, not a second element form.
    name: 'subscript: a row and a column on a vector',
    text: 'vector<3> v = [1, 2, 3]\nnumber n = v[0, 1]\n',
    diagnostic: ScriptDiagnostics.subscriptShape,
    line: 2,
  ),
];

/// The warning corpus: a loop whose trip count cannot be proven still compiles
/// (`Script Language.md:186`).
const List<ScriptRefusalCase> scriptWarningCorpus = [
  ScriptRefusalCase(
    name: 'while: a condition that is not a literal',
    text: 'number n = 0\nwhile (n < 4):\n\tn = n + 1\n',
    diagnostic: ScriptDiagnostics.tripCount,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'for: a bound that comes from an alias',
    text:
        'limit := @Block.Limit\n'
        'number total = 0\n'
        'for (index i = 0, i < limit, i = i + 1):\n'
        '\ttotal = total + i\n',
    diagnostic: ScriptDiagnostics.tripCount,
    line: 3,
  ),
  ScriptRefusalCase(
    name: 'for: a bound whose name holds no literal the compile can read',
    text:
        'number total = 0\n'
        'for (index i = 0, i < Board.Count, i = i + 1):\n'
        '\ttotal = total + i\n',
    diagnostic: ScriptDiagnostics.tripCount,
    line: 2,
  ),
  ScriptRefusalCase(
    name: 'for, selector: a source whose count is unknown',
    text: 'number total = 0\nfor (number t, index i, values):\n\ttotal = total + t\n',
    diagnostic: ScriptDiagnostics.tripCount,
    line: 2,
  ),
];
