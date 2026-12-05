# The frozen copy: where it came from, and when it changes

`app/test/fixtures/corpus/` is a copy of `firmware/test/corpus/`, taken from firmware commit

    e019594  firmware: the script header carries `InstructionCount` (uint16 at 12) and a
             `Reserved` uint16 at 14, so the images' word 6 halved (t_77dc5388, 2026-12-04)

The case files are byte-identical to the firmware lane's: the only word that moved in this re-sync
is word 6, the header's `InstructionCount`, which the old layout held as a uint32 word count.

## The link-call layout (2026-12-05, app `t_66cdc8c2`)

`Docs/Services/Script.md` after `77f7bdb` states the body carries no function table: a `Call`
carries the callee's **instruction index**, `Return` carries no parameter, a script states 0 in
`FunctionCount` and `Reserved` 0 at offset 8, and only a function library carries an entry table.
One frozen case changes with it:

- **`call_two_args`** was re-synced to that layout: `Call 5` instead of `Call 0` (a function-record
  index), `Return` 0, `FunctionCount` 0 at offset 7 and `Reserved` 0 at offset 8, and no
  function-record part - so the image is 30 words / 60 B instead of 32 words / 64 B. These bytes
  are the firmware lane's own re-encode of the same program, copied verbatim from
  `firmware/test/corpus/call_two_args.json` while that lane's `t_c8c7c154` was still in flight; a
  later re-sync must reproduce them exactly. The app's emitter produces the same 60 bytes from
  `test/support/script_corpus_sources.dart`, which is what `script_emitter_test.dart` compares.
- The other ten cases are unchanged: their headers already stated `FunctionCount` 0 and `Reserved`
  0, and none of them calls a function.
- The case the firmware lane added after `e019594` (`binding_system`, commit `7e3764d`) is not in
  this copy yet: it is a rig-runnable case that needs its own re-sync, and no app test names it.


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
