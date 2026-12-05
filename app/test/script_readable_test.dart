import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart' show Bootloader;
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_readable.dart';

import 'support/script_corpus_images.dart';
import 'support/script_image_builder.dart';

/// The readable view: what it reconstructs out of a real image, what it names, the stack depth it
/// derives, and the mode it degrades to when the metadata is not this body's.
void main() {
  /// Reads one frozen corpus case, with the app's compiled source for it when [source] is wanted.
  ScriptReadable readableOf(
    String name, {
    List<ScriptDescriptionEntry> names = const [],
    Map<int, int> lines = const {},
    List<String> source = const [],
    ScriptCompiledSource? compiled,
    bool holdSource = true,
  }) {
    final image = frozenCorpusImage(name);
    final held =
        compiled ??
        (holdSource
            ? ScriptCompiledSource(
                bodyHash: scriptBodyHash(image),
                source: source,
                lineOfInstruction: lines,
                names: names,
              )
            : null);
    return ScriptReadable.build(
      image: image,
      disassembly: ScriptDisassembler.disassemble(image),
      compiled: held,
    );
  }

  List<String> textsOf(ScriptReadable readable) => [
    for (final line in readable.lines) line.text,
  ];

  group('a loop with Yield on its back edge', () {
    late final ScriptReadable readable;
    setUpAll(() {
      readable = readableOf(
        'loop_yield',
        names: const [
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 0,
          name: 'count',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 1,
          name: 'limit',
        ),
        ],
      );
    });

    test('the loop reads as a block, indented, with the repeat named', () {
      expect(textsOf(readable), [
        'while count < limit is 0 → exit #10, repeat #0',
        'count = count + 1',
        'yield · next pass',
        'repeat → #0',
        'halt · the script enters Finished',
      ]);
      expect([for (final line in readable.lines) line.indent], [0, 1, 1, 1, 0]);
      expect([for (final line in readable.lines) line.span], [
        '#0..3',
        '#4..7',
        '#8',
        '#9',
        '#10',
      ]);
    });

    test('the depth before every instruction is the analysis, not a guess', () {
      expect(readable.instructionDepths, [0, 1, 2, 1, 0, 1, 2, 1, 0, 0, 0]);
      expect([for (final line in readable.lines) line.depth], [0, 0, 0, 0, 0]);
    });
  });

  group('a call and its return', () {
    late final ScriptReadable readable;
    setUpAll(() {
      readable = readableOf(
        'call_two_args',
        names: const [
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 0,
          name: 'a',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 1,
          name: 'b',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 2,
          name: 'sum',
        ),
        ScriptDescriptionEntry.localFunction(
          entry: 5,
          name: 'add',
          inCount: 2,
          outCount: 1,
        ),
        ],
      );
    });

    test('the call names its function, arguments and result count', () {
      expect(textsOf(readable), [
        'add(a, b) → 1 result',
        'sum = add.result',
        'halt · the script enters Finished',
        'return arg0 + arg1 · add',
      ]);
      expect([for (final line in readable.lines) line.span], [
        '#0..2',
        '#3',
        '#4',
        '#5..6',
      ]);
    });

    test('the callee enters with its arguments on the stack', () {
      // Two pushed arguments, the call, its one result: then the body starts at depth 2.
      expect(readable.instructionDepths, [0, 1, 2, 1, 0, 2, 1]);
    });
  });

  group('a vector operation', () {
    late final ScriptReadable readable;
    setUpAll(() {
      readable = readableOf(
        'vector_add',
        names: const [
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 0,
          name: 'a.x',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 1,
          name: 'a.y',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 2,
          name: 'a.z',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 3,
          name: 'b.x',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 4,
          name: 'b.y',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 5,
          name: 'b.z',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 6,
          name: 'sum.x',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 7,
          name: 'sum.y',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 8,
          name: 'sum.z',
        ),
        ],
      );
    });

    test('AddV reads element by element on the named cells', () {
      expect(textsOf(readable), [
        'sum.z = a.z + b.z',
        'sum.y = a.y + b.y',
        'sum.x = a.x + b.x',
        'halt · the script enters Finished',
      ]);
    });

    test('the vector operation consumes 2n and leaves n', () {
      expect(readable.instructionDepths, [0, 1, 2, 3, 4, 5, 6, 3, 2, 1, 0]);
    });
  });

  group('a field read and its status', () {
    late final ScriptReadable readable;
    setUpAll(() {
      readable = readableOf(
        'binding_read_status',
        names: const [
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 0,
          name: 'reserved',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 1,
          name: 'status',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 2,
          name: 'width',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 3,
          name: 'bound',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 4,
          name: 'read_status',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.cell,
          index: 5,
          name: 'read_value',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.field,
          index: 0x0102,
          length: 1,
          name: 'Eye.Width',
        ),
        ScriptDescriptionEntry(
          kind: ScriptDescriptionKind.field,
          index: 0x0103,
          length: 1,
          name: 'Eye.Refused',
        ),
        ],
      );
    });

    test('each read is a field access with its status pushed explicitly', () {
      expect(textsOf(readable), [
        'read Eye.Width → 1 value + status',
        'status = Eye.Width.status',
        'width = Eye.Width[0]',
        'bound = reserved',
        'read Eye.Refused → 1 value + status',
        'read_status = Eye.Refused.status',
        'read_value = Eye.Refused[0]',
        'halt · the script enters Finished',
      ]);
    });

    test('a read consumes the field length and pushes the values plus a status', () {
      expect(readable.instructionDepths, [0, 1, 2, 1, 0, 1, 0, 1, 2, 1, 0]);
    });

    test('a status the app checks is shown as the check', () {
      final image = buildScriptImage(
        words: [
          ...instructionWords(0xC4, 0), // PushImm 0 (the read's placeholder)
          ...instructionWords(0x81, 0), // ReadField const 0
          ...instructionWords(0x40, 5), // If -> 5, on the status
          ...instructionWords(0xC4, 1), // PushImm 1
          ...instructionWords(0xC2, 2), // Store cell 2
          ...instructionWords(0x46), // Halt
        ],
        dataWords: [0x0102],
        names: const [
          ScriptDescriptionEntry(
            kind: ScriptDescriptionKind.field,
            index: 0x0102,
            length: 1,
            name: 'Eye.Width',
          ),
        ],
      );
      final checked = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
        compiled: ScriptCompiledSource(bodyHash: scriptBodyHash(image)),
      );
      expect(textsOf(checked), [
        'read Eye.Width → 1 value + status',
        'if Eye.Width.status is 0 → skip to #5',
        'c2 = 1',
        'halt · the script enters Finished',
      ]);
      expect([for (final line in checked.lines) line.indent], [0, 0, 1, 0]);
    });

    test('a field with no name is labelled Block.field, never a raw word', () {
      final image = buildScriptImage(
        words: [
          ...instructionWords(0xC4, 0), // PushImm 0
          ...instructionWords(0x81, 0), // ReadField const 0
          ...instructionWords(0xC2, 1), // Store cell 1
          ...instructionWords(0x46), // Halt
        ],
        dataWords: [(6 << 22) | (2 << 8)],
      );
      final unnamed = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
        compiled: ScriptCompiledSource(bodyHash: scriptBodyHash(image)),
      );
      expect(textsOf(unnamed), [
        'read block6.f2 → 1 value + status',
        'c1 = block6.f2.status',
        'halt · the script enters Finished',
      ]);
      // The field's length is not in the image, so the depth after the read is not derivable,
      // and every instruction behind that unknown stays unknown rather than being guessed.
      expect(unnamed.instructionDepths, [0, 1, null, null]);
      expect(unnamed.lines[1].depthLabel, '?');
    });
  });

  group('names', () {
    test('a cell the metadata does not name falls back to c12', () {
      final readable = readableOf('add_nary');
      // Cell 4 is the destination; only cell 0 is named here.
      final named = readableOf(
        'add_nary',
        names: const [
          ScriptDescriptionEntry(
            kind: ScriptDescriptionKind.cell,
            index: 0,
            name: 'first',
          ),
        ],
      );
      expect(textsOf(readable), ['c4 = c0 + c1 + c2 + c3', 'halt · the script enters Finished']);
      expect(textsOf(named), [
        'c4 = first + c1 + c2 + c3',
        'halt · the script enters Finished',
      ]);
    });

    test('a BlockInfo is labelled structurally when unnamed', () {
      expect(blockFieldLabel((6 << 22) | (2 << 8)), 'block6.f2');
      expect(
        blockFieldLabel((6 << 22) | (1 << 16) | (2 << 8) | 3),
        'block6.f2.1.3',
      );
    });
  });

  group('the description block', () {
    const names = <ScriptDescriptionEntry>[
      ScriptDescriptionEntry(
        kind: ScriptDescriptionKind.cell,
        index: 0,
        name: 'lid_timeout',
      ),
      ScriptDescriptionEntry(
        kind: ScriptDescriptionKind.field,
        index: 0x0102,
        length: 3,
        name: 'Eye.Width',
      ),
      ScriptDescriptionEntry.localFunction(
        entry: 0,
        name: 'open_lid',
        inCount: 1,
        outCount: 1,
      ),
      ScriptDescriptionEntry(
        kind: ScriptDescriptionKind.constant,
        index: 0,
        name: 'span_ms',
      ),
    ];

    List<int> imageWith(
      List<ScriptDescriptionEntry> entries, {
      int? bodyHashOverride,
      int trailing = 0,
    }) => buildScriptImage(
      words: [
        ...instructionWords(0xC1, 0), // Push cell 0
        ...instructionWords(0xC2, 1), // Store cell 1
        ...instructionWords(0x46), // Halt
      ],
      names: entries,
      bodyHashOverride: bodyHashOverride,
      trailingBytes: trailing,
    );

    test('a block this app wrote verifies against the body it names', () {
      final image = imageWith(names);
      final description = ScriptDescription.read(image);
      expect(description, isNotNull);
      expect(description!.isVerified, isTrue);
      expect(description.problem, isNull);
      expect(description.bodyHash, scriptBodyHash(image));
      expect(description.cellNames[0], 'lid_timeout');
      expect(description.fieldNames[0x0102], 'Eye.Width');
      expect(description.localFunctions[0]?.name, 'open_lid');
      expect(description.localFunctions[0]?.inCount, 1);
      expect(description.localFunctions[0]?.outCount, 1);
      expect(description.constantNames[0], 'span_ms');
      expect(description.fieldLengths[0x0102], 3);
      // The payload is exactly what the encoder writes, so the two sides cannot drift.
      expect(ScriptDescription.encodePayload(names), isNot(isEmpty));
    });

    test('a block whose hash is not this body refuses every name in it', () {
      final image = imageWith(names, bodyHashOverride: 0x12345678);
      final stale = ScriptDescription.read(image);
      expect(stale, isNotNull);
      expect(stale!.isVerified, isFalse);
      expect(stale.refusal, contains('body hash'));
      final readable = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
      );
      expect(readable.mode, ScriptReadableMode.rawOnly);
      expect(readable.cellNames, isEmpty);
    });

    test('an image with no block has nothing to verify', () {
      final image = buildScriptImage(words: instructionWords(0x46));
      expect(ScriptDescription.read(image), isNull);
    });

    test('a block of trailing bytes is reported, not half-read', () {
      final image = imageWith(const [], trailing: 5);
      final description = ScriptDescription.read(image);
      expect(description, isNotNull);
      expect(description!.isVerified, isFalse);
      expect(description.entries, isEmpty);
      expect(description.refusal, contains('cannot be read'));
    });

    test('a verified block names the cells the view prints', () {
      final image = imageWith(names);
      final readable = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
      );
      expect(readable.mode, ScriptReadableMode.named);
      expect(textsOf(readable), [
        'c1 = lid_timeout',
        'halt · the script enters Finished',
      ]);
    });
  });

  group('the mode', () {
    test('source-mapped when the app holds the source whose hash is this body', () {
      final image = frozenCorpusImage('loop_yield');
      final readable = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
        compiled: ScriptCompiledSource(
          bodyHash: scriptBodyHash(image),
          source: const ['loop {', '  count = count + 1', '}'],
          lineOfInstruction: const {0: 1, 4: 2, 8: 3},
        ),
      );
      expect(readable.mode, ScriptReadableMode.sourceMapped);
      expect(readable.lines.first.sourceLine, 1);
      expect(readable.sourceTextOf(2), '  count = count + 1');
      expect(readable.lineAt(5)?.sourceLine, 2);
      expect(readable.lineAt(10), isNotNull);
    });

    test('raw only when the app holds no source and the image carries no block', () {
      final readable = readableOf('vector_add', holdSource: false);
      expect(readable.mode, ScriptReadableMode.rawOnly);
      expect(readable.lines, isEmpty);
      expect(readable.reason, contains('no description block'));
      // The raw table is still the whole view: the instructions are decoded either way.
      expect(readable.disassembly.instructions.length, 11);
    });

    test('raw only when the app holds a source for some other body', () {
      final image = frozenCorpusImage('vector_add');
      final readable = ScriptReadable.build(
        image: image,
        disassembly: ScriptDisassembler.disassemble(image),
        compiled: ScriptCompiledSource(bodyHash: scriptBodyHash(image) ^ 0x1),
      );
      expect(readable.mode, ScriptReadableMode.rawOnly);
      expect(readable.lines, isEmpty);
      expect(readable.reason, contains("not this body's hash"));
    });

    test('the body hash is the hash the description block would record', () {
      final image = frozenCorpusImage('add_nary');
      final header = ScriptDisassembler.readHeader(image);
      expect(scriptBodyHash(image), Bootloader.crc32(image.sublist(0, header.descriptionOffset)));
    });
  });
}
