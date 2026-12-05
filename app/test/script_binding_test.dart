/// The binding record a script's declared inputs and outputs carry
/// (`Docs/Services/Script.md` "Binding Record", "Binding Refresh").
///
/// A binding is one Register field and the cell range that mirrors it. The draft's declarations
/// hold the field (`ScriptDraftValue.binding`), the compile writes one record per declaration and
/// refuses a declaration that disagrees with the field by name, and the record's `ValueInfo` is the
/// FIELD's type and byte size - the figures the device compares with its own copy at load
/// (`Script.md:317`), never the declaration's cell count.
library;

import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/script_compiler.dart';
import 'package:tamuapp/core/script_description.dart';
import 'package:tamuapp/core/script_disassembler.dart';
import 'package:tamuapp/core/script_draft.dart';
import 'package:tamuapp/core/script_emitter.dart' show ScriptBindingKind;
import 'package:tamuapp/core/script_instructions.dart';
import 'package:tamuapp/core/script_write.dart';
import 'package:tamuapp/core/types.dart';

ScriptSymbol _in(int i) => ScriptSymbol.input(i);
ScriptSymbol _out(int i) => ScriptSymbol.output(i);

ScriptLine _halt() =>
    ScriptLine(instruction: ScriptSymbol.instruction(catFlow, 6));

ScriptLine _set(ScriptSymbol dest, List<ScriptSymbol> expression) => ScriptLine(
  destinations: [dest],
  instruction: ScriptSymbol.instruction(catMath, 0),
  operands: expression,
);

ScriptDraftValue _value(
  String name,
  DataType type, {
  int? size,
  ScriptFieldBinding? binding,
}) => ScriptDraftValue(name: name, type: type, size: size, binding: binding);

/// One field as the Register reports it: its `BlockInfo` and its metadata.
ScriptFieldBinding _field({
  int target = 0xFC000000,
  String name = 'Ch 1 level',
  DataType type = DataType.number,
  int size = 4,
  bool readOnly = false,
}) => ScriptFieldBinding(
  target: target,
  name: name,
  type: type.value,
  size: size,
  readOnly: readOnly,
);

/// One binding record decoded from the image per the documented layout (`Script.md:306-316`):
/// target `uint32` at 0, cell `uint16` at 4, kind `uint8` at 6, reserved `uint8` at 7,
/// `ValueInfo` `uint32` at 8 (type `uint16` at 8, size `uint8` at 10, flags `uint8` at 11).
class _Record {
  const _Record({
    required this.target,
    required this.cell,
    required this.kind,
    required this.reserved,
    required this.type,
    required this.size,
    required this.flags,
  });

  final int target;
  final int cell;
  final int kind;
  final int reserved;
  final int type;
  final int size;
  final int flags;
}

_Record _bindingRecord(List<int> image, int index) {
  final header = ScriptDisassembler.readHeader(image);
  int u16(int at) => image[at] | (image[at + 1] << 8);
  int u32(int at) =>
      image[at] |
      (image[at + 1] << 8) |
      (image[at + 2] << 16) |
      (image[at + 3] << 24);
  final at = header.bindingOffset + index * 12;
  return _Record(
    target: u32(at),
    cell: u16(at + 4),
    kind: image[at + 6],
    reserved: image[at + 7],
    type: u16(at + 8),
    size: image[at + 10],
    flags: image[at + 11],
  );
}

/// A writer that records what it was handed: nothing may reach it when the compile refuses.
class _RecordingWriter {
  final calls = <Uint8List>[];

  Future<bool> call(Uint8List image) async {
    calls.add(image);
    return true;
  }
}

void main() {
  group('a bound declaration is written as its binding record', () {
    test('the input reads the field: BlockInfo, cell 0, kind 0, the field ValueInfo', () {
      final draft = ScriptDraft(
        inputs: [_value('lux', DataType.number, binding: _field())],
        lines: [_halt()],
      );
      final compiled = compileScript(draft);
      final header = ScriptDisassembler.readHeader(compiled.image);

      expect(header.bindingCount, 1);
      final record = _bindingRecord(compiled.image, 0);
      expect(record.target, 0xFC000000, reason: 'the field BlockInfo');
      expect(record.cell, 0, reason: 'the input is the first cell');
      expect(record.kind, 0, reason: '0 reads the field into the cells');
      expect(record.reserved, 0);
      expect(record.type, DataType.number.value);
      // The record states the FIELD's length in bytes - 4 for a Number - not the one cell the
      // declaration occupies; the device compares it with the field's own metadata.
      expect(record.size, 4);
      expect(record.flags, 0);
      expect(compiled.source.bindings.single.size, 4);
    });

    test('the output writes the field: kind 1, its own cell, its field metadata', () {
      final draft = ScriptDraft(
        inputs: [_value('lux', DataType.number, binding: _field())],
        outputs: [
          _value(
            'bright',
            DataType.number,
            binding: _field(target: 0x01800000, name: 'Lamp'),
          ),
        ],
        lines: [
          _set(_out(0), [_in(0)]),
          _halt(),
        ],
      );
      final compiled = compileScript(draft);
      final header = ScriptDisassembler.readHeader(compiled.image);

      expect(header.bindingCount, 2);
      final write = _bindingRecord(compiled.image, 1);
      expect(write.target, 0x01800000);
      expect(write.cell, 1, reason: 'the output follows the input in the cell space');
      expect(write.kind, 1, reason: '1 writes the cells into the field');
      expect(write.type, DataType.number.value);
      expect(write.size, 4);
    });

    test('the record is inside the file the description hash covers', () {
      final draft = ScriptDraft(
        inputs: [_value('lux', DataType.number, binding: _field())],
        lines: [_halt()],
      );
      final compiled = compileScript(draft);
      final header = ScriptDisassembler.readHeader(compiled.image);
      expect(header.bindingOffset, header.dataEnd);
      expect(header.descriptionOffset, header.bindingOffset + 12);
      // The description block follows the records and the hash covers the file up to it; it now
      // carries the alias record that names the bound field.
      expect(header.descriptionLength, greaterThan(0));
      expect(
        compiled.image,
        hasLength(header.descriptionOffset + header.descriptionLength),
      );
    });
  });

  group('the draft is the list the compile is handed', () {
    test('compileScript uses the declarations\' fields when given no list', () {
      final draft = ScriptDraft(
        inputs: [_value('level', DataType.number, binding: _field())],
        outputs: [
          _value('lamp', DataType.number, binding: _field(target: 0x01800000)),
        ],
        lines: [_halt()],
      );
      final bindings = scriptDraftBindings(draft);
      expect(bindings, hasLength(2));
      expect(bindings[0].name, 'level');
      expect(bindings[0].kind, ScriptBindingKind.read);
      expect(bindings[0].target, 0xFC000000);
      expect(bindings[0].type, DataType.number.value);
      expect(bindings[0].size, 4);
      expect(bindings[1].name, 'lamp');
      expect(bindings[1].kind, ScriptBindingKind.write);
      expect(bindings[1].target, 0x01800000);

      final compiled = compileScript(draft);
      expect(ScriptDisassembler.readHeader(compiled.image).bindingCount, 2);
    });

    test('writeScriptDraft sends the binding the draft carries', () async {
      final draft = ScriptDraft(
        inputs: [_value('lux', DataType.number, binding: _field())],
        lines: [_halt()],
      );
      final writer = _RecordingWriter();
      final result = await writeScriptDraft(draft, write: writer.call);

      expect(result.written, isTrue);
      expect(writer.calls, hasLength(1));
      final header = ScriptDisassembler.readHeader(writer.calls.single);
      expect(header.bindingCount, 1);
      expect(_bindingRecord(writer.calls.single, 0).target, 0xFC000000);
    });

    test('a create declaration carries its field through fromDeclarations', () {
      final draft = ScriptDraft.fromDeclarations(
        inputs: [ValueInfo(type: DataType.number.value, size: 4)],
        inputBindings: [_field()],
      );
      expect(draft.inputs.single.binding!.target, 0xFC000000);
      final compiled = compileScript(draft);
      expect(ScriptDisassembler.readHeader(compiled.image).bindingCount, 1);
    });
  });

  group('a declaration the field cannot carry is refused by name, before the write', () {
    test('a type mismatch', () async {
      final draft = ScriptDraft(
        inputs: [
          _value(
            'lux',
            DataType.number,
            binding: _field(type: DataType.colour),
          ),
        ],
        lines: [_halt()],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.bindingType,
              )
              .having(
                (e) => e.fault.name,
                'name',
                'SCRIPT_COMPILE_BINDING_TYPE',
              )
              .having(
                (e) => e.codeName,
                'codeName',
                'SCRIPT_REFUSE_BINDING_TYPE',
              )
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"lux"')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });

    test('a size mismatch: a 32 B field for a 16 B declaration', () async {
      final draft = ScriptDraft(
        outputs: [
          _value(
            'label',
            DataType.text,
            binding: _field(
              type: DataType.text,
              size: 32,
              name: 'Channel name',
            ),
          ),
        ],
        lines: [_halt()],
      );
      expect(
        () => compileScript(draft),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.bindingType,
              )
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"label"'))
              .having((e) => e.problem, 'problem', contains('16 B'))
              .having((e) => e.problem, 'problem', contains('32 B'))
              .having((e) => e.problem, 'problem', contains('8 cell')),
        ),
      );
    });

    test('a write binding to a read-only field', () async {
      final draft = ScriptDraft(
        outputs: [
          _value(
            'lamp',
            DataType.number,
            binding: _field(target: 0x01800000, readOnly: true),
          ),
        ],
        lines: [_halt()],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.readOnlyBinding,
              )
              .having(
                (e) => e.fault.name,
                'name',
                'SCRIPT_COMPILE_READ_ONLY_BINDING',
              )
              .having((e) => e.codeName, 'codeName', 'SCRIPT_REFUSE_BINDING')
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"lamp"')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });

    test('a read binding to a read-only field is allowed: reading it is fine', () {
      final draft = ScriptDraft(
        inputs: [
          _value('lux', DataType.number, binding: _field(readOnly: true)),
        ],
        lines: [_halt()],
      );
      expect(
        ScriptDisassembler.readHeader(
          compileScript(draft).image,
        ).bindingCount,
        1,
      );
    });

    test('an unbound output beside a bound input is still refused by name', () async {
      final draft = ScriptDraft(
        inputs: [_value('lux', DataType.number, binding: _field())],
        outputs: [_value('bright', DataType.number)],
        lines: [_halt()],
      );
      final writer = _RecordingWriter();
      await expectLater(
        () => writeScriptDraft(draft, write: writer.call),
        throwsA(
          isA<ScriptCompileRefused>()
              .having(
                (e) => e.fault,
                'fault',
                ScriptCompileFault.unresolvedBinding,
              )
              .having((e) => e.fault.name, 'name', 'SCRIPT_COMPILE_NO_BINDING')
              .having((e) => e.item, 'item', 0)
              .having((e) => e.problem, 'problem', contains('"bright"')),
        ),
      );
      expect(writer.calls, isEmpty, reason: 'nothing reached the storage write');
    });
  });

  group('the editor\'s compile records the aliases the text compile records', () {
    test('a bound declaration contributes an alias record with its field names', () {
      final draft = ScriptDraft(
        inputs: [_value('lux', DataType.number, binding: _field())],
        outputs: [
          _value(
            'bright',
            DataType.number,
            binding: _field(target: 0x01800000, name: 'Lamp Brightness'),
          ),
        ],
        lines: [
          _set(_out(0), [_in(0)]),
          _halt(),
        ],
      );
      // The compile the editor runs (`script_editor_page.dart` -> `compileScript`, and the write
      // path `writeScriptDraft` underneath it) carries the same description records the text
      // compile writes, so the views name the fields a drafted script binds.
      final compiled = compileScript(draft);
      final block = ScriptDescription.read(compiled.image)!;
      expect(block.isVerified, isTrue, reason: block.refusal ?? '');
      final aliases = block.fieldAliases;
      debugPrint(
        'editor aliases: ${aliases.values.map((a) => '${a.atLabel} (${a.name}, '
            '${a.length} cell(s))').join(', ')}',
      );
      expect(aliases, hasLength(2));
      expect(aliases[0xFC000000]?.name, 'lux');
      expect(aliases[0xFC000000]?.fieldName, 'Ch 1 level');
      expect(aliases[0xFC000000]?.length, 1);
      expect(aliases[0xFC000000]?.atLabel, '@block1008.Ch 1 level');
      expect(aliases[0x01800000]?.name, 'bright');
      expect(aliases[0x01800000]?.fieldName, 'Lamp Brightness');
    });
  });
}
