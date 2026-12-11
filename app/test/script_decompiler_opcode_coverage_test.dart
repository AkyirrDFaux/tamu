/// The instruction set the compiler emits is the instruction set the reader states.
///
/// A decompiler that meets an instruction it has no form for refuses the whole body, and a
/// refusal that blames the language ("no source form") for an instruction the language DOES have a
/// spelling for tells the reader their own line cannot be written. So the two sets are joined here,
/// and the join is a test rather than an inspection:
///
///  * every mnemonic `script_compiler.dart` or `script_program_compiler.dart` emits has a verdict in
///    `scriptOpcodeForms` - either the empty string (the language states it, and the synthesis
///    writes it back) or a sentence saying why the language cannot state it;
///  * every instruction of the ISA (`scriptInstructionTable`) has such a verdict too, so a refusal
///    can never answer with "the instruction table states no such opcode" for a real instruction;
///  * a mnemonic in neither set is the defect this test exists to catch: an instruction added to
///    the compiler without a form in the reader.
///
/// The emitted set is read from the compiler's own source, because that is where a new instruction
/// arrives: `_emit('Foo', ...)` is the one way an opcode reaches a body, so a new emission changes
/// this test's answer without anyone remembering to update a list.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_decompiler.dart';
import 'package:tamuapp/core/script_disassembler.dart';

/// The mnemonics a compiler source file emits: every literal `_emit('Name'` call in it.
Set<String> _emittedIn(String path) {
  final source = File(path).readAsStringSync();
  final pattern = RegExp(r"_emit\('([A-Za-z][A-Za-z0-9]*)'");
  return {for (final match in pattern.allMatches(source)) match.group(1)!};
}

void main() {
  final emitted = {
    ..._emittedIn('lib/core/script_compiler.dart'),
    ..._emittedIn('lib/core/script_program_compiler.dart'),
  };
  final isa = {
    for (final info in scriptInstructionTable.values) info.mnemonic,
  };
  // An opcode the language states and this reader writes back, or one it cannot state, with the
  // sentence that says why. Nothing in the reader may be silent about an opcode.
  final stated = {
    for (final entry in scriptOpcodeForms.entries)
      if (entry.value.isEmpty) entry.key,
  };
  final unrecoverable = {
    for (final entry in scriptOpcodeForms.entries)
      if (entry.value.isNotEmpty) entry.key,
  };
  final pending = scriptOpcodePending.keys.toSet();

  test('the two compilers emit $emitted opcodes and every one has a verdict', () {
    // The count is quoted in the handoff: a new emission raises it. 38 since the render word's
    // read and write joined the language (cards t_536edf39's compiler half, t_49e897e0).
    expect(emitted.length, 38);
    final missing = emitted.difference({...stated, ...unrecoverable, ...pending});
    expect(
      missing,
      isEmpty,
      reason:
          'the compiler emits ${missing.join(', ')} and scriptOpcodeForms says nothing about it: '
          'it needs a source form or the reason the language cannot state it',
    );
    // A work-list entry is not a verdict: an instruction the compiler EMITS cannot be deferred,
    // or a body it wrote comes back with "this reader does not reconstruct it yet".
    final deferred = emitted.intersection(pending);
    expect(
      deferred,
      isEmpty,
      reason:
          'the compiler emits ${deferred.join(', ')} and scriptOpcodePending only defers it: an '
          'emitted opcode needs a form this reader writes, not a work-list entry',
    );
  });

  test('every instruction of the ISA has a verdict ($isa)', () {
    final missing = isa.difference({...stated, ...unrecoverable, ...pending});
    expect(missing, isEmpty, reason: 'the ISA states ${missing.join(', ')}');
    // A form keyed on a spelling the ISA does not have is a verdict nothing can reach.
    final unknown = {...stated, ...unrecoverable, ...pending}.difference(isa);
    expect(unknown, isEmpty, reason: 'not an instruction: ${unknown.join(', ')}');
  });

  test('a stated form is empty and an unrecoverable one says why', () {
    for (final entry in scriptOpcodeForms.entries) {
      if (entry.value.isEmpty) continue;
      expect(
        entry.value.length,
        greaterThan(40),
        reason:
            'the verdict on ${entry.key} has to name what is missing and why the language '
            'cannot state it, not just say it is unsupported',
      );
    }
    for (final entry in scriptOpcodePending.entries) {
      expect(
        entry.value,
        isNotEmpty,
        reason: 'the language spelling of ${entry.key} is what a refusal quotes',
      );
    }
  });

  test('an opcode has one verdict, not two', () {
    expect(stated.intersection(unrecoverable), isEmpty);
    expect(stated.intersection(pending), isEmpty);
    expect(pending.intersection(unrecoverable), isEmpty);
    // The whole ISA is classed, so the three sets partition it.
    expect(stated.length + unrecoverable.length + pending.length, isa.length);
  });
}
