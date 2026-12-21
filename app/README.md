# Tamu App

Flutter companion app for the Tamu device network.

Firmware: [`../firmware/`](../firmware/README.md)

The app speaks the App Interface protocol to the core device it is connected to,
over USB or BLE, discovers the rest of the network through the core's SN
database, and drives every service the firmware exposes: registers and dynamic
memory, storage files, scripts, subscriptions, logs, backups and firmware
updates. It keeps the network database in RAM and updates it as data arrives.
The emphasis is human-readable interpretation — plain labels for people who are
not firmware engineers, the raw values one level down for those who are.

## Target platforms

| OS      | Connection types |
| ------- | ---------------- |
| Android | BLE              |
| Linux   | BLE, USB         |
| Windows | BLE, USB         |

Per `Docs/App/General Info.md`. All three build from this tree; on Windows the
app is the stock Flutter runner and a core shows up as a COM port.

## Running

From the repo root:

    ./app.sh

It regenerates the version stamp (`scripts/gen_app_version.py`), then builds and
launches the debug Linux bundle (`flutter build linux --debug`). Android is
host-side only — `adb` is not installed on the development machine.

## Tests

    cd app
    flutter test --exclude-tags hil     # the host suites
    flutter analyze                     # must stay clean

Both are what `./test.sh` runs at the repo root, after the firmware's native
tests; it invokes them through its resolved `$FLUTTER` binary. The `hil` tag
(`app/dart_test.yaml`) marks the suites that need the physical rig; they run
through the app's own clients:

    bash test/run_hil_tests.sh

`test/README.md` at the repo root covers the categories, the port discovery and
the logs.

## Windows notes

    cd app
    flutter build windows --release

The build needs Visual Studio Build Tools with the "Desktop development with
C++" workload, and Developer Mode (Flutter creates plugin symlinks). The
artifact is the whole `build/windows/x64/runner/Release` folder - `tamuapp.exe`
plus its DLLs and `data/` - not a single file. USB links go through the COM port
the core enumerates on; only one process can hold it, so close a running
`tamuapp.exe` before testing the port another way.

## Layout

    lib/main.dart     App entry and shell (drawer on phones, rail on desktop)
    lib/core/         Protocol, transports, connection, device DB, service clients,
                      backup, scripts, settings
    lib/ui/           One file per documented page, plus shared pickers and widgets
    test/             Host suites; test/hil/ the rig suites
    tool/             Developer helpers (fixtures, contrast, rig link, bench,
                      setup upload)

`lib/core/` holds the protocol, the state and the service clients; `lib/ui/`
holds the widgets.

## Android notes

- BLE only, with runtime permissions requested on the first scan. Settings
  persist to `settings.json` in the app's private temp/cache directory on
  Android and in `~/.config/tamuapp/` on desktop.
- The Android build uses Gradle 9.5.0, AGP 9.3.1 and Kotlin 2.4.20 (Flutter
  3.50.3's toolchain) and is verified with JDK 21
  (`JAVA_HOME=/usr/lib/jvm/java-21-openjdk`); newer JDKs are untested.
- `flutter_libserialport` 0.6.0's Android module is built through the shim in
  `android/flutter_libserialport_shim/`: upstream's Gradle script predates
  Gradle 9 / AGP 9 (`jcenter()`, AGP 8.7.0, removed DSL blocks).
- Beta builds carry the application id `tamu.app.beta`
  (`applicationIdSuffix = ".beta"` in `android/app/build.gradle.kts`) so they
  install alongside a release build; debug and release share `tamu.app`, so
  installing one replaces the other.
- Runtime BLE permissions come from `permission_handler` `^13.0.2`
  (`pubspec.yaml`), resolved to 13.1.1 in `pubspec.lock`.
