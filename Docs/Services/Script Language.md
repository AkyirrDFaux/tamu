The text of a Script: the bindings, constants, variables, structs, functions and body an author writes, which the app compiles into a `SCR_XXX` body. Its form is C's and its semantics are Lua's, and it is a subset of both rather than a language of its own. [[Services/Script|Script]] owns the file this text compiles to, and this document owns the text.
### Layout
The text is the whole [[Services/Script|Script]], and every declaration sits above the body. No header line names it: the setup holds the slot the Script runs in and the file name carries the name, so neither is written twice.
- One declaration or statement to a line, and the line's end is the end of it: no semicolon, no brace and no continuation.
- One tab is one level, and a block is the run of lines indented exactly one tab deeper than its header. A space in a line's leading run is refused with its line number, because a mixture counts two levels at once. The first line is level 0, and the printer writes one tab per level and never a space.
- A header ends in `:` and takes its condition or its parameter list in parentheses: `while (true):`, never `while true:`. The headers are `struct`, `fn`, `if`, `else`, `else if`, `while` and `for`, and nothing else opens a block. A line deeper than the one above it under anything but a header is refused with its line number.
- An `else if (cond):` on one line is an `else` whose block holds one `if`, the same tree as `else` alone with the `if` indented under it, and the printer writes the shorter form.
- A comment runs from `//` to the end of its line, and there is no other comment form.
- `:=` binds a name to a field; `=` initialises a declaration or stores into a name already declared, so an assignment never declares anything.
- The printer writes one statement per line, one blank line between two functions and none elsewhere, and no line it writes is one the grammar refuses.
### Lexical Rules
A token is one of the forms below, and a character that begins none of them is refused with its line number.
| Token | Form | Note |
| ----- | ---- | ---- |
| `IDENT` | A letter or `_`, then letters, digits or `_`. | A name is one declaration or one cell for the life of the Script. |
| `NUMBER` | Decimal digits, no leading `0` unless the value is 0, then optionally a `.` and digits. | `1`, `1.0` and `1.000` are one cell. A `.` needs a digit on both of its sides. |
| `HEX` | `0x` and up to eight hex digits, either case. | Prints uppercase. At a `colour` site it is the cell's 32 bits. |
| `eol` | The end of the line. | Every declaration and every statement production ends here. |
| `INDENT`, `DEDENT` | The lexer's tokens at a change of level. | `INDENT` where a line is one tab deeper than the one above it, `DEDENT` where the level falls back. |
| Comment | `//` to the end of the line. | Nothing spans two lines. A line holding only a comment carries no level, and neither opens nor closes a block. |
| Keyword | `const`, `struct`, `fn`, `input`, `output`, `sync`, `number`, `index`, `bool`, `colour`, `vector`, `if`, `else`, `while`, `for`, `break`, `return`, `yield`, `end`, `true`, `false`, `and`, `or`, `not`. | Reserved: no declaration takes one. |
| Builtin | `min`, `max`, `abs`, `limit`, `select`, `pow`, `time`, `delay`, `log`. | Predeclared names, and no declaration takes one. |
### Grammar
The grammar is the whole of what a parser accepts, and nothing outside it parses. `?` marks an optional part, `*` zero or more, `+` one or more, a vertical bar alternates, a quoted token is written exactly, and `IDENT`, `NUMBER`, `HEX`, `eol`, `INDENT` and `DEDENT` are lexer tokens.

```
program        = declaration* statement*
declaration    = binding | constant | variable | struct | fn-declaration

binding        = ( "input" | "output" | "sync" ) type IDENT ":=" field eol
field          = IDENT "." IDENT
constant       = "const" type IDENT "=" constant-value eol
constant-value = ( "-"? literal ) | bracketed
variable       = type IDENT ( "=" expression )? eol
struct         = "struct" IDENT ":" eol INDENT ( scalar-type IDENT eol )+ DEDENT
fn-declaration = "(" result-list? ")" "fn" IDENT "(" parameter-list? ")" ":" eol block
result-list    = parameter ( "," parameter )*
parameter-list = parameter ( "," parameter )*
parameter      = type IDENT

type           = scalar-type | IDENT
scalar-type    = "number" | "index" | "bool" | "colour" | "vector" "<" NUMBER ">"

block              = INDENT statement+ DEDENT
statement          = variable | assignment | results-assignment | call-statement
                   | if | while | for-loop
                   | "break" eol | "return" ( expression ( "," expression )* )? eol
                   | "yield" eol | "end" eol
assignment         = lvalue "=" expression eol
results-assignment = "(" target ( "," target )+ ")" "=" call eol
target             = lvalue | "-"
lvalue             = qualified ( "[" NUMBER "]" )?
call-statement     = call eol
if                 = "if" "(" expression ")" ":" eol block else-part?
else-part          = "else" ( "if" "(" expression ")" ":" eol block | ":" eol block )
while              = "while" "(" expression ")" ":" eol block
for-loop           = "for" "(" ( for-index | for-selector ) ")" ":" eol block
for-index          = "index" IDENT "=" expression "," expression "," lvalue "=" expression
for-selector       = type IDENT "," "index" IDENT "," expression

expression     = or
or             = and ( "or" and )*
and            = equality ( "and" equality )*
equality       = relational ( ( "==" | "!=" ) relational )?
relational     = additive ( ( "<" | "<=" | ">" | ">=" ) additive )?
additive       = multiplicative ( ( "+" | "-" ) multiplicative )*
multiplicative = unary ( ( "*" | "/" ) unary )*
unary          = ( "-" | "not" ) unary | postfix
postfix        = primary ( "[" NUMBER "]" )*
primary        = literal | "(" expression ")" | call | bracketed | qualified
call           = qualified "(" ( expression ( "," expression )* )? ")"
qualified      = IDENT ( "." IDENT )?
bracketed      = "[" expression ( "," expression )* "]"
literal        = NUMBER | HEX | "true" | "false"
```

A program is its declarations in order and then its body: the body is the statements after them, and it runs as one block from its first statement to its last. `type` naming an `IDENT` is a struct's own name, and a struct's fields are the five scalar types, so no struct holds another. `field` is a block and a key of the device's [[Services/Register|Register]], and it is the only place a block or a key is named. `qualified` is a name with an optional struct field after it, and a subscript's index is a `NUMBER` token rather than an expression, because a vector element is a compile-time cell index.

A line that begins with a type is a `variable` declaration, wherever it sits. A line that begins with a name is a declaration of a struct variable when the token after its qualifier is another name, an assignment when that token is `=`, and a call when it is `(`. A line that begins with `(` is a results assignment, and `-` is a target only there. `variable` is the one production written in both `declaration` and `statement`, because a block declares a variable as the top level does.
### Types
| Type | Cells | The cells hold |
| ---- | ----- | -------------- |
| `number` | 1 | Q16.16, -32768 to 32767.99998474. |
| `index` | 1 | A signed 32-bit integer: a count or a position. |
| `bool` | 1 | 0 or 1. |
| `colour` | 1 | R in the lowest byte, then G, B and A. |
| `vector<n>` | n | n `number` cells, element 0 in the lowest cell. |
| a struct | its fields | One run per field, in declaration order and consecutive. |

There is one numeric type and no `int` and `float` split: every number is Q16.16, `3 / 2` is 1.5, and no value is an integer that would truncate it. A type is a compile-time view of untyped cells that the device never reads, so a type decides what a cell holds and what an operation does, and the compile is the only place it exists. The cell space is filled before the body is written: each binding in the order declared, then each variable, one cell per scalar and n for a `vector<n>`, and a struct's fields consecutive in the order its declaration gives them.
#### Conversions
| Site | Written | What the compile does |
| ---- | ------- | --------------------- |
| `number` | an `index` or `bool` value | Inserts `IntToNumber`, a `bool` being 0 or 1. |
| `number` | a `colour` value | Refused: a colour is not a number. |
| `bool` | a `number` value | Refused: the comparison is written, `x != 0`. |
| `index` | a `number` value | Refused: nothing narrows a Q16.16 value. |
| `vector<n>` | a `vector<m>` value | Refused unless n and m are the same. |
| a struct | another struct | Refused unless the field counts and types agree in order. |
| `number` | a `vector<n>` value | Refused: there is no scalar operation on a vector. |

A `number` position is an assignment, an initialiser, an argument, a `return`, an element of a bracketed literal or an operand of arithmetic, and a comparison's operand is not one: it compares in its own representation. A literal takes the type of its site, `true` is 1 and `false` is 0, and a hex literal at a `colour` site is the cell's 32-bit value, so `0xFF8040FF` is R 0xFF, G 0x40, B 0x80, A 0xFF. A bracketed literal holds one expression per element, filling a vector's elements or a struct's fields in order, and a count that disagrees with a vector's n is refused with `SCRIPT_COMPILE_VECTOR_LENGTH` and the declaration.
### Bindings
A binding names a field of the device's [[Services/Register|Register]] and the cell or cells that mirror it, written with `:=` because it links the name to a field rather than storing into it. `input` reads the field into its cells, `output` writes its cells into the field, and `sync` does both, for a field the body reads and writes: `input number lux := LDR.LUX`, `output number bright := Panel.Brightness`, `sync number gain := Panel.Gain`.

The name before the binding's `:=` is the body's own and the name after it is the field's, written `Block.Field`. The field is reachable through no other form: no expression reads or writes `LDR.LUX`, and the binding's left name is what the body names.

An `input`'s cells hold the field's copy, and a store into one is refused with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name, because the next dispatch overwrites it. An `output`'s cells are the body's to write and are read back as what the body last wrote, and a `sync`'s cells are both.

The app resolves the field against the device's block metadata before the file is written. A field the device does not have is refused with `SCRIPT_COMPILE_NO_BINDING` and the declaration, a declared type, length or key order that disagrees with the field with `SCRIPT_COMPILE_BINDING_TYPE`, and an `output` or `sync` on a read-only field with `SCRIPT_COMPILE_READ_ONLY_BINDING`, each naming its declaration and writing nothing. The device checks the same three at load with `SCRIPT_REFUSE_BINDING` and `SCRIPT_REFUSE_BINDING_TYPE` and the record's index, because the device a file reaches can differ from the one it was compiled for.

A read or a `sync` binding copies its field into the cells immediately before the dispatch, and a write or a `sync` binding copies them back immediately after it, on every dispatch. Neither runs for a slot that does not execute, so a slot that is not running keeps the values it had and reads its inputs again only when it runs.
### Structs
A struct declares a record of fixed size: `struct eye:` and one typed field per line, one tab in, in the order they are written. The fields occupy consecutive cells in that order, and `name.field` reads or writes one of them. A bracketed literal fills the fields in the same order, so `[1, 0.5]` at a two-field struct's site fills the first field and then the second.

A struct may be a binding when its fields match the block's keys exactly, in count, type and order: `sync eye e := Sensor.Eye`. A struct that matches in part is refused with `SCRIPT_COMPILE_BINDING_TYPE` and the declaration and is never bound to the keys that do match, because a partial mirror would write one key and leave its neighbours holding another block's values.

No struct holds another: a field's type is a scalar or a vector, never a struct's name, and a bracketed literal that fills a struct's field is a vector's literal.
### Constants
A `const` is a compile-time value: one signed literal or one bracketed literal, and its name is never assignable. `const number DUSK = 50` is one data word, and `const vector<3> WARM = [1, 0.8, 0.6]` is three, so a constant is a run of data words in the file's data section rather than a cell. Nothing evaluates an expression before the file is written, so no initialiser is more than a literal. An assignment to a constant's name is refused with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name.
### Variables
A variable is a cell or a run of cells the body owns: `number prev = 0`, `index n`, `bool lit = false`. The initialiser is optional, and a variable without one starts at 0. A variable is one cell per scalar and n per `vector<n>`, and a struct variable is its fields' cells. A declaration inside a block declares a variable of the same kind: it takes its cells in the order its declaration is written, among the variables, and its name is visible from its line to the end of that block. An assignment targets a variable, an `output`'s name, a `sync`'s name, a parameter, a field of one of them, or one element of a vector, `tint[0] = 0.2`, whose index is a cell offset the compile fixes.
### Functions
A signature is its results first, then `fn`, then its name and its parameters: `(number x, number y) fn g(number z, number w):` states two results and two parameters, and `() fn note(number v):` states no results. A function is visible in the whole program, above its declaration or below it.

The parameter count and the result count are part of the signature, and a call site of another count is refused at compile and names the call. Results are returned in declaration order, `return a, b` for the two of `g`, and a body that states results carries every one of them on every path. A body that states none writes `return` alone or falls off its last line.

A call's results are taken by a parenthesised list of targets, `(lo, hi, -) = ends(quad)`, or by a struct whose fields match them in count and type, `eye e = corners(quad)`. A `-` drops the one result in its position: it holds that position so the count still matches the signature, and it is no value, so it appears in no other place — not in an argument list, not as a declaration's name, and not alone, where `- = g(x)` is refused.

Structs flatten in both directions: a struct argument fills the parameters in field order, one argument per field, and a struct result fills a target's fields in order.

A call in an expression yields one result, and a call as a statement drops what it leaves, one `Drop` per word, so a body with no results is only a statement. A local call is a `Call` carrying the callee's instruction index, and a call cycle is refused with `SCRIPT_COMPILE_RECURSION` because a frame is never live twice. A call nested past eight faults the ninth with `SCRIPT_ERR_STACK`.
#### Builtins
A builtin is a name the language predeclares, so a call to one needs no declaration.
- `min(a, b, ...)` and `max(a, b, ...)` are `Minimum` and `Maximum` over two or more arguments in any order, and `min(v, w)` and `max(v, w)` are `MinV` and `MaxV` over two vectors of one length, element-wise.
- `abs(x)` is `Absolute`, the magnitude of a `number`, and a vector argument is refused because there is no `AbsV`.
- `limit(x, lo, hi)` is `Limit`, `min(max(x, lo), hi)`, so bounds that cross return `hi`.
- `select(c, a, b)` is `Select`, `a` when `c` is 1 and `b` when it is 0, and its result is the type of `a` and `b`.
- `pow(a, b)` is `Power`, which faults as Arithmetic states.
- `time()` is `GetTime`, the millisecond counter as an `index`.
- `delay(ms)` is `Delay`, which ends the pass and parks the slot for 0 to 65,535 ms.
- `log(code)` is `Log`, one log entry carrying the code.
### Statements
`if (cond):` runs its block when the condition is 1, and `else if (cond):` and `else:` follow it at the same level. A condition is a `bool`, and `if (lux)` with a `number` is refused.

`while (cond):` tests its condition before each pass through its block.

`for` is two forms, and both take comma-separated parts because a semicolon does not exist.
- Indexed, C's three parts: `for (index i = 0, i < 4, i = i + 1):`. The counter is an `index`, the condition is a `bool`, and the step assigns to a declared name.
- Selector, over a vector: `for (number t, index i, [1, 2, 3, 4]):` binds the element to the first name and its position to the second, counting from 0, and takes a `vector<n>` value in place of the literal: `for (number t, index i, quad):`.

`break` leaves the innermost loop. `return` ends the function. `yield` ends the pass. `end` ends the [[Services/Script|Script]], and it is the word the previous version spelled `halt`.
### Expressions
An expression is one value of one type, and this is the order its operators bind in.
| Level | Operators | Binding | Operands | Result |
| ----- | --------- | ------- | -------- | ------ |
| 1 | `f(...)`, `v[i]`, `s.field` | postfix | | |
| 2 | unary `-`, `not` | prefix | number, bool | number, bool |
| 3 | `*`, `/` | left | number, number | number |
| 4 | `+`, `-` | left | number, number | number |
| 5 | `<`, `<=`, `>`, `>=` | none | number, number | bool |
| 6 | `==`, `!=` | none | one type, one type | bool |
| 7 | `and` | left | bool, bool | bool |
| 8 | `or` | left | bool, bool | bool |

Levels 5 and 6 bind nothing because a comparison yields a `bool`, which neither level takes as an operand, and a comparison therefore does not chain: `a < b < c` is refused, where Lua refuses it as well and C compares a `bool` against `c`. A chain of one operator at one level is one n-ary instruction, `Add` over its count, with `Subtract` and `Divide` folded left to right from the deepest operand, and a change of operator at one level stays nested left to right, so `a + b - c` is `(a + b) - c`. Operands are evaluated left to right, and a value written twice is compiled twice.
### Arithmetic
Every `+`, `-`, `*` and `/` is Q16.16 arithmetic, and the result is rounded to the nearest 1/65536. An `index` operand of one is converted to `number` first, and a comparison takes two operands of one representation, so a mix of `index` and `number` is refused: a millisecond count passes the Q16.16 range after about nine hours.

A result saturates at the two ends of Q16.16, -32768 and 32767.99998474, for every arithmetic result, `pow`'s included. A saturated value is the result, it is not a fault, and the pass continues, so `32767 + 1` is 32767.99998474 and so is `pow(2, 20)`. Division by zero faults the instruction that divides with `SCRIPT_ERR_OPERAND`, an element of a vector division faults the same way, and `SCRIPT_ERR_TYPE` is left to `pow`'s domain: a negative base with a fractional exponent, or an exponent above 64.

`and`, `or` and `not` are words rather than symbols. `and` and `or` evaluate both sides, because `And` and `Or` are one instruction over the cells their operands left and the format has no branch for a lazy side, and a chain of one of them is one n-ary instruction. `not` negates a 0 or 1 cell.
### The Pass Model
A pass runs from the statement the last one stopped at to the first `yield`, `delay` or `end`. A `delay` and an `end` end the pass by themselves, so neither is followed by a `yield`, and the cells keep their values between passes.

A loop is judged three ways, and the judge is the compile's analysis rather than the keyword that opens it.
- Termination proven: a `for` whose count is a compile-time number — a literal bound in the indexed form, or the `n` a selector's `vector<n>` gives — or a `while` whose limit follows from `const` values. It carries no yield requirement and no diagnostic, and it runs to completion in one pass, because its cost is a number the compile knows.
- Non-termination proven, with no `yield`, no `delay` and no `end` in the body: `while (true)` is the plain case. It is a compile error that names the loop, refused with `SCRIPT_COMPILE_NO_BACK_EDGE`, and nothing is written.
- Undecidable, because the limit comes from a binding or from a computed value: a warning, and the file is written all the same. The warning says the trip count cannot be proven and, where the body holds no `yield`, no `delay` and no `end`, that the loop therefore holds the pass to the 2,048-instruction budget.

A warning lives in the app: the editor shows it beside the line and the upload is not blocked. A warning is therefore never turned into a refusal, and the error above is never turned into a warning.

A dispatch that runs past the 2,048-instruction budget faults with `SCRIPT_ERR_BUDGET`. A `yield` inside a function yields the whole [[Services/Script|Script]], and the next pass resumes inside that call. `delay(ms)` parks the slot in `Waiting` until the span has elapsed, and `end` is the `Halt` that puts the slot in `Finished`, as does a body that runs off its last statement.
### Worked Examples
Each example is a whole program, one statement per line, and its indentation is the nesting: one tab per level, exactly as the printer writes it.
#### The Darkness Switch
xmas's slot-0 light switch, in the settled form: two bindings, three constants, a hysteresis value, one loop and the `end` where the light returns.

```
// xmas slot 0: the panel lights when the room goes dark and the Script ends when the light returns.
input number lux := LDR.LUX
output number bright := Panel.Brightness
const number ON = 100
const number DARK = 15
const number LIGHT = 50
number prev = 0
bright = ON
while (true):
	if (lux <= DARK):
		if (lux != prev):
			bright = ON
			prev = lux
	else if (lux >= LIGHT):
		bright = 0
		end
	delay(250)
```

`bright = ON` above the loop lights the panel on the first pass. The band between `DARK` and `LIGHT` writes nothing, so a reading inside it leaves the panel as it was, and `prev` is the last dark reading that wrote, so a repeated dark reading writes nothing. `while (true)` is proven never to end, so a body holding none of `yield`, `delay` and `end` would be a compile error that names the loop. The `delay(250)` is what makes it legal here, and it parks the slot for a quarter of a second per pass. The `end` in the `else if` is the light returning: the panel goes off and the Script finishes, so the pass ends there and no `yield` follows.
#### Four Readings
A short [[Services/Script|Script]] that walks a `vector<4>` with a selector and takes a three-result call with one position dropped.

```
// The darkest and the lightest of four readings, on one walk of the vector.
input vector<4> quad := Panel.Quads
output number spread := Panel.Spread
(index seen, number low, number high) fn ends(vector<4> v):
	number lo = v[0]
	number hi = v[0]
	index last = 0
	for (number t, index i, v):
		last = i
		if (i == 0):
			lo = t
			hi = t
		else if (t < lo):
			lo = t
		else if (t > hi):
			hi = t
	return last, lo, hi
number lowest
number highest
(-, lowest, highest) = ends(quad)
spread = highest - lowest
end
```

`ends` states three results and takes one parameter. Its `for` is the selector form: `t` is the element, `i` its position and `v` the `vector<4>` the call passed, so the count is the type's and the compiler proves the loop terminates without a `yield` in it. `return last, lo, hi` leaves the three results in declaration order, and `(-, lowest, highest) = ends(quad)` takes all three and drops the count in the first position: the `-` holds that one position, so the count still matches the signature, and `lowest` and `highest` are the two variables the statement then stores. The body writes the bound `spread` and ends the Script, which is the `Halt` that finishes the slot.
### Departures
Every row is a place where a C or a Lua reader's reflex is wrong.
| Departure | Reason |
| --------- | ------ |
| No header line: the setup holds the slot and the file name carries the name. | A header would be a second copy of a fact the storage already holds. |
| No semicolon and no brace: the line ends a statement and a tab opens a block. | The line is the unit the picker shows and the printer emits. |
| A header ends in `:` and its condition is parenthesised, `while (true):`. | One mark names the block and one names the condition, so neither is read off the line's shape. |
| `:=` links a name to a field and `=` declares or stores. | A link names the field a block reads or writes, and a store writes a cell, so the two never mean each other. |
| One numeric type: `3 / 2` is 1.5, with no `int`, no promotion and no truncation. | Every cell is Q16.16, and a second numeric type would be a second reading of the same 32 bits. |
| `index` is a count, not a number: no arithmetic produces one and no value narrows into it. | A Q16.16 cell holds a fraction, and a count uses the whole 32 bits. |
| `and`, `or` and `not` are words, not `&&`, `\|\|` and `!`. | A condition reads as the words the logic instructions are named for, and no symbolic logical operator exists. |
| `and` and `or` evaluate both sides, where C short-circuits. | `And` and `Or` are one instruction over the cells their operands left, and the format has no branch for a lazy side. |
| No `? :`: `select(c, a, b)` is the two-way choice. | `Select` is an instruction, and a ternary would be a second spelling of it. |
| No bitwise operators, and `^` is not power: `pow(a, b)` names `Power`. | No instruction reads a cell as bits, and a cell is a number or an index. |
| Assignment is a statement, never an expression. | `Store` pops its value and leaves nothing, so a store has no value to yield. |
| No `++`, `--` or compound assignment. | A cell has no update instruction, so `x = x + 1` is the form and the doubled spelling has nothing to compile to. |
| A condition is a `bool`, and `if (lux)` with a `number` is refused. | C reads 0 as false and Lua reads it as true, so neither truthiness is the Script's. |
| A comparison does not chain. | Lua refuses the chain as well, and C's reading of it compares a `bool` against `c`. |
| `for` is two forms, an indexed one and a selector over a vector: no `do`, no `switch`, no `continue`, no `goto`. | `If`, `While` and `Jump` are the format's whole branching set, so a form nothing lowers to has no place. |
| `break` leaves a loop and `end` ends the Script. | One jump closes a loop and one `Halt` closes the Script, so the two words are the two facts. |
| `yield` is a statement C has none of. | `Yield` is an instruction of its own. |
| A loop proven never to end must hold a `yield`, a `delay` or an `end`, and one whose end cannot be proved warns instead. | A dispatch is bounded by 2,048 instructions, so the compile proves that bound where it can and flags the loop where it cannot. |
| No `/* */`: a comment runs to the end of its line. | The line is the unit the picker shows and the printer emits, and a comment spanning lines has no place in either. |
| Division by zero faults and overflow saturates, where C leaves both undefined. | A fault names its instruction and its code, and a saturated value keeps the pass running. |
| A constant is a run of data words, not a cell. | The data section holds values, and nothing evaluates an expression before the file is written. |
| A binding is live, not a copy of a field. | The file carries one binding record per declaration, which a one-off copy has nothing to compile to. |
| A literal has no type of its own: it takes the type of its site. | A literal is a data word or a sign-extended parameter, not a typed constant. |
| No leading zero on a decimal, and a digit on both sides of the point. | One spelling per value keeps the printed text the text the parser reads back, and C reads `010` as octal. |
| No recursion: a call cycle is refused at compile. | Two frames share cells only when neither reaches the other, so a recursive frame would overwrite its caller's. |
| No strings, pointers or arrays that grow. | The cell space is fixed before the file is written, and every address in it is a compile-time number. |

A shared constant file and a shared library each need one declaration of their own to be reached. That declaration is not in the language yet, and this document takes it up once it is settled.
