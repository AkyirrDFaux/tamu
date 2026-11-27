#pragma once

#include "Core/Functions/Packet.h"
#include "Core/Functions/BusDiag.h" // rejected-frame records, shared with the BUSGATE dump
#include "Core/Functions/BusRate.h" // RSBUS_BAUD, the wire byte/frame time, the silence floor
#include "Core/Types/Number.h" // RawRand() for CSMA backoff

// Shared RS-485 bus receive assembler (Core/Functions/Bus.h).
//
// Both the Tamu and the DAS previously kept byte-identical copies of this state
// machine in their own RSBus.h. It only differs in HOW a byte is pulled from the
// UART, so the machine lives here and each device supplies a tiny byte-source
// callback. The assembly state is static per template instantiation, so every
// device gets its own independent machine.
//
// The bus RATE lives in BusRate.h, not here: the DAS bootloader includes that one and must not
// pull this file's templates and counters in behind it (4 B of flash spare on that image).

// ---------------------------------------------------------------------------------------------
// CSMA/CD timings. Docs/RSBus and Packets.md: the silence window is 8 + priority/8 + a random 0-3
// bytes. A wire byte is 10 bit times (8N1) - see RS485_BYTE_TIME_US in BusRate.h.
// ---------------------------------------------------------------------------------------------
#define RS485_RETRIES 3
#define RS485_SILENCE_BYTES 8
#define RS485_SILENCE_TIMEOUT_MS 100

// RS485_SILENCE_FLOOR_US (10 us), RS485_FRAME_US and RS485_FRAME_MS all live in BusRate.h, next to
// the rate they derive from.

// The retry backoff, in milliseconds (cards t_763b4cde / t_d7802076).
//
// The original expression was `(RawRand() % 16) + 1` ms, and it was a lockstep generator rather
// than jitter:
//   * RANGE - 1..16 ms against a 2.80 ms frame: a 1 ms draw is under half a frame, which the
//     silence window afterwards (174-264 us) absorbs, so the retry could re-enter the collision it
//     was backing off from.
//   * PHASE - RawRand() is the LCG s' = 13s + 9 (mod 16) in its low nibble, a cycle of length
//     exactly 16 (14,15,12,5,10,11,8,1,6,7,4,13,2,3,0,9 repeating). Two nodes drawing at the same
//     call index re-drew the SAME delay on attempts 2 and 3, so a collision repeated in lockstep.
//
// The first replacement (t_763b4cde) grouped the delay as `(Addr * 5 + Attempt) & 7` and was still
// a lockstep generator, only with a longer period: the group read the address only through
// `Addr mod 8` and the sub term through `Addr mod 4`, so two nodes whose addresses differ by a
// multiple of 8 - 0.1 and 0.9 on one net, any two nets' node 1 - drew an identical group AND an
// identical sub term, and stayed in phase for ever. (Measured: the degenerate set was exactly the
// multiples of 8, the smallest 8.)
//
// The delay is now a 5-bit ADDRESS PHASE XORed with a draw:
//     phase = (Addr & 31) ^ ((Addr >> 5) & 31) ^ ((Addr >> 10) & 31)   -- 15 of the 16 bits
//     draw  = ((Rand >> 16) & 31) ^ Attempt
//     delay = 2 + (phase ^ draw) ms                                    = 2 .. 33 ms
//
// (The middle term is bits 5-9 and the last is bits 10-14, so bit 15 - net bit 5 - is not read: a
// pair whose addresses differ only in it, net 0 against net 32, is a kernel member as well. Those
// two devices are in different nets and a bus does not cross nets (Docs/RSBus and Packets.md,
// Network Structure), so no such pair ever contends for this medium.)
//
// * Why the pair separates within ONE attempt. XOR is a bijection, so two nodes that are still in
//   phase (same PRNG state and attempt, hence the same draw) keep exactly the difference their
//   ADDRESSES give them: the delays are equal only when phase(A) == phase(B). The phase is linear
//   over GF(2), so phase(A) ^ phase(B) == phase(A ^ B) and the fold's KERNEL is the whole story.
//   The kernel holds 2047 of the 65535 differences and its smallest member is 33, so the guarantee
//   is exactly this, and nothing wider:
//
//     two addresses whose XOR difference is 1..32 always draw different delays,
//     for every draw and every attempt.
//
//   The class it CANNOT tell apart is the kernel itself: the differences 33, 66, 99 ... i.e. pairs
//   that are 32, 96, 288 ... apart inside one net (10 address bits). Node 1 against node 32 is the
//   smallest (1 ^ 32 = 33); 0.3 against 0.34 is one a two-block net can really hold. Such a pair
//   draws identically whenever both PRNG states agree. (Card t_e707d153, E80. This comment used to
//   claim that "two nodes whose addresses differ in the low 5 bits never draw the same delay" -
//   false, and a rig-plausible pair: 3 & 31 = 3 and 34 & 31 = 2 differ there and still collide
//   (3 ^ 34 = 33). The XOR difference is the guarantee; the low bits are not.)
//
//   Card t_cafa3e7b asked whether that class is distinguishable after all - by address range,
//   register type, node role or transaction metadata - and whether a separating branch is missing
//   here. It is not distinguishable, and no branch is missing: there is nothing to remove, because
//   no code here ever claimed to separate it (the artifacts that used to hide the class were a false
//   sentence in this comment and a `if (B == 32) continue;` skip in the test, both gone). Each of
//   the four dimensions fails for its own reason:
//
//   * ADDRESS RANGE. The address is the INPUT of this map and the map has 32 slots, so a net's 1024
//     device numbers must share those 32 slots however the fold is arranged (pigeonhole): a class is
//     unavoidable for ANY 32-slot address schedule. The only schedule that separates a net needs a
//     distinct delay per device number - 1024 slots = 1024 ms of window - against a 300 ms transmit
//     stint (RS485_TX_STINT_MS) that three attempts share and a DAS whose Sleep() is a whole
//     millisecond. Widening the window MOVES the class instead of removing it: a 5-bit phase's
//     smallest kernel member is 33, a 6-bit phase's would be 65, and so on.
//   * NODE ROLE. A core is always its net's device 1 (NetId.h ApplyArmedNetId) and nodes are
//     allocated from 2 upwards, so the role is a FUNCTION of the address, not a field beside it. As
//     a non-linear term it does split off the members that straddle the role boundary - the core
//     against a node, 1/32, the smallest member - but the class's remaining members are two NODES
//     (3/34, 2/35, ...), where both sides have the same role and every role-derived term is equal. A
//     term that removes some members has not separated the class - and the class is reachable long
//     before a bus is exotic: device 32 is the first number that makes one possible (1 ^ 32 = 33),
//     i.e. 32 devices on ONE net is enough. (This rig's device numbers are 2, 3, 4, so it has no
//     degenerate pair at all: the phase separates every pair inside a 32-address block.)
//   * REGISTER TYPE. A frame's Cmd says what its SENDER is asking for; the other party in a
//     collision is whoever else was driving the line, and a sender cannot read that party's Cmd. The
//     ordinary collision is two contenders sending the SAME kind - two nodes answering, two nodes
//     installing a subscription - where any kind-derived term is equal on both sides.
//   * TRANSACTION METADATA. Priority, TrID, the target ID and the flags describe the sender's own
//     frame for the same reason. Priority is the one field the PROTOCOL itself shapes, and it is
//     already spent upstream: RS485WaitForSilence above scales the silence window by it
//     (8 + priority/8 + 0..3 bytes, Docs/RSBus and Packets.md), and it is equal on two contenders
//     sending the same priority - the default 8 for almost everything.
//
//   What the class actually costs on a bus whose PRNG states differ (the core seeds from esp_random,
//   the DAS from SysTick at boot) is the draw's own grid: a separated pair still lands on the same
//   slot in 1 draw of 32 per attempt, 1/1024 over both retries - not a lockstep, and the reason
//   nothing in the delay needed changing. The one device-unique term a node could fold into the draw
//   does not exist before it is addressed: `ShortAddress` stays 0 until the discover loop answers
//   (Devices/DAS_v0.1/Main.h), and the address it does have is the input the phase already reads.
//   test/native/bus_repeat_test.cpp TestBackoffClassNotSeparable measures the four dimensions, the
//   role split and the reachability above instead of trusting this paragraph.

// * The draw reads the TOP half of the PRNG state, whose period is the full 2^32, so the 16-step
//   low nibble never reaches the delay; XORing it over the phase moves the value uniformly over all
//   32 slots (every slot is reachable from every address) without disturbing the difference above.
// * Numbers. One frame is 129 bytes x 10 bit times / 460800 = 2.800 ms. The window is 2..33 ms =
//   0.71 .. 11.8 frames, chosen in whole milliseconds because both targets sleep in ms (the core's
//   scheduler tick, the node's `Sleep`). A separated pair is at least 1 ms apart = 0.36 frame =
//   3.8x the longest silence window (8 + 15/8 + 3 = 12 byte times = 264 us), so the earlier node is
//   still driving the line when the later one's silence wait ends; two independent draws differ by
//   10.7 ms on average, ((32^2 - 1) / (3 * 32)), i.e. 3.8 frames.
// * Budget. The window is UNCHANGED (2..33 ms), so RS485_TX_STINT_MS' worst case does not move: a
//   send draws at most 3 x 33 = 99 ms of backoff, and the 2 ms floor cannot starve a busy bus -
//   waiting for the line is the silence wait's job, not the backoff's.
//
// Deliberately NOT used: a real timer or a per-node seed. Either would also decorrelate two nodes,
// but a per-node term inside the draw lets it CANCEL the 1 ms address separation (equality becomes
// 1-in-32 for every pair instead of impossible), and the DAS cannot seed from its own address at
// boot anyway - `ShortAddress` stays 0 until the discover loop answers (Devices/DAS_v0.1/Main.h),
// so nothing device-unique exists before the first backoff is drawn.
inline uint8_t RS485BackoffMs(uint16_t Addr, uint8_t Attempt, uint32_t Rand)
{
    const uint32_t Phase = ((uint32_t)Addr & 0x1Fu) ^ (((uint32_t)Addr >> 5) & 0x1Fu)
                         ^ (((uint32_t)Addr >> 10) & 0x1Fu);
    const uint32_t Draw = ((Rand >> 16) & 0x1Fu) ^ (uint32_t)Attempt;
    return (uint8_t)(2u + ((Phase ^ Draw) & 0x1Fu));
}

// The transmit stint (cards t_4c9c5fa8 / t_45490cbe).
//
// One send is 1..RS485_RETRIES attempts on the device's MAIN task - on the core the same task that
// runs AppInterface.Pump, the display, the scripts and the radios - so every ms it blocks is a ms
// the app link is not served. Before this it could hold that task for ~770 ms: 3 attempts x
// (100 ms silence + 20 ms sync echo + 20 ms first-chunk echo + 100 ms tx-done + up to 16 ms
// backoff), and the app was mid-transaction. Three things bound it:
//
//   * ONE deadline for the whole send (RS485_TX_STINT_MS): an attempt that starts after it never
//     runs, and each attempt's silence window is clipped to what is left of it, so a continuously
//     busy or shorted bus costs the task the stint and not three full attempts on top of it;
//   * the echo and tx-done windows sized from the LINE: 3.5 and 7 whole frames (RS485_FRAME_US).
//     The figures were 10 ms and 20 ms at 460800 and this derivation reproduces both exactly, so
//     nothing changes at the shipping rate; at 2 MBaud they become 3 ms and 5 ms.
//   * every wait inside the send serves the caller's link work instead of stopping it
//     (RS485AppLinkTick on the core; the DAS has no link to serve), in slices: the silence wait
//     yields every 1 ms, the tx-done poll is RS485_TX_DONE_WAIT_MS (one RTOS tick, see below), the
//     backoff sleeps in RS485_BACKOFF_SLICE_MS.
//
// Worst case: RS485_TX_STINT_MS + the last attempt's non-wait work = 300 + (2 echo windows +
// tx-done deadline + one poll of overshoot + the largest backoff) = 384 ms at 460800, 355 ms at
// 2 MBaud. The longest stretch the app link goes unserved is one attempt's two echo windows plus
// the first tx-done poll (2 x RS485_ECHO_TIMEOUT_MS + RS485_TX_DONE_WAIT_MS = 30 ms at 460800,
// 16 ms at 2 MBaud): the echoes are the only blocking calls left in a send, they are back to back,
// and a tick between them would put a gap INSIDE the frame for the receiver.
// test/native/tx_stint_test.cpp measures both figures off the helpers below; the device reports the
// measured stint on the BUSGATE totals line as txstint=.
#define RS485_TX_STINT_MS 300

// A floor under the two windows, in whole milliseconds, that does not scale with the rate: they are
// TIMEOUTS, so their lower bound is the slowest legitimate appearance of the thing they wait for,
// not a fraction of the frame. Two physical facts set it - one 16-byte chunk of echo is 347 us at
// the slowest rate this tree supports (460800) plus the UHCI transaction-done wake, and a node's
// own reply waits one silence window (~704 us at 460800); 2 ms covers both with margin. At 2 MBaud
// the derived windows (3 ms / 5 ms) are already above it, so this changes nothing today - it is
// what stops a future faster rate from shrinking a window below what the hardware can answer in.
#define RS485_WINDOW_FLOOR_MS 2

// 3.5 whole frames, rounded up, floored: 10 ms at 460800, 5 ms at 1 MBaud, 3 ms at 2 MBaud.
#define RS485_ECHO_TIMEOUT_MS                                                          \
    (((RS485_FRAME_US * 7u + 1999u) / 2000u) > RS485_WINDOW_FLOOR_MS                    \
         ? ((RS485_FRAME_US * 7u + 1999u) / 2000u)                                      \
         : RS485_WINDOW_FLOOR_MS)
// 7 whole frames, rounded up, floored twice over: 20 ms at 460800, 10 ms at 1 MBaud, 5 ms at 2 MBaud.
#define RS485_TX_DONE_TIMEOUT_MS                                                       \
    (((RS485_FRAME_US * 7u + 999u) / 1000u) > (2 * RS485_WINDOW_FLOOR_MS)               \
         ? ((RS485_FRAME_US * 7u + 999u) / 1000u)                                       \
         : (2 * RS485_WINDOW_FLOOR_MS))
#define RS485_TX_DONE_SLICE_MS 2 // the intended poll granularity of the tx-done wait
#define RS485_BACKOFF_SLICE_MS 5 // one sleep inside the retry backoff

// The core's FreeRTOS tick rate. It is CONFIG_FREERTOS_HZ in every Tamu build (100 Hz), and
// RSBus.h pins the two equal with a static_assert; the DAS has no scheduler and never reaches the
// wait this sizes, so the value is only ever the core's.
#ifndef RS485_TICK_HZ
#define RS485_TICK_HZ 100
#endif

// A wait handed to an RTOS waits in TICKS, and round-trips a millisecond figure through
// `pdMS_TO_TICKS` - which FLOORS. At 100 Hz, `pdMS_TO_TICKS(2)` is ZERO ticks: the "2 ms slice" the
// tx-done wait was handed was not a wait at all, so the UHCI driver's own flush wait returned
// ESP_ERR_TIMEOUT (and logged `uhci: ... flush timeout`) whenever the transmit completion had not
// ALREADY landed - a poll that lost a microsecond race, printed as a driver timeout (card
// t_f14c6aa5: the message the rig has been reading as a TX stall, 0.2-9.5 % of requests in the three
// recorded runs, while `sendfails` stayed 0-2 and `txstint` never passed 77 ms of its 300 ms).
// Round the slice UP to a whole tick, so a wait that answers "timed out" really waited. In the
// healthy case this costs nothing: the completion posts from the ISR and wakes the blocked task.
constexpr uint32_t RS485TxDoneWaitMs(uint32_t SliceMs, uint32_t TickHz)
{
    if (TickHz == 0)
        return SliceMs; // no scheduler: the caller's own blocking call is the wait
    const uint32_t MsPerTick = (1000u + TickHz - 1u) / TickHz;
    return SliceMs < MsPerTick ? MsPerTick : SliceMs;
}

// What the device hands the tx-done wait: never less than one tick (10 ms at 100 Hz).
#define RS485_TX_DONE_WAIT_MS RS485TxDoneWaitMs(RS485_TX_DONE_SLICE_MS, RS485_TICK_HZ)

// RS485BackoffMs draws 2..33 ms (2 + the low 5 bits). Named so the stint's budget is computed from
// the same figure the draw obeys instead of restating it in a comment.
#define RS485_BACKOFF_MAX_MS 33

// The rate-derived constants are pinned per rate in BusRate.h. Here only the two windows, which are
// this file's business because the helpers below are bounded by them.
static_assert(RS485_ECHO_TIMEOUT_MS == (RSBUS_BAUD == 460800 ? 10 : RSBUS_BAUD == 1000000 ? 5 : 3),
              "3.5 frames, floored - reproduces the 10 ms the constant always had at 460800");
static_assert(RS485_TX_DONE_TIMEOUT_MS == (RSBUS_BAUD == 460800 ? 20 : RSBUS_BAUD == 1000000 ? 10 : 5),
              "7 frames, floored twice - reproduces the 20 ms the constant always had at 460800");

// No blocking call inside a send may stop the app link for longer than the card allows (50 ms).
static_assert(2 * RS485_ECHO_TIMEOUT_MS + RS485_TX_DONE_WAIT_MS <= 50,
              "the back-to-back echo windows plus one tx-done poll are the longest unserved stretch");
// ... and the send as a whole is the deadline plus one attempt's non-wait work. The +1 is real, not
// slack: the last attempt starts while the spent time is still under the deadline, so it can still
// spend its remaining clipped silence window - (start + deadline - start) is the deadline again, and
// the least a millisecond-gridded send can spend there is the grid's own 1 ms. The tx-done term is
// its deadline PLUS one poll, because the deadline is only checked when a blocked poll returns.
static_assert(RS485_TX_STINT_MS + 1 + 2 * RS485_ECHO_TIMEOUT_MS + RS485_TX_DONE_TIMEOUT_MS +
                      RS485_TX_DONE_WAIT_MS + RS485_BACKOFF_MAX_MS <=
                  400,
              "the transmit stint's worst case outgrew the budget (see Issues E78/E81 neighbours)");
// The RAW (bootloader passthrough) send is bounded by the same deadline (card t_5eb19a27, E83). Its
// frame is shorter than a packet - the longest is a 39-byte write request = 3 chunks of 16 - so its
// attempt spends three echo windows instead of two, and the tx-done wait is a bounded spin on the
// UART status (RS485RawTxStalls counts one that never drains). Same ceiling, one window more:
// 394 ms at 460800 (300 + 1 + 30 + 20 + 10 + 33), 358 ms at 2 MBaud - inside 400 by 6 ms.
static_assert(RS485_TX_STINT_MS + 1 + 3 * RS485_ECHO_TIMEOUT_MS + RS485_TX_DONE_TIMEOUT_MS +
                      RS485_TX_DONE_WAIT_MS + RS485_BACKOFF_MAX_MS <=
                  400,
              "the raw send's stint (three echo windows) must stay inside the 400 ms budget too");

// Waits for the line to be silent for 8 bytes + Priority/8 + random 0-3 bytes, bounded by `CapMs`
// (RS485_SILENCE_TIMEOUT_MS unless the caller is inside a stint that has already spent part of its
// budget) so a continuously-busy or shorted bus cannot wedge the caller.
// Shared by both devices - they only differ in how the line is observed, how time is read and
// how the loop yields (DAS busy-waits, Tamu sleeps 1 ms):
//   active() - takes whatever the UART holds and returns true when the bus was active. A caller
//              that can keep the bytes (the Tamu's keep ring) MUST: a reply that is still arriving
//              has to survive the wait and reach the assembler. The old contract here was
//              "drain", and draining is what ate the node's answer and made a restore report a
//              silent node (card t_4c9c5fa8). The DAS still drains: its 2048 B of RAM has no room
//              for a keep ring and its echo check reads the same ring, so that half is not done.
//   now_us() - a microsecond clock (may wrap; only short spans are compared).
//   yield()  - a short cooperative pause for the tight retry loop.
template <typename ActiveFn, typename NowUs, typename YieldFn>
static void RS485WaitForSilence(uint8_t Priority, ActiveFn Active, NowUs NowUsCb, YieldFn YieldCb,
                               uint32_t CapMs = RS485_SILENCE_TIMEOUT_MS)
{
    uint32_t SilenceUs = (RS485_SILENCE_BYTES + (Priority / 8) + (RawRand() % 4)) * RS485_BYTE_TIME_US;
    // The protocol's window is scaled with the rate, but the physical turnaround inside it is not:
    // below the floor a transmitter would key its driver before the previous one released the line.
    if (SilenceUs < RS485_SILENCE_FLOOR_US)
        SilenceUs = RS485_SILENCE_FLOOR_US;
    uint32_t IdleSince = NowUsCb();
    uint32_t WaitStart = IdleSince;

    for (;;)
    {
        if (Active())
            IdleSince = NowUsCb(); // bus activity: restart the silence window
        if ((NowUsCb() - IdleSince) >= SilenceUs)
            return;
        if ((NowUsCb() - WaitStart) >= CapMs * 1000u)
            return; // Give up: transmit into the best window we had
        YieldCb();
    }
}

// Waits that keep the caller's link alive (card t_45490cbe).
//
// The retry backoff was one vTaskDelay() and the tx-done wait one uart_wait_tx_done() for its whole
// timeout (100 ms before that window was sized from the line), and either one stopped the whole
// task - the app link is mid-transaction during a send. They are loops here, with the chip-specific
// calls injected - the same shape as RS485WaitForSilence above, which is what lets
// test/native/tx_stint_test.cpp drive the real code on the host with a virtual clock instead of
// checking a comment:
//   now_us()   - a microsecond clock (may wrap; only short spans are compared).
//   tick()     - the link work: the core passes RS485AppLinkTick, which moves queued reply bytes
//                and ticks the radios and deliberately dispatches NOTHING (the send that is running
//                owns the wire; a dispatch could start a second transmit).
//   sleep_ms() - a short pause in whole milliseconds.
//
// `SliceMs` 0 means the poll itself already blocked (uart_wait_tx_done with a 2 ms timeout), so the
// loop adds no sleep of its own and the pacing is exactly what it was before this card.

// Polls `Done` until it answers true or `TimeoutMs` elapsed, ticking the link after every poll.
template <typename DoneFn, typename NowUs, typename TickFn, typename SleepMsFn>
static bool RS485WaitTicking(DoneFn Done, NowUs NowUsCb, TickFn TickCb, SleepMsFn SleepMsCb,
                             uint32_t TimeoutMs, uint32_t SliceMs)
{
    const uint32_t Start = NowUsCb();
    for (;;)
    {
        if (Done())
            return true;
        TickCb();
        if ((uint32_t)(NowUsCb() - Start) >= TimeoutMs * 1000u)
            return false;
        if (SliceMs != 0)
            SleepMsCb(SliceMs);
    }
}

// Sleeps `Ms`, ticking the link before the sleep and after every slice of it.
template <typename NowUs, typename TickFn, typename SleepMsFn>
static void RS485SleepTicking(NowUs NowUsCb, TickFn TickCb, SleepMsFn SleepMsCb, uint32_t Ms)
{
    const uint32_t Start = NowUsCb();
    for (;;)
    {
        TickCb();
        const int32_t LeftUs = (int32_t)(Ms * 1000u) - (int32_t)(uint32_t)(NowUsCb() - Start);
        if (LeftUs <= 0)
            return;
        SleepMsCb(LeftUs > RS485_BACKOFF_SLICE_MS * 1000
                      ? (uint32_t)RS485_BACKOFF_SLICE_MS
                      : (uint32_t)((LeftUs + 999) / 1000));
    }
}

// One TX drain: the driver's flush wait, then the UART's own wire-empty state (the core's
// RS485TxWaitWireEmpty, card t_f14c6aa5).
//
// TWO different faults live in here, and before this card the console could not tell them apart:
//   * the FLUSH phase hands the frame's descriptor back to the driver. Its "timeout" is the DRIVER's
//     wait on its tx transaction ring expiring - and with a slice the RTOS rounds to zero ticks that
//     answer meant "the completion is not in the queue yet", not "the driver did not complete".
//     Counted per poll, and the ring depth is sampled at the one that reported it;
//   * the WIRE-EMPTY phase polls the UART itself. A timeout there is the CALLER giving up on a FIFO
//     that stopped draining - a send that never finished, which nothing logged and (on the packet
//     path) nothing counted.
// Host-testable (test/native/tx_flush_test.cpp): the driver, the clock and the ring are injected, so
// a stalled driver, a zero-tick poll and a ring that is one descriptor deep all run here.
//   flush()       - one driver wait; true when the descriptor came back inside it.
//   wire_empty()  - the UART's "last bit is out" read.
//   depth()       - transactions still in the driver's tx ring.
//   now_us()      - a microsecond clock (may wrap; only short spans are compared).
//   tick()        - serves the caller's link after a failed flush poll.
//   wire_tick()   - serves it inside the wire-empty spin (the device adds a 10 us pause).
struct Rs485TxDrain
{
    bool Drained = false;  // every byte reached the wire inside TimeoutMs
    uint32_t Timeouts = 0; // flush polls that answered "timed out" (one driver log line each)
    uint32_t DepthMax = 0; // highest tx ring depth seen at such a poll
};

template <typename FlushFn, typename WireEmptyFn, typename DepthFn, typename NowUs, typename TickFn,
          typename WireTickFn>
static Rs485TxDrain RS485TxDrainWait(uint32_t TimeoutMs, FlushFn Flush, WireEmptyFn WireEmpty,
                                     DepthFn Depth, NowUs NowUsCb, TickFn TickCb,
                                     WireTickFn WireTickCb)
{
    Rs485TxDrain Result;
    const uint32_t Start = NowUsCb();

    for (;;)
    {
        if (Flush())
            break;
        Result.Timeouts++;
        const uint32_t DepthNow = Depth();
        if (DepthNow > Result.DepthMax)
            Result.DepthMax = DepthNow;
        TickCb();
        if ((uint32_t)(NowUsCb() - Start) >= TimeoutMs * 1000u)
            return Result; // the caller gave up: a send that never finished
    }

    for (;;)
    {
        if (WireEmpty())
        {
            Result.Drained = true;
            return Result;
        }
        if ((uint32_t)(NowUsCb() - Start) >= TimeoutMs * 1000u)
            return Result;
        WireTickCb();
    }
}

// How much a keep ring must hold (card t_5eb19a27, E82).
//
// Across ONE transmit the protocol's worst case is TWO whole frames, not one: a bootloader
// passthrough request carries no address (Docs/Services/Bootloader.md), so it is a BROADCAST and
// every node in bootloader mode on the segment answers it - two answers can be on the wire before
// the caller drains this ring. Each answer is a longest frame with its sync byte:
// 1 + 12 + MAX_PAYLOAD_SIZE = 129 B, so the requirement is 2 x 129 = 258 B. The old one-frame
// figure (129) let the second answer's head be refused, and a refused byte was an answer the
// assembler could never complete.
#define RS485_RX_KEEP_REQUIRED (2 * (1 + 12 + MAX_PAYLOAD_SIZE))

// Bytes taken off the UART while a transmitter is waiting for the line, kept for the assembler.
//
// A silence wait has to READ the UART: its job is to know whether bytes are still arriving, and
// the driver's ring (1024 B = 22 ms of line at 460800) is far too small to leave a whole reply in
// while the caller also waits out a silence window - a maximally long frame is 129 bytes, and a
// waiting sender that keeps reading is exactly what a busy bus produces. So the bytes are put here
// and ReceivePacket()'s byte source reads this ring FIRST: its bytes are older than anything the
// driver still holds, so frame order is preserved across the two sources.
//
// Host-clean (no UART, no RTOS) so the native tests drive the real type: order across the wrap,
// full detection, and - the point of the whole card - that a byte it cannot hold is REFUSED to
// its caller (which counts it) rather than silently dropped on the floor.
template <uint16_t Size>
struct BusRxKeepRing
{
    static_assert(Size > 0 && Size <= 4000, "a keep ring is a small byte FIFO");
    uint8_t Buf[Size];
    uint16_t Head = 0; // free-running; wrapped on access, so 16-bit subtraction detects full/empty
    uint16_t Tail = 0;

    uint16_t Count() const { return (uint16_t)(Head - Tail); }

    // Returns false when the ring is full: the caller must count that byte as destroyed. The
    // contents already kept are untouched (the older bytes are the older frame).
    bool Push(uint8_t Byte)
    {
        if (Count() >= Size)
            return false;
        Buf[Head % Size] = Byte;
        Head = (uint16_t)(Head + 1);
        return true;
    }

    bool Pop(uint8_t &Byte)
    {
        if (Head == Tail)
            return false;
        Byte = Buf[Tail % Size];
        Tail = (uint16_t)(Tail + 1);
        return true;
    }
};

// CRC + length validation for a fully-assembled frame (RX side).
// CRC covers everything from flags through the end of the payload (the payload_len field is
// the byte count, so the covered length is 11 + PayloadBytes()).
#ifdef TYPE_CORE
// Counted on the core only: it is the number that tells "the node's answer never reached this
// core" from "it reached it corrupted" when an app transaction times out (AppInterface.h's gate
// ring reports it). A node has no room for a diagnostic it cannot show (DAS RAM is 2048/2048 B).
uint32_t BusRxCrcRejects = 0;
// Every byte the RX path had to DROP since boot (card t_4c9c5fa8). Zero here means no received
// byte was ever thrown away, so "the node never answered" cannot be this core eating its answer:
// before this counter existed the silence wait drained replies into a 32-byte scratch array and
// nothing anywhere recorded it. It is reported in the BUSGATE totals line beside rxrejects.
uint32_t BusRxDestroyed = 0;
// Every byte the keep ring ACCEPTED (card t_5eb19a27, E82). The pair is what makes the drop
// readable rather than inferred: `kept` says the transmit window really did carry bytes that would
// have been binned, `rxdestroyed` says how many it could not hold, and their sum is what the core
// took off the line while a send blocked. One increment, in the keep ring's acceptance branch - the
// byte at that site is the one that survived.
uint32_t BusRxKept = 0;
#endif

inline int RxValidateFrame(PacketFrame *Data)
{
    if (Crc8(&Data->Flags, (uint16_t)(11 + PayloadBytes(*Data))) != Data->Crc8)
    {
#ifdef TYPE_CORE
        BusRxCrcRejects = BusRxCrcRejects + 1;
        // Name the frame the CRC refused: a window that expired with `rej=1` can then be matched
        // by TRID to the request it was answering (Core/Functions/BusDiag.h).
        BusRxRejectNote(Data->IdSrc, Data->Trid, Data->Cmd, (uint16_t)PayloadBytes(*Data));
#else
        (void)Data;
#endif
        return 0; // corrupted: keep scanning for the next 0xAA
    }
    return (int)(1 + 12 + PayloadBytes(*Data));
}

// @param Data Pointer to the struct where the packet will be stored. Assembly writes
//             directly into it, so the caller must pass the same buffer every call
//             (ProcessBus uses a single static frame).
// @param read_byte Callback returning one bus byte; must return false when no byte
//                  is currently available (device-specific UART pull).
// @return Total bytes read if successful (including start byte), 0 while incomplete.
//
// The assembly state persists across calls: a frame split across two ProcessBus()
// polls continues where it left off instead of being consumed and discarded. Bytes
// are only "spent" once; garbage before a 0xAA sync byte is skipped. If a sender
// aborts mid-frame, the stale stage consumes following bytes until length/CRC checks
// fail and the machine falls back to RX_SYNC.
template <typename ReadByte>
int ReceivePacketFrame(PacketFrame *Data, ReadByte ReadByteCb)
{
    if (!Data) return 0;

    enum RxStage : uint8_t { RX_SYNC, RX_HEADER, RX_PAYLOAD };
    static uint8_t Stage = RX_SYNC;
    static uint16_t Got = 0; // bytes of the current stage stored so far

    for (;;)
    {
        uint8_t Byte = 0;
        if (!ReadByteCb(Byte))
            break; // no more bytes available right now

        switch (Stage)
        {
        case RX_SYNC:
            if (Byte == 0xAA)
            {
                Stage = RX_HEADER;
                Got = 0;
            }
            // else: inter-frame garbage, skip
            break;

        case RX_HEADER:
            ((uint8_t *)Data)[Got++] = Byte;
            if (Got < 12)
                break;

            // Header complete: payload_len is the payload byte count.
            // A corrupt length could claim up to 255 bytes, beyond the payload buffer,
            // so reject such frames instead of overflowing.
            if (PayloadBytes(*Data) > MAX_PAYLOAD_SIZE)
            {
                Stage = RX_SYNC;
                Got = 0;
                break;
            }

            Stage = RX_PAYLOAD;
            Got = 0;
            if (Data->PayloadLen == 0)
            {
                // Zero-payload frames finish here.
                Stage = RX_SYNC;
                int Total = RxValidateFrame(Data);
                if (Total > 0)
                {
#ifdef TYPE_CORE
                    BusRxAsmNote(0, 0, 0);
#endif
                    return Total;
                }
            }
            break;

        case RX_PAYLOAD:
            Data->Payload[Got++] = Byte;
            if (Got >= PayloadBytes(*Data))
            {
                Stage = RX_SYNC;
                Got = 0;
                int Total = RxValidateFrame(Data);
                if (Total > 0)
                {
#ifdef TYPE_CORE
                    BusRxAsmNote(0, 0, 0);
#endif
                    return Total;
                }
            }
            break;
        }
    }
#ifdef TYPE_CORE
    // Publish the assembler's state (BusDiag.h): a window that expires while this is holding a
    // frame's head is a truncated answer, not silence.
    BusRxAsmNote(Stage, Got, (Stage == RX_PAYLOAD) ? PayloadBytes(*Data) : 0);
#endif
    return 0; // incomplete: more bytes may arrive later
}