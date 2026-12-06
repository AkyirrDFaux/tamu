/// The wire type code a written script type states (owner, 2026-12-06).
///
/// A container's SHAPE lives in its type code, so the language's `vector<n>` and `matrix<r, c>` have
/// exactly one wire form:
///
///   `vector<n>`    -> 0x0100 | n
///   `matrix<r, c>` -> 0x0200 | (r-1) << 4 | (c-1)
///
/// The arithmetic itself is [vectorTypeCode]/[matrixTypeCode] in `types.dart`; this file is only the
/// mapping from the language's spelling to those codes, in one place, so no call site repeats it.
///
/// A shape the code cannot hold is refused BY NAME at the point the text states it (`script_parser`
/// refuses `vector<256>` and `matrix<17, 3>`), which is why the builders never mask: by the time a
/// [ScriptType] reaches here its shape is one the wire can state.
library;

import 'script_ast.dart';
import 'types.dart';

/// The single wire value type code [type] states, or null when it states none.
///
/// Null means "one value code cannot state this": a `struct` is a laid-out group of cells with no
/// single word naming its shape, and a container whose shape is outside the encoding's range has no
/// code at all. The latter is refused BY NAME where the text states it (`script_parser` refuses
/// `vector<256>` and `matrix<17, 3>`), so a [ScriptType] built by hand is the only way to get here
/// with one - and it answers null rather than masking the shape into a different value.
int? scriptValueTypeCode(ScriptType type) {
  switch (type.kind) {
    case ScriptTypeKind.number:
      return DataType.number.value;
    case ScriptTypeKind.indexCell:
      return DataType.integer.value;
    case ScriptTypeKind.bool:
      return DataType.bool_.value;
    case ScriptTypeKind.colour:
      return DataType.colour.value;
    case ScriptTypeKind.uint32:
      return DataType.uint32.value;
    case ScriptTypeKind.unknown:
      return DataType.none.value;
    case ScriptTypeKind.vector:
      final n = type.vectorLength ?? 0;
      return n >= 1 && n <= 255 ? vectorTypeCode(n) : null;
    case ScriptTypeKind.matrix:
      final rows = type.matrixRows ?? 0;
      final cols = type.matrixColumns ?? 0;
      return rows >= 1 && rows <= 16 && cols >= 1 && cols <= 16
          ? matrixTypeCode(rows, cols)
          : null;
    case ScriptTypeKind.named:
      return null;
  }
}
