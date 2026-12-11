A script is a text the app compiles into a script file. The text is the whole definition: its aliases, constants, variables, structs, functions and body, and nothing outside it is part of the program. [Script](Script.md) owns the file it compiles to.
### Lexical
- One declaration or statement to a line, and the line's end ends it: no semicolon, no continuation, and no brace opens or closes a block.
- One tab is one level, and a block is the run of lines indented exactly one tab deeper than its header. A space in a line's leading run is refused.
- A header ends in `:` and takes its condition or its parameters in parentheses: `while (true):`. `struct`, `fn`, `if`, `else`, `else if`, `while`, `for`, `switch`, `case` and `default` open a block, and nothing else does; a `case` line carries its value and a `default` line carries none.
- A comment starts at `//` and ends with its line; there is no other comment form.
- An identifier is a letter or `_`, then letters, digits or `_`. A number literal is decimal (`12`), hex (`0xFF`) or negative (`-3`); a decimal has no leading zero and a point takes a digit on both sides. `true` and `false` are the two bool literals, and a bracketed literal is `[a, b, c]`.
### Grammar
`?` marks an optional part, `*` zero or more, `+` one or more, and a quoted token is written exactly.

```
program        = declaration* statement*
declaration    = alias | constant | variable | struct | function

alias          = IDENT ":=" register eol
constant       = "const" type IDENT "=" constant-value eol
constant-value = "-"? literal | bracketed
variable       = type IDENT ( "=" expression )? eol
struct         = "struct" IDENT ":" eol INDENT ( scalar-type IDENT eol )+ DEDENT
function       = "(" parameters? ")" "fn" IDENT "(" parameters? ")" ":" eol block
parameters     = parameter ( "," parameter )*
parameter      = type IDENT

type           = scalar-type | matrix-type | IDENT
scalar-type    = "number" | "index" | "bool" | "colour" | "uint32" | "unknown" | "vector" "<" NUMBER ">"
matrix-type    = "matrix" "<" NUMBER "," NUMBER ">"
register       = "@" ( IDENT ( "[" NUMBER "]" )? | NUMBER ) "." ( IDENT | NUMBER ) ( "." ( IDENT | NUMBER ) )?
address        = register | render-word
render-word    = "@" "r" NUMBER "." NUMBER "." NUMBER

block          = INDENT statement+ DEDENT
statement      = variable | assignment | field-store | results-assignment | call-statement
               | increment | switch | if | while | for-loop
               | "break" eol | "return" expressions? eol
               | "yield" eol | "end" eol
assignment     = lvalue "=" expression eol
field-store    = address "=" expression eol
increment      = IDENT ( "++" | "--" ) eol
results-assignment = "(" target ( "," target )+ ")" "=" call eol
target         = lvalue | "_"
lvalue         = qualified subscript?
subscript      = "[" NUMBER ( "," NUMBER )? "]"
call-statement = call eol
switch         = "switch" "(" expression ")" ":" eol INDENT case+ DEDENT
case           = "case" ( "-"? literal ) ":" eol block | "default" ":" eol block
if             = "if" "(" expression ")" ":" eol block else-part?
else-part      = "else" ( "if" "(" expression ")" ":" eol block | ":" eol block )
while          = "while" "(" expression ")" ":" eol block
for-loop       = "for" "(" ( for-index | for-selector ) ")" ":" eol block
for-index      = "index" IDENT "=" expression "," expression "," lvalue "=" expression
for-selector   = type IDENT "," "index" IDENT "," expression

expression     = or
or             = and ( "||" and )*
and            = equality ( "&&" equality )*
equality       = relational ( ( "==" | "!=" ) relational )?
relational     = additive ( ( "<" | "<=" | ">" | ">=" ) additive )?
additive       = multiplicative ( ( "+" | "-" ) multiplicative )*
multiplicative = unary ( ( "*" | "/" | ".*" | "./" ) unary )*
unary          = ( "-" | "!" ) unary | postfix
postfix        = primary subscript*
primary        = literal | "(" expression ")" | call | member-call | bracketed
               | struct-literal | qualified | render-word
call           = qualified "(" arguments? ")"
member-call    = IDENT "." IDENT "(" arguments? ")"
arguments      = expression ( "," expression )*
qualified      = IDENT ( "." IDENT )?
struct-literal = "{" field-init ( "," field-init )* "}"
field-init     = IDENT ":" expression
bracketed      = "[" expression ( "," expression )* "]"
literal        = NUMBER | HEX | "true" | "false"
```

A line that begins with a type is a `variable` declaration, wherever it sits. A line that begins with a name is an alias when the token after the name is `:=`, an assignment when it is `=`, and a call when it is `(`. A line that begins with `@` stores to the address it names. `variable` is the one production in both `declaration` and `statement`, because a block declares a variable as the top level does.
### Types
| Type | Cells | The cells hold |
| ---- | ----- | -------------- |
| `number` | 1 | Q16.16, -32768 to 32767.99998474. |
| `index` | 1 | A signed 32-bit count or position. |
| `bool` | 1 | 0 or 1. |
| `colour` | 1 | R in the lowest byte, then G, B, A. |
| `uint32` | 1 | A raw unsigned 32-bit value, 0 to 4294967295. |
| `unknown` | 1 | A raw 32-bit word whose own type the script does not state. |
| `vector<n>` | n | n `number` cells, element 0 in the lowest. |
| `matrix<r, c>` | r × c | r rows of c `number` cells, row 0 first, row-major. |
| a struct | its fields | The fields' cells, consecutive in declaration order. |

Every `number` is Q16.16, a literal rounds to the nearest 1/65536, and no operation truncates a fraction. `uint32` is the other numeric type: it holds a whole value 0 to 4294967295, `+`, `-`, `==` and `!=` act on it, `%`, the four orderings, `*` and `/` are refused, and mixing it with any other type is refused naming both. `index` is a count: no arithmetic produces one and no value narrows into it. A type is a compile-time view of untyped cells, so it says what a cell holds and what an operation does, and it does not exist on the device.

`unknown` is a scalar type, written where the others are: `unknown p = 0`, `const unknown K = 0x456A`. It states that the value's own type is not known: it stores a raw cell with no conversion, an operation with a typed operand takes that operand's type, and assigning an `unknown` to a typed variable or field is refused by kind, naming both types. It has no shape, so `vector<unknown>` is refused. It exists so a recovered or hand-written declaration can say what is not known instead of guessing.

A struct's fields are the scalar types, so no struct holds another. A bracketed literal fills a vector's elements, a struct literal fills a struct's fields by name, and a count that disagrees with a vector's n is refused with `SCRIPT_COMPILE_VECTOR_LENGTH` and the declaration. A matrix literal fills its rows and columns in the same way, and one that gives a row count or a column count other than r and c is refused with that same code and the declaration.
### Aliases
`:=` links a name to a field of the device's [Register](Register.md): `lux := @Block.Frame`. `@` reads at register, so the name after `:=` is the register's field and the name before it is the body's. An alias carries no type and no direction, because it is the field and not a copy of it: a read of the name reads the field, a store into it writes the field, and a field the body does both to is one alias.

A script's inputs and outputs are links to fields that already exist: the aliases it declares, `x := @Block.Field`. There is no script-owned row to write and none to create, so a value the script needs is a field someone declared, and a script that wants one names it.

The field is written one way, `@` then the block, the field and an optional key, and each component is a name or a number: `@Left_Eye.Pupil.Size` names the block, the field and a dictionary key, `@Left_Eye.10` writes the field by its number, and `@1008.1.5.4` writes every level. A static block is `Type[instance]`, as `@PWM[0].Duty` writes it, and a dynamic block is its own name; the numeric route mirrors the block index, `type.instance.field.key`, the levels of the address the register holds. The key may be omitted where the field holds one value. A name never begins with a numeral: a component that starts with a digit is an index, so a name that starts with one is refused at load, naming it, and that is what keeps the two routes unambiguous. Both routes end at the same address, so a text is portable between two setups with the same layout. A store needs no alias at all: `@Block.Field = value` writes the field where the line stands.

The register is one of two spaces `@` addresses. The other is an operand word of a render instruction: `@r<index>.<handle>.<word>`, so `@r0.8.2` is buffer 0, the instruction whose handle is 8, and its operand word 2 ([Render](Render.md), "Editing and Script Access"). A render word is one cell and its type is `unknown`, because the instruction's opcode is what makes the word an angle, a colour or a length: `w = @r0.8.2` reads the word into `w`, and `@r0.8.2 = 0.5` writes one. A `number` literal there is Q16.16, which is the renderer's own fixed point, and any value is written as its own cell. There is no alias for a render word: an alias names a Register field, while a render word has a position, and which instruction stands at that position is the buffer's contents. The compile is handed no buffer, so what it cannot check is not refused: an index, a handle or a word offset the buffer does not hold is a `LINK` fault when the instruction runs, and the text that names it compiles. A block may not be named `r` followed by a number, because that head is the render space's and `@r0` would then name two addresses.

The names in `@Name.Path` are the register's own: a block's name, its fields' names and a dictionary's key names, as the register states them. For a dynamic block those names live in the block's `.DN_` file, which is register-owned information the app reads and the firmware never loads, and the field map is the authority for everything else. A name the register does not state is not a name: the value is then addressed by its number.

The `_` in a written `@Block.Field` stands for a space in the stored name, because an identifier holds none: the comparison replaces every `_` in the written name with a space and compares the result literally, with nothing collapsed, so `Lux_value` names a stored `Lux value`, and `a__b` names only a stored `a  b`. The fold runs on the script side alone, so a name read back from the device is the stored name.

A field of several keys is one record: a struct the body declares over it names one key for one field, and its fields match the keys exactly, in count, type and order, so `sample := @Block.Sample` reads a two-key field through a two-field struct. A struct that matches in part is refused with `SCRIPT_COMPILE_BINDING_TYPE` and the declaration, and is never bound to the keys that do match.

The app resolves the field against the device's block metadata before the file is written, and a field the device does not have is refused with `SCRIPT_COMPILE_NO_BINDING` and the declaration. A store to a field that refuses one is refused with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name. A field of several cells is read and written by one access that carries its count, so a write of a multi-cell field cannot interleave with another.
### Values and Operators
An expression is one value of one type. Operators bind in this order, tightest first:
- `f(...)`, `v[0]`, `m[0, 1]`, `s.field`, `v.size()`
- unary `-`, `!`
- `*`, `/`, `.*`, `./`
- `+`, `-`
- `<`, `<=`, `>`, `>=`
- `==`, `!=`
- `&&`
- `||`

A comparison yields a `bool`, which no comparison takes as an operand, so comparisons do not chain: `a < b < c` is refused. A chain of one arithmetic operator is one instruction over its operands, so `a + b - c` is `(a + b) - c`.

Every arithmetic operator is Q16.16 arithmetic rounded to the nearest 1/65536, and a result saturates at the ends of the range, -32768 and 32767.99998474, rather than faulting, so `32767 + 1` is 32767.99998474. Division by zero faults the instruction with `SCRIPT_ERR_OPERAND`. On two `vector<n>` of one n, `+` and `-` act element by element, and a scalar operand applies to every element.

`&&`, `||` and `!` are symbols. `&&` and `||` short-circuit: `a && b` does not run `b` when `a` is false, and `a || b` does not run `b` when `a` is true, so a call or a division inside a skipped operand never runs and never faults. A condition is never a value: `if`, `while`, `&&` and `||` compile to branches, and no cell holds the result in between, so a skipped side costs nothing. A `bool` is a value only where a script asks for one, as `bool lit = value > 1` stores the comparison; `!` negates a 0 or 1 cell.

`==` and `!=` compare two scalars, and so do `<`, `<=`, `>` and `>=`; a compound is refused at every one of them, because a comparison is scalar. A comparison takes two operands of one representation, so mixing an `index` with a `number` is refused. An `index` is converted to `number` at a numeric site, and nothing narrows a number into an index.
### Elementwise Arithmetic
`.*` and `./` multiply and divide element by element, on two operands of one shape: two `vector<n>` of one n, or two `matrix<r, c>` of one r and one c. The result has the operands' shape, and the element of position i is the product or the quotient of the two elements of i.

`*` and `/` between two compounds are refused, because the product of two vectors is no vector. A scalar scales a vector with `*` and `/` in either order, `v * 2` and `2 * v`, and divides it only as `v / 2`: `2 / v` is refused, because a scalar is no dividend over a vector.

A zero element in `./` faults the instruction with `SCRIPT_ERR_OPERAND`, at the element where it occurs, as a divide by zero faults.
### Struct Literals
`{x: 0, y: 0, width: 3.5, height: 4}` fills a struct's fields by name, and every field of the struct is named in it. The order carries no meaning, so the same record is written in any order and the literal is not a positional list.

A field the struct does not have, and one it has that the literal leaves out, are each refused with `SCRIPT_COMPILE_STRUCT_FIELDS` and the declaration. Braces appear only in a struct literal: a block is indentation and never a brace, and a brace anywhere else is refused.
### Matrix
`matrix<r, c>` is a type of r rows and c columns of `number`, and `m[1, 0]` is one element of it, the row first and the column second. Both subscripts are numbers written in the text, because an element is a compile-time cell.

A matrix literal is bracketed rows, `[[1, 2, 3], [4, 5, 6]]`, one bracketed row per row of the type, and the elements are laid out row by row: row 0's cells come first, then row 1's. A matrix is read and written one element at a time, by its two subscripts.
### Members
Every builtin that acts on a value hangs off the value it acts on, so a vector's size is `v.size()` and never `size(v)`.
- `v.size()` is the element count of a `vector<n>`, and `m.rows()` and `m.cols()` are a matrix's r and c. Each of the three is a compile-time constant, because a shape is one, and it folds to a literal in the code.
- `v.sum()` is the sum of a vector's elements, in element order.
- `a.dot(b)` is the dot product of two `vector<n>` of one n, and a pair of other lengths is refused.
- `n.floor()`, `n.ceil()` and `n.round()` are the whole numbers below, above and nearest to a `number`.

A member call takes the value to its left as its subject, so a member with no value before it is refused. A name that is no member is refused where it stands, because the list above is the whole of them.
### Statements
`if (cond):` runs its block when the condition is 1, and `else if (cond):` and `else:` follow it at the same level. A condition is a `bool`, so `if (count)` with an `index` is refused.

`while (cond):` tests its condition before each pass through its block. `for` has two forms, both comma-separated because a semicolon does not exist.
- Indexed, three parts: `for (index i = 0, i < 4, i = i + 1):`. The counter is an `index`, the condition is a `bool`, and the step assigns to a declared name.
- Selector, over a vector: `for (number t, index i, v):` binds each element to the first name and its position, counting from 0, to the second.

`break` leaves the innermost loop and `return` ends the function. `yield` ends the pass and the next pass resumes at the statement after it. `delay(ms)` ends the pass and parks the slot for 0 to 65,535 ms. `end` finishes the script, and a body that runs off its last statement does the same.
### Switch
`switch (sel):` runs the one case whose value equals the selector's, and `default:` runs when none equals it. The selector is a scalar, and a compound is refused, because a case compares one value.

```
switch (mode):
	case 0:
		speed = 0
	case 1:
		speed = 2
	default:
		speed = 3
```

A case is a literal the compile reads, negative included, so no expression stands in a `case` line. Two cases of one value are refused, because the second could never run, and at most one `default` is written, for the same reason.

A case's body ends at the next case, so nothing falls through and no `break` ends one. The compile lowers a switch to one comparison per case and a branch, in the order the cases are written, with the `default` body last and skipped when a case matched.
### Increment and Decrement
`i++` adds one to a name and `i--` subtracts one from it. Each is a statement on one name, alone on its line: it is no expression, so `x = i++` and `f(i++)` are refused, and the value a postfix form would yield does not exist.

The name is declared already and holds a `number` or an `index`, so `index i = 0` and `i++` leaves it 1.
### Functions
A signature states its results first, then `fn`, the name and its parameters: `(number lo, number hi) fn ends(vector<3> v):` states two results and one parameter, and `() fn note(number v):` states none. A function is visible in the whole program, above its declaration or below it.

`return a, b` leaves the results in declaration order, and a body that states results carries every one of them on every path. A call's results are taken by a parenthesised list, `(lo, hi) = ends(v)`, one target for each result.

Structs flatten in both directions: a struct argument fills the parameters a field at a time in field order, and a struct result fills a target's fields in order. A call cycle is refused with `SCRIPT_COMPILE_RECURSION`, because a frame is never live twice.
### Discard
`(a, _, b) = f(x)` takes three results and keeps the first and the third. `_` is one result position and no value: it holds nothing, declares nothing and is read nowhere.

`_` is no name either, though an identifier may begin with one, so a declaration of it, an argument, an initialiser and an operand each refuse it. `_` stands only in a result list, and a discarded position is still counted, because the list's positions are the results.
### Compile-Time Checks
- A subscript's index is a number written in the text rather than a computed value, because a vector element and a matrix element are compile-time cells. An index at or above the vector's n, or above the matrix's r or c, is an error, and nothing is written.
- An `index` at a numeric site is converted to `number`; a `number` at an `index` site is refused, because nothing narrows a Q16.16 value.
- A loop is judged three ways. A `for` whose bound is a literal and a selector's count are proven, run to completion in one pass, and carry no diagnostic. A loop whose limit comes from an alias warns that its trip count cannot be proven, and still compiles. A loop proven never to end, with no `yield`, `delay` or `end` in its body, is refused with `SCRIPT_COMPILE_NO_BACK_EDGE` and names the loop.
- An assignment to a constant's name is refused with `SCRIPT_COMPILE_READ_ONLY_NAME`, and a call cycle with `SCRIPT_COMPILE_RECURSION`.
### Builtins
A builtin is a name the language predeclares, so a call to one needs no declaration. The builtins below are free names; the ones that act on a value hang off that value as members, above.
- `min(a, b, ...)` and `max(a, b, ...)` are the smallest and the largest of two or more arguments; on two vectors of one length they are elementwise.
- `abs(x)` is the magnitude of a `number`; a vector argument is refused.
- `limit(x, lo, hi)` is `min(max(x, lo), hi)`, so bounds that cross return `hi`.
- `select(c, a, b)` is `a` when `c` is 1 and `b` when it is 0, and its result has the type of `a` and `b`.
- `pow(a, b)` is a to the power of b; a negative base with a fractional exponent, or an exponent above 64, faults.
- `time()` is the millisecond counter as an `index`.
- `delay(ms)` parks the slot for 0 to 65,535 ms and ends the pass.
- `log(code)` writes one log entry carrying the code.
### Examples
#### A Bounded Loop
A `for` whose bound the compile can read, so it is proven and runs to completion in one pass.

```
// Sum the first n multiples of n.
index n = 4
number total = 0
for (index i = 0, i < n, i = i + 1):
	total = total + i * n
```

#### A Frame Written and a Vector Scaled
A struct literal fills the frame by field name, and one alias's vector is scaled by a scalar.

```
// Write a frame from its sides and dim a vector by half.
struct frame:
	number x
	number y
	number width
	number height
frame f = {x: 0, y: 0, width: 3.5, height: 4}
tint := @Panel.Tint
tint = [1, 0.8, 0.6] * 0.5
```

A constant file and a function library are outside the language for now.
