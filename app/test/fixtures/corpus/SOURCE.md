# The frozen copy: where it came from, and when it changes

`app/test/fixtures/corpus/` is a copy of `firmware/test/corpus/`, taken from firmware commit

    34e448e  firmware: the script golden corpus - 11 hand-assembled images and their runner
             (t_5fa3b72f, 2026-12-04)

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
