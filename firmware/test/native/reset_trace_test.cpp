// Host-side test for the core's boot record (Core/Functions/ResetTrace.h, card t_f77e3134).
//
// The record exists because the core could reset with no trace at all: on the D3 image a ten-minute
// run reset once mid-run and nothing in the tree said why (`esp_reset_reason()` was never called,
// the only RTC counter belonged to the receive recovery and it read 0, and the run's console was
// only read inside the probe's own dump windows). The record is one struct in RTC slow memory, so
// what has to be pinned is its *arithmetic*: a cold (or corrupted) record must not be believed, a
// boot must shift the previous boot's reason and breadcrumb into the Prev* fields exactly once, and
// the printed line must still fit the text ring's 88-byte slot for every combination of reason and
// site - a truncated line is a reset that half-names itself.
//
// The device half (RTC_NOINIT storage, esp_reset_reason's enum, the print) is not host-linkable;
// run.sh greps it: the reason table's values are static_asserted against esp_reset_reason_t in the
// header, the site is stored before its uptime (a torn write must name the right phase), the boot
// line's format string is the one measured here, and both reset-capable paths that mark themselves
// (app_main and RS485RxRecover) are wired.
#include <cstdint>
#include <cstdio>
#include <cstring>

#include "Core/Functions/ResetTrace.h"

#include "check.h"

// The boot line's format, byte-identical to the DeviceLog call in Devices/Tamu_v2.0A/Main.h
// (run.sh greps that file for this literal, so the two cannot drift apart).
static const char *const BootLineFormat = "boot %u: %s; prev %s at %s, up %u ms";

// Text ring slot (Core/Functions/LogText.h, LOG_TEXT_LINE).
static const long LogTextLine = 88;

static ResetTraceRecord ZeroRecord() {
    ResetTraceRecord R;
    std::memset(&R, 0, sizeof(R));
    return R;
}

static uint32_t LineLen(uint32_t Reason, uint32_t PrevReason, uint32_t PrevSite, uint32_t Uptime) {
    char Buf[192];
    int N = std::snprintf(Buf, sizeof(Buf), BootLineFormat, (unsigned)9,
                          ResetTraceReasonName(Reason), ResetTraceReasonName(PrevReason),
                          ResetTraceSiteName(PrevSite), (unsigned)Uptime);
    return (uint32_t)(N < 0 ? 0 : N);
}

int main() {
    // --- a cold start: an all-zero RTC record is not a history --------------------------------
    const ResetTraceRecord Cold = ZeroRecord();
    CHECK(!ResetTraceValid(Cold));
    const ResetTraceRecord B1 = ResetTraceOnBoot(Cold, RESET_TRACE_REASON_POWERON);
    CHECK(ResetTraceValid(B1));
    CHECK_EQ(B1.Boots, 1);                 // the first boot of this image since power-on
    CHECK_EQ(B1.Reason, RESET_TRACE_REASON_POWERON);
    CHECK_EQ(B1.PrevReason, RESET_TRACE_REASON_UNKNOWN); // nothing to report
    CHECK_EQ(B1.PrevSite, RESET_TRACE_SITE_NONE);
    CHECK_EQ(B1.PrevUptimeMs, 0);
    CHECK_EQ(B1.Site, RESET_TRACE_SITE_BOOT);
    CHECK_EQ(B1.SiteUptimeMs, 0);

    // A record whose magic is wrong (a half-written one, or RTC memory holding something else)
    // must be treated exactly like a cold start: no counters, no history.
    ResetTraceRecord Garbage = ZeroRecord();
    Garbage.Magic = 0xDEADBEEFu;
    Garbage.Boots = 4000;
    Garbage.Reason = RESET_TRACE_REASON_PANIC;
    Garbage.Site = RESET_TRACE_SITE_LOOP_SEND;
    const ResetTraceRecord B1b = ResetTraceOnBoot(Garbage, RESET_TRACE_REASON_BROWNOUT);
    CHECK_EQ(B1b.Boots, 1);
    CHECK_EQ(B1b.Reason, RESET_TRACE_REASON_BROWNOUT);
    CHECK_EQ(B1b.PrevSite, RESET_TRACE_SITE_NONE);
    CHECK_EQ(B1b.PrevReason, RESET_TRACE_REASON_UNKNOWN);

    // --- the shift: the next boot reports the one that died --------------------------------
    // Boot 1 marks the display send at 279340 ms and is killed there (the run this record exists for).
    ResetTraceRecord W = B1;
    ResetTraceMarkIn(W, RESET_TRACE_SITE_LOOP_SEND, 279340);
    CHECK_EQ(W.Site, RESET_TRACE_SITE_LOOP_SEND);
    CHECK_EQ(W.SiteUptimeMs, 279340);

    const ResetTraceRecord B2 = ResetTraceOnBoot(W, RESET_TRACE_REASON_INT_WDT);
    CHECK_EQ(B2.Boots, 2);
    CHECK_EQ(B2.Reason, RESET_TRACE_REASON_INT_WDT);        // why boot 2 happened
    CHECK_EQ(B2.PrevReason, RESET_TRACE_REASON_POWERON);    // why boot 1 happened
    CHECK_EQ(B2.PrevSite, RESET_TRACE_SITE_LOOP_SEND);      // what boot 1 was doing
    CHECK_EQ(B2.PrevUptimeMs, 279340);                      // ... and how far in
    CHECK_EQ(B2.Site, RESET_TRACE_SITE_BOOT);               // boot 2 restarts the breadcrumb
    CHECK_EQ(B2.SiteUptimeMs, 0);

    // The history is ONE reset deep and always the most recent one: a third boot must report boot 2,
    // never boot 1 (a loop with a stale history would report the same cause forever).
    ResetTraceRecord B2Live = B2;
    ResetTraceMarkIn(B2Live, RESET_TRACE_SITE_LOOP_BUS, 5120);
    const ResetTraceRecord B3 = ResetTraceOnBoot(B2Live, RESET_TRACE_REASON_PANIC);
    CHECK_EQ(B3.Boots, 3);
    CHECK_EQ(B3.PrevReason, RESET_TRACE_REASON_INT_WDT);
    CHECK_EQ(B3.PrevSite, RESET_TRACE_SITE_LOOP_BUS);
    CHECK_EQ(B3.PrevUptimeMs, 5120);
    CHECK_EQ(B3.Reason, RESET_TRACE_REASON_PANIC);

    // A reset loop is a number: three boots in a row with the same reason keep counting.
    const ResetTraceRecord Bl = ResetTraceOnBoot(ResetTraceOnBoot(ResetTraceOnBoot(ZeroRecord(),
        RESET_TRACE_REASON_POWERON), RESET_TRACE_REASON_PANIC), RESET_TRACE_REASON_PANIC);
    CHECK_EQ(Bl.Boots, 3);
    CHECK_EQ(Bl.PrevReason, RESET_TRACE_REASON_PANIC);

    // --- the receive recovery's own restart names itself ----------------------------------
    // RS485RxRecover marks rx-restart and then calls esp_restart, which the ROM reports as a
    // software reset: the pair (sw, rx-restart) is what says "this boot was the recovery", and it
    // is the only esp_restart the firmware takes on its own initiative.
    ResetTraceRecord R = B1;
    ResetTraceMarkIn(R, RESET_TRACE_SITE_RX_RESTART, 61200);
    const ResetTraceRecord Rr = ResetTraceOnBoot(R, RESET_TRACE_REASON_SW);
    CHECK_EQ(Rr.Reason, RESET_TRACE_REASON_SW);
    CHECK_EQ(Rr.PrevSite, RESET_TRACE_SITE_RX_RESTART);
    CHECK_EQ(Rr.PrevUptimeMs, 61200);

    // A software reset that did NOT come from the recovery must not look like one: the last
    // breadcrumb of a boot that was in its loop is a loop site.
    ResetTraceRecord L = B1;
    ResetTraceMarkIn(L, RESET_TRACE_SITE_LOOP_TOP, 900);
    const ResetTraceRecord Ls = ResetTraceOnBoot(L, RESET_TRACE_REASON_SW);
    CHECK_EQ(Ls.Reason, RESET_TRACE_REASON_SW);
    CHECK(Ls.PrevSite != RESET_TRACE_SITE_RX_RESTART);

    // --- the names: complete, distinct, and never "?" inside their own range ----------------
    const uint32_t LastReason = RESET_TRACE_REASON_CPU_LOCKUP;
    for (uint32_t i = 0; i <= LastReason; i++) {
        const char *Name = ResetTraceReasonName(i);
        CHECK(Name != nullptr);
        CHECK(std::strcmp(Name, "?") != 0 || i == RESET_TRACE_REASON_UNKNOWN);
        CHECK(std::strlen(Name) <= 12); // the printed line's budget (see below)
        for (uint32_t j = i + 1; j <= LastReason; j++)
            CHECK(std::strcmp(Name, ResetTraceReasonName(j)) != 0);
    }
    CHECK(std::strcmp(ResetTraceReasonName(LastReason + 1), "?") == 0);
    CHECK(std::strcmp(ResetTraceReasonName(0xFFFFFFFFu), "?") == 0);

    const uint32_t LastSite = RESET_TRACE_SITE_RX_RESTART;
    for (uint32_t i = 0; i <= LastSite; i++) {
        const char *Name = ResetTraceSiteName(i);
        CHECK(Name != nullptr);
        CHECK(std::strcmp(Name, "?") != 0);
        CHECK(std::strlen(Name) <= 12);
        for (uint32_t j = i + 1; j <= LastSite; j++)
            CHECK(std::strcmp(Name, ResetTraceSiteName(j)) != 0);
    }
    CHECK(std::strcmp(ResetTraceSiteName(LastSite + 1), "?") == 0);

    // Every combination has to fit the ring's line - the worst case is a two-word reason name at
    // the largest 32-bit uptime, and a line that truncates would be a reset that half-names itself.
    uint32_t Longest = 0;
    for (uint32_t i = 0; i <= LastReason; i++)
        for (uint32_t j = 0; j <= LastReason; j++)
            for (uint32_t k = 0; k <= LastSite; k++)
                if (LineLen(i, j, k, 0xFFFFFFFFu) > Longest) Longest = LineLen(i, j, k, 0xFFFFFFFFu);
    std::printf("boot line: longest %u bytes of %ld\n", (unsigned)Longest, LogTextLine);
    CHECK(Longest > 0);
    CHECK(Longest < (uint32_t)LogTextLine);

    // --- the record is the size the RTC read-back assumes ----------------------------------
    CHECK_EQ(sizeof(ResetTraceRecord), 32);
    CHECK_EQ(ResetTraceValid(B3), true);
    CHECK_EQ(ResetTraceValid(ZeroRecord()), false);

    std::printf("%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}
