#!/bin/bash
# Source guard for the core factory image (`src/Bootloader/CoreBootloader.cpp`), the one part of
# the v2 bootloader work that cannot be linked on the host: it pulls ESP-IDF, NimBLE and the
# partition API. Each check names a defect that shipped, or that the owner named as a rule:
#
#   1. THE OWNER'S RULE - "The bootloader should not read any persistent flags at all." The boot
#      decision used to read an NVS attempt counter (namespace "updater", key "attempts") and park
#      a healthy device in update mode on every reset after one crashed boot. The counter is gone
#      from the read side, the write side and the main app, and the header that stored it is gone
#      with it - so neither image can bring it back by halves.
#   2. A WRITE NEVER ERASES (Docs/Services/Bootloader.md). The core's write handler used to erase
#      the chunk's 4 KB sector on first touch, tracked in a bitmap: a spec violation, and the
#      bitmap was `OTA_APP_SIZE / SECTOR_SIZE / 8` = 80 bytes for 643 sectors, so offsets at or
#      past 0x280000 indexed one byte past the array.
#   3. AN ERASE ALWAYS ERASES. The erase command skipped the flash erase when that same bitmap said
#      the sector had been erased during this pass, and still answered the page: a correction round
#      then wrote into a dirty sector and the write failed.
#   4. A FRAME THAT STOPS ARRIVING IS DROPPED, so its bytes cannot prefix the next frame.
#   5. A failed program is not acked as written (`esp_partition_write`'s result is tested), and the
#      refusal names the PAGE with bit 0 set, as the write response's contract says.
#   6. Dispatch() covers all six v2 commands - identify, read, erase, write, CRC, jump (the CRC
#      branch was once missing entirely, and its opcode was 0b1100 instead of the spec's 0b1000).
#   7. THE APP'S ENTER-BOOTLOADER REQUEST is a volatile RTC-domain handoff (owner decision
#      "option A", 2026-11-27): the factory reads AND clears it before deciding, the app publishes
#      it only after the boot partition switch succeeded, and nothing is stored (Issues.md E93 -
#      the removed updater NVS flag left CID 4 a no-op against the counter-era factory image).
#
# Run it on the pre-fix source and it FAILS every check it names:
#   git stash; bash test/native/core_bootloader_guard.sh; git stash pop
set -u

CORE=${1:-src/Bootloader/CoreBootloader.cpp}
DECIDE=${2:-src/Bootloader/BootDecision.h}
SRC_ROOT=${3:-src}
fail=0

if [ ! -f "$CORE" ] || [ ! -f "$DECIDE" ]; then
    echo "FAIL: cannot see $CORE or $DECIDE - run this from firmware/"
    exit 1
fi

# (1) no persisted boot state, in either direction, anywhere in the firmware tree.
if [ "$(grep -rc 'FailedBoots\|BootBudget' "$SRC_ROOT" 2>/dev/null | awk -F: '{ Total += $2 } END { print Total + 0 }')" != 0 ]; then
    echo "FAIL: an attempt counter / boot budget is back in $SRC_ROOT (the bootloader must read no persistent flags)"
    grep -rn 'FailedBoots\|BootBudget' "$SRC_ROOT" | sed 's/^/      /'
    fail=1
fi
if [ -f "$SRC_ROOT/Bootloader/BootBudget.h" ]; then
    echo "FAIL: $SRC_ROOT/Bootloader/BootBudget.h is back - it is the NVS store the rule retired"
    fail=1
fi
if grep -q 'nvs_get_\|nvs_set_\|nvs_open' "$CORE"; then
    echo "FAIL: $CORE reads or writes NVS - the boot decision must use this boot's own inputs only"
    grep -n 'nvs_get_\|nvs_set_\|nvs_open' "$CORE" | sed 's/^/      /'
    fail=1
fi
if grep -q '#include "nvs.h"' "$DECIDE" || grep -q 'nvs_\|Load\|Store' "$DECIDE"; then
    echo "FAIL: $DECIDE is no longer device-free (an NVS include or a Load/Store helper)"
    fail=1
fi
# ... and the three inputs are still the three the decision uses.
if ! grep -q 'bool ButtonHeld;' "$DECIDE" || ! grep -q 'bool ImagePresent;' "$DECIDE" ||
   ! grep -q 'bool ImageRolledBack;' "$DECIDE"; then
    echo "FAIL: $DECIDE lost one of the three inputs the decision is allowed (button, magic, rollback)"
    fail=1
fi

# (7) The app's enter-bootloader request (Device CID 4) crosses the reset in the RTC domain
# (owner decision "option A - the volatile handoff", 2026-11-27; Issues.md E93). Nothing may be
# stored, so the handoff is a fixed RTC register both separately linked images can name, the
# factory READS AND CLEARS it before deciding, and the app publishes it only after the boot
# partition switch succeeded. The host test (updater_boot_test.cpp) pins the decision's half; the
# wiring below cannot be linked on the host, so it is pinned on the source.
MAIN=${5:-$SRC_ROOT/Devices/Tamu_v2.0A/Main.h}
HANDOFF=$SRC_ROOT/Core/Functions/BootHandoff.h
if [ ! -f "$HANDOFF" ]; then
    echo "FAIL: $HANDOFF is missing - the enter-bootloader handoff has no home"
    fail=1
fi
if ! grep -q 'RTC_CNTL_STORE0_REG' "$HANDOFF"; then
    echo "FAIL: $HANDOFF: the handoff is no longer the RTC-domain register both images can name"
    fail=1
fi
if ! grep -q 'bool AppRequested;' "$DECIDE"; then
    echo "FAIL: $DECIDE: the app's request is not one of the decision's inputs"
    fail=1
fi
if ! grep -qE '^[^/]*if \(In\.AppRequested\)' "$DECIDE"; then
    echo "FAIL: $DECIDE: Decide no longer honours AppRequested"
    fail=1
fi
if ! grep -qE '^[^/]*WRITE_PERI_REG\(RTC_CNTL_STORE0_REG, 0u\)' "$HANDOFF"; then
    echo "FAIL: $HANDOFF: Take() no longer clears the request - one boot's request would replay forever"
    fail=1
fi
TAKE_LINE=$(grep -n 'BootHandoff::Take()' "$CORE" | head -1 | cut -d: -f1)
DECIDE_LINE=$(grep -n 'UpdaterBoot::Decide' "$CORE" | head -1 | cut -d: -f1)
if [ -z "$TAKE_LINE" ]; then
    echo "FAIL: $CORE: the boot decision no longer reads the RTC handoff (BootHandoff::Take)"
    fail=1
elif [ -z "$DECIDE_LINE" ] || [ "$TAKE_LINE" -ge "$DECIDE_LINE" ]; then
    echo "FAIL: $CORE: the handoff is read after the decision (or the decision is gone), so a request would be ignored"
    fail=1
fi
if ! grep -q 'Inputs{ButtonHeld, AppImage, AppRolledBack, AppRequested}' "$CORE"; then
    echo "FAIL: $CORE: the handoff value does not reach Decide"
    fail=1
fi
JUMP=$(sed -n '/extern "C" __attribute__((noreturn)) void DeviceEnterBootloaderJump/,/^}/p' "$MAIN")
if [ -z "$JUMP" ]; then
    echo "FAIL: $MAIN: DeviceEnterBootloaderJump was not found - this guard cannot see the enter path"
    fail=1
fi
SET_LINE=$(printf '%s\n' "$JUMP" | grep -n 'esp_ota_set_boot_partition(Factory)' | head -1 | cut -d: -f1)
REQ_LINE=$(printf '%s\n' "$JUMP" | grep -n 'BootHandoff::Request()' | head -1 | cut -d: -f1)
if [ -z "$REQ_LINE" ]; then
    echo "FAIL: $MAIN: the enter no longer publishes the app's request (BootHandoff::Request)"
    fail=1
elif [ -z "$SET_LINE" ] || [ "$REQ_LINE" -le "$SET_LINE" ]; then
    echo "FAIL: $MAIN: the request is published before the boot partition is selected - a failed select would leave it set"
    fail=1
fi
# The request is published only when the partition switch succeeded.
if ! printf '%s\n' "$JUMP" | grep -q 'if (SelectErr == ESP_OK)'; then
    echo "FAIL: $MAIN: the request is no longer gated on a successful boot-partition switch"
    fail=1
fi

# (2) the write handler only programs.
CORE_WRITE=$(sed -n '/^static void HandleWrite(/,/^}/p' "$CORE")
if [ -z "$CORE_WRITE" ]; then
    echo "FAIL: $CORE: HandleWrite was not found - this guard cannot see the write path"
    fail=1
fi
if printf '%s\n' "$CORE_WRITE" | grep -q 'esp_partition_erase_range'; then
    echo "FAIL: $CORE: a write erases again (erase is the ERASE command's job)"
    fail=1
fi
if printf '%s\n' "$CORE_WRITE" | grep -q 'Erased\['; then
    echo "FAIL: $CORE: the write path tracks erased sectors in a bitmap again"
    fail=1
fi
if grep -q 'static uint8_t Erased\[' "$CORE"; then
    echo "FAIL: $CORE: the per-pass erased-sector bitmap is back"
    fail=1
fi
# (5) a failed program must not be acked as written, and the refusal names the PAGE.
if ! printf '%s\n' "$CORE_WRITE" | grep -q 'esp_partition_write(App, Offset, Payload, Bootloader::PAYLOAD_SIZE) == ESP_OK'; then
    echo "FAIL: $CORE: the write's result is discarded again - a failed program would answer as written"
    fail=1
fi
if ! printf '%s\n' "$CORE_WRITE" | grep -qE '\| 1u\), Resp\)'; then
    echo "FAIL: $CORE: a refused chunk must answer with its PAGE and bit 0 set (the protocol's failure flag)"
    fail=1
fi

# (3) the erase handler always erases.
CORE_ERASE=$(sed -n '/^static void HandleErase(/,/^}/p' "$CORE")
if [ -z "$CORE_ERASE" ]; then
    echo "FAIL: $CORE: HandleErase was not found - this guard cannot see the erase path"
    fail=1
fi
if ! printf '%s\n' "$CORE_ERASE" | grep -q 'esp_partition_erase_range(App, Offset, SECTOR_SIZE) == ESP_OK'; then
    echo "FAIL: $CORE: an erase request no longer always erases (an erase ack must mean the sector is blank)"
    fail=1
fi
if printf '%s\n' "$CORE_ERASE" | grep -q 'SectorErased'; then
    echo "FAIL: $CORE: the erase is short-circuited by the pass's bitmap again"
    fail=1
fi
# ... and the alignment rule: never rounded, refused with the flag.
if ! printf '%s\n' "$CORE_ERASE" | grep -q '(Offset & (SECTOR_SIZE - 1u)) == 0'; then
    echo "FAIL: $CORE: the erase no longer requires a sector-aligned offset"
    fail=1
fi

# (4) the frame assembler drops a partial frame.
if ! grep -q 'FRAME_TIMEOUT_MS' "$CORE" ||
   ! grep -qE 'FrameLen != 0 && \(uint32_t\)\(NowMs\(\) - FrameStartMs\) >= FRAME_TIMEOUT_MS' "$CORE"; then
    echo "FAIL: $CORE: the frame loop has no partial-frame timeout, so a truncated frame's bytes prefix the next one"
    fail=1
fi

# (6) Dispatch() answers every v2 command, under the spec's opcodes.
CORE_DISPATCH=$(sed -n '/^static void Dispatch()/,/^}/p' "$CORE")
for NEEDLE in CMD_IDENTIFY_REQ CMD_WRITE CMD_READ_REQ CMD_ERASE_REQ CMD_CRC_REQ CMD_JUMP_REQ; do
    if ! printf '%s\n' "$CORE_DISPATCH" | grep -q "$NEEDLE"; then
        echo "FAIL: $CORE: Dispatch() has no $NEEDLE branch"
        fail=1
    fi
done
# The jump is answered BEFORE the restart, or the ack is cut off by it.
JUMP_ACK=$(printf '%s\n' "$CORE_DISPATCH" | sed -n '/CMD_JUMP_REQ/,/esp_restart/p')
if ! printf '%s\n' "$JUMP_ACK" | grep -q 'SendFrame(Resp, sizeof(Resp));' ||
   ! printf '%s\n' "$JUMP_ACK" | grep -q 'esp_restart();'; then
    echo "FAIL: $CORE: the jump must answer (SendFrame) and then restart"
    fail=1
fi

# The BLE transport's admission: an unlimited advertising window, no security manager, no bonds.
ADMISSION=${4:-src/Bootloader/UpdaterAdmission.h}
if ! grep -q 'WINDOW_MS = 0xFFFFFFFF' "$ADMISSION"; then
    echo "FAIL: $ADMISSION: the advertising window is no longer 0xFFFFFFFF"
    fail=1
fi
if grep -qE '^[^/]*ble_hs_cfg\.sm_|^[^/]*ble_store_config_init' "$CORE"; then
    echo "FAIL: $CORE: a security manager or a bond store is configured - the updater has no pairing"
    fail=1
fi
if ! grep -q 'ble_gap_adv_start(OwnAddrType, nullptr, BLE_HS_FOREVER' "$CORE"; then
    echo "FAIL: $CORE: the advertisement is no longer started for BLE_HS_FOREVER (window 0xFFFFFFFF)"
    fail=1
fi

if [ "$fail" = 0 ]; then
    echo "PASS: the core factory image reads no persistent flags, a write never erases, an erase always erases, a stalled frame is dropped, a failed program is not acked as written, Dispatch covers all six commands, and the app's enter request crosses the reset in the RTC domain only"
fi
exit "$fail"
