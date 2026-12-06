/// A host model of the script interpreter, for the optimiser's behaviour gate.
///
/// This is the *same* description the firmware's `Core/Services/ScriptInterp.h` implements:
/// one 32-cell stack, a cell space of 32-bit words, a call stack of eight, a 2,048-instruction
/// dispatch budget, and the same fault codes. It reads an image through the app's own
/// `ScriptDisassembler`, so the instruction words, the data section and the link table are the
/// ones the file actually holds - nothing is re-encoded here.
///
/// The purpose is a DIFFERENTIAL, not a device emulator: the same generated program is compiled
/// twice (`optimize: false` and `optimize: true`) and both images are run here. A rewrite that
/// changes a cell, the stack, a field, the state, the fault or the log is the bug, and both sides
/// run through the same semantics, so a discrepancy is a difference between the two images.
///
/// What is modelled is every instruction the optimiser can see, plus the ones the compiler emits
/// around them. An opcode this file does not know is a fault (`UNKNOWN_OP`), never a silent no-op:
/// a corpus that grew a new construct must show up as a VM gap, not as a passing test.
///
/// The one deliberate simplification is the outside world: a field is a byte buffer keyed by its
/// `BlockInfo` word, with a writable flag. A corpus program addresses no field today; the model
/// exists so that a field-write shape can be added without a second VM.
library;

import 'package:tamuapp/core/script_disassembler.dart';

/// The fault codes (`ScriptInterp.h`, the spec's fault table).
abstract final class ScriptVmFault {
  static const int none = 0;
  static const int unknownOp = 1;
  static const int type = 2;
  static const int operand = 3;
  static const int bounds = 4;
  static const int stack = 5;
  static const int register = 6;
  static const int timeout = 7;
  static const int notImpl = 8;
  static const int budget = 9;
  static const int access = 10;
}

/// The states a slot can be in (`ScrState`).
abstract final class ScriptVmState {
  static const int stopped = 0;
  static const int running = 1;
  static const int paused = 2;
  static const int waiting = 3;
  static const int finished = 4;
  static const int error = 5;
}

/// One field of the modelled world: its value as bytes, and whether it can be written.
class ScriptVmField {
  ScriptVmField({
    required this.block,
    required this.field,
    required this.size,
    this.writable = true,
  }) : bytes = List<int>.filled(size, 0);

  /// Type (10 bits) << 6 | instance (6 bits), the link record's first word.
  final int block;

  /// Field (8 bits) << 8 | key (8 bits), the link record's second word.
  final int field;

  /// The field's value length in bytes.
  final int size;

  bool writable;

  final List<int> bytes;

  /// The `BlockInfo` word a `ReadField`/`WriteField` link names.
  int get blockInfo => (block << 16) | field;

  /// The value as 32-bit cells, little endian, for a dump.
  List<int> get cells => [
    for (var at = 0; at < size; at += 4)
      _cellAt(bytes, at, size - at < 4 ? size - at : 4),
  ];

  void setCells(List<int> values, {required int offset, required int length}) {
    for (var i = 0; i < values.length; i++) {
      final at = offset + 4 * i;
      if (at >= size) break;
      final take = size - at < 4 ? size - at : 4;
      for (var b = 0; b < take; b++) {
        bytes[at + b] = (values[i] >> (8 * b)) & 0xFF;
      }
    }
  }

  static int _cellAt(List<int> bytes, int at, int take) {
    var value = 0;
    for (var b = 0; b < take; b++) {
      if (at + b >= bytes.length) break;
      value |= bytes[at + b] << (8 * b);
    }
    return value.toSigned(32);
  }
}

/// One cell access, in execution order: what the mask that excludes the accepted dead-cell
/// difference is built from.
enum ScriptVmAccess { read, write }

/// How one image ran: everything the differential compares, and the per-cell access log the
/// dead-cell mask is derived from.
class ScriptVmResult {
  ScriptVmResult({
    required this.state,
    required this.faultCode,
    required this.faultIp,
    required this.cells,
    required this.stack,
    required this.fields,
    required this.log,
    required this.lastAccess,
    required this.stores,
    required this.indirectWrites,
    required this.ticks,
  });

  final int state;
  final int faultCode;

  /// The instruction the fault named; it legitimately moves when the optimiser moves code, so a
  /// differential compares the code and not this index.
  final int faultIp;

  final List<int> cells;
  final List<int> stack;

  /// `BlockInfo` word -> the field's cells.
  final Map<int, List<int>> fields;

  final List<int> log;

  /// The last access to each cell that was touched at all, in the plain run.
  final Map<int, ScriptVmAccess> lastAccess;

  /// The cells an executed `Store` wrote, in execution order. A cell in the plain run's list but
  /// not in the optimised run's list is a store the optimiser removed - the one accepted
  /// dead-cell difference.
  final List<int> stores;

  /// Whether an instruction that addresses cells through a stack value ran (`PushN`, `PullN`,
  /// `Copy`, `CopyFromConst`). The corpus's mask scan cannot see through those, so it turns the
  /// exclusion off rather than guess.
  final bool indirectWrites;

  /// Dispatches the slot actually ran (a Halt ends the run; later ticks are skipped).
  final int ticks;
}

/// The modelled interpreter for one image.
class ScriptVm {
  ScriptVm._(this.disassembly, List<int> cells, Map<int, ScriptVmField> fields)
    : _cells = List<int>.filled(disassembly.header.cellCount, 0),
      _stack = List<int>.filled(disassembly.header.stackDepth, 0),
      _fields = {
        for (final entry in fields.entries)
          entry.key: ScriptVmField(
            block: entry.value.block,
            field: entry.value.field,
            size: entry.value.size,
            writable: entry.value.writable,
          )..bytes.setAll(0, entry.value.bytes),
      } {
    for (var i = 0; i < cells.length && i < _cells.length; i++) {
      _cells[i] = cells[i].toSigned(32);
    }
  }

  final ScriptDisassembly disassembly;
  final List<int> _cells;
  final List<int> _stack;
  final Map<int, ScriptVmField> _fields;

  int _ip = 0;
  int _stackTop = 0;
  int _state = ScriptVmState.running;
  int _faultCode = ScriptVmFault.none;
  int _faultIp = 0xFFFF;
  int _callDepth = 0;
  final List<int> _callStack = List<int>.filled(8, 0);
  final List<int> _log = [];
  final Map<int, ScriptVmAccess> _lastAccess = {};
  final List<int> _stores = [];
  bool _indirectWrites = false;
  int _accessSequence = 0;
  final Map<int, int> _lastAccessAt = {};
  int _ticks = 0;

  /// The image's instructions, data words and links, read once.
  List<ScriptInstruction> get _code => disassembly.instructions;
  List<int> get _data => disassembly.dataWords;

  /// Loads [image] and starts it at instruction 0 with [cells] as the initial cell space
  /// (`ScriptLoader.h` `ScrSlotStart`).
  static ScriptVm load(
    List<int> image, {
    List<int> cells = const [],
    Map<int, ScriptVmField> fields = const {},
  }) => ScriptVm._(ScriptDisassembler.disassemble(image), cells, fields);

  /// Runs at most [ticks] dispatches, stopping at a Halt or a fault as a device does, and returns
  /// the observable state.
  ScriptVmResult run({int ticks = 32, int tickMs = 250}) {
    for (var tick = 0; tick < ticks; tick++) {
      if (_state != ScriptVmState.running) break;
      _dispatch(tickMs * tick);
      _ticks++;
    }
    return ScriptVmResult(
      state: _state,
      faultCode: _faultCode,
      faultIp: _faultIp,
      cells: List<int>.of(_cells),
      stack: _stack.sublist(0, _stackTop),
      fields: {for (final e in _fields.entries) e.key: e.value.cells},
      log: List<int>.of(_log),
      lastAccess: Map<int, ScriptVmAccess>.of(_lastAccess),
      stores: List<int>.of(_stores),
      indirectWrites: _indirectWrites,
      ticks: _ticks,
    );
  }

  // -- access log -----------------------------------------------------------------------------

  void _read(int cell) {
    if (cell < 0 || cell >= _cells.length) return;
    _lastAccess[cell] = ScriptVmAccess.read;
    _lastAccessAt[cell] = ++_accessSequence;
  }

  void _write(int cell) {
    if (cell < 0 || cell >= _cells.length) return;
    _lastAccess[cell] = ScriptVmAccess.write;
    _lastAccessAt[cell] = ++_accessSequence;
  }

  int readAt(int cell) => _lastAccessAt[cell] ?? -1;

  // -- stack -----------------------------------------------------------------------------------

  void _push(int value) {
    if (_stackTop >= _stack.length) throw const _VmFault(ScriptVmFault.stack);
    _stack[_stackTop++] = value.toSigned(32);
  }

  int _pop() {
    if (_stackTop == 0) throw const _VmFault(ScriptVmFault.stack);
    return _stack[--_stackTop];
  }

  void _fault(int code) {
    _state = ScriptVmState.error;
    _faultCode = code;
    _faultIp = _ip & 0xFFFF;
    _log.add(code);
  }

  // -- dispatch --------------------------------------------------------------------------------

  void _dispatch(int nowMs) {
    if (_state != ScriptVmState.running) return;
    var executed = 0;
    while (true) {
      if (_ip < 0 || _ip >= _code.length) {
        _fault(ScriptVmFault.bounds);
        return;
      }
      if (executed >= 2048) {
        _fault(ScriptVmFault.budget);
        return;
      }
      final instruction = _code[_ip];
      final parameter = instruction.parameter;
      executed++;
      var advance = true;
      try {
        switch (instruction.mnemonic) {
          case 'Push':
            if (parameter >= _cells.length) throw const _VmFault(ScriptVmFault.operand);
            _read(parameter);
            _push(_cells[parameter]);
          case 'Store':
            if (parameter >= _cells.length) throw const _VmFault(ScriptVmFault.operand);
            final value = _pop();
            _cells[parameter] = value;
            _write(parameter);
            _stores.add(parameter);
          case 'PushImm':
            _push(_signExtend16(parameter));
          case 'PushConst':
            if (parameter >= _data.length) throw const _VmFault(ScriptVmFault.operand);
            _push(_data[parameter].toSigned(32));
          case 'Drop':
            _pop();
          case 'Add':
          case 'Subtract':
          case 'Minimum':
          case 'Maximum':
          case 'And':
          case 'Or':
            _nary(instruction.mnemonic, parameter);
          case 'Multiply':
            _nary(instruction.mnemonic, parameter);
          case 'Divide':
            _nary(instruction.mnemonic, parameter);
          case 'Modulo':
            _modulo();
          case 'Negate':
            _push((-_pop()).toSigned(32));
          case 'Absolute':
            final value = _pop();
            if (value == _int32Min) throw const _VmFault(ScriptVmFault.type);
            _push(value.abs());
          case 'Limit':
            final max = _pop();
            final min = _pop();
            var value = _pop();
            if (value < min) value = min;
            if (value > max) value = max;
            _push(value);
          case 'Xor':
            final right = _pop();
            final left = _pop();
            _push((left != 0) != (right != 0) ? 1 : 0);
          case 'Not':
            _push(_pop() == 0 ? 1 : 0);
          case 'Equal':
          case 'NotEqual':
          case 'Less':
          case 'LessOrEqual':
          case 'Greater':
          case 'GreaterOrEqual':
            _compare(instruction.mnemonic);
          case 'IntToNumber':
            final value = _pop();
            if (value > 32767 || value < -32768) {
              throw const _VmFault(ScriptVmFault.type);
            }
            _push((value * 65536).toSigned(32));
          case 'NumberToInt':
            _push(_pop() ~/ 65536);
          case 'ToBool':
            _push(_pop() != 0 ? 1 : 0);
          case 'If':
          case 'While':
            if (_pop() == 0) {
              if (parameter >= _code.length) {
                throw const _VmFault(ScriptVmFault.bounds);
              }
              _ip = parameter;
              advance = false;
            }
          case 'Jump':
            if (parameter >= _code.length) throw const _VmFault(ScriptVmFault.bounds);
            _ip = parameter;
            advance = false;
          case 'Call':
          case 'CallLib':
            if (parameter >= _code.length) throw const _VmFault(ScriptVmFault.bounds);
            if (_callDepth >= _callStack.length) {
              throw const _VmFault(ScriptVmFault.stack);
            }
            _callStack[_callDepth++] = _ip + 1;
            _ip = parameter;
            advance = false;
          case 'Return':
            if (_callDepth == 0) throw const _VmFault(ScriptVmFault.stack);
            _ip = _callStack[--_callDepth];
            advance = false;
          case 'Halt':
            _state = ScriptVmState.finished;
            advance = false;
          case 'Yield':
            // The pointer moves past the Yield and the next tick resumes there.
            _ip++;
            return;
          case 'Delay':
            _ip += 1;
            _state = ScriptVmState.waiting;
            return;
          case 'WaitUntil':
            if (_pop() == 0) {
              if (parameter >= _code.length) {
                throw const _VmFault(ScriptVmFault.bounds);
              }
              _ip = parameter;
              _state = ScriptVmState.waiting;
              return;
            }
          case 'Log':
            _log.add(_pop());
          case 'ReadField':
            _readField(parameter);
          case 'WriteField':
            _writeField(parameter);
          case 'PushN':
            final index = _pop();
            for (var i = 0; i < parameter; i++) {
              if (index < 0 || index + i >= _cells.length) {
                throw const _VmFault(ScriptVmFault.operand);
              }
              _read(index + i);
              _push(_cells[index + i]);
            }
          case 'PullN':
            if (_stackTop < parameter + 1) throw const _VmFault(ScriptVmFault.stack);
            _indirectWrites = true;
            final base = _stackTop - parameter - 1;
            final index = _stack[base];
            for (var i = 0; i < parameter; i++) {
              if (index < 0 || index + i >= _cells.length) {
                throw const _VmFault(ScriptVmFault.operand);
              }
              _cells[index + i] = _stack[base + 1 + i];
              _write(index + i);
            }
            _stackTop = base;
          case 'Copy':
            final destination = _pop();
            final source = _pop();
            _indirectWrites = true;
            if (destination < 0 || source < 0 ||
                destination + parameter > _cells.length ||
                source + parameter > _cells.length) {
              throw const _VmFault(ScriptVmFault.operand);
            }
            final copy = _cells.sublist(source, source + parameter);
            for (var i = 0; i < parameter; i++) {
              _read(source + i);
              _cells[destination + i] = copy[i];
              _write(destination + i);
            }
          case 'CopyFromConst':
            final destination = _pop();
            final offset = _pop();
            _indirectWrites = true;
            if (destination < 0 || offset < 0 ||
                destination + parameter > _cells.length ||
                offset + parameter > _data.length) {
              throw const _VmFault(ScriptVmFault.operand);
            }
            for (var i = 0; i < parameter; i++) {
              _cells[destination + i] = _data[offset + i].toSigned(32);
              _write(destination + i);
            }
          case 'Nop':
            break;
          default:
            throw const _VmFault(ScriptVmFault.unknownOp);
        }
      } on _VmFault catch (fault) {
        _fault(fault.code);
        return;
      }
      if (_state != ScriptVmState.running) return;
      if (!advance) continue;
      _ip++;
    }
  }

  void _nary(String mnemonic, int count) {
    if (count == 0) throw const _VmFault(ScriptVmFault.operand);
    if (_stackTop < count) throw const _VmFault(ScriptVmFault.stack);
    final base = _stackTop - count;
    var acc = _stack[base];
    if (mnemonic == 'And' || mnemonic == 'Or') {
      acc = acc != 0 ? 1 : 0;
    }
    for (var i = 1; i < count; i++) {
      final x = _stack[base + i];
      switch (mnemonic) {
        case 'Add':
          acc = (acc + x).toSigned(32);
        case 'Subtract':
          acc = (acc - x).toSigned(32);
        case 'Multiply':
          final product = acc * x;
          final scaled = product >> 16;
          if (scaled > _int32Max || scaled < _int32Min) {
            throw const _VmFault(ScriptVmFault.type);
          }
          acc = scaled;
        case 'Divide':
          if (x == 0) throw const _VmFault(ScriptVmFault.operand);
          final quotient = (acc << 16) ~/ x;
          if (quotient > _int32Max || quotient < _int32Min) {
            throw const _VmFault(ScriptVmFault.type);
          }
          acc = quotient;
        case 'Minimum':
          if (x < acc) acc = x;
        case 'Maximum':
          if (x > acc) acc = x;
        case 'And':
          acc = (acc != 0 && x != 0) ? 1 : 0;
        case 'Or':
          acc = (acc != 0 || x != 0) ? 1 : 0;
      }
    }
    _stackTop = base;
    _push(acc);
  }

  void _modulo() {
    final right = _pop();
    final left = _pop();
    if (right == 0) throw const _VmFault(ScriptVmFault.operand);
    _push(right == -1 ? 0 : left.remainder(right));
  }

  void _compare(String mnemonic) {
    final right = _pop();
    final left = _pop();
    final result = switch (mnemonic) {
      'Equal' => left == right,
      'NotEqual' => left != right,
      'Less' => left < right,
      'LessOrEqual' => left <= right,
      'Greater' => left > right,
      _ => left >= right,
    };
    _push(result ? 1 : 0);
  }

  void _readField(int parameter) {
    final index = parameter >> 8;
    final count = parameter & 0xFF;
    if (index >= disassembly.links.length) {
      throw const _VmFault(ScriptVmFault.operand);
    }
    final link = disassembly.links[index];
    final field = _fields[link.blockInfo];
    if (field == null) throw const _VmFault(ScriptVmFault.access);
    if (count == 0 || count > link.cells) throw const _VmFault(ScriptVmFault.operand);
    for (var i = 0; i < count; i++) {
      final at = link.offset + 4 * i;
      var value = 0;
      for (var b = 0; b < 4; b++) {
        if (at + b < link.offset + link.length && at + b < field.size) {
          value |= field.bytes[at + b] << (8 * b);
        }
      }
      _push(value.toSigned(32));
    }
  }

  void _writeField(int parameter) {
    final index = parameter >> 8;
    final count = parameter & 0xFF;
    if (index >= disassembly.links.length) {
      throw const _VmFault(ScriptVmFault.operand);
    }
    final link = disassembly.links[index];
    final field = _fields[link.blockInfo];
    if (field == null) throw const _VmFault(ScriptVmFault.access);
    if (!field.writable) throw const _VmFault(ScriptVmFault.access);
    if (count == 0 || count > link.cells) throw const _VmFault(ScriptVmFault.operand);
    if (_stackTop < count) throw const _VmFault(ScriptVmFault.stack);
    final base = _stackTop - count;
    for (var i = 0; i < count; i++) {
      final at = link.offset + 4 * i;
      for (var b = 0; b < 4; b++) {
        if (at + b < link.offset + link.length && at + b < field.size) {
          field.bytes[at + b] = (_stack[base + i] >> (8 * b)) & 0xFF;
        }
      }
    }
    _stackTop = base;
  }
}

class _VmFault implements Exception {
  const _VmFault(this.code);
  final int code;
}

const int _int32Max = 2147483647;
const int _int32Min = -2147483648;

int _signExtend16(int word) {
  final v = word & 0xFFFF;
  return v >= 0x8000 ? v - 0x10000 : v;
}

/// Runs [image] once with [cells] and returns the observable state after [ticks] dispatches.
ScriptVmResult runScriptImage(
  List<int> image, {
  List<int> cells = const [],
  Map<int, ScriptVmField> fields = const {},
  int ticks = 32,
  int tickMs = 250,
}) => ScriptVm.load(image, cells: cells, fields: fields).run(ticks: ticks, tickMs: tickMs);
