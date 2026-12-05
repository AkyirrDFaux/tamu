A script is a text the app compiles into a script file. The text is the whole definition: its bindings, constants, variables, structs, functions and body, and nothing outside it is part of the program. [[Services/Script|Script]] owns the file it compiles to.
### Lexical
- One declaration or statement to a line, and the line's end ends it: no semicolon, no brace, no continuation.
- One tab is one level, and a block is the run of lines indented exactly one tab deeper than its header. A space in a line's leading run is refused.
- A header ends in `:` and takes its condition or its parameters in parentheses: `while (true):`. `struct`, `fn`, `if`, `else`, `else if`, `while` and `for` open a block, and nothing else does.
- A comment starts at `//` and ends with its line; there is no other comment form.
- An identifier is a letter or `_`, then letters, digits or `_`. A number literal is decimal (`12`), hex (`0xFF`) or negative (`-3`); a decimal has no leading zero and a point takes a digit on both sides. `true` and `false` are the two bool literals, and a bracketed literal is `[a, b, c]`.
### Grammar
`?` marks an optional part, `*` zero or more, `+` one or more, and a quoted token is written exactly.

```
program        = declaration* statement*
declaration    = binding | constant | variable | struct | function

binding        = ( "input" | "output" | "sync" ) type IDENT ":=" field eol
field          = IDENT "." IDENT
constant       = "const" type IDENT "=" constant-value eol
constant-value = "-"? literal | bracketed
variable       = type IDENT ( "=" expression )? eol
struct         = "struct" IDENT ":" eol INDENT ( scalar-type IDENT eol )+ DEDENT
function       = "(" parameters? ")" "fn" IDENT "(" parameters? ")" ":" eol block
parameters     = parameter ( "," parameter )*
parameter      = type IDENT

type           = scalar-type | IDENT
scalar-type    = "number" | "index" | "bool" | "colour" | "vector" "<" NUMBER ">"

block          = INDENT statement+ DEDENT
statement      = variable | assignment | results-assignment | call-statement
               | if | while | for-loop
               | "break" eol | "return" expressions? eol
               | "yield" eol | "end" eol
assignment     = lvalue "=" expression eol
results-assignment = "(" target ( "," target )+ ")" "=" call eol
target         = lvalue | "-"
lvalue         = qualified ( "[" NUMBER "]" )?
call-statement = call eol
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
multiplicative = unary ( ( "*" | "/" ) unary )*
unary          = ( "-" | "!" ) unary | postfix
postfix        = primary ( "[" NUMBER "]" )*
primary        = literal | "(" expression ")" | call | bracketed | qualified
call           = qualified "(" expressions? ")"
expressions    = expression ( "," expression )*
qualified      = IDENT ( "." IDENT )?
bracketed      = "[" expression ( "," expression )* "]"
literal        = NUMBER | HEX | "true" | "false"
```

A line that begins with a type is a `variable` declaration, wherever it sits. A line that begins with a name is an assignment when the token after the name is `=`, and a call when it is `(`. `variable` is the one production in both `declaration` and `statement`, because a block declares a variable as the top level does.
### Types
| Type | Cells | The cells hold |
| ---- | ----- | -------------- |
| `number` | 1 | Q16.16, -32768 to 32767.99998474. |
| `index` | 1 | A signed 32-bit count or position. |
| `bool` | 1 | 0 or 1. |
| `colour` | 1 | R in the lowest byte, then G, B, A. |
| `vector<n>` | n | n `number` cells, element 0 in the lowest. |
| a struct | its fields | The fields' cells, consecutive in declaration order. |

There is one numeric type: every number is Q16.16, a literal rounds to the nearest 1/65536, and no operation truncates a fraction. `index` is the other cell width, and it is a count: no arithmetic produces one and no value narrows into it. A type is a compile-time view of untyped cells, so it says what a cell holds and what an operation does, and it does not exist on the device.

A struct's fields are the five scalar types, so no struct holds another. A bracketed literal fills a vector's elements or a struct's fields in order, and a count that disagrees with the vector's n is refused with `SCRIPT_COMPILE_VECTOR_LENGTH` and the declaration.
### Bindings
A binding names a field of the device's [[Services/Register|Register]] and the cell or cells that mirror it, and `:=` links the name to the field rather than storing into it. `input` copies the field into its cells, `output` copies its cells into the field, and `sync` does both: `input number value := Block.Field`, `output bool lit := Block.Light`, `sync number gain := Block.Gain`.

The name before `:=` is the body's and the name after it is the field's, written `Block.Field`, and the field is reachable through no other form. The `_` in a written `Block.Field` stands for a space in the stored name, because an identifier holds none, and the comparison replaces every `_` in the written name with a space and compares the result literally, with nothing collapsed: `Lux_value` names a stored `Lux value`, and `a__b` names only a stored `a  b`. An `input`'s cells are the body's to read, and a store into one is refused with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name; an `output`'s cells are the body's to write and are read back as what the body last wrote.

A struct binds when its fields match the block's keys exactly, in count, type and order: `sync Sample s := Block.Sample`. A struct that matches in part is refused with `SCRIPT_COMPILE_BINDING_TYPE` and the declaration, and is never bound to the keys that do match.

The app resolves the field against the device's block metadata before the file is written, and a field the device does not have is refused with `SCRIPT_COMPILE_NO_BINDING` and the declaration. A read binding copies its field into the cells immediately before its dispatch and a write binding copies them back immediately after it, on every dispatch; neither runs for a slot that does not execute, so a slot that is not running reads its inputs again only when it runs.
### Values and Operators
An expression is one value of one type. Operators bind in this order, tightest first:
- `f(...)`, `v[0]`, `s.field`
- unary `-`, `!`
- `*`, `/`
- `+`, `-`
- `<`, `<=`, `>`, `>=`
- `==`, `!=`
- `&&`
- `||`

A comparison yields a `bool`, which no comparison takes as an operand, so comparisons do not chain: `a < b < c` is refused. A chain of one arithmetic operator is one instruction over its operands, so `a + b - c` is `(a + b) - c`.

Every `+`, `-`, `*` and `/` is Q16.16 arithmetic rounded to the nearest 1/65536, and a result saturates at the ends of the range, -32768 and 32767.99998474, rather than faulting, so `32767 + 1` is 32767.99998474. Division by zero faults the instruction with `SCRIPT_ERR_OPERAND`. On two `vector<n>` of one n the four operators act element by element, and a scalar operand scales every element.

`&&`, `||` and `!` are symbols. `&&` and `||` short-circuit: `a && b` does not run `b` when `a` is false, and `a || b` does not run `b` when `a` is true, so a call or a division inside a skipped operand never runs and never faults. A condition is never a value: `if`, `while`, `&&` and `||` compile to branches, and no cell holds the result in between, so a skipped side costs nothing. A `bool` is a value only where a script asks for one, as `bool lit = value > 1` stores the comparison; `!` negates a 0 or 1 cell.

`==` and `!=` compare two scalars, and so do `<`, `<=`, `>` and `>=`; a compound is refused at every one of them, because a comparison is scalar. A comparison takes two operands of one representation, so mixing an `index` with a `number` is refused. An `index` is converted to `number` at a numeric site, and nothing narrows a number into an index.
### Statements
`if (cond):` runs its block when the condition is 1, and `else if (cond):` and `else:` follow it at the same level. A condition is a `bool`, so `if (count)` with an `index` is refused.

`while (cond):` tests its condition before each pass through its block. `for` has two forms, both comma-separated because a semicolon does not exist.
- Indexed, three parts: `for (index i = 0, i < 4, i = i + 1):`. The counter is an `index`, the condition is a `bool`, and the step assigns to a declared name.
- Selector, over a vector: `for (number t, index i, v):` binds each element to the first name and its position, counting from 0, to the second.

`break` leaves the innermost loop and `return` ends the function. `yield` ends the pass and the next pass resumes at the statement after it. `delay(ms)` ends the pass and parks the slot for 0 to 65,535 ms. `end` finishes the script, and a body that runs off its last statement does the same.
### Functions
A signature states its results first, then `fn`, the name and its parameters: `(number lo, number hi) fn ends(vector<3> v):` states two results and one parameter, and `() fn note(number v):` states none. A function is visible in the whole program, above its declaration or below it.

`return a, b` leaves the results in declaration order, and a body that states results carries every one of them on every path. A call's results are taken by a parenthesised list, `(lo, hi) = ends(v)`, and a `-` in a position drops that one result while keeping the count: `(lo, -) = ends(v)`. `-` is no value, so `- = f(x)` alone is refused.

Structs flatten in both directions: a struct argument fills the parameters a field at a time in field order, and a struct result fills a target's fields in order. A call cycle is refused with `SCRIPT_COMPILE_RECURSION`, because a frame is never live twice.
### Compile-Time Checks
- A subscript's index is a number written in the text rather than a computed value, because a vector element is a compile-time cell. An index at or above the vector's n is an error, and nothing is written.
- An `index` at a numeric site is converted to `number`; a `number` at an `index` site is refused, because nothing narrows a Q16.16 value.
- A loop is judged three ways. A `for` whose bound is a literal and a selector's count are proven, run to completion in one pass, and carry no diagnostic. A loop whose limit comes from a binding warns that its trip count cannot be proven, and still compiles. A loop proven never to end, with no `yield`, `delay` or `end` in its body, is refused with `SCRIPT_COMPILE_NO_BACK_EDGE` and names the loop.
- An assignment to an `input` or to a constant's name is refused with `SCRIPT_COMPILE_READ_ONLY_NAME`, and a call cycle with `SCRIPT_COMPILE_RECURSION`.
### Builtins
A builtin is a name the language predeclares, so a call to one needs no declaration.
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

#### A Branch on a Binding
A value the binding reads decides one of three assignments.

```
// Choose a band for the value the binding mirrors.
input number value := Block.Field
output number band := Block.Out
if (value < 10):
	band = 1
else if (value < 20):
	band = 2
else:
	band = 3
```

A constant file and a function library are outside the language for now.
