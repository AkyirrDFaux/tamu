/// The compile step's proofs (Docs/Services/Script.md "Memory Layout", "Stack", "Emitted by the
/// App"): cell allocation, frame overlay, the stack proof, `Yield` at every back edge, the n-ary
/// and vector lowerings, conversion insertion, and the refusals.
///
/// The end-to-end case is not a fixture built for the test: it is xmas's own slot-0 script, read
/// off the core (`test/support/xmas_darkness.dart`), compiled and read back through the
/// disassembler.
library;

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/bootloader.dart' show Bootloader;
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart'
    show ScriptDescription, scriptBodyHash;
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_emitter.dart' hide scriptCellBudget;
import 'package:tamuapp/core/script_file.dart';
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/types.dart';

import 'support/xmas_darkness.dart';

ScriptDraftValue _value(
  String name,
  DataType type, {
  int? size,
  List<int> value = const [],
}) => ScriptDraftValue(
  name: name,
  type: type,
  size: size,
  value: value.isEmpty ? null : Uint8List.fromList(value),
);

ScriptSymbol _var(int i) => ScriptSymbol.variable(i);
ScriptSymbol _in(int i) => ScriptSymbol.input(i);
ScriptSymbol _out(int i) => ScriptSymbol.output(i);
ScriptSymbol _const(int i) => ScriptSymbol.constant(i);
ScriptSymbol _int(int v) => ScriptSymbol.predefine(preIndex, v);
ScriptSymbol _op(int v) => ScriptSymbol.predefine(preMathOp, v);

ScriptLine _line(
  List<ScriptSymbol> destinations,
  int category,
  int op, [
  List<ScriptSymbol> operands = const [],
]) => ScriptLine(
  destinations: destinations,
  instruction: ScriptSymbol.instruction(category, op),
  operands: operands,
);

ScriptLine _set(ScriptSymbol dest, List<ScriptSymbol> expression) =>
    _line([dest], catMath, 0, expression);

ScriptLine _while(List<ScriptSymbol> expression) =>
    _line(const [], catFlow, 1, expression);

ScriptLine _if(List<ScriptSymbol> expression) =>
    _line(const [], catFlow, 0, expression);

ScriptLine _end() => _line(const [], catFlow, 2);

ScriptLine _jump(int line) => _line(const [], catFlow, 3, [_int(line)]);

ScriptLine _nop() => _line(const [], catService, 4);

ScriptLine _halt() => _line(const [], catFlow, 6);

ScriptLine _readField(ScriptSymbol dest, int constant) =>
    _line([dest], catService, 1, [_const(constant)]);

ScriptLine _call(int function, [List<ScriptSymbol> args = const []]) {
  final line = ScriptLine.callTo(function);
  line.operands.addAll(args);
  return line;
}

ScriptDraft _draft({
  List<ScriptDraftValue> inputs = const [],
  List<ScriptDraftValue> outputs = const [],
  List<ScriptDraftValue> variables = const [],
  List<ScriptDraftValue> constants = const [],
  required List<ScriptLine> lines,
  List<ScriptFunction> functions = const [],
  int properties = 0,
}) => ScriptDraft(
  inputs: List.of(inputs),
  outputs: List.of(outputs),
  variables: List.of(variables),
  constants: List.of(constants),
  lines: List.of(lines),
  functions: List.of(functions),
  properties: properties,
);

void main() {
  group('the description block the compile writes', () {
    test('names each local function at its entry, with its counts', () {
      final fBody = [_nop()];
      final compiled = compileScript(
        _draft(
          lines: [_call(0), _halt()],
          functions: [ScriptFunction(name: 'blink', body: fBody)],
        ),
        functions: [
          ScriptCompileFunction(
            name: 'blink',
            body: fBody,
            inCount: 1,
            outCount: 1,
          ),
        ],
      );

      // The body states nothing about the function: no entry table, and `Call` names its first
      // instruction (`Script.md:238`, `:248`).
      expect(compiled.source.entryTable, isEmpty);
      final call = compiled.instructions.first;
      expect(call.label, 'Call');
      expect(call.parameter, compiled.functions.single.entry);

      final block = ScriptDescription.read(compiled.image);
      expect(block, isNotNull);
      expect(block!.isVerified, isTrue, reason: block.refusal ?? '');
      final function = block.localFunctions[compiled.functions.single.entry];
      expect(function?.name, 'blink');
      expect(function?.inCount, 1);
      expect(function?.outCount, 1);
    });

    test('a file with no local function carries no block at all', () {
      final compiled = compileScript(_draft(lines: [_halt()]));
      expect(compiled.functions, isEmpty);
      expect(ScriptDescription.read(compiled.image), isNull);
      expect(compiled.image, hasLength(36));
    });

    test('a function library writes its own entry table', () {
      final fBody = [_nop()];
      final compiled = compileScript(
        _draft(
          lines: [_call(0), _halt()],
          properties: 0x04,
          functions: [ScriptFunction(name: 'blink', body: fBody)],
        ),
        functions: [ScriptCompileFunction(name: 'blink', body: fBody)],
      );
      final header = ScriptDisassembler.readHeader(compiled.image);
      expect(header.isFunctionLibrary, isTrue);
      expect(header.functionCount, 1);
      final decoded = ScriptDisassembler.disassemble(compiled.image);
      expect(decoded.entries.single.entry, compiled.functions.single.entry);
    });
  });

  group('the Darkness switch, compiled from the device', () {
    late ScriptCompiled compiled;

    setUpAll(() {
      final draft = xmasDarknessDraft();
      compiled = compileScript(
        draft,
        fieldTypes: const {0: DataType.number, 1: DataType.number},
      );
    });

    test('the draft is the device script, not a fixture', () {
      final draft = xmasDarknessDraft();
      expect(draft.functionName, 'Darkness switch');
      expect(draft.lines, hasLength(20));
      expect(draft.variables.map((v) => v.name), ['lux', 'prev', 'same']);
      expect(draft.constants, hasLength(2));
      expect(draft.constants.every((c) => c.type == DataType.blockInfo), isTrue);
    });

    test('cells, data words and the stack are the script\'s own counts', () {
      final report = compiled.report;
      // Three variables, one cell each; the two BlockInfo constants are links, not data words.
      // The data section's five words are the const-folded Q16.16 literals (100.0, 1.0, 8.0,
      // 15.0, 50.0): each was an `IntToNumber` of an integer literal before the fold, and a
      // whole number in Q16.16 is above the 16-bit immediate, so it is a pooled word.
      expect(report.cellCount, 3);
      expect(report.localCellCount, 3);
      expect(report.dataWords, 5);
      expect(report.stackDepth, greaterThanOrEqualTo(1));
      expect(report.stackDepth, lessThanOrEqualTo(scriptStackCells));
      // The body is small: the loop is the only repeated region and it yields.
      expect(report.instructionCount, lessThan(scriptDispatchBudget));
      expect(report.passBudgetPeak, lessThan(scriptDispatchBudget));
    });

    test('the panel write is a field write of 100 as a Q16.16 number', () {
      final body = compiled.instructions;
      // The constant fold computed 100 as Q16.16 (65,536 x 100) at compile time, so the body
      // carries the word itself instead of an integer literal and the conversion that widened it.
      expect(body[0].label, 'PushConst');
      expect(compiled.source.constants[body[0].parameter], 100 << 16);
      expect(body[1].label, 'WriteField');
      // The access operand: link 1 (the PANEL_BRIGHT field, the draft's second
      // field constant) in the high byte, one cell in the low byte. No status.
      expect(body[1].parameter, 0x0101);
      expect(body[2].label, isNot('Drop'));
    });

    test('the lux read is a live field read with no status in front of the store', () {
      final at = compiled.instructions.indexWhere((i) => i.label == 'ReadField');
      expect(at, greaterThan(0));
      expect(compiled.instructions[at - 1].label, isNot('PushImm'));
      expect(compiled.instructions[at].parameter, 0x0001); // link 0, one cell
      expect(compiled.instructions[at + 1].label, 'Store');
      expect(compiled.instructions[at + 1].parameter, 0); // lux
    });

    test('the loop yields once at its back edge', () {
      final body = compiled.instructions;
      final jumps = [
        for (var i = 0; i < body.length; i++)
          if (body[i].label == 'Jump') i,
      ];
      expect(jumps, isNotEmpty);
      for (final at in jumps) {
        expect(body[at].parameter, lessThan(at), reason: 'a back edge');
        expect(body[at - 1].label, 'Yield', reason: 'one Yield before it');
      }
      // The loop is the only back edge; a pass ends at the Yield.
      final yielded = body.indexWhere((i) => i.label == 'Yield');
      expect(yielded, greaterThan(0));
    });

    test('the thresholds are Q16.16 values, converted on the way in', () {
      final body = compiled.instructions;
      // <= 15 and >= 50 compare a Number against a literal. Without the fold the literal is an
      // integer and the compile inserts the conversion; with it, the conversion is computed and
      // the comparison sees the Q16.16 word directly.
      expect(body.where((i) => i.label == 'LessOrEqual').length, 1);
      expect(body.where((i) => i.label == 'GreaterOrEqual').length, 1);
      final le = body.indexWhere((i) => i.label == 'LessOrEqual');
      expect(body[le - 1].label, 'PushConst');
      expect(compiled.source.constants[body[le - 1].parameter], 15 << 16);
      final ge = body.indexWhere((i) => i.label == 'GreaterOrEqual');
      expect(body[ge - 1].label, 'PushConst');
      expect(compiled.source.constants[body[ge - 1].parameter], 50 << 16);

      // The unoptimised compile of the same draft is where the conversion is an instruction.
      final plain = compileScript(
        xmasDarknessDraft(),
        fieldTypes: const {0: DataType.number, 1: DataType.number},
        optimize: false,
      );
      final plainBody = plain.instructions;
      final plainLe = plainBody.indexWhere((i) => i.label == 'LessOrEqual');
      expect(plainBody[plainLe - 1].label, 'IntToNumber');
      expect(plainBody[plainLe - 2].parameter, 15);
      final plainGe = plainBody.indexWhere((i) => i.label == 'GreaterOrEqual');
      expect(plainBody[plainGe - 1].label, 'IntToNumber');
      expect(plainBody[plainGe - 2].parameter, 50);
    });

    test('the image reads back as the emitted body', () {
      final image = compiled.image;
      final header = ScriptDisassembler.readHeader(image);
      expect(header.cellCount, compiled.report.cellCount);
      expect(header.stackDepth, compiled.report.stackDepth);
      expect(header.instructionCount, compiled.report.instructionCount);
      expect(header.dataCount, compiled.report.dataWords);
      final disassembly = ScriptDisassembler.disassemble(image);
      expect(disassembly.instructions, hasLength(compiled.instructions.length));
      for (var i = 0; i < compiled.instructions.length; i++) {
        expect(
          disassembly.instructions[i].mnemonic,
          compiled.instructions[i].label,
          reason: 'instruction $i',
        );
        expect(
          disassembly.instructions[i].parameterWord,
          compiled.instructions[i].parameter,
          reason: 'instruction $i parameter',
        );
      }
      // The field constants are links now, not BlockInfo data words; the five data words are the
      // folded Q16.16 literals, and the image carries exactly them.
      expect(
        disassembly.dataWords,
        [100 << 16, 1 << 16, 8 << 16, 15 << 16, 50 << 16],
      );
    });

    test('the image sets the encoding bit and keeps load-on-boot / run-on-load', () {
      final header = ScriptDisassembler.readHeader(compiled.image);
      expect(header.properties & 0x08, 0x08);
      expect(header.properties & 0x01, 0x01); // the draft's own properties
      expect(header.properties & 0x02, 0x02);
    });
  });

  group('cell allocation', () {
    test('a constant is a data word, and the data section lies inside the file '
        'hash', () {
      ScriptCompiled compile(List<int> bytes) => compileScript(
        _draft(
          constants: [_value('MAGIC', DataType.integer, value: bytes)],
          lines: [_halt()],
        ),
      );

      ScriptSource withDescription(ScriptCompiled compiled) => ScriptSource(
        cellCount: compiled.source.cellCount,
        localCellCount: compiled.source.localCellCount,
        stackDepth: compiled.source.stackDepth,
        instructions: compiled.source.instructions,
        constants: compiled.source.constants,
        bindings: compiled.source.bindings,
        loadOnBoot: compiled.source.loadOnBoot,
        runOnLoad: compiled.source.runOnLoad,
        slot: compiled.source.slot,
        description: const ScriptSourceDescription.payload([]),
      );

      final a = compile([0x78, 0x56, 0x34, 0x12]);
      final b = compile([0x79, 0x56, 0x34, 0x12]);
      expect(a.report.dataWords, 1);
      expect(a.report.cellCount, 0, reason: 'a constant is not a cell');

      final imageA = ScriptEmitter.emit(withDescription(a));
      final imageB = ScriptEmitter.emit(withDescription(b));
      final header = ScriptDisassembler.readHeader(imageA);
      expect(header.dataCount, 1);
      expect(header.constantHash, 0,
          reason: 'ConstantHash hashes the CON_XXX file; none is shared');
      // The data section sits between the code and the bindings, so it is
      // inside the description block's hash range (Script.md:279, :284).
      expect(header.dataEnd, header.bindingOffset);
      expect(header.dataEnd, lessThanOrEqualTo(header.descriptionOffset));
      expect(
        scriptBodyHash(imageA),
        Bootloader.crc32(imageA.sublist(0, header.descriptionOffset)),
      );
      expect(scriptBodyHash(imageA), isNot(scriptBodyHash(imageB)),
          reason: 'a changed data word changes the hash over the file');
    });
  });

  group('frame overlay', () {
    test('two sibling frames share cells, a callee does not', () {
      // main -> a, main -> b, a -> c. a and c are comparable, b reaches neither.
      final draft = _draft(
        variables: [_value('x', DataType.number)],
        lines: [_call(0), _call(1), _halt()],
        functions: [
          ScriptFunction(name: 'a', body: [_call(2), _line(const [], catFlow, 5)]),
          ScriptFunction(name: 'b', body: [_line(const [], catFlow, 5)]),
          ScriptFunction(name: 'c', body: [_line(const [], catFlow, 5)]),
        ],
      );
      final compiled = compileScript(
        draft,
        functions: [
          ScriptCompileFunction(
            name: 'a',
            body: [_call(2), _line(const [], catFlow, 5)],
            locals: 2,
          ),
          ScriptCompileFunction(
            name: 'b',
            body: [_line(const [], catFlow, 5)],
            locals: 3,
          ),
          ScriptCompileFunction(
            name: 'c',
            body: [_line(const [], catFlow, 5)],
            locals: 1,
          ),
        ],
      );
      final frames = {
        for (final f in compiled.report.frames) f.name: f,
      };
      expect(frames['a']!.base, frames['b']!.base,
          reason: 'a and b cannot reach each other');
      expect(frames['a']!.sharedWith, contains('b'));
      expect(frames['c']!.base, isNot(frames['a']!.base),
          reason: 'c is called by a, so a frame of c is live while a is');
      // The shared range is the larger of the two frames.
      expect(frames['c']!.base, frames['a']!.base + 3);
      expect(compiled.report.cellCount, 1 + 3 + 1);
    });
  });

  group('the stack proof', () {
    List<ScriptSymbol> chain(int operands) => [
      for (var i = 0; i < operands; i++) ...[
        if (i > 0) _op(0),
        _int(1),
      ],
    ];

    ScriptDraft deep(int operands) => _draft(
      variables: [_value('v', DataType.number)],
      lines: [_call(0), _halt()],
      functions: [
        ScriptFunction(
          name: 'f',
          body: [
            _set(_var(0), chain(operands)),
            _line(const [], catFlow, 5),
          ],
        ),
      ],
    );

    /// `main` passes one argument to `f`, which passes one to `g`; `g`'s body pushes [gCells].
    ///
    /// [calleeFirst] declares `g` before `f`, so the caller's body sits *before* its callee's in
    /// the file: the proof must follow the call graph, not the body order.
    ScriptCompiled compileChain({required bool calleeFirst, required int gCells}) {
      final gBody = [
        _set(_var(0), chain(gCells)),
        _line(const [], catFlow, 5),
      ];
      final fBody = [
        _call(calleeFirst ? 0 : 1, [_int(1)]),
        _line(const [], catFlow, 5),
      ];
      final bodies = {'f': fBody, 'g': gBody};
      final order = calleeFirst ? const ['g', 'f'] : const ['f', 'g'];
      // The stack proof is measured on the LOWERING, not on the optimised stream: `chain` pushes
      // literals, and a constant fold would legitimately collapse them into one push, which is a
      // smaller proven depth than the arithmetic this test states.
      return compileScript(
        _draft(
          variables: [_value('v', DataType.number)],
          lines: [
            _call(calleeFirst ? 1 : 0, [_int(1)]),
            _halt(),
          ],
          functions: [
            for (final n in order) ScriptFunction(name: n, body: bodies[n]!),
          ],
        ),
        functions: [
          for (final n in order)
            ScriptCompileFunction(name: n, body: bodies[n]!, inCount: 1),
        ],
        optimize: false,
      );
    }

    test('a peak of exactly 32 is accepted and written to the header', () {
      final compiled = compileScript(
        deep(32),
        functions: [
          ScriptCompileFunction(
            name: 'f',
            body: [
              _set(_var(0), chain(32)),
              _line(const [], catFlow, 5),
            ],
          ),
        ],
      );
      expect(compiled.report.stackDepth, scriptStackCells);
      expect(compiled.report.peakFunction, 'f');
      // The header's `StackDepth`, a uint8 at offset 6 (`Script.md:240`).
      expect(compiled.image[6], scriptStackCells);
    });

    test('a peak of 33 is refused with the function and the depth named', () {
      expect(
        () => compileScript(
          deep(33),
          functions: [
            ScriptCompileFunction(
              name: 'f',
              body: [
                _set(_var(0), chain(33)),
                _line(const [], catFlow, 5),
              ],
            ),
          ],
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.overStackDepth)
              .having((e) => e.item, 'item', 33)
              .having((e) => e.problem, 'problem', contains('"f"'))
              .having((e) => e.problem, 'problem', contains('33'))
              .having((e) => e.text, 'text', contains('SCRIPT_COMPILE_OVER_STACK')),
        ),
      );
    });

    test('a call adds the callee peak above the caller stack', () {
      final body = [
        _set(_var(0), [_var(0), _op(0), _int(1)]),
        _line(const [], catFlow, 5),
      ];
      final compiled = compileScript(
        _draft(
          variables: [_value('v', DataType.number)],
          lines: [
            _call(0, [_var(0)]),
            _halt(),
          ],
          functions: [ScriptFunction(name: 'f', body: body)],
        ),
        functions: [
          ScriptCompileFunction(
            name: 'f',
            body: body,
            inCount: 1,
            outCount: 0,
          ),
        ],
      );
      // The argument is on the stack when f runs, so its own peak is above the caller's.
      expect(compiled.report.stackDepth, 3);
      expect(compiled.report.peakFunction, 'f');
    });

    test('a call chain accumulates caller and callee depth, in either body order', () {
      for (final calleeFirst in [true, false]) {
        final compiled = compileChain(calleeFirst: calleeFirst, gCells: 4);
        // g: its entry argument plus 4 pushes = 5. f: 2 at the call, less the one it pops, plus
        // g's 5 = 6. main: 1 - 1 + 6 = 6.
        expect(compiled.report.stackDepth, 6, reason: 'calleeFirst: $calleeFirst');
        expect(compiled.image[6], 6, reason: 'calleeFirst: $calleeFirst');
        // The depth is reached inside g, so g is the function named.
        expect(compiled.report.peakFunction, 'g', reason: 'calleeFirst: $calleeFirst');
        final frames = {for (final f in compiled.report.frames) f.name: f};
        expect(frames['g']!.peakDepth, 5);
        expect(frames['f']!.callPeakDepth, 6);
        expect(frames['main']!.callPeakDepth, 6);
      }
    });

    test('a call chain over the limit is refused naming the callee and the depth', () {
      // g's own body peaks at 32, which is legal on its own; f's argument above it makes 33.
      for (final calleeFirst in [true, false]) {
        expect(
          () => compileChain(calleeFirst: calleeFirst, gCells: 31),
          throwsA(
            isA<ScriptCompileRefused>()
                .having((e) => e.fault, 'fault', ScriptCompileFault.overStackDepth)
                .having((e) => e.item, 'item', 33)
                .having((e) => e.problem, 'problem', contains('"g"'))
                .having((e) => e.problem, 'problem', contains('33')),
          ),
          reason: 'calleeFirst: $calleeFirst',
        );
      }
    });
  });

  group('Yield at the back edge', () {
    test('a While yields before its jump and the jump returns to the header', () {
      final compiled = compileScript(
        _draft(
          variables: [_value('i', DataType.number)],
          lines: [
            _while([_int(1)]),
            _set(_var(0), [_var(0), _op(0), _int(1)]),
            _end(),
            _halt(),
          ],
        ),
      );
      final body = compiled.instructions;
      final jump = body.lastIndexWhere((i) => i.label == 'Jump');
      expect(jump, greaterThan(0));
      expect(body[jump - 1].label, 'Yield');
      // The target is the condition code's PushImm, which starts the loop.
      expect(body[jump].parameter, 0);
      expect(body[body[jump].parameter].label, 'PushImm');
      expect(compiled.report.passBudgetPeak, lessThan(20));
    });

    test('a loop costs exactly one Yield plus its closing Jump over the same block as an If', () {
      // The same block, once guarded and once looped: the only difference is the back edge.
      final block = [_set(_var(0), [_var(0), _op(0), _int(1)])];
      final guarded = compileScript(
        _draft(
          variables: [_value('i', DataType.number)],
          lines: [_if([_int(1)]), ...block, _end(), _halt()],
        ),
      );
      final loop = compileScript(
        _draft(
          variables: [_value('i', DataType.number)],
          lines: [_while([_int(1)]), ...block, _end(), _halt()],
        ),
      );
      final blockBody = guarded.instructions;
      final body = loop.instructions;
      expect(blockBody.where((i) => i.label == 'Yield'), isEmpty);
      expect(body.where((i) => i.label == 'Yield'), hasLength(1));
      // Instruction accounting: the loop is the block plus one Yield and one Jump, and the
      // header's own count says the same.
      expect(body.length, blockBody.length + 2);
      expect(loop.report.instructionCount, blockBody.length + 2);
      final jump = body.lastIndexWhere((i) => i.label == 'Jump');
      expect(
        body.sublist(jump - 1, jump + 1).map((i) => i.label),
        ['Yield', 'Jump'],
      );
      expect(body[jump].parameter, 0, reason: 'the Jump closes the loop at its header');
    });

    test('nested loops yield once each, never hoisted and never duplicated', () {
      final compiled = compileScript(
        _draft(
          variables: [_value('i', DataType.number)],
          lines: [
            _while([_int(1)]), // 0: outer header
            _while([_int(1)]), // 1: inner header
            _set(_var(0), [_var(0), _op(0), _int(1)]),
            _end(), // closes the inner While
            _end(), // closes the outer While
            _halt(),
          ],
        ),
      );
      final body = compiled.instructions;
      final yields = [
        for (var i = 0; i < body.length; i++)
          if (body[i].label == 'Yield') i,
      ];
      final backJumps = [
        for (var i = 0; i < body.length; i++)
          if (body[i].label == 'Jump' && body[i].parameter < i) i,
      ];
      // One back edge per loop, one Yield per back edge, none anywhere else.
      expect(backJumps, hasLength(2));
      expect(yields, hasLength(2));
      expect(backJumps.map((at) => body[at - 1].label), everyElement('Yield'));
      expect(yields[1] - yields[0], greaterThan(1), reason: 'never duplicated');
      // The inner loop's Yield stays inside the outer body: both headers precede it, and the
      // outer Yield follows it. A hoisted Yield would sit before the inner header.
      final innerHeader = body[backJumps[0]].parameter;
      final outerHeader = body[backJumps[1]].parameter;
      expect(outerHeader, 0);
      expect(innerHeader, greaterThan(outerHeader));
      expect(yields[0], greaterThan(innerHeader), reason: 'the inner edge yields inside the inner loop');
      expect(yields[1], greaterThan(yields[0]), reason: 'the outer edge yields after it');
      expect(compiled.report.passBudgetPeak, lessThan(20));
    });

    test('an authored backward Jump is a back edge and yields; a forward one does not', () {
      // The LOWERING's Yield rule is what is pinned here, so the passes stay off.
      final loop = compileScript(
        _draft(
          variables: [_value('i', DataType.number)],
          lines: [
            _set(_var(0), [_var(0), _op(0), _int(1)]), // 0
            _jump(0), // 1: back edge
            _halt(), // 2
          ],
        ),
        optimize: false,
      );
      final body = loop.instructions;
      final jump = body.indexWhere((i) => i.label == 'Jump');
      expect(jump, greaterThan(0));
      expect(body[jump - 1].label, 'Yield');
      expect(body[jump].parameter, 0, reason: 'the loop returns to line 0');
      expect(body.where((i) => i.label == 'Yield'), hasLength(1));

      final forward = compileScript(
        _draft(lines: [_jump(2), _nop(), _halt()]),
        optimize: false,
      );
      expect(forward.instructions.first.label, 'Jump');
      expect(
        forward.instructions.where((i) => i.label == 'Yield'),
        isEmpty,
        reason: 'a forward jump is not a loop back edge',
      );
    });

    test('a loop in a function body yields at its own back edge', () {
      final fBody = [
        _while([_int(1)]),
        _set(_var(0), [_var(0), _op(0), _int(1)]),
        _end(),
      ];
      final compiled = compileScript(
        _draft(
          variables: [_value('v', DataType.number)],
          lines: [_call(0), _halt()],
          functions: [ScriptFunction(name: 'f', body: fBody)],
        ),
        functions: [ScriptCompileFunction(name: 'f', body: fBody)],
      );
      final body = compiled.instructions;
      final entry = compiled.functions.single.entry;
      final yields = [
        for (var i = 0; i < body.length; i++)
          if (body[i].label == 'Yield') i,
      ];
      expect(yields, hasLength(1));
      expect(yields.single, greaterThan(entry), reason: 'inside the body, not at its entry');
      var jump = -1;
      for (var i = 0; i < body.length; i++) {
        if (body[i].label == 'Jump' && body[i].parameter < i) {
          jump = i;
          break;
        }
      }
      expect(jump, greaterThan(0));
      expect(body[jump - 1].label, 'Yield');
      expect(body[jump].parameter, entry, reason: 'back to the body\'s own header');
      expect(body.first.label, 'Call');
    });

    test('a Jump resolves inside its own body, not a body with the same line index', () {
      // f is emitted after main, and its line 2 would otherwise reuse main's label object.
      final fBody = [_nop(), _nop(), _nop()];
      final compiled = compileScript(
        _draft(
          lines: [_jump(2), _nop(), _call(0), _halt()],
          functions: [ScriptFunction(name: 'f', body: fBody)],
        ),
        functions: [ScriptCompileFunction(name: 'f', body: fBody)],
        optimize: false,
      );
      final body = compiled.instructions;
      expect(body.first.label, 'Jump');
      expect(
        body[body.first.parameter].label,
        'Call',
        reason: 'main\'s line 2, not f\'s third instruction',
      );
      expect(
        body.where((i) => i.label == 'Yield'),
        isEmpty,
        reason: 'a forward jump takes no Yield',
      );
    });

    test('a loop with no identifiable back edge is refused, not skipped', () {
      expect(
        () => compileScript(
          _draft(lines: [_while([_int(1)]), _halt()]),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.loopWithoutBackEdge)
              .having((e) => e.fault.name, 'name', 'SCRIPT_COMPILE_NO_BACK_EDGE')
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('While at line 0'))
              .having((e) => e.problem, 'problem', contains('back edge')),
        ),
      );
    });
  });

  group('lowering', () {
    test('a chain of adds is one n-ary Add', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.number),
            _value('b', DataType.number),
            _value('c', DataType.number),
            _value('d', DataType.number),
          ],
          lines: [
            _set(
              _var(3),
              [_var(0), _op(0), _var(1), _op(0), _var(2)],
            ),
            _halt(),
          ],
        ),
      );
      final adds = compiled.instructions.where((i) => i.label == 'Add').toList();
      expect(adds, hasLength(1));
      expect(adds.single.parameter, 3);
      // Three pushes before it.
      final at = compiled.instructions.indexOf(adds.single);
      expect(
        compiled.instructions.sublist(at - 3, at).map((i) => i.label),
        ['Push', 'Push', 'Push'],
      );
    });

    test('a vector add is one vector instruction of the element count', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.vector, size: 8),
            _value('b', DataType.vector, size: 8),
            _value('c', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(0), _var(1)]),
            _halt(),
          ],
        ),
      );
      final addv = compiled.instructions.where((i) => i.label == 'AddV');
      expect(addv, hasLength(1));
      expect(addv.single.parameter, 2);
      expect(compiled.report.stackDepth, 4);
    });

    test('a vector and lowers to one scalar And per element', () {
      final compiled = compileScript(
        _draft(
          variables: [
            _value('a', DataType.vector, size: 8),
            _value('b', DataType.vector, size: 8),
            _value('c', DataType.vector, size: 8),
          ],
          lines: [
            _set(_var(2), [_var(0), _op(6), _var(1)]),
            _halt(),
          ],
        ),
      );
      final ands = compiled.instructions.where((i) => i.label == 'And').toList();
      expect(ands, hasLength(2), reason: 'one And per element');
      expect(ands.every((i) => i.parameter == 2), isTrue);
      // There is no vector logical operation in this format.
      expect(
        compiled.instructions.map((i) => i.label),
        isNot(contains('AndV')),
      );
      // Each element's result lands in its own cell of the destination.
      final stores = compiled.instructions.where((i) => i.label == 'Store').toList();
      expect(stores.map((i) => i.parameter), [4, 5]);
    });
  });

  group('refusals before a file is written', () {
    test('a cell space above SCR_CELL_BUDGET is refused with the count', () {
      expect(
        () => compileScript(
          _draft(
            variables: [_value('t', DataType.text, size: (4097) * 4)],
            lines: [_halt()],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.overCellBudget)
              .having((e) => e.item, 'item', 4097)
              .having((e) => e.problem, 'problem', contains('"t"')),
        ),
      );
    });

    test('a frame that crosses SCR_CELL_BUDGET names the function and the '
        'count', () {
      // One variable cell, then a function frame of 4,096: the cell space
      // would be 4,097.
      expect(
        () => compileScript(
          _draft(
            variables: [_value('x', DataType.number)],
            lines: [_call(0), _halt()],
            functions: [
              ScriptFunction(name: 'grow', body: [_line(const [], catFlow, 5)]),
            ],
          ),
          functions: [
            ScriptCompileFunction(
              name: 'grow',
              body: [_line(const [], catFlow, 5)],
              locals: scriptCellBudget,
            ),
          ],
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.overCellBudget)
              .having((e) => e.item, 'item', scriptCellBudget + 1)
              .having((e) => e.problem, 'problem', contains('"grow"'))
              .having((e) => e.problem, 'problem', contains('4097'))
              .having((e) => e.problem, 'problem', contains('4096')),
        ),
      );
    });

    test('an input with no binding is refused by name', () {
      expect(
        () => compileScript(
          _draft(
            inputs: [_value('lux', DataType.number)],
            lines: [_halt()],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.unresolvedBinding)
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('lux')),
        ),
      );
    });

    test('a declared binding is written into the file', () {
      final compiled = compileScript(
        _draft(
          inputs: [_value('lux', DataType.number)],
          outputs: [_value('bright', DataType.number)],
          lines: [
            _set(_out(0), [_in(0)]),
            _halt(),
          ],
        ),
        bindings: const [
          ScriptCompileBinding(name: 'lux', target: 0xFC000000),
          ScriptCompileBinding(
            name: 'bright',
            target: 0x01800000,
            kind: ScriptBindingKind.write,
          ),
        ],
      );
      expect(compiled.source.bindings, hasLength(2));
      expect(compiled.source.bindings[0].target, 0xFC000000);
      expect(compiled.source.bindings[0].length, 4);
      expect(compiled.source.bindings[1].target, 0x01800000);
      expect(compiled.source.bindings[1].length, 4);
    });

    test('a constant symbol past the table is refused with the index', () {
      expect(
        () => compileScript(
          _draft(
            variables: [_value('v', DataType.number)],
            lines: [_readField(_var(0), 5), _halt()],
          ),
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.missingConstant)
              .having((e) => e.item, 'item', 5),
        ),
      );
    });

    test('recursion is refused with the cycle named', () {
      expect(
        () => compileScript(
          _draft(
            lines: [_call(0), _halt()],
            functions: [
              ScriptFunction(name: 'f', body: [_call(0)]),
            ],
          ),
          functions: [
            ScriptCompileFunction(name: 'f', body: [_call(0)]),
          ],
        ),
        throwsA(
          isA<ScriptCompileRefused>()
              .having((e) => e.fault, 'fault', ScriptCompileFault.recursion)
              .having((e) => e.problem, 'problem', contains('f -> f')),
        ),
      );
    });
  });
}
