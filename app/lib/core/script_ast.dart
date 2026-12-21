/// The script language's syntax tree, as `Docs/Services/Script Language.md` ("Grammar") states it.
///
/// One node per production: a declaration, a statement or an expression, each carrying the
/// 1-based [ScriptNode.line] and [ScriptNode.column] of the token that opens it, so every
/// diagnostic can name a place. The tree is the front end's whole output; the compile step lowers
/// it, and the printer walks it back to text.
///
/// What the tree keeps so a printer can reproduce the text: the source spelling of every number
/// literal ([ScriptLiteral.source]), a subscript's own spelling ([ScriptIndex.indexSource]), the
/// declared type text ([ScriptType.text]), and the order of every list. What it does not keep:
/// comments, blank lines, the spaces between tokens, and the shape of parentheses in an
/// expression (`(a + b) * c` is the same tree as `a + b` grouped by precedence, so a printer
/// re-derives the parentheses it needs). Those four are named in the handoff.
library;

/// A node of the tree, with the 1-based line and column of the token that opens it.
abstract class ScriptNode {
  const ScriptNode(this.line, this.column);

  /// The 1-based source line the node starts on.
  final int line;

  /// The 1-based column of the node's first token.
  final int column;
}

/// What a [ScriptType] names (`Script Language.md` "Grammar" `type`, `scalar-type`, `matrix-type`).
///
/// The `index` cell type is spelled `indexCell` because `Enum` already has an `index` member.
/// `uint32` and `unknown` are appended so the members that came before keep their `Enum.index`.
enum ScriptTypeKind { number, indexCell, bool, colour, vector, matrix, named, uint32, unknown }

/// A written type: one of the five scalar types, `vector<n>`, `matrix<r, c>`, or the name of a
/// declared struct.
///
/// `Script Language.md:90`: "A struct's fields are the five scalar types, so no struct holds
/// another", so a [ScriptTypeKind.named] type is a body-level type only.
class ScriptType {
  const ScriptType._(
    this.kind, {
    this.vectorLength,
    this.matrixRows,
    this.matrixColumns,
    this.name,
  });

  /// `number`.
  const ScriptType.number() : this._(ScriptTypeKind.number);

  /// `index`.
  const ScriptType.index() : this._(ScriptTypeKind.indexCell);

  /// `bool`.
  const ScriptType.bool() : this._(ScriptTypeKind.bool);

  /// `colour`.
  const ScriptType.colour() : this._(ScriptTypeKind.colour);

  /// `uint32`: one cell holding a raw 32-bit unsigned value, 0 to 4294967295.
  ///
  /// A Register `Uint32` field binds to this type 1:1 - the cell IS the field's four bytes, with
  /// no `IntToNumber` and no view through `index` - so a write puts the value's own 32-bit word on
  /// the wire (Akyirr, 2026-12-06: "make uint32 a separate datatype (if it exists in register, it
  /// should be in script too)").
  const ScriptType.uint32() : this._(ScriptTypeKind.uint32);

  /// `unknown`: one cell whose own type the body does not state.
  ///
  /// It is a TYPE, not a wildcard that silences the checker (Akyirr, 2026-12-06: "if type is unknown
  /// it's acceptable to say so in the variable declaration ... Try to backpropagate it from the
  /// outputs, but if it is uncertain leave the type unknown"). The cell is a raw 32-bit word:
  ///
  ///  * a store and a load apply no conversion to it;
  ///  * an operation over it takes the meaning of a typed operand (`number` on either side makes the
  ///    arithmetic `number`) and is `unknown` itself when no operand fixes one;
  ///  * a value of it cannot be assigned to a variable or stored into a field of known type: the
  ///    language has no conversion from `unknown`, so that is refused by kind rather than guessed;
  ///  * it has no size of its own beyond the one cell, so `vector<unknown>` and `matrix<unknown, 3>`
  ///    are refused - a shape is written in `number` cells.
  ///
  /// The decompiler writes it for a recovered declaration whose type the instruction stream does
  /// not fix (card t_e3198576): the honest form, never a guessed `number`.
  const ScriptType.unknown() : this._(ScriptTypeKind.unknown);

  /// `vector<n>`, n elements of `number`.
  const ScriptType.vector(int length) : this._(ScriptTypeKind.vector, vectorLength: length);

  /// `matrix<r, c>`, r rows of c `number` cells, row-major (`Script Language.md:83,134-136`).
  const ScriptType.matrix(int rows, int columns)
    : this._(
        ScriptTypeKind.matrix,
        matrixRows: rows,
        matrixColumns: columns,
      );

  /// The name of a declared `struct`.
  const ScriptType.named(String name) : this._(ScriptTypeKind.named, name: name);

  final ScriptTypeKind kind;

  /// The element count of a `vector<n>`, and null for every other kind.
  final int? vectorLength;

  /// The row count of a `matrix<r, c>`, and null for every other kind.
  final int? matrixRows;

  /// The column count of a `matrix<r, c>`, and null for every other kind.
  final int? matrixColumns;

  /// The struct's name for a [ScriptTypeKind.named] type, and null otherwise.
  final String? name;

  /// Whether the type is one of the scalar types (so a `struct` field may hold it).
  ///
  /// `unknown` is one of them: it is one cell, and what that cell means is what is not stated
  /// (card t_e3198576).
  bool get isScalar =>
      kind != ScriptTypeKind.vector &&
      kind != ScriptTypeKind.matrix &&
      kind != ScriptTypeKind.named;

  /// Whether the type is a container of cells: a vector or a matrix.
  bool get isCompound =>
      kind == ScriptTypeKind.vector || kind == ScriptTypeKind.matrix;

  /// The type as the language writes it.
  String get text => switch (kind) {
    ScriptTypeKind.number => 'number',
    ScriptTypeKind.indexCell => 'index',
    ScriptTypeKind.bool => 'bool',
    ScriptTypeKind.colour => 'colour',
    ScriptTypeKind.uint32 => 'uint32',
    ScriptTypeKind.unknown => 'unknown',
    ScriptTypeKind.vector => 'vector<$vectorLength>',
    ScriptTypeKind.matrix => 'matrix<$matrixRows, $matrixColumns>',
    ScriptTypeKind.named => name!,
  };

  @override
  bool operator ==(Object other) =>
      other is ScriptType &&
      other.kind == kind &&
      other.vectorLength == vectorLength &&
      other.matrixRows == matrixRows &&
      other.matrixColumns == matrixColumns &&
      other.name == name;

  @override
  int get hashCode =>
      Object.hash(kind, vectorLength, matrixRows, matrixColumns, name);

  @override
  String toString() => text;
}

/// A declaration: `binding`, `constant`, `variable`, `struct` or `function`
/// (`Script Language.md:13`).
abstract class ScriptDeclaration extends ScriptNode {
  const ScriptDeclaration(super.line, super.column);
}

/// A statement: one of the fourteen productions `Script Language.md:30-33` lists.
abstract class ScriptStatement extends ScriptNode {
  const ScriptStatement(super.line, super.column);
}

/// A whole script: `declaration* statement*` (`Script Language.md:12`).
class ScriptProgram extends ScriptNode {
  const ScriptProgram({required this.declarations, required this.statements})
    : super(1, 1);

  final List<ScriptDeclaration> declarations;
  final List<ScriptStatement> statements;

  /// The struct declarations, in declaration order.
  Iterable<ScriptStructDecl> get structs =>
      declarations.whereType<ScriptStructDecl>();

  /// The function declarations, in declaration order.
  Iterable<ScriptFunctionDecl> get functions =>
      declarations.whereType<ScriptFunctionDecl>();
}

/// The field a statement or an alias names (`Script Language.md:96`).
///
/// One node, three routes to one address, mixable per component (owner, 2026-12-06):
///  * a **name** - `@LeftEye.Pupil.Size`: a dynamic block by its own name, then the field's and
///    the key's names as the setup states them;
///  * a **static block by type** - `@Fan[0].Value`: the block type's name, the instance in `[]`,
///    then the field's name;
///  * **numbers** - `@0.1.5.4`: `type.instance.field.key`, the four levels of the `BlockInfo` the
///    `.DI` record carries, or `@type.field` for the older two-number form;
///  * any component may be a name or a number independently (`@LeftEye.5.Size`, `@0.1.Value`,
///    `@Fan[0].5.4`). A component that starts with a digit is an index; anything else is a name,
///    which is what makes the two routes unambiguous, so no name may begin with a numeral.
///
/// A **key** is a COMPONENT of the address (`@Block.Field.Size`, `@Block.Field.4`), never a
/// subscript (owner, 2026-12-06; card t_10773674): a dictionary field's keys are already named
/// (`renderDictKeyName`), so the text states the entry's name and the compile resolves it to the
/// key index through the field's dict type, or states the index itself. A `[...]` after the FIELD
/// is the older subscript spelling, read only so the compile can refuse it naming the component
/// form; the one bracket the language has names a static block's instance (`@Fan[0]`).
class ScriptFieldRef extends ScriptNode {
  /// Builds a reference from the components the text wrote. Every component is optional because
  /// the text may name any of them by name or by number.
  const ScriptFieldRef.addressed(
    super.line,
    super.column, {
    this.block,
    this.typeName,
    this.blockType,
    this.instance,
    this.field,
    this.fieldIndex,
    this.key,
    this.keySource,
    this.dictName,
    this.keyIndex,
  });

  /// `@Block.Field`, or `@Block.Field.Name` for one dictionary entry.
  const ScriptFieldRef.named(
    super.line,
    super.column,
    this.block,
    this.field, {
    this.key,
    this.keySource,
    this.dictName,
  }) : typeName = null,
       blockType = null,
       instance = null,
       fieldIndex = null,
       keyIndex = null;

  /// The block's own name (`LeftEye`), for a block named as the setup names it.
  final String? block;

  /// The block type's name (`Fan`) of a static block written `Type[instance]`.
  final String? typeName;

  /// The block type's index, for a block written numerically.
  final int? blockType;

  /// The block instance: after `Type[...]`, or the second of a numeric `type.instance` pair.
  ///
  /// Null is one thing, structural: a block named by its own name has no instance in the text.
  final int? instance;

  /// The field's name, for a field named by name.
  final String? field;

  /// The field's index, for a field named by number.
  final int? fieldIndex;

  /// The key this reference writes as a SUBSCRIPT (`@Block.Field[4]`), or null when the text names
  /// no key that way.
  ///
  /// No compile resolves it: a key is a component, so this spelling is refused naming the entry's
  /// own component form (`SCRIPT_COMPILE_KEY_SUBSCRIPT`). It is kept so the refusal can quote the
  /// key the text gave, and so the printer and the symbolic view reproduce the line it came from.
  final ScriptExpression? key;

  /// The key as the text wrote it inside the subscript, kept for the refusal's quote and for the
  /// printer.
  final String? keySource;

  /// The key as a NUMBER, written as the dotted component after the field (`@Block.Field.4`).
  final int? keyIndex;

  /// The dictionary entry's name as the text wrote it (`@Block.Field.Size`), or null when the text
  /// names no key by name.
  ///
  /// The index a name stands for is resolved at compile time through the field's dict type and is
  /// deliberately NOT stored here: the source states the name, and the name is what survives a key
  /// that moves between setups.
  final String? dictName;

  /// Whether the field is written as a number rather than as a name.
  bool get byNumber => fieldIndex != null;

  /// Whether the block is written as a number rather than as a name or `Type[instance]`.
  bool get blockByNumber => blockType != null;

  /// Whether the text named one key of the field (`.Name`, `.4`, or the refused `[...]`).
  bool get keyed => key != null || dictName != null || keyIndex != null;

  /// The block as the text names it, without the field.
  String get blockText => block != null
      ? block!
      : typeName != null
      ? '$typeName[$instance]'
      : instance == null
      ? '$blockType'
      : '$blockType.$instance';

  /// The field as the text names it: a name or an index.
  String get fieldText => field ?? '$fieldIndex';

  /// `Block.Field` as the text names it, key excluded. This is the field's lookup text.
  String get text => '$blockText.$fieldText';

  /// `@Block.Field`, the form the language writes (`Script Language.md:96`).
  String get atText => '@$text';

  /// The reference as the text wrote it, key included.
  String get writtenAt {
    if (dictName != null) return '$atText.$dictName';
    if (keyIndex != null) return '$atText.$keyIndex';
    if (key != null) return '$atText[${keySource ?? key.toString()}]';
    return atText;
  }

  /// The same reference without its key: the field the key belongs to.
  ScriptFieldRef unkeyed() => ScriptFieldRef.addressed(
    line,
    column,
    block: block,
    typeName: typeName,
    blockType: blockType,
    instance: instance,
    field: field,
    fieldIndex: fieldIndex,
  );
}

/// `IDENT ":=" register` (`Script Language.md:92`): a name linked to a field of the device's
/// Register.
///
/// An alias carries no type and no direction, because it is the field and not a copy of it: a read
/// of the name reads the field, a store into it writes the field, and a field the body does both
/// to is one alias (`Script Language.md:92`).
class ScriptAliasDecl extends ScriptDeclaration {
  const ScriptAliasDecl(
    super.line,
    super.column, {
    required this.name,
    required this.field,
    this.defaultValue,
  });

  final String name;
  final ScriptFieldRef field;

  /// The default the declaration names (`name := @Block.Field = value`), or null when it states
  /// none.
  ///
  /// A declared input is a register field, and this is the value that field starts at: it travels
  /// in the image's input-default block (`ScriptDescriptionKind.declaredDefault`), so the app sees
  /// the same starting value the script would have. It is a constant value - a literal or a
  /// bracketed literal - because there is no code to run before the field is first read.
  final ScriptExpression? defaultValue;
}

/// `register "=" expression` (`Script Language.md:96`): a store with no alias at all, which
/// writes the field where the line stands.
class ScriptFieldStore extends ScriptStatement {
  const ScriptFieldStore(
    super.line,
    super.column, {
    required this.field,
    required this.value,
  });

  final ScriptFieldRef field;
  final ScriptExpression value;
}

/// One operand word of a render instruction, as the text addresses it:
/// `@r<index>.<handle>.<word>` - `@r0.8.2` is buffer 0, handle 8, operand word 2
/// (`Script Language.md`, "Aliases": the address section's second space).
///
/// It is one cell, and it is read and written as a value: a read is the word the renderer holds,
/// a write is the renderer's own one-step edit (`Script.md:167-168`, `RenderRead`/`RenderWrite`).
/// The three numbers are the instruction's address in the buffer, so nothing here is a Register
/// field: there is no alias, no key and no link, and the renderer answers `LINK` for an index, a
/// handle or an offset it does not hold.
class ScriptRenderWord {
  const ScriptRenderWord(this.index, this.handle, this.word);

  /// The buffer's index (`@r0` ...).
  final int index;

  /// The instruction's handle inside that buffer.
  final int handle;

  /// The operand word's offset from the instruction's first operand.
  final int word;

  /// `@r0.8.2`, the form the language writes.
  String get written => '@r$index.$handle.$word';
}

/// A READ of a render word: `x = @r0.8.2` (`Script Language.md`, "Grammar" `primary`).
///
/// It is one cell of type `unknown`: the word means what the instruction's opcode makes it mean
/// (an angle, a colour, a length), so the language states the raw cell and no type - exactly the
/// statement `unknown` exists for, and the reason storing it into a typed name is
/// [ScriptCompileFault.unknownAssign] rather than a guess.
class ScriptRenderWordRead extends ScriptExpression {
  const ScriptRenderWordRead(super.line, super.column, this.word);

  final ScriptRenderWord word;
}

/// A STORE into a render word: `@r0.8.2 = sway` (`Script Language.md:96`, the field-store line).
///
/// The value is written as it stands, one cell: the renderer applies the word as one operation,
/// so nothing is converted on the way in.
class ScriptRenderWordStore extends ScriptStatement {
  const ScriptRenderWordStore(
    super.line,
    super.column, {
    required this.word,
    required this.value,
  });

  final ScriptRenderWord word;

  final ScriptExpression value;
}

/// `const type IDENT "=" constant-value` (`Script Language.md:16`).
class ScriptConstDecl extends ScriptDeclaration {
  const ScriptConstDecl(
    super.line,
    super.column, {
    required this.type,
    required this.name,
    required this.value,
  });

  final ScriptType type;
  final String name;

  /// A literal or a bracketed literal (`Script Language.md:17`).
  final ScriptExpression value;
}

/// `type IDENT ( "=" expression )?` (`Script Language.md:18`).
///
/// `Script Language.md:72`: "`variable` is the one production in both `declaration` and
/// `statement`, because a block declares a variable as the top level does" - so this node is both.
class ScriptVarDecl extends ScriptNode
    implements ScriptDeclaration, ScriptStatement {
  const ScriptVarDecl(
    super.line,
    super.column, {
    required this.type,
    required this.name,
    this.initializer,
  });

  final ScriptType type;
  final String name;
  final ScriptExpression? initializer;
}

/// One `scalar-type IDENT` line of a `struct` (`Script Language.md:19`).
class ScriptStructField extends ScriptNode {
  const ScriptStructField(
    super.line,
    super.column, {
    required this.type,
    required this.name,
  });

  final ScriptType type;
  final String name;
}

/// `struct IDENT ":" INDENT ( scalar-type IDENT )+ DEDENT` (`Script Language.md:19`).
class ScriptStructDecl extends ScriptDeclaration {
  const ScriptStructDecl(
    super.line,
    super.column, {
    required this.name,
    required this.fields,
  });

  final String name;
  final List<ScriptStructField> fields;
}

/// One `type IDENT` of a parameter or a result list (`Script Language.md:21-22`).
class ScriptParam extends ScriptNode {
  const ScriptParam(
    super.line,
    super.column, {
    required this.type,
    required this.name,
  });

  final ScriptType type;
  final String name;
}

/// `"(" parameters? ")" "fn" IDENT "(" parameters? ")" ":" block` (`Script Language.md:20`).
///
/// The results come first, exactly as the line writes them.
class ScriptFunctionDecl extends ScriptDeclaration {
  const ScriptFunctionDecl(
    super.line,
    super.column, {
    required this.name,
    required this.results,
    required this.parameters,
    required this.body,
  });

  final String name;
  final List<ScriptParam> results;
  final List<ScriptParam> parameters;
  final List<ScriptStatement> body;
}

/// One arm of an `if`/`else if` chain (`Script Language.md:44-45`).
class ScriptIfBranch extends ScriptNode {
  const ScriptIfBranch(
    super.line,
    super.column, {
    required this.condition,
    required this.body,
  });

  final ScriptExpression condition;
  final List<ScriptStatement> body;
}

/// `if "(" expression ")" ":" block else-part?` (`Script Language.md:44`).
class ScriptIf extends ScriptStatement {
  const ScriptIf(
    super.line,
    super.column, {
    required this.branches,
    this.elseBody,
  });

  /// The `if` arm first, then every `else if` arm in source order.
  final List<ScriptIfBranch> branches;

  /// The `else:` arm, when the chain has one.
  final List<ScriptStatement>? elseBody;
}

/// One arm of a `switch` (`Script Language.md:43,154`): `case <literal>:` or `default:`.
class ScriptCase extends ScriptNode {
  const ScriptCase(
    super.line,
    super.column, {
    this.value,
    required this.body,
  });

  /// The case's value as the text states it, or null for `default`.
  final ScriptExpression? value;

  /// The arm's statements; a case's body ends at the next case, so nothing falls through (`:168`).
  final List<ScriptStatement> body;

  /// Whether this is the `default` arm.
  bool get isDefault => value == null;
}

/// `switch "(" expression ")" ":" case+` (`Script Language.md:42,154`).
class ScriptSwitch extends ScriptStatement {
  const ScriptSwitch(
    super.line,
    super.column, {
    required this.selector,
    required this.cases,
  });

  /// The selector is a scalar; a compound is refused (`:154`).
  final ScriptExpression selector;

  /// The arms in source order; at most one is `default` (`:166`).
  final List<ScriptCase> cases;
}

/// `while "(" expression ")" ":" block` (`Script Language.md:46`).
class ScriptWhile extends ScriptStatement {
  ScriptWhile(
    super.line,
    super.column, {
    required this.condition,
    required this.body,
  });

  final ScriptExpression condition;
  final List<ScriptStatement> body;

  /// What the loop analysis decided (`Script Language.md:186`); null until it ran.
  ScriptLoopTermination? termination;
}

/// `for "(" for-index ")" ":" block`
/// (`Script Language.md:42-43`): the three-part counted loop.
class ScriptForIndex extends ScriptStatement {
  ScriptForIndex(
    super.line,
    super.column, {
    required this.counter,
    required this.counterLine,
    required this.counterColumn,
    required this.start,
    required this.condition,
    required this.stepTarget,
    required this.stepValue,
    required this.body,
  });

  /// The counter name, which the header declares as an `index`.
  final String counter;

  /// Where the counter is declared, for a diagnostic that names it.
  final int counterLine;
  final int counterColumn;

  final ScriptExpression start;
  final ScriptExpression condition;
  final ScriptLvalue stepTarget;
  final ScriptExpression stepValue;
  final List<ScriptStatement> body;

  /// What the loop analysis decided (`Script Language.md:186`); null until it ran.
  ScriptLoopTermination? termination;
}

/// `for "(" for-selector ")" ":" block`
/// (`Script Language.md:47,49`): the element-and-position loop over a vector.
class ScriptForSelector extends ScriptStatement {
  ScriptForSelector(
    super.line,
    super.column, {
    required this.elementType,
    required this.element,
    required this.index,
    required this.source,
    required this.body,
  });

  /// The element's declared type.
  final ScriptType elementType;

  /// The name each element binds to.
  final String element;

  /// The name each position binds to, counting from 0.
  final String index;

  /// The vector the loop walks.
  final ScriptExpression source;
  final List<ScriptStatement> body;

  /// What the loop analysis decided (`Script Language.md:186`); null until it ran.
  ScriptLoopTermination? termination;
}

/// `break eol` (`Script Language.md:32`).
class ScriptBreak extends ScriptStatement {
  const ScriptBreak(super.line, super.column);
}

/// `return expressions? eol` (`Script Language.md:32`).
class ScriptReturn extends ScriptStatement {
  const ScriptReturn(super.line, super.column, this.values);

  /// The results, in declaration order; empty for a function that states none.
  final List<ScriptExpression> values;
}

/// `yield eol` (`Script Language.md:33`).
class ScriptYield extends ScriptStatement {
  const ScriptYield(super.line, super.column);
}

/// `end eol` (`Script Language.md:33`).
class ScriptEnd extends ScriptStatement {
  const ScriptEnd(super.line, super.column);
}

/// `lvalue "=" expression eol` (`Script Language.md:34`).
class ScriptAssign extends ScriptStatement {
  const ScriptAssign(
    super.line,
    super.column, {
    required this.target,
    required this.value,
  });

  final ScriptLvalue target;
  final ScriptExpression value;
}

/// `"(" target ( "," target )+ ")" "=" call eol` (`Script Language.md:37`).
class ScriptResultAssign extends ScriptStatement {
  const ScriptResultAssign(
    super.line,
    super.column, {
    required this.targets,
    required this.call,
  });

  /// One target per result, in declaration order (`Script Language.md:176`).
  final List<ScriptTarget> targets;
  final ScriptCall call;
}

/// `call eol` (`Script Language.md:41`).
class ScriptCallStmt extends ScriptStatement {
  const ScriptCallStmt(super.line, super.column, this.call);

  final ScriptCall call;
}

/// A place a statement stores into: `lvalue` or the `-` that drops a result
/// (`Script Language.md:38`).
sealed class ScriptTarget extends ScriptNode {
  const ScriptTarget(super.line, super.column);
}

/// `-` in a results-assignment: "`-` is no value" (`Script Language.md:180`).
final class ScriptDiscard extends ScriptTarget {
  const ScriptDiscard(super.line, super.column);
}

/// `qualified ( "[" NUMBER ("," NUMBER)? "]" )?` (`Script Language.md:39,69`).
final class ScriptLvalue extends ScriptTarget {
  const ScriptLvalue(
    super.line,
    super.column, {
    required this.name,
    this.index,
    this.indexSource,
    this.secondIndex,
    this.secondIndexSource,
  });

  /// The name stored into, with its optional member (`s.field`).
  final ScriptNameRef name;

  /// The subscript's value, when the lvalue has one.
  final int? index;

  /// The subscript as written, kept for the printer.
  final String? indexSource;

  /// The column of a `matrix<r, c>` store, and null for a one-index subscript.
  final int? secondIndex;

  /// The second index as written, kept for the printer.
  final String? secondIndexSource;

  /// Whether the store names a matrix element (`m[1, 0] = 3`).
  bool get isMatrixElement => secondIndex != null;
}

/// Every expression production (`Script Language.md:51-69`).
abstract class ScriptExpression extends ScriptNode {
  const ScriptExpression(super.line, super.column);
}

/// What a literal holds (`Script Language.md:69`): `NUMBER`, `HEX`, `true`, `false`.
enum ScriptLiteralKind { decimal, hex, boolean }

/// A literal, with its source spelling kept for the printer.
class ScriptLiteral extends ScriptExpression {
  const ScriptLiteral(
    super.line,
    super.column, {
    required this.kind,
    required this.source,
    this.number,
    this.boolean,
  });

  final ScriptLiteralKind kind;

  /// The literal exactly as written: `12`, `0xFF`, `true`.
  final String source;

  /// The value of a [ScriptLiteralKind.decimal] or [ScriptLiteralKind.hex] literal.
  final num? number;

  /// The value of a [ScriptLiteralKind.boolean] literal.
  final bool? boolean;
}

/// A bracketed literal: `"[" expression ( "," expression )* "]"` (`Script Language.md:68`).
///
/// `Script Language.md:90`: a bracketed literal fills a vector's elements or a struct's fields in
/// order, so there is no named-field form.
class ScriptBracket extends ScriptExpression {
  const ScriptBracket(super.line, super.column, this.elements);

  final List<ScriptExpression> elements;
}

/// One `field-init = IDENT ":" expression` of a struct literal (`Script Language.md:66-67`).
class ScriptFieldInit extends ScriptNode {
  const ScriptFieldInit(
    super.line,
    super.column, {
    required this.name,
    required this.value,
  });

  /// The struct field the entry fills, by name.
  final String name;

  final ScriptExpression value;
}

/// `struct-literal = "{" field-init ( "," field-init )* "}"` (`Script Language.md:66,130-132`).
///
/// The literal fills a struct's fields by name and "the order carries no meaning" (`:130`), so the
/// entries are kept in the order they were written and the lowering lays them out in the struct's
/// declaration order. Braces appear only here: "a block is indentation and never a brace, and a
/// brace anywhere else is refused" (`:132`).
class ScriptStructLiteral extends ScriptExpression {
  const ScriptStructLiteral(super.line, super.column, this.fields);

  final List<ScriptFieldInit> fields;
}

/// `qualified`: `IDENT ( "." IDENT )?` (`Script Language.md:65`).
class ScriptNameRef extends ScriptExpression {
  const ScriptNameRef(super.line, super.column, this.name, {this.member});

  final String name;

  /// The member after the dot, or null for a bare name.
  final String? member;

  /// `name` or `name.member`, as the language writes it.
  String get text => member == null ? name : '$name.$member';
}

/// `call`: `qualified "(" expressions? ")"` (`Script Language.md:62`).
class ScriptCall extends ScriptExpression {
  const ScriptCall(super.line, super.column, this.callee, this.arguments);

  final ScriptNameRef callee;
  final List<ScriptExpression> arguments;
}

/// `postfix`: one or more `"[" NUMBER ("," NUMBER)? "]"` (`Script Language.md:59,69`).
///
/// `Script Language.md:184`: "A subscript's index is a number written in the text rather than a
/// computed value", so the index is a literal and never an expression. A matrix takes its row
/// first and its column second (`:134`); a second index on a vector is a shape refusal, never a
/// second form of element access.
class ScriptIndex extends ScriptExpression {
  const ScriptIndex(
    super.line,
    super.column, {
    required this.target,
    required this.index,
    required this.indexSource,
    this.secondIndex,
    this.secondIndexSource,
  });

  final ScriptExpression target;
  final int index;

  /// The index as written, kept for the printer.
  final String indexSource;

  /// The column of a `matrix<r, c>` subscript, and null for a one-index subscript.
  final int? secondIndex;

  /// The second index as written, kept for the printer.
  final String? secondIndexSource;

  /// Whether the subscript names a matrix element (`m[1, 0]`).
  bool get isMatrixElement => secondIndex != null;
}

/// The two prefix operators (`Script Language.md:58`).
enum ScriptUnaryOp { negate, not }

/// `( "-" | "!" ) unary` (`Script Language.md:58`).
class ScriptUnary extends ScriptExpression {
  const ScriptUnary(super.line, super.column, this.op, this.operand);

  final ScriptUnaryOp op;
  final ScriptExpression operand;

  /// The operator as the language writes it.
  String get opText => switch (op) {
    ScriptUnaryOp.negate => '-',
    ScriptUnaryOp.not => '!',
  };
}

/// The binary operators, in the order `Script Language.md:106-114` binds them.
enum ScriptBinaryOp {
  multiply,

  /// `.*` multiplies element by element on two operands of one shape (`:123-128`).
  multiplyElementwise,
  divide,

  /// `./` divides element by element on two operands of one shape (`:123-128`).
  divideElementwise,

  /// `%` is the remainder of two cells, truncated toward zero - the VM's own `Modulo`
  /// (`Script.md:113`), legal on a `number` and on an `index`.
  modulo,
  add,
  subtract,
  less,
  lessEqual,
  greater,
  greaterEqual,
  equal,
  notEqual,
  and,
  or,
}

/// A binary expression. `&&` and `||` stay as their own nodes, so a short-circuit chain is a tree
/// rather than a flat list of operands (`Script Language.md:120`).
class ScriptBinary extends ScriptExpression {
  const ScriptBinary(
    super.line,
    super.column, {
    required this.op,
    required this.left,
    required this.right,
  });

  final ScriptBinaryOp op;
  final ScriptExpression left;
  final ScriptExpression right;

  /// The operator as the language writes it.
  String get opText => switch (op) {
    ScriptBinaryOp.multiply => '*',
    ScriptBinaryOp.multiplyElementwise => '.*',
    ScriptBinaryOp.divide => '/',
    ScriptBinaryOp.modulo => '%',
    ScriptBinaryOp.divideElementwise => './',
    ScriptBinaryOp.add => '+',
    ScriptBinaryOp.subtract => '-',
    ScriptBinaryOp.less => '<',
    ScriptBinaryOp.lessEqual => '<=',
    ScriptBinaryOp.greater => '>',
    ScriptBinaryOp.greaterEqual => '>=',
    ScriptBinaryOp.equal => '==',
    ScriptBinaryOp.notEqual => '!=',
    ScriptBinaryOp.and => '&&',
    ScriptBinaryOp.or => '||',
  };

  /// Whether the operator is a comparison, which yields a `bool` and never chains
  /// (`Script Language.md:116`).
  bool get isComparison => switch (op) {
    ScriptBinaryOp.less ||
    ScriptBinaryOp.lessEqual ||
    ScriptBinaryOp.greater ||
    ScriptBinaryOp.greaterEqual ||
    ScriptBinaryOp.equal ||
    ScriptBinaryOp.notEqual => true,
    _ => false,
  };

  /// Whether the operator is `.*` or `./`, the element-wise pair (`Script Language.md:124-128`).
  bool get isElementwise => switch (op) {
    ScriptBinaryOp.multiplyElementwise || ScriptBinaryOp.divideElementwise => true,
    _ => false,
  };
}

/// What the loop analysis decided about one loop (`Script Language.md:186`).
///
/// The three outcomes are exactly the document's: a proven loop carries no diagnostic, an
/// undecidable one warns and still compiles, and a loop proven never to end needs a pass-ender in
/// its body or it is refused.
enum ScriptLoopTermination {
  /// The trip count is known: a `for` whose bound is a literal, or a selector's count.
  proven,

  /// The limit cannot be proven; the app warns and still writes the file.
  undecidable,

  /// The loop is proven never to end, so it must hold `yield`, `delay` or `end`.
  neverEnds,
}
