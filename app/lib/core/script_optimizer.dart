/// The compiler's optimisations, applied to the emitted instruction stream.
///
/// Every pass here is a rewrite of [ScriptSourceInstruction] rows after the lowering and before
/// the stack proof, so the image the emitter writes is still the one proof and emitter agree on.
/// The rules are the same for every pass:
///
///  * **Behaviour is the oracle.** A rewrite is kept only when it produces the same cells, the
///    same execution and the same faults. Nothing that can fault at run time is evaluated here
///    (`Divide`/`Modulo` by zero, a Q16.16 result outside the cell, `Absolute` of `INT32_MIN`),
///    and an instruction with an effect (a `WriteField`, a `Call`, `Delay`, `Yield`, `Halt`) is
///    never removed or moved.
///  * **A branch target is a barrier.** No pass rewrites, merges or deletes the instruction a
///    branch, a `Call` or a body entry lands on, so an arrival at a target still executes what it
///    executed before.
///  * **Arithmetic is the VM's, exactly.** `Add`/`Subtract`/`Negate` wrap at 32 bits; `Multiply`
///    is `(a * b) >> 16` with the floor an arithmetic shift gives; `Divide` is `(a << 16) / b`
///    truncating toward zero. A fold computes those, not a reassociated version of them
///    (`ScriptInterp.h` `ScrMulQ`/`ScrDivQ` are the reference).
///  * **The stream is self-describing.** A row's meaning comes from `scriptInstructionTable`, so a
///    pass reads the same mnemonic, arity and parameter kind the disassembler does.
library;

import 'script_disassembler.dart'
    show ScriptInstructionInfo, ScriptParameterKind, scriptInstructionTable;
import 'script_emitter.dart' show ScriptSourceInstruction, scriptOpcodeOfMnemonic;

/// The name of one optimisation pass: what a caller enables, and the key an
/// [ScriptOptResult.counts] entry is reported under.
abstract final class ScriptOptPass {
  /// An expression of literals, or of literals and constants, is computed here.
  static const String fold = 'fold';

  /// A `const` reference that carries a value the immediate can state becomes that immediate.
  static const String propagate = 'propagate';

  /// Instructions no path from a body's entry reaches are removed.
  static const String unreachable = 'unreachable';

  /// An operation with an identity operand collapses to its operand.
  static const String strength = 'strength';

  /// Local shapes of the emitted stream: a jump to a jump, a jump to the next instruction, a
  /// branch over nothing, and a store whose value is pushed straight back and never read again.
  static const String peephole = 'peephole';

  /// A store to a script cell that is overwritten before any read is dropped.
  static const String deadStore = 'dead-store';

  /// A `while` whose condition is a constant false is dropped.
  static const String loop = 'loop';

  /// A pure expression evaluated twice in one basic block with nothing written between is
  /// evaluated once, and the second use reads the cell the first one stored.
  static const String cse = 'cse';

  /// Every pass, in the order they run.
  static const Set<String> all = {
    propagate,
    fold,
    strength,
    loop,
    cse,
    peephole,
    deadStore,
    unreachable,
  };
}

/// One row an optimisation can see: the instruction, the cells a field operation moves, where it
/// stood before the passes, and whether a branch (or `Call`, or body entry) lands on it.
///
/// [origin] and [isTarget] are the two facts a pass needs to be safe across a deletion: a target is
/// never removed, and the result tells the caller where every old index went.
class ScriptOptRow {
  ScriptOptRow(
    this.instruction, {
    required this.origin,
    this.fieldCells = 0,
    this.isTarget = false,
  });

  ScriptSourceInstruction instruction;
  int fieldCells;
  final int origin;
  final bool isTarget;

  /// The mnemonic, or `0xNN` for an opcode with no table row.
  String get mnemonic => instruction.info?.mnemonic ?? '';
}

/// One value on the CSE pass's symbolic stack: how it was computed, the row it started at, the
/// cells it reads, and - once it has been stored - the cell that holds it.
class _CseNode {
  const _CseNode({
    required this.key,
    required this.start,
    required this.cells,
    this.cell,
  });

  final String key;
  final int start;
  final Set<int> cells;
  final int? cell;
}

/// What one run of the passes did: the rewritten stream, its rows' field lengths, where each old
/// instruction index went, and how many instructions each pass removed.
class ScriptOptResult {
  const ScriptOptResult({
    required this.instructions,
    required this.fieldCells,
    required this.indexOf,
    required this.removed,
    required this.counts,
  });

  final List<ScriptSourceInstruction> instructions;

  /// The field length of each [instructions] row, parallel to it.
  final List<int> fieldCells;

  /// Old instruction index to new one. A removed instruction maps to the index of the next
  /// surviving instruction, which is where an arrival at it now lands; an index past the end maps
  /// to [instructions]`.length`.
  final List<int> indexOf;

  /// How many instructions the run removed in total.
  final int removed;

  /// Instructions removed, per pass name.
  final Map<String, int> counts;

  /// The new index of the instruction that stood at [old].
  int map(int old) => old < 0 || old >= indexOf.length ? old : indexOf[old];
}

/// Runs the passes named in [passes] over [instructions].
///
/// [fieldCells] is the parallel list of field lengths (`ReadField`/`WriteField` carry theirs);
/// [data] is the data section, which a fold may append a pooled word to (the caller's own list, so
/// the image carries it); [targets] is every instruction index a branch, a `Call` or a body entry
/// lands on, which no pass may remove. [bodies] is every body's first instruction index, ascending
/// and starting at 0 (main), so the reachability pass knows where a body ends: an instruction may
/// not fall out of one body into the next.
ScriptOptResult optimizeScriptStream(
  List<ScriptSourceInstruction> instructions, {
  List<int> fieldCells = const [],
  List<int>? data,
  Set<int> targets = const {},
  List<int> bodies = const [0],
  Set<String> passes = ScriptOptPass.all,
}) {
  final rows = <ScriptOptRow>[
    for (var i = 0; i < instructions.length; i++)
      ScriptOptRow(
        instructions[i],
        origin: i,
        fieldCells: i < fieldCells.length ? fieldCells[i] : 0,
        isTarget: targets.contains(i),
      ),
  ];
  final stream = _Stream(rows, data ?? <int>[], instructions.length);
  final counts = <String, int>{};
  // A fold exposes another (the `1 + 2 * 3` case folds twice), and one pass can expose another
  // (a strength reduction leaves two literals adjacent), so the chain runs until it is quiet.
  for (var round = 0; round < 4; round++) {
    var changed = false;
    if (passes.contains(ScriptOptPass.propagate)) {
      changed = stream.propagate() || changed;
    }
    if (passes.contains(ScriptOptPass.fold)) changed = stream.fold(counts) || changed;
    if (passes.contains(ScriptOptPass.strength)) {
      changed = stream.strength(counts) || changed;
    }
    if (passes.contains(ScriptOptPass.loop)) {
      changed = stream.loop(counts) || changed;
    }
    if (passes.contains(ScriptOptPass.cse)) {
      changed = stream.cse(counts) || changed;
    }
    if (passes.contains(ScriptOptPass.peephole)) {
      changed = stream.peephole(counts) || changed;
    }
    if (passes.contains(ScriptOptPass.deadStore)) {
      changed = stream.deadStore(counts) || changed;
    }
    if (passes.contains(ScriptOptPass.unreachable)) {
      // Last, so it removes what the folds left behind rather than instructions a later fold
      // would have deleted anyway (which would under-report the fold's own saving).
      changed = stream.pruneUnreachable(bodies, counts) || changed;
    }
    if (!changed) break;
  }
  return ScriptOptResult(
    instructions: [for (final row in rows) row.instruction],
    fieldCells: [for (final row in rows) row.fieldCells],
    indexOf: _indexMap(rows, instructions.length),
    removed: instructions.length - rows.length,
    counts: counts,
  );
}

/// Old index to new, for a stream whose survivors keep their [ScriptOptRow.origin].
///
/// A removed instruction maps to the index of the next survivor (where an arrival at it now
/// lands); a removed tail maps to the stream's length, which is "no instruction here" - no branch
/// may target it, and the caller refuses one that does.
List<int> _indexMap(List<ScriptOptRow> rows, int oldLength) {
  final indexOf = List<int>.filled(oldLength + 1, rows.length);
  for (var i = 0; i < rows.length; i++) {
    indexOf[rows[i].origin] = i;
  }
  indexOf[oldLength] = rows.length;
  for (var i = oldLength - 1; i >= 0; i--) {
    if (indexOf[i] == rows.length) indexOf[i] = indexOf[i + 1];
  }
  return indexOf;
}

/// The working copy a pass rewrites, with the data section a fold pools a wide result into.
class _Stream {
  _Stream(this.rows, this.data, this.length);

  final List<ScriptOptRow> rows;
  final List<int> data;

  /// The stream's instruction count before any pass: an old index, so a body's end stays the
  /// boundary the caller described even after rows have been removed.
  final int length;

  // -- constant folding -------------------------------------------------------------------------

  /// Replaces `literal literal... op` with the one literal the instruction would have computed.
  ///
  /// A fold is skipped whenever the VM's own arithmetic could fault (a zero divisor, a Q16.16
  /// product or quotient outside the cell, `Absolute` of `INT32_MIN`), because an image that
  /// would have faulted must still fault. Returns whether anything was folded.
  bool fold(Map<String, int> counts) {
    var changed = false;
    var i = 0;
    while (i < rows.length) {
      // A window may START on a target - an arrival there executes the whole window as the fall
      // through did - but a target inside it ends the window, because an arrival at it would
      // skip the pushes the fold is about to remove.
      var j = i;
      final values = <int>[];
      final starts = <int>[];
      var folded = false;
      while (j < rows.length) {
        if (j > i && rows[j].isTarget) break;
        final literal = constantOf(rows[j]);
        if (literal != null) {
          values.add(literal);
          starts.add(j);
          j++;
          continue;
        }
        final mnemonic = rows[j].mnemonic;
        final arity = _foldArity(mnemonic, rows[j].instruction.parameter);
        if (arity == null || values.length < arity) break;
        final result = _foldOp(
          mnemonic,
          values.sublist(values.length - arity),
        );
        if (result == null) break;
        final at = starts[starts.length - arity];
        final dropped = j - at;
        rows[at].instruction = literalPush(result);
        rows[at].fieldCells = 0;
        rows.removeRange(at + 1, j + 1);
        counts[ScriptOptPass.fold] = (counts[ScriptOptPass.fold] ?? 0) + dropped;
        values.length -= arity;
        starts.length -= arity;
        values.add(result);
        starts.add(at);
        j = at + 1;
        folded = true;
      }
      if (folded) changed = true;
      i = folded ? i : i + 1;
    }
    return changed;
  }

  /// Replaces a `PushConst` of a word the 16-bit immediate can state with that immediate.
  ///
  /// `const index MAX = 1000` reaches the body as `PushConst` of the data word 1000; after this
  /// pass the stream states `PushImm 1000`, which is the same cell value the data word held, so
  /// nothing about the run changes - the value is simply in the instruction instead of one
  /// indirection away. The 16-bit immediate is sign-extended into the cell, so a word is only
  /// replaced when its own 32-bit value is exactly that sign extension: a Q16.16 whole number
  /// (65,536 per unit) or a `BlockInfo` address never is, and stays a data word.
  bool propagate() {
    var changed = false;
    for (final row in rows) {
      if (row.mnemonic != 'PushConst') continue;
      final at = row.instruction.parameter;
      if (at < 0 || at >= data.length) continue;
      final value = data[at].toSigned(32);
      if (value < -0x8000 || value > 0x7FFF) continue;
      row.instruction = ScriptSourceInstruction.named('PushImm', value & 0xFFFF);
      changed = true;
    }
    return changed;
  }

  /// Collapses `value <identity> op`, where the operation cannot change the value or must
  /// produce the identity itself.
  ///
  /// Four shapes, each one arithmetic fact about the VM's own operations:
  ///
  ///  * `x + 0` and `x - 0` are `x`. `0` here is the cell the immediate 0 pushes, whose 32-bit
  ///    value is 0 in both integer and Q16.16 reading, and `Add`/`Subtract` are wrapping integer
  ///    operations, so adding or subtracting zero is the identity.
  ///  * `x * 0` is 0: `Multiply` is `(a * b) >> 16`, so a zero operand makes the product zero
  ///    whatever the other operand is, and it cannot fault. The other operand's push is deleted
  ///    too when it is a plain push (`Push`/`PushImm`/`PushConst`); a `ReadField` or a conversion is
  ///    left in place, because it can fault and a script that would have faulted must still fault.
  ///  * `x * 1.0` and `x / 1.0` are `x`. The identity is 65,536 - 1.0 in Q16.16 - NOT the integer
  ///    1, because `Multiply` scales: `(x * 1) >> 16` is 0, not x. Division by 1.0 is
  ///    `(x << 16) / 65,536`, which is exact for every x and cannot overflow.
  ///
  /// There is no shift form: this instruction set states no shift instruction
  /// (`scriptInstructionTable`), so `x * 4` and `x / 2` stay a multiply and a divide. That is the
  /// safe answer for the division anyway - `x / 2` truncates toward zero, which a right shift does
  /// not for a negative x.
  bool strength(Map<String, int> counts) {
    var changed = false;
    for (var i = rows.length - 1; i >= 2; i--) {
      final op = rows[i];
      if (op.isTarget) continue;
      final mnemonic = op.mnemonic;
      if (op.instruction.parameter != 2) continue;
      final literal = constantOf(rows[i - 1]);
      if (literal == null) continue;
      final left = rows[i - 2];

      // `x + 0` / `x - 0`: the operation is the identity, so it and its literal both go.
      if ((mnemonic == 'Add' || mnemonic == 'Subtract') && literal == 0) {
        if (rows[i - 1].isTarget) continue;
        rows.removeRange(i - 1, i + 1);
        counts[ScriptOptPass.strength] =
            (counts[ScriptOptPass.strength] ?? 0) + 2;
        changed = true;
        i -= 1;
        continue;
      }

      // `x * 0`: the product is zero whatever x is, so the two become one push of 0.
      if (mnemonic == 'Multiply' && literal == 0) {
        // The multiply consumes BOTH operands and pushes one, so the rewrite is only a rewrite
        // when the left operand's push goes with it: with the operand left in place its value
        // would stay on the stack and every later instruction would read the wrong cell.
        if (rows[i - 1].isTarget || left.isTarget || !_isPlainPush(left)) continue;
        rows[i].instruction = literalPush(0);
        rows[i].fieldCells = 0;
        rows.removeRange(i - 1, i);
        rows.removeAt(i - 2);
        counts[ScriptOptPass.strength] =
            (counts[ScriptOptPass.strength] ?? 0) + 2;
        changed = true;
        i -= 2;
        continue;
      }

      // `x * 1.0` / `x / 1.0`: the literal is the Q16.16 one, and the operation is the identity.
      if ((mnemonic == 'Multiply' || mnemonic == 'Divide') && literal == 65536) {
        if (rows[i - 1].isTarget) continue;
        rows.removeRange(i - 1, i + 1);
        counts[ScriptOptPass.strength] =
            (counts[ScriptOptPass.strength] ?? 0) + 2;
        changed = true;
        i -= 1;
      }
    }
    return changed;
  }

  /// Common subexpression elimination inside a basic block.
  ///
  /// A symbolic stack walks the block: a push of a literal or a cell is a leaf, and a pure
  /// instruction is a node over the nodes it popped. When a node is computed a second time and
  /// the cell the first evaluation was STORED into has not been written since, and none of the
  /// cells the expression reads has been written since, the second evaluation is one `Push` of
  /// that cell.
  ///
  /// Why it cannot change behaviour: the first evaluation stored exactly this value into that
  /// cell, nothing has overwritten the cell, and the expression reads only cells nothing has
  /// written - so the value read back is the value the expression would have produced. Only pure,
  /// non-faulting instructions form a node (`_pureEffect`), so the removed work could neither
  /// fault nor have an effect, and a branch, a call, a `Yield`/`Delay`, a field operation or a
  /// target ends the block and clears the table.
  bool cse(Map<String, int> counts) {
    var changed = false;
    final table = <String, _CseNode>{};
    final stack = <_CseNode>[];
    var i = 0;
    while (i < rows.length) {
      final row = rows[i];
      if (row.isTarget) {
        // A branch lands here with a stack this walk knows nothing about, so the block starts
        // again - but the instruction itself is still modelled, because a push that a branch
        // lands on begins the new block.
        stack.clear();
        table.clear();
      }
      final leaf = _leafKey(row);
      if (leaf != null) {
        stack.add(
          _CseNode(
            key: leaf,
            start: i,
            cells: row.mnemonic == 'Push' ? {row.instruction.parameter} : const {},
          ),
        );
        i++;
        continue;
      }
      if (row.mnemonic == 'Store') {
        final cell = row.instruction.parameter;
        if (stack.isEmpty) {
          stack.clear();
          table.clear();
          i++;
          continue;
        }
        final node = stack.removeLast();
        // Every entry that stored into this cell, or that READS it, is invalid now: the cell holds
        // a new value, so a later identical computation would not read what the first one read.
        table.removeWhere((key, value) => value.cell == cell || value.cells.contains(cell));
        // The cell now holds the node's value, so a later identical node may read it - but only
        // when computing that node did not read the cell itself. `a = a + 1` reads `a`: the new
        // `a` is not the value that expression produces for a later `a + 1`, which needs the OLD
        // `a`, so the entry stays dropped rather than being put back.
        if (!node.cells.contains(cell)) {
          table[node.key] = _CseNode(
            key: node.key,
            start: node.start,
            cells: node.cells,
            cell: cell,
          );
        }
        i++;
        continue;
      }
      final effect = _nodeEffect(row.mnemonic, row.instruction.parameter);
      // A node joins its operands, so it needs at least one. Every zero-pop, one-push instruction
      // is a leaf push, and a leaf is handled above by its key: reaching here with `$1 == 0` means
      // `_leafKey` was null, i.e. a `PushConst` the data section cannot resolve (no `data` was
      // passed). That push is not a zero-operand node - modelling it as one would take
      // `args.first` on an empty list - so the block ends, as it does for an unresolvable row.
      if (effect == null ||
          effect.$2 != 1 ||
          effect.$1 == 0 ||
          stack.length < effect.$1) {
        stack.clear();
        table.clear();
        i++;
        continue;
      }
      final args = stack.sublist(stack.length - effect.$1);
      final key =
          '${row.mnemonic}:${row.instruction.parameter}(${args.map((a) => a.key).join('|')})';
      final hit = table[key];
      if (hit != null && hit.cell != null) {
        final start = args.first.start;
        rows[start].instruction = ScriptSourceInstruction.named('Push', hit.cell!);
        rows[start].fieldCells = 0;
        final removed = i - start;
        rows.removeRange(start + 1, i + 1);
        counts[ScriptOptPass.cse] = (counts[ScriptOptPass.cse] ?? 0) + removed;
        changed = true;
        stack.removeRange(stack.length - effect.$1, stack.length);
        stack.add(_CseNode(key: key, start: start, cells: hit.cells, cell: hit.cell));
        i = start + 1;
        continue;
      }
      final cells = <int>{for (final a in args) ...a.cells};
      stack.removeRange(stack.length - effect.$1, stack.length);
      stack.add(_CseNode(key: key, start: args.first.start, cells: cells));
      i++;
    }
    return changed;
  }

  /// The `(pops, pushes)` of an instruction the CSE pass may model, or null.
  ///
  /// Wider than `_pureEffect`, because this pass REPLACES a recomputation with a read of the cell
  /// the first evaluation stored - it does not delete work. An instruction that can fault
  /// (`Multiply`'s TYPE, `IntToNumber`'s TYPE, `Absolute` at INT32_MIN, a zero `Divide`/`Modulo`)
  /// is safe to model: the two evaluations have the same operands from the same unchanged cells,
  /// so the first one would have faulted and stopped the script before the second could run.
  (int, int)? _nodeEffect(String mnemonic, int parameter) {
    final pure = _pureEffect(mnemonic, parameter);
    if (pure != null) return pure;
    switch (mnemonic) {
      case 'Multiply':
      case 'Divide':
        return (parameter, 1);
      case 'Modulo':
        return (2, 1);
      case 'IntToNumber':
      case 'Absolute':
        return (1, 1);
      case 'Power':
        return (2, 1);
    }
    return null;
  }

  /// The key a leaf push names: its value or the cell it reads.
  String? _leafKey(ScriptOptRow row) {
    switch (row.mnemonic) {
      case 'Push':
        return 'cell:${row.instruction.parameter}';
      case 'PushImm':
      case 'PushConst':
        final value = constantOf(row);
        return value == null ? null : 'lit:$value';
    }
    return null;
  }

  /// Drops a `while` whose condition is a constant false.
  ///
  /// The lowering emits the condition and then `While exit`: `PushImm 0; While exit` pops the zero
  /// and jumps, so the loop never runs and both instructions are one `Jump exit`. The body becomes
  /// unreachable by the same rewrite (its only entry was the `While`'s fall through), and the
  /// reachability pass removes it - so the whole loop disappears, back edge and `Yield` included.
  ///
  /// `While` itself pops its condition (`1 -> 0`), which is why the pair is safe to replace when
  /// nothing lands on the `While`: an arrival there must still find a value to pop.
  bool loop(Map<String, int> counts) {
    var changed = false;
    for (var i = rows.length - 2; i >= 0; i--) {
      if (rows[i + 1].mnemonic != 'While') continue;
      if (rows[i + 1].isTarget) continue;
      final condition = constantOf(rows[i]);
      if (condition != 0) continue;
      final exit = rows[i + 1].instruction.parameter;
      rows[i].instruction = ScriptSourceInstruction.named('Jump', exit);
      rows.removeAt(i + 1);
      counts[ScriptOptPass.loop] = (counts[ScriptOptPass.loop] ?? 0) + 1;
      changed = true;
    }
    return changed;
  }

  /// Drops a store to a script cell that is overwritten before any read.
  ///
  /// The scan walks a basic block (a target, a branch, a call, a `Yield`/`Delay` or a stack
  /// address breaks the block) keeping the cell each `Store` wrote since its last read. A second
  /// `Store` to the same cell with no `Push` of it between makes the first store dead: its value is
  /// never read. The store is then removed with the pure expression that produced its value
  /// (`_dropValue`), or replaced by a `Drop` when that expression can fault or has an effect, so
  /// the stack stays balanced either way.
  ///
  /// Only `Store` (a script cell) is ever considered. A field write is a `WriteField`, which this
  /// pass never touches: a block write has an effect on the device - it can fire a trigger and a
  /// later write cannot undo it - so the same shape through an alias is not dead at all.
  bool deadStore(Map<String, int> counts) {
    var changed = false;
    var at = 0;
    final pending = <int, int>{};
    while (at < rows.length) {
      final row = rows[at];
      // A target does NOT end the block on its own: a branch that lands on a `Store` still
      // overwrites the cell, so the store it kills is dead on every path. The removal itself is
      // what checks the target (a store a branch lands on becomes a pop, never nothing), and a
      // target between the two stores only makes the answer more conservative, because the
      // intervening rows are scanned in order whatever the control flow does.
      switch (row.mnemonic) {
        case 'Store':
          final cell = row.instruction.parameter;
          final before = pending[cell];
          if (before != null) {
            // The earlier store's value is overwritten before anything reads it.
            _dropValue(before);
            counts[ScriptOptPass.deadStore] =
                (counts[ScriptOptPass.deadStore] ?? 0) + _dropValueRemoved;
            changed = true;
            pending.clear();
            at = 0;
            continue;
          }
          pending[cell] = at;
        case 'Push':
          pending.remove(row.instruction.parameter);
        case 'PushN':
        case 'PullN':
        case 'Copy':
        case 'CopyFromConst':
        case 'Yield':
        case 'Delay':
        case 'Call':
        case 'CallLib':
        case 'Return':
        case 'Halt':
        case 'Error':
        case 'Jump':
        case 'If':
        case 'While':
        case 'WaitUntil':
        case 'Start':
        case 'Stop':
        case 'Pause':
        case 'Resume':
        case 'LoadScript':
        case 'UnloadScript':
          pending.clear();
        default:
          break;
      }
      at++;
    }
    return changed;
  }

  /// How many rows the last successful [_dropValue] removed.
  int _dropValueRemoved = 0;

  /// Removes the instruction at [store] - a `Store` whose value is dead - together with the pure
  /// instructions that produced the value, or turns it into a `Drop` when they cannot go.
  ///
  /// The walk is backwards over the stack the store consumed: `Push`/`PushImm`/`PushConst` push one
  /// cell and consume none, a pure arithmetic instruction consumes its count and pushes one, and a
  /// conversion consumes one and pushes one. Anything else - a load, a call, an instruction that can
  /// fault (`Divide`, `Modulo`, `Power`, `Multiply`'s TYPE), or a row a branch lands on - stops the
  /// walk, and then only the store itself is replaced by a `Drop`.
  bool _dropValue(int store) {
    _dropValueRemoved = 0;
    // A store a branch lands on cannot be removed at all: an arrival there pops a value this walk
    // knows nothing about, so replacing the store with nothing would leave that arrival popping
    // an instruction that is gone. It becomes a `Drop`, which pops exactly what it popped.
    if (rows[store].isTarget) {
      rows[store].instruction = ScriptSourceInstruction.named('Drop');
      rows[store].fieldCells = 0;
      _dropValueRemoved = 1;
      return false;
    }
    var need = 1;
    var at = store - 1;
    var start = store;
    while (need > 0 && at >= 0) {
      final row = rows[at];
      if (row.isTarget) break;
      final effect = _pureEffect(row.mnemonic, row.instruction.parameter);
      if (effect == null || effect.$2 != 1) break;
      need = need - 1 + effect.$1;
      start = at;
      at--;
    }
    if (need == 0) {
      final removed = store - start + 1;
      rows.removeRange(start, store + 1);
      _dropValueRemoved = removed;
      return true;
    }
    // The walk stopped (a target, or an instruction that can fault). A single plain push right
    // before the store is still removable on its own: pushing a value and dropping it again is
    // nothing, and it cannot fault. The PUSH may be a branch target - an arrival at it would push
    // and drop, which is where the arrival now lands - but the store may not be, because an
    // arrival there would pop a value the removed push no longer supplied.
    if (store >= 1 && !rows[store].isTarget) {
      final push = _pureEffect(
        rows[store - 1].mnemonic,
        rows[store - 1].instruction.parameter,
      );
      if (push != null && push.$1 == 0 && push.$2 == 1) {
        rows.removeRange(store - 1, store + 1);
        _dropValueRemoved = 2;
        return true;
      }
    }
    rows[store].instruction = ScriptSourceInstruction.named('Drop');
    rows[store].fieldCells = 0;
    _dropValueRemoved = 1;
    return false;
  }

  /// The `(pops, pushes)` of [mnemonic] when it is pure and cannot fault at run time, else null.
  ///
  /// `Multiply` is deliberately absent: a Q16.16 product outside the cell is a TYPE fault, so an
  /// expression containing one is not removable even when its result is thrown away. So are
  /// `IntToNumber` (TYPE beyond +-32767) and `Absolute` (TYPE at INT32_MIN): a script that would
  /// have faulted must still fault, and removing the instruction that faults is the one way this
  /// pass could change behaviour.
  (int, int)? _pureEffect(String mnemonic, int parameter) {
    switch (mnemonic) {
      case 'Push':
      case 'PushImm':
      case 'PushConst':
        return (0, 1);
      case 'Add':
      case 'Subtract':
      case 'Minimum':
      case 'Maximum':
      case 'And':
      case 'Or':
        return (parameter, 1);
      case 'Negate':
      case 'Not':
      case 'NumberToInt':
      case 'ToBool':
        return (1, 1);
      case 'Xor':
      case 'Equal':
      case 'NotEqual':
      case 'Less':
      case 'LessOrEqual':
      case 'Greater':
      case 'GreaterOrEqual':
        return (2, 1);
      case 'Limit':
        return (3, 1);
    }
    return null;
  }

  /// The local shapes of the emitted stream, each proved on its own sequence.
  ///
  ///  * **A jump to a jump is retargeted.** `Jump L1` where L1 holds `Jump L2` becomes `Jump L2`,
  ///    and so does an `If` (or `While`/`WaitUntil`) whose target holds one: the extra hop is a
  ///    dispatch that cannot change the destination.
  ///  * **A jump to the next instruction is deleted.** `Jump i+1` and falling through are the same
  ///    execution, and the deletion is sound even when a branch lands on the jump, because the
  ///    arrival now lands on the instruction the jump went to.
  ///  * **A branch over nothing becomes a pop.** `If L` with L == i+1 pops its condition and
  ///    carries on either way, which is exactly `Drop`.
  ///  * **A store whose value is pushed back and never read again is removed with the push.** The
  ///    pair `Store c; Push c` is the value staying on the stack where it already was, so long as
  ///    cell c is named nowhere else in the stream: no other `Push`/`Store` of it, so nothing can
  ///    observe that c was never written. This is the only shape in this set that can save
  ///    instructions - and it is the one the instruction set makes possible, because `Store` pops
  ///    (`1 -> 0`) and no keep-value store exists.
  bool peephole(Map<String, int> counts) {
    var changed = false;
    final byOrigin = <int, ScriptOptRow>{for (final row in rows) row.origin: row};

    // A jump to a jump: one hop fewer, same destination.
    for (final row in rows) {
      if (!_isBranch(row.mnemonic)) continue;
      var target = row.instruction.parameter;
      var hops = 0;
      while (hops < 8) {
        final at = byOrigin[target];
        if (at == null || at.mnemonic != 'Jump' || at.isTarget) break;
        target = at.instruction.parameter;
        hops++;
      }
      if (target != row.instruction.parameter) {
        row.instruction = ScriptSourceInstruction(row.instruction.opcode, target & 0xFFFF);
        changed = true;
      }
    }

    for (var i = 0; i + 1 < rows.length; i++) {
      final next = rows[i + 1].origin;
      final landsOnNext = rows[i].instruction.parameter == next;
      if (!landsOnNext) continue;
      if (rows[i].mnemonic == 'Jump') {
        rows.removeAt(i);
        counts[ScriptOptPass.peephole] = (counts[ScriptOptPass.peephole] ?? 0) + 1;
        changed = true;
        i--;
        continue;
      }
      if (rows[i].mnemonic == 'If') {
        rows[i].instruction = ScriptSourceInstruction.named('Drop');
        changed = true;
      }
    }

    // `Store c; Push c` with cell c named nowhere else.
    final mentions = <int, int>{};
    void name(int cell) => mentions[cell] = (mentions[cell] ?? 0) + 1;
    for (final row in rows) {
      if (row.mnemonic == 'Push' || row.mnemonic == 'Store') name(row.instruction.parameter);
    }
    for (var i = rows.length - 2; i >= 0; i--) {
      if (rows[i].mnemonic != 'Store' || rows[i + 1].mnemonic != 'Push') continue;
      if (rows[i].instruction.parameter != rows[i + 1].instruction.parameter) continue;
      final cell = rows[i].instruction.parameter;
      if (mentions[cell] != 2) continue;
      if (rows[i].isTarget || rows[i + 1].isTarget) continue;
      rows.removeRange(i, i + 2);
      counts[ScriptOptPass.peephole] = (counts[ScriptOptPass.peephole] ?? 0) + 2;
      changed = true;
    }
    return changed;
  }

  /// Whether [mnemonic] is a branch that reads its target and nothing else.
  bool _isBranch(String mnemonic) =>
      mnemonic == 'Jump' || mnemonic == 'If' || mnemonic == 'While' || mnemonic == 'WaitUntil';

  /// A push that cannot fault and yields one cell: what `x * 0` may drop with the multiply.
  bool _isPlainPush(ScriptOptRow row) {
    switch (row.mnemonic) {
      case 'Push':
      case 'PushImm':
      case 'PushConst':
        return true;
    }
    return false;
  }

  /// Removes every instruction no path from a body's entry reaches.
  ///
  /// A body's entry is reachable by definition (it is what a `Call` names), and the walk follows
  /// the table's own successors: `Halt`/`Return`/`Error` end a path, `Jump` has its target alone,
  /// `If`/`While`/`WaitUntil` have their target and their fall through, everything else falls
  /// through. An instruction the walk never reaches cannot execute, so removing it changes
  /// nothing about a run - and a statement written after `end` or `return` is exactly that.
  bool pruneUnreachable(List<int> bodies, Map<String, int> counts) {
    if (bodies.isEmpty) return false;
    final byOrigin = <int, ScriptOptRow>{for (final row in rows) row.origin: row};
    final live = <int>{};
    for (var b = 0; b < bodies.length; b++) {
      final start = bodies[b];
      final end = b + 1 < bodies.length ? bodies[b + 1] : length;
      if (start >= end) continue;
      final stack = <int>[start];
      while (stack.isNotEmpty) {
        final at = stack.removeLast();
        if (at < start || at >= end) continue;
        if (!live.add(at)) continue;
        final row = byOrigin[at];
        if (row == null) {
          // A row a fold removed: its instruction is gone and execution falls through where it
          // stood, so the path continues at the next index.
          stack.add(at + 1);
          continue;
        }
        switch (row.mnemonic) {
          case 'Halt':
          case 'Return':
          case 'Error':
            break;
          case 'Jump':
            stack.add(row.instruction.parameter);
          case 'If':
          case 'While':
          case 'WaitUntil':
            stack.add(row.instruction.parameter);
            stack.add(at + 1);
          default:
            stack.add(at + 1);
        }
      }
    }
    final before = rows.length;
    rows.removeWhere((row) => !live.contains(row.origin));
    final removed = before - rows.length;
    if (removed > 0) {
      counts[ScriptOptPass.unreachable] =
          (counts[ScriptOptPass.unreachable] ?? 0) + removed;
    }
    return removed > 0;
  }

  /// The value a push row delivers, or null when the row is not a push of a constant.
  ///
  /// A `PushConst` reads the data section: it pushes the word at that offset, which is what the
  /// image holds, so a constant reached through a `const` folds to the same value a literal does.
  int? constantOf(ScriptOptRow row) {
    switch (row.mnemonic) {
      case 'PushImm':
        return _signExtend16(row.instruction.parameter);
      case 'PushConst':
        final at = row.instruction.parameter;
        if (at < 0 || at >= data.length) return null;
        return data[at].toSigned(32);
    }
    return null;
  }

  /// The push of [value]: an immediate when it fits one, else a pooled data word.
  ///
  /// The shape is the compile's own (`_Compiler._pushLiteral`): a value the 16-bit immediate
  /// cannot state is a `PushConst` of a word the data section holds, deduplicated in place.
  ScriptSourceInstruction literalPush(int value) {
    if (value >= -0x8000 && value <= 0x7FFF) {
      return ScriptSourceInstruction.named('PushImm', value & 0xFFFF);
    }
    var index = data.indexOf(value);
    if (index < 0) {
      index = data.length;
      data.add(value);
    }
    return ScriptSourceInstruction.named('PushConst', index);
  }
}

/// The operands an instruction consumes, or null when it is not one this pass folds.
int? _foldArity(String mnemonic, int parameter) {
  switch (mnemonic) {
    case 'Add':
    case 'Subtract':
    case 'Multiply':
    case 'Divide':
    case 'Modulo':
    case 'Minimum':
    case 'Maximum':
    case 'And':
    case 'Or':
      return parameter >= 1 && parameter <= 16 ? parameter : null;
    case 'Limit':
      return 3;
    case 'Absolute':
    case 'Negate':
    case 'Not':
    case 'IntToNumber':
    case 'NumberToInt':
    case 'ToBool':
      return 1;
    case 'Xor':
    case 'Equal':
    case 'NotEqual':
    case 'Less':
    case 'LessOrEqual':
    case 'Greater':
    case 'GreaterOrEqual':
      return 2;
  }
  return null;
}

/// What the VM computes for [operands], or null when the answer is not a value it would have
/// produced without a fault.
///
/// Every branch mirrors `ScriptInterp.h`: `Add`/`Subtract`/`Negate` wrap at 32 bits, `Multiply`
/// and `Divide` are the Q16.16 helpers with their range faults, `Modulo` answers 0 for a divisor
/// of -1 (the host's `idiv` would overflow on `INT32_MIN`), `And`/`Or`/`Xor`/`Not` are the 0/1
/// logic the VM folds, and `Minimum`/`Maximum`/`Limit`/the comparisons are signed.
int? _foldOp(String mnemonic, List<int> operands) {
  switch (mnemonic) {
    case 'Add':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        acc = _int32(acc + x);
      }
      return acc;
    case 'Subtract':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        acc = _int32(acc - x);
      }
      return acc;
    case 'Multiply':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        final scaled = (acc * x) >> 16;
        if (scaled > _int32Max || scaled < _int32Min) return null;
        acc = scaled;
      }
      return acc;
    case 'Divide':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        if (x == 0) return null;
        final quotient = (acc << 16) ~/ x;
        if (quotient > _int32Max || quotient < _int32Min) return null;
        acc = quotient;
      }
      return acc;
    case 'Modulo':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        if (x == 0) return null;
        acc = x == -1 ? 0 : acc.remainder(x);
      }
      return acc;
    case 'Minimum':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        if (x < acc) acc = x;
      }
      return acc;
    case 'Maximum':
      var acc = operands.first;
      for (final x in operands.skip(1)) {
        if (x > acc) acc = x;
      }
      return acc;
    case 'And':
      return operands.every((v) => v != 0) ? 1 : 0;
    case 'Or':
      return operands.any((v) => v != 0) ? 1 : 0;
    case 'Xor':
      return (operands[0] != 0) != (operands[1] != 0) ? 1 : 0;
    case 'Not':
      return operands[0] == 0 ? 1 : 0;
    case 'IntToNumber':
      // `Int << 16`, and a TYPE fault beyond the range a Q16.16 whole number can state.
      if (operands[0] > 32767 || operands[0] < -32768) return null;
      return operands[0] << 16;
    case 'NumberToInt':
      // `V / 65536`, rounding toward zero.
      return operands[0] ~/ 65536;
    case 'ToBool':
      return operands[0] != 0 ? 1 : 0;
    case 'Negate':
      return _int32(-operands[0]);
    case 'Absolute':
      if (operands[0] == _int32Min) return null;
      return operands[0].abs();
    case 'Limit':
      var value = operands[0];
      if (value < operands[1]) value = operands[1];
      if (value > operands[2]) value = operands[2];
      return value;
    case 'Equal':
      return operands[0] == operands[1] ? 1 : 0;
    case 'NotEqual':
      return operands[0] != operands[1] ? 1 : 0;
    case 'Less':
      return operands[0] < operands[1] ? 1 : 0;
    case 'LessOrEqual':
      return operands[0] <= operands[1] ? 1 : 0;
    case 'Greater':
      return operands[0] > operands[1] ? 1 : 0;
    case 'GreaterOrEqual':
      return operands[0] >= operands[1] ? 1 : 0;
  }
  return null;
}

const int _int32Max = 2147483647;
const int _int32Min = -2147483648;

/// The 32-bit cell [value] wraps to (`Add`/`Subtract`/`Negate`, `ScriptInterp.h`).
int _int32(int value) => value.toSigned(32);

/// The value a 16-bit immediate means: sign-extended into the cell (`Script.md:105`).
int _signExtend16(int word) {
  final v = word & 0xFFFF;
  return v >= 0x8000 ? v - 0x10000 : v;
}

/// The table row of [mnemonic], for a caller that wants the parameter kind. Unused names answer
/// null: the passes recognise their own patterns, and an unknown mnemonic is not one.
ScriptInstructionInfo? scriptInstructionNamed(String mnemonic) {
  final opcode = scriptOpcodeOfMnemonic(mnemonic);
  if (opcode == null) return null;
  return scriptInstructionTable[opcode];
}

/// True when [instruction]'s parameter is an instruction index (`If`, `While`, `Jump`, `Call`,
/// `WaitUntil`, `CallLib`'s replacement): what a pass must retarget when it moves instructions.
bool scriptInstructionBranches(ScriptSourceInstruction instruction) {
  final kind = instruction.info?.parameterKind;
  return kind == ScriptParameterKind.branchTarget;
}
