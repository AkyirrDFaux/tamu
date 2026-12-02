// Host-side test for the receive recovery's SELF-RESTART COUNT (Core/Functions/RxLatch.h, card
// t_0ad9537d).
//
// `rxtrans restart=` on the BUSGATE line is the count of receiver recoveries that had to restart the
// core, kept in RTC memory so it survives the restart it pays for. Measured on the rig (card
// t_58d3ed1f): `BUSGATE: rxtrans stuck=0 restart=2507158452 partial=0 races=0` - a word nothing
// ever initialised, printed by every boot of that image. Adoption was gated on the record's Magic
// alone (RSBus.h:727) and the boot path wrote that Magic on EVERY boot (:728), while only the
// self-restart path (:485) ever wrote the count.
//
// The words are modelled here exactly as the device holds them - no reset clears them, and on the
// first boot of an image they hold whatever memory did (0xFFFFFFFF is the erased state; the rig's
// 2507158452 is the value that came out of the RAM) - and each "boot" runs the device's own two
// steps: app_main's ResetTraceOnBoot, then SetupRS485's adopt-and-name. What has to hold:
//
//   1. a boot with no written count reports 0, whatever else the words hold - including the
//      measured case (Magic set by the BOOT path, count never written);
//   2. a restart is counted as 1, then 2 across boots, so the counter is still able to say the
//      recovery happened at all;
//   3. adopting does not consume the record: boot N+1 and boot N+2 with no restart in between
//      report the same count (only the power cycle or a new image clears it);
//   4. a count that was written without its marker (a reset between the two stores) is not believed.
//
// The device half cannot be linked here (RTC_NOINIT, esp_restart, the UHCI recovery): run.sh asserts
// on the source that RSBus.h's two sites are these helpers and that no site tests Magic alone.
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "Core/Functions/ResetTrace.h"
#include "Core/Functions/RxLatch.h"

#include "check.h"

// The rig's measured count word (card t_58d3ed1f): what SetupRS485 adopted on every boot of the
// image that printed `restart=2507158452`, beside a Magic the boot path had written.
static const uint32_t MeasuredGarbageCount = 2507158452u;

// One core: the RTC-resident words beside the boot record, which no reset clears.
struct Rig
{
    // RTC slow memory on the first boot of an image: nothing has initialised any of it.
    uint32_t LatchMagic = 0xFFFFFFFFu;
    uint32_t LatchCount = 0xFFFFFFFFu;
    uint32_t LatchCountMagic = 0xFFFFFFFFu;
    ResetTraceRecord Trace = ResetTraceRecord{};

    // app_main -> SetupRS485 (RSBus.h:727-728): shift the record, adopt the count, name the record.
    uint32_t Boot(uint32_t Reason)
    {
        Trace = ResetTraceOnBoot(Trace, Reason);
        const uint32_t Restarts = RxLatchAdopt(LatchMagic, LatchCount, LatchCountMagic);
        LatchMagic = RXLATCH_MAGIC; // the boot path's own write: it names the record, not the count
        return Restarts;
    }

    // RS485RxRecover (RSBus.h:485-492): count the restart, mark the breadcrumb, then esp_restart().
    void SelfRestartAt(uint32_t UptimeMs)
    {
        RxLatchOnRestart(LatchMagic, LatchCount, LatchCountMagic);
        ResetTraceMarkIn(Trace, RESET_TRACE_SITE_RX_RESTART, UptimeMs);
    }
};

int main()
{
    // --- 1. a cold start: nothing was written, so nothing is reported ---------------------------
    {
        Rig Cold;
        CHECK_EQ(Cold.Boot(RESET_TRACE_REASON_POWERON), 0u);
        CHECK_EQ(Cold.Trace.Boots, 1u);
    }

    // ... and an untouched word of zeroes is no better (a different erased/loaded pattern).
    {
        Rig Zero;
        Zero.LatchMagic = 0;
        Zero.LatchCount = 0;
        Zero.LatchCountMagic = 0;
        CHECK_EQ(Zero.Boot(RESET_TRACE_REASON_POWERON), 0u);
    }

    // --- 2. THE MEASURED DEFECT: boot N sets Magic, boot N+1 must report 0 ----------------------
    // The image this card fixes: its boot path set Magic every boot and never wrote a count, so the
    // next boot read this word. This is the direct falsification - the old adopt expression
    // (`Magic == RXLATCH_MAGIC ? Count : 0`) answers a non-zero value here.
    {
        Rig Measured;
        Measured.LatchMagic = 0xFFFFFFFFu; // power-on: no magic yet
        Measured.LatchCount = MeasuredGarbageCount;
        Measured.LatchCountMagic = 0xFFFFFFFFu;
        CHECK_EQ(Measured.Boot(RESET_TRACE_REASON_USB), 0u); // the boot that printed the garbage
        CHECK_EQ(Measured.LatchMagic, RXLATCH_MAGIC);        // ... and it set the magic, as before
        CHECK_EQ(Measured.Boot(RESET_TRACE_REASON_USB), 0u); // the next boot: still nothing written
        CHECK_EQ(Measured.Boot(RESET_TRACE_REASON_USB), 0u); // and the one after that
        CHECK_EQ(Measured.Trace.Boots, 3u);
    }

    // The marker is what decides, not the name: a word pair this code really wrote IS believed.
    {
        Rig Written;
        Written.LatchMagic = RXLATCH_MAGIC;
        Written.LatchCount = 4;
        Written.LatchCountMagic = RXLATCH_COUNT_MAGIC;
        CHECK_EQ(Written.Boot(RESET_TRACE_REASON_SW), 4u);
    }

    // --- 3. a real restart is still counted, and named -------------------------------------------
    {
        Rig Live;
        CHECK_EQ(Live.Boot(RESET_TRACE_REASON_POWERON), 0u); // boot 1
        Live.SelfRestartAt(40000);
        // The recovery died with the breadcrumb set: that is what names the reset `sw at rx-restart`.
        CHECK_EQ(Live.Trace.Site, RESET_TRACE_SITE_RX_RESTART);
        CHECK_EQ(Live.Boot(RESET_TRACE_REASON_SW), 1u); // boot 2: one restart, not zero and not garbage
        CHECK_EQ(Live.Trace.Boots, 2u);
        // The breadcrumb names the DEAD boot: the power-on boot ended at rx-restart.
        CHECK_EQ(Live.Trace.PrevReason, RESET_TRACE_REASON_POWERON);
        CHECK_EQ(Live.Trace.PrevSite, RESET_TRACE_SITE_RX_RESTART);
        CHECK_EQ(Live.Trace.PrevUptimeMs, 40000u);

        // A boot with no new restart keeps the count: adoption is a read, the record is not consumed
        // (clearing the marker here would make the next restart start again at 1).
        CHECK_EQ(Live.Boot(RESET_TRACE_REASON_USB), 1u); // boot 3
        CHECK_EQ(Live.Boot(RESET_TRACE_REASON_USB), 1u); // boot 4
        CHECK_EQ(Live.Trace.Boots, 4u);

        // ... and a second self-restart, in a later boot, continues the series.
        Live.SelfRestartAt(60000);
        CHECK_EQ(Live.Boot(RESET_TRACE_REASON_SW), 2u); // boot 5
        CHECK_EQ(Live.LatchCount, 2u);
    }

    // --- 4. a count written without its marker is not believed (a reset between the two stores) --
    {
        Rig Torn;
        Torn.LatchMagic = RXLATCH_MAGIC;
        Torn.LatchCount = 7; // written, but the marker never landed
        Torn.LatchCountMagic = 0xFFFFFFFFu;
        CHECK_EQ(Torn.Boot(RESET_TRACE_REASON_USB), 0u);
        // ... and the first real restart after it starts the series, it does not continue 7.
        Torn.SelfRestartAt(1000);
        CHECK_EQ(Torn.Boot(RESET_TRACE_REASON_SW), 1u);
    }

    std::printf("rx_latch: the adopted count is 0 until this code writes one, and it counts across "
                "boots (measured 2507158452 no longer adopted)\n");
    std::printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
