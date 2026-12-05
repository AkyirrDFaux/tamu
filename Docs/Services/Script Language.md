The source text of a script: what an author writes, what the picker edits and what the app compiles into a `SCR_XXX` body. Its syntax is C's and its semantics are Lua's, and it is a subset of both rather than a language of its own. [[Services/Script|Script]] owns the file format this text compiles to; this document owns the text.
### Provenance
Syntax from C: a statement is one line, a block is the tab-indented run of lines under its header, an operator is the C operator at C's precedence, and a declaration begins with its type or with `use`. Semantics from Lua: one number type with real division, so `3 / 2` is 1.5 and no value is an integer that would truncate it, and nothing is converted behind the author's back.

What is here is what the instruction set compiles, so the table below is where a C or Lua reader's reflex is wrong.
#### Departures
| Departure | Reason |
| --------- | ------ |
| No semicolon and no brace at all: a statement ends at its line's end, a block is the lines indented one tab under its header, and a vector literal is bracketed, `[1, 0.8, 0.6]`. | The line is the unit the picker shows and the printer emits, so the nesting the tree holds is the indentation the text shows. |
| One numeric type. `3 / 2` is 1.5, with no `int`, no integer promotion and no truncation. | The one numeric cell is Q16.16, and a second numeric type would be a second reading of the same 32 bits. |
| `index` is a count, not a number. No arithmetic produces one, and no value narrows into it. | A Q16.16 cell holds a fraction, and a millisecond count is an integer over the whole 32 bits. |
| A condition is a `bool`; `if (lux)` with a `number` is refused. | C reads 0 as false and Lua reads it as true, so neither truthiness is the script's. |
| A comparison does not chain; `a < b < c` is refused. | Lua refuses the chain as well, and C's reading of it compares a `bool` against `c`. |
| `&&` and `||` evaluate both sides; in C they short-circuit. | `And` and `Or` are one instruction over the cells their operands left, and the format has no branch for a lazy side. |
| No `? :`; `select(c, a, b)` is the two-way choice. | `Select` is an instruction, and a ternary would be a second spelling of it. |
| No bitwise operators, and `^` is not power; `pow(a, b)` names `Power`. | No instruction reads a cell as bits, and a cell is a number or an index. |
| Assignment is a statement, never an expression. | `Store` pops the value and leaves nothing, so a store has no value to yield. |
| No `++`, `--` or compound assignment (`+=`, `-=`, `*=`, `/=`). | A cell has no increment or update instruction, so `x = x + 1` is the form and the doubled spelling has nothing extra to compile to. |
| Every declaration is at the top level; a function's parameters are its only locals. | A name is one cell for the life of the script, and a block-scoped name would be a second view of the cell space that the picker has no row for. |
| `const` is a compile-time value: its initialiser is one signed literal or one vector literal, and its name is not assignable. | Nothing evaluates an expression before the file is written, and a constant is a data word rather than a cell. |
| No recursion; a call cycle is refused at compile. | Two frames share cells only when neither reaches the other, so a recursive frame would overwrite its caller's. |
| A loop's back edge ends the pass, by a `yield` or by a `delay` as the body's last statement. A loop whose back edge cannot be found is refused at compile. | The compiler emits the `Yield` for any other body, so no compiled loop runs more than one iteration per pass. |
| `input x = FIELD` is a live binding, not a copy of the field. | The file carries one binding record per declaration, which a one-off copy has nothing to compile to. |
| A literal has no type of its own; it takes the type of the site that reads it. | A literal is a data word or a sign-extended parameter, not a typed constant. |
| No leading zero on an integer, and a decimal needs a digit on both sides: `010`, `.5` and `5.` are refused. | One spelling per value keeps the printed text the text the parser reads back, and C reads `010` as octal. |
| Division by zero faults and overflow saturates; C leaves both undefined. | A fault names its instruction and its code, and a saturated value keeps the pass running. |
| No `for`, `do`, `switch`, `break`, `continue` or `goto`. | `While` and `If` are the only Flow instructions that branch, and every other form lowers to the same `Jump`. |
| `yield` and `wait until` are statement forms C has none of. | `Yield` is an instruction of its own and a parked slot is a format feature, so each is a source word rather than a library call. |
| No `/* */`; a comment runs to the end of its line. | The line is the unit the picker shows and the printer emits, and a comment that spans lines has no place in either. |
| No strings, tables, pointers or arrays that grow. | The cell space is fixed before the file is written, and every address in it is a compile-time number. |
### Grammar
The grammar is the whole of what a parser accepts, and nothing outside it parses. EBNF is used as usual: braces repeat, brackets are optional, a vertical bar alternates, a quoted token is written exactly, and `IDENT`, `eol`, `INDENT` and `DEDENT` are lexer tokens.
#### Tokens
| Token | Form |
| ----- | ---- |
| `IDENT` | A letter or `_`, then letters, digits or `_`. |
| `INTEGER` | Decimal digits, with no leading `0` unless the value is 0. |
| `DECIMAL` | An `INTEGER`, a `.`, then digits; a leading digit is required, so `0.5` is a literal and `.5` is not. |
| Hex literal | `0x` and up to eight hex digits, either case. It prints uppercase. |
| Comment | `//` to the end of the line. |
| `eol` | The line's end. A statement is one line, and every statement production ends here. |
| `INDENT`, `DEDENT` | The lexer's own tokens at a change of level: `INDENT` where a line is one tab deeper than the line above it, `DEDENT` where the level falls back. |
| Keywords | `input`, `output`, `const`, `use`, `as`, `function`, `number`, `index`, `bool`, `colour`, `vector`, `void`, `if`, `else`, `while`, `yield`, `wait`, `until`, `return`, `true`, `false`. |
| Reserved names | `min`, `max`, `abs`, `limit`, `select`, `pow`, `time`, `delay`, `log`; these are the builtins and no declaration takes one. |
#### Indentation
A line's level is the number of tabs at its start. A space in that leading run makes a mixture, and a mixture is refused with its line number, because one level is one tab and a mixture counts two levels at once. The first line of a program is level 0.

A header opens a block: `if`, `else`, `while` and `function` each take the lines indented exactly one tab deeper than their own line, and nothing else opens one. A line deeper than the line above it under anything but a header is refused with its line number. A line shallower than the line above it closes one block per level it drops, until its level matches a block still open, and a level that matches none of them is refused with its line number. A blank line and a line holding only a `//` comment carry no level: neither opens nor closes a block, and both sit in the block around them.

The printer emits one tab per level and never a space, so the text it writes is level for level the tree it wrote.
#### Productions
| Production | Rule |
| ---------- | ---- |
| `program` | `{ declaration } { statement }` |
| `declaration` | `use-declaration \| binding \| constant \| variable \| function` |
| `use-declaration` | `"use" IDENT [ "." IDENT "as" IDENT ] eol` |
| `binding` | `( "input" \| "output" ) type IDENT "=" IDENT eol` |
| `constant` | `"const" type IDENT "=" constant-value eol` |
| `constant-value` | `[ "-" ] literal \| vector-literal` |
| `variable` | `type IDENT [ "=" expression ] eol` |
| `function` | `"function" ( type \| "void" ) IDENT "(" [ parameters ] ")" eol block` |
| `parameters` | `parameter { "," parameter }` |
| `parameter` | `type IDENT` |
| `type` | `"number" \| "index" \| "bool" \| "colour" \| "vector" "<" INTEGER ">"` |
| `block` | `INDENT { statement } DEDENT` |
| `statement` | `assignment \| call-statement \| if \| while \| yield \| wait \| return` |
| `assignment` | `lvalue "=" expression eol` |
| `lvalue` | `qualified [ "[" INTEGER "]" ]` |
| `call-statement` | `call eol` |
| `if` | `"if" "(" expression ")" eol block [ "else" ( if \| eol block ) ]` |
| `while` | `"while" "(" expression ")" eol block` |
| `yield` | `"yield" eol` |
| `wait` | `"wait" "until" "(" expression ")" eol` |
| `return` | `"return" [ expression ] eol` |
| `expression` | `or` |
| `or` | `and { "\|\|" and }` |
| `and` | `equality { "&&" equality }` |
| `equality` | `relational { ( "==" \| "!=" ) relational }` |
| `relational` | `additive { ( "<" \| "<=" \| ">" \| ">=" ) additive }` |
| `additive` | `multiplicative { ( "+" \| "-" ) multiplicative }` |
| `multiplicative` | `unary { ( "*" \| "/" ) unary }` |
| `unary` | `( "-" \| "!" ) unary \| postfix` |
| `postfix` | `primary { "[" INTEGER "]" }` |
| `primary` | `literal \| "(" expression ")" \| call \| vector-literal \| qualified` |
| `call` | `qualified "(" [ arguments ] ")"` |
| `qualified` | `IDENT [ "." IDENT ]` |
| `arguments` | `expression { "," expression }` |
| `vector-literal` | `"[" expression { "," expression } "]"` |
| `literal` | `INTEGER \| DECIMAL \| HEX \| "true" \| "false"` |

A program is its declarations in order and then its body, which is the statements after them: the body runs as one block, from its first statement to its last. A statement is one line, and its `eol` is where it ends: two statements on one line do not parse, and the printer emits one per line. `else if (...)` on one line is an `else` whose block holds one `if`, the same tree as `else` alone with the `if` indented under it, and the printer writes the shorter form. A statement that begins with an `IDENT` is an assignment when the token after that name, its qualifier and its subscript taken as one, is `=`; a call when that token is `(`; and a subscripted name followed by `(` is refused.
#### Precedence
| Level | Operators | Binding | Operands | Result |
| ----- | --------- | ------- | -------- | ------ |
| 1 | `f(...)`, `v[i]` | postfix | | |
| 2 | unary `-`, `!` | prefix | number, bool | number, bool |
| 3 | `*`, `/` | left | number, number | number |
| 4 | `+`, `-` | left | number, number | number |
| 5 | `<`, `<=`, `>`, `>=` | none | number, number | bool |
| 6 | `==`, `!=` | none | one type, one type | bool |
| 7 | `&&` | left | bool, bool | bool |
| 8 | `\|\|` | left | bool, bool | bool |

Levels 5 and 6 bind nothing because a comparison yields a `bool`, which neither level takes as an operand. A chain of one operator at one level is one n-ary instruction, `Add` over its count, `Subtract` and `Divide` folded left to right from the deepest operand; a change of operator at one level stays nested left to right, so `a + b - c` is `(a + b) - c`. A subscript's index is an `INTEGER` token rather than an expression, because a vector element is a compile-time cell index.
### Types
| Type | Cells | The cell holds |
| ---- | ----- | -------------- |
| `number` | 1 | Q16.16, -32768 to 32767.99998474. |
| `index` | 1 | A signed 32-bit integer. |
| `bool` | 1 | 0 or 1. |
| `colour` | 1 | R in the lowest byte, then G, B and A. |
| `vector<N>` | N | N `number` cells, element 0 in the lowest cell. |
| `void` | 0 | No value; a function's result only. |

Types are compile-time views of untyped cells, and the device has none: no instruction reads a type, converts by one or dispatches on one. A type decides what a cell holds and what an operation does, and the compile is the only place it exists. The cell space is filled kind by kind before the body is written: each `input` in the order declared, each `output` in the order declared, then each variable, one cell per scalar and `N` for a vector. A function's parameters take cells in that function's frame instead. A vector operation holds both operands on the 32-cell stack, so a bare vector addition reaches about fifteen elements before the stack runs out.
#### Conversions
| Site | Written | What the compile does |
| ---- | ------- | --------------------- |
| `number` | an `index` or `bool` value | Inserts `IntToNumber`; a `bool` is 0 or 1. |
| `number` | a `colour` value | Refused; a colour is not a number. |
| `bool` | a `number` value | Refused; the comparison is written, `x != 0`. |
| `index` | a `number` value | Refused; nothing narrows a Q16.16 value and no construct takes an index from one. |
| `vector<N>` | a `vector<M>` value | Refused unless `N` and `M` are the same. |
| `number` | a `vector<N>` value | Refused; there is no scalar operation on a vector. |

A `number` position is an assignment, an initialiser, an argument, a `return`, an element of a vector literal or an operand of arithmetic; a comparison's operand is not one, and compares in its own representation. A literal takes the type of its site. `0` at a `number` site is 0, and at an `index` site it is 0; a literal with a fractional part at an `index` site is refused. A `number` literal is rounded to the nearest Q16.16 value when the file is written, and the literal keeps its written decimal in the source, so two spellings that round to one cell stay two literals. `true` is 1 and `false` is 0. A hex literal at a `colour` site is the cell's 32-bit value, so the lowest byte is R: `0xFF8040FF` is R 0xFF, G 0x40, B 0x80, A 0xFF. A vector literal holds one expression per element and its length is the declared `N`, so a count that disagrees with that `N` is refused at compile with `SCRIPT_COMPILE_VECTOR_LENGTH` and the declaration; a `const` vector is a run of data words. A constant's initialiser is a single literal, signed or not, or a single vector literal: the data section holds values, and nothing evaluates an expression before the file is written.
### Arithmetic
Every `+`, `-`, `*` and `/` is Q16.16 arithmetic, and the result is rounded to the nearest 1/65536. Division by zero faults the instruction that divides with `SCRIPT_ERR_OPERAND`, which is the machine's existing fault for an operand outside its space, and an element of a vector division faults the same way. Overflow saturates at the two ends of Q16.16, -32768 and 32767.99998474, for every arithmetic result, `pow`'s included: a saturated value is the result, it is not a fault, and the pass continues. Saturation is also the rule where the format's fault table lists "a `Number` result beyond the Q16.16 range" under `SCRIPT_ERR_TYPE`: an arithmetic result saturates rather than raising that fault, and `SCRIPT_ERR_TYPE` is left to `pow`'s domain, a negative base with a fractional exponent or an exponent above 64. `32767 + 1` is 32767.99998474 and so is `pow(2, 20)`, neither a fault.

| Form | Result |
| ---- | ------ |
| `min(a, b, ...)`, `max(a, b, ...)` | The smallest or largest of two or more arguments, in any order; on two vectors of one length, element-wise. |
| `abs(x)` | The magnitude of a `number`; `abs(-32768)` saturates at 32767.99998474 because its magnitude is out of range. |
| `limit(x, lo, hi)` | `min(max(x, lo), hi)`, so bounds that cross return `hi`. |
| `select(c, a, b)` | `a` when `c` is 1 and `b` when it is 0. |
| `pow(a, b)` | `a` raised to `b`; faults `SCRIPT_ERR_TYPE` on a negative base with a fractional exponent or an exponent above 64. |
| `time()` | The millisecond counter as an `index`. |
| `x < y`, `x <= y`, `x > y`, `x >= y` | 1 when the two values compare so, 0 otherwise; two `index` values compare as signed integers, two `number` values as Q16.16. |
| `x == y`, `x != y` | 1 when the two cells are equal or differ, 0 otherwise. |
| `!x` | 1 for a 0 cell, 0 otherwise. |
| `x && y`, `x \|\| y` | Boolean and, and boolean or, over 0 and 1 cells; a chain is one n-ary `And` or `Or`, and both sides are always evaluated. |

An `index` operand of `+`, `-`, `*` or `/` is converted to `number` first. A comparison takes two operands of one representation, and a mix of `index` and `number` is refused, because a millisecond count passes the Q16.16 range after about nine hours. There is no integer promotion and no implicit narrowing: an operation's result is Q16.16 whatever its operands were declared. Operands are evaluated left to right, and a value used twice is compiled twice.
### Bindings
A binding is a declaration whose initialiser is a field name, written as its own line at the top level: `input number lux = LDR_LUX` and `output number bright = PANEL_BRIGHT`. The name on the right is a field of the device's [[Services/Register|Register]], not a variable; it is not in the program's scope, so no expression reads or assigns it, and the declaration's left name is what the body uses. An `output`'s left name, a variable and, inside its own body, a parameter are the three an assignment may target; an `input`'s left name, a `const`'s name and a constant are refused as an `lvalue` with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name, because an `input` cell holds the field's copy and the next dispatch overwrites whatever the script put there, a `const` is a data word with no cell to store into, and a constant is a data word the compile resolved from the constant file, likewise with no cell to store into.

The app resolves the field name against the device's own block metadata before the file is written. The binding record carries the field's `BlockInfo`, the cell range, the declared type and the range length, and the app's resolution is what fills them. Three failures stop the write: a field the device does not have is refused with `SCRIPT_COMPILE_NO_BINDING` and the declaration, a declared type or length that disagrees with the field with `SCRIPT_COMPILE_BINDING_TYPE`, and an `output` on a read-only field with `SCRIPT_COMPILE_READ_ONLY_BINDING`. Each names the declaration, and nothing is written. The device re-checks the same three at load with `SCRIPT_REFUSE_BINDING` and `SCRIPT_REFUSE_BINDING_TYPE` and the binding record's index, because the device it reaches can differ from the one the app compiled against.

A read binding copies its field into the bound cells immediately before the script's dispatch, on every dispatch; a write binding copies the cells into the field immediately after it. Neither runs for a slot that does not execute, so a script in `Waiting`, `Paused` or `Finished` reads its inputs again only when it runs again, and a value written to an `output`'s name reaches the field at the end of that same dispatch.
### Global Constants
`const` is the document's own compile-time value, one data word the file carries; the other kind is the device's, a `CON_XXX` file that several scripts share, and a `use` line is how a script reaches it.

A `use` line is a declaration at the top level, one for each file the script reads: `use eye` declares the constant file `eye`. Every entry the file holds is then read qualified, `w = eye.Width`, and the name before the dot is the file's own name rather than a variable: `eye` on its own is not in the program's scope, so no expression reads or assigns it. The parser resolves that name as the constant file's, and the compiler resolves the entry after the dot against the entries the file holds, so a read names a file and an entry. A `use` line is visible in the whole program, above its reads or below them.

The second form binds one entry to a local name: `use eye.Width as width` is `Width` of `eye` read as `width`, and the rest of the script writes `width`. An alias is a name of its own, and neither an alias nor a file name is shadowed: a declaration, a parameter or a second alias that takes one is refused at compile with the name. Both forms may appear together, in either order, and each line adds one file or one entry.

A constant is a typed value whose type and length are the constant file's `ValueInfo` for that entry: a `number`, an `index`, a `bool`, a `colour`, or a `vector<N>` of one of them, one data word for a scalar and `N` for a vector. The type is what a site reads, so a site of another type converts or is refused exactly as the Conversions table states. A constant is not a cell and not assignable: an assignment to a qualified entry or to an alias is refused as an `lvalue` with `SCRIPT_COMPILE_READ_ONLY_NAME` and the name, and a call on one is refused the same way, because a constant file holds no function.

Constants live in this file's data section, exactly as a `const` does: the compiler resolves a `use`d entry against the constant file and writes its value into the data section before the file is written, one data word for a scalar and a run of `N` for a vector. A use is then a read of that word beside the code, `PushConst` for one word and `CopyFromConst` for a run of them into cells, so the entry costs the data words it occupies and no cell of the script's own. The words the compile wrote are the file's entries, which is what the header's hash guards: a device holding another file refuses the script at load rather than run numbers resolved against a file it does not have.

The compiler writes that file's identity into the script's header: `ConstantFileId` names it and `ConstantHash` is the hash of the bytes the body was compiled against, so the entries the compile resolved are the entries the device holds. A name the constant file does not hold is refused at compile, naming the entry, and nothing is written. A device whose constant file is absent, or whose bytes hash to another value, refuses the script at load with `SCRIPT_REFUSE_CONSTANT` or `SCRIPT_REFUSE_CONSTANT_HASH` per [[Services/Script|Script]], rather than run it against numbers the compile never saw.
### Functions
A local function is declared with its result type, or `void` for none, and is visible in the whole program including the bodies above it.

```
function number level(number x)
	return limit(1 - x / DUSK, 0, 1)
```

A call to a name the program declares is a `Call` carrying the callee's instruction index, and the caller and callee counts are the compile's own. A call to a qualified name, `Panel.set(50)`, is a `CallLib` carrying the library's slot and the entry's index: the slot is the library file's position in this file's library table, and the index counts entries in that library's own entry table, whose `entry`, `in_count` and `out_count` the library states. `Panel` is the library file the app holds, named by the table the app shows. A local call has no table to name: a script carries no function table, and the names and counts of its own functions live only in the description block.

Recursion is refused with `SCRIPT_COMPILE_RECURSION` and the cycle, because a frame is never live twice. A call nested past eight faults the ninth with `SCRIPT_ERR_STACK`. A call in an expression yields one value; a call as a statement discards its results, one `Drop` per word; a `void` function is only a statement; and a library entry that leaves more than one result is only a statement, since the language has no form that binds two. A `return` in a typed function carries a value of that type and is required before the body's end; a `void` function's `return` carries none and is optional. An argument is converted as a declaration's initialiser is.
#### Builtins
| Name | Result | Instruction | Note |
| ---- | ------ | ----------- | ---- |
| `min(a, b, ...)` | number | `Minimum` | Two or more; any order. |
| `max(a, b, ...)` | number | `Maximum` | Two or more; any order. |
| `min(v, w)`, `max(v, w)` | vector | `MinV`, `MaxV` | Two vectors of one length; element-wise. |
| `abs(x)` | number | `Absolute` | A vector argument is refused; there is no `AbsV`. |
| `limit(x, lo, hi)` | number | `Limit` | `min(max(x, lo), hi)`. |
| `select(c, a, b)` | the type of `a` and `b` | `Select` | `a` when `c` is 1. |
| `pow(a, b)` | number | `Power` | Faults as the table above states. |
| `time()` | index | `GetTime` | The millisecond counter. |
| `delay(ms)` | void | `Delay` | Ends the pass, parking the slot until the span elapses. 0-65,535 ms. |
| `log(code)` | void | `Log` | One log entry carrying the code. |
### Execution Model
A script body is a pass: it runs from its entry until it returns to the main loop. A dispatch runs instructions from the current one until `Halt`, a `Yield`, an instruction that parks the slot, a fault, or the 2,048-instruction budget, whichever comes first, and a statement ends the pass at a `yield`, at a `delay(ms)`, at a `wait until (cond)` that parks the slot, or at the `Halt` the compiler emits after the body's last statement. The pass that follows resumes at the statement after the one that ended it, and the cells keep their values between passes.

A loop's back edge ends the pass, and the compiler is what guarantees it: the body's own last `yield` when it ends there, the `delay` when that is the body's last statement, and an emitted `Yield` otherwise, so each iteration ends a pass. A `while` whose back edge cannot be found is refused with `SCRIPT_COMPILE_NO_BACK_EDGE` rather than compiled without one, and a pass that runs past the 2,048-instruction budget faults with `SCRIPT_ERR_BUDGET`. Those two rules are what keeps a loop from starving the device: no compiled loop runs more than one iteration per pass, and no compiled loop is one the compiler could not close. A `yield` inside a function body yields the whole script, and the next pass resumes inside that call.

`delay(ms)` puts the slot in `Waiting` until the span has elapsed, and because the pass ends at that statement, no `yield` follows it: a `yield` on the next line is legal and pointless. `wait until (cond)` parks the slot on a false condition, re-evaluating the condition on every pass until it reads 1. A loop with neither of them in its body still needs its `yield`, which stays the only way to give the device back inside a bare loop. The end of the program is a `Halt` the compiler emits, which puts the slot in `Finished`, and a finished script runs again only on a `Start`.
### The Picker and the Printer
One abstract syntax tree, two renderings of it: the printed text and the picker's rows. Neither is authoritative: both are derived from the tree, and an edit in either produces a new tree.

The tree has one node kind per production above. A program holds its declarations in order and then its body's statements; a declaration is a `use`, a binding, a `const`, a variable or a function; a block holds statements; a statement is an assignment, a call, an `if` with an optional `else` branch, a `while`, a `yield`, a `wait` or a `return`; and an expression is a literal, a name, a qualified name, a subscript, a call or one operator node over its operands. There is no node the grammar does not name and no production without a node.

The contract is a round trip. For every tree the picker builds, `parse(print(ast))` equals `ast`, and for every text the grammar accepts, `print(parse(text))` equals `print(ast)`, so the text a reader sees is normalised. The printer emits one statement per line, one tab per level of nesting and never a space, no semicolon and no brace, an `else` branch that holds one `if` as `else if` on the `else` line and every other `else` alone on its line with its block one tab under it, one blank line between two functions and none elsewhere, a parenthesis only around a child whose precedence is lower than its parent's and around the right operand of a left-associative operator at the same precedence, and a literal as written, normalised to no leading or trailing zeros.

The picker shows one row per node, indented as the printer indents: a declaration row, a statement row, and an expression row holding its operator and its operands as slots, nested by precedence. Every slot is a name, a literal, a field, a constant or a type, and the choices it offers are the program's own declarations, the device's fields, the constants the program's `use` lines name and the builtins. Editing a slot produces a new node, the text is re-printed from it, and no picker edit produces text the grammar refuses.
### Worked Examples
Each example is a program, one statement per line, and its indentation is the nesting: one tab per level, exactly as the printer writes it. Between them they use every statement form but the bare `yield`, every declaration form and every operator but `!=` and a bare `>`.
#### The Darkness Switch
xmas's slot-0 script in the new form: two bindings, one write before the loop, and a band in which no write happens.

```
// xmas slot 0: the panel follows the LDR, with a band where nothing is written.
input number lux = LDR_LUX
output number bright = PANEL_BRIGHT
number prev
bool same = false
bright = 100
while (true)
	same = lux == prev
	if (!same && (lux <= 15 || lux >= 50))
		if (lux <= 15)
			bright = 100
		else
			bright = 0
		prev = lux
	delay(250)
```

`bright = 100` above the loop turns the panel on before it. Each later write follows a reading that differs from the last written one and lies outside the 15 to 50 band, so a reading inside the band leaves the panel as it was; `prev` is the last reading that wrote. The loop's own last line is `delay(250)`, which is the `Delay` at its back edge: it ends the pass by parking the slot, so the loop carries no `yield` and the compiler emits none, and most of each pass is spent parked.
#### A Dusk Job
A one-shot script: it reads two constants from the device's constant file, waits for dusk, calls a library function with the level it computed, and writes three bound outputs.

```
// A one-shot dusk job: wait for dusk, then set the panel and the strip.
use eye
use eye.Width as width
input number lux = LDR_LUX
output number bright = PANEL_BRIGHT
output colour glow = STRIP_COLOUR
output vector<3> tint = STRIP_TINT
const number DUSK = 50
const number BIAS = -10
const vector<3> WARM = [1, 0.8, 0.6]
number gain = width / eye.Height
function number level(number x)
	return limit(1 - x / DUSK, 0, 1)
function number scaled(number x, number factor)
	return level(x) * factor
function void note(number x)
	if (x == 0)
		return
	else if (x < DUSK)
		log(x)
	else
		log(DUSK)
wait until (lux < DUSK)
note(lux)
bright = select(lux < DUSK, scaled(lux, gain) + BIAS, 0)
tint = WARM
tint[0] = Panel.target()
tint[1] = -WARM[1] + 1
tint[2] = 0.2
glow = 0xFF8040FF
Panel.set(bright)
```

`wait until (lux < DUSK)` parks the slot until the reading is below dusk. `bright = select(lux < DUSK, scaled(lux, gain) + BIAS, 0)` is the two-way choice the ternary would have been, and its value reaches `PANEL_BRIGHT` at the end of the dispatch; `tint = WARM` copies a constant vector into the bound `tint`, so its three cells are `STRIP_TINT`'s, and the three `tint[...]` assignments override one element each — the first takes a library entry's result as a value, and the second reads an element of the constant and negates it; and `Panel.set(bright)` is a `CallLib` into the `Panel` library whose result is discarded. `scaled` takes two parameters, the `else if` is the branch a C reader expects, and the bare `return` leaves the `void` body early. `use eye` and `use eye.Width as width` are the two forms a constant is read by, and `number gain = width / eye.Height` reads the alias and the qualified entry in one expression; both are data words the compile resolved from the file, one word each.
### Not Stated by the Source
Some of the format's words have no source form. Each is named here rather than given syntax nobody asked for. The conversion list is the sharpest case: the format names five conversion words, and a compile of this source writes one of them. `IntToNumber` is inserted where a value widens and is never written by an author; `NumberToInt`, `ToBool`, `ByteGet` and `BytePut` have no form in this language, so no program in it compiles to those four.

| Instruction or form | Why there is none |
| ------------------- | ----------------- |
| `Modulo` | `%` would be the integer remainder of two cells; with one number type and no narrowing, no expression produces the integer pair it takes, so the instruction has no source form. |
| `Transform` | No matrix literal and no rotation form; a script that needs a 2x3 transform calls a library function. |
| `ByteGet`, `BytePut` | A colour is written whole, and the source has no byte view of a cell. |
| `Xor` | No operator and no builtin; `xor` is written `a != b` over two `bool` values. |
| `NumberToInt` | A narrowing, which no site in the grammar asks for. `IntToNumber` is inserted where a value widens and is never written. |
| `ToBool` | A `number` at a `bool` site is refused rather than converted; the written form is `x != 0`, so the compile inserts nothing. |
| `ReadFieldForeign`, `WriteFieldForeign` | A binding names a field on this device, and no field position takes a device address. |
| `LoadScript`, `UnloadScript`, `Start`, `Stop`, `Pause`, `Resume`, `ReportInfo`, `Error` | The script verbs and a deliberate fault have no statement; a library function wraps one. |
| `PushN`, `PullN`, `Nop`, `Copy`, `CopyFromConst`, `Push`, `PushImm`, `PushConst`, `Store`, `Drop` | The compiler's own words: a cell read is a name, a vector assignment or initialiser is a `Copy`, and a discarded result is a call statement. |
