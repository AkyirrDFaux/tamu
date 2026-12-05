# `app/tool` - developer helpers

Small command-line programs that run against the app's own code. They are **plain Dart**:
run them from `app/` (package resolution), with the Flutter SDK's `dart` on `PATH`, and never
through a Flutter embedder or `flutter test`.

    export PATH=/path/to/flutter/bin:$PATH
    cd app
    dart run tool/<tool>.dart ...

## A tool must not reach `dart:ui`

The Dart VM has no `dart:ui`, so a tool whose import graph reaches it dies before `main` runs:

    Error: Dart library 'dart:ui' is not available on this platform.

`package:flutter/*` pulls it in even when only a symbol like `defaultTargetPlatform` is wanted.
The rule for this directory: a tool's import graph stays free of `package:flutter` and `dart:ui`.
`lib/core/platform_caps.dart` is the one library that needs the platform, and it keeps both
worlds apart with a conditional import - `dart:io`'s `Platform` when `dart:ui` is absent, Flutter's
`defaultTargetPlatform` (with `debugDefaultTargetPlatformOverride`) when it is present. Do not
"simplify" that back to a bare `package:flutter/foundation.dart` import, and do not put
Flutter-only helpers below anything a tool imports.

## Setup upload - the ONE command

`tool/upload_setup.dart` uploads a setup archive (the JSON/zip archive the Backup page writes) to
the rig over the core's USB serial link, and reads the devices back. Dry run is the default:

    cd app
    dart run tool/upload_setup.dart <setup.zip> [--port <tty>] [--device <selector>] [--dry-run | --yes]

Measured on 2026-12-05 (`dart --version` 3.12.2), from `app/`, with the rig on `/dev/ttyACM0`:

    $ dart run tool/upload_setup.dart build/scratch/upload_setup/whatever_name_42.zip --dry-run --device 0.2
    ARCHIVE build/scratch/upload_setup/whatever_name_42.zip: 3 device(s)
      0.2 DAS v0.1 name="DAS v0.1" serial=CDABA26400000000000000000000 blocks=5 scripts=0 layouts=0 subs=0 sndb=0 files=0
    LINK /dev/ttyACM0 (libserialport: build/linux/x64/debug/bundle/lib/libserialport.so)
      rig:
        0.2 DAS v0.1 name="Light" serial=CDABB96400000000000000000000 caps=0x300
    PLAN
      0.2 DAS v0.1 "DAS v0.1" serial=CDABA26400000000000000000000 -> 0.2 "Light" (...)  items=7/26 to write, 0 unresolved
    DRY RUN: plan only, nothing written (pass --yes to write)
    $ echo $?
    0

Exit codes: 0 ok; 2 bad usage or bad archive; 3 no rig, or a device refused (wrong device type);
4 a write or the read-back after it failed. Nothing is written without `--yes`. It needs
`libserialport.so`: the app's Linux build leaves it in `build/linux/<arch>/debug/bundle/lib`
(`flutter build linux --debug` once if missing), and the tool loads it from there itself.

## The other tools

    dart run tool/contrast.dart                  # WCAG contrast of the theme's colour pairs
    dart run tool/plan_bench.dart [--runs N]     # restore-plan build time
    dart run tool/script_fixture.dart            # regenerate the link-call fixture pair
    dart run tool/script_literals_report.dart <device.json> [...]   # per-script cost from a setup
    dart run tool/script_literals_report.dart --diff <before> <after>
    dart run tool/storage_read.dart              # live rig: storage reads and cold start

`tool/rig_link.dart` is not a program: it is the plain-Dart serial link (framing, packet stream,
reply reassembly, `libserialport` preload) that the rig tools share.
