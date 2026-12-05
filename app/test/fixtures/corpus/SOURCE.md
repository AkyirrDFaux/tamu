# The frozen copy: where it came from, and when it changes

`app/test/fixtures/corpus/` is a copy of `firmware/test/corpus/`, taken from firmware commit

    cf5dec1  firmware: the registry generation stays internal - item 4 retired by the
             2026-12-05 rulings (t_09660db9, 2026-12-05)

All twenty-three case files are byte-identical to the firmware lane's, plus that lane's `README.md`.
`diff -r --exclude=SOURCE.md firmware/test/corpus app/test/fixtures/corpus` prints nothing.

## What moved at this re-sync: the access link form (2026-12-05, app `t_21dc3be9`)

The copy model was replaced by the settled access form, and the firmware lane re-encoded its corpus
for it. The parts of the contract this copy now states:

- **A binding record is a link description:** 8 bytes, `Block u16 | Field u16 | Offset u16 |
  Length u16`, with `Block` = type (10 bits) << 6 | instance (6 bits) and `Field` = field (8 bits)
  << 8 | key (8 bits). There is no type byte and no direction byte: the block's own `ValueInfo`
  supplies the type and the opcode says read or write.
- **The access operand** of `ReadField`/`WriteField` is the link index in bits 15-8 and the cell
  count in bits 7-0. Neither instruction pushes or pops a status word: a read pushes its cells, a
  write pops them.
- **An alias occupies no script cells.** `CellCount` is the body's own locals; `access_vector_sum`
  is the case that pins it (one cell where the copy model needed four).

The cases that changed are the ten `access_*` ones (nine new, plus the old copy-model
`binding_read_status`, which the firmware lane removed) and the three `call_lib_*` cases, which are
new to this copy. `binding_system`, which the previous copy never carried, is absent from the
firmware lane's directory too.

## The link-call layout (2026-12-05, app `t_66cdc8c2`)

`Docs/Services/Script.md` after `77f7bdb` states the body carries no function table: a `Call`
carries the callee's **instruction index**, `Return` carries no parameter, a script states 0 in
`FunctionCount` and `Reserved` 0 at offset 8, and only a function library carries an entry table.
`call_two_args` carries that layout: `Call 5`, `Return` 0, `FunctionCount` 0 at offset 7 and
`Reserved` 0 at offset 8, so the image is 30 words / 60 B. The app's emitter produces the same 60
bytes from `test/support/script_corpus_sources.dart`, which is what `script_emitter_test.dart`
compares.

`firmware/test/corpus/` stays AUTHORITATIVE: the firmware lane owns it and adds a case whenever the
interpreter grows one. This copy is the app's contract, and `test/script_disassembler_test.dart`
reads it and nothing else, so a case the other lane adds or re-assembles cannot turn the app's suite
red until someone re-syncs this directory deliberately.

## Re-syncing

From the repository root:

```sh
cp firmware/test/corpus/*.json firmware/test/corpus/README.md app/test/fixtures/corpus/
# delete any frozen case the firmware lane has removed
diff -r --exclude=SOURCE.md firmware/test/corpus app/test/fixtures/corpus   # must print nothing
git -C . log -1 --format=%h -- firmware/test/corpus                        # the commit to record
cd app && flutter test --exclude-tags hil
```

Then update the commit hash above, and commit the copy together with the passing run, naming the
firmware commit in the message. A case this suite cannot decode is a disagreement to settle in the
decoder or in the fixture - never a reason to read `firmware/test/corpus/` from a test.
