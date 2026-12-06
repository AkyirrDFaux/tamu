#!/usr/bin/env bash
#
# Tamu flash helper - build and upload the Tamu core, DAS and Valu v2.0 firmware.
#
#   ./upload.sh app [tamu|das|valu]        build + upload the application(s)  (default: both)
#   ./upload.sh boot [tamu|das|valu] [-y]  build + upload the bootloader(s)   (default: both)
#   ./upload.sh all [tamu|das|valu] [-y]   build + upload bootloader(s) then application(s)
#   ./upload.sh build [tamu|das|valu]      build only, no upload              (default: both)
#   ./upload.sh bin tamu [file] [off]      flash an image via esptool; the address is read from the
#                                          package manifest (a loose .bin no manifest names falls
#                                          back to 0x90000, and says so)
#   ./upload.sh bin das  [file] [off]      flash a raw .bin via minichlink  (default: app @ 0x800)
#   ./upload.sh bin valu [file] [off]      flash a raw .bin via wlink       (default: bootloader @ 0x0)
#   ./upload.sh rsbus das [core-port]      build + upload the DAS app over the RSBus, relayed by the
#                                          core (the node must be in bootloader mode)
#   ./upload.sh ports                      list the serial ports the tools would use
#   ./upload.sh help                       this text
#
# `app`/`bin` write only the application slot, so the bootloader is preserved; only `boot`
# and `all` overwrite a bootloader. `valu` builds and flashes over the WCH-Link debug probe
# (SWD) with scripts/valu_upload.py, and is never part of the implicit `both` set.
# Run `./upload.sh help` for the full list and overrides.
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
FW="$ROOT/firmware"
PIO="${PIO:-pio}"

# Refuse to build on a cache another user's HOME poisoned (see the guard header).
. "$ROOT/scripts/build_cache_guard.sh"
_cache_guarded=0
# Scanned lazily, once, on the first actual build - `help`/`ports` stay instant.
guard_firmware_cache() {
    [ "$_cache_guarded" = 1 ] && return 0
    _cache_guarded=1
    guard_cache "PlatformIO" "$FW/.pio/build"
}

# Optional port overrides. Empty = let the tool autodetect (PlatformIO for `app`/`boot`,
# minichlink/esptool for `bin`).
TAMU_PORT="${TAMU_PORT:-}"
DAS_PORT="${DAS_PORT:-}"

# Tool locations (PlatformIO's bundled copies; the CLI is used first when on PATH).
ESPTOOL_PY="${ESPTOOL_PY:-$HOME/.platformio/packages/tool-esptoolpy/esptool.py}"
MINICHLINK="${MINICHLINK:-$HOME/.platformio/packages/tool-minichlink/minichlink}"
WLINK="${WLINK:-$HOME/.platformio/packages/tool-wlink/wlink}"

# Device -> PlatformIO environment names.
TAMU_APP_ENV=Tamu_v2_0A
TAMU_BOOT_ENV=Tamu_bootloader
DAS_APP_ENV=DAS_v0_1
DAS_BOOT_ENV=DAS_bootloader
VALU_APP_ENV=Valu_v2_0
VALU_BOOT_ENV=Valu_bootloader

# Raw-image defaults. The Tamu core's address is normally READ, not defaulted: the package
# manifest (`manifest.json` -> `images[].address`) names where its image belongs, and
# scripts/load_address.py refuses an offset that disagrees with it. TAMU_APP_OFFSET is only what
# a loose .bin that no manifest names falls back to, and the output says the address was assumed.
# It is `ota_0` (firmware/partitions.csv: ota_0, app, ota_0, 0x90000, 0x283000) - NOT 0x70000,
# which is inside `factory` (0x10000..0x8D000) and took the core off the bus (Issues.md E86).
TAMU_APP_OFFSET=0x90000
DAS_APP_OFFSET=0x800      # app base; the DAS bootloader owns 0x0-0x800
VALU_BOOT_OFFSET=0x0      # bootloader at the bottom of flash (12 KB: 0x0-0x3000)
VALU_APP_OFFSET=0x3000    # app base; the Valu bootloader owns 0x0-0x3000

# Load-address resolver: the manifest first, `partitions.csv` for the partition names.
LOAD_ADDRESS="$ROOT/scripts/load_address.py"

# The Valu has no PlatformIO uploader: its images go in over the WCH-Link probe (SWD), which is
# also the only way to get the very first bootloader onto the chip.
VALU_UPLOAD="$FW/scripts/valu_upload.py"

die() { echo "error: $*" >&2; exit 1; }

# Directories a packaged image was extracted into; removed on exit, whatever the outcome.
_cleanup_dirs=()
cleanup_temp() { # <exit status to preserve>
    # An EXIT trap's status becomes the script's, so return the status we were handed -
    # never the status of the last cleanup command (bash 5.3: `${arr[@]:-}` on an empty
    # array yields one empty word, so a bare loop ended on `[ -n "" ]`, status 1).
    local status="$1" d
    if [ "${#_cleanup_dirs[@]}" -gt 0 ]; then
        for d in "${_cleanup_dirs[@]}"; do
            [ -n "$d" ] && rm -rf "$d"
        done
    fi
    return "$status"
}
trap 'cleanup_temp $?' EXIT

usage() {
    cat <<'EOF'
Tamu flash helper - build and upload the Tamu core, DAS and Valu v2.0 firmware.

Usage: ./upload.sh <command> [device] [args]

Commands:
  app   [tamu|das|valu]       Build and upload the application(s).        (default: both)
  boot  [tamu|das|valu] [-y]  Build and upload the bootloader(s).         (default: both)
  all   [tamu|das|valu] [-y]  Build and upload the bootloader(s) then the application(s).
  build [tamu|das|valu]       Build only, no upload.                      (default: both)
  bin   <tamu|das|valu> [file] [offset]
                              Flash an image. `file` defaults to the built image. For tamu the
                              load address is read from the package manifest (`file` may be the
                              .fw.zip itself), and an `offset` that disagrees with the manifest is
                              refused, not corrected. A loose .bin that no manifest names falls
                              back to the documented default (tamu app 0x90000, DAS app 0x800,
                              valu bootloader 0x0) and says the address was assumed.
  rsbus <das> [core-port]     Build the DAS app and upload it over the relay core's RSBus
                              bootloader passthrough (Docs/Services/Bootloader.md, 002x). The
                              node must already be in bootloader mode. The port defaults to
                              TAMU_PORT, else the /dev/serial/by-id Espressif link.
  ports                       List /dev/ttyACM* and /dev/ttyUSB*.
  help                        Show this help.

Devices:
  tamu   ->  Tamu_v2_0A app          / Tamu_bootloader
  das    ->  DAS_v0_1 app            / DAS_bootloader
  valu   ->  Valu_v2_0 app           / Valu_bootloader     (CH32V203G8R6)

The app commands write only the application slot (tamu ota_0, DAS 0x800), so the
bootloader is preserved; only `boot` and `all` overwrite a bootloader. `valu` is
flashed over the WCH-Link debug probe (SWD) with scripts/valu_upload.py and is never
part of the implicit `both` set - name it explicitly.

Examples:
  ./upload.sh app                 # reflash both applications
  ./upload.sh boot                # reflash both bootloaders (prompts; -y to skip)
  ./upload.sh all                 # reflash both bootloaders + both applications
  ./upload.sh all tamu            # Tamu bootloader + Tamu application
  ./upload.sh app das             # reflash just the DAS application
  ./upload.sh boot valu           # build + flash the Valu bootloader over the WCH-Link
  ./upload.sh build valu          # compile the Valu app + bootloader, no upload
  ./upload.sh bin valu out.bin 0x2000
  ./upload.sh bin das             # flash the built DAS app image
  ./upload.sh bin tamu binaries/Tamu_v2_0A-26.11.12.6.fw.zip   # 0x90000, from its manifest
  ./upload.sh bin tamu bootloader.bin 0x10000                 # factory, the row in partitions.csv

Port overrides (else autodetected):
  TAMU_PORT=/dev/ttyACM1      Tamu core USB-serial port
  DAS_PORT=/dev/ttyACM0       WCH-Link port for the DAS
  WLINK=/path/to/wlink        wlink binary for the Valu probe flash
  PIO=pio                     PlatformIO command

Typical rig: Tamu core on /dev/ttyACM1, DAS WCH-Link on /dev/ttyACM0:
  TAMU_PORT=/dev/ttyACM1 DAS_PORT=/dev/ttyACM0 ./upload.sh app
EOF
}

pio_run() { # <env> [pio args...]
    guard_firmware_cache   # clears a cache poisoned by another user's HOME, once
    local env="$1"; shift
    local port_args=()
    case "$env" in
        "$TAMU_APP_ENV" | "$TAMU_BOOT_ENV") [ -n "$TAMU_PORT" ] && port_args=(--upload-port "$TAMU_PORT") ;;
        "$VALU_APP_ENV" | "$VALU_BOOT_ENV") ;;  # flashed over SWD by valu_upload.py, no serial port
        *)                                   [ -n "$DAS_PORT" ]  && port_args=(--upload-port "$DAS_PORT") ;;
    esac
    echo "==> $env $*"
    ( cd "$FW" && "$PIO" run -e "$env" "$@" "${port_args[@]}" )
}

app_env_for()  { case "$1" in tamu) echo "$TAMU_APP_ENV" ;; das) echo "$DAS_APP_ENV" ;; valu) echo "$VALU_APP_ENV" ;; esac; }
boot_env_for() { case "$1" in tamu) echo "$TAMU_BOOT_ENV" ;; das) echo "$DAS_BOOT_ENV" ;; valu) echo "$VALU_BOOT_ENV" ;; esac; }

# Flash a Valu image over the WCH-Link probe (SWD) - the Valu's only upload path.
valu_upload() { # <image> <offset>
    local image="$1" off="$2"
    [ -f "$VALU_UPLOAD" ] || die "valu_upload.py not found at $VALU_UPLOAD"
    echo "==> wlink (valu): $image -> $off"
    python3 "$VALU_UPLOAD" "$image" "$off" --wlink "$WLINK"
}

devices() { # <tamu|das|all> -> space-separated list
    if [ "$1" = all ]; then echo "tamu das"; else echo "$1"; fi
}

confirm_flash() { # <assume-y> <dev> <what>
    [ "$1" = 1 ] && return 0
    read -r -p "Reflash $3 for '$2'? This overwrites the bootloader. [y/N] " ans
    [[ "$ans" =~ ^[Yy] ]]
}

do_upload() { # <app|boot> <tamu|das|valu|all>
    local kind="$1" dev="${2:-all}" d env
    for d in $(devices "$dev"); do
        if [ "$kind" = app ]; then env="$(app_env_for "$d")"; else env="$(boot_env_for "$d")"; fi
        [ -n "$env" ] || die "unknown device '$d' (use tamu|das|valu|all)"
        if [ "$d" = valu ]; then
            # No PlatformIO uploader: build, then flash the probe-side image with valu_upload.py.
            pio_run "$env"
            if [ "$kind" = app ]; then
                valu_upload "$FW/.pio/build/$env/firmware.bin" "$VALU_APP_OFFSET"
            else
                valu_upload "$FW/.pio/build/$env/firmware.bin" "$VALU_BOOT_OFFSET"
            fi
        else
            pio_run "$env" -t upload
        fi
    done
}

do_build() { # <tamu|das|all>
    local dev="${1:-all}" d env
    for d in $(devices "$dev"); do
        env="$(app_env_for "$d")";  [ -n "$env" ] || die "unknown device '$d'"; pio_run "$env"
        env="$(boot_env_for "$d")"; pio_run "$env"
    done
}

do_bin() { # <tamu|das> [file] [offset]
    local dev="${1:-}" file off
    [ -n "$dev" ] || die "usage: ./upload.sh bin <tamu|das> [file] [offset]"
    shift
    case "$dev" in
        tamu)
            file="${1:-$FW/.pio/build/$TAMU_APP_ENV/firmware.bin}"
            local want="${2:-}" resolved tmpdir key value load_args=()
            [ -f "$file" ] || die "no binary '$file' (build it first: ./upload.sh app tamu)"
            [ -f "$LOAD_ADDRESS" ] || die "load_address.py not found at $LOAD_ADDRESS"
            command -v python3 >/dev/null 2>&1 \
                || die "python3 is needed to read the package manifest (load_address.py)"
            # Where this image belongs, and from where: the package manifest when it names one,
            # the documented default otherwise. An offset that disagrees with the manifest is
            # refused before esptool runs - never patched to the "right" one.
            tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/tamu-upload.XXXXXX")"
            _cleanup_dirs+=("$tmpdir")
            load_args=("$file" --default "$TAMU_APP_OFFSET" --partitions "$FW/partitions.csv"
                       --extract-dir "$tmpdir")
            [ -n "$want" ] && load_args+=(--offset "$want")
            if ! resolved="$(python3 "$LOAD_ADDRESS" "${load_args[@]}")"; then
                echo "refused: nothing was written" >&2
                exit 2
            fi
            while IFS='=' read -r key value; do
                case "$key" in
                    ADDRESS) off="$value" ;;
                    IMAGE) file="$value" ;;
                esac
            done <<<"$resolved"
            [ -n "${off:-}" ] || die "no load address for $file"
            [ -f "$file" ] || die "no binary '$file' (the resolver named a file that is not there)"
            local args=(--chip esp32c3 --baud 921600)
            [ -n "$TAMU_PORT" ] && args+=(--port "$TAMU_PORT")
            args+=(write_flash "$off" "$file")
            echo "==> esptool: $file -> $off"
            if command -v esptool >/dev/null 2>&1; then
                esptool "${args[@]}"
            elif [ -f "$ESPTOOL_PY" ]; then
                python3 "$ESPTOOL_PY" "${args[@]}"
            else
                die "esptool not found (set ESPTOOL_PY)"
            fi
            ;;
        das)
            file="${1:-$FW/.pio/build/$DAS_APP_ENV/firmware.bin}"
            off="${2:-$DAS_APP_OFFSET}"
            [ -f "$file" ] || die "no binary '$file' (build it first: ./upload.sh app das)"
            [ -x "$MINICHLINK" ] || die "minichlink not found at $MINICHLINK (set MINICHLINK)"
            local args=()
            [ -n "$DAS_PORT" ] && args+=(-c "$DAS_PORT")
            args+=(-w "$file" "flash+$off" -b)
            echo "==> minichlink: $file -> flash+$off"
            "$MINICHLINK" "${args[@]}"
            ;;
        valu)
            file="${1:-$FW/.pio/build/$VALU_BOOT_ENV/firmware.bin}"
            off="${2:-$VALU_BOOT_OFFSET}"
            [ -f "$file" ] || die "no binary '$file' (build it first: ./upload.sh boot valu)"
            valu_upload "$file" "$off"
            ;;
        *)
            die "unknown device '$dev' (use tamu|das|valu)"
            ;;
    esac
}

# Upload a node's application over the relay core's RSBus bootloader passthrough
# (Docs/Services/Bootloader.md, "Core Bootloader Passthrough Commands (002x)"). The
# passthrough reaches whichever node is in bootloader mode without addressing it, so the
# node must already be in bootloader mode. Only the application travels this way: the
# bootloader is the thing doing the writing.
do_rsbus() { # [das] [core port]
    local dev="${1:-das}" port="${2:-}" env image lib candidate
    case "$dev" in
        das) ;;
        tamu) die "$dev is the relay itself: flash it over USB with ./upload.sh app tamu" ;;
        valu) die "$dev has no bus (see Docs/Devices.md): flash it over the WCH-Link with ./upload.sh app valu" ;;
        *)    die "unknown device '$dev' (rsbus uploads the DAS application)" ;;
    esac

    env="$DAS_APP_ENV"
    pio_run "$env"                       # build the image (clears a poisoned cache first)
    image="$FW/.pio/build/$env/firmware.bin"
    [ -f "$image" ] || die "no binary '$image' (the build produced nothing)"

    port="${port:-${TAMU_PORT:-}}"
    if [ -z "$port" ]; then
        # The /dev/ttyACM<N> numbering moves between sessions, so prefer the by-id link.
        for candidate in /dev/serial/by-id/*Espressif*; do
            [ -e "$candidate" ] || continue
            port="$(readlink -f "$candidate")"
            break
        done
    fi
    [ -n "$port" ] || die "name the relay core's port: ./upload.sh rsbus das /dev/ttyACM1 (or set TAMU_PORT)"

    # libserialport ships beside the Flutter debug bundle; the HIL runner resolves it the
    # same way, so the app has to have been built once (./app.sh).
    lib=""
    for candidate in "$ROOT"/app/build/linux/*/debug/bundle/lib; do
        [ -d "$candidate" ] && lib="$candidate" && break
    done
    [ -n "$lib" ] || die "no Flutter bundle lib dir yet; build the app once first (./app.sh)"

    echo "==> rsbus: $image -> the node in bootloader mode, relayed by the core on $port"
    ( cd "$ROOT/app" && \
      LD_LIBRARY_PATH="$lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      TAMU_HIL="$port" TAMU_DAS_IMAGE="$image" \
      flutter test --timeout none --concurrency=1 test/hil_bootloader_upload_test.dart ) \
        || die "rsbus upload failed (see the output above)"
}

cmd="${1:-help}"
case "$cmd" in
    help | -h | --help | "")
        usage
        ;;
    app | flash)
        do_upload app "${2:-all}"
        ;;
    boot | bootloader)
        dev=all
        assume="${ASSUME_YES:-0}"
        for a in "${@:2}"; do
            case "$a" in
                -y | --yes) assume=1 ;;
                tamu | das | valu | all) dev="$a" ;;
                *) die "unknown boot option '$a' (use tamu|das|valu|all|-y)" ;;
            esac
        done
        confirm_flash "$assume" "$dev" "bootloader(s)" || { echo "aborted"; exit 1; }
        do_upload boot "$dev"
        ;;
    all | everything)
        dev=all
        assume="${ASSUME_YES:-0}"
        for a in "${@:2}"; do
            case "$a" in
                -y | --yes) assume=1 ;;
                tamu | das | valu | all) dev="$a" ;;
                *) die "unknown all option '$a' (use tamu|das|valu|all|-y)" ;;
            esac
        done
        confirm_flash "$assume" "$dev" "bootloader(s) and application(s)" || { echo "aborted"; exit 1; }
        do_upload boot "$dev"
        do_upload app "$dev"
        ;;
    build)
        do_build "${2:-all}"
        ;;
    bin | install)
        do_bin "${@:2}"
        ;;
    rsbus)
        do_rsbus "${@:2}"
        ;;
    ports)
        shopt -s nullglob
        found=(/dev/ttyACM* /dev/ttyUSB*)
        if [ "${#found[@]}" -eq 0 ]; then
            echo "no /dev/ttyACM* or /dev/ttyUSB* found"
        else
            ls -l "${found[@]}"
        fi
        ;;
    *)
        echo "unknown command: $cmd" >&2
        echo >&2
        usage >&2
        exit 2
        ;;
esac
