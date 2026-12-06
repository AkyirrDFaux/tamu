/// The firmware corpus, compiled FROM TEXT: the independent reading of the format, checked
/// against the app's own lowering of the same programs.
///
/// `firmware/test/corpus/` is the firmware lane's hand-assembled reading of `Docs/Services/Script.md`
/// (frozen here under `test/fixtures/corpus/`). `support/script_corpus_sources.dart` writes the same
/// programs as a `ScriptSource` - a list of instructions, i.e. the answer already - which proves the
/// emitter's layout but not the compile step. Each source below is written in
/// `Docs/Services/Script Language.md` from what the case's program DOES, never decoded from its
/// image, and compiled end to end: lexer, parser, checks, lowering, cells, stack proof, emitter.
///
/// A difference is a finding, not a failure to tune away: every row names the first byte that
/// differs and why, and the test pins that byte. The header counts are the compile's own (cells in
/// declaration order), so a case whose body matches byte for byte usually differs in `CellCount` -
/// that is the compiler stating what the program declares, not the program being different.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';

import 'support/frozen_corpus.dart';

/// The firmware lane's own case list at `firmware/test/corpus/`, firmware commit `cf5dec1`.
///
/// The frozen copy under `test/fixtures/corpus/` carries all twenty-three, and a
/// case needs a row here: compiled from text, or named as not expressible with
/// the reason it cannot be.
const List<String> _firmwareCorpusCases = [
  'access_element',
  'access_full_stack',
  'access_refused_block',
  'access_refused_field',
  'access_refused_length',
  'access_refused_readonly',
  'access_scalar',
  'access_struct',
  'access_vector',
  'access_vector_sum',
  'add_nary',
  'call_lib_bad_index',
  'call_lib_bad_slot',
  'call_lib_good',
  'call_two_args',
  'conversion',
  'copy',
  'div_zero',
  'if_false',
  'if_true',
  'load_refused_target',
  'loop_yield',
  'vector_add',
];

/// One corpus case's text, written from the program's behaviour.
class _Case {
  const _Case(this.name, this.text, {this.why = ''});

  final String name;
  final String text;

  /// Why this source cannot be the whole case, when the language has no form for part of it.
  final String why;
}

const List<_Case> _cases = [
  _Case(
    'add_nary',
    'number a\n'
        'number b\n'
        'number c\n'
        'number d\n'
        'number sum\n'
        'sum = a + b + c + d\n',
  ),
  _Case(
    'if_true',
    'bool c\n'
        'index y\n'
        'if (c):\n'
        '\ty = 42\n',
  ),
  _Case(
    'if_false',
    'bool c\n'
        'index y\n'
        'if (c):\n'
        '\ty = 42\n',
  ),
  _Case(
    'loop_yield',
    'index n\n'
        'index limit\n'
        'while (n < limit):\n'
        '\tn = n + 1\n',
  ),
  _Case(
    'copy',
    'vector<2> a\n'
        'vector<2> b\n'
        'b = a\n',
  ),
  _Case(
    'vector_add',
    'vector<3> a\n'
        'vector<3> b\n'
        'vector<3> c\n'
        'c = a + b\n',
  ),
  _Case(
    'conversion',
    'index i\n'
        'number n\n'
        'n = i\n',
    why: 'the case\'s second half stores a number into an index (NumberToInt), and a number at '
        'an index site is refused (`Script Language.md:118`): only IntToNumber has a source form',
  ),
  _Case(
    'div_zero',
    'number a\n'
        'number b\n'
        'number q\n'
        'q = a / b\n',
    why: 'an assignment stores its result, so the quotient lands in a cell; the hand case halts '
        'with it on the stack. The fault is at instruction 2 in both',
  ),
  _Case(
    'call_two_args',
    '(number r) fn add(number a, number b):\n'
        '\treturn a + b\n'
        '\n'
        'number x\n'
        'number y\n'
        'number z\n'
        'z = add(x, y)\n',
    why: 'the call site pushes the frame base (the index `PullN` reads as the deepest word) under '
        'the arguments and the compiled callee pulls them all into its frame, because a parameter '
        'is a cell the body may read twice; the hand case pushes the two words and adds them',
  ),
  _Case(
    'access_scalar',
    '',
    why: 'the case is a hand-assembled access form: a `ReadField` of link 0 and a '
        '`WriteField` of link 1 with their counts. The language names a field through '
        'an alias and the compile decides its own cell layout, so the two images cannot '
        'agree byte for byte even though both load',
  ),
  _Case(
    'access_struct',
    '',
    why: 'the same: a four-cell field read and written in one instruction is the '
        'compile\'s shape from an alias (vector<4>), but the hand case stores each cell '
        'and pushes each cell back with its own indices',
  ),
  _Case(
    'access_vector',
    '',
    why: 'the same access form from a Vector<3> alias; the compile\'s own store order '
        'and cell count are derived, not the hand case\'s',
  ),
  _Case(
    'access_vector_sum',
    '',
    why: 'the same access form, consumed in one n-ary Add; the hand case keeps one '
        'cell and the compile derives its scratch cell from the declarations',
  ),
  _Case(
    'access_element',
    '',
    why: 'the element link (offset 4, one cell) is a link of the compile\'s own '
        'making; the hand case also pins its whole-field read first',
  ),
  _Case(
    'access_full_stack',
    '',
    why: 'the case pins a 32-cell read at the stack ceiling; a declaration that wide '
        'is expressible, but the hand image\'s cells and stack are its own figures',
  ),
  _Case(
    'access_refused_block',
    '',
    why: 'a load refusal (an unregistered block) the language resolves before it '
        'writes anything, so no text compiles to the refused image',
  ),
  _Case(
    'access_refused_field',
    '',
    why: 'a load refusal (the block lacks the field) the compile resolves against its '
        'metadata, so no text compiles to the refused image',
  ),
  _Case(
    'access_refused_length',
    '',
    why: 'a load refusal (the link reaches past its field) the compile\'s alias size '
        'comes from, so no text compiles to the refused image',
  ),
  _Case(
    'access_refused_readonly',
    '',
    why: 'a load refusal (a write to a read-only field) the compile raises by name',
  ),
  _Case(
    'call_lib_good',
    '',
    why: '`Script Language.md:217` puts "a constant file and a function library '
        'outside the language for now", so `CallLib` and the library table whose slot and function '
        'index it carries have no source form',
  ),
  _Case(
    'call_lib_bad_slot',
    '',
    why: 'the same library form (`Script Language.md:217`); this case is also a '
        'deliberate load refusal (a slot past `LibraryCount`), which only the loader can raise',
  ),
  _Case(
    'call_lib_bad_index',
    '',
    why: 'the same library form (`Script Language.md:217`); this case is also a '
        'deliberate load refusal (a function index past the library\'s own `FunctionCount`)',
  ),
  _Case(
    'load_refused_target',
    '',
    why: 'the case is a deliberately bad branch target, and the language has no '
        '`Jump`',
  ),
];

/// Where byte [at] of an image lives, for the table's sentence.
String _label(int at) => switch (at) {
  >= 0 && < 2 => 'Properties',
  >= 2 && < 4 => 'CellCount',
  >= 4 && < 6 => 'LocalCellCount',
  6 => 'StackDepth',
  7 => 'FunctionCount',
  8 => 'Reserved',
  9 => 'LibraryCount',
  10 => 'BindingCount',
  >= 12 && < 14 => 'InstructionCount',
  >= 16 && < 18 => 'DataCount',
  >= 18 && < 20 => 'ConstantFileId',
  >= 20 && < 24 => 'DescriptionLength',
  _ => at >= 32 ? 'code instruction ${(at - 32) ~/ 4}' : 'header',
};

int? _firstDifference(List<int> a, List<int> b) {
  final shared = a.length < b.length ? a.length : b.length;
  for (var at = 0; at < shared; at++) {
    if (a[at] != b[at]) return at;
  }
  return a.length == b.length ? null : shared;
}

/// The header fields where the two images disagree, e.g. `CellCount 5/8`.
List<String> _headerDiff(List<int> ours, List<int> corpus) {
  final a = ScriptDisassembler.readHeader(ours);
  final b = ScriptDisassembler.readHeader(corpus);
  final out = <String>[];
  void field(String name, int x, int y) {
    if (x != y) out.add('$name $x/$y');
  }

  field('Properties', a.properties, b.properties);
  field('CellCount', a.cellCount, b.cellCount);
  field('LocalCellCount', a.localCellCount, b.localCellCount);
  field('StackDepth', a.stackDepth, b.stackDepth);
  field('FunctionCount', a.functionCount, b.functionCount);
  field('LibraryCount', a.libraryCount, b.libraryCount);
  field('BindingCount', a.bindingCount, b.bindingCount);
  field('InstructionCount', a.instructionCount, b.instructionCount);
  field('DataCount', a.dataCount, b.dataCount);
  field('ConstantFileId', a.constantFileId, b.constantFileId);
  field('DescriptionLength', a.descriptionLength, b.descriptionLength);
  field('ConstantHash', a.constantHash, b.constantHash);
  return out;
}

/// The first instruction the two images disagree on, as `index: ours / corpus`.
String _codeDiff(List<int> ours, List<int> corpus) {
  String text(ScriptInstruction instruction) => instruction.parameterText.isEmpty
      ? instruction.mnemonic
      : '${instruction.mnemonic} ${instruction.parameterText}';
  final a = ScriptDisassembler.disassemble(ours).instructions;
  final b = ScriptDisassembler.disassemble(corpus).instructions;
  final shared = a.length < b.length ? a.length : b.length;
  for (var at = 0; at < shared; at++) {
    if (a[at].opcodeWord != b[at].opcodeWord ||
        a[at].parameterWord != b[at].parameterWord) {
      return '$at: ${text(a[at])} / ${text(b[at])}';
    }
  }
  if (a.length == b.length) return 'none';
  return '$shared: ${a.length > shared ? a[shared].mnemonic : 'end'} / '
      '${b.length > shared ? b[shared].mnemonic : 'end'}';
}

void main() {
  final corpus = {for (final c in loadFrozenCorpus()) c.name: c};

  test('the frozen corpus fixture is present', () {
    expect(
      corpus,
      isNotEmpty,
      reason:
          'the frozen corpus fixture is empty - re-sync test/fixtures/corpus from '
          'firmware/test/corpus',
    );
  });

  for (final c in _cases) {
    test('from text: ${c.name}', () {
      final frozen = corpus[c.name];
      if (c.text.isEmpty) {
        // The language has no form for this program; that is recorded, not compiled.
        expect(c.why, isNotEmpty);
        // ignore: avoid_print
        print(
          '${c.name.padRight(22)} not expressible'
          '${frozen == null ? ' (not in the frozen copy)' : ''} - ${c.why}',
        );
        return;
      }
      expect(frozen, isNotNull, reason: '${c.name} is not in the frozen corpus');
      final compile = compileScriptText(c.text);
      expect(
        compile.errors,
        isEmpty,
        reason: compile.diagnostics.map((d) => d.text).join('\n'),
      );
      final image = compile.compiled!.image;
      // The optimisation's measurement: the same text compiled with the passes off and on. A
      // corpus case is already minimal (each is a hand-assembled program's exact shape), so the
      // two counts are expected to agree; a case that drops is a fold the corpus's own program
      // allowed, and the grid row below still pins the image it compiles to.
      final plain = compileScriptText(c.text, optimize: false).compiled!;
      expect(
        compile.compiled!.report.instructionCount,
        lessThanOrEqualTo(plain.report.instructionCount),
        reason: 'no pass may add an instruction to ${c.name}',
      );
      final difference = _firstDifference(image, frozen!.image);
      final header = _headerDiff(image, frozen.image);
      final code = _codeDiff(image, frozen.image);

      // ignore: avoid_print
      print(
        '${c.name.padRight(22)} '
        'instr ${plain.report.instructionCount}/${compile.compiled!.report.instructionCount}, '
        'ours ${image.length.toString().padLeft(4)} B, '
        'corpus ${frozen.image.length.toString().padLeft(4)} B, '
        'code ${code == 'none' ? 'identical' : 'differs at $code'}, '
        'header [${header.join(', ')}]'
        '${difference == null ? '' : ', first byte $difference (${_label(difference)})'}'
        '${c.why.isEmpty ? '' : ' - ${c.why}'}',
      );

      // The instruction stream is the format reading; it is asserted where it matches.
      switch (c.name) {
        case 'add_nary':
          expect(code, 'none');
          expect(header, ['CellCount 5/8', 'LocalCellCount 5/8']);
        case 'if_true':
        case 'if_false':
          expect(code, 'none');
          expect(header, [
            'CellCount 2/4',
            'LocalCellCount 2/4',
            'StackDepth 1/2',
          ]);
        case 'loop_yield':
          expect(code, 'none');
          expect(header, ['CellCount 2/4', 'LocalCellCount 2/4']);
        case 'vector_add':
          expect(code, 'none');
          expect(header, ['CellCount 9/12', 'LocalCellCount 9/12']);
        case 'copy':
          // A copy's two addresses are literals (`Script.md:175`), the hand case's own encoding,
          // so the code region is identical: only the compile's declared cells differ.
          expect(code, 'none');
          expect(header, ['CellCount 4/6', 'LocalCellCount 4/6']);
          expect(difference, 2);
        case 'conversion':
          // Only IntToNumber has a source form; a number at an index site is refused.
          expect(code, '3: Halt / Push cell 1');
          expect(difference, 2);
        case 'div_zero':
          // The assignment stores its result; the hand case halts with it on the stack.
          expect(code, '3: Store cell 2 / Halt');
          expect(difference, 2);
        case 'call_two_args':
          // The call site pushes the frame base under the arguments and the callee pulls them in;
          // the hand case pushes the two words and adds them in place.
          expect(code, '0: PushImm imm 3 / Push cell 0');
          expect(difference, 2);
        default:
          fail('no expectation for ${c.name}');
      }
    });
  }

  test('the table has a row for every case the frozen copy holds', () {
    expect(
      _cases.where((c) => corpus.containsKey(c.name)).map((c) => c.name).toSet(),
      corpus.keys.toSet(),
      reason:
          'a re-synced case must get a row here: compiled from text, or not expressible with '
          'the reason it cannot be',
    );
  });

  test('the table names every case the firmware corpus holds', () {
    expect(
      _cases.map((c) => c.name).toSet(),
      _firmwareCorpusCases.toSet(),
      reason:
          'the corpus is twenty-three cases at firmware cf5dec1; a case the copy lacks is still '
          'a row, named with why the language cannot express it',
    );
  });

  test('every expressible case round-trips through the disassembler', () {
    for (final c in _cases.where((c) => c.text.isNotEmpty)) {
      final compiled = compileScriptText(c.text).compiled!;
      final decoded = ScriptDisassembler.disassemble(compiled.image);
      expect(
        decoded.instructions.map((i) => '${i.mnemonic} ${i.parameterWord}').toList(),
        compiled.instructions.map((i) => '${i.label} ${i.parameter}').toList(),
        reason: c.name,
      );
      expect(decoded.problems, isEmpty, reason: c.name);
    }
  });
}

/// The code region of [image]: the instructions behind the 32-byte header and the library table.
// ignore: unused_element
List<int> _code(List<int> image) {
  final header = ScriptDisassembler.readHeader(image);
  return image.sublist(header.codeOffset, header.codeEnd);
}
