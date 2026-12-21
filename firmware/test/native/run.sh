#!/bin/bash
# Builds and runs the host-side firmware tests. Everything here is device-free, so it runs
# without hardware - which is how the numeric core, the offset tables and the OPTIMIZE_SPEED
# variants are kept honest.
#
#   numeric_test.cpp  Number.h + Vector/Matrix/Colour, in the three shapes the targets select
#   stride_test.cpp   the script VM's prefix-sum symbol offsets (Core/Functions/StrideOffsets.h)
#   script_test.cpp   the script file header, Service opcode set (Core/Services/ScriptDefs.h),
#                     the custom log's 32-bit code and Power's domain/fast paths
#                     (Core/Services/ScriptPow.h)
#   crc_test.cpp      Crc8 (Core/Functions/Packet.h), both OPTIMIZE_SPEED shapes
#   value_update_test.cpp  a 0-length value write is refused at the dynamic block
#                     (Core/Functions/MemoryBlocks.h), so the target keeps its value - except a
#                     zero-length write of a dictionary type, which CREATES the field's key-0 marker
#                     row (ValueMarkerCreatable, Core/Functions/MemoryTypes.h) so an appended render
#                     part can be classified
#   register_read_test.cpp  a row with no bytes is unreadable - a read of it fails the access
#                     (REGISTER), it is not an empty value whose type then complains (the read-side
#                     ValueReadable, Core/Functions/MemoryTypes.h)
#   vysi_display_test.cpp  the real Vysi1Draw.h: a display draws the render buffer field 2 names,
#                     through the layout's LED table, and a canvas of the wrong size is refused by
#                     name rather than scaled
#   lease_test.cpp    the requester row's lifetime and install/keepalive cadence (Core/Services/
#                     SubscriptionsLease.h): rows are never dropped on time, an unanswered install
#                     retries at SUB_RETRY_MS, capped at 5, then the keepalive, and an answer
#                     resets the counter; the once-per-episode give-up line and its exact text -
#                     plus a source guard that the only removal of a row is the explicit-cancel
#                     branch of RequesterSet
#   meas_transform_test.cpp  the Raw Resistance unit transform over the whole usable ADC window
#                     (Core/Devices/MeasuringResistance.h), in both Number shapes
#   wifi_settings_test.cpp  the WiFi Settings block's entry table (types/offsets/flags/triggers), the
#                     write-only password (a read answers empty, never the stored text) and the
#                     configuration-only State rule; plus System field 8 as an interface BIT FIELD
#                     (Core/Types/Enums.h AppActiveBits)
#   netid_test.cpp    the core's net-ID rule (Core/Functions/NetId.h): a write ARMS the move and
#                     keeps the old identity until its reply is out (a reply from the new address
#                     cannot be matched by the client that addressed the old one), then moves the
#                     live net and the core's NetID.1 address together, 0/0x3F are refused, and the
#                     value the save paths mirror equals the one stored - so a Save All cannot
#                     revert it
#   reset_trace_test.cpp  the core's boot record (Core/Functions/ResetTrace.h): a cold or corrupted
#                     RTC record is not believed, one boot shifts the previous boot's reason and
#                     breadcrumb into the Prev* fields, the recovery's own restart reads as
#                     (sw, rx-restart) and a boot that was in its loop does not, and the printed
#                     line fits the text ring's 88-byte slot (68 at worst)
#   rx_latch_test.cpp the receive recovery's self-restart count (Core/Functions/RxLatch.h): a boot
#                     whose predecessor never WROTE a count adopts 0, not the word that was in RTC
#                     memory (the rig printed 2507158452); a real restart counts 1, then 2 across
#                     boots, adoption does not consume the record, and a count written without its
#                     marker is not believed
#
# The numeric core is built in three shapes: the core (64-bit) and the DAS (32-bit, no
# Vector/Matrix) are the real targets; the third - 32-bit *with* Vector/Matrix - is a
# supported combination that neither target selects, so without it the isqrt32/FixedMul32
# path through sqrt() is never even compiled.
#
# OPTIMIZE_SPEED (TODO A9) selects the speed variants where a site has two shapes; the size
# variant is the default and the core defines it. The flag must not change any result, so the
# tests are built and run both ways and each must pass against the same assertions.
set -e

cd "$(dirname "$0")/../.."   # firmware/
ROOT="$PWD"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

CXX="${CXX:-g++}"
# TAMU_INT32_IS_INT: on the host int32_t is int, so Number's extra `int` constructor would be
# a redefinition. The embedded toolchains (where int32_t is long) do not define it.
FLAGS=(-std=c++17 -O1 -Wall -Wextra -Werror -DTAMU_INT32_IS_INT -I"$ROOT/src")

fail=0

# $1 name, $2 source, then the config flags. Built once per OPTIMIZE_SPEED state.
build_run() {
    local name="$1" src="$2"; shift 2
    if "$CXX" "${FLAGS[@]}" "$@" "$ROOT/test/native/$src" -o "$OUT/$name"; then
        "$OUT/$name" || fail=1
    else
        fail=1
    fi
}

for SPEED in "-DOPTIMIZE_SPEED" ""; do
    label="size variant"
    [ -n "$SPEED" ] && label="speed variant (-DOPTIMIZE_SPEED)"

    echo "### native numeric tests: core build (64-bit, Vector/Matrix), $label"
    build_run "numeric_core_${SPEED:+speed}" "numeric_test.cpp" $SPEED
    echo

    echo "### native numeric tests: 32-bit build (NUMBER_ONLY_32BIT, Vector/Matrix), $label"
    build_run "numeric_32_${SPEED:+speed}" "numeric_test.cpp" -DNUMBER_ONLY_32BIT $SPEED
    echo

    echo "### native numeric tests: DAS build (NUMBER_ONLY_32BIT + SCALAR_ONLY), $label"
    build_run "numeric_das_${SPEED:+speed}" "numeric_test.cpp" -DNUMBER_ONLY_32BIT -DSCALAR_ONLY $SPEED
    echo

    echo "### native crc8 tests (wire checksum), $label"
    build_run "crc_${SPEED:+speed}" "crc_test.cpp" $SPEED
    echo

    # t_4c9c5fa8: bytes taken off the UART while a transmit waits for the line are kept for the
    # assembler (BusRxKeepRing), not drained away. Built in both Crc8 shapes because the assembler
    # validates with it.
    echo "### native RX-keep tests (a reply kept across a transmit), $label"
    build_run "rxkeep_${SPEED:+speed}" "bus_rx_keep_test.cpp" $SPEED
    echo
done

# t_6cc872fe: the Acc & Gyr attitude estimator (Blocks/AccGyrAttitude.h) - the error-state Kalman
# filter behind block field 7 "Orientation". It is fixed point and header-only, so the host runs
# the real code, and every number the card asks for is measured against an independent
# double-precision truth model: a ten-minute rest with a 0.5 deg/s bias (tilt error, converged
# bias, yaw drift), a 45 degree step about each axis at 100 deg/s (settling, overshoot), a
# sustained 100 deg/s rotation (tilt error), agreement with the accelerometer's own tilt, and the
# full-scale case (16 g, 2000 dps) where nothing may saturate or wrap.
echo "### native attitude-estimator tests (rest+bias, 45 deg steps, sustained rotation, full scale)"
build_run "attitude" "accgyr_attitude_test.cpp"
echo

# t_6cc872fe, structural half. The estimator must stay fixed point (the card is explicit: there is
# no float in firmware/src), field 7 must stay read-only at offset 24 and be a 4-element vector
# (the app decodes DataType::Vector generically, so a 4-element one needs no app change), and the
# header must stay inside #ifndef SCALAR_ONLY: Vector is compiled out on the DAS, so an estimator
# that leaked out of that guard would break the DAS build.
echo "### source guard: orientation is read-only at offset 24, and the estimator is fixed point"
ATT_SRC="src/Blocks/AccGyrAttitude.h"
ATT_BLOCK="src/Blocks/AccGyr.h"
att_fail=0
if sed 's|//.*||' "$ATT_SRC" | grep -qE '\b(float|double)\b'; then
    echo "FAIL $ATT_SRC: the estimator must be fixed point only - it names a floating type"
    att_fail=1
fi
if [ "$(grep -c 'MakeFieldKey(7, 0), 24, {Vector<4>::TypeCode(), sizeof(Vector<4>), ValueReadOnly}' "$ATT_BLOCK")" != 1 ]; then
    echo "FAIL $ATT_BLOCK: field 7 must be one read-only Vector<4> row at offset 24"
    att_fail=1
fi
if [ "$(grep -c 'static_assert(offsetof(AccGyrVolatile, Orientation) == 24' "$ATT_BLOCK")" != 1 ]; then
    echo "FAIL $ATT_BLOCK: the Orientation offset is no longer locked at 24"
    att_fail=1
fi
if [ "$(grep -c '^#ifndef SCALAR_ONLY' "$ATT_SRC")" != 1 ] ||
   [ "$(grep -c '^#endif // SCALAR_ONLY' "$ATT_SRC")" != 1 ]; then
    echo "FAIL $ATT_SRC: the estimator must be compiled out on SCALAR_ONLY targets (DAS)"
    att_fail=1
fi
# The two fields it must NOT disturb: 5 and 6 keep their offsets and their EMA behaviour.
if [ "$(grep -c 'MakeFieldKey(5, 0), 0, {Vector<3>::TypeCode(), sizeof(Vector<3>), ValueReadOnly}' "$ATT_BLOCK")" != 1 ] ||
   [ "$(grep -c 'MakeFieldKey(6, 0), 12, {Vector<3>::TypeCode(), sizeof(Vector<3>), ValueReadOnly}' "$ATT_BLOCK")" != 1 ]; then
    echo "FAIL $ATT_BLOCK: fields 5/6 moved - the existing consumers read them at 0 and 12"
    att_fail=1
fi
[ $att_fail = 0 ] && echo "PASS: orientation is one read-only Vector<4> at offset 24, fields 5/6 are untouched, and the estimator is fixed point behind SCALAR_ONLY"
fail=$((fail + att_fail))
echo

# t_763b4cde / t_d7802076: retransmission is why a duplicated Save All filled a node's file table.
# The guard (Core/Functions/BusRepeat.h) and the address-phase backoff (Bus.h RS485BackoffMs) are
# host-clean, so the real code is driven here: which CIDs are guarded, that a repeat inside the
# window answers from the record while anything else is a new transaction, and that two nodes whose
# addresses differ draw different delays while they are still in phase (the lockstep case).
echo "### native bus-retransmission tests (repeat guard + backoff decorrelation)"
build_run "busrepeat" "bus_repeat_test.cpp"
# t_e707d153 (E80): the backoff's guarantee is an XOR difference, and the class it cannot separate
# is named in the source and asserted in the test. Two regressions are pinned: the false claim that
# "the low 5 bits" separate (0.3 and 0.34 differ there and collide), and a silent skip of the
# kernel pair in the test (which is how the class used to be hidden).
E80_BACKOFF="src/Core/Functions/Bus.h"
E80_TEST="test/native/bus_repeat_test.cpp"
e80_fail=0
if ! grep -q 'XOR difference is 1..32' "$E80_BACKOFF" ||
   ! grep -q 'CANNOT tell apart' "$E80_BACKOFF"; then
    echo "FAIL $E80_BACKOFF: the backoff must state what it separates (XOR difference 1..32) and name the class it cannot (the fold's kernel)"
    e80_fail=1
fi
if [ "$(grep -c 'CHECK(!NewSeparates(1, 32));' "$E80_TEST")" != 1 ] ||
   [ "$(grep -c 'CHECK(!NewSeparates(3, 34));' "$E80_TEST")" != 1 ] ||
   grep -q 'if (B == 32)' "$E80_TEST"; then
    echo "FAIL $E80_TEST: the kernel pair must be asserted, not skipped (E80's class: 1/32 and 3/34 collide)"
    e80_fail=1
fi
# t_cafa3e7b (E80): the class is NOT separable, and the four dimensions the card names are answered
# in the source and MEASURED in the test (TestBackoffClassNotSeparable): address range (a 32-slot map
# for a net's 1024 device numbers - the pigeonhole, so a class is unavoidable), node role (it splits
# the core/node member and leaves the node/node members locked), register type and transaction
# metadata (the other contender's frame is not readable, and two contenders sending the same kind
# carry equal terms). Pinned so neither the statement nor the measurement can be dropped.
if ! grep -q 'ADDRESS RANGE' "$E80_BACKOFF" || ! grep -q 'NODE ROLE' "$E80_BACKOFF" ||
   ! grep -q 'REGISTER TYPE' "$E80_BACKOFF" || ! grep -q 'TRANSACTION METADATA' "$E80_BACKOFF"; then
    echo "FAIL $E80_BACKOFF: the backoff must answer all four dimensions the E80 card names (address range / register type / node role / transaction metadata)"
    e80_fail=1
fi
if [ "$(grep -c 'TestBackoffClassNotSeparable' "$E80_TEST")" -lt 2 ] ||
   [ "$(grep -c 'TestBackoffClassNotSeparable();' "$E80_TEST")" != 1 ]; then
    echo "FAIL $E80_TEST: TestBackoffClassNotSeparable must exist and be called from main (the class, the role split and its reachability are measurements, not a paragraph)"
    e80_fail=1
fi
if [ "$e80_fail" = 0 ]; then
    echo "PASS: the backoff states its XOR-difference guarantee and the kernel class it cannot separate, asserts that class instead of skipping it, and answers every dimension the E80 card names (class, role split, reachability measured)"
fi
if [ "$e80_fail" != 0 ]; then fail=$((fail + 1)); fi
echo

# t_45490cbe: a bus send runs on the main task that also pumps the app link, so the card asks two
# questions about the transmit stint - how long a send may block it, and how long the link may go
# UNSERVED inside a send. Both are measured here off the device's real waits (Bus.h
# RS485WaitForSilence / RS485WaitTicking / RS485SleepTicking) with a virtual clock: the longest
# unserved stretch of any line shape is the two back-to-back echo windows plus one tx-done poll
# (22 ms, inside the card's 50 ms), the worst send is 373 ms (the deadline plus one attempt's
# non-wait work), and every wait ticks the link at its slice. RED: .pio/probe/txstint_red.sh - the
# pre-fix constants are refused by Bus.h's static_assert, and a backoff that sleeps in one block
# fails 8 checks.
echo "### native transmit-stint tests (the send is bounded, and the app link is served inside it)"
build_run "txstint" "tx_stint_test.cpp"
echo

# t_f14c6aa5: the TX drain's two timeouts. The console line the rig kept reading (`uhci ...
# flush timeout`) is the IDF driver's own wait expiring - and the core was handing that wait
# RS485_TX_DONE_SLICE_MS through pdMS_TO_TICKS, which FLOORS: 2 ms at 100 Hz is ZERO ticks, so the
# wait was a poll and the message meant "the completion has not landed yet". The test measures the
# rounding both ways (old floor = 0 ticks, new = one tick), then drives the real drain
# (Bus.h RS485TxDrainWait) over a model driver/clock/ring: a healthy frame logs nothing with the
# new slice and one line per poll-round with the old one, a stalled driver is counted and bounded,
# a wedged FIFO is the CALLER giving up (no flush timeout at all), the ring depth separates one
# stall from two, a full ring refuses the submit, and the deadline survives the clock wrapping.
# RED: .pio/probe/txflush_red.sh - the old floor expression and a drain that counts only its final
# give-up fail these checks.
echo "### native TX-drain tests (flush timeout vs caller gave up, ring depth, tick rounding)"
build_run "txflush" "tx_flush_test.cpp"
echo

# The device half, structurally - the test above can only run what Bus.h holds:
#   * the wait must be handed the TICK-ROUNDED figure, never the raw slice (that is the defect);
#   * both phases must go through the one host-tested drain, and it must still tick the app link;
#   * the ring mirror must move with the submit and the flush;
#   * the three counters must be defined once and printed on the BUSGATE dump;
#   * Bus.h's tick constant must be pinned to the kernel's, or the rounding is a guess.
echo "### source guard: the tx-done wait is a whole tick and the drain's counters are printed"
TX_RSBUS="$ROOT/src/Devices/Tamu_v2.0A/RSBus.h"
TX_BUS="$ROOT/src/Core/Functions/Bus.h"
TX_IFACE="$ROOT/src/Core/Functions/AppInterface.h"
tx_fail=0
TXWAIT=$(sed -n '/^static bool RS485TxWaitWireEmpty(uint32_t TimeoutMs)$/,/^}$/p' "$TX_RSBUS")
if [ -z "$TXWAIT" ]; then
    echo "FAIL $TX_RSBUS: RS485TxWaitWireEmpty was not found - this guard cannot see the drain"
    tx_fail=1
fi
if ! printf '%s\n' "$TXWAIT" | grep -q 'RS485_TX_DONE_WAIT_MS'; then
    echo "FAIL $TX_RSBUS: the drain must hand the driver RS485_TX_DONE_WAIT_MS (a whole tick), not the raw slice"
    tx_fail=1
fi
if printf '%s\n' "$TXWAIT" | grep -q 'RS485_TX_DONE_SLICE_MS'; then
    echo "FAIL $TX_RSBUS: the raw RS485_TX_DONE_SLICE_MS is back in the driver call - pdMS_TO_TICKS(2) is 0 ticks at 100 Hz"
    tx_fail=1
fi
if ! printf '%s\n' "$TXWAIT" | grep -q 'RS485TxDrainWait(' ||
   ! printf '%s\n' "$TXWAIT" | grep -q 'RS485AppLinkTick()'; then
    echo "FAIL $TX_RSBUS: the drain must run through Bus.h RS485TxDrainWait and still tick the app link"
    tx_fail=1
fi
if ! printf '%s\n' "$TXWAIT" | grep -q 'RS485TxFlushTimeouts = RS485TxFlushTimeouts + Drain.Timeouts;'; then
    echo "FAIL $TX_RSBUS: the drain's flush timeouts must be accumulated from the drain's own count"
    tx_fail=1
fi
for NEEDLE in 'uint32_t RS485TxFlushTimeouts = 0;' 'uint32_t RS485TxFlushDepthMax = 0;' \
              'uint32_t RS485TxStalls = 0;' 'static_assert(RS485_TICK_HZ == CONFIG_FREERTOS_HZ,' \
              'RS485TxRingDepth += 1;' 'RS485TxRingDepth -= 1;'; do
    if [ "$(grep -cF "$NEEDLE" "$TX_RSBUS")" != 1 ]; then
        echo "FAIL $TX_RSBUS: expected exactly one '$NEEDLE'"
        tx_fail=1
    fi
done
if [ "$(grep -c 'constexpr uint32_t RS485TxDoneWaitMs(' "$TX_BUS")" != 1 ] ||
   [ "$(grep -c 'define RS485_TX_DONE_WAIT_MS RS485TxDoneWaitMs' "$TX_BUS")" != 1 ]; then
    echo "FAIL $TX_BUS: the slice -> tick rounding and the wait it defines must exist exactly once"
    tx_fail=1
fi
if ! grep -q 'bus txdrain flush=%lu flushdepth=%lu stalls=%lu' "$TX_IFACE" ||
   ! grep -q 'extern uint32_t RS485TxFlushTimeouts;' "$TX_IFACE" ||
   ! grep -q 'extern uint32_t RS485TxFlushDepthMax;' "$TX_IFACE" ||
   ! grep -q 'extern uint32_t RS485TxStalls;' "$TX_IFACE"; then
    echo "FAIL $TX_IFACE: the BUSGATE dump must print flush/flushdepth/stalls and declare all three"
    tx_fail=1
fi
if [ $tx_fail = 0 ]; then
    echo "PASS: the tx-done wait is one RTOS tick, the drain is the host-tested template, and flush/depth/stalls are on the BUSGATE dump"
fi
fail=$((fail + tx_fail))
echo

# t_8dead2f1: the same guard, but exercised through a RECEIVING SERVICE - the real
# StorageService::Handle over the real StorageBlockFS on a fake 512 B NOR flash in the DAS geometry -
# so "the request executed once" is measured on the store (the file table's append position: the
# first slot whose offset is 0xFFFFFFFF), which is exactly what a duplicated file-table command
# spends. GREEN: a repeat appends nothing and is answered with the original reply, while the same
# bytes under a new TRID append +1 (so the second frame was not merely dropped). The RED run
# (.pio/probe/red_repeat_path.py) fails those assertions with the ledger switched off.
echo "### native retransmission dedupe through the storage service (a repeat appends nothing)"
build_run "storagerepeat" "storage_repeat_test.cpp" -DBOARD_DAS_v0_1 -DSTORAGE_FLASH_SIZE=512 -DSTORAGE_BLOCK_SIZE=64 -DMEMORY_BACKUP_CAP=128
echo

# t_4597c319: the rig's size query (Storage CID 5, the reply's fragment count/content length IS the
# size) answered "cannot size the file (no reply (tag 0xF003))" - nothing came back, so the caller
# could only time out. The real StorageService::Handle runs here over the real StorageBlockFS on the
# DAS's 512 B fake flash, and pins the contract: a known file sizes (one fragment echoing CMD/TRID),
# an UNKNOWN name answers FLAG_FAIL with no payload under the same tag (the shape the app reads as
# "no such file"), and a request too short to carry a name is REFUSED in that same shape instead of
# being dropped in silence. The same gate must use each command's OWN wire form: a Create/Resize
# declaring 8-11 B, or a Rename declaring 8-15 B, used to pass an 8-byte threshold and the handler
# read the size/new name from bytes past the declared payload - so section D pins those bands as
# refused with the whole flash image byte-identical, and a full-length Rename still executed.
# RED: against the pre-gate header the four unparsable requests answer 0 replies each (8 failed
# checks) - that is the silence; against the 8-byte gate the truncated multi-field frames answer
# SUCCESS and mutate the store.
echo "### native storage size-query tests (a known, an absent and an unreadable name all answer)"
build_run "storagesize" "storage_size_query_test.cpp" -DBOARD_DAS_v0_1 -DSTORAGE_FLASH_SIZE=512 -DSTORAGE_BLOCK_SIZE=64 -DMEMORY_BACKUP_CAP=128
echo

# t_faedbd60: a read is a RANGE and a write fragment may be RE-SENT. The real StorageService::Handle
# runs over the real StorageBlockFS on a fake 8192 B store (256 B pages - big enough for the card's
# 4639 B body, which is 73 fragments of 64 content bytes), in BOTH shapes the tree builds:
#   * the app target's resumable cursor (-DUSE_APP_INTERFACE, driven by StreamTick as
#     AppInterface::Pump drives it): a read from byte 2560 answers fragments 40..72 only, numbered in
#     the file's own numbering with START on 40, and the bytes from the two attempts concatenate to
#     the file - the hole is healed by 33 fragments where a whole re-read moves 73. A range at or
#     past the end is refused; an unaligned offset is served from the fragment containing it.
#   * the bus-only node's single-dispatch stream: NO range form (the DAS has 8 B of code space left
#     before .fixed_data at 0x3E00 and the whole store is 320 B of data), so a range request is
#     answered with the whole file from fragment 0 - the fallback an older firmware gives, which the
#     requester detects from the first fragment's index.
# Both builds also pin the write half: a fragment the sender re-sends (its ack was lost) is acked
# AGAIN and not written twice (a second write would move the offset and corrupt every later
# fragment), while a fragment that SKIPS one is refused.
echo "### native storage resume tests: a read starts where it is told, and a re-sent write fragment is acked"
build_run "storageresumeapp" "storage_read_resume_test.cpp" -DUSE_APP_INTERFACE -DSTORAGE_FLASH_SIZE=8192 -DSTORAGE_BLOCK_SIZE=256
build_run "storageresumenode" "storage_read_resume_test.cpp" -DSTORAGE_FLASH_SIZE=8192 -DSTORAGE_BLOCK_SIZE=256
echo

# The dispatcher half is device-layer (it pulls every service) and cannot be linked on the host, so
# the wiring is pinned on the source: a repeat must be ANSWERED from the record and must SKIP the
# service switch, the outcome must be recorded where the reply is built, and no retry site may still
# draw its backoff from the lockstep expression.
echo "### source guard: a retransmission is answered, never executed twice"
REPEAT_FAIL=0
REGISTER_SRC="src/Core/Services/RegisterDispatch.h"
STORAGE_SRC="src/Core/Services/Storage.h"
REPLY_SRC="src/Core/Functions/MemoryBackup.h"
# The two services that own the guarded CIDs must ask the guard BEFORE executing, answer from the
# record, and not fall through to the handler.
for SVC in "$REGISTER_SRC" "$STORAGE_SRC"; do
    if ! grep -q 'BusRepeatGuarded(Frame.Cmd) && BusRepeatHit(Frame, (uint16_t)TimeFromBoot())' "$SVC"; then
        echo "FAIL $SVC: a repeat is no longer consulted before the command executes"
        REPEAT_FAIL=1
    fi
    if ! grep -q 'SendResponse(Frame, nullptr, 0, BusRepeatStatus())' "$SVC"; then
        echo "FAIL $SVC: a repeat must be ANSWERED from the record, or the requester times out"
        REPEAT_FAIL=1
    fi
    if ! grep -A 6 'BusRepeatHit(Frame, (uint16_t)TimeFromBoot())' "$SVC" | grep -q 'return true;'; then
        echo "FAIL $SVC: the replay must return, or the command executes anyway"
        REPEAT_FAIL=1
    fi
done
if ! grep -q 'BusRepeatNote(Frame, Status, Len' "$REPLY_SRC"; then
    echo "FAIL $REPLY_SRC: SendResponse no longer records the outcome a repeat is answered from"
    REPEAT_FAIL=1
fi
# No retry site may still draw its backoff from the lockstep low-nibble expression. The pattern is
# anchored to lines that do not start a comment, so the headers may keep explaining the old bug.
for RSBUS in src/Devices/Tamu_v2.0A/RSBus.h src/Devices/DAS_v0.1/RSBus.h; do
    if grep -qE '^[^/]*RawRand\(\) *% *16' "$RSBUS"; then
        echo "FAIL $RSBUS: the lockstep low-nibble backoff is back"
        REPEAT_FAIL=1
    fi
done
# Every retry site uses the shared helper: Tamu 4 (packet retry, raw bootloader retry, and each
# path's receive-arm refusal - an unarmed transaction is an attempt that must not key the driver),
# DAS 1.
if [ "$(grep -c 'RS485BackoffMs(' src/Devices/Tamu_v2.0A/RSBus.h)" != 4 ] ||
   [ "$(grep -c 'RS485BackoffMs(' src/Devices/DAS_v0.1/RSBus.h)" != 1 ]; then
    echo "FAIL: every retry site must use RS485BackoffMs (Tamu 4: 2 retries + 2 arm refusals, DAS 1)"
    REPEAT_FAIL=1
fi
# t_d7802076: the helper's address term must FOLD the whole short address. A group read from the low
# address bits only (`(Addr * 5 + Attempt) & 7`, which shipped in 52c07aa) is a lockstep of period 8 -
# nodes 1 and 9, 0.2 and 0.10, every pair 8 apart, drew the identical delay for ever.
BACKOFF_SRC="src/Core/Functions/Bus.h"
if ! grep -q 'Addr >> 5' "$BACKOFF_SRC" || ! grep -q 'Addr >> 10' "$BACKOFF_SRC"; then
    echo "FAIL $BACKOFF_SRC: the backoff no longer folds the whole short address"
    REPEAT_FAIL=1
fi
if grep -qE 'Addr \* 5u? *\+ *\(uint32_t\)Attempt' "$BACKOFF_SRC"; then
    echo "FAIL $BACKOFF_SRC: the mod-8 group backoff is back"
    REPEAT_FAIL=1
fi
if [ "$REPEAT_FAIL" = 0 ]; then
    echo "PASS: both services answer a repeat from the record, SendResponse records it, and no retry site keeps the lockstep draw"
fi
if [ "$REPEAT_FAIL" != 0 ]; then fail=$((fail + 1)); fi
echo

echo "### native alignment tests (PacketFrame alignment + unaligned buffer access)"
build_run "align" "align_test.cpp"
echo

# The panel's LED count is the layout file's: 86-index and 87-index layouts must load on the SAME
# binary (the count is the highest index + 1, and the per-panel send follows it), a 16x16 panel must
# need no firmware change, and only ONE firmware constant - the ceiling - can refuse a layout.
echo "### native Vysi layout-file tests (86/87/256/4096-pixel layouts in one binary; over-ceiling is named)"
build_run "vysilayout" "vysi1_layout_test.cpp"
# The test models the panel ceiling and the cell ceiling as its own constants because Vysi1Layout.h
# pulls the register bus and cannot be linked on the host. Keep the modelled figures equal to the
# header's (both are Vysi1Display::MaxLeds).
if ! grep -q 'static const uint32_t MaxLeds = 4096;' src/Blocks/Vysi1Layout.h; then
    echo "FAIL src/Blocks/Vysi1Layout.h: MaxLeds is no longer 4096 - update Capacity/MaxEntries in test/native/vysi1_layout_test.cpp"
    fail=$((fail + 1))
fi
echo

# t_10273fcc, structural half: NO layout is pre-loaded. Each panel's map is the FILE its "Layout
# File Name" register names - loaded at boot (after the persistent recall, which restores the field
# but does not re-run its write trigger) and on every write of that register. The board's Main.h
# cannot be linked on the host (it pulls the ESP-IDF, the app link and the whole static memory), so
# the invariant is asserted on the source:
#   - the display starts with NO map, the only writer of a map is LoadLayoutFromStorage (fed by a
#     file) through InstallMap's commit step, and ClearLayout writes "no LED" only - no built-in
#     table is ever installed;
#   - the compiled-in table is referenced only outside the class (PreloadVysiLayout writes it into
#     STORAGE as LAY_1 on a Valu; MaxBuiltinLayoutIndex checks it at compile time), never by a
#     member that could install it;
#   - the boot load runs once per panel, after LoadAllBackups() and before the first Render;
#   - a refusal (blank name, missing/bad file, a cell over the ceiling, no heap) clears the map, so
#     the panel renders nothing.
echo "### source guard: no layout is pre-loaded - each panel's map is the file its register names"
VYSI_MAIN_SRC="src/Devices/Tamu_v2.0A/Main.h"
VYSI_LAYOUT_SRC="src/Blocks/Vysi1Layout.h"
VYSI_DRAW_SRC="src/Blocks/Vysi1Draw.h"
vysi_fail=0

if grep -q 'LoadDefaultLayout' "$VYSI_LAYOUT_SRC"; then
    echo "FAIL $VYSI_LAYOUT_SRC: a compiled-in layout install path is back (LoadDefaultLayout)"
    vysi_fail=1
fi

# The class body (the only code that can touch a display's map) must not name the built-in table.
class_start=$(grep -n '^class Vysi1Display' "$VYSI_LAYOUT_SRC" | cut -d: -f1)
class_end=$(awk -v s="$class_start" 'NR > s && /^};/ {print NR; exit}' "$VYSI_LAYOUT_SRC")
if [ -z "$class_start" ] || [ -z "$class_end" ]; then
    echo "FAIL $VYSI_LAYOUT_SRC: could not delimit class Vysi1Display"
    vysi_fail=1
else
    inside=$(grep -n 'LayoutVysiv1_0' "$VYSI_LAYOUT_SRC" | cut -d: -f1 |
             awk -v s="$class_start" -v e="$class_end" '$1 > s && $1 < e')
    if [ -n "$inside" ]; then
        echo "FAIL $VYSI_LAYOUT_SRC: the built-in table is used inside the display class (line(s) $(echo $inside)) -"
        echo "      a member could install it on a panel; only PreloadVysiLayout (a storage write) may read it"
        vysi_fail=1
    fi
fi

# The map cells are written in exactly ONE place - InstallMap's copy - and every caller of it is fed
# by data that was already validated: the loader parses the file's header, reads the cells and hands
# them over (InstallMap checks each index against the ceiling), and a member must never write a cell
# on its own authority (`Layout[i] = ...` must not come back). ClearLayout writes no cells at all any
# more - it frees the block.
if [ "$(grep -c 'memcpy(A.Layout, Cells' "$VYSI_LAYOUT_SRC")" != 1 ] ||
   [ "$(grep -c 'InstallMap(Cells, Entries, Hdr\[0\]' "$VYSI_LAYOUT_SRC")" != 1 ] ||
   grep -qE '^ +Layout\[[^]]*\] = ' "$VYSI_LAYOUT_SRC" ||
   grep -qE '^ +[A-Za-z_]+\.Layout\[[^]]*\] = ' "$VYSI_LAYOUT_SRC"; then
    echo "FAIL $VYSI_LAYOUT_SRC: the map must only be written by InstallMap's commit of a ceiling-checked table"
    echo "      (fed by LoadLayoutFromStorage's file cells) - found no such writer, or an authority-less cell write"
    vysi_fail=1
fi

# The live arrays change in ONE place (Adopt), reached from ClearLayout (which frees them and installs
# nothing) and AdoptLayout (which InstallMap ends in, the loader's own commit step). One allocation
# site for the whole block, in MakeArrays, and NONE in the draw path: Render() must never allocate.
if [ "$(grep -c '^        if (Buffer)$' "$VYSI_LAYOUT_SRC")" != 1 ] ||
   [ "$(grep -c '^        Adopt(Empty);' "$VYSI_LAYOUT_SRC")" != 1 ] ||
   [ "$(grep -c '^        Adopt(A);' "$VYSI_LAYOUT_SRC")" != 1 ] ||
   [ "$(grep -c 'AdoptLayout(A,' "$VYSI_LAYOUT_SRC")" != 1 ]; then
    echo "FAIL $VYSI_LAYOUT_SRC: the live arrays must change only in Adopt(), from ClearLayout and"
    echo "      AdoptLayout (reached by InstallMap, the one commit step)"
    vysi_fail=1
fi
if [ "$(grep -c 'malloc(Bytes)' "$VYSI_LAYOUT_SRC")" != 1 ] ||
   grep -q 'malloc' "$VYSI_DRAW_SRC"; then
    echo "FAIL $VYSI_LAYOUT_SRC / $VYSI_DRAW_SRC: the panel's block is allocated once, in MakeArrays, on a"
    echo "      layout load only - the draw path must never allocate"
    vysi_fail=1
fi
# One allocation site, one caller: a map load. Anything else would allocate inside a frame or on a
# write nobody asked for.
make_arrays=$(grep -c 'MakeArrays(' "$VYSI_LAYOUT_SRC" || true)
if [ "$make_arrays" != 2 ]; then
    echo "FAIL $VYSI_LAYOUT_SRC: MakeArrays must be declared once and called once (InstallMap, a map"
    echo "      load) - found $make_arrays reference(s)"
    vysi_fail=1
fi

# The parameter path is GONE (owner, 2026-12-11): the display draws the buffer field 2 names, so a
# geometry/texture walk, the shape and texture enums it used, or its per-part mask cache coming back
# would be the old block under a new name.
if grep -qE 'GeometryKey|Geometries|GeometryOperation|TextureKey|Textures2D|ShapeAlpha|GeoMask|EnsureFields|Refit' \
        "$VYSI_LAYOUT_SRC" "$VYSI_DRAW_SRC"; then
    echo "FAIL $VYSI_LAYOUT_SRC / $VYSI_DRAW_SRC: the parameter path is back (a geometry/texture walk or"
    echo "      its per-part cache) - the picture is the render buffer now"
    vysi_fail=1
fi
# ... and the frame really comes from the store: the named index is looked up there, and the canvas
# it executes into is the layout's size (never the block's own idea of a picture).
if [ "$(grep -c 'RenderSvc.Store' "$VYSI_DRAW_SRC")" != 1 ] ||
   [ "$(grep -c 'RenderCanvasBegin(Picture, Rgba(), Coverage(), Lw, Lh, OffsetAffine())' "$VYSI_DRAW_SRC")" != 1 ]; then
    echo "FAIL $VYSI_DRAW_SRC: a frame must execute the render store's buffer into the layout-sized canvas"
    vysi_fail=1
fi

# The constructor starts the panel with no map, and the boot apply clears it on a refusal.
if [ "$(grep -c 'ClearLayout();' "$VYSI_LAYOUT_SRC" || true)" != 2 ] ||
   ! sed -n '/^    Vysi1Display(Vysi1Volatile &Vol/,/^    }/p' "$VYSI_LAYOUT_SRC" | grep -q 'ClearLayout();'; then
    echo "FAIL $VYSI_LAYOUT_SRC: the display must start with no map and the boot apply must clear on a refusal (expected exactly ClearLayout() in the constructor and in ApplyLayoutFromStorage)"
    vysi_fail=1
fi
apply_body=$(sed -n '/^inline Vysi1LayoutFile::Result ApplyLayoutFromStorage/,/^}/p' "$VYSI_LAYOUT_SRC")
if ! printf '%s\n' "$apply_body" | grep -q 'Disp.LoadLayoutFromStorage();' ||
   ! printf '%s\n' "$apply_body" | grep -q 'Disp.ClearLayout();'; then
    echo "FAIL $VYSI_LAYOUT_SRC: ApplyLayoutFromStorage must load the named file and clear the map (not install a default) when it cannot"
    vysi_fail=1
fi
if ! sed -n '/Vysi1LayoutFile::Result LoadLayoutFromStorage()/,/^    }/p' "$VYSI_LAYOUT_SRC" | grep -q 'Result::NoName'; then
    echo "FAIL $VYSI_LAYOUT_SRC: a blank Layout File Name must answer NoName (no map), not a built-in default"
    vysi_fail=1
fi

# Boot order: one apply site, both panels, after the persistent recall and before the first Render.
if [ "$(grep -c 'ApplyLayoutFromStorage(' "$VYSI_MAIN_SRC" || true)" != 1 ] ||
   ! grep -q 'Vysi1Display \*Panels\[2\] = {&Display1, &Display2};' "$VYSI_MAIN_SRC"; then
    echo "FAIL $VYSI_MAIN_SRC: the boot must apply each panel's layout in exactly one place, covering BOTH displays"
    vysi_fail=1
fi
recall_line=$(grep -n '^    LoadAllBackups();' "$VYSI_MAIN_SRC" | cut -d: -f1)
boot_layout_line=$(grep -n 'ApplyLayoutFromStorage(' "$VYSI_MAIN_SRC" | cut -d: -f1)
render_line=$(grep -n 'Display1.Render();' "$VYSI_MAIN_SRC" | head -1 | cut -d: -f1)
if [ -z "$recall_line" ] || [ -z "$boot_layout_line" ] || [ -z "$render_line" ] ||
   [ "$boot_layout_line" -le "$recall_line" ] || [ "$boot_layout_line" -ge "$render_line" ]; then
    echo "FAIL $VYSI_MAIN_SRC: the layout must be loaded from storage after the persistent recall and before the first Render"
    vysi_fail=1
fi
[ $vysi_fail = 0 ] && echo "PASS: both panels load the file their register names at boot, nothing built-in is installed, and a refusal leaves no map"
fail=$((fail + vysi_fail))
echo

echo "### native stride-offset tests (script VM symbol resolution)"
build_run "stride" "stride_test.cpp"
echo

echo "### native script tests (file header + Properties + Service opcode set + Power's domain rule)"
build_run "script" "script_test.cpp" -DUSE_SCRIPTS -DSCRIPT_HOST_TEST
echo

# t_67e8945c: the new script format's loader (Core/Services/ScriptLoader.h + ScriptFile.h). Every
# refusal of Docs/Services/Script.md's load order, with its code and item; the accept path's body
# and data copies; a previous-format file refused instead of decoded; a linked library body
# appended and rebased. t_c8c7c154: the link-call layout - a Call target is the callee's
# instruction index, a CallLib pair (slot high 4 bits, index low 12) is checked against the
# library's own count and replaced at load by the instruction index of its entry. Every file is
# assembled in RAM, so there is no flash and no rig in it.
echo "### native script loader tests (new format: refusals, accepted copy, library relink)"
build_run "script_loader" "script_loader_test.cpp" -DUSE_SCRIPTS
echo

# t_5fa3b72f: the interpreter (Core/Services/ScriptInterp.h) over the loader's seam. Every opcode
# the loader accepts, the n-ary folds, the six vector operations, the conversions, the stack
# manipulation, the stack and call-stack faults, the 2,048-instruction budget, a Yield at a loop's
# back edge (one iteration per dispatch, proven by the same loop without one faulting BUDGET),
# the block accesses through the slot's address table (a multi-cell move, an element link, a static
# link that a registry change never touches, and the three ways a link loses its field), the foreign
# instructions' status words, the script verbs, and the park/wake of Delay/WaitUntil/GetTime.
echo "### native script interpreter tests (all instructions, faults, budget, yield, access links)"
build_run "script_interp" "script_interp_test.cpp" -DUSE_SCRIPTS
echo

# The same file built with one opcode case removed on purpose: a Nop the loader accepts must reach
# the dispatcher's default branch and fault NOT_IMPL rather than execute as something else.
echo "### native script interpreter NOT_IMPL build (a Nop the switch was built without)"
build_run "script_interp_notimpl" "script_interp_test.cpp" -DUSE_SCRIPTS -DSCR_INTERP_OMIT_NOP
echo

# t_c40baf3d: the script service's management CIDs (Core/Services/ScriptManage.h) over the new
# loader and interpreter: CID 0's slot map, 1's load with its refusal code and item, 2's unload,
# 3's 8-byte report record (and its refusal form at a load-failed slot), 4's start/stop/pause/resume
# with start clearing the fault/pointer/stack/call depth, 5's cells + operation stack + call stack
# with their depths, 6's instruction index, and 7's cell range (one frame and streamed, refused past
# CellCount) - plus the pass (one dispatch per slot, slot order) and the verbs (a script's
# LoadScript/UnloadScript reaching the same registry the CIDs do). Every reply's bytes are printed.
#
# t_fa415c42: and every reply's WHOLE BYTE IMAGE for all five payload kinds (CID 1 [code][item],
# 3's record, 5's cells/stack/calls, 0's slot map, 7's result code) against the layout in
# Docs/Services/Script.md - with CellCount 0 and 255, StackTop 0 and a full operation stack,
# CallDepth 0 and its limit, a slot map full of empty slots, and a reply that crosses a fragment
# boundary. The streamed replies are cut through ScriptReply.h (the device's own arithmetic) and
# each 4-byte fragment header written by Packet.h's WriteFragInfo, so a shift, drop or repeat in the
# join fails here rather than on the rig.
echo "### native script management-CID tests (CIDs 0-8 over the real loader and VM)"
build_run "script_mgmt" "script_mgmt_test.cpp" -DUSE_SCRIPTS
echo

# t_c40baf3d: the device half. The manager is host-tested above; these pin that the DEVICE actually
# serves the CIDs from it (a green manager test with the old service still on the wire would prove
# nothing), that the pass and the boot load are the new ones, and that the report record is one
# 8-byte frame.
echo "### source guard: the management CIDs are served by the new manager (dispatch, pass, boot)"
MGMT_FAIL=0
MGMT_H="$ROOT/src/Core/Services/ScriptManage.h"
MGMT_DEV="$ROOT/src/Core/Services/ScriptDevice.h"
MGMT_DISP="$ROOT/src/Core/Functions/Dispatcher.h"
MGMT_MAIN="$ROOT/src/Devices/Tamu_v2.0A/Main.h"
if ! grep -q 'ScriptMgmt.Handle(Frame);' "$MGMT_DISP"; then
    echo "FAIL $MGMT_DISP: the Script service case no longer routes to ScriptMgmt.Handle"
    MGMT_FAIL=1
fi
if grep -q 'Script.Handle(Frame);' "$MGMT_DISP"; then
    echo "FAIL $MGMT_DISP: the previous format's service is answering management CIDs again"
    MGMT_FAIL=1
fi
if ! grep -q 'ScriptMgmt.BootLoad();' "$MGMT_MAIN" || ! grep -q 'ScriptMgmt.Tick(' "$MGMT_MAIN"; then
    echo "FAIL $MGMT_MAIN: the boot load and the pass must be the new manager's"
    MGMT_FAIL=1
fi
if [ "$(grep -c 'define SCR_REPORT_SIZE 8' "$MGMT_H")" != 1 ]; then
    echo "FAIL $MGMT_H: the report record must be one 8-byte frame"
    MGMT_FAIL=1
fi
# t_09660db9: CID 8 names an access fault's link, reason, block and field, and the device dispatch
# must accept it (the bound it refuses above is the last CID).
if [ "$(grep -c 'define SCR_CID_ACCESS_FAULT 8' "$MGMT_H")" != 1 ] ||
   ! grep -q 'if (Cid > SCR_CID_ACCESS_FAULT)' "$MGMT_DEV"; then
    echo "FAIL $MGMT_DEV: CID 8 must be dispatched (the bound is SCR_CID_ACCESS_FAULT, not 7)"
    MGMT_FAIL=1
fi
if ! grep -q 'Mgr.Handle(Cid, Payload, Len, Frag, Frags)' "$MGMT_DEV" ||
   ! grep -q 'SendFragFragment(Frame, F, Split.Frags, N);' "$MGMT_DEV" ||
   ! grep -q 'SendResponse(Frame, Reply, Total);' "$MGMT_DEV"; then
    echo "FAIL $MGMT_DEV: the device must stream CID 0/5 and frame every other reply from the manager's bytes"
    MGMT_FAIL=1
fi
# t_fa415c42: the cut that turns a streamed reply into fragments is ScriptReply.h's - the same
# arithmetic the native test drives - not a second copy inside the send loop. A copy is exactly how
# a reply's declared length and the bytes actually sent come apart (a shift of one fragment header).
if ! grep -q 'ScrReplySplitFor(Total, Cid == SCR_CID_SLOT_MAP)' "$MGMT_DEV" ||
   ! grep -q 'ScrReplyFragLen(Split, Total, F)' "$MGMT_DEV" ||
   grep -q 'OutFrags' "$MGMT_DEV"; then
    echo "FAIL $MGMT_DEV: the CID 0/5 fragment cut must be ScriptReply.h's (ScrReplySplitFor / ScrReplyFragLen), or the native test proves nothing"
    MGMT_FAIL=1
fi
[ $MGMT_FAIL = 0 ] && echo "PASS: CIDs 0-8 are served by the new manager, and its pass and boot load are the device's"
fail=$((fail + MGMT_FAIL))
echo

# t_78bb065e (owner rule, 2026-12-11: "the static things have to load always first, scripts go
# last"): the boot task must load every static thing a script can reach BEFORE the script boot
# load starts the first slot, and the render stacks must be loaded from their own `.RD_XX` files
# rather than left to the app. The xmas clock's first `@r0.16.0 = c` answered LINK (fault 11) at
# instruction 117 because the buffer it edits was loaded AFTER the slot had already run, and a
# refused write faults the slot for good - so the order is the fix, not a retry. Asserted on the
# sources because the sequence lives in the device's own boot task, which no host test builds.
echo "### source guard: the static loads (register, render stacks, layouts, subscriptions) precede every script"
BOOT_MAIN="$ROOT/src/Devices/Tamu_v2.0A/Main.h"
RENDER_H="$ROOT/src/Core/Services/Render.h"
boot_fail=0
boot_line() { grep -n -F -m1 -- "$1" "$BOOT_MAIN" | cut -d: -f1 || true; }
B_REG=$(boot_line 'LoadAllBackups(); // restores')
B_RENDER=$(boot_line 'RenderSvc.BootLoad();')
B_LAYOUT=$(boot_line 'const Vysi1LayoutFile::Result Applied = ApplyLayoutFromStorage(Disp);')
B_SUBS=$(boot_line 'Subscriptions.ReRegister();')
B_SCRIPT=$(boot_line 'ScriptMgmt.BootLoad();')
if [ -z "$B_REG" ] || [ -z "$B_RENDER" ] || [ -z "$B_LAYOUT" ] || [ -z "$B_SUBS" ] || [ -z "$B_SCRIPT" ]; then
    echo "FAIL $BOOT_MAIN: a boot load is gone (register=$B_REG render=$B_RENDER layout=$B_LAYOUT subs=$B_SUBS script=$B_SCRIPT)"
    boot_fail=1
elif [ "$B_REG" -ge "$B_RENDER" ] || [ "$B_RENDER" -ge "$B_LAYOUT" ] ||
     [ "$B_LAYOUT" -ge "$B_SUBS" ] || [ "$B_SUBS" -ge "$B_SCRIPT" ]; then
    echo "FAIL $BOOT_MAIN: the boot loads are out of order (register=$B_REG render=$B_RENDER layout=$B_LAYOUT subs=$B_SUBS script=$B_SCRIPT) - scripts go last"
    boot_fail=1
fi
# The render stacks are the device's own static load: one `.RD_XX` read per index, and a file the
# store refuses is logged, never silently dropped (the owner must be able to see a refused stack).
if [ "$(grep -c 'inline uint8_t RenderService::BootLoad()' "$RENDER_H")" != 1 ] ||
   ! grep -q 'RenderStore::FileName(Index, Name)' "$RENDER_H" ||
   ! grep -q 'Store.Load(Index, Refusal)' "$RENDER_H" ||
   ! grep -q 'boot load refused' "$RENDER_H"; then
    echo "FAIL $RENDER_H: the boot load must read each .RD_XX through the store's Load and name a refusal in the log"
    boot_fail=1
fi
[ $boot_fail = 0 ] && echo "PASS: the register, the render stacks, the layouts and the subscriptions are loaded before the script boot load"
fail=$((fail + boot_fail))
echo

# t_5fa3b72f: the golden corpus (firmware/test/corpus/) - hand-assembled SCR_XXX images with their
# starting cells, fields and expected final cells/stack/state/log. This is the harness the app's
# Dart test reads too; test/corpus/README.md states the schema. t_c8c7c154: images that link a
# two-function library file (`libraries`) - one CallLib run, a bad slot and a bad index, the last two
# refused at load with TARGET and the parameter word. t_09660db9: the access cases - a read-only and
# a write-only alias, a multi-cell move, a struct, an element link, and the three load refusals a
# link can meet.
echo "### native script golden corpus (images through the real loader and interpreter)"
build_run "script_corpus" "script_corpus_test.cpp" -DUSE_SCRIPTS
echo

# t_e1a8b109: the script VM end to end on the host - eight assembled SCR_XXX programs (fall-through,
# While, nested While, If-skip, Delay, Wait until, backward Jump, Call/Return) loaded through the
# real Load() and driven through the real Tick()/Run() over a fixed 12-tick input sequence. It
# asserts the two rules the memory-layout change could not touch: a loop advances exactly one
# iteration per pass (a gate that let it iterate twice reads 4 after the first tick) and a
# fall-through line is never skipped (the four Set lines of program 0 are all written on the first
# pass). It also prints the full trace, which is how the before/after of the change was diffed.
echo "### native script VM harness (real Load + Tick over eight programs)"
build_run "script_vm" "script_vm_test.cpp" -DUSE_SCRIPTS -DSTORAGE_FLASH_SIZE=8192 -DSTORAGE_BLOCK_SIZE=256
echo

# t_536edf39: the four render editing instructions (Script.md, Service 0x9000-0x9300). They are the
# script machine's, and they reach the render store's four operations by buffer index, handle and
# operand-word offset - never a byte address. The store and the picture are the real ones
# (Render/RenderStore.h, Render/RenderRun.h), so a refused edit is checked byte for byte and a
# write that lands is checked as pixels.
echo "### native script render editing tests (0x9000-0x9300 over the real store)"
build_run "script_render" "script_render_test.cpp" -DUSE_SCRIPTS -DSTORAGE_FLASH_SIZE=16384 -DSTORAGE_BLOCK_SIZE=256
echo

# t_e1a8b109: the script registry became a pointer table (a LoadedScript allocated per loaded
# slot) instead of a 42,024 B .bss array, and the per-line 4-byte loop stamp became one bit per
# line. Both are representation-only changes, so nothing else fails if a later edit re-adds a
# by-value array or a per-line stamp - the shape is asserted here, on the source.
echo "### script memory-layout guards (pointer registry; one bit per line, not a stamp)"
SCRIPT_H_SRC="$ROOT/src/Core/Services/Script.h"
SCRIPT_RT_SRC="$ROOT/src/Core/Services/ScriptRuntime.h"
SCRIPT_DIR="$ROOT/src/Core/Services"
layout_fail=0
if ! grep -q 'LoadedScript \*Registry\[MAX_SCRIPTS\]' "$SCRIPT_H_SRC"; then
    echo "FAIL $SCRIPT_H_SRC: the registry must stay a pointer table (LoadedScript *Registry[MAX_SCRIPTS])"
    layout_fail=1
fi
if grep -q 'LoadedScript Registry\[' "$SCRIPT_H_SRC"; then
    echo "FAIL $SCRIPT_H_SRC: a by-value LoadedScript array is back - every slot costs ~170 B of .bss again"
    layout_fail=1
fi
if grep -rq 'LineStamp' "$SCRIPT_DIR"; then
    echo "FAIL $SCRIPT_DIR: LineStamp is back - the per-line 4-byte loop stamp costs 4 KB at the line cap"
    layout_fail=1
fi
if [ "$(grep -c 'ScriptPassAlreadyRan(Script->PassMarks' "$SCRIPT_RT_SRC")" != "1" ]; then
    echo "FAIL $SCRIPT_RT_SRC: Run() must gate on ScriptPassAlreadyRan exactly once (one iteration per pass)"
    layout_fail=1
fi
if ! grep -q 'calloc(ScriptPassWords(Count)' "$ROOT/src/Core/Services/ScriptProgram.h"; then
    echo "FAIL $ROOT/src/Core/Services/ScriptProgram.h: the per-line marks are sized from the line count (BuildProgram)"
    layout_fail=1
fi
[ $layout_fail = 0 ] && echo "PASS: the registry is a pointer table and the loop gate is one bit per line"
fail=$((fail + layout_fail))
echo

echo "### native bootloader packet tests (v2 codec layout: 4-bit commands, erase pair, page size)"
build_run "bootloader" "bootloader_test.cpp"
echo

echo "### native bootloader write-path tests (erase command + page-start check + ack-only-when-landed)"
build_run "blwrite" "bootloader_write_test.cpp"
echo

# t_c41c1aed: the core's write pass stages a 256-byte SPI NOR page (32-byte chunks, eight per
# page) and programs it once - the DAS's shape one page up. The rule lives in
# Core/Functions/PageStage.h; the test pins what makes it invisible on the wire: a complete page is
# one program, a chunk the client skips (0xFF) is a gap the rule fills, an abandoned page is
# programmed as far as it was filled and never padded, a dropped page is never programmed, a
# refused program is reported with nothing left staged, and a whole 741,392-byte image lands byte
# for byte in 2,897 programs instead of 23,169.
echo "### native core page-staging tests (one program per 256 B page; gaps, abandonment, refusals)"
build_run "pagestage" "page_stage_test.cpp"
echo

echo "### native bootloader storage tail boundary tests (CodeSize refusal at 0x3600)"
build_run "blstoragetail" "bootloader_storage_tail_test.cpp"
echo

echo "### native bootloader entry stub post-link checker tests"
build_run "blentrycheck" "bootloader_entry_check_test.cpp"
echo

echo "### native bootloader jump command codec tests (CMD_JUMP_REQ/CMD_JUMP_RESP)"
build_run "bljump" "bootloader_jump_test.cpp"
echo

echo "### native bootloader passthrough refusal frame format tests (0x01-0x04)"
build_run "blptrefusal" "passthrough_refusal_test.cpp"
echo

# DAS app Device service CID 4 "enter bootloader" tests
# Test 1: without DEVICE_HAS_BOOTLOADER_ENTRY - CID 4 refused
echo "### native DAS CID 4 enter-bootloader test (WITHOUT DEVICE_HAS_BOOTLOADER_ENTRY)"
build_run "cid4_nobl" "device_cid4_bootloader_test.cpp" -DBOARD_DAS_v0_1 -DTYPE_NODE -DNUMBER_ONLY_32BIT -DSCALAR_ONLY
echo
# Test 2: with DEVICE_HAS_BOOTLOADER_ENTRY - CID 4 accepted, jumps to bootloader entry
echo "### native DAS CID 4 enter-bootloader test (WITH DEVICE_HAS_BOOTLOADER_ENTRY)"
build_run "cid4_withbl" "device_cid4_bootloader_test.cpp" -DBOARD_DAS_v0_1 -DTYPE_NODE -DNUMBER_ONLY_32BIT -DSCALAR_ONLY -DDEVICE_HAS_BOOTLOADER_ENTRY
echo

# Protocol v2 (the erase moved out of the write) + t_5195d4bc/t_cb8bd722's ack rule. The device
# rule is Bootloader::WriteChunk / WriteAck / ErasePage, driven by bootloader_write_test.cpp against
# a NOR model - so this guard only pins that the node still runs THAT rule and that its decisions
# keep their shape:
#   - a write never erases (the erase is the ERASE command's), so a lost write cannot blank a page;
#   - a PAGE-START chunk is held (acked, not programmed) and the page is programmed once, when its
#     second half arrives; a second half with nothing staged is refused with the page named;
#   - the page program answers its own read-back (Flash::ProgramPage), so a page is only acked as
#     written when all 64 bytes read back as staged;
#   - the write is bounded at the CODE space, so a chunk in the app's storage tail is refused with
#     its page named and touches nothing (t_71d4fe85);
#   - the response's offset comes from WriteAck, so a page failure names the PAGE;
#   - the device's write handler goes through WriteChunk, its erase through ErasePage, and neither
#     touches LastWritten itself.
echo "### source guard: the bootloader write rule (v2: erase command + page-start check + read-back)"
BL_HDR=${BL_HDR:-$ROOT/src/Core/Functions/Bootloader.h}
DAS_BL=${DAS_BL:-$ROOT/src/Devices/DAS_v0.1/Bootloader.cpp}
CHUNK_FN=$(sed -n '/inline ChunkResult WriteChunk(/,/^    }/p' "$BL_HDR")
ERASE_FN=$(sed -n '/inline uint32_t ErasePage(/,/^    }/p' "$BL_HDR")
chunk_fail=0
if [ -z "$CHUNK_FN" ]; then
    echo "FAIL $BL_HDR: Bootloader::WriteChunk was not found - this guard cannot see the write rule"
    chunk_fail=1
fi
if [ -z "$ERASE_FN" ]; then
    echo "FAIL $BL_HDR: Bootloader::ErasePage was not found - the erase command has no rule"
    chunk_fail=1
fi
if printf '%s\n' "$CHUNK_FN" | grep -q 'ErasePage'; then
    echo "FAIL $BL_HDR: a write erases again - the erase is the ERASE command's, or a lost write can blank a page (E85)"
    chunk_fail=1
fi
if printf '%s\n' "$CHUNK_FN" | grep -q 'IsErased\|IsBlank\|AllErased'; then
    echo "FAIL $BL_HDR: the write rule looks at the page's whole content again"
    chunk_fail=1
fi
if ! printf '%s\n' "$CHUNK_FN" | grep -q 'if ((Offset & (PAGE_SIZE - 1u)) == 0 && Flash::ReadWord(Offset) != 0xFFFFFFFFu)'; then
    echo "FAIL $BL_HDR: a page-start chunk is not checked against its page's first word"
    chunk_fail=1
fi
if ! printf '%s\n' "$CHUNK_FN" | grep -q 'const bool Landed = Flash::ProgramPage('; then
    echo "FAIL $BL_HDR: a page is not programmed as one verified page - the ack could be sent without a read-back"
    chunk_fail=1
fi
if ! printf '%s\n' "$CHUNK_FN" | grep -q 'return Landed ? ChunkResult::Written : ChunkResult::PageFailed;'; then
    echo "FAIL $BL_HDR: a page program that did not verify is not refused - it could be acked as written"
    chunk_fail=1
fi
# The flush rule: a PAGE-START chunk is HELD (acked, not programmed), the page program runs only
# when its second half arrives, and that second half must join the chunk just staged. The held
# return must come first, or a page-start chunk would be programmed when half of it is missing.
HELD_LINE=$(printf '%s\n' "$CHUNK_FN" | grep -n 'if ((Offset & PAYLOAD_SIZE) == 0) return ChunkResult::Written;' | head -1 | cut -d: -f1)
JOIN_LINE=$(printf '%s\n' "$CHUNK_FN" | grep -n 'if (Offset != Previous + PAYLOAD_SIZE) return ChunkResult::PageFailed;' | head -1 | cut -d: -f1)
PROGRAM_LINE=$(printf '%s\n' "$CHUNK_FN" | grep -n 'Flash::Unlock();' | head -1 | cut -d: -f1)
if [ -z "$HELD_LINE" ] || [ -z "$JOIN_LINE" ] || [ -z "$PROGRAM_LINE" ] ||
   [ "$HELD_LINE" -ge "$JOIN_LINE" ] || [ "$JOIN_LINE" -ge "$PROGRAM_LINE" ]; then
    echo "FAIL $BL_HDR: the staged page is not held -> joined -> programmed in that order (flush rule)"
    chunk_fail=1
fi
if ! printf '%s\n' "$CHUNK_FN" | grep -q 'static uint32_t Page\[PAGE_SIZE / 4\];'; then
    echo "FAIL $BL_HDR: the staging buffer is not one whole page - the page program needs all 64 B"
    chunk_fail=1
fi
if ! grep -q 'if (ReadBack\[i\] != Data\[i\]) return false;' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the page program does not read the whole page back before acking it"
    chunk_fail=1
fi
if ! grep -q 'inline uint32_t WriteAck(' "$BL_HDR" ||
   ! grep -q 'Result == ChunkResult::PageFailed ? ((Offset & ~(PAGE_SIZE - 1u)) | 1u)' "$BL_HDR"; then
    echo "FAIL $BL_HDR: a failed page is not named in the write response (WriteAck)"
    chunk_fail=1
fi
if ! printf '%s\n' "$ERASE_FN" | grep -q 'if ((Offset & (PAGE_SIZE - 1u)) != 0) return Offset | 1u;'; then
    echo "FAIL $BL_HDR: a misaligned erase is not refused - it must never be rounded into a page"
    chunk_fail=1
fi
if ! printf '%s\n' "$ERASE_FN" | grep -q 'if (Offset >= AppSize || !Flash::ErasePage(Offset)) return Offset | 1u;'; then
    echo "FAIL $BL_HDR: an erase is not bounded by the caller's region and flagged when it fails"
    chunk_fail=1
fi
if ! grep -q 'Bootloader::WriteChunk<DasFlash>' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the write handler does not use the tested rule (Bootloader::WriteChunk)"
    chunk_fail=1
fi
# t_71d4fe85: the write is bounded at the CODE space (APP_CODE_SIZE), not at the whole app region.
# The last 512 B of the region is the app's own storage, and bounded at the region a MID-PAGE chunk
# in the tail was programmed and acked as written (flash programming only clears bits) while a
# PAGE-START one only looked refused because the storage's first word is not blank.
if ! grep -q 'Bootloader::WriteChunk<DasFlash>(Offset, Payload, APP_SIZE, APP_CODE_SIZE, LastWritten)' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the write is not bounded at the code space - a chunk in the storage tail would be programmed"
    chunk_fail=1
fi
if ! grep -q 'Bootloader::ErasePage<DasFlash>' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the erase handler does not use the tested rule (Bootloader::ErasePage)"
    chunk_fail=1
fi
if ! grep -q 'Bootloader::WriteAck(Result, Offset, LastWritten)' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the write response does not carry the outcome (Bootloader::WriteAck)"
    chunk_fail=1
fi
if grep -q 'LastWritten = Offset' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the write handler acks by itself again - only WriteChunk may name an offset"
    chunk_fail=1
fi
if ! grep -q 'CMD_ERASE_REQ' "$DAS_BL"; then
    echo "FAIL $DAS_BL: the node does not dispatch the erase command"
    chunk_fail=1
fi
[ $chunk_fail = 0 ] && echo "PASS: the erase is its own bounded command, a write only programs (a page-start chunk is held until its second half, bounded at the code space, the page program verifies the whole page), and only WriteChunk/WriteAck name an offset"
fail=$((fail + chunk_fail))
echo

# The core factory image (ESP32-C3) cannot be linked on the host - it pulls ESP-IDF, NimBLE and
# the partition API - so its half of the v2 bootloader work is pinned on the source, in its own
# script. Each check names a defect that shipped or a rule the owner set:
#   - "The bootloader should not read any persistent flags at all.": the NVS attempt counter (and
#     the BootBudget.h that stored it) is gone from the decision, the write pass and the main app;
#   - a write never erases, an erase always erases (the per-pass sector bitmap that reversed both,
#     and indexed one byte past its 80-byte array at offsets >= 0x280000, is gone);
#   - a stalled frame is dropped instead of prefixing the next one;
#   - a failed program is not acked as written, and the refusal names the page;
#   - Dispatch() answers all six commands, the jump after its ack;
#   - the BLE transport keeps its unlimited window and configures no security manager;
#   - the app's enter-bootloader request (CID 4) crosses the reset as a volatile RTC-domain word
#     that the factory reads AND clears before deciding, published only after the partition switch
#     (owner decision "option A"; Issues.md E93).
# RED: the same script against `git show HEAD:firmware/src/Bootloader/*` fails 7 checks.
echo "### source guard: the core factory image - no persistent flags, write-only-programming, six commands"
if ! bash "$ROOT/test/native/core_bootloader_guard.sh" \
     "$ROOT/src/Bootloader/CoreBootloader.cpp" "$ROOT/src/Bootloader/BootDecision.h" \
     "$ROOT/src" "$ROOT/src/Bootloader/UpdaterAdmission.h"; then
    fail=$((fail + 1))
fi
echo

# Gate: the passthrough CID and the frame it builds have the SAME RANK (Docs/Services/Bootloader.md,
# 3694c46): 0x20 identify, 0x21 read, 0x22 erase, 0x23 write, 0x24 CRC, 0x25 jump to the app -
# the CID's low bits are the command's bits 1-3. A stale mapping is not a cosmetic bug: a
# 0x21-is-write client would ERASE a page instead of writing one, so the order is pinned here, not
# left to care. The reply builder in PollBootloaderPassthrough is pinned the same way, because a
# mis-ordered reply branch would hand a read's 36 bytes back as an erase ack. The jump is in the
# ladder too: 0x25 must build the jump REQUEST and its reply branch must settle on the ack the node
# sends just before it leaves (0b1011), never on a silent "sent" acknowledgement - a jump that did
# not answer is a lost node (0x03), and quiet success would hide it.
echo "### source guard: the passthrough CID order (identify, read, erase, write, CRC, jump)"
DEV_H=${DEV_H:-$ROOT/src/Core/Services/Device.h}
CID_SEND=$(sed -n '/inline void DeviceService::HandleBootloaderPassthrough(/,/Issue and return/p' "$DEV_H")
CID_POLL=$(sed -n '/if (PtCid == 0x20)/,/PtPending = false;/p' "$DEV_H")
cid_fail=0
for pair in 0x20:EncodeIdentifyRequest 0x21:EncodeReadRequest 0x22:EncodeEraseRequest \
            0x23:EncodeWrite 0x24:EncodeCrcRequest 0x25:EncodeJumpRequest; do
    cid=${pair%%:*}
    enc=${pair##*:}
    # -A16: the CRC branch validates the length first, so its encoder sits further down its block
    # than the other CIDs'. The pocket cannot reach a neighbour: each branch ends with its own `Len =`.
    if ! printf '%s\n' "$CID_SEND" | grep -A16 "Cid == $cid)" | grep -q "$enc"; then
        echo "FAIL $DEV_H: CID $cid does not build $enc - the CID rank and the command rank disagree"
        cid_fail=1
    fi
done
for pair in 0x20:FLAG_SUCCESS 0x21:Payload\(PtRx\) 0x22:Ack 0x23:PtOffset 0x24:DigestCrc \
            0x25:'Offset(PtRx)'; do
    cid=${pair%%:*}
    what=${pair##*:}
    if ! printf '%s\n' "$CID_POLL" | grep -A20 "PtCid == $cid)" | grep -q "$what"; then
        echo "FAIL $DEV_H: the reply for CID $cid does not use $what - the reply ladder is out of order"
        cid_fail=1
    fi
done
if ! grep -q 'case 0x24: // Bootloader passthrough: CRC of the range' "$DEV_H"; then
    echo "FAIL $DEV_H: 0x24 is not routed as the CRC passthrough command"
    cid_fail=1
fi
# ... and the jump (0x25) must be ROUTED at all: without a case in Handle's CID switch the app's
# jump request is answered like an unknown CID and the node never leaves the bootloader.
if ! grep -q 'case 0x25: // Bootloader passthrough: jump to the app' "$DEV_H"; then
    echo "FAIL $DEV_H: 0x25 is not routed as the jump passthrough command"
    cid_fail=1
fi
# The jump is answered, so its reply command must be the awaited one (0b1011) - mapping it to the
# request value (or to INVALID) would make the core drop the node's ack and report a lost node.
if ! grep -q 'case 0x25: return CMD_JUMP_RESP;' "$BL_HDR"; then
    echo "FAIL $BL_HDR: the 0x25 passthrough does not await the jump response (0b1011)"
    cid_fail=1
fi
[ $cid_fail = 0 ] && echo "PASS: 0x20 identify / 0x21 read / 0x22 erase / 0x23 write / 0x24 CRC / 0x25 jump, request and reply"
fail=$((fail + cid_fail))
echo

# t_79a194d5, owner rule 2026-11-21: the pairing-free BLE updater's recovery path. The factory
# image's boot decision and the update window are pure functions, so "a bad image stays
# recoverable" is run here as a sequence of resets rather than only being read off the source.
# The decision takes FOUR inputs - the button, the image magic, otadata's rollback state and the
# app's own pre-reset request (the volatile RTC handoff, consumed by the factory before it decides,
# card t_72842f84) - and stores nothing: the persisted attempt counter is gone (the owner's rule is
# "The bootloader should not read any persistent flags at all."), and the test's Device struct has
# no stored counter, so one cannot come back without failing here.
echo "### native updater tests (boot decision without persistent state + the update window)"
build_run "updaterboot" "updater_boot_test.cpp"
echo

echo "### native TRID tests (System/Log counter range + increment/wrap)"
build_run "trid" "trid_test.cpp"
echo

echo "### native log layout tests (LogMessage source/code/timestamp)"
build_run "log" "log_test.cpp"
echo

echo "### native value-update tests (a 0-length value is refused; a dictionary marker is created)"
build_run "valueupdate" "value_update_test.cpp"
echo

echo "### native register-read tests (a row with no bytes is unreadable, not a type mismatch)"
build_run "registerread" "register_read_test.cpp"
echo

# t_186b3d79: a value's SHAPE lives in its TYPE (owner, 2026-12-06) - vector 0x0100 | n, matrix
# 0x0200 | r-1<<4 | c-1, dictionaries 0x1000-0x1002 - and a matrix field is exactly its cells
# (2x3 is 24 B, not the old 28), so it carries no 4-byte prefix on the wire or in the register.
# Measured on the host: the enum's every changed value, ValueInfoType returning the whole word
# (it used to mask with 0x3FF and would flatten a 0x1000 marker), the shape predicate with its
# REFUSALS BY NAME (0x0104/12 B, 0x0212/20 B, 0x0212 at the old 28 B), and sizeof(Matrix<2,3>) == 24.
# Built twice: the core shape, and the DAS shape (SCALAR_ONLY), where the containers do not exist but
# the predicate still serves the register.
echo "### native value-shape tests (0x01nn vector, 0x02xy matrix, 0x1xxx dictionaries, Size refused by name)"
build_run "valueshape" "value_shape_test.cpp"
echo

echo "### native value-shape tests (DAS shape: NUMBER_ONLY_32BIT + SCALAR_ONLY)"
build_run "valueshape_das" "value_shape_test.cpp" -DNUMBER_ONLY_32BIT -DSCALAR_ONLY
echo

# The register layout that assumed the 28-byte matrix prefix: the Vysi register's 2x3 Offset is a
# 24-byte cell block, so Render Buffer Index sits at 24 and LayoutFile at 28, and the entry's TYPE
# is the matrix's own code. Pinned on the source because Vysi1Layout.h pulls the register bus and
# cannot be linked on the host (the header's static_asserts fail the build as well).
echo "### source guard: a 2x3 matrix field is 24 B and the register behind it shifted"
LAYOUT_H="src/Blocks/Vysi1Layout.h"
shape_fail=0
if [ "$(grep -c 'sizeof(Matrix<2, 3>) == 24' "$LAYOUT_H")" != 1 ] ||
   [ "$(grep -c 'offsetof(Vysi1Persistent, RenderBuffer) == 24' "$LAYOUT_H")" != 1 ] ||
   [ "$(grep -c 'offsetof(Vysi1Persistent, LayoutFile) == 28' "$LAYOUT_H")" != 1 ]; then
    echo "FAIL $LAYOUT_H: the 2x3 Offset matrix must be 24 B, putting RenderBuffer at 24 and LayoutFile at 28"
    shape_fail=1
fi
if [ "$(grep -c 'MakeFieldKey(1, 0), 0,  {Matrix<2, 3>::TypeCode(), sizeof(Matrix<2, 3>), ValuePersistent}' "$LAYOUT_H")" != 1 ]; then
    echo "FAIL $LAYOUT_H: the Offset entry must carry the matrix's own type code (0x0212), not the family base"
    shape_fail=1
fi
if grep -qE 'DataType::(Vector|Matrix), sizeof' src/Blocks/*.h; then
    echo "FAIL src/Blocks: a register row still declares the bare Vector/Matrix family base - a field states its shape"
    shape_fail=1
fi
[ $shape_fail = 0 ] && echo "PASS: the 2x3 matrix field is 24 B, RenderBuffer/LayoutFile sit at 24/28, and every register row states its shape"
fail=$((fail + shape_fail))
echo

# t_4d44fe39: the dynamic block's three files. The name leaves the table and the descriptor;
# `.DN_` carries the names positionally for the APP (the firmware never reads it), and all three
# files carry the table's hash - CRC-32 over the entry bytes (FieldKey u16, MemoryOffset u16,
# ValueInfo u32) - so a set from another revision of the table is DETECTED instead of being read at
# shifted offsets. The hash IS the version: no version word, no length word. The real
# Save/LoadDynamicBlockFiles run here over the real StorageBlockFS on a fake NOR flash:
#   * a two-entry block writes `.DT_`/`.DV_` (both printed byte for byte) and the hash matches an
#     INDEPENDENT bitwise CRC-32 over the same entry bytes - the same hash a `.DN_` built to the
#     documented layout carries (the worked example: all three, one hash);
#   * the pair round-trips through a fresh descriptor;
#   * a value space from an OLDER table revision (the block saved, edited, saved again, and the
#     first save's `.DV_` put back) is REFUSED by name: the block loads with the current table, its
#     persistent space is zeroed, the firmware's own line says `DV refused (another table's)`, and
#     the block still takes writes and saves;
#   * a v1 `.DT_`/`.DV_` pair (name in the table, raw value bytes, no hash) is not this format: it
#     does not load, the refusal is in the log, and neither file is rewritten by the load - the app
#     rebuilds the table when the setup is next written (the rebuilt save writes the hashed form);
#   * removing the block removes `.DT_`, `.DV_` and the app's `.DN_`.
# -Wno-unused-function: the header's file helpers are static and a TU that drives them all is not
# the point here - a few (the cleanup walk) are reachable only from the register service.
echo "### native dynamic-file tests (DT/DV/DN layouts, the table hash, a foreign DV, a v1 pair)"
build_run "dynamicfiles" "dynamic_files_test.cpp" -DUSE_DYNAMIC_BLOCKS -DSTORAGE_FLASH_SIZE=8192 -DSTORAGE_BLOCK_SIZE=256 -Wno-unused-function
echo

# t_1e301bfb: a DAS Save All is one `.SV` write, and the file table is append-only - so a save
# that needs a table move needs two CONTIGUOUS 64 B blocks while its own staging file holds one.
# A store whose free blocks are single-block islands therefore refuses every save, for ever
# (measured on node 0.4: 0x4E three times in a row). The real StorageBlockFS.h runs here over a
# fake 512 B NOR flash, in the DAS geometry, and the test builds those stores: an ordinary store
# keeps the atomic path; a node-shaped store (`.SV` + two 1-block files, full table) must RECLAIM
# - compacted table, a plain CreateFile working again - and then take a 20-save run; the island
# store, where no move is placeable at all, must save 20 times in place and is asserted to stay
# stuck for other writers (the stated residual of that last resort).
echo "### native storage backup-write tests (a stuck store reclaims or still saves)"
build_run "storagebackup" "storage_backup_test.cpp" -DBOARD_DAS_v0_1 -DSTORAGE_FLASH_SIZE=512 -DSTORAGE_BLOCK_SIZE=64 -DMEMORY_BACKUP_CAP=128
echo

# The LED display draws a render buffer (Docs/Modules and Blocks/LED Display.md, "Rendering"). The
# REAL Blocks/Vysi1Draw.h runs here over a real layout cell table, with the REAL RenderStore
# (Render/RenderStore.h) behind it, and only the device-layer symbols its headers reference
# (DeviceStatus/TxFrame/DispatchPacket/DeviceLog/TimeFromBoot) stubbed. The cases are the card's:
# the buffer field 2 names is drawn, index -1 draws nothing and is not an error, a canvas whose
# pixel count disagrees with the layout is refused BY NAME rather than scaled, Offset is the
# transform every execution begins at (a rotated Offset turns the picture, ResetTransform returns
# to it), Brightness scales the strip and not the picture, a 0xFFFF cell writes no LED, and the
# same buffer drawn twice writes the same bytes. The picture the card asks to be quoted is dumped
# cell by cell - canvas RGBA -> strip R G B W - so the scanout is visible rather than asserted.
# -Wno-unused-function: MemoryDynamic.h's file helpers are static and unused in a TU that only
# drives the block model - they warn under -Werror without being reachable here.
echo "### native Vysi display tests (the buffer field 2 names: scanout, refusals, determinism)"
build_run "vysidisplay" "vysi_display_test.cpp" -DUSE_DYNAMIC_BLOCKS -Wno-unused-function
echo

# t_e7962e46: no display size limitation. The panel's arrays are ONE heap block per panel, sized
# from the layout file (its highest LED index + 1, its cell count, and the canvas those cells need)
# and allocated only when a layout loads - so a 16x16 panel costs 4 B per LED + 7 B per cell on the
# heap and nothing in .bss, two panels are independent, an over-ceiling index keeps the previous
# layout, and a heap refusal leaves the panel on the map it had. `malloc` is redirected inside the
# test, which is what makes the refusal path runnable on the host. The frame-time model the ceiling
# is quoted in (30 us per pixel, blocking) is printed here too.
echo "### native Vysi panel-sizing tests (heap per layout, ceiling, independence, heap refusal, frame time)"
build_run "vysipanel" "vysi_panel_test.cpp" -DUSE_DYNAMIC_BLOCKS -Wno-unused-function
echo

echo "### native BLE Settings tests (Just Works vs passkey policy, and the block table's offsets)"
build_run "blesettings" "ble_settings_test.cpp"
echo

echo "### native BLE admission tests (identity compare across type spaces, who may bond, who may hold a session)"
build_run "bleadmission" "ble_admission_test.cpp"
echo

echo "### native BLE window tests (the automatic window follows an owner event, never the bond count - E69)"
build_run "blewindow" "ble_window_test.cpp"
echo

echo "### native GPIO8 reset tests (timing table, LED sequence, button suppression)"
build_run "blereset" "ble_reset_test.cpp"
echo

echo "### native BLE Settings write-rule tests (the cable, or a secured BLE session)"
build_run "blewrite" "ble_write_test.cpp"
echo

# t_44676a52: the radio's four survival mechanisms, each a host-clean state machine.
#
#   ble_rx_test.cpp      the RX chunk assembler (Blocks/BleRxAssembler.h): a declared length beyond the
#                        link is refused, a chunk that stops arriving is abandoned on its clock, both are
#                        counted, and the frame that follows a deliberately truncated write PARSES.
#   ble_latch_test.cpp   the single-session latch (Blocks/BleLinkLatch.h): a lost onDisconnect is
#                        repaired and the next connect is admitted; a teardown the stack refuses is
#                        retried and then forced; a second peer can never release the live session.
#   usb_tx_stall_test.cpp  the USB TX stall detector (Blocks/UsbTxStall.h): a port that takes nothing is
#                        reported once per episode and cleared the moment the host sends a frame.
echo "### native BLE RX assembler tests (a truncated chunk resyncs; the next frame parses)"
build_run "blerx" "ble_rx_test.cpp"
echo

echo "### native BLE session-latch tests (a lost teardown heals; a refused one is retried then forced)"
build_run "blelatch" "ble_latch_test.cpp"
echo

echo "### native USB TX stall tests (a port that takes nothing is reported once and skipped)"
build_run "usbtxstall" "usb_tx_stall_test.cpp"
echo

# The naming rule (Blocks/AutoName.h): a device names itself "<Prefix>-<serial tail>" on its first
# bond, and only while its System `Name` field is undisturbed - so a name the app or a setup restore
# wrote wins, whichever side of the pairing it landed on. The rule, the field shape and the decision
# table are driven here; the device's own write is guarded on the source below.
echo "### native naming tests (a device names itself after its serial on its first bond)"
build_run "autoname" "auto_name_test.cpp"
echo

# The naming rule's device half, structural half. The rule is host-tested above; what the device
# wires it to cannot be linked on the host (NimBLE, the static memory, the storage partition), so it
# is asserted on the source:
#   - the ONLY site that raises the flag is the security callback, and its gate is the bond store
#     having been EMPTY when the link came up (BleLinkBondCount == 0) - the device's first bond,
#     never a reconnect and never a later bond (the store's snapshot, AppBLELinkBondSnapshot);
#   - the flag is consumed before the write, so one first bond names the device once - and the
#     `AutoNameDue` call repeats the same gate plus "a bond still exists";
#   - the write runs from the app task's per-loop hook (BleSettingsSync -> AppBLEAutoNameService),
#     never from the NimBLE host callback, because it mirrors `.SV`;
#   - the factory name the rule compares against is the initialiser's own constant (KFactorySystem),
#     not a second copy of the string.
echo "### source guard: the auto-name is owed to the FIRST bond and written from the app task"
NAME_APPBLE="src/Devices/Tamu_v2.0A/AppBLE.h"
NAME_DEVICE="src/Devices/Tamu_v2.0A/BleAutoName.h"
NAME_GLUE="src/Devices/Tamu_v2.0A/BleSettingsGlue.h"
NAME_MAIN="src/Devices/Tamu_v2.0A/Main.h"
name_fail=0

if [ "$(grep -c 'BleAutoNameOwed = true' "$NAME_APPBLE" || true)" != 1 ] ||
   ! grep -A1 'if (BleLinkBondCount == 0)' "$NAME_APPBLE" | grep -q 'BleAutoNameOwed = true;'; then
    echo "FAIL $NAME_APPBLE: the auto-name must be raised exactly once, gated on an empty bond store at connect (the first bond)"
    name_fail=1
fi
if ! grep -q 'AutoNameDue(BleLinkBondCount == 0' "$NAME_DEVICE" ||
   ! grep -q 'BleAutoNameOwed = false; // one attempt per first bond' "$NAME_DEVICE"; then
    echo "FAIL $NAME_DEVICE: the write must repeat the first-bond gate and consume the one-shot flag before writing"
    name_fail=1
fi
if [ "$(grep -c 'AppBLEAutoNameService();' "$NAME_GLUE" || true)" != 1 ]; then
    echo "FAIL $NAME_GLUE: the auto-name must have exactly one call site - the per-loop hook"
    name_fail=1
fi
if ! grep -q 'AutoNameUndisturbed(StaticPer.System.Name' "$NAME_DEVICE" ||
   ! grep -q '\.System = KFactorySystem,' "$NAME_MAIN" ||
   ! grep -q 'constexpr SystemPersistent KFactorySystem' "$NAME_MAIN"; then
    echo "FAIL: the factory name must be one constant (KFactorySystem) - shared by the initialiser and the undisturbed check"
    name_fail=1
fi
[ $name_fail = 0 ] && echo "PASS: the name is owed to the first bond, fills only an undisturbed System/Name, and is written from the app task"
fail=$((fail + name_fail))
echo

# The GAP Device Name characteristic (0x2A00), structural half. This is the string a bonded peer's
# OS reads and caches, and it is a DIFFERENT value from the advertised name NimBLEAdvertising sets.
# NimBLE initialises it from CONFIG_BT_NIMBLE_SVC_GAP_DEVICE_NAME ("nimble"), and the server's first
# start re-initialises the GAP service from that same config value
# (`NimBLEServer::start()` -> `resetGATT()` -> `ble_svc_gap_init()`), so a name set before the first
# advertisement is thrown away - measured on the rig as advertisement "Akyirr" / 0x2A00 "nimble"
# (card t_2983d5c5). What has to hold, asserted on the source because NimBLE cannot be linked here:
#   - the advertisement and the characteristic are set from the SAME effective-name string, in
#     StartAppAdvertising, and the characteristic AFTER Adv->start();
#   - every set goes through BleSetGapName - one place, so the two values cannot be set from
#     different strings - and the rename path uses it too, for a rename that cannot re-advertise yet.
echo "### source guard: the GAP Device Name (0x2A00) follows the advertised name, set after the server starts"
GAPNAME_SRC="src/Devices/Tamu_v2.0A/AppBLE.h"
gapname_fail=0
gapname_adv=$(sed -n '/^static void StartAppAdvertising()/,/^}/p' "$GAPNAME_SRC")
if ! printf '%s\n' "$gapname_adv" | grep -q 'BleSetGapName(AdvName);'; then
    echo "FAIL $GAPNAME_SRC: StartAppAdvertising must set the GAP device name from the advertised name"
    gapname_fail=1
fi
if ! printf '%s\n' "$gapname_adv" | grep -A4 'Adv->start()' | grep -q 'BleSetGapName(AdvName);'; then
    echo "FAIL $GAPNAME_SRC: the GAP device name must be set AFTER Adv->start() - the server's start resets it to \"nimble\""
    gapname_fail=1
fi
if [ "$(grep -c 'NimBLEDevice::setDeviceName(' "$GAPNAME_SRC")" != 1 ]; then
    echo "FAIL $GAPNAME_SRC: NimBLEDevice::setDeviceName must have exactly one call site (BleSetGapName)"
    gapname_fail=1
fi
gapname_apply=$(sed -n '/^void AppBLESettingsApply()/,/^}/p' "$GAPNAME_SRC")
if ! printf '%s\n' "$gapname_apply" | grep -q 'BleSetGapName(Name);'; then
    echo "FAIL $GAPNAME_SRC: a rename must set the GAP device name too (a live session blocks the re-advertisement)"
    gapname_fail=1
fi
[ $gapname_fail = 0 ] && echo "PASS: 0x2A00 is set from the advertised name's string, after the server's start, and on rename"
fail=$((fail + gapname_fail))
echo

# The GPIO8 reset and the write rule, structural half. The sequencer's decision is host-tested above;
# what the device wires it to cannot be linked on the host (GPIO, NimBLE, the static memory), so it is
# asserted on the source:
#   - GPIO8 is the reset input and is not claimed by anything else;
#   - the input is an input with the pull-up, and the notification pin is only ever driven LOW or back
#     to an input - never HIGH, which a closed contact would short to ground;
#   - the button read is the GPIO2 line (!PinRead(LED_NOTIFICATION_PIN)), suppressed only while the
#     sequencer owns that pin (BleResetOwnsPin) - never routed through the GPIO8 sequencer, because a
#     contact on the reset pad is not a press of the button;
#   - the reset input is sampled on every pass with no gate on the LED driver: GPIO8 is its own pad,
#     so the notification LED cannot blind the reset;
#   - the pin is handed back to the notification driver (OnLEDStateChange) when the sequence ends;
#   - the boot brings the input up and the main loop services it once per pass;
#   - the `BLE Settings` write rule is BleWriteAllowed over the frame's own link plus the session flag,
#     and the old "USB only" rule is gone.
echo "### source guard: GPIO8 reset wired to the button, the LED and the stack restart; writes by link"
RST_SRC="src/Blocks/BleResetHold.h"
RSTPIN_SRC="src/Devices/Tamu_v2.0A/BleResetPin.h"
RSTBTN_SRC="src/Devices/Tamu_v2.0A/Button.h"
RSTMAIN_SRC="src/Devices/Tamu_v2.0A/Main.h"
RSTGLUE_SRC="src/Devices/Tamu_v2.0A/BleSettingsGlue.h"
rst_guard_fail=0

# The four numbers the card names, in the one header that owns them.
for pinned in \
    "#define BLE_RESET_IGNORE_MS 2000u" \
    "#define BLE_RESET_CLEAR_MS 10000u" \
    "#define BLE_RESET_BLINK_HALF_MS 250u" \
    "#define BLE_RESET_BLINK_COUNT 5u"; do
    if [ "$(grep -cF "$pinned" "$RST_SRC")" != 1 ]; then
        echo "FAIL $RST_SRC: '$pinned' is missing or duplicated (the timing table's own constant)"
        rst_guard_fail=1
    fi
done

# GPIO8: the reset input, and nothing else claims it.
if [ "$(grep -c 'BLE_RESET_PIN = GPIO_NUM_8' "$RSTPIN_SRC")" != 1 ]; then
    echo "FAIL $RSTPIN_SRC: the reset input must be GPIO8"
    rst_guard_fail=1
fi
if [ "$(grep -rn 'GPIO_NUM_8' src --include=*.h | grep -vc "$RSTPIN_SRC")" != 0 ]; then
    echo "FAIL: GPIO8 is claimed somewhere other than the reset input"
    rst_guard_fail=1
fi

# The pin's own use: input with the pull-up, and the LED only ever LOW or INPUT (never driven HIGH).
if [ "$(grep -c 'PinModeInputPullUp(BLE_RESET_PIN)' "$RSTPIN_SRC")" != 1 ]; then
    echo "FAIL $RSTPIN_SRC: the reset input must be an input with the pull-up"
    rst_guard_fail=1
fi
if [ "$(grep -c 'PinHigh(LED_NOTIFICATION_PIN)' "$RSTPIN_SRC")" != 0 ]; then
    echo "FAIL $RSTPIN_SRC: the notification pin must never be driven HIGH (a held contact would short it)"
    rst_guard_fail=1
fi
if [ "$(grep -c 'PinLow(LED_NOTIFICATION_PIN)' "$RSTPIN_SRC")" != 1 ] ||
   [ "$(grep -c 'PinModeInputPullUp(LED_NOTIFICATION_PIN)' "$RSTPIN_SRC")" != 1 ]; then
    echo "FAIL $RSTPIN_SRC: the LED phases must be exactly 'drive low = lit' and 'input pull-up = dark'"
    rst_guard_fail=1
fi
if [ "$(grep -c 'OnLEDStateChange(StaticBlockRegistry\[0\], 3' "$RSTPIN_SRC")" != 1 ]; then
    echo "FAIL $RSTPIN_SRC: the pin must be handed back to the notification driver when the sequence ends"
    rst_guard_fail=1
fi
if [ "$(grep -c 'AppBLEStackReset(Clear)' "$RSTPIN_SRC")" != 1 ]; then
    echo "FAIL $RSTPIN_SRC: the action must be the one stack restart (AppBLEStackReset)"
    rst_guard_fail=1
fi

# The button is read from GPIO2 and only SUPPRESSED while the sequencer drives that pin: the report
# must still come from the physical line, and nothing may route it through the GPIO8 sequencer.
if [ "$(grep -c '|| BleResetOwnsPin()' "$RSTBTN_SRC")" != 1 ] ||
   [ "$(grep -c '= !PinRead(LED_NOTIFICATION_PIN);' "$RSTBTN_SRC")" != 1 ]; then
    echo "FAIL $RSTBTN_SRC: ButtonUpdate must suppress while the sequencer owns the pin and otherwise read GPIO2 (!PinRead(LED_NOTIFICATION_PIN))"
    rst_guard_fail=1
fi
if [ "$(grep -rc 'BleResetButtonPressed' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: a GPIO8 contact is not a button press - nothing may report the button through the reset sequencer"
    rst_guard_fail=1
fi
# GPIO8 is a pad of its own: the reset input is sampled on every pass, never gated on the LED driver.
if [ "$(grep -c 'BleResetStep(BleResetState, PinRead(BLE_RESET_PIN), NowMs)' "$RSTPIN_SRC")" != 1 ] ||
   [ "$(grep -c 'Readable' "$RSTPIN_SRC")" != 0 ]; then
    echo "FAIL $RSTPIN_SRC: the reset input must be sampled unconditionally (GPIO8 is not the LED pin)"
    rst_guard_fail=1
fi

# Boot brings the input up; the main loop services it once per pass, after the button.
if [ "$(grep -c 'BleResetInit();' "$RSTMAIN_SRC")" != 1 ] ||
   [ "$(grep -c 'BleResetService();' "$RSTMAIN_SRC")" != 1 ]; then
    echo "FAIL $RSTMAIN_SRC: the reset input must be set up once and serviced once per pass"
    rst_guard_fail=1
fi
btn_line=$(grep -n 'ButtonUpdate();' "$RSTMAIN_SRC" | head -1 | cut -d: -f1)
svc_line=$(grep -n 'BleResetService();' "$RSTMAIN_SRC" | head -1 | cut -d: -f1)
if [ -z "$btn_line" ] || [ -z "$svc_line" ] || [ "$svc_line" -le "$btn_line" ]; then
    echo "FAIL $RSTMAIN_SRC: the reset must be serviced after ButtonUpdate in the same loop pass"
    rst_guard_fail=1
fi

# The write rule: the frame's own link plus the session flag, and no USB-only shortcut left.
if [ "$(grep -c 'BleWriteAllowed(AppFrameCameOverUsb(), AppFrameCameOverBle(), AppBLELinkSecured())' "$RSTGLUE_SRC")" != 1 ]; then
    echo "FAIL $RSTGLUE_SRC: BleBlockWritable must ask BleWriteAllowed with the frame's link and the session flag"
    rst_guard_fail=1
fi
if [ "$(grep -c 'return AppFrameCameOverUsb();' "$RSTGLUE_SRC")" != 0 ]; then
    echo "FAIL $RSTGLUE_SRC: the USB-only write rule is back"
    rst_guard_fail=1
fi
[ $rst_guard_fail = 0 ] && echo "PASS: GPIO8 times the reset, the button is suppressed through it, the LED is handed back, writes are decided by the link"
fail=$((fail + rst_guard_fail))
echo

echo "### native app-console guard tests (idle link writes the line, a busy one suppresses it - E67)"
build_run "appconsole" "appconsole_test.cpp"
echo

# Issues.md E67/E70: the bounded text ring for DeviceLog lines. The ring holds the last
# 32 lines (3,584 B RAM) with sequence numbers and overwrite accounting, readable via
# LogHandler CID 3/4. The wrap arithmetic and the "whole line or nothing" encoding rule
# are what make the host read trustworthy.
echo "### native log text ring tests (bounded defer ring, wrap arithmetic, whole-line encoding)"
build_run "logtext" "logtext_test.cpp"
echo

# t_7a1870db round 2 (E75). The TX ring's indexes are 16-bit free-running counters, and 65536 is
# not a multiple of the 24 KiB ring, so a position taken from a wider sum lands 16384 bytes away
# from where the writer put it. The model here drives the real header through twelve back-to-back
# whole-file replies across the counter wrap (both link chunk sizes) and must deliver every byte;
# the same model with the pre-fix `(Tail + Count) % SIZE` expression must fail, so the defect
# stays pinned and the helper is not "simplified" back.
echo "### native TX ring geometry tests (a whole reply survives the 16-bit counter wrap - E75)"
build_run "txring" "txring_test.cpp"
echo

# t_367f86d0 round 2, structural half. Two rules the radio code owns, neither of which the host can
# link (AppBLE.h pulls NimBLE, the host task and NVS), asserted on the source:
#   - a link's security deadline comes from the policy, not from one fixed figure: a passkey pairing
#     is a person typing six digits, so the 5 s budget that suits Just Works dropped it mid-pairing;
#   - a passkey change revokes the bonds it invalidates. A phone reconnecting with a bond made under
#     the old code comes up encrypted and bonded but NOT authenticated, which the connect gate
#     refuses forever, so the change has to forget the store - at the write (policy applied) AND at
#     radio start (the passkey can be changed while the radio is off, where the store is unreachable).
echo "### source guard: policy-shaped secure deadline, and a passkey change revokes its bonds"
APPBLE_SRC="src/Devices/Tamu_v2.0A/AppBLE.h"
BLESTORE_SRC="src/Devices/Tamu_v2.0A/BlePasskeyStore.h"
blessec_guard_fail=0

# The fixed 5 s deadline is gone, and onConnect grants the budget the policy selects.
if [ "$(grep -c 'BLE_SECURE_DEADLINE_MS' "$APPBLE_SRC")" != 0 ]; then
    echo "FAIL $APPBLE_SRC: the single fixed secure deadline is back (it must come from the policy)"
    blessec_guard_fail=1
fi
connect_body=$(sed -n '/void onConnect(NimBLEServer/,/^    }$/p' "$APPBLE_SRC")
# t_44676a52: the arming moved into BleArmSecureDeadline (so every refusal path arms it too), so the
# budget is granted through that one helper - and the deadline arithmetic lives there with it.
if ! printf '%s\n' "$connect_body" | grep -q 'BleArmSecureDeadline(ConnInfo.getConnHandle(), BleSecureBudgetMs(Policy), Policy.Mitm);' ||
   ! grep -q 'BleSecureDeadlineMs   = TimeFromBoot() + BudgetMs;' "$APPBLE_SRC"; then
    echo "FAIL $APPBLE_SRC: onConnect must grant the policy's budget (BleSecureBudgetMs)"
    blessec_guard_fail=1
fi
# ... and the drop says which case it was, so a dropped passkey pairing is not silent.
if ! sed -n '/^void AppBLETick()/,/^}/p' "$APPBLE_SRC" | grep -q 'the code was not entered'; then
    echo "FAIL $APPBLE_SRC: the secure-deadline drop must name the passkey case"
    blessec_guard_fail=1
fi

# The bond revocation is reached from both places a passkey can change, and it really forgets.
apply_body=$(sed -n '/^void AppBLEApplySecurityPolicy()/,/^}/p' "$APPBLE_SRC")
if ! printf '%s\n' "$apply_body" | grep -q 'AppBLEEnforceBondPolicy();'; then
    echo "FAIL $APPBLE_SRC: AppBLEApplySecurityPolicy must revoke bonds the new passkey invalidates"
    blessec_guard_fail=1
fi
radio_body=$(sed -n '/^static bool AppBLERadioStart()/,/^}/p' "$APPBLE_SRC")
if ! printf '%s\n' "$radio_body" | grep -q 'AppBLEEnforceBondPolicy();'; then
    echo "FAIL $APPBLE_SRC: the radio start must apply a passkey change made while the radio was down"
    blessec_guard_fail=1
fi
enforce_body=$(sed -n '/^bool AppBLEEnforceBondPolicy()/,/^}/p' "$APPBLE_SRC")
if ! printf '%s\n' "$enforce_body" | grep -q 'AppBLEForgetAllBonds();'; then
    echo "FAIL $APPBLE_SRC: AppBLEEnforceBondPolicy must forget the invalidated bonds"
    blessec_guard_fail=1
fi
# The stamp of "which code the bonds were made under" has to be persistent: a passkey can be changed
# with the radio off, and the store cannot be touched then.
if [ "$(grep -c 'nvs_set_blob(H, BLE_BOND_EPOCH_NVS_KEY' "$BLESTORE_SRC")" != 1 ]; then
    echo "FAIL $BLESTORE_SRC: the bond-policy stamp must be written to NVS"
    blessec_guard_fail=1
fi

# t_df5c6520: the epoch is stamped only when the store is actually EMPTY after the delete. Stamping
# regardless of the outcome records a surviving bond as made under the current code, so the next
# AppBLEEnforceBondPolicy finds them equal and never retries - the phone a passkey change was meant
# to free stays locked out. Checked structurally (brace depth, not a literal snippet) so a re-ment
# of the body cannot sneak the stamp back out of the guard:
#   - the count the guard tests is read back with getNumBonds() AFTER deleteAllBonds();
#   - every stamp (memcpy into BleBondEpoch / BleBondEpochSave) sits inside an `if (<that count> == 0)`
#     block that comes after the delete;
#   - a surviving-count log line exists, so the operator sees why the retry is coming.
forget_body=$(sed -n '/^bool AppBLEForgetAllBonds()/,/^}/p' "$APPBLE_SRC")
forget_verdict=$(printf '%s\n' "$forget_body" | awk '
    BEGIN { depth = 0; del = 0; guard_line = 0; guard_depth = -1; guard_pending = 0;
            bad = 0; stamps = 0; counted = 0; n = 0 }
    {
        n++
        line = $0
        # The opening brace of the guard, on its own line (Allman style in this file).
        if (guard_pending && line ~ /^[ \t]*\{[ \t]*$/) {
            guard_depth = depth + 1; guard_line = n; guard_pending = 0
        }
        if (del > 0 && match(line, /^[ \t]*if \([A-Za-z_][A-Za-z0-9_]* == 0\)[ \t]*$/)) {
            v = line; sub(/^[ \t]*if \(/, "", v); sub(/ == 0\).*$/, "", v)
            if ((v in readback) && readback[v] > del) guard_pending = 1
        }
        if (match(line, /[A-Za-z_][A-Za-z0-9_]*[ \t]*=[ \t]*NimBLEDevice::getNumBonds\(\)/)) {
            v = substr(line, RSTART, RLENGTH); sub(/[ \t]*=.*$/, "", v); readback[v] = n
        }
        if (line ~ /NimBLEDevice::deleteAllBonds\(\)/) del = n
        if (line ~ /memcpy\(BleBondEpoch/ || line ~ /BleBondEpochSave\(BleBondEpoch\)/) {
            stamps++
            if (guard_depth < 0 || depth < guard_depth || n < guard_line) bad = 1
        }
        if (n > del && del > 0 && line ~ /bond\(s\)/ && line ~ /%d/) counted = 1
        o = gsub(/\{/, "{", line); c = gsub(/\}/, "}", line); depth += o - c
    }
    END {
        if (del == 0) print "the function no longer calls deleteAllBonds()"
        else if (guard_depth < 0) print "no `if (<count> == 0)` guard on a count read back after the delete"
        else if (guard_line <= del) print "the empty-store guard sits before the delete"
        else if (bad) print "a stamp sits outside the empty-store guard"
        else if (stamps < 2) print "the store is no longer stamped at all"
        else if (!counted) print "a surviving store is not logged with its count"
        else print "ok"
    }')
if [ "$forget_verdict" != "ok" ]; then
    echo "FAIL $APPBLE_SRC: a failed bond forget must leave the epoch alone - $forget_verdict"
    blessec_guard_fail=1
fi
[ $blessec_guard_fail = 0 ] && echo "PASS: deadline from the policy, passkey change revokes its bonds (stamp in NVS), and a failed forget is not stamped"
fail=$((fail + blessec_guard_fail))
echo

# t_1b380cee (Issues.md E65), structural half: `ble_gap_unpair()` refuses with `BLE_HS_EBUSY` while
# advertising or discovery is active, and since E64 this device advertises whenever no session is up
# - which is the state a USB `Action = 1` arrives in. So the forget itself has to take the
# advertisement down for the call, and the tick has to put it back. On the source because AppBLE.h
# pulls NimBLE, the host task and NVS (the host cannot link it). What must hold:
#   - the stop comes BEFORE deleteAllBonds(): a stop after it is no stop at all, the unpair has
#     already been refused;
#   - both the stop and the restart are gated on an advertisement that is actually up, so the paths
#     that never needed one (a live link, a disabled radio) lose nothing;
#   - the restart request (`BleAdvStateApplied = false`) comes AFTER the delete, and it is what makes
#     AppBLETick rebuild the advertisement - a forget that leaves it stopped takes the device off
#     the air for good, which is the opposite of E64's rule.
echo "### source guard: a bond forget works on an idle, advertising device (E65)"
e65_guard_fail=0
forget_body=$(sed -n '/^bool AppBLEForgetAllBonds()/,/^}/p' "$APPBLE_SRC")
adv_stop_line=$(printf '%s\n' "$forget_body" | grep -n 'Adv->stop()' | head -1 | cut -d: -f1)
del_line=$(printf '%s\n' "$forget_body" | grep -n 'NimBLEDevice::deleteAllBonds()' | head -1 | cut -d: -f1)
restart_line=$(printf '%s\n' "$forget_body" | grep -n 'BleAdvStateApplied = false;' | head -1 | cut -d: -f1)
if [ -z "$adv_stop_line" ] || [ -z "$del_line" ] || [ "$adv_stop_line" -ge "$del_line" ]; then
    echo "FAIL $APPBLE_SRC: the advertisement must be stopped BEFORE deleteAllBonds() (the unpair refuses on the air, E65)"
    e65_guard_fail=1
fi
if [ -z "$restart_line" ] || [ "$restart_line" -le "$del_line" ]; then
    echo "FAIL $APPBLE_SRC: the advertisement must be requested back AFTER the delete (BleAdvStateApplied = false)"
    e65_guard_fail=1
fi
if [ "$(printf '%s\n' "$forget_body" | grep -c 'if (AdvWasUp')" -lt 2 ]; then
    echo "FAIL $APPBLE_SRC: the stop and the restart must both be gated on an advertisement that is up"
    e65_guard_fail=1
fi
if ! printf '%s\n' "$forget_body" | grep -q 'Adv->isAdvertising()'; then
    echo "FAIL $APPBLE_SRC: the forget must ask the stack whether advertising is up, not assume it"
    e65_guard_fail=1
fi
[ $e65_guard_fail = 0 ] && echo "PASS: the bond forget clears the air first, then asks the tick to rebuild the advertisement"
fail=$((fail + e65_guard_fail))
echo

# t_c1376256 (Issues.md E68), structural half. The revoke is only a revoke if three things hold, and
# each of them failed once on the rig or in review:
#   - a passkey write that does not CHANGE the code revokes nothing (the epoch comparison decides,
#     not "was the write accepted"), and it must not drop a live session either: the old drop test
#     was `Policy.Mitm`, which is true for a re-written passkey and disconnected a good session;
#   - a real change drops whatever link is up, whichever direction the code moved - passkey ->
#     `000000` left MITM off and kept the old peer's session over a bond the same apply deleted;
#   - the epoch is never stamped from `onAuthenticationComplete`: a bond made under an old code
#     still authenticates from its stored LTK, and stamping on that reconnect erased the mismatch
#     the boot-time retry depends on (the rig observed exactly this, Issues.md E65).
echo "### source guard: a passkey write revokes only a changed code, and drops its live link (E68)"
e68_guard_fail=0
apply_body=$(sed -n '/^void AppBLEApplySecurityPolicy()/,/^}/p' "$APPBLE_SRC")
revoked_var=$(printf '%s\n' "$apply_body" | sed -n 's/.*bool \([A-Za-z_][A-Za-z0-9_]*\) = AppBLEEnforceBondPolicy();.*/\1/p' | head -1)
if [ -z "$revoked_var" ]; then
    echo "FAIL $APPBLE_SRC: the policy apply must take the revocation decision (a no-op write revokes nothing)"
    e68_guard_fail=1
fi
# The drop is gated on that decision - never on the MITM bit of the policy just applied.
if printf '%s\n' "$apply_body" | grep -q 'if (Policy.Mitm'; then
    echo "FAIL $APPBLE_SRC: the session drop is gated on the new policy, not on the code having changed (E68)"
    e68_guard_fail=1
fi
revoke_line=$(printf '%s\n' "$apply_body" | grep -n '= AppBLEEnforceBondPolicy();' | head -1 | cut -d: -f1)
drop_line=$(printf '%s\n' "$apply_body" | grep -n 'BleDropLink(StaticBleLatch.Session, "passkey changed under it");' | head -1 | cut -d: -f1)
if [ -z "$drop_line" ] || [ -z "$revoke_line" ] || [ "$drop_line" -le "$revoke_line" ]; then
    echo "FAIL $APPBLE_SRC: a changed passkey must drop the live session after revoking its bonds (E68)"
    e68_guard_fail=1
elif ! printf '%s\n' "$apply_body" | sed -n "${revoke_line},${drop_line}p" | grep -q "if ($revoked_var &&"; then
    echo "FAIL $APPBLE_SRC: the session drop must be gated on '$revoked_var' (the revocation decision)"
    e68_guard_fail=1
fi
# The decision itself is host-tested (ble_settings_test.cpp); the device must ask it, not re-derive
# it with a memcmp of its own.
if ! printf '%s\n' "$enforce_body" | grep -q 'BleBondsInvalidated(BleBondEpochKnown'; then
    echo "FAIL $APPBLE_SRC: AppBLEEnforceBondPolicy must decide with BleBondsInvalidated (host-tested)"
    e68_guard_fail=1
fi
# A reconnect must never re-stamp the epoch.
auth_body=$(sed -n '/void onAuthenticationComplete/,/^    }$/p' "$APPBLE_SRC")
if printf '%s\n' "$auth_body" | grep -q 'AppBLEBondEpochStamp'; then
    echo "FAIL $APPBLE_SRC: onAuthenticationComplete re-stamps the bond epoch - a reconnect with a stale bond would silence the retry (E68)"
    e68_guard_fail=1
fi
# ... and the two places that may stamp are the empty store after a forget and the nothing-to-revoke
# case in the enforce path.
if [ "$(grep -c 'BleBondEpochSave(BleBondEpoch)' "$APPBLE_SRC")" != 2 ]; then
    echo "FAIL $APPBLE_SRC: the bond epoch may only be written where the store is wholly under the current code (forget + enforce)"
    e68_guard_fail=1
fi
[ $e68_guard_fail = 0 ] && echo "PASS: a changed passkey revokes the bonds and drops the link; a no-op write does neither; a reconnect never re-stamps"
fail=$((fail + e68_guard_fail))
echo

# E64 ruling C (owner, 2026-10-28), with E66 (2026-10-28) on top: advertising is ONE condition - no
# live connection - and does not depend on the bond store or on a window. Who may HOLD A SESSION is
# the separate rule, and E66 moved it out of the controller: the accept list is matched against the
# address the peer uses on the air, so a phone under LE privacy (a rotating RPA the controller
# resolves for the connection but not for the filter) is dropped by the very list that exists to
# admit it. AppBLE.h therefore uses no accept list at all. AppBLE.h cannot be linked on the host
# (NimBLE, the host task, NVS), so the rules are asserted on the source. What must hold:
#   - advertising is wanted whenever the radio is up and enabled, with NO bond or window term;
#   - no advertising filter policy is set anywhere, and the accept list is never programmed (E66);
#   - a new bond may only be made inside a pairing window or while the store is empty, decided per
#     link (BleBondingAllowed) and handed to the stack before the security procedure starts - so a
#     stranger cannot pair outside a window and come back bonded;
#   - the session gate refuses a link that is encrypted and bonded but is NOT one of the bonds from
#     before the link (BleSessionAllowed), and forgets the bond such a link made;
#   - the SAME question is asked at the link, before the security procedure (BleConnectRefused, E73),
#     so a peer that could never be admitted never starts a pairing - no OS dialog, no wasted attempt;
#   - the advertisement is rebuilt when it has to start and only dropped when the radio is off.
echo "### source guard: advertising runs whenever no device is connected - window, bonds or none (E64 C/E66)"
adv_guard_fail=0

advwanted_body=$(sed -n '/^static bool BleAdvWanted()/,/^}/p' "$APPBLE_SRC")
if ! printf '%s\n' "$advwanted_body" | grep -q 'return BleRadioUp && BleEnabled;' ||
   printf '%s\n' "$advwanted_body" | grep -Eq 'AppBLEWindowOpen|BondCount'; then
    echo "FAIL $APPBLE_SRC: BleAdvWanted must be radio-up && enabled - no window or bond term"
    adv_guard_fail=1
fi

# E66: no accept list, in either direction. Nothing may set an advertising filter policy (the
# controller matches the list against the on-air address), and nothing may program the white list.
if [ "$(grep -c 'setScanFilter' "$APPBLE_SRC")" != 0 ]; then
    echo "FAIL $APPBLE_SRC: an advertising filter policy is set again - it drops an LE-privacy peer (E66)"
    adv_guard_fail=1
fi
if [ "$(grep -c 'whiteList' "$APPBLE_SRC")" != 0 ]; then
    echo "FAIL $APPBLE_SRC: the accept list is programmed again - nothing may filter on it (E66)"
    adv_guard_fail=1
fi

# The admission rule itself (Blocks/BleAdmissionPolicy.h) is driven by ble_admission_test.cpp; what
# is asserted here is that the radio code asks it, at the two points that matter.
connect_body=$(sed -n '/void onConnect(NimBLEServer/,/^    }$/p' "$APPBLE_SRC")
if ! printf '%s\n' "$connect_body" | grep -q 'AppBLELinkBondSnapshot();' ||
   ! printf '%s\n' "$connect_body" | grep -q 'NimBLEDevice::setSecurityAuth(!BleLinkBondingClosed, Policy.Mitm, true);'; then
    echo "FAIL $APPBLE_SRC: onConnect must snapshot the store and decide whether this link may bond"
    adv_guard_fail=1
fi
# ... and the snapshot comes before the security procedure, or it would describe a store the link
# has already changed.
snapshot_line=$(printf '%s\n' "$connect_body" | grep -n 'AppBLELinkBondSnapshot();' | head -1 | cut -d: -f1)
bonding_line=$(printf '%s\n' "$connect_body" | grep -n 'setSecurityAuth(!BleLinkBondingClosed' | head -1 | cut -d: -f1)
init_line=$(printf '%s\n' "$connect_body" | grep -n 'ble_gap_security_initiate' | head -1 | cut -d: -f1)
if [ -z "$snapshot_line" ] || [ -z "$bonding_line" ] || [ -z "$init_line" ] ||
   [ "$snapshot_line" -ge "$bonding_line" ] || [ "$bonding_line" -ge "$init_line" ]; then
    echo "FAIL $APPBLE_SRC: the snapshot must be taken first, then the bonding rule, then security"
    adv_guard_fail=1
fi

# E73: the same rule is asked at the LINK, before the security procedure. Asking it only in
# onAuthenticationComplete lets a phone that can never be admitted be walked through a pairing - the
# stack sends a Security Request, the OS raises its pairing dialog, the pairing completes without a
# bond and the link is dropped at the end, which is what the owner saw from his phone. The gate is
# BleConnectRefused (host-tested above) and it must come BEFORE ble_gap_security_initiate.
refuse_line=$(printf '%s\n' "$connect_body" | grep -n 'if (BleConnectRefused(' | head -1 | cut -d: -f1)
if [ -z "$refuse_line" ]; then
    echo "FAIL $APPBLE_SRC: onConnect must refuse an inadmissible peer at the link (BleConnectRefused, E73)"
    adv_guard_fail=1
elif [ -z "$init_line" ] || [ "$refuse_line" -ge "$init_line" ]; then
    echo "FAIL $APPBLE_SRC: the connect-time refusal must come BEFORE ble_gap_security_initiate - otherwise the peer is shown a pairing prompt it cannot complete (E73)"
    adv_guard_fail=1
fi
# ... and it must not be narrowed by address type again: a phone under LE privacy connects from a
# private address, which is exactly the case the owner saw the pairing dialog in. The identity the
# controller resolved is what the store is asked about (BlePeerWasBonded).
if printf '%s\n' "$connect_body" | grep -q 'getType() & 0x01'; then
    echo "FAIL $APPBLE_SRC: the connect-time refusal is narrowed by address type again - an LE-privacy peer then reaches the pairing exchange (E73)"
    adv_guard_fail=1
fi

# The session gate: a link that is encrypted and bonded is still refused when the peer is not one of
# the bonds this link found, and the bond it made is forgotten in the same callback.
auth_body=$(sed -n '/void onAuthenticationComplete(NimBLEConnInfo &ConnInfo)/,/^    }$/p' "$APPBLE_SRC")
if ! printf '%s\n' "$auth_body" | grep -q 'BleSessionAllowed(AppBLEWindowOpen(), BleLinkBondCount,'; then
    echo "FAIL $APPBLE_SRC: onAuthenticationComplete must gate the session on BleSessionAllowed"
    adv_guard_fail=1
fi
if ! printf '%s\n' "$auth_body" | grep -q 'NimBLEDevice::deleteBond(ConnInfo.getIdAddress())'; then
    echo "FAIL $APPBLE_SRC: a bond made on a refused link must be forgotten"
    adv_guard_fail=1
fi

tick_body=$(sed -n '/^void AppBLETick()/,/^}/p' "$APPBLE_SRC")
if ! printf '%s\n' "$tick_body" | grep -q 'if (BleAdvRestart && !BleConnected && AdvWanted)'; then
    echo "FAIL $APPBLE_SRC: the deferred restart must follow the advertising rule, not the window"
    adv_guard_fail=1
fi
# ... and the only stop left in the tick is the radio being switched off.
if [ "$(printf '%s\n' "$tick_body" | grep -c -- '->stop()')" != 1 ] ||
   [ "$(printf '%s\n' "$tick_body" | grep -c 'advertising stopped: the radio is disabled')" != 1 ] ||
   printf '%s\n' "$tick_body" | grep -q 'advertising stopped: no window and no bond stored'; then
    echo "FAIL $APPBLE_SRC: the tick may only stop advertising when the radio is disabled"
    adv_guard_fail=1
fi
# Nothing re-aims a filter and nothing mirrors the store into the controller any more (E66).
if printf '%s\n' "$tick_body" | grep -Eq 'ConnectFilterWhitelistOnly|SyncBleWhitelist|WhitelistOnly'; then
    echo "FAIL $APPBLE_SRC: the tick re-aims a connect filter that no longer exists (E66)"
    adv_guard_fail=1
fi

[ $adv_guard_fail = 0 ] && echo "PASS: advertising runs whenever no device is connected; the session gate admits the bonded peer with no window and refuses a stranger"
fail=$((fail + adv_guard_fail))
echo

# The E66 "last judged link" read-out (fields 9..11 of the block) is GONE: the owner simplified the
# block to six fields on 2026-10-29, and the link record went with them. Its source guard is removed
# with it; what stays host-tested is the admission rule itself (ble_admission_test.cpp) and that the
# radio asks it (the guard above).

# t_c1a0678e (Issues.md E69), structural half: the automatic pairing window follows an EVENT, not a
# reading of the bond store. Measured on the rig: a peer that presents a bonded identity and asks to
# pair makes the vendored stack delete that bond (NimBLEServer.cpp, BLE_GAP_EVENT_REPEAT_PAIRING ->
# ble_store_util_delete_peer + RETRY, before any application callback), and the then-empty store used
# to make AppBLETick open 300 s of window in which any peer that pairs is admitted - a locked device
# could be made to offer itself. The rule now lives in Blocks/BleWindowPolicy.h and is driven by
# ble_window_test.cpp; this asserts the radio code goes through it, at exactly the two owner events
# (the radio starting with no bond, an explicit forget that emptied the store) and nowhere else. The
# guard is its own script so it can be re-run against the pre-fix source and watched to FAIL:
#   bash test/native/ble_window_guard.sh src/Devices/Tamu_v2.0A/AppBLE.h
echo "### source guard: the automatic window follows an owner event, never 'the store reads empty' (E69)"
if bash "$ROOT/test/native/ble_window_guard.sh" "$APPBLE_SRC"; then
    :
else
    fail=$((fail + 1))
fi
echo

# Issues.md E67, route (d) (owner ruling 2026-10-28, "D is sufficient"). The console copy is
# suppressed while the USB link is BUSY, not while a cable is ATTACHED: `AppInterface.Connected`
# is true ~0.4 s after a reset whenever a host merely holds the port, which is why a rig session
# read the boot banner only. Log.h and the device USB glue cannot be linked on the host (esp_log.h,
# the USJ driver), so the guard's shape is asserted on the source; the guard script re-runs against
# the pre-fix header and is watched to FAIL:
#   bash test/native/log_guard.sh src/Devices/Tamu_v2.0A/Log.h src/Devices/Tamu_v2.0A/AppUSB.h \
#       src/Core/Functions/AppConsole.h
echo "### source guard: the console copy follows the USB link being idle, not a cable being attached (E67)"
APPUSB_SRC="src/Devices/Tamu_v2.0A/AppUSB.h"
APPCONSOLE_SRC="src/Core/Functions/AppConsole.h"
if bash "$ROOT/test/native/log_guard.sh" "src/Devices/Tamu_v2.0A/Log.h" "$APPUSB_SRC" "$APPCONSOLE_SRC"; then
    :
else
    fail=$((fail + 1))
fi
echo

echo "### native WiFi Settings tests (block table, write-only password, configuration-only State, field-8 bits)"
build_run "wifisettings" "wifi_settings_test.cpp"
echo

# t_ce642f02, structural half: the WiFi Settings block is a compile-in option (absent when off), its
# password is a secret that must never reach the register file, and every write is gated on the USB
# link. The registry, the dead-link gate and the write path all live in headers the host cannot link
# (they pull the board's static memory, the app interface and NVS), so the facts are asserted on the
# source:
#   - NO environment defines USE_WIFI_SETTINGS: the block is off by default, and off means absent
#     (no registry entry, so it cannot appear in an enumeration) rather than present-but-empty;
#   - the block's registry entry, and its two value spaces, exist only inside `#ifdef
#     USE_WIFI_SETTINGS` in the board's Main.h;
#   - the password's entry is a Trigger with NO Persistent flag (it lives in NVS, not `.SV`), and the
#     glue never copies the text into the volatile register buffer - the field reads back empty;
#   - the write rule is `AppFrameCameOverUsb()`, not "which links are up", and all three writable
#     fields go through it;
#   - System field 8 is built from AppActiveBits (both bits may be set), and the old single-value
#     `AppActive` enum is gone.
echo "### source guard: WiFi Settings is an option (absent when off), write-only password, USB-only writes"
WIFI_BLOCK_SRC="src/Blocks/WifiSettings.h"
WIFI_STORE_SRC="src/Devices/Tamu_v2.0A/WifiPasswordStore.h"
WIFI_GLUE_SRC="src/Devices/Tamu_v2.0A/WifiSettingsGlue.h"
WIFI_MAIN_SRC="src/Devices/Tamu_v2.0A/Main.h"
APPACT_READ_SRC="src/Core/Services/RegisterRead.h"
PIO_SRC="platformio.ini"
wifi_guard_fail=0

# Default off, every environment: no uncommented `-D USE_WIFI_SETTINGS` anywhere in platformio.ini.
if [ "$(grep -cE '^[[:space:]]*-D[[:space:]]+USE_WIFI_SETTINGS' "$PIO_SRC")" != 0 ]; then
    echo "FAIL $PIO_SRC: USE_WIFI_SETTINGS must stay off in every shipped env (it is a compile-in option)"
    wifi_guard_fail=1
fi

# The block is registered exactly once, inside the flag, and so are its two value spaces.
reg_body=$(sed -n '/^const StaticBlockDescriptor StaticBlockRegistry\[\] = {/,/^ *};/p' "$WIFI_MAIN_SRC")
if [ "$(printf '%s\n' "$reg_body" | grep -c '&WifiSettingsSchema')" != 1 ]; then
    echo "FAIL $WIFI_MAIN_SRC: the WiFi Settings block must be registered exactly once"
    wifi_guard_fail=1
fi
if ! printf '%s\n' "$reg_body" | grep -q '^#ifdef USE_WIFI_SETTINGS'; then
    echo "FAIL $WIFI_MAIN_SRC: the registry entry must be guarded - with the flag off the block is ABSENT"
    wifi_guard_fail=1
fi
if [ "$(grep -c 'WifiSettingsPersistent WifiSet' "$WIFI_MAIN_SRC")" != 1 ] ||
   [ "$(grep -c 'WifiSettingsVolatile WifiSet' "$WIFI_MAIN_SRC")" != 1 ]; then
    echo "FAIL $WIFI_MAIN_SRC: both value spaces must carry the block (behind the same flag)"
    wifi_guard_fail=1
fi

# The password: a Trigger and NOT persistent (a Persistent field would be mirrored into `.SV`, in the
# storage partition the Storage service streams out by name), and the text goes to NVS.
if ! grep -q 'DataType::Text, WIFI_PASSWORD_LEN, (uint8_t)ValueTrigger' "$WIFI_BLOCK_SRC"; then
    echo "FAIL $WIFI_BLOCK_SRC: the password entry must be a plain Trigger (no ValuePersistent)"
    wifi_guard_fail=1
fi
if ! grep -q 'MakeFieldKey(WIFI_SET_FIELD_PASSWORD, 0), OnWifiPasswordWrite' "$WIFI_BLOCK_SRC"; then
    echo "FAIL $WIFI_BLOCK_SRC: the password write must reach its trigger"
    wifi_guard_fail=1
fi
if [ "$(grep -c 'nvs_set_blob' "$WIFI_STORE_SRC")" != 1 ]; then
    echo "FAIL $WIFI_STORE_SRC: the password must be stored with one nvs_set_blob (NVS, not the register file)"
    wifi_guard_fail=1
fi
# Nothing may copy the text back into the register buffer: the field is write-only.
if [ "$(grep -cE '(memcpy|strncpy|strcpy)\((Vol|StaticVol)\.WifiSet\.Password' "$WIFI_GLUE_SRC")" != 0 ] ||
   [ "$(grep -c 'Vol->Password' "$WIFI_GLUE_SRC")" != 1 ]; then
    echo "FAIL $WIFI_GLUE_SRC: the password buffer may only be cleared (one memset), never filled"
    wifi_guard_fail=1
fi

# Who may write: the real link the frame arrived on, and every writable field goes through it.
if [ "$(grep -c 'return AppFrameCameOverUsb();' "$WIFI_GLUE_SRC")" != 1 ]; then
    echo "FAIL $WIFI_GLUE_SRC: the write rule must be the frame's own link (AppFrameCameOverUsb)"
    wifi_guard_fail=1
fi
if [ "$(grep -c 'if (!WifiBlockWritable())' "$WIFI_GLUE_SRC")" != 3 ]; then
    echo "FAIL $WIFI_GLUE_SRC: Enabled, SSID and Password must each be gated on WifiBlockWritable"
    wifi_guard_fail=1
fi

# System field 8: both interface bits, and the old single-value enum is gone.
if [ "$(grep -c 'AppActiveBits::Of(AppUSBActive(), AppBLEActive())' "$APPACT_READ_SRC")" != 1 ]; then
    echo "FAIL $APPACT_READ_SRC: field 8 must be composed from AppActiveBits (USB and BLE can both be set)"
    wifi_guard_fail=1
fi
if [ "$(grep -rc 'AppActive::' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: the old single-value AppActive enum is back (field 8 is a bit field now)"
    wifi_guard_fail=1
fi
[ $wifi_guard_fail = 0 ] && echo "PASS: option off by default, password write-only in NVS, writes USB-only, field 8 a bit field"
fail=$((fail + wifi_guard_fail))
echo

# t_e57a9667, structural half: RegisterGetByBlockInfo and the script read instruction both pull the
# packet/register/device layer, so the host cannot link them. The facts the three cases depend on
# are asserted on the source instead:
#   - the copy accessor refuses a row with no bytes BEFORE it copies anything (asking
#     ValueReadable, the shared read-side predicate the native test drives), so a size-0 row is a
#     failed access - never a 0-length value handed to the reader's assignment;
#   - the read instruction carries SCRIPT_ERR_REGISTER for that failed access, from the one
#     RegisterGetByBlockInfo call in its block;
#   - it still returns the assignment's own error, so a genuine type mismatch ("short Number rows"
#     and any other decode failure) stays SCRIPT_ERR_TYPE rather than being folded into REGISTER.
echo "### source guard: an empty row fails the access, a bad type still fails the assignment"
DISPATCH_SRC="src/Core/Services/RegisterDispatch.h"
EXEC_SRC="src/Core/Services/ScriptExec.h"
read_block=$(sed -n '/case SCRIPT_OP_SERVICE_REG_READ: {/,/case SCRIPT_OP_SERVICE_REG_WRITE: {/p' "$EXEC_SRC")
regread_fail=0
if [ "$(grep -c 'if (!ValueReadable(Meta)) return false;' "$DISPATCH_SRC")" != 1 ]; then
    echo "FAIL $DISPATCH_SRC: the copy accessor must refuse a size-0 row exactly once (ValueReadable)"
    regread_fail=1
fi
guard_line=$(grep -n 'if (!ValueReadable(Meta)) return false;' "$DISPATCH_SRC" | cut -d: -f1)
copy_line=$(grep -n 'memcpy(Vbuf, Fr.Data, Meta.Size);' "$DISPATCH_SRC" | cut -d: -f1)
if [ -z "$guard_line" ] || [ -z "$copy_line" ] || [ "$guard_line" -ge "$copy_line" ]; then
    echo "FAIL $DISPATCH_SRC: the ValueReadable guard must precede the copy, not follow it"
    regread_fail=1
fi
if [ "$(printf '%s\n' "$read_block" | grep -c 'if (!RegisterGetByBlockInfo')" != 1 ]; then
    echo "FAIL $EXEC_SRC: the read block must resolve the register exactly once"
    regread_fail=1
fi
if [ "$(printf '%s\n' "$read_block" | grep -c 'SCRIPT_ERR_REGISTER')" != 1 ]; then
    echo "FAIL $EXEC_SRC: a failed read must carry SCRIPT_ERR_REGISTER (once, and not another code)"
    regread_fail=1
fi
if [ "$(printf '%s\n' "$read_block" | grep -c 'if (Err) return Err;')" != 1 ]; then
    echo "FAIL $EXEC_SRC: the read must still return the assignment's own error (a real type mismatch is TYPE)"
    regread_fail=1
fi
[ $regread_fail = 0 ] && echo "PASS: empty row => REGISTER (guarded before the copy), bad type => the assignment's error"
fail=$((fail + regread_fail))
echo

echo "### native subscription-keepalive tests (rows never expire; unanswered installs retry fast, capped)"
build_run "lease" "lease_test.cpp"
echo

echo "### native edge-counter tests (the counter IS the payload, parity is the counter's level, the pulse)"
build_run "edgecounter" "edge_counter_test.cpp" -DUSE_SUB_REQUEST
echo

echo "### native edge-ack tests (an edge update is confirmed; an unacked counter is re-sent, not dropped)"
build_run "edgeack" "edge_ack_test.cpp" -DUSE_SUB_REQUEST
echo

echo "### native renewal-contract tests (a renewal extends the timeouts and nothing else)"
build_run "renewal" "renewal_test.cpp" -DUSE_SUB_REQUEST
echo

echo "### native button-latch tests (a tap shorter than the loop is still one press)"
build_run "buttonlatch" "button_latch_test.cpp"
echo

# t_25f04000, structural half: the device side of the button press capture cannot be linked on
# the host (it is a GPIO/EXTI register), so the facts the sampling decision depends on are
# asserted on the source:
#   - the DAS button reports through ButtonSample, the decision the native test drives - not a
#     second copy of `captured || pin low`;
#   - the hardware capture is consumed on the pass that reported it (INTFR written back), so one
#     caught edge is one press and a held press cannot be counted again;
#   - only the falling edge is armed (a press is the active-low edge), and the capture is armed
#     after the arming itself is discarded - otherwise the first pass can report a phantom press;
#   - it stays a polled capture: no ISR, no PFIC line, no interrupt enable - which is what keeps
#     it inside the DAS's remaining code space;
#   - the main loop still samples the block once per pass.
echo "### source guard: the DAS button reports the capture through ButtonSample and consumes it"
BTN_SRC="src/Devices/DAS_v0.1/Button.h"
MAIN_SRC="src/Devices/DAS_v0.1/Main.h"
btn_fail=0
if [ "$(grep -c 'ButtonSample(' "$BTN_SRC")" != 1 ]; then
    echo "FAIL $BTN_SRC: the block must report through ButtonSample exactly once"
    btn_fail=1
fi
if [ "$(grep -c 'EXTI->INTFR = DAS_BUTTON_EXTI' "$BTN_SRC")" != 2 ]; then
    echo "FAIL $BTN_SRC: the capture must be cleared on the pass that reported it and after arming"
    btn_fail=1
fi
consume_line=$(grep -n 'EXTI->INTFR = DAS_BUTTON_EXTI;' "$BTN_SRC" | tail -1 | cut -d: -f1)
init_line=$(grep -n 'void DasButtonInit()' "$BTN_SRC" | cut -d: -f1)
update_line=$(grep -n 'void DasButtonUpdate()' "$BTN_SRC" | cut -d: -f1)
arm_clear_line=$(grep -n 'EXTI->INTFR = DAS_BUTTON_EXTI;' "$BTN_SRC" | head -1 | cut -d: -f1)
if [ -z "$consume_line" ] || [ -z "$arm_clear_line" ] || [ -z "$init_line" ] || [ -z "$update_line" ]; then
    echo "FAIL $BTN_SRC: both clears (arm and consume) must be present, in DasButtonInit/DasButtonUpdate"
    btn_fail=1
elif [ "$arm_clear_line" -le "$init_line" ] || [ "$arm_clear_line" -ge "$update_line" ]; then
    echo "FAIL $BTN_SRC: the arming must clear the capture it latched, inside DasButtonInit"
    btn_fail=1
elif [ "$consume_line" -le "$update_line" ]; then
    echo "FAIL $BTN_SRC: the capture must be cleared on the pass that reported it (DasButtonUpdate)"
    btn_fail=1
fi
if [ "$(grep -c 'EXTI->FTENR |= DAS_BUTTON_EXTI' "$BTN_SRC")" != 1 ] ||
   [ "$(grep -c 'EXTI->RTENR' "$BTN_SRC")" != 0 ]; then
    echo "FAIL $BTN_SRC: only the falling edge may be armed (a press is the active-low edge)"
    btn_fail=1
fi
if [ "$(grep -cE 'EXTI->INTENR|NVIC_EnableIRQ|__enable_irq|EXTI7_0_IRQHandler' "$BTN_SRC")" != 0 ]; then
    echo "FAIL $BTN_SRC: the capture must stay polled - no ISR, no PFIC line, no interrupt enable"
    btn_fail=1
fi
if [ "$(grep -c 'DasButtonUpdate();' "$MAIN_SRC")" != 1 ]; then
    echo "FAIL $MAIN_SRC: the main loop must sample the button once per pass"
    btn_fail=1
fi
[ $btn_fail = 0 ] && echo "PASS: the button reports the latched edge through ButtonSample and consumes it"
fail=$((fail + btn_fail))
echo

# t_378cc55c, structural half: the two device sites that put the counter on the wire and read it back
# off again cannot be linked on the host (they pull the packet/register/device layer), so the facts
# the accounting depends on are asserted on the source itself:
#   - the provider lays out an edge payload ONLY through ProviderEdgePayload (one owner of the
#     layout), that payload is the counter alone (nothing is copied behind it), only for an edge
#     trigger, and the provider steps the counter through SubEdgeClassify (every level change counts,
#     so parity is the level);
#   - the requester reads the counter with SubEdgeCounterLoad and nothing else - there is no value
#     behind it (no `Payload + SUB_EDGE_COUNTER_SIZE`), and the counter is never written to the
#     target: the one write is the pulse value the state machine hands out (SubEdgeState::NextPass),
#     one byte, once per loop pass;
#   - every target write goes through the single WriteRequesterTarget (so a pulse cannot take a
#     different path than a live update);
#   - the two payload shapes are split on the length, and the value-only answer re-baselines;
#   - no level is derived for the target any more (no SubEdgeLevelByte anywhere): parity describes
#     the counter, and the value the requester writes is the pulse.
echo "### source guard: the counter is the whole payload, and the target takes a pulse, on both ends"
REQ_SRC="src/Core/Services/SubscriptionsRequester.h"
PROV_SRC="src/Core/Services/SubscriptionsProvider.h"
CTL_SRC="src/Core/Services/SubscriptionsControl.h"
edge_guard_fail=0
if [ "$(grep -c 'SubEdgeCounterStore' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: the provider must lay out the counter in exactly one place (ProviderEdgePayload)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'memcpy(TxFrame.Payload' "$PROV_SRC")" != 0 ]; then
    echo "FAIL $PROV_SRC: nothing may be appended behind the counter - it is the whole payload"
    edge_guard_fail=1
fi
if [ "$(grep -c 'return SUB_EDGE_COUNTER_SIZE;' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: the edge payload length must be the counter size and nothing more"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeClassify' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: the provider must count level changes through SubEdgeClassify (parity is the level)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeCounterStore' "$CTL_SRC")" != 0 ]; then
    echo "FAIL $CTL_SRC: the 0401 answer carries the value alone; it must not write a counter"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeCounterLoad' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: the counter must be read in exactly one place (the value-update path)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'Frame.Payload + SUB_EDGE_COUNTER_SIZE' "$REQ_SRC")" != 0 ]; then
    echo "FAIL $REQ_SRC: nothing may sit behind the counter - the update has no value bytes"
    edge_guard_fail=1
fi
if [ "$(grep -rc 'SubEdgeLevelByte' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: nothing may derive a level for the target any more - its value is the pulse"
    edge_guard_fail=1
fi
if [ "$(grep -c 'WriteRequesterTarget(Entry, &Value, 1)' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: there must be exactly one target write, and it must be the pulse value"
    edge_guard_fail=1
fi
if [ "$(grep -c 'Edge.NextPass()' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: the pulse must come from SubEdgeState::NextPass (one call per pass)"
    edge_guard_fail=1
fi
# One target writer: a replay and a live update must not be able to disagree about what may be written.
if [ "$(grep -c 'RegisterSetByBlockInfo' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: every target write must go through WriteRequesterTarget"
    edge_guard_fail=1
fi
if ! grep -q 'Len >= SUB_EDGE_COUNTER_SIZE' "$REQ_SRC"; then
    echo "FAIL $REQ_SRC: the push/answer split must be on the payload length (a push is the counter, no value byte)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'Edge.ResetBaseline()' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: the value-only answer must re-baseline the counter (once)"
    edge_guard_fail=1
fi
if [ "$(grep -rc 'SUB_EDGE_REPLAY_VALUE_MAX' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: no value bytes are retained for a replay any more - the level is derived from the counter"
    edge_guard_fail=1
fi
# The pulse has to be driven from the main loop, one pass at a time.
if ! grep -q 'SubscriptionsPulseTargets();' "$CTL_SRC"; then
    echo "FAIL $CTL_SRC: Tick must run the edge pulse"
    edge_guard_fail=1
fi
# t_d43718b5, structural half: an edge update is ACKNOWLEDGED (owner ruling, 2026-10-27), and the
# sites that send it, decide to re-send it and confirm it are device-side, so the facts are asserted
# on the source:
#   - the send is tagged FLAG_REQACK for an edge trigger as well as for a confirm trigger;
#   - the provider's edge row counts through SubEdgeAdvance and decides a send through
#     SubEdgeUnacked (the packed word: counter low, last confirmed counter high) - exactly once each,
#     so nothing can count or gate behind the helpers' back;
#   - the old EdgeDue flag is gone everywhere: it was cleared AT the send, which is what dropped a
#     lost update;
#   - the confirmation of an edge row goes through SubEdgeAnswers (only the counter it answers is
#     confirmed) instead of overwriting the packed word with a hash;
#   - the requester confirms an edge PUSH with the counter it received (SubscriptionsConfirmEdge),
#     gated on FLAG_REQACK, and does it for a duplicate too - a duplicate is a re-send whose earlier
#     ack was lost.
if [ "$(grep -c 'if (Entry->Sub.Trigger == TriggerType::OnChangeConfirm || Edge) Flags |= FLAG_REQACK;' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: an edge update must ask for a confirmation (FLAG_REQACK)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeAdvance' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: the edge counter must advance through SubEdgeAdvance (once)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeUnacked' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: the send must be gated on SubEdgeUnacked (once)"
    edge_guard_fail=1
fi
if [ "$(grep -rc '\.EdgeDue\|bool EdgeDue' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: EdgeDue is gone - a send state cleared at the send is what dropped a lost edge update"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeAnswers(Entry->Hash, Answer)' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: an edge confirmation must be matched with SubEdgeAnswers (once)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeConfirmWord' "$PROV_SRC")" != 1 ]; then
    echo "FAIL $PROV_SRC: the same-device send must be confirmed locally (SubEdgeConfirmWord, once)"
    edge_guard_fail=1
fi
if [ "$(grep -c 'FLAG_REQACK) SubscriptionsConfirmEdge(Entry, Counter)' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: an edge push must be acknowledged when the provider asks for it"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubscriptionsConfirmEdge(RequesterEntry' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: the edge acknowledgement must exist in exactly one place"
    edge_guard_fail=1
fi
if [ "$(grep -c 'SubEdgeConfirmWord(Counter)' "$REQ_SRC")" != 1 ]; then
    echo "FAIL $REQ_SRC: the acknowledgement must carry the counter it answers"
    edge_guard_fail=1
fi
[ $edge_guard_fail = 0 ] && echo "PASS: counter-only payload, one target writer, the pulse driven from Tick"
fail=$((fail + edge_guard_fail))
echo

# t_5da34b15, structural half: the requester row now carries the documented Hash/Hashlike
# (Docs/Services/Subscriptions.md "Requester Table Entry": uint32, after the timeout), and by owner
# ruling (2026-10-27) it is a WIRE field only - never in `.SUBREQ`. The sites that keep it are
# device-side and do not link on the host, so the facts are asserted on the source and on the
# layout:
#   - an edge row mirrors its counter from the state machine AFTER the classification
#     (Entry->Hash = Entry->Edge.Last), so a duplicate cannot move it and the wire cannot disagree
#     with the accounting;
#   - a value row keeps the last value it applied - the value itself little-endian when it fits the
#     32-bit field (Bool/Index/Uint32/Number, the types the docs name), its FNV-1a fingerprint
#     otherwise - gated on NOT being an edge row, so a value can never overwrite an edge counter;
#   - a Set and a recall start it empty, so nothing the device missed is replayed as pulses;
#   - the field is never written into a target and never decides a send;
#   - the wire entry is 32 B with the hash at offset 28, while the `.SUBREQ` record stays 24 B and
#     ends before the timeout/hash. SubscriptionsDefs.h pins all three with static_asserts at build
#     time; the defines are re-checked here so an edit cannot slip past a stale binary.
echo "### source guard: the requester Hash/Hashlike is a wire field of the row, never persisted"
HASH_DEFS_SRC="src/Core/Services/SubscriptionsDefs.h"
HASH_REQ_SRC="src/Core/Services/SubscriptionsRequester.h"
HASH_CTL_SRC="src/Core/Services/SubscriptionsControl.h"
HASH_PERSIST_SRC="src/Core/Services/SubscriptionsPersist.h"
hash_fail=0
if [ "$(grep -c '#define REQUESTER_ENTRY_WIRE_SIZE 32' "$HASH_DEFS_SRC")" != 1 ]; then
    echo "FAIL $HASH_DEFS_SRC: the requester wire entry is 32 B (the hash is the 6th field)"
    hash_fail=1
fi
if [ "$(grep -c '#define REQUESTER_FILE_ENTRY_SIZE 24' "$HASH_DEFS_SRC")" != 1 ]; then
    echo "FAIL $HASH_DEFS_SRC: the .SUBREQ record stays 24 B (the hash is not persisted)"
    hash_fail=1
fi
if [ "$(grep -c 'offsetof(RequesterEntry, Hash) == 28' "$HASH_DEFS_SRC")" != 1 ]; then
    echo "FAIL $HASH_DEFS_SRC: the hash must sit at wire offset 28, right after the timeout"
    hash_fail=1
fi
if [ "$(grep -c 'REQUESTER_FILE_ENTRY_SIZE == offsetof(RequesterEntry, Timeout)' "$HASH_DEFS_SRC")" != 1 ]; then
    echo "FAIL $HASH_DEFS_SRC: the .SUBREQ record must end before the timeout/hash (pinned by an assert)"
    hash_fail=1
fi
if [ "$(grep -c 'Entry->Hash = Entry->Edge.Last;' "$HASH_REQ_SRC")" != 1 ]; then
    echo "FAIL $HASH_REQ_SRC: an edge row's hash must mirror the state machine's counter (once)"
    hash_fail=1
fi
if [ "$(grep -c 'Entry->Hash = Fnv1a(Val, Vlen);' "$HASH_REQ_SRC")" != 1 ]; then
    echo "FAIL $HASH_REQ_SRC: a value too wide for the field must be kept as its FNV-1a fingerprint (once)"
    hash_fail=1
fi
if [ "$(grep -c 'Entry->Hash = Seen;' "$HASH_REQ_SRC")" != 1 ]; then
    echo "FAIL $HASH_REQ_SRC: a value that fits the field must be kept as the value itself (once)"
    hash_fail=1
fi
if [ "$(grep -c 'if (!SubTriggerIsEdge(Entry->Sub.Trigger)) {' "$HASH_REQ_SRC")" != 1 ]; then
    echo "FAIL $HASH_REQ_SRC: the value hash must not overwrite an edge row's counter"
    hash_fail=1
fi
if [ "$(grep -c 'Entry->Hash = 0;' "$HASH_CTL_SRC")" != 1 ]; then
    echo "FAIL $HASH_CTL_SRC: a Set must start the row's hash empty (once)"
    hash_fail=1
fi
if [ "$(grep -c 'Entry->Hash = 0;' "$HASH_PERSIST_SRC")" != 1 ]; then
    echo "FAIL $HASH_PERSIST_SRC: a recall must start the row's hash empty (once)"
    hash_fail=1
fi
# The file record copies the wire prefix up to the timeout, and nothing more.
if [ "$(grep -c 'memcpy(Buf + Off, Entry, REQUESTER_FILE_ENTRY_SIZE)' "$HASH_PERSIST_SRC")" != 2 ]; then
    echo "FAIL $HASH_PERSIST_SRC: the save must copy exactly REQUESTER_FILE_ENTRY_SIZE bytes (2 sites)"
    hash_fail=1
fi
if [ "$(grep -c 'memcpy((void \*)Entry, Buf + Off, REQUESTER_FILE_ENTRY_SIZE)' "$HASH_PERSIST_SRC")" != 1 ]; then
    echo "FAIL $HASH_PERSIST_SRC: the recall must read exactly REQUESTER_FILE_ENTRY_SIZE bytes"
    hash_fail=1
fi
if [ "$(grep -c 'REQUESTER_ENTRY_WIRE_SIZE' "$HASH_PERSIST_SRC")" != 0 ]; then
    echo "FAIL $HASH_PERSIST_SRC: the wire entry size must not reach the .SUBREQ codec"
    hash_fail=1
fi
# Bookkeeping only: never handed to a target write, never a send gate.
if [ "$(grep -rc '&Entry->Hash' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: the hash must never be written into a target (no &Entry->Hash anywhere)"
    hash_fail=1
fi
if [ "$(grep -rc 'if (Entry->Hash' src --include=*.h | grep -vc ':0$')" != 0 ]; then
    echo "FAIL: the requester's hash must never decide a send (it is bookkeeping)"
    hash_fail=1
fi
[ $hash_fail = 0 ] && echo "PASS: hash at wire offset 28 (32 B entry), .SUBREQ still 24 B and hash-free"
fail=$((fail + hash_fail))
echo

# t_eb35360c, structural half: a host test cannot compile RequesterSet's cancel branch or Tick (both
# pull the packet/register/storage layer), so the two facts the owner's ruling depends on are
# asserted on the source itself - Tick has no time-based requester drop, and the ONLY removal of a
# requester row is the explicit-cancel branch of RequesterSet, which also cancels the provider side.
# A failure here is either the expiry coming back or the cancel path being lost with it.
# t_e7e40f2e, structural half: a renewal is a plain 0401 with the same entry (owner ruling,
# 2026-10-25), so an EXISTING provider entry may only have its TIMEOUT extended - no hash/counter,
# value, last-sent or trigger reset - and a renewal's answer may neither re-baseline the requester's
# edge counter nor write its target. The reset decision itself is host-clean code
# (SubscriptionsProviderReset.h) and is driven by renewal_test.cpp; what is asserted here is that the
# device goes THROUGH it: the 0401 call site passes Reset = false, the explicit 0421 Set keeps
# Reset = true, and ProviderApply gates its wipe on SubProviderReinstallResets. The requester's edge
# branch asks SubEdgeAnswer for the decision, keeps its single ResetBaseline in the Install branch,
# and never treats an unanswered renewal as an install.
echo "### source guard: a renewal extends the timeouts and resets no state"
RENEW_REQ_SRC="src/Core/Services/SubscriptionsRequester.h"
RENEW_CTL_SRC="src/Core/Services/SubscriptionsControl.h"
RENEW_PROV_SRC="src/Core/Services/SubscriptionsProvider.h"
renew_fail=0
if [ "$(grep -c 'ProviderApply(Entry, Frame.Trid, Frame.IdSrc, Table, false);' "$RENEW_CTL_SRC")" != 1 ]; then
    echo "FAIL $RENEW_CTL_SRC: the 0401 (renewal) path must extend the entry, not reset it"
    renew_fail=1
fi
if [ "$(grep -c 'ProviderApply(Entry, Frame.Trid, Frame.IdSrc, Table, true);' "$RENEW_CTL_SRC")" != 0 ]; then
    echo "FAIL $RENEW_CTL_SRC: no 0401 may reset the provider entry"
    renew_fail=1
fi
if [ "$(grep -c 'ProviderInstall(Frame.Trid, RequesterAddr, Table, true)' "$RENEW_CTL_SRC")" != 1 ]; then
    echo "FAIL $RENEW_CTL_SRC: the explicit provider Set (0421) must still re-install with a reset"
    renew_fail=1
fi
if [ "$(grep -c 'SubProviderReinstallResets(Reset, Entry->RequesterAddr == 0,' "$RENEW_PROV_SRC")" != 1 ]; then
    echo "FAIL $RENEW_PROV_SRC: ProviderApply's reset decision must be the host-tested SubProviderReinstallResets"
    renew_fail=1
fi
if [ "$(grep -c 'if (ResetState)' "$RENEW_PROV_SRC")" != 1 ]; then
    echo "FAIL $RENEW_PROV_SRC: the trigger-state wipe must be gated on the reset decision"
    renew_fail=1
fi
if [ "$(grep -c 'Reset || TargetChanged' "$RENEW_PROV_SRC")" != 0 ]; then
    echo "FAIL $RENEW_PROV_SRC: the old reset rule (source-only) is back; a changed trigger must reset too"
    renew_fail=1
fi
if [ "$(grep -c 'SubEdgeAnswer(Entry->Lease.Served())' "$RENEW_REQ_SRC")" != 1 ]; then
    echo "FAIL $RENEW_REQ_SRC: the install/renewal decision must be SubEdgeAnswer(Served())"
    renew_fail=1
fi
if [ "$(grep -c 'SubEdgeAnswerKind::Install' "$RENEW_REQ_SRC")" != 1 ]; then
    echo "FAIL $RENEW_REQ_SRC: only the install answer may re-baseline the counter"
    renew_fail=1
fi
if [ "$(grep -c 'Edge.ResetBaseline()' "$RENEW_REQ_SRC")" != 1 ]; then
    echo "FAIL $RENEW_REQ_SRC: the counter baseline may be reset in exactly one place (the install)"
    renew_fail=1
fi
if [ "$(grep -c 'Unanswered != 0' "$RENEW_REQ_SRC")" != 0 ]; then
    echo "FAIL $RENEW_REQ_SRC: an unanswered RENEWAL must not turn a press into a new baseline"
    renew_fail=1
fi
# The renewal branch itself: it must extend the lease AND the deadline, and touch nothing else.
renew_branch=$(sed -n '/A renewal: a plain 0401/,/return;/p' "$RENEW_REQ_SRC")
case "$renew_branch" in
    *'Entry->Lease.OnAnswer('*'Entry->Timeout = SubTimeoutFrom('*) ;;
    *)
        echo "FAIL $RENEW_REQ_SRC: the renewal answer must extend the lease and the row's timeout"
        renew_fail=1
        ;;
esac
case "$renew_branch" in
    *'Edge.'*|*'ApplyRequesterValue'*)
        echo "FAIL $RENEW_REQ_SRC: the renewal answer must not touch the edge accounting or the target"
        renew_fail=1
        ;;
esac
[ $renew_fail = 0 ] && echo "PASS: 0401 extends only, 0421 resets, the install is the only re-baseline"
fail=$((fail + renew_fail))
echo

echo "### source guard: requester rows are dropped only by an explicit cancel"
SUBS_SRC="src/Core/Services/SubscriptionsControl.h"
tick_body=$(sed -n '/inline void SubscriptionsService::Tick/,$p' "$SUBS_SRC")
cancel_body=$(sed -n '/Set subscription (requester)/,/Recall all subscriptions (requester)/p' "$SUBS_SRC")
guard_fail=0
if printf '%s\n' "$tick_body" | grep -n 'RequesterRemove\|SubscriptionsCancelProvider\|entr(ies) expired'; then
    echo "FAIL $SUBS_SRC: Tick still drops requester rows (see the lines above)"
    guard_fail=1
fi
if [ "$(printf '%s\n' "$cancel_body" | grep -c 'RequesterRemove')" != 1 ]; then
    echo "FAIL $SUBS_SRC: RequesterSet's cancel branch must remove the row exactly once"
    guard_fail=1
fi
if [ "$(printf '%s\n' "$cancel_body" | grep -c 'SubscriptionsCancelProvider')" != 1 ]; then
    echo "FAIL $SUBS_SRC: the explicit cancel must also cancel the provider side"
    guard_fail=1
fi
if [ "$(grep -c 'RequesterRemove' "$SUBS_SRC")" != 1 ]; then
    echo "FAIL $SUBS_SRC: the only requester-removal call site must be the cancel branch"
    guard_fail=1
fi
[ $guard_fail = 0 ] && echo "PASS: no time-based requester drop, 1 removal (explicit cancel) and no other"
fail=$((fail + guard_fail))
echo

# t_62e8f3d3, structural half: the give-up line is emitted from RegisterRequesterProvider, which
# pulls the packet/register/storage layer and cannot be compiled on the host. Assert the emit site
# still exists and is still gated on the once-per-episode flag - a bare DeviceLog inside the retry
# path would print on every send after the cap, which is exactly what the flag exists to prevent.
echo "### source guard: the give-up line is emitted once per episode from the requester's send"
PERSIST_SRC="src/Core/Services/SubscriptionsPersist.h"
gaveup_block=$(sed -n '/if (Entry->Lease.ShouldReportGaveUp())/,/^    }/p' "$PERSIST_SRC")
gaveup_fail=0
if printf '%s\n' "$gaveup_block" | grep -q 'DeviceLog(SUB_GAVE_UP_TAG'; then
    echo "PASS: gated on ShouldReportGaveUp and logged with the SUB tag"
else
    echo "FAIL $PERSIST_SRC: no DeviceLog(SUB_GAVE_UP_TAG, ...) inside the ShouldReportGaveUp() block"
    gaveup_fail=1
fi
if [ "$(grep -c 'OnGaveUpReported' "$PERSIST_SRC")" != 1 ]; then
    echo "FAIL $PERSIST_SRC: the flag must be set exactly once, at the emit site"
    gaveup_fail=1
fi
# The message is formatted, never inlined per call site: one owner of the argument order, and the
# text itself is pinned by lease_test.cpp through the same helper.
if [ "$(grep -c 'SubFormatGaveUp' "$PERSIST_SRC")" != 1 ]; then
    echo "FAIL $PERSIST_SRC: the line must be formatted through SubFormatGaveUp (SUB_GAVE_UP_FMT)"
    gaveup_fail=1
fi
fail=$((fail + gaveup_fail))
echo

echo "### native reset-cause tests (the DAS boot report's flag byte)"
build_run "resetcause" "reset_test.cpp"
echo

# t_f77e3134: the core's boot record (Core/Functions/ResetTrace.h). The record's arithmetic is
# driven by reset_trace_test.cpp above; what cannot be linked on the host is its WIRING, so it is
# asserted here. Four things have to hold together, and each of them was missing before the card:
#   - app_main shifts the record FIRST, with esp_reset_reason(), before the factory re-arm (which
#     writes flash) and before ApplicationTask exists - a reset that lands in between must still be
#     counted, and must name the step it was in;
#   - both stores are ordered site-then-uptime (the RAM view and the RTC copy): a reset landing
#     between the two must leave the right phase with an old time, never an old phase with a time;
#   - the boot line's format string is the one reset_trace_test.cpp measures against the text
#     ring's 88-byte slot - a truncated line is a reset that half-names itself;
#   - the receive recovery's own esp_restart marks rx-restart before it, which is how the next boot
#     tells that reset apart from every other one (acc3's `restart=0` could only exclude it because
#     that counter existed; the breadcrumb is the same idea for every path).
echo "### native boot-record tests (cold/garbage record, the shift, the names, the ring-line budget)"
build_run "resettrace" "reset_trace_test.cpp"
echo

echo "### source guard: the boot record is shifted first, ordered, and closed by the print and the recovery"
RESETTRACE_H="$ROOT/src/Core/Functions/ResetTrace.h"
RESET_MAIN="$ROOT/src/Devices/Tamu_v2.0A/Main.h"
RESET_BUS="$ROOT/src/Devices/Tamu_v2.0A/RSBus.h"
resettrace_fail=0
# Upstream of every reset-capable step in app_main.
if [ "$(grep -c 'ResetTraceBegin((uint32_t)esp_reset_reason());' "$RESET_MAIN")" != 1 ]; then
    echo "FAIL $RESET_MAIN: app_main must shift the record with esp_reset_reason() exactly once"
    resettrace_fail=1
fi
RESET_BEGIN_LINE=$(grep -n 'ResetTraceBegin((uint32_t)esp_reset_reason());' "$RESET_MAIN" | cut -d: -f1 | head -1)
RESET_REARM_LINE=$(grep -n 'esp_err_t ArmErr = esp_ota_set_boot_partition(Factory);' "$RESET_MAIN" | cut -d: -f1 | head -1)
RESET_TASK_LINE=$(grep -n 'xTaskCreate(ApplicationTask' "$RESET_MAIN" | cut -d: -f1 | head -1)
if [ -z "$RESET_BEGIN_LINE" ] || [ -z "$RESET_REARM_LINE" ] || [ -z "$RESET_TASK_LINE" ]; then
    echo "FAIL $RESET_MAIN: the shift, the factory re-arm and the task creation must all be found"
    resettrace_fail=1
elif [ "$RESET_BEGIN_LINE" -ge "$RESET_REARM_LINE" ] || [ "$RESET_BEGIN_LINE" -ge "$RESET_TASK_LINE" ]; then
    echo "FAIL $RESET_MAIN: the record must be shifted before the factory re-arm and the task creation"
    echo "      (shift line $RESET_BEGIN_LINE, re-arm line $RESET_REARM_LINE, task line $RESET_TASK_LINE)"
    resettrace_fail=1
fi
# Site before uptime, in both the RAM view and the RTC copy (a torn mark must not name a finished
# phase with a fresh time). The anchors match the DEFINITION line, not its attributes: the mark is
# noinline on purpose (see the header), so its prefix is an attribute, not `inline`.
MARKIN_ORDER="$(awk '/^inline void ResetTraceMarkIn\(ResetTraceRecord/{f=1} f{print} f&&/^}/{exit}' "$RESETTRACE_H" \
    | grep -n 'Record.Site = Site;\|Record.SiteUptimeMs = NowMs;' \
    | sed 's/^[0-9]*:[[:space:]]*//' | tr '\n' '|')"
RTCCOPY_ORDER="$(awk '/void ResetTraceMark\(uint32_t Site, uint32_t NowMs\)/{f=1} f{print} f&&/^}/{exit}' "$RESETTRACE_H" \
    | grep -n 'ResetTraceRtc\.Site' \
    | sed 's/^[0-9]*:[[:space:]]*//' | tr '\n' '|')"
if [ "$MARKIN_ORDER" != "Record.Site = Site;|Record.SiteUptimeMs = NowMs;|" ]; then
    echo "FAIL $RESETTRACE_H: ResetTraceMarkIn must store the site BEFORE its uptime (got '$MARKIN_ORDER')"
    resettrace_fail=1
fi
if [ "$RTCCOPY_ORDER" != "ResetTraceRtc.Site = ResetTraceNow.Site;|ResetTraceRtc.SiteUptimeMs = ResetTraceNow.SiteUptimeMs;|" ]; then
    echo "FAIL $RESETTRACE_H: the RTC copy must store the site BEFORE its uptime (got '$RTCCOPY_ORDER')"
    resettrace_fail=1
fi
# The line the host test measures is the line the boot prints.
if [ "$(grep -c '"boot %u: %s; prev %s at %s, up %u ms"' "$RESET_MAIN")" != 1 ]; then
    echo "FAIL $RESET_MAIN: the boot line must be the format reset_trace_test.cpp measures'
      \"boot %u: %s; prev %s at %s, up %u ms\""
    resettrace_fail=1
fi
# The reason table is a copy of esp_reset_reason_t: every value it claims to know must be pinned.
if [ "$(grep -c 'static_assert((int)ESP_RST_' "$RESETTRACE_H")" != 16 ]; then
    echo "FAIL $RESETTRACE_H: all 16 esp_reset_reason_t values must be static_asserted against the table"
    resettrace_fail=1
fi
# The recovery's own restart marks itself, before the esp_restart.
RX_MARK_LINE=$(grep -n 'ResetTraceMark(RESET_TRACE_SITE_RX_RESTART' "$RESET_BUS" | cut -d: -f1 | head -1)
RX_RESTART_LINE=$(grep -n '^    esp_restart();' "$RESET_BUS" | cut -d: -f1 | head -1)
if [ -z "$RX_MARK_LINE" ] || [ -z "$RX_RESTART_LINE" ]; then
    echo "FAIL $RESET_BUS: the recovery's mark and its esp_restart must both be found"
    resettrace_fail=1
elif [ "$RX_MARK_LINE" -ge "$RX_RESTART_LINE" ]; then
    echo "FAIL $RESET_BUS: RS485RxRecover must mark rx-restart before its esp_restart (mark $RX_MARK_LINE, restart $RX_RESTART_LINE)"
    resettrace_fail=1
fi
[ $resettrace_fail = 0 ] && echo "PASS: the record is shifted first, ordered site-before-uptime, printed in the measured format, and the recovery marks itself"
fail=$((fail + resettrace_fail))
echo

# t_0ad9537d: the receive recovery's self-restart count that the line above cites. Measured on the
# rig (card t_58d3ed1f): `BUSGATE: rxtrans stuck=0 restart=2507158452 partial=0 races=0` on every
# boot of an image whose only writer of the count is the self-restart path - because adoption was
# gated on the record's Magic (RSBus.h:727) and the BOOT path wrote that Magic every boot (:728).
# Core/Functions/RxLatch.h now owns the two operations, and a count is believed only when the marker
# beside it says this code wrote it. rx_latch_test.cpp drives the adopted value across a sequence
# of boots (the RTC words are the rig's own garbage) and reports 0 for the measured word.
# RED: .pio/probe/rxlatch_red.sh - the pre-fix adopt/increment expressions fail 9 checks (the
# measured 2507158452 among them, and an increment that continues from the uninitialised word, so a
# real restart can be recorded as 0).
echo "### native receive-restart-count tests (a count nobody wrote is adopted as 0, not garbage)"
build_run "rxlatch" "rx_latch_test.cpp"
echo

# The device half, structurally - the host test can only drive the header:
#   * the boot path adopts through RxLatchAdopt and the restart path counts through RxLatchOnRestart,
#     once each, so neither site can grow its own arithmetic again;
#   * no site reads the count on the Magic alone (the exact pre-fix expression);
#   * the marker word is declared TAMU_RTC_RETAIN beside the other two and is written ONLY by the
#     restart path (RxLatch.h) - an image that predates this rule cannot leave a believable one,
#     which is what makes the first boot after a flash report 0;
#   * the restart path stores count, then marker, then magic: a reset between the stores must leave
#     the previous count, never a validated half-write.
echo "### source guard: the restart count is adopted only when RxLatch says it was written"
RXLATCH_H="$ROOT/src/Core/Functions/RxLatch.h"
RXLATCH_BUS="$ROOT/src/Devices/Tamu_v2.0A/RSBus.h"
rxlatch_fail=0
if [ "$(grep -c 'RS485RxRestarts = RxLatchAdopt(RS485RxLatchMagic, RS485RxLatchCount, RS485RxLatchCountMagic);' "$RXLATCH_BUS")" != 1 ]; then
    echo "FAIL $RXLATCH_BUS: the boot path must adopt through RxLatchAdopt, exactly once"
    rxlatch_fail=1
fi
if [ "$(grep -c 'RxLatchOnRestart(RS485RxLatchMagic, RS485RxLatchCount, RS485RxLatchCountMagic)' "$RXLATCH_BUS")" != 1 ]; then
    echo "FAIL $RXLATCH_BUS: the restart path must count through RxLatchOnRestart, exactly once"
    rxlatch_fail=1
fi
if grep -qE 'RS485RxLatchMagic *== *(RS485_RX_LATCH_MAGIC|RXLATCH_MAGIC)' "$RXLATCH_BUS"; then
    echo "FAIL $RXLATCH_BUS: adoption is gated on the Magic again - the boot path sets it every boot,"
    echo "      so the count it reads is a word nothing wrote (the measured 2507158452)"
    rxlatch_fail=1
fi
if [ "$(grep -c 'TAMU_RTC_RETAIN_ATTR static uint32_t RS485RxLatchCountMagic;' "$RXLATCH_BUS")" != 1 ]; then
    echo "FAIL $RXLATCH_BUS: the count's marker must be its own retained-RTC word beside the other two"
    rxlatch_fail=1
fi
if [ "$(grep -c 'RS485RxLatchCountMagic' "$RXLATCH_BUS")" != 3 ] ||
   grep -q 'RS485RxLatchCountMagic *=' "$RXLATCH_BUS"; then
    echo "FAIL $RXLATCH_BUS: the marker may only be declared and passed - RxLatch.h is its one writer"
    rxlatch_fail=1
fi
RXLATCH_ORDER="$(awk '/^inline uint32_t RxLatchOnRestart/{f=1} f{print} f&&/^}/{exit}' "$RXLATCH_H" \
    | grep -n 'Count = \|CountMagic = \|Magic = ' \
    | sed 's/^[0-9]*:[[:space:]]*//' | tr '\n' '|')"
if [ "$RXLATCH_ORDER" != "Count = RxLatchCountWritten(Magic, CountMagic) ? Count + 1 : 1;|CountMagic = RXLATCH_COUNT_MAGIC;|Magic = RXLATCH_MAGIC;|" ]; then
    echo "FAIL $RXLATCH_H: the restart path must store the count, then the marker, then the name (got '$RXLATCH_ORDER')"
    echo "      a reset between the stores must leave the previous count, never a validated half-write"
    rxlatch_fail=1
fi
if [ "$(grep -c 'return Magic == RXLATCH_MAGIC && CountMagic == RXLATCH_COUNT_MAGIC;' "$RXLATCH_H")" != 1 ]; then
    echo "FAIL $RXLATCH_H: one validity rule (RxLatchCountWritten) must gate both the count and the adopt"
    rxlatch_fail=1
fi
[ $rxlatch_fail = 0 ] && echo "PASS: the count is adopted through the host-tested rule and only when this code wrote it, and the marker has one writer"
fail=$((fail + rxlatch_fail))
echo

# t_a7157fbc: WHERE that record lives. Both records above used to sit in `.rtc_noinit`, which the IDF
# linker script places at 0x50000000 - the bottom of RTC memory, and exactly where the factory image
# LOADS its zeroed `.rtc.force_slow` (s_sleep_sub_mode_ref_cnt, 36 B) on every reset. So on a unit
# whose otadata is blank (the ROM then defaults to the factory partition) the boot record and the
# restart count were wiped on every boot: `RESET: boot 1` forever, `restart=` never accumulating.
# [env:Tamu_v2_0A] pins `.rtc_noinit` at 0x50001000 and Core/Functions/RtcRetain.h owns the macro.
#
# The guard reads the two BUILT ELFs (python3, stdlib only) because the overlap is a property of the
# link, not of the source: every loaded RTC section of either image is a wipe window, and the app's
# recorded section must intersect none of them, stay NOLOAD, stay at the pinned address and stay
# inside its 0x100 B window. It prints the four ranges it compared, so the numbers are quoted, not
# assumed. Without a build it prints SKIP (nothing to compare) - build the envs first.
# RED: python3 test/native/rtc_window_guard.py against the pre-fix build (.rtc_noinit at
# 0x50000000, no pin) fails with `.rtc_noinit 0x50000000..0x5000002C overlaps a window the updater
# loads: .rtc.force_slow 0x50000000..0x50000024`.
echo "### guard: the retained RTC record is outside every window either image loads (both ELFs)"
if ! python3 "$ROOT/test/native/rtc_window_guard.py"; then
    fail=$((fail + 1))
fi
echo

# t_6c3b7cd5: a version stamp that ignores a directory is a firmware change that flashes
# invisibly - the System block keeps reporting the old version, so the panel can carry a fix that
# nothing distinguishes from the bug it fixes (t_22f04149 shipped exactly that: two source states,
# one stamp, 26.12.12.1). version_roots_guard.py derives the ESP-IDF image's source set from
# src/CMakeLists.txt's `GLOB_RECURSE src/*.*` minus its `EXCLUDE REGEX` filters, so a header-only
# directory that reaches the image through the include graph alone (Blocks/, and Render/ on
# render-stack) is checked as well, and requires the resolved component-manager dependency
# (managed_components/ is gitignored, so nothing in the tree describes it) to be pinned by a
# hashed firmware/dependencies.lock. A root or file that names nothing is refused too, so a
# directory another branch owns cannot stand in as "covered" with a dead entry.
# RED: with a firmware/src/Render/BusStat.h in the tree it fails with
# `FAIL Tamu_v2_0A: firmware/src/Render/BusStat.h is compiled into the image ... but the target
# does not hash it`; RED before its own fix, Tamu_v2_0A did not hash firmware/dependencies.lock.
echo "### guard: every source file that reaches a versioned image is in that target's version hash"
if ! python3 "$ROOT/test/native/version_roots_guard.py"; then
    fail=$((fail + 1))
fi
echo

# t_1381f097: the rail flags are computed in each device's sample loop (which pulls the chip
# header and the block instances, so the host cannot link it). The predicate and the block layout
# are covered by meas_rail_test.cpp; what remains is the WIRING, asserted on the source itself:
# the DAS judges both flags from (the active range, the raw input sample of this pass) in the pass
# that publishes Measured Value / Current Range, and never from the range the auto-range picks later
# - nor from the EMA output, which would hide a rail for as long as its time constant (t_26e15feb);
# no other code writes the two fields; and the Valu (one fixed reference, no range chain) keeps
# both false.
echo "### source guard: the rail flags are computed per sample in the sample loops"
DAS_RUN="src/Devices/DAS_v0.1/MeasuringRun.h"
VALU_RUN="src/Devices/Valu_v2.0/MeasuringRun.h"
MEAS_SRC="src/Core/Devices/Measuring.h"
rail_fail=0
if [ "$(grep -c 'StaticVol.Meas\[Index\].OpenCircuit = MeasOpenCircuit(Range, Number(Raw));' "$DAS_RUN")" != 1 ]; then
    echo "FAIL $DAS_RUN: OpenCircuit must be set once, from MeasOpenCircuit(Range, Number(Raw)) - the raw input, not FilteredRaw"
    rail_fail=1
fi
if [ "$(grep -c 'StaticVol.Meas\[Index\].ShortCircuit = MeasShortCircuit(Range, Number(Raw));' "$DAS_RUN")" != 1 ]; then
    echo "FAIL $DAS_RUN: ShortCircuit must be set once, from MeasShortCircuit(Range, Number(Raw)) - the raw input, not FilteredRaw"
    rail_fail=1
fi
# The filtered sample must not reach either predicate: the flags are the INPUT at the limits, and
# the auto-range beside them already judges Raw.
if [ "$(grep -c 'MeasOpenCircuit(Range, FilteredRaw)\|MeasShortCircuit(Range, FilteredRaw)' "$DAS_RUN")" != 0 ]; then
    echo "FAIL $DAS_RUN: the rail flags must not be judged from the EMA output (FilteredRaw)"
    rail_fail=1
fi
# Same pass as the published value: the flags are set after Measured Value, and before the
# auto-range block that may change the range for the NEXT sample.
meas_line=$(grep -n 'StaticVol.Meas\[Index\].MeasuredValue = In;' "$DAS_RUN" | cut -d: -f1)
open_line=$(grep -n 'StaticVol.Meas\[Index\].OpenCircuit = MeasOpenCircuit' "$DAS_RUN" | cut -d: -f1)
short_line=$(grep -n 'StaticVol.Meas\[Index\].ShortCircuit = MeasShortCircuit' "$DAS_RUN" | cut -d: -f1)
range_line=$(grep -n 'uint8_t NewRange = Range;' "$DAS_RUN" | cut -d: -f1)
if [ -z "$meas_line" ] || [ -z "$open_line" ] || [ -z "$short_line" ] || [ -z "$range_line" ] \
   || [ "$open_line" -le "$meas_line" ] || [ "$short_line" -le "$meas_line" ] || [ "$range_line" -le "$short_line" ]; then
    echo "FAIL $DAS_RUN: the flags must be set after Measured Value and before the auto-range step"
    rail_fail=1
fi
# No other writer of the two fields anywhere in the firmware: they are outputs of the loop.
if [ "$(grep -rn '\.OpenCircuit =' src --include=*.h | grep -vc "$DAS_RUN")" != 1 ] \
   || [ "$(grep -rn '\.ShortCircuit =' src --include=*.h | grep -vc "$DAS_RUN")" != 1 ]; then
    echo "FAIL: the only writers of OpenCircuit/ShortCircuit must be DAS MeasuringRun.h and the Valu's false"
    rail_fail=1
fi
if [ "$(grep -c 'StaticVol.Meas\[Index\].OpenCircuit = false;' "$VALU_RUN")" != 1 ] \
   || [ "$(grep -c 'StaticVol.Meas\[Index\].ShortCircuit = false;' "$VALU_RUN")" != 1 ]; then
    echo "FAIL $VALU_RUN: the Valu has no range chain, so both flags must be set false"
    rail_fail=1
fi
# The flags are outputs: no trigger may be registered for fields 5/6.
if grep -q 'MakeFieldKey(5, 0)' "$MEAS_SRC" && [ "$(grep -c 'MakeFieldKey(5, 0), On' "$MEAS_SRC")" != 0 ]; then
    echo "FAIL $MEAS_SRC: field 5 is Read Only; no trigger may be registered for it"
    rail_fail=1
fi
if [ "$(grep -c 'MakeFieldKey(6, 0), On' "$MEAS_SRC")" != 0 ]; then
    echo "FAIL $MEAS_SRC: field 6 is Read Only; no trigger may be registered for it"
    rail_fail=1
fi
[ $rail_fail = 0 ] && echo "PASS: both flags are computed per sample from the active range and the same raw sample"
fail=$((fail + rail_fail))
echo

echo "### native measurement rail-flag tests (open/short truth table + locked offsets/entries)"
build_run "measrail" "meas_rail_test.cpp"
echo

# t_156125fc: the Raw Resistance unit transform. Built in both Number shapes because the defect it
# pins (multiply-before-divide in Q16.16) wraps in the DAS's 32-bit FixedMul32 path AND in the
# core's 64-bit one - the wrap happens in the assignment back to int32, not in the multiply helper.
echo "### native raw-resistance transform tests (window 1..1022 x 3 references, DAS 32-bit shape)"
build_run "meastransform_das" "meas_transform_test.cpp" -DNUMBER_ONLY_32BIT -DSCALAR_ONLY
echo

echo "### native raw-resistance transform tests (same contract, 64-bit Number shape)"
build_run "meastransform_core" "meas_transform_test.cpp"
echo

echo "### native net-ID rule tests (a write arms the move; the live identity moves with its reply already sent)"
build_run "netid" "netid_test.cpp"
echo

# The System f7 trigger itself cannot be linked on the host (it pulls the board's static memory),
# so its wiring is asserted on the source. Three things have to hold together:
#   - the trigger ARMS the move (ArmNetId) and still stores the value - a write that only stored
#     the space was reverted by the next Save All, so a restore could not move a wiped core onto
#     the setup's net and every subscription install went to a net no node answers (t_ab3e764a);
#   - the trigger does NOT move the live identity itself: the reply to that very write is built
#     from, and routed by, the address the requester used, so applying the new one first made the
#     acknowledgement leave from an address the client never used - the write landed and the
#     client reported a timeout (t_cac38f19, rig: netid_set.py 39 -> "no matched reply");
#   - the write handler applies the armed move only AFTER sending the reply for that write.
echo "### source guard: the NetID write arms the move, and it lands after that write's reply"
NETID_TRIGGER="$ROOT/src/Core/Services/RegisterRead.h"
NETID_WRITE="$ROOT/src/Core/Services/RegisterWrite.h"
STATIC_WRITE_ORDER="$(awk '/^inline void RegisterService::HandleStaticBlockWrite/{f=1} f{print} f&&/^}/{exit}' "$NETID_WRITE" \
    | grep -n 'SendResponse(Frame, Frame.Payload, PayloadBytes(Frame));\|ApplyArmedNetId(DeviceStatus.NetId, DeviceStatus.ShortAddress);' \
    | sed 's/^[0-9]*:[[:space:]]*//' | tr '\n' '|')"
if [ "$(grep -c 'if (!ArmNetId(Value)) return false;' "$NETID_TRIGGER")" != 1 ] \
   || [ "$(grep -c 'memcpy(&StaticPer.System.NetId, Data, 1);' "$NETID_TRIGGER")" != 1 ] \
   || [ "$(grep -c 'ApplyArmedNetId\|ApplyNetId' "$NETID_TRIGGER")" != 0 ] \
   || [ "$STATIC_WRITE_ORDER" != "SendResponse(Frame, Frame.Payload, PayloadBytes(Frame));|ApplyArmedNetId(DeviceStatus.NetId, DeviceStatus.ShortAddress);|" ]; then
    echo "FAIL: the NetID trigger must arm the move + store it (never move the live identity itself),"
    echo "      and HandleStaticBlockWrite must apply the armed move after its reply (got '$STATIC_WRITE_ORDER')"
    fail=$((fail + 1))
else
    echo "PASS: the NetID write arms the live move, stores it, and applies it after its own reply"
fi
echo

# t_4c9c5fa8, structural half: the board's RSBus cannot be linked on the host (it pulls the UART
# driver, esp_timer and the app link), so the parts of the fix that ARE the fix are asserted on the
# source. A regression here is silent on the host and only shows up as "a node that never answered"
# on the rig, which is exactly what cost a whole restore cycle to find:
#   - nothing on this path may DISCARD received bytes: no uart_flush_input (it ran after the
#     silence wait, whose cap can expire mid-frame with the tail still in the driver ring) and no
#     buffered-length-then-read drain loop;
#   - the silence wait observes the line through the keep path, and the assembler's byte source
#     reads that keep ring BEFORE the UART (byte order: the kept bytes are the older ones);
#   - the drop counter exists and is reported in the BUSGATE totals line beside rxrejects.
echo "### source guard: RSBus keeps received bytes, drops none silently, and reports what it loses"
TAMU_RSBUS=${TAMU_RSBUS:-$ROOT/src/Devices/Tamu_v2.0A/RSBus.h}
BUS_H="$ROOT/src/Core/Functions/Bus.h"
APP_IFACE="$ROOT/src/Core/Functions/AppInterface.h"
rxbus_fail=0
if grep -q 'uart_flush_input' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: uart_flush_input is back on the transmit path - it can remove a reply"
    rxbus_fail=1
fi
if grep -q 'uart_get_buffered_data_len' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: a buffered-length/drain loop is back - it consumed the bytes it counted"
    rxbus_fail=1
fi
if [ "$(grep -c 'RS485KeepBufferedRx' "$TAMU_RSBUS")" -lt 2 ]; then
    echo "FAIL $TAMU_RSBUS: the silence wait and the pre-TX read must both go through RS485KeepBufferedRx"
    rxbus_fail=1
fi
# The byte source: ReceivePacket() must take the keep ring first, then the DMA-fed ring. And the
# UART driver is deliberately NOT installed on this branch (UHCI owns the stream), so a
# uart_read_bytes/uart_write_bytes anywhere in the file would read from a driver that was never
# started: that is the regression this half of the guard exists to catch.
approx_src=$(sed -n '/^int ReceivePacket(PacketFrame \*Data)/,$p' "$TAMU_RSBUS")
if ! printf '%s\n' "$approx_src" | grep -q 'RxKeep.Pop(Byte)' ||
   ! printf '%s\n' "$approx_src" | grep -q 'RS485RxReadByte(Byte)'; then
    echo "FAIL $TAMU_RSBUS: ReceivePacket must read the keep ring first and then the DMA ring"
    rxbus_fail=1
fi
if grep -nE '(uart_read_bytes|uart_write_bytes)[[:space:]]*\(' "$TAMU_RSBUS" | grep -qvE ':[[:space:]]*(//|\*)'; then
    echo "FAIL $TAMU_RSBUS: a uart_read_bytes/uart_write_bytes is back - the UART driver is not installed on this path"
    rxbus_fail=1
fi
if ! grep -q 'uint32_t BusRxDestroyed = 0;' "$BUS_H"; then
    echo "FAIL $BUS_H: BusRxDestroyed is gone - a dropped RX byte would be invisible again"
    rxbus_fail=1
fi
# The receive transaction must be armed BEFORE the driver is keyed, and every arm must be CHECKED
# (card t_25a57417). At 2 MBaud a 129-byte echo is 645 us of wire against a 128 B (640 us) FIFO, so
# an attempt that keys DE with no transaction armed loses the echo's tail and reports a collision the
# wire never had. Four sites are the two sends' pre-DE and post-TX arms, plus the re-arm task.
CHECKED_ARMS=$(grep -c 'if (!RS485RxArm())' "$TAMU_RSBUS")
if [ "$CHECKED_ARMS" -lt 5 ]; then
    echo "FAIL $TAMU_RSBUS: only $CHECKED_ARMS checked RS485RxArm() site(s) - an unchecked arm loses the echo at 2 MBaud"
    rxbus_fail=1
fi
if grep -qE '^[[:space:]]*RS485RxArm\(\);' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: an unchecked RS485RxArm() is back - its refusal is how an echo is silently lost"
    rxbus_fail=1
fi
if ! grep -q 'rxarmfail=%lu' "$APP_IFACE"; then
    echo "FAIL $APP_IFACE: the BUSGATE totals line must report rxarmfail= beside rxdestroyed="
    rxbus_fail=1
fi
if ! grep -q 'rxdestroyed=%lu' "$APP_IFACE"; then
    echo "FAIL $APP_IFACE: the BUSGATE totals line must report rxdestroyed= beside rxrejects="
    rxbus_fail=1
fi
# The transmit stint (card t_45490cbe): one deadline for the whole send, every wait inside it
# served by the app link, and no blocking call left that would stop the link for longer than the
# two echo windows. The policy constants live in Bus.h (so test/native/tx_stint_test.cpp measures
# the same figures the device uses), and the three waits are the shared ticking helpers - a bare
# vTaskDelay or a uart_wait_tx_done with its own timeout back in the send would be a stall again.
if ! grep -q 'RS485_TX_STINT_MS' "$TAMU_RSBUS" || ! grep -q 'RS485AppLinkTick' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: the send must be bounded by RS485_TX_STINT_MS and must tick the app link"
    rxbus_fail=1
fi
if ! grep -q 'define RS485_TX_STINT_MS' "$BUS_H" || ! grep -q 'define RS485_ECHO_TIMEOUT_MS' "$BUS_H" ||
   ! grep -q 'define RS485_TX_DONE_TIMEOUT_MS' "$BUS_H"; then
    echo "FAIL $BUS_H: the stint's windows belong beside the waits that honour them (host-measurable)"
    rxbus_fail=1
fi
if ! grep -q 'RS485WaitTicking' "$BUS_H" || ! grep -q 'RS485SleepTicking' "$BUS_H"; then
    echo "FAIL $BUS_H: RS485WaitTicking/RS485SleepTicking are gone - a wait stopped ticking the link"
    rxbus_fail=1
fi
STINT_TICKS=$(grep -c 'RS485AppLinkTick' "$TAMU_RSBUS")
if [ "$STINT_TICKS" -lt 3 ]; then
    echo "FAIL $TAMU_RSBUS: the silence wait, the tx-done wait and the backoff must all tick the app link (found $STINT_TICKS)"
    rxbus_fail=1
fi
if grep -q 'vTaskDelay' "$TAMU_RSBUS" && ! grep -q 'RS485WaitTxDone\|RS485BackoffSleep' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: a sleep in the send is not one of the ticking waits"
    rxbus_fail=1
fi
if ! grep -q 'RS485BackoffSleep(' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: the retry backoff must go through RS485BackoffSleep (a ticked sleep)"
    rxbus_fail=1
fi
[ $rxbus_fail = 0 ] && echo "PASS: no RX byte is flushed or drained away, the keep ring feeds the assembler first, and the loss is counted and reported"
fail=$((fail + rxbus_fail))
echo

# t_bcee813b: the answer must be received by an ALREADY RUNNING DMA transaction, and DE must be
# released as soon as the frame's last bit is out. Both are properties of the ORDER in the core's
# RSBus.h and neither can be seen from a counter when it regresses (the symptom is a reply whose
# leading 0xAA never arrived - silently dropped, no CRC reject, no destroyed byte), so they are
# pinned on the source:
#   (1) the receive transaction's frame-end threshold is written from RS485_RX_IDLE_BITS, and that
#       constant spans the answer's latency (BusRate.h derives it from a microsecond target);
#   (2) the packet send releases DE BEFORE it compares the echo - otherwise a transaction that
#       spans the exchange would keep the driver enabled while the target answers;
#   (3) a byte already in the UART's own RX FIFO is taken into the ring before the DMA is armed,
#       because a transaction that is started with a byte in the FIFO does not deliver it.
# RED: .pio/probe/red_idle_eof.py restores the 10-bit threshold and the echo-before-DE order and
# expects this guard to fail.
echo "### source guard: the answer is received inside a running transaction, DE drops at the last bit"
idle_fail=0
if ! grep -q 'UART1.idle_conf.rx_idle_thrhd = RS485_RX_IDLE_BITS;' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: the receive frame-end threshold is no longer derived from RS485_RX_IDLE_BITS"
    idle_fail=1
fi
if ! grep -q 'RS485_RX_IDLE_BITS' src/Core/Functions/BusRate.h; then
    echo "FAIL src/Core/Functions/BusRate.h: RS485_RX_IDLE_BITS is missing"
    idle_fail=1
fi
if ! grep -q 'RS485DrainRxFifo();' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: a byte already in the UART FIFO is no longer taken into the ring at the arm"
    idle_fail=1
fi
# The DE release must come BEFORE the echo comparison. Anchored on the packet send itself (the
# first DE release in the file is SetupRS485's, which would make a plain line-number compare
# vacuous): between the transmit submit and the echo chunk read there must be a DE release.
SEND_BLOCK=$(awk '/RS485TxSubmit\(TxBuffer, TxLen\)/ { f=1 } f { print } /const int Got = RS485RxRead\(RxChunk/ { if (f) exit }' "$TAMU_RSBUS")
if ! printf '%s\n' "$SEND_BLOCK" | grep -q 'gpio_set_level(RS485_EN_PIN, 0);'; then
    echo "FAIL $TAMU_RSBUS: DE must be released between the transmit and the echo comparison"
    idle_fail=1
fi
[ $idle_fail = 0 ] && echo "PASS: the receive transaction spans the answer, DE drops at the last bit, and the FIFO is drained before an arm"
fail=$((fail + idle_fail))
echo

# t_049cbe93: the SEMANTICS of the destroyed-byte counter (the block above only checks that it
# exists). BusRxDestroyed is the number that lets "the node never answered" be told apart from
# "this core ate its answer" in a BUSGATE read-back, so it has to count destruction and nothing
# else:
#   - exactly ONE increment in the whole firmware tree, and it sits inside the keep ring's refusal
#     branch - the one place a received byte is thrown away (a full ring). Counting bytes the ring
#     or the assembler kept, or the resynchronisation bytes the assembler skips before a 0xAA sync,
#     would make a quiet bus read as lossy and the counter would answer nothing;
#   - nothing else writes it: no reset, no decrement, no compound assignment - monotone since boot,
#     which is what makes "rxdestroyed=0" in a bench read-back mean "no byte was ever dropped";
#   - BusRxCrcRejects keeps its own meaning: one increment, in RxValidateFrame (the assembler's own
#     CRC check), so "frames the assembler received" and "bytes the RX path dropped" cannot merge.
# The four paths are already set by the block above; ${VAR:-...} lets this block be pointed at a
# mutated copy of the tree, which is how the guard's RED run is done.
echo "### source guard: BusRxDestroyed counts destruction only, and rxrejects stays the assembler's"
TAMU_RSBUS=${TAMU_RSBUS:-$ROOT/src/Devices/Tamu_v2.0A/RSBus.h}
BUS_H=${BUS_H:-$ROOT/src/Core/Functions/Bus.h}
APP_IFACE=${APP_IFACE:-$ROOT/src/Core/Functions/AppInterface.h}
SRC_ROOT=${SRC_ROOT:-$ROOT/src}
rxdestroyed_fail=0
# (1) one increment site, tree-wide - a second one is a byte counted twice or a byte not dropped.
DESTROY_SITES=$(grep -rc 'BusRxDestroyed = BusRxDestroyed + 1;' "$SRC_ROOT" | awk -F: '{ Total += $2 } END { print Total + 0 }')
if [ "$DESTROY_SITES" != 1 ]; then
    echo "FAIL: BusRxDestroyed must have exactly one increment site under $SRC_ROOT (found $DESTROY_SITES)"
    rxdestroyed_fail=1
fi
# (2) and that site is inside `if (!RxKeep.Push(...)) { ... }` - it fires for a refused byte only.
# The block is brace-matched from the refusal test, so an increment moved out of (or below) the
# branch, or one that would fire for a byte the ring accepted, drops out of it.
DESTROY_BLOCK=$(awk '/if \(!RxKeep\.Push\(/ { f=1; Depth=0 }
    f { print; Op=gsub(/\{/, "{"); Cl=gsub(/\}/, "}"); Depth += Op - Cl;
        if (Depth == 0 && (Op + Cl) > 0) exit }' "$TAMU_RSBUS")
if ! printf '%s\n' "$DESTROY_BLOCK" | grep -q 'BusRxDestroyed = BusRxDestroyed + 1;'; then
    echo "FAIL $TAMU_RSBUS: the increment must sit inside the keep ring's refusal branch (a byte the ring accepted is not destroyed)"
    rxdestroyed_fail=1
fi
# (3) no other write of any shape.
DESTROY_OTHER=$(grep -rn -e 'BusRxDestroyed[[:space:]]*[-+*/]*=' -e 'BusRxDestroyed[+-][+-]' "$SRC_ROOT" \
    | grep -v 'uint32_t BusRxDestroyed = 0;' \
    | grep -v 'BusRxDestroyed = BusRxDestroyed + 1;' | wc -l)
if [ "$DESTROY_OTHER" != 0 ]; then
    echo "FAIL: BusRxDestroyed may only be defined and incremented, never reset or decremented ($DESTROY_OTHER other write(s))"
    rxdestroyed_fail=1
fi
# (4) rxrejects: one increment, in the assembler's CRC check - the frames the assembler did receive.
CRC_SITES=$(grep -rc 'BusRxCrcRejects = BusRxCrcRejects + 1;' "$SRC_ROOT" | awk -F: '{ Total += $2 } END { print Total + 0 }')
RXVALID_BODY=$(awk '/^inline int RxValidateFrame\(PacketFrame \*Data\)/{ f=1 } f{ print } f && /^}/{ exit }' "$BUS_H")
CRC_ORDER=$(printf '%s\n' "$RXVALID_BODY" \
    | grep -n -F -e 'if (Crc8(' -e 'BusRxCrcRejects = BusRxCrcRejects + 1;' \
    | sed 's/^[0-9]*:[[:space:]]*//; s/[[:space:]]*\/\/.*$//; s/^if (Crc8(.*/if (Crc8(/' | tr '\n' '|')
if [ "$CRC_SITES" != 1 ] || [ "$CRC_ORDER" != "if (Crc8(|BusRxCrcRejects = BusRxCrcRejects + 1;|" ]; then
    echo "FAIL: rxrejects must keep counting only the assembler's CRC-failing frames (sites=$CRC_SITES, in RxValidateFrame='$CRC_ORDER')"
    rxdestroyed_fail=1
fi
# (5) and the counter is visible: directly beside rxrejects in the BUSGATE totals line.
if ! grep -q 'rxrejects=%lu rxdestroyed=%lu' "$APP_IFACE"; then
    echo "FAIL $APP_IFACE: rxdestroyed must be printed directly beside rxrejects in the BUSGATE totals line"
    rxdestroyed_fail=1
fi
[ $rxdestroyed_fail = 0 ] && echo "PASS: only a keep-ring refusal increments BusRxDestroyed (monotone), and rxrejects stays the assembler's CRC count"
fail=$((fail + rxdestroyed_fail))
echo

# t_5eb19a27 (E82/E83). Two things the host cannot link (they pull the UART driver and esp_timer),
# so they are asserted on the source, and both were real defects on the rig before:
#   - the keep ring was sized for ONE whole frame (129 B) while the worst case the protocol allows
#     across one transmit is TWO answers (the passthrough request is a broadcast), so the second
#     answer's head was a byte the ring refused - a silent drop in the one path that exists to stop
#     silent drops. The requirement is now arithmetic in Bus.h and the device ring is sized from it;
#   - the raw send had no deadline at all, and its release-to-RX step was an unbounded spin on the
#     UART status. It is now one RS485_TX_STINT_MS for the whole send, a bounded drain, and two
#     counters that tell a SEND timeout apart from a node that stayed silent.
echo "### source guard: the keep ring holds two answers, and the raw send has a stint deadline"
TAMU_RSBUS=${TAMU_RSBUS:-$ROOT/src/Devices/Tamu_v2.0A/RSBus.h}
BUS_H=${BUS_H:-$ROOT/src/Core/Functions/Bus.h}
DEVSVC=${DEVSVC:-$ROOT/src/Core/Services/Device.h}
e82_fail=0
# (1) the requirement is two frames, expressed once, in the host-visible header.
if ! grep -q 'define RS485_RX_KEEP_REQUIRED (2 \* (1 + 12 + MAX_PAYLOAD_SIZE))' "$BUS_H"; then
    echo "FAIL $BUS_H: the keep ring's requirement must be TWO whole frames (2 * (1 + 12 + MAX_PAYLOAD_SIZE))"
    e82_fail=1
fi
# (2) the device ring is at least that, and an assert ties the two together, so a shrink is a
# compile error rather than a rig mystery.
KEEP_BYTES=$(grep -o 'define RS485_RX_KEEP_BYTES [0-9]\+' "$TAMU_RSBUS" | awk '{ print $3 }')
if [ -z "$KEEP_BYTES" ] || [ "$KEEP_BYTES" -lt 258 ]; then
    echo "FAIL $TAMU_RSBUS: RS485_RX_KEEP_BYTES must hold two whole frames (258 B), found '${KEEP_BYTES:-none}'"
    e82_fail=1
fi
if ! grep -q 'static_assert(RS485_RX_KEEP_BYTES >= RS485_RX_KEEP_REQUIRED,' "$TAMU_RSBUS"; then
    echo "FAIL $TAMU_RSBUS: the ring's size must be pinned by static_assert against RS485_RX_KEEP_REQUIRED"
    e82_fail=1
fi
# (3) the kept counter: one increment, and it is the byte the ring ACCEPTED - the refusal branch
# keeps BusRxDestroyed (pinned above), this one the `else` of the same test, so the two cannot swap.
KEPT_SITES=$(grep -rc 'BusRxKept = BusRxKept + 1;' "$SRC_ROOT" | awk -F: '{ Total += $2 } END { print Total + 0 }')
KEPT_BLOCK=$(awk '/if \(!RxKeep\.Push\(/ { f=1; Depth=0; Bodies=0 }
    f { print; Op=gsub(/\{/, "{"); Cl=gsub(/\}/, "}"); Depth += Op - Cl;
        if (Depth == 0 && (Op + Cl) > 0) { Bodies++; if (Bodies == 2) exit } }' "$TAMU_RSBUS")
KEPT_ELSE=$(printf '%s\n' "$KEPT_BLOCK" | sed -n '/^[ \t]*else[ \t]*$/,$p')
if [ "$KEPT_SITES" != 1 ] || ! printf '%s\n' "$KEPT_ELSE" | grep -q 'BusRxKept = BusRxKept + 1;'; then
    echo "FAIL: BusRxKept must have exactly one increment site (found $KEPT_SITES) and it must sit in the keep ring's ACCEPTANCE branch (the else of the refusal test)"
    e82_fail=1
fi
if [ "$(grep -c 'uint32_t BusRxKept = 0;' "$BUS_H")" != 1 ] ||
   ! grep -q 'extern uint32_t BusRxKept;' "$APP_IFACE"; then
    echo "FAIL: BusRxKept must be defined in Bus.h and declared beside the other RX counters in AppInterface.h"
    e82_fail=1
fi
# (4) the raw send: the deadline, the clipped silence window, the stall counter, and no unbounded spin.
RAWSEND=$(sed -n '/^bool RS485SendRaw(const uint8_t \*Data, size_t Len)$/,/^}$/p' "$TAMU_RSBUS")
if [ -z "$RAWSEND" ]; then
    echo "FAIL $TAMU_RSBUS: RS485SendRaw was not found - this guard cannot see the raw send"
    e82_fail=1
fi
for NEEDLE in 'RS485_TX_STINT_MS' 'RS485RawStintCuts = RS485RawStintCuts + 1;' \
              'RS485_TX_DONE_TIMEOUT_MS' 'RS485RawTxStalls = RS485RawTxStalls + 1;' \
              'RS485TxWaitWireEmpty('; do
    if ! printf '%s\n' "$RAWSEND" | grep -qF "$NEEDLE"; then
        echo "FAIL $TAMU_RSBUS: the raw send is missing '$NEEDLE' (its stint, its stall counter or its link tick)"
        e82_fail=1
    fi
done
# The link tick now lives in RS485TxWaitWireEmpty, which the raw send calls for its release-to-RX
# step: the tick that used to sit in this function's own drain spin is inside that helper, and a
# helper without it would stop the app link for the whole release window.
WAITWIRE=$(sed -n '/^static bool RS485TxWaitWireEmpty(uint32_t TimeoutMs)$/,/^}$/p' "$TAMU_RSBUS")
if ! printf '%s\n' "$WAITWIRE" | grep -qF 'RS485AppLinkTick()'; then
    echo "FAIL $TAMU_RSBUS: RS485TxWaitWireEmpty must tick the app link while it waits"
    e82_fail=1
fi
if printf '%s\n' "$RAWSEND" | grep -q 'while (UART1.status.txfifo_cnt != 0'; then
    echo "FAIL $TAMU_RSBUS: the unbounded release-to-RX spin is back - a FIFO that never drains would hold the line"
    e82_fail=1
fi
# (5) and both counter sets are readable without a console: the passthrough's own totals line (on the
# port the rig reads when the link is quiet) and the BUSGATE dump.
if ! grep -q 'kept=%lu drop=%lu rawstint=%lu rawstall=%lu' "$DEVSVC" ||
   ! grep -q 'nocid i/r/e/w/c/j=%u/%u/%u/%u/%u/%u' "$DEVSVC"; then
    echo "FAIL $DEVSVC: the BLPT totals must report kept/drop, rawstint/rawstall and the per-command timeouts"
    e82_fail=1
fi
if ! grep -q 'kept=%lu dropped=%lu received=%lu' "$APP_IFACE"; then
    echo "FAIL $APP_IFACE: the BUSGATE dump must report the keep ring's kept/dropped/received"
    e82_fail=1
fi
[ $e82_fail = 0 ] && echo "PASS: the keep ring holds the two answers a broadcast can provoke, and the raw send is bounded by one deadline with its timeouts counted apart from a silent node"
fail=$((fail + e82_fail))
echo

# t_e5f46574. The bus transaction gate's decisions (Core/Functions/BusGate.h) run here: which
# frames are transactions at all, the window per request kind, the wrap-safe expiry, and which
# queued frame the pump may dispatch. The device half - the slot, the deferral ring, the
# diagnostics ring - cannot be linked on the host (FreeRTOS, the app link, the storage layer), so
# the two things it must not lose are asserted on the source below.
#
# What the test pins, in the card's terms: the gate's scope is the wire and not the frame's origin
# (a core-origin request carrying REQACK takes the same slot as an app frame - two of them used to
# leave 3-10 ms apart with the first answer still owed); the window is per request kind (Save All
# keeps its own, so the reclaim path is not cut off by a read's figure); and the head-of-line block
# is gone (a core-local frame behind a blocked forward is dispatched while it waits).
echo "### native bus-gate tests (one answered unicast at a time, per-kind windows, no head-of-line block)"
build_run "busgate" "bus_gate_test.cpp"
echo

# The device half, structurally. Each of these was a real defect on this card:
#   - the gate must be asked at the ONE door a frame leaves by (RSBus.h SendAndVerifyPacket), not
#     in the dispatcher, which only saw the app's frames and never the core's own sends;
#   - the dispatcher must no longer decide by AppFrameSource - that is the app-only scope - and
#     must no longer leave its RX loop on a blocked head;
#   - the pump must pick with BusGateQueuePick (in order, except past a blocked head to a frame
#     that needs no bus) and the slot must expire through BusGateHeld;
#   - the BLE reader must count what its queue refuses, like the USB reader, and the totals line
#     must print both transports' counters.
echo "### source guard: the gate is asked at the transmit door, and the RX queue has no head-of-line block"
BG_RSBUS="$ROOT/src/Devices/Tamu_v2.0A/RSBus.h"
BG_IFACE="$ROOT/src/Core/Functions/AppInterface.h"
BG_DISPATCH="$ROOT/src/Core/Functions/Dispatcher.h"
BG_BLE="$ROOT/src/Devices/Tamu_v2.0A/AppBLE.h"
BG_GATE="$ROOT/src/Core/Functions/BusGate.h"
bg_fail=0

# One gated transmit function, and the transmit body behind it.
if [ "$(grep -c '^bool SendAndVerifyPacket(const PacketFrame &Data)$' "$BG_RSBUS")" != 1 ] ||
   [ "$(grep -c '^static bool RS485TransmitVerified(const PacketFrame &Data)$' "$BG_RSBUS")" != 1 ]; then
    echo "FAIL $BG_RSBUS: expected exactly one gated SendAndVerifyPacket over one RS485TransmitVerified body"
    bg_fail=1
fi
if ! sed -n '/^bool SendAndVerifyPacket(const PacketFrame &Data)$/,/^}$/p' "$BG_RSBUS" |
        grep -q 'if (!AppBusGateOffer(Data))'; then
    echo "FAIL $BG_RSBUS: SendAndVerifyPacket must offer the frame to the gate before transmitting it"
    bg_fail=1
fi
if ! sed -n '/^bool SendAndVerifyPacket(const PacketFrame &Data)$/,/^}$/p' "$BG_RSBUS" |
        grep -q 'AppBusForwardFinish();'; then
    echo "FAIL $BG_RSBUS: a transmit that never reached the wire must release the slot it opened"
    bg_fail=1
fi
if ! sed -n '/^bool SendAndVerifyPacket(const PacketFrame &Data)$/,/^}$/p' "$BG_RSBUS" |
        grep -q 'AppBusForwardSent();'; then
    echo "FAIL $BG_RSBUS: the window must start when the frame is out (AppBusForwardSent), not before the CSMA wait"
    bg_fail=1
fi

# The dispatcher no longer gates by origin, and no longer blocks the queue on its head.
if [ "$(grep -c 'AppFrameSource != AppLinkSource::None' "$BG_DISPATCH")" != 0 ]; then
    echo "FAIL $BG_DISPATCH: the gate's scope is back to app-origin frames only (AppFrameSource)"
    bg_fail=1
fi
if [ "$(grep -c 'AppLinkFrameNeedsBus(Frame)) break' "$BG_DISPATCH")" != 0 ]; then
    echo "FAIL $BG_DISPATCH: the RX loop leaves on a blocked head again (the head-of-line block)"
    bg_fail=1
fi
if [ "$(grep -c 'AppBusForwardSawReply(Frame.Trid, Frame.Cmd, Frame.IdSrc, PayloadBytes(Frame),' "$BG_DISPATCH")" != 1 ] ||
   grep -q 'if ((Frame.Flags & FLAG_TYPE) && Frame.IdSrc != DeviceStatus.ShortAddress)' "$BG_DISPATCH"; then
    echo "FAIL $BG_DISPATCH: any frame from another device matching the open TRID releases the slot (a value update's confirmation is not FLAG_TYPE)"
    bg_fail=1
fi
# ... and the answer's FLAGS travel with it: `FLAG_FAIL` is the node's own refusal of a write, the
# one cause of E79's four that is not a loss and that no retry can repair (card t_e707d153).
if [ "$(grep -c '^ *Frame.Flags);$' "$BG_DISPATCH")" != 1 ]; then
    echo "FAIL $BG_DISPATCH: the answer's flags must reach the gate (AppBusForwardSawReply's Flags), or a refusal reads as a loss"
    bg_fail=1
fi

# The call also carries the frame's source and payload length: those are what the gate ring's
# `stray` trace records when a window expired with frames on the wire that were NOT the answer
# (card t_82c3dc59). The release itself is still decided by TRID + CMD alone.
# ... and the release matches the CMD as well as the TRID: a provider's value update carries the
# subscription TRID of a Change that is still owed its answer (BusGateIsAnswer in BusGate.h).
if ! grep -q 'AppInterface.BusPendingCmd == Cmd' "$BG_IFACE"; then
    echo "FAIL $BG_IFACE: the slot must not close on a frame that echoes the TRID but not the CMD (a subscription value update)"
    bg_fail=1
fi

# The device half of the gate: the offer, the pick and the expiry all go through BusGate.h.
if ! grep -q 'switch (BusGateVerdictFor(AppBusForwardPending(), AppBusDeferredCount < APP_BUS_DEFER_DEPTH))' "$BG_IFACE" ||
   ! grep -q 'if (AppBusDefer(Frame))' "$BG_IFACE" ||
   ! grep -q 'BusGateNeedsAnswer(Frame.IdTgt, Frame.Flags, Frame.Cmd)' "$BG_IFACE" ||
   ! grep -q 'BusGateWindowMs(Frame.Cmd, AppFrameSource == AppLinkSource::None)' "$BG_IFACE"; then
    echo "FAIL $BG_IFACE: AppBusGateOffer must decide with the host-tested helpers (BusGateVerdictFor/NeedsAnswer/WindowMs)"
    bg_fail=1
fi
if ! grep -q 'Pick = BusGateQueuePick(NeedsBus, RxCount, GateOpen);' "$BG_IFACE"; then
    echo "FAIL $BG_IFACE: Pump must pick its frame with BusGateQueuePick"
    bg_fail=1
fi
if ! grep -q 'if (!BusGateHeld(DeviceStatus.UptimeMs, AppInterface.BusPendingSince,' "$BG_IFACE"; then
    echo "FAIL $BG_IFACE: the slot must expire through BusGateHeld (wrap-safe, per-kind window)"
    bg_fail=1
fi

# Both link loss paths, counted and reported.
if [ "$(grep -c 'if (!AppInterface.Enqueue(BleParser.Frame, AppLinkSource::BLE))' "$BG_BLE")" != 1 ] ||
   [ "$(grep -c 'AppLinkEnqueueDropsBle = AppLinkEnqueueDropsBle + 1;' "$BG_BLE")" != 1 ]; then
    echo "FAIL $BG_BLE: a BLE frame the inbound queue refuses must be counted, not dropped silently"
    bg_fail=1
fi
if [ "$(grep -c 'AppInterface.Enqueue(BleParser.Frame, AppLinkSource::BLE);' "$BG_BLE")" != 0 ]; then
    echo "FAIL $BG_BLE: the BLE reader still ignores the result of AppInterface.Enqueue"
    bg_fail=1
fi
if ! grep -q '"link usb rejects=%lu drops=%lu | ble rejects=%lu drops=%lu"' "$BG_IFACE"; then
    echo "FAIL $BG_IFACE: the BUSGATE totals line must report both transports' rejects and drops"
    bg_fail=1
fi
[ $bg_fail = 0 ] && echo "PASS: one gated door onto the bus, no origin-based scope, no head-of-line block, both drop counters reported"
fail=$((fail + bg_fail))
echo

# t_390f3d07: the one-shot receive CLAIM's discipline (Core/Functions/RxClaim.h), which RSBus.h
# owns exactly one of. The receiver is dead the moment this claim is true over a driver with
# nothing open - RS485RxArm() short-circuits on it, no byte reaches the ring, and only a reset
# clears it (D3). The interleaving that built that state: the driver ends the transaction INSIDE
# the arm call, the ISR clears the claim and asks for the next arm, and the claim written after
# the call over-wrote the clear. The test drives exactly that (plus the ordinary path, a driver
# refusal, a late completion and a controller release) and asserts the claim is NOT left standing
# and that the driver is asked again. RED is the same header with the pre-fix claim body:
#   bash .pio/probe/rxclaim_red.sh
echo "### native receive-claim tests (a completion inside the arm call cannot leave a stale claim)"
build_run "rxclaim" "rx_claim_test.cpp"
echo

# The device half, structurally: RSBus.h must own the tested claim (no second boolean), take the
# generation BEFORE the driver is asked and verify the claim AFTER it, and - because RxArmTask runs
# at a higher priority and can consume the ISR's request while the arm call is in flight - the
# race branch must re-request that arm rather than returning "armed". The watchdog stays the guard
# under the claim for the driver's own abnormal ending, and a controller release must not leave a
# claim behind.
echo "### source guard: the receive claim is the tested one, and a release or a race cannot leave it standing"
RC_HDR="$ROOT/src/Core/Functions/RxClaim.h"
RC_RSBUS="$ROOT/src/Devices/Tamu_v2.0A/RSBus.h"
RC_IFACE="$ROOT/src/Core/Functions/AppInterface.h"
rc_fail=0

if ! grep -q '^#include "Core/Functions/RxClaim.h"' "$RC_RSBUS" ||
   [ "$(grep -c '^static RxReceiveClaim RxClaim;$' "$RC_RSBUS")" != 1 ]; then
    echo "FAIL $RC_RSBUS: the receive claim must be exactly one RxReceiveClaim from Core/Functions/RxClaim.h"
    rc_fail=1
fi
if grep -q 'static volatile bool RxArmed' "$RC_RSBUS"; then
    echo "FAIL $RC_RSBUS: the claim is a bare boolean again - the clear an ISR loses inside the arm call is back"
    rc_fail=1
fi
if [ "$(grep -c 'RxClaim.Completed();' "$RC_RSBUS")" != 1 ]; then
    echo "FAIL $RC_RSBUS: the ISR must count the completion in exactly one place (RxClaim.Completed)"
    rc_fail=1
fi
ARM_BODY=$(sed -n '/^static bool RS485RxArm()$/,/^}$/p' "$RC_RSBUS")
GEN_AT=$(printf '%s\n' "$ARM_BODY" | grep -n 'const uint32_t Gen = RxClaim.Generation();' | cut -d: -f1)
CALL_AT=$(printf '%s\n' "$ARM_BODY" | grep -n 'uhci_receive(BusUhci, RxDma' | cut -d: -f1)
CLAIM_AT=$(printf '%s\n' "$ARM_BODY" | grep -n 'RxClaim.Claim(Gen)' | cut -d: -f1)
if [ -z "$GEN_AT" ] || [ -z "$CALL_AT" ] || [ -z "$CLAIM_AT" ] ||
   [ "$GEN_AT" -ge "$CALL_AT" ] || [ "$CALL_AT" -ge "$CLAIM_AT" ]; then
    echo "FAIL $RC_RSBUS: RS485RxArm must take the generation BEFORE uhci_receive and verify the claim AFTER it"
    rc_fail=1
fi
RACE_BRANCH=$(printf '%s\n' "$ARM_BODY" | grep -A 16 'Outcome::EndedInsideCall')
if ! printf '%s\n' "$RACE_BRANCH" | grep -q 'RS485RxArmRaces = RS485RxArmRaces + 1;' ||
   ! printf '%s\n' "$RACE_BRANCH" | grep -q 'RxNeedArm = true;' ||
   ! printf '%s\n' "$RACE_BRANCH" | grep -q 'xTaskNotifyGive(RxArmTask);' ||
   ! printf '%s\n' "$RACE_BRANCH" | grep -q 'return false;'; then
    echo "FAIL $RC_RSBUS: a transaction that ended inside the arm call must report nothing held AND re-request the arm (counted)"
    rc_fail=1
fi
if [ "$(grep -c 'RxClaim.Release();' "$RC_RSBUS")" != 1 ] ||
   ! grep -q 'RxClaim.Release(); // a claim must not survive the controller it was made over' "$RC_RSBUS"; then
    echo "FAIL $RC_RSBUS: RS485RxRecover must release the claim before it tears the controller down"
    rc_fail=1
fi
if ! grep -q 'if (!RxClaim.IsArmed() || UART1.status.rxfifo_cnt == 0)' "$RC_RSBUS"; then
    echo "FAIL $RC_RSBUS: the 20 ms watchdog must still read the claim AND the UART's own FIFO count"
    rc_fail=1
fi
if ! grep -q 'rxtrans stuck=%lu restart=%lu partial=%lu races=%lu' "$RC_IFACE" ||
   ! grep -q 'extern uint32_t RS485RxArmRaces;' "$RC_IFACE"; then
    echo "FAIL $RC_IFACE: the BUSGATE rxtrans line must report the arm races beside stuck/restart/partial"
    rc_fail=1
fi
[ $rc_fail = 0 ] && echo "PASS: one tested claim, generation before the driver and verification after it, the race re-arms, and a release clears it"
fail=$((fail + rc_fail))
echo

# ---- the four regressions of the second-pass review (t_ab6c7bdc) ----
#
# Two of the four live in wiring that cannot be linked on the host - the deferred ring's origin and the
# latch's stack read - so they are asserted here on the source, while the decisions they feed run in
# bus_gate_test.cpp and ble_latch_test.cpp above. The guards are separate scripts because each names
# the defect it pins and can be run on its own.
echo "### source guard: a deferred frame carries its origin, and an answer-less hold is counted"
if ! bash "$ROOT/test/native/bus_defer_guard.sh" "$BG_IFACE" "$BG_DISPATCH" "$BG_GATE"; then
    fail=$((fail + 1))
fi
echo

# t_a20f0442: the core's OWN requests (a subscription install/renewal, a script's foreign register
# access, a confirm-required value update) have no app link to report back on, and the dispatcher
# used to discard `SendAndVerifyPacket`'s result for them - a request that exhausted its three
# retries never existed while its caller believed it had been sent. The counter that names it
# (AppBusCoreRequestLost) is device-layer wiring, so it is pinned on the source, and the guard is
# its own script so it can be re-run against the pre-fix dispatcher and watched to FAIL:
#   bash test/native/bus_core_lost_guard.sh src/Core/Functions/AppInterface.h \
#       src/Core/Functions/Dispatcher.h src/Devices/Tamu_v2.0A/RSBus.h
echo "### source guard: a lost core-origin request is counted, beside AppBusSendFails, and printed"
if ! bash "$ROOT/test/native/bus_core_lost_guard.sh" "$BG_IFACE" "$BG_DISPATCH" \
     "$ROOT/src/Devices/Tamu_v2.0A/RSBus.h"; then
    fail=$((fail + 1))
fi
echo

echo "### source guard: a forwarded Register write lost on the wire is sent again, with the app's TRID"
if ! bash "$ROOT/test/native/bus_retry_guard.sh" "$BG_IFACE"; then
    fail=$((fail + 1))
fi
echo

echo "### source guard: the latch's liveness read allocates nothing, and its heal ends the session"
if ! bash "$ROOT/test/native/ble_liveness_guard.sh" "$BG_BLE"; then
    fail=$((fail + 1))
fi
echo

# ---- the radio's survival fixes (t_44676a52) ----
#
# The decisions live in three host-tested headers; what the source guards pin is the WIRING - that the
# device code goes through them rather than keeping a second copy of the old behaviour beside them.
BLE_SRC="$ROOT/src/Devices/Tamu_v2.0A/AppBLE.h"
USB_SRC="$ROOT/src/Devices/Tamu_v2.0A/AppUSB.h"
IFACE_SRC="$ROOT/src/Core/Functions/AppInterface.h"
ls_fail=0

# (A/B) The single-session latch: no bare handle, every teardown routed through the supervisor, the
# pairing deadline armed on the refusal paths too, and the tick supervising the latch.
if ! grep -q 'BleLatchTake(StaticBleLatch, ConnInfo.getConnHandle())' "$BLE_SRC" ||
   ! grep -q 'BleLatchSupervise();' "$BLE_SRC" ||
   ! grep -q 'BleLatchTick(StaticBleLatch, BleHandleLive(StaticBleLatch.Drop),' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: the connect gate and the tick must use the host-tested latch (BleLinkLatch.h)"
    ls_fail=1
fi
# The self-heal is checked against the STACK's own connection table, not against our own flags, and a
# link that never held the session must not clear the session's state when it ends. The stack read
# itself (one allocation-free ble_gap_conn_find) and the heal's WasSession hand-off are pinned by
# test/native/ble_liveness_guard.sh below - the greps here only say the latch is asked at all.
if ! grep -q 'BleLatchHeld(StaticBleLatch) && !BleHandleLive(StaticBleLatch.Session)' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: a stale latch must be detected from the stack's live-connection table"
    ls_fail=1
fi
if [ "$(grep -c 'BleConnHandle' "$BLE_SRC")" != 0 ]; then
    echo "FAIL $BLE_SRC: the bare BleConnHandle is back - the latch must own the session handle"
    ls_fail=1
fi
# Two disconnect call sites only: BleDropLink (which records and checks the answer) and the
# supervisor's retry. Anywhere else is a refusal that throws its answer away again.
if [ "$(grep -c -- '->disconnect(' "$BLE_SRC")" != 2 ]; then
    echo "FAIL $BLE_SRC: a teardown bypasses BleDropLink, so its result is unchecked again"
    ls_fail=1
fi
# The refusals arm the pairing deadline before returning (the six connect/auth refusal sites).
if [ "$(grep -c 'BleArmSecureDeadline(ConnInfo.getConnHandle(), BLE_REFUSAL_GRACE_MS' "$BLE_SRC")" != 6 ]; then
    echo "FAIL $BLE_SRC: a refusal path leaves a link up without a deadline (want 6 armed refusals)"
    ls_fail=1
fi
# The deadline is assigned in exactly one place - BleClearSecureDeadline - so it can never be zeroed
# before the drop has been handed to the supervisor (which is what B was).
if [ "$(grep -c '^    BleSecureDeadlineMs = 0;' "$BLE_SRC")" != 1 ]; then
    echo "FAIL $BLE_SRC: the deadline is cleared somewhere other than BleClearSecureDeadline (it must follow the drop, not precede it)"
    ls_fail=1
fi

# (C) The RX assembler: bounded, timed, and its resync resets the packet parser with it.
if ! grep -q 'StaticBleRxAssembler.Feed((uint8_t)Value\[i\], TimeFromBoot(), &Byte)' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: the assembler is fed without its clock, so a truncated chunk desyncs for ever"
    ls_fail=1
fi
if ! grep -q 'if (F.Resynced)' "$BLE_SRC" || ! grep -q 'BleParser.Reset();' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: a resync must reset the packet parser too (the caller's half of the realignment)"
    ls_fail=1
fi
if ! grep -q 'StaticBleRxAssembler.MaxNeed = BleMaxChunkForMtu(MTU);' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: the assembler's bound does not follow the negotiated MTU"
    ls_fail=1
fi

# (D) The USB TX path: a bounded pass, and a skip that does not depend on BLE being active.
if grep -q 'pdMS_TO_TICKS(50)' "$USB_SRC" || ! grep -q 'pdMS_TO_TICKS(USB_TX_WRITE_MS)' "$USB_SRC"; then
    echo "FAIL $USB_SRC: a 50 ms write is back - one pass could block 200 ms again"
    ls_fail=1
fi
if ! grep -q '#define USB_TX_PASS_BUDGET_MS 20' "$USB_SRC" || ! grep -q 'Attempt < 2' "$USB_SRC"; then
    echo "FAIL $USB_SRC: the pass budget must stay 20 ms (two writes of 10 ms)"
    ls_fail=1
fi
if ! grep -q 'AppUSBActive() && TxRing && !AppUsbTxStalled()' "$IFACE_SRC"; then
    echo "FAIL $IFACE_SRC: TxFlush must skip only a STALLED USB port - a silent host may be waiting for a slow reply"
    ls_fail=1
fi
# Card t_334a1347: the silence test used to be part of that skip, on the assumption that a host
# that says nothing is waiting for nothing. Any reply the core owes on a deadline longer than the
# ~500 ms window broke it - the bootloader passthrough settles its refusal after 1 s, and that
# FLAG_FAIL was queued and never pumped: 3 of 128 passthrough requests were answered by nothing at
# all on the rig while the core's own counters said `ok=125 timeout=3 req=128`. The dead-port case
# is the stall test's (Blocks/UsbTxStall.h), which also purges the ring.
if grep -q '^[^/]*TxRing && !AppUsbSilent()' "$IFACE_SRC"; then
    echo "FAIL $IFACE_SRC: the silent-host test is back in TxFlush - it suppresses every reply slower than ~500 ms (the passthrough deadline FAIL included)"
    ls_fail=1
fi
if ! grep -q 'UsbTx.TakeReport(Now)' "$USB_SRC" || ! grep -q 'UsbTx.Clear();' "$USB_SRC"; then
    echo "FAIL $USB_SRC: the stall must be purged once per episode and cleared when the host speaks"
    ls_fail=1
fi

# Card t_334a1347: every passthrough early return answers. A request the core cannot encode used
# to `return;` with no reply at all, which the app cannot tell from a dead node - it just waits out
# its own timeout. The three refusals (busy, short write, short read) each build a FLAG_FAIL frame.
DEVSVC_SRC="$ROOT/src/Core/Services/Device.h"
if ! grep -q 'RefuseShortRequest(Frame, 4 + Bootloader::PAYLOAD_SIZE)' "$DEVSVC_SRC" ||
   ! grep -q 'RefuseShortRequest(Frame, 4)' "$DEVSVC_SRC"; then
    echo "FAIL $DEVSVC_SRC: a passthrough request with a short payload must be refused with FLAG_FAIL, not ignored"
    ls_fail=1
fi

# (E) A radio start that fails is backed off, not re-initialised every pass.
if ! grep -q 'BleRadioStartAttempt();' "$BLE_SRC" || ! grep -q 'if (BleStartGaveUp)' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: a failed radio start must go through the backoff/give-up path"
    ls_fail=1
fi
if grep -q 'AppBLERadioStart(); // first enable' "$BLE_SRC"; then
    echo "FAIL $BLE_SRC: the unbounded start site is back"
    ls_fail=1
fi
[ $ls_fail = 0 ] && echo "PASS: the latch is supervised, the assembler bounded and timed, the USB pass capped and skipped, the radio start backed off"
fail=$((fail + ls_fail))
echo

# t_d9feed1d: a raw bootloader send must never destroy the reply it meets in its own echo window.
# A node in bootloader answers one silence window (~704 us) after our last byte, so for read/write
# the reply's leading bytes land inside the LAST chunk's echo read. Reading the chunk and
# memcmp-ing it against what was sent turned that answer into a "collision", threw the bytes away
# and declared the send failed - so no DAS could be flashed. The echo is read byte by byte and
# classified (Bootloader::ClassifyEchoByte) instead, and the start of a reply is handed to the
# sink, so the guard pins the four things that make that true:
#   - no chunk-wide compare in the raw send (a memcmp is the defect coming back);
#   - the echo read is one byte, and every byte goes through the classifier;
#   - a reply byte is handed to BootloaderRxSink instead of being dropped;
#   - the three outcomes are counted apart (short / collision / early reply) and reported in the
#     passthrough's totals line, so a rig read-back can tell them apart without a rebuild.
echo "### source guard: a raw bootloader send keeps the reply it meets in its own echo window"
TAMU_RSBUS=${TAMU_RSBUS:-$ROOT/src/Devices/Tamu_v2.0A/RSBus.h}
DEVSVC_SRC=${DEVSVC_SRC:-$ROOT/src/Core/Services/Device.h}
RAW_SEND=$(sed -n '/^bool RS485SendRaw(const uint8_t \*Data, size_t Len)/,/^}/p' "$TAMU_RSBUS")
raw_fail=0
if [ -z "$RAW_SEND" ]; then
    echo "FAIL $TAMU_RSBUS: RS485SendRaw was not found - this guard cannot see the raw send"
    raw_fail=1
fi
if printf '%s\n' "$RAW_SEND" | grep -q 'memcmp'; then
    echo "FAIL $TAMU_RSBUS: the raw send compares a whole chunk again - an early reply fails the compare and is discarded"
    raw_fail=1
fi
if ! printf '%s\n' "$RAW_SEND" | grep -q 'RS485RxRead(&RxByte, 1,'; then
    echo "FAIL $TAMU_RSBUS: the raw send's echo must be read one byte at a time"
    raw_fail=1
fi
if ! printf '%s\n' "$RAW_SEND" | grep -q 'ClassifyEchoByte(Data\[Echoed\], RxByte)'; then
    echo "FAIL $TAMU_RSBUS: every echo byte must be classified (echo / reply / collision)"
    raw_fail=1
fi
if ! printf '%s\n' "$RAW_SEND" | grep -q 'BootloaderRxSink(RxByte)'; then
    echo "FAIL $TAMU_RSBUS: a reply byte met in the echo window must be handed to the bootloader sink"
    raw_fail=1
fi
for raw_counter in RS485RawShortEcho RS485RawCollisions RS485RawEarlyReplies; do
    if ! grep -q "uint32_t $raw_counter = 0;" "$TAMU_RSBUS"; then
        echo "FAIL $TAMU_RSBUS: $raw_counter is gone - the three echo outcomes would merge into one again"
        raw_fail=1
    fi
done
if ! grep -q 'rawreply=%lu' "$DEVSVC_SRC"; then
    echo "FAIL $DEVSVC_SRC: the passthrough totals line must report rawshort/rawcoll/rawreply"
    raw_fail=1
fi
# The sink has to exist WHEN the send classifies a reply, and the node can answer inside the
# send: arming it after RS485SendRaw returns is the race that loses the answer to the assembler.
ARM_LINE=$(grep -n 'BootloaderRxSink = \[\]' "$DEVSVC_SRC" | head -1 | cut -d: -f1)
SEND_LINE=$(grep -n 'if (!RS485SendRaw(Raw, Len))' "$DEVSVC_SRC" | head -1 | cut -d: -f1)
if [ -z "$ARM_LINE" ] || [ -z "$SEND_LINE" ] || [ "$ARM_LINE" -ge "$SEND_LINE" ]; then
    echo "FAIL $DEVSVC_SRC: the bootloader sink must be armed BEFORE the raw request goes out"
    raw_fail=1
fi
[ $raw_fail = 0 ] && echo "PASS: the raw send reads the echo byte by byte, classifies it, and hands an early reply to the sink instead of discarding it"
fail=$((fail + raw_fail))
echo

# t_99f85cd3: every passthrough FAILURE carries its one-byte reason, so a refusal the core decided
# (busy, malformed) is never reported to the app as a node's silence. DeviceService cannot be linked
# on the host (it pulls the whole device layer), so the four paths and their byte are pinned on the
# source, in the Doc's terms (Docs/Services/Bootloader.md, the reason table):
#   - one constant per reason, carrying the spec's values 0x01-0x04;
#   - every failure path routes its reply through SendPassthroughFail with its own constant, and no
#     failure path still builds a payload-less FLAG_FAIL of its own - that shape IS the bug (the app
#     then cannot tell "retry in a moment" from "the node is not there");
#   - the reason byte is the reply's WHOLE payload (len 1), and the four counters the rig reads are
#     the four reasons (busy/short/timeout/nodefail).
echo "### source guard: every passthrough failure carries its one-byte reason"
REASON_SRC=${REASON_SRC:-$ROOT/src/Core/Services/Device.h}
reason_ok=0
# (1) the constants carry the doc's values.
for R in "KPtReasonBusy *= *0x01" "KPtReasonMalformed *= *0x02" \
         "KPtReasonTimeout *= *0x03" "KPtReasonNodeFail *= *0x04"; do
    if ! grep -qE "static constexpr uint8_t $R;" "$REASON_SRC"; then
        echo "FAIL $REASON_SRC: the reason constant '$R' is missing or carries another value"
        reason_ok=1
    fi
done
# (2) every refusal the core decides is answered by at least one path, through the one builder. The
# node's own failure frame (0x04) is not a refusal the core decides - check (3) pins its reply path.
for R in KPtReasonBusy KPtReasonMalformed KPtReasonTimeout; do
    if ! grep -qE "SendPassthroughFail\(.*, *$R\);" "$REASON_SRC"; then
        echo "FAIL $REASON_SRC: no failure path answers with $R"
        reason_ok=1
    fi
done
# (3) the three paths the app must not confuse: busy refuses without the bus, the deadline answers
# 0x03, the node's own failure frame answers 0x04.
if ! grep -qE 'SendPassthroughFail\(Frame.IdSrc, Frame.Cmd, Frame.Trid, KPtReasonBusy\);' "$REASON_SRC" ||
   ! grep -qE 'SendPassthroughFail\(PtSrc, PtCmd, PtTrid, KPtReasonTimeout\);' "$REASON_SRC" ||
   [ "$(grep -c 'Fail = KPtReasonNodeFail;' "$REASON_SRC")" != 2 ]; then
    echo "FAIL $REASON_SRC: the busy refusal, the deadline and the node's failure frame must each answer their own reason"
    reason_ok=1
fi
# (4) no failure path builds a payload-less FLAG_FAIL of its own any more.
if grep -qE 'FLAG_FAIL, nullptr, 0\)' "$REASON_SRC"; then
    echo "FAIL $REASON_SRC: a failure path still builds a payload-less FLAG_FAIL - the reason byte is missing"
    reason_ok=1
fi
# (5) the failure reply's WHOLE payload is the reason byte: one byte, and nothing else.
if ! grep -qF 'FLAG_FAIL, &Reason, 1);' "$REASON_SRC" ||
   ! grep -qE 'void SendPassthroughFail\(uint16_t Src, uint16_t Cmd, uint16_t Trid, uint8_t Reason\);' "$REASON_SRC"; then
    echo "FAIL $REASON_SRC: a failure reply must carry the one-byte reason and nothing else"
    reason_ok=1
fi
# (6) the success path is untouched: identify and read still forward their 36-byte body, and no
# success carries a reason.
if [ "$(grep -c 'OutLen = sizeof(Out);' "$REASON_SRC")" != 2 ]; then
    echo "FAIL $REASON_SRC: the identify/read forward path changed - the success reply must stay byte-identical"
    reason_ok=1
fi
# (7) the four reasons are countable on the rig without the app.
if [ "$(grep -c 'PtNodeFail = (uint16_t)(PtNodeFail + 1);' "$REASON_SRC")" != 1 ] ||
   ! grep -q 'busy=%u short=%u' "$REASON_SRC" ||
   ! grep -q 'timeout=%u nodefail=%u' "$REASON_SRC"; then
    echo "FAIL $REASON_SRC: the BLPT totals line must count the four reasons apart (busy/short/timeout/nodefail)"
    reason_ok=1
fi
[ $reason_ok = 0 ] && echo "PASS: the four failure reasons have one constant each, every failure path answers its own, and the byte is the reply's whole payload"
fail=$((fail + reason_ok))
echo

# t_ad936ecc: a bootloader flash session HOLDS the LED frame. The WS2812 frame is bit-banged
# inside a critical section, so that pass (2 x 11.647 ms per DAS request, wire 0.23 ms) is the
# quantum of every ladder round trip. DeviceService cannot be linked on the host, so the contract
# is pinned on the source:
#   - the session is entered when a ladder command is ANSWERED (the poll's reply branch), never on
#     the request - a probe of a node that is not in its bootloader is silence, and entering there
#     would freeze the display for 30 s for nothing;
#   - it is ended by the jump's settle (ack, timeout or a send that never left) and by the idle
#     backstop - a client that dies mid-session must not freeze the display forever;
#   - the main loop renders and latches the strip ONLY when the session is not live, and the frame
#     rate EMA is rebaselined afterwards instead of reporting the whole session as one frame.
echo "### source guard: a flash session holds the LED frame (no render, no latch)"
SESSION_SRC=${SESSION_SRC:-$ROOT/src/Core/Services/Device.h}
SESSION_MAIN=${SESSION_MAIN:-$ROOT/src/Devices/Tamu_v2.0A/Main.h}
session_ok=0
# (1) the idle backstop is a named 30 s constant (longer than the 1 s reply deadline it sits over).
if ! grep -qE 'static constexpr uint32_t KPtSessionIdleMs *= *30000;' "$SESSION_SRC"; then
    echo "FAIL $SESSION_SRC: the idle backstop must be a named 30 s constant (KPtSessionIdleMs)"
    session_ok=1
fi
# (2) the session is entered in the poll's ANSWER branch, not in the request handler, and not for
# the jump (which only ever ends it).
POLL_LINE=$(grep -n 'inline void DeviceService::PollBootloaderPassthrough()' "$SESSION_SRC" | head -1 | cut -d: -f1)
ENTER_LINE=$(grep -n 'PtSession = true;' "$SESSION_SRC" | head -1 | cut -d: -f1)
if [ -z "$POLL_LINE" ] || [ -z "$ENTER_LINE" ] || [ "$ENTER_LINE" -le "$POLL_LINE" ] ||
   [ "$(grep -c 'PtSession = true;' "$SESSION_SRC")" != 1 ] ||
   ! grep -q 'if (PtCid != 0x25)' "$SESSION_SRC"; then
    echo "FAIL $SESSION_SRC: the session must start on an ANSWERED ladder command (not on the request, and not on a jump)"
    session_ok=1
fi
# (3) the jump ends it on every way a jump can settle: its ack, its deadline, a send that failed.
if [ "$(grep -c 'if (PtCid == 0x25) EndFlashSession();' "$SESSION_SRC")" != 2 ] ||
   [ "$(grep -c 'if (Cid == 0x25) EndFlashSession();' "$SESSION_SRC")" != 1 ]; then
    echo "FAIL $SESSION_SRC: a settled jump (ack, timeout, send failure) must end the flash session"
    session_ok=1
fi
# (4) the idle timeout is enforced in the once-per-pass query the main loop calls - not nowhere.
if ! sed -n '/inline bool DeviceService::BootloaderSessionActive()/,/^}/p' "$SESSION_SRC" |
        grep -q 'KPtSessionIdleMs'; then
    echo "FAIL $SESSION_SRC: BootloaderSessionActive() must enforce the idle backstop"
    session_ok=1
fi
# (5) the main loop holds the frame: the session is asked FIRST, and both the render and the latch
# sit behind it. A render left above the test renders every pass and buys nothing.
SESSION_TEST_LINE=$(grep -n 'DeviceSvc.BootloaderSessionActive()' "$SESSION_MAIN" | head -1 | cut -d: -f1)
RENDER_LINE=$(grep -n 'Display1.Render();' "$SESSION_MAIN" | head -1 | cut -d: -f1)
SEND_LINE=$(grep -n 'LED.SendParallel(' "$SESSION_MAIN" | head -1 | cut -d: -f1)
if [ -z "$SESSION_TEST_LINE" ] || [ -z "$RENDER_LINE" ] || [ -z "$SEND_LINE" ] ||
   [ "$SESSION_TEST_LINE" -ge "$RENDER_LINE" ] || [ "$RENDER_LINE" -ge "$SEND_LINE" ]; then
    echo "FAIL $SESSION_MAIN: the main loop must ask the session first and render/latch only when it is not live"
    session_ok=1
fi
# (6) the refresh rate is the DISPLAY's own measurement, over the frames it actually writes, and a
# gap longer than a second (a held frame) rebaselines instead of being averaged in as one period.
# The main loop no longer keeps an EMA of its own.
if grep -q 'FpsEma' "$SESSION_MAIN" ||
   [ "$(grep -c 'MeasureFrame' "src/Blocks/Vysi1Draw.h")" != 2 ] ||
   ! grep -q 'PeriodMs <= 1000' "src/Blocks/Vysi1Draw.h"; then
    echo "FAIL $SESSION_MAIN / src/Blocks/Vysi1Draw.h: the refresh rate must be measured by the display"
    echo "      over written frames, rebaselining after a gap over a second"
    session_ok=1
fi
[ $session_ok = 0 ] && echo "PASS: a passthrough flash session holds the LED frame, and a dead session times out in 30 s"
fail=$((fail + session_ok))
echo

# t_1aa4d734: the render stack's first phase (Docs/Services/Render.md) - the buffer format, the
# handle table rebuilt by decoding, every refusal by name, and the rasteriser for Rect/Ellipse/Poly
# plus Fill/BlendLinear/BlendRadial. render_test.cpp drives the real headers in src/Render/ and
# prints one line per case the card names; render_harness_run.sh builds the harness, writes a
# hand-authored buffer and runs it twice, which is the determinism the doc demands.
echo "### native render tests (decode, table, refusals, masks, blends, harness)"
build_run "render" "render_test.cpp"
echo
# t_6a119144: the same buffer, the same assertions, in the DAS's number shape - 32-bit only and
# no Vector/Matrix, where Number's multiply and divide are FixedMul32/FixedDiv32 rather than the
# 64-bit expressions the core selects. The two coverage fixes (the clamp before the multiply, and
# the ellipse's gradient-normalised distance) are arithmetic, so both shapes must measure the same.
echo "### native render tests (DAS shape: NUMBER_ONLY_32BIT + SCALAR_ONLY)"
build_run "render_das" "render_test.cpp" -DNUMBER_ONLY_32BIT -DSCALAR_ONLY
echo
if ! bash "$ROOT/test/native/render_harness_run.sh" "$OUT/render_harness"; then
    fail=$((fail + 1))
fi
echo

# t_6522134f: the render service (Docs/Services/Render.md "Service" and "Editing and Script
# Access"). render_service_test.cpp drives the REAL RenderStore through the REAL RenderService
# over the REAL StorageBlockFS on a fake 16 KB NOR flash, with the packets a client would send -
# so what is asserted is the bytes and flags that leave the device, and every refusal quoted is
# the firmware's own log line. The ten cases are the card's, in its words.
echo "### native render service tests (buffers, editing by handle, .RD_XX files)"
build_run "renderservice" "render_service_test.cpp" -DSTORAGE_FLASH_SIZE=16384 -DSTORAGE_BLOCK_SIZE=256
echo

# Tool test: the packaging layer. tools/pack_firmware.py turns a built image plus its metadata
# into binaries/<target>-<version>.fw.zip - the image and a manifest.json naming its address,
# sha256, crc32 and padded length - and `--verify` re-checks a package against its own bytes. It
# packages synthetic images here, so it needs no build and no rig; what it pins is determinism
# (the same inputs give the same package bytes), the manifest's digests, and every refusal the
# tool must make: a tampered byte, the wrong target, a missing/empty/over-region image, and a
# stamp that cannot be read from (or no longer matches) the sources.
echo "### tool test: firmware packaging (deterministic .fw.zip + verifier)"
if python3 "$ROOT/test/tools/pack_firmware_test.py"; then
    echo "PASS: tools/pack_firmware.py packages deterministically and its verifier names a damaged package"
else
    fail=$((fail + 1))
fi
echo

exit $fail
