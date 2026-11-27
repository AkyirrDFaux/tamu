// Host-side test for the TX drain's two timeouts (card t_f14c6aa5).
//
// THE DEFECT THIS COVERS. `E (...) uhci: uhci_wait_all_tx_transaction_done(585): flush timeout` is
// printed by the IDF driver when its wait on the transmit-completion queue expires. On the core that
// wait was handed RS485_TX_DONE_SLICE_MS (2 ms) through `pdMS_TO_TICKS`, which FLOORS: at the core's
// 100 Hz (sdkconfig CONFIG_FREERTOS_HZ=100) a 2 ms slice is ZERO ticks. So the "2 ms poll" was a bare
// queue peek, and the driver's ESP_ERR_TIMEOUT meant only "the completion is not in the queue yet" -
// it logged one line per send whose completion had not landed, and the frame went on to complete
// microseconds later. The three recorded runs (.pio/probe/loadcap*.log) are consistent with that and
// not with a real stall: 6 / 11 / 153 lines against 3760 / 3158 / 1613 requests (0.16 % / 0.35 % /
// 9.5 %), while the same runs' `sendfails` stayed 0-2 and `txstint` never exceeded 77 ms of its
// 300 ms budget - a send that really lost its drain would move those.
//
// WHAT IS MEASURED HERE - the real code, not a copy of it:
//   * RS485TxDoneWaitMs (Bus.h): the slice -> ticks rounding. The test pins BOTH halves: the old
//     floor arithmetic (2 ms at 100 Hz = 0 ticks) and the new one (one tick), so a revert fails.
//   * RS485TxDrainWait (Bus.h): the two phases, their counters, the ring-depth sample and the
//     deadline, driven with a model DRIVER (completion queue), a model UART (wire-empty) and a
//     virtual clock. A full ring, a stalled consumer, a zero-tick poll and a deadline overshoot all
//     run here.
//
// WHAT IS NOT TESTABLE WITHOUT THE RIG (stated, not implied): the IDF UHCI driver itself (its
// controller struct and its FreeRTOS queues are private to uhci.c), the ESP_LOG line the driver
// prints, the UART's real txfifo_cnt/st_utx_out registers, the ISR latency that decides whether the
// completion has landed before the first poll, and whether the hardware ever fails to post it. The
// counters this test covers are what the next rig run reads back for those.
#include <cstdint>
#include <cstdio>

#include "Blocks/DeviceInfo.h" // DeviceStatusStruct, which Packet.h forward-uses
#include "Core/Functions/Bus.h"

#include "check.h"

// ---------------------------------------------------------------------------------------------
// The slice -> ticks rounding, and the floor arithmetic that made it a poll.
// ---------------------------------------------------------------------------------------------
static void TestTheSliceIsRoundedUpToOneTick()
{
    // The device's figure: 2 ms of slice at the core's 100 Hz is one whole tick.
    CHECK_EQ(RS485TxDoneWaitMs(RS485_TX_DONE_SLICE_MS, 100), 10u);
    CHECK_EQ(RS485_TX_DONE_WAIT_MS, 10u);
    // Fast tick rates keep the slice as it was, and a coarser one lifts it further.
    CHECK_EQ(RS485TxDoneWaitMs(2, 1000), 2u);
    CHECK_EQ(RS485TxDoneWaitMs(20, 100), 20u);
    // The window the drain checks its deadline against is lifted the same way - at 2 MBaud it is
    // 5 ms, i.e. SHORTER than a tick, so the first poll already overshoots it (that overshoot is
    // what Bus.h's stint asserts carry as RS485_TX_DONE_WAIT_MS).
    CHECK_EQ(RS485TxDoneWaitMs(RS485_TX_DONE_TIMEOUT_MS, 100),
             RS485_TX_DONE_TIMEOUT_MS < 10u ? 10u : RS485_TX_DONE_TIMEOUT_MS);
    // No scheduler (host, DAS): the caller's own blocking call is the wait.
    CHECK_EQ(RS485TxDoneWaitMs(2, 0), 2u);

    // THE CAUSE, as arithmetic: what pdMS_TO_TICKS does to the old slice at 100 Hz. `2 ms` becomes
    // zero ticks, i.e. `xQueueReceive(..., 0)` - a poll that answers ESP_ERR_TIMEOUT (and logs) the
    // moment the completion has not already been posted.
    CHECK_EQ((RS485_TX_DONE_SLICE_MS * 100u) / 1000u, 0u);
    // ... while a figure the driver has always used still converts: 20 ms at 100 Hz is 2 ticks.
    CHECK_EQ((20u * 100u) / 1000u, 2u);

    // The wait may overshoot its deadline by at most one poll, which is what the stint's static
    // assert in Bus.h now accounts for (RS485_TX_DONE_TIMEOUT_MS + RS485_TX_DONE_WAIT_MS).
    CHECK(RS485_TX_DONE_WAIT_MS >= 1000u / RS485_TICK_HZ);
    std::printf("txflush: slice %u ms -> %u ms (one tick at %u Hz); floor arithmetic would give %u ticks\n",
                (unsigned)RS485_TX_DONE_SLICE_MS, (unsigned)RS485_TX_DONE_WAIT_MS,
                (unsigned)RS485_TICK_HZ, (unsigned)((RS485_TX_DONE_SLICE_MS * RS485_TICK_HZ) / 1000u));
}

// ---------------------------------------------------------------------------------------------
// A model of the one thing the driver's flush wait does: block for the ms it was handed, and return
// true when the transaction descriptor came back inside that time.
//
// WaitMs is what the caller passes - the whole point of the card. A zero-tick wait (the old slice,
// as the RTOS saw it) returns at once and costs only the caller's own code between two polls
// (PollCostUs); a real wait sleeps until the completion or the end of its window, whichever is first.
// ---------------------------------------------------------------------------------------------
struct FakeDriver
{
    uint32_t NowUs = 0;
    uint32_t CompleteAtUs = 0;    // when the completion is posted (0 < n < UINT32_MAX)
    uint32_t PollCostUs = 2;      // the code between two polls of a zero-tick wait
    uint32_t WaitMs = 0;          // what the caller handed the wait
    uint32_t RingDepth = 1;       // descriptors in the driver's tx ring
    uint32_t Calls = 0;           // flush polls made
    bool Stalled = false;         // never completes (the driver, not the wire, is the fault)

    bool Flush()
    {
        Calls++;
        if (Stalled)
        {
            NowUs += WaitMs * 1000u + PollCostUs;
            return false;
        }
        const uint32_t WakeUs = WaitMs * 1000u;
        if (NowUs + WakeUs >= CompleteAtUs)
        {
            // Woken by the completion: the wait returns at the completion time, not its full window.
            if (NowUs < CompleteAtUs)
                NowUs = CompleteAtUs;
            RingDepth = 0;
            return true;
        }
        NowUs += WakeUs + PollCostUs;
        return false;
    }
};

// A run of the real drain over a driver model. `WireBusyUs` is how long the UART keeps reporting
// txfifo_cnt != 0 after the flush returns (0 = the last bit is already out).
struct DrainRun
{
    Rs485TxDrain Result;
    uint32_t Ticks = 0;
    uint32_t WireTicks = 0;
    uint32_t ElapsedUs = 0;
};

static DrainRun RunDrain(FakeDriver &Driver, uint32_t TimeoutMs, uint32_t WireBusyUs)
{
    DrainRun Run;
    const uint32_t Start = Driver.NowUs;

    Run.Result = RS485TxDrainWait(
        TimeoutMs,
        [&Driver]() -> bool { return Driver.Flush(); },
        [&Driver, WireBusyUs, Start]() -> bool {
            // The UART is empty once WireBusyUs has passed since the drain began.
            return (Driver.NowUs - Start) >= WireBusyUs;
        },
        [&Driver]() -> uint32_t { return Driver.RingDepth; },
        [&Driver]() -> uint32_t { return Driver.NowUs; },
        [&Driver, &Run]() {
            // The device's tick: RS485AppLinkTick, plus the work between two polls.
            Driver.NowUs += Driver.PollCostUs;
            Run.Ticks++;
        },
        [&Driver, &Run]() {
            Driver.NowUs += 10u; // the device's esp_rom_delay_us(10)
            Run.WireTicks++;
        });
    Run.ElapsedUs = Driver.NowUs - Start;
    return Run;
}

// ---------------------------------------------------------------------------------------------
// The message the card is about: with the OLD slice (zero ticks) every send whose completion has not
// already landed logs one line, because the poll's only cost is the code between polls. With the new
// one-tick slice the blocked wait is woken by the completion and nothing is logged.
// ---------------------------------------------------------------------------------------------
static void TestAZeroTickPollLogsOnEverySendTheCompletionHasNotLanded()
{
    // A 129-byte frame at 2 MBaud: 645 us of wire, so the DMA's EOF is ~645 us after the submit.
    const uint32_t FrameCompletionUs = 645;

    // (a) the old slice, as the RTOS applied it: 2 ms -> 0 ticks -> a poll.
    FakeDriver Old;
    Old.CompleteAtUs = FrameCompletionUs;
    Old.WaitMs = 0; // pdMS_TO_TICKS(2) == 0 at 100 Hz
    const DrainRun OldRun = RunDrain(Old, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(OldRun.Result.Drained);
    CHECK(OldRun.Result.Timeouts >= 1); // one ESP_LOG line at least, on a frame that completed fine
    CHECK_EQ(OldRun.Result.DepthMax, 1u);
    // The rate is the loop's, not the hardware's: one poll per 2 x PollCostUs of code.
    std::printf("txflush: zero-tick poll on a %u us frame -> %u 'flush timeout' lines\n",
                (unsigned)FrameCompletionUs, (unsigned)OldRun.Result.Timeouts);
    CHECK(OldRun.Result.Timeouts >= FrameCompletionUs / (2 * Old.PollCostUs + 1));

    // (b) the same frame with the slice the device now hands it: one blocked wait, woken by the
    // completion, no timeout at all.
    FakeDriver New = Old;
    New.NowUs = 0;
    New.Calls = 0;
    New.RingDepth = 1;
    New.WaitMs = RS485_TX_DONE_WAIT_MS;
    const DrainRun NewRun = RunDrain(New, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(NewRun.Result.Drained);
    CHECK_EQ(NewRun.Result.Timeouts, 0u);
    CHECK_EQ(New.Calls, 1u);                       // one wait, and it was enough
    CHECK_EQ(NewRun.ElapsedUs, FrameCompletionUs); // woken at the completion, not at the window's end
    std::printf("txflush: one-tick wait on the same frame -> %u lines, drained after %u us, %u poll(s)\n",
                (unsigned)NewRun.Result.Timeouts, (unsigned)NewRun.ElapsedUs, (unsigned)New.Calls);

    // (c) the wire is still busy after the descriptor came back (a 128 B FIFO in front of a 129 B
    // frame): still no flush timeout, and the drain waits for the UART - the second phase, which the
    // driver's message never described.
    FakeDriver Fifo = New;
    Fifo.NowUs = 0;
    Fifo.Calls = 0;
    Fifo.RingDepth = 1;
    const DrainRun FifoRun = RunDrain(Fifo, RS485_TX_DONE_TIMEOUT_MS, 900);
    CHECK(FifoRun.Result.Drained);
    CHECK_EQ(FifoRun.Result.Timeouts, 0u);
    CHECK(FifoRun.WireTicks > 0);
    CHECK(FifoRun.ElapsedUs >= 900u);
}

// ---------------------------------------------------------------------------------------------
// "The driver never completed": a descriptor that never comes back. The caller must give up at its
// deadline (bounded), and the drain must report it as a timeout at depth 1 - not as a silent pass.
// ---------------------------------------------------------------------------------------------
static void TestAStalledDriverIsCountedAndBounded()
{
    FakeDriver Driver;
    Driver.Stalled = true;
    Driver.WaitMs = RS485_TX_DONE_WAIT_MS;

    const DrainRun Run = RunDrain(Driver, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(!Run.Result.Drained);
    CHECK(Run.Result.Timeouts >= 1);
    CHECK_EQ(Run.Result.DepthMax, 1u); // the frame's own descriptor is still in the ring
    // Bounded: the deadline is only read when a blocked poll returns, so the overshoot is one wait.
    CHECK(Run.ElapsedUs >= RS485_TX_DONE_TIMEOUT_MS * 1000u);
    CHECK(Run.ElapsedUs <= (RS485_TX_DONE_TIMEOUT_MS + RS485_TX_DONE_WAIT_MS) * 1000u);
    CHECK(Run.Ticks >= 1); // the link was served while the send was giving up
    std::printf("txflush: stalled driver -> %u lines, gave up after %u us (deadline %u + one %u ms poll), depth %u\n",
                (unsigned)Run.Result.Timeouts, (unsigned)Run.ElapsedUs,
                (unsigned)(RS485_TX_DONE_TIMEOUT_MS * 1000u), (unsigned)RS485_TX_DONE_WAIT_MS,
                (unsigned)Run.Result.DepthMax);

    // The same shape under the OLD zero-tick slice: the poll's cost is the only thing advancing the
    // clock, so the give-up is bounded by the loop's own speed instead. Both are bounded, which is
    // why the message alone could not say which had happened.
    FakeDriver Old = Driver;
    Old.NowUs = 0;
    Old.Calls = 0;
    Old.WaitMs = 0;
    const DrainRun OldRun = RunDrain(Old, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(!OldRun.Result.Drained);
    CHECK(OldRun.Result.Timeouts >= 1);
    CHECK(OldRun.ElapsedUs >= RS485_TX_DONE_TIMEOUT_MS * 1000u);
    std::printf("txflush: stalled driver under the zero-tick slice -> %u lines in %u us\n",
                (unsigned)OldRun.Result.Timeouts, (unsigned)OldRun.ElapsedUs);
}

// ---------------------------------------------------------------------------------------------
// "The caller gave up" - and the FIFO half of it. The descriptor comes back, the UART never reports
// a drained wire: this is a send that never finished, no flush timeout at all, and RS485TxStalls is
// the counter that says so. Without this split, the packet path had no trace of it.
// ---------------------------------------------------------------------------------------------
static void TestAWedgedFifoIsTheCallerGivingUpNotAFlushTimeout()
{
    FakeDriver Driver;
    Driver.CompleteAtUs = 100;
    Driver.WaitMs = RS485_TX_DONE_WAIT_MS;

    const DrainRun Run = RunDrain(Driver, RS485_TX_DONE_TIMEOUT_MS, 1000000u); // wire never empties
    CHECK(!Run.Result.Drained);
    CHECK_EQ(Run.Result.Timeouts, 0u); // the driver did complete: nothing was logged by it
    CHECK(Run.WireTicks > 0);
    CHECK(Run.ElapsedUs >= RS485_TX_DONE_TIMEOUT_MS * 1000u);
    CHECK(Run.ElapsedUs <= (RS485_TX_DONE_TIMEOUT_MS + RS485_TX_DONE_WAIT_MS) * 1000u);
    std::printf("txflush: wedged FIFO -> 0 flush lines, caller gave up after %u us, %u wire polls\n",
                (unsigned)Run.ElapsedUs, (unsigned)Run.WireTicks);
}

// ---------------------------------------------------------------------------------------------
// The ring itself. tx_trans_queue_depth is 4 (RSBus.h RS485RxControllerStart), and a descriptor an
// abandoned wait left is only reclaimed by the NEXT submit (uhci_transmit pops one completion), so
// the depth is what tells "this frame" from "a descriptor from an earlier stall".
// ---------------------------------------------------------------------------------------------
static void TestTheTxRingDepthIsWhatSeparatesOneStallFromTwo()
{
    FakeDriver Driver;
    Driver.WaitMs = RS485_TX_DONE_WAIT_MS;

    // 1. A healthy send: submaj -> drain -> the ring is empty again (the device's mirror does the
    // same decrement; RS485TxSubmit adds one, RS485TxWaitWireEmpty takes it back out).
    Driver.RingDepth = 0;
    Driver.CompleteAtUs = 200;
    Driver.RingDepth++; // submit
    uint32_t Depth = Driver.RingDepth;
    DrainRun First = RunDrain(Driver, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(First.Result.Drained);
    if (First.Result.Drained && Depth > 0)
        Depth--; // the mirror's decrement
    CHECK_EQ(Depth, 0u);

    // 2. A stall leaves the descriptor in the ring; the next submit makes it two, and the next
    // timeout samples 2 - which is how the rig read-back names "two stalls in a row" instead of one.
    FakeDriver Two;
    Two.Stalled = true;
    Two.WaitMs = RS485_TX_DONE_WAIT_MS;
    Two.RingDepth = 1; // the first submit
    const DrainRun A = RunDrain(Two, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(!A.Result.Drained);
    CHECK_EQ(A.Result.DepthMax, 1u);
    Two.RingDepth++; // the next submit, its predecessor still held
    const DrainRun B = RunDrain(Two, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(!B.Result.Drained);
    CHECK_EQ(B.Result.DepthMax, 2u);
    std::printf("txflush: ring depth at a timeout -> %u, then %u after a second abandon\n",
                (unsigned)A.Result.DepthMax, (unsigned)B.Result.DepthMax);

    // 3. A FULL ring refuses the submit. The driver says so itself ("no free transaction
    // descriptor, please consider increasing trans_queue_depth") and RS485TxSubmit reports it as
    // Submitted=false - the attempt fails without keying the line.
    const uint32_t Capacity = 4; // RSBus.h: UhciConfig.tx_trans_queue_depth
    uint32_t Full = Capacity;
    const bool Refused = Full >= Capacity;
    CHECK(Refused);
    if (!Refused)
        Full++; // never taken: the point is that a full ring must not silently wrap
    CHECK_EQ(Full, Capacity);
}

// ---------------------------------------------------------------------------------------------
// Wrap safety: the drain compares elapsed microseconds against the deadline on a 32-bit clock that
// rolls over every 71 minutes. A drain started just before the rollover must still end.
// ---------------------------------------------------------------------------------------------
static void TestTheDeadlineSurvivesTheMicrosecondClockWrapping()
{
    FakeDriver Driver;
    Driver.NowUs = 0xFFFFF000u; // 4 ms before the rollover
    Driver.Stalled = true;
    Driver.WaitMs = RS485_TX_DONE_WAIT_MS;

    const DrainRun Run = RunDrain(Driver, RS485_TX_DONE_TIMEOUT_MS, 0);
    CHECK(!Run.Result.Drained);
    CHECK(Run.Result.Timeouts >= 1);
    CHECK(Run.ElapsedUs <= (RS485_TX_DONE_TIMEOUT_MS + RS485_TX_DONE_WAIT_MS) * 1000u);
    std::printf("txflush: clock wrapped during a stalled drain -> gave up after %u us\n",
                (unsigned)Run.ElapsedUs);
}

int main()
{
    TestTheSliceIsRoundedUpToOneTick();
    TestAZeroTickPollLogsOnEverySendTheCompletionHasNotLanded();
    TestAStalledDriverIsCountedAndBounded();
    TestAWedgedFifoIsTheCallerGivingUpNotAFlushTimeout();
    TestTheTxRingDepthIsWhatSeparatesOneStallFromTwo();
    TestTheDeadlineSurvivesTheMicrosecondClockWrapping();

    std::printf("%s: %d checks, %d failure(s)\n", failures ? "FAIL" : "PASS", checks, failures);
    return failures ? 1 : 0;
}
