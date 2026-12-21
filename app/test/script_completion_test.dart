import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_ast.dart';
import 'package:tamuapp/core/script_completion.dart';
import 'package:tamuapp/core/script_scope.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/types.dart';

/// The setup the table is written against: two blocks, four fields, one of them a two-key record.
///
/// It is a *stand-in* for a device's own block list: the engine reads whatever setup it is given,
/// and `scriptSetupFromDevice` is what turns a loaded device into one (tested below).
const _setup = ScriptSetup(
  blocks: [
    ScriptSetupBlock(
      name: 'Panel',
      fields: [
        ScriptSetupField(name: 'Tint', type: ScriptType.vector(3)),
        ScriptSetupField(name: 'Frame', type: ScriptType.number()),
        ScriptSetupField(
          name: 'Sample',
          type: ScriptType.vector(2),
          keys: [ScriptType.number(), ScriptType.number()],
        ),
      ],
    ),
    ScriptSetupBlock(
      name: 'Lux_value',
      fields: [ScriptSetupField(name: 'Reading', type: ScriptType.number())],
    ),
  ],
);

/// The field metadata the compile resolves `@Panel.Frame` against, keyed the way the compile
/// looks a name up (`foldScriptName(ref.text)`).
final _fields = <String, ScriptFieldBinding>{
  'Panel.Frame': const ScriptFieldBinding(
    target: (12 << 22) | (0 << 16) | (2 << 8),
    name: 'Panel.Frame',
    type: 6,
    size: 4,
  ),
};

/// One row of the acceptance table: a document with the caret marked, the exact items expected,
/// and - where the row is a whole program once completed - the label whose insertion must compile.
class _Case {
  const _Case(
    this.name,
    this.marked,
    this.labels, {
    this.setup = _setup,
    this.note,
    this.compiles,
  });

  final String name;
  final String marked;
  final List<String> labels;
  final ScriptSetup setup;
  final String? note;

  /// The item that completes the row's document into a program the compiler accepts. The last
  /// test in this file inserts it and compiles, which is what ties a suggestion to the compiler.
  final String? compiles;

  String get document => marked.replaceFirst('|', '');
  int get caret => marked.indexOf('|');
}

const _table = <_Case>[
  // --- a type in a declaration ------------------------------------------------------------
  _Case(
    'type after const, with a struct declared above',
    'struct frame:\n\tnumber x\n\tnumber y\nconst | x = 1\nnumber q = x\n',
    ['bool', 'colour', 'index', 'number', 'uint32', 'unknown', 'frame'],
    compiles: 'number',
  ),
  _Case(
    'type at the start of a line',
    'number a = 1\n| q = 1\nnumber b = q\n',
    ['bool', 'colour', 'index', 'number', 'uint32', 'unknown'],
    compiles: 'number',
  ),

  // --- a value in an expression -----------------------------------------------------------
  _Case(
    'value names, in declaration order, then the literals',
    'number total = 0\nnumber a = 1\ntotal = | + a\n',
    ['total', 'a', 'true', 'false'],
    compiles: 'total',
  ),
  _Case(
    'a nearer block shadows the name outside it, and the shadowed one is not offered',
    'number value = 1\nif (true):\n\tnumber value = 2\n\tnumber out = |\n',
    ['value', 'true', 'false'],
    compiles: 'value',
  ),
  _Case(
    'a block variable is out of scope below its block',
    'if (true):\n\tindex i = 0\nnumber n = |\n',
    ['true', 'false'],
  ),
  _Case(
    'a function parameter is a value inside its body',
    '() fn note(number level):\n\tnumber copy = |\n',
    ['level', 'true', 'false'],
    compiles: 'level',
  ),

  // --- a condition ------------------------------------------------------------------------
  _Case(
    'a condition offers the bool values only',
    'bool ready = true\nnumber count = 0\nif (|):\n\tnumber x = 1\n',
    ['ready', 'true', 'false'],
    compiles: 'ready',
  ),
  _Case(
    'a while condition offers its bool values',
    'bool ready = true\nbool done = false\nwhile (|):\n\tnumber x = 1\n',
    ['ready', 'done', 'true', 'false'],
  ),

  // --- a member ---------------------------------------------------------------------------
  _Case(
    'a vector has size, sum and dot',
    'vector<3> v = [1, 2, 3]\nnumber s = v.|\n',
    ['size()', 'sum()', 'dot()'],
    compiles: 'sum()',
  ),
  _Case(
    'a matrix has rows and cols',
    'matrix<2, 3> m = [[1, 2, 3], [4, 5, 6]]\nindex r = m.|\n',
    ['rows()', 'cols()'],
    compiles: 'rows()',
  ),
  _Case(
    'a number has floor, ceil and round',
    'number n = 1.5\nnumber f = n.|\n',
    ['floor()', 'ceil()', 'round()'],
    compiles: 'floor()',
  ),
  _Case(
    'an alias takes its member list from the setup field it links',
    'tint := @Panel.Tint\nnumber s = tint.|\n',
    ['size()', 'sum()', 'dot()'],
  ),
  _Case(
    'a value with no member is offered none',
    'index i = 0\nnumber n = i.|\n',
    [],
    note: ScriptCompletionNotes.noMember,
  ),

  // --- an operator ------------------------------------------------------------------------
  _Case(
    'a bool takes the logical and equality operators',
    'bool a = true\nbool b = false\nbool c = a | b\n',
    ['&&', '||', '==', '!='],
    compiles: '&&',
  ),
  _Case(
    'a number takes the comparisons and the arithmetic operators',
    'number a = 1\nnumber b = 2\nnumber c = a | b\n',
    ['==', '!=', '<', '<=', '>', '>=', '+', '-', '*', '/'],
    compiles: '+',
  ),
  _Case(
    'a vector takes the scalable operators and the elementwise pair',
    'vector<3> v = [1, 2, 3]\nvector<3> w = v | 2\n',
    ['+', '-', '.*', './'],
    compiles: '+',
  ),

  // --- a subscript ------------------------------------------------------------------------
  _Case(
    'a vector offers its own indices and never its length',
    'vector<3> v = [1, 2, 3]\nnumber e = v[|]\n',
    ['0', '1', '2'],
    compiles: '1',
  ),
  _Case(
    'a matrix offers its rows first',
    'matrix<2, 3> m = [[1, 2, 3], [4, 5, 6]]\nnumber e = m[|, 1]\n',
    ['0', '1'],
    compiles: '1',
  ),

  // --- a register reference ---------------------------------------------------------------
  _Case(
    'after @ the setup\'s blocks are offered, in the device\'s order',
    'number x = 0\nx = @|\n',
    ['Panel', 'Lux_value'],
  ),
  _Case(
    'after @ a block and a dot, that block\'s fields are offered',
    'number x = 0\nx = @Panel.|\n',
    ['Tint', 'Frame', 'Sample'],
  ),
  _Case(
    'with no setup, no block is invented',
    'number x = 0\nx = @|\n',
    [],
    setup: ScriptSetup(),
    note: ScriptCompletionNotes.noSetup,
  ),

  // --- the field a := links ---------------------------------------------------------------
  _Case(
    'after := every field the setup offers, in the device\'s order',
    'l := |\n',
    ['@Panel.Tint', '@Panel.Frame', '@Panel.Sample', '@Lux_value.Reading'],
    compiles: null,
  ),
  _Case(
    'after := a struct narrows the fields to a record of its own keys and types',
    'struct s:\n\tnumber left\n\tnumber right\ns := |\n',
    ['@Panel.Sample'],
  ),

  // --- the two absences --------------------------------------------------------------------
  _Case(
    'after use there is no library path to offer',
    'use |\nnumber x = 1\n',
    [],
    note: ScriptCompletionNotes.noLibrary,
  ),
  _Case(
    'a caret in a comment completes nothing',
    'number x = 1 // a note |\n',
    [],
    note: ScriptCompletionNotes.inComment,
  ),
  _Case(
    'a caret in a number completes nothing',
    'number x = 1|2\n',
    [],
    note: ScriptCompletionNotes.inLiteral,
  ),
];

void main() {
  group('the completion table: (document, caret) -> items', () {
    for (final row in _table) {
      test(row.name, () {
        final marked = row.marked;
        expect(
          '|'.allMatches(marked).length,
          1,
          reason: 'each row marks exactly one caret',
        );
        final result = scriptCompletionAt(
          row.document,
          row.caret,
          setup: row.setup,
        );
        // The exact list, order included: the acceptance is a table, not a screenshot.
        expect(result.labels, row.labels);
        if (row.note != null) expect(result.note, row.note);
      });
    }
  });

  test('the replacement range is the partial word, never the line', () {
    // `tot` is the partial word: the range must cover it and nothing else.
    const marked = 'number total = 0\ntotal = tot| + 1\n';
    final document = marked.replaceFirst('|', '');
    final result = scriptCompletionAt(document, marked.indexOf('|'), setup: _setup);
    expect(result.site, ScriptCompletionSite.value);
    expect(document.substring(result.start, result.end), 'tot');
    final total = result.items.firstWhere((item) => item.label == 'total');
    expect(
      result.applied(document, total),
      'number total = 0\ntotal = total + 1\n',
    );
  });

  test('a caret at the end of a word replaces the whole word, not just the tail', () {
    const marked = 'number total = 0\ntotal = tota|\n';
    final document = marked.replaceFirst('|', '');
    final result = scriptCompletionAt(document, marked.indexOf('|'), setup: _setup);
    expect(document.substring(result.start, result.end), 'tota');
    expect(result.labels, contains('total'));
  });

  test('nothing is suggested inside a comment, and the note names why', () {
    final result = scriptCompletionAt(
      'number x = 1 // total\n',
      13,
      setup: _setup,
    );
    expect(result.items, isEmpty);
    expect(result.note, ScriptCompletionNotes.inComment);
  });

  test('the setup a device reports is the one the completion reads', () {
    final setup = scriptSetupFromDevice(
      blocks: const [
        (type: 0x0B, name: 'BLE Settings'),
        (type: 0x04, name: 'PWM output'),
      ],
      layout: const {
        0x04: [
          (field: 0, size: 4, type: 6),
          (field: 1, size: 4, type: 6),
        ],
      },
    );
    expect([for (final block in setup.blocks) block.name], [
      'BLE_Settings',
      'PWM_output',
    ]);
    expect(
      [for (final field in setup.block('PWM_output')!.fields) field.name],
      ['Frequency', 'Duty'],
    );
    const marked = 'f := @PWM_output.|\n';
    final result = scriptCompletionAt(
      marked.replaceFirst('|', ''),
      marked.indexOf('|'),
      setup: setup,
    );
    expect(result.labels, ['Frequency', 'Duty']);
  });

  test('a Uint32 row is offered as uint32, not as a one-cell vector', () {
    // The reader that turns the device's layout into the editor's setup predates `uint32` as a
    // script type: it fell through to the `vector<n>` default, so the field PWM's `Duty` row (a
    // `Uint32`) was offered as `vector<1>` - a type the field does not have, and one the compile
    // refuses a comparison against (`_aliasTypeView` reads it as `uint32`).
    final setup = scriptSetupFromDevice(
      blocks: const [(type: 0x04, name: 'PWM output')],
      layout: const {
        0x04: [(field: 1, size: 4, type: 0x0E)],
      },
    );
    final duty = setup.field('PWM_output', 'Duty')!;
    expect(duty.type.kind, ScriptTypeKind.uint32);
    expect(duty.type.text, 'uint32');
  });

  test(
    'every row that completes a program compiles at the compiler\'s own gate',
    () {
      // The tie between the two: the label a row says finishes its program is inserted, and the
      // same `compileScriptDocument` the upload runs must accept the result. A suggestion the
      // compiler would refuse fails here.
      for (final row in _table) {
        final label = row.compiles;
        if (label == null) continue;
        final result = scriptCompletionAt(
          row.document,
          row.caret,
          setup: row.setup,
        );
        final item = result.items.firstWhere(
          (candidate) => candidate.label == label,
          orElse: () => fail('${row.name}: `$label` is not offered'),
        );
        final filled = result.applied(row.document, item);
        final compile = compileScriptDocument(filled, fields: _fields);
        expect(
          compile.ok,
          isTrue,
          reason:
              '${row.name}: `$label` filled the document as\n$filled\nand the compiler refused: '
              '${compile.refusalText}',
        );
      }
    },
  );

  test('a completion item carries the kind the pane colours it with', () {
    const typeMarked = 'number a = 1\nconst | x = 1\n';
    final types = scriptCompletionAt(
      typeMarked.replaceFirst('|', ''),
      typeMarked.indexOf('|'),
    );
    expect(types.site, ScriptCompletionSite.type);
    expect(types.items.first.kind, ScriptCompletionKind.type);

    const memberMarked = 'vector<3> v = [1, 2, 3]\nnumber s = v.|\n';
    final members = scriptCompletionAt(
      memberMarked.replaceFirst('|', ''),
      memberMarked.indexOf('|'),
      setup: _setup,
    );
    expect(members.items.first.kind, ScriptCompletionKind.member);
    expect(members.items.first.detail, 'vector<3> · size');
  });

  test('the kind of a register item is a block, and of an alias field a field', () {
    const blockMarked = 'x = @|\n';
    final block = scriptCompletionAt(
      blockMarked.replaceFirst('|', ''),
      blockMarked.indexOf('|'),
      setup: _setup,
    );
    expect(block.items.first.kind, ScriptCompletionKind.block);
    expect(block.site, ScriptCompletionSite.registerBlock);

    const fieldMarked = 'x = @Panel.|\n';
    final field = scriptCompletionAt(
      fieldMarked.replaceFirst('|', ''),
      fieldMarked.indexOf('|'),
      setup: _setup,
    );
    expect(field.items.first.kind, ScriptCompletionKind.field);
    expect(field.site, ScriptCompletionSite.registerField);
  });

  test('the setup from a device maps a field\'s declared type, cells included', () {
    final setup = scriptSetupFromDevice(
      blocks: const [(type: 0x08, name: 'Resistive measurement')],
      layout: const {
        0x08: [
          (field: 0, size: 4, type: 6),
          (field: 3, size: 4, type: 6),
          (field: 4, size: 8, type: 6),
        ],
      },
    );
    final fields = setup.block('Resistive_measurement')!.fields;
    expect(fields[0].type, const ScriptType.number());
    // A field with two 4-byte cells is a vector<2>, exactly as the compile reads it.
    expect(fields[4].type, const ScriptType.vector(2));
    expect(DataType.number.value, 6);
  });

  // The lexer's `decimal` kind spells a fraction too, and the type reader used to run
  // `int.parse` on a `vector<n>`/`matrix<r, c>` length. The editor asks on every caret move, so
  // these documents must answer with a result at every offset - never an exception.
  group('a fractional length or subscript never ends the front end', () {
    const documents = [
      'vector<1.5> v = [1, 2]\nnumber s = v',
      'matrix<2, 1.5> m = [[1, 2], [3, 4]]\nnumber e = m',
      'vector<1. v = [1, 2]\nnumber s = v',
      'vector<3> v = [1, 2, 3]\nnumber s = v[1.5]',
    ];

    test('every caret of such a document answers with a result', () {
      for (final document in documents) {
        for (var caret = 0; caret <= document.length; caret++) {
          expect(
            () => scriptCompletionAt(document, caret, setup: _setup),
            returnsNormally,
            reason: 'caret $caret in\n$document',
          );
        }
      }
    });

    test('a type site whose length is a fraction is no type site at all', () {
      const marked = 'vector<1.5>| v = [1, 2]\nnumber s = 0\n';
      final result = scriptCompletionAt(
        marked.replaceFirst('|', ''),
        marked.indexOf('|'),
        setup: _setup,
      );
      // The fraction makes `scriptTypeAt` answer "no type here", so the caret is not offered the
      // five scalar type names (and nothing throws on the way).
      expect(result.site, isNot(ScriptCompletionSite.type));
      expect(result.labels, ['true', 'false']);
    });

    test('a member site on a name the fractional length failed to declare says so', () {
      const marked = 'vector<1.5> v = [1, 2]\nnumber s = v.|\n';
      final result = scriptCompletionAt(
        marked.replaceFirst('|', ''),
        marked.indexOf('|'),
        setup: _setup,
      );
      expect(result.items, isEmpty);
      expect(result.note, ScriptCompletionNotes.unknownSubject);
    });
  });

  // `int.parse` also throws on a literal past `int`'s range, which the lexer spells as an
  // ordinary `decimal` (`99999999999999999999`). The editor asks these readers on every caret
  // move, so such a document must answer at every offset, and a length that large is no type the
  // language has.
  group('a literal too large for int never ends the front end', () {
    const documents = [
      'vector<99999999999999999999> v = [1, 2]\nnumber s = v',
      'matrix<99999999999999999999, 2> m = [[1, 2]]\nnumber e = m',
      'matrix<2, 99999999999999999999> m = [[1, 2]]\nnumber e = m[0, 0]',
      'vector<3> v = [1, 2, 3]\nnumber s = v[99999999999999999999]',
      'vector<3> v = [1, 2, 3]\nnumber s = v[99999999999999999999.5]',
    ];

    test('every caret of such a document answers with a result', () {
      for (final document in documents) {
        for (var caret = 0; caret <= document.length; caret++) {
          expect(
            () => scriptCompletionAt(document, caret, setup: _setup),
            returnsNormally,
            reason: 'caret $caret in\n$document',
          );
        }
      }
    });

    test('a type site whose length is past int is no type site at all', () {
      const marked = 'vector<99999999999999999999>| v = [1, 2]\nnumber s = 0\n';
      final result = scriptCompletionAt(
        marked.replaceFirst('|', ''),
        marked.indexOf('|'),
        setup: _setup,
      );
      // The oversized length makes `scriptTypeAt` answer "no type here", so the caret is not
      // offered the five scalar type names (and nothing throws on the way).
      expect(result.site, isNot(ScriptCompletionSite.type));
      expect(result.labels, ['true', 'false']);
    });
  });

  test('completion after @r0 does not offer block names', () {
    // The setup carries blocks, so a register site would offer them - and the render space's head
    // is `r` and a number (`Script Language.md:27`), never a block name.
    for (final marked in [
      'x = @r0|\n',
      'x = @r0.|\n',
      'x = @r0.8|\n',
      'x = @r0.8.2|\n',
    ]) {
      final result = scriptCompletionAt(
        marked.replaceFirst('|', ''),
        marked.indexOf('|'),
        setup: _setup,
      );
      expect(
        result.site,
        ScriptCompletionSite.renderWord,
        reason: 'in $marked',
      );
      expect(result.labels, isEmpty, reason: 'in $marked');
      expect(result.note, ScriptCompletionNotes.renderWord, reason: 'in $marked');
      expect(
        result.items,
        isEmpty,
        reason: 'no block or field is legal after the render head',
      );
    }
    // A register reference at the same head is still the block site: `@Panel` is a block name.
    const markedBlock = 'x = @Panel|\n';
    final block = scriptCompletionAt(
      markedBlock.replaceFirst('|', ''),
      markedBlock.indexOf('|'),
      setup: _setup,
    );
    expect(block.site, ScriptCompletionSite.registerBlock);
    expect(block.labels, contains('Panel'));
  });
}
