#pragma once

// Why this boot happened, and what the previous one was doing when it ended (card t_f77e3134).
//
// THE DEFECT THIS FIXES. The core could reset with no record of any kind. Measured on the D3 image
// (2026-11-26): the final ten-minute run reset once mid-run - the BUSGATE dump taken after it came
// back at 13 s uptime where the phase before it had been running for ~287 s - and the tree said
// nothing about it. The only reset record the firmware had was RS485RxRecover's own RTC counter
// (`rxtrans restart=0` in that run, so it was not the receive recovery), and the run's console was
// read only inside the probe's dump windows: the ROM's `rst:0x..` banner and any panic banner went
// out on a wire nobody was reading. `esp_reset_reason()` was never called by the firmware, so even
// the class of the reset (software / panic / interrupt watchdog / brownout / USB) was unrecorded.
//
// WHAT THIS ADDS. One record in RTC slow memory (RTC_NOINIT_ATTR), which no reset path clears - the
// same retention RS485RxLatchCount already relies on (RSBus.h, card t_bcd2d41d):
//   * `Reason`: esp_reset_reason() read once at app_main. It is the distinction the ROM banner
//     cannot make - a panic, an interrupt-watchdog timeout and a plain esp_restart all reach the
//     ROM as `rst:0xc (RTC_SW_CPU_RST)`; only the IDF hint in RTC_CNTL_STORE6 separates them.
//   * `PrevReason`: the reason that ended the boot before this one.
//   * `PrevSite`/`PrevUptimeMs`: the breadcrumb the dead boot last wrote, and its app uptime then -
//     i.e. which phase of the main loop (or which init step) it was in when the lights went out.
//   * `Boots`: boots since the power was applied, so a reset loop is a number and not a suspicion.
//
// The boot path prints the record as one DeviceLog line (`RESET` tag). That line is deferred into
// the text ring (Core/Functions/LogText.h) and is therefore readable long after the fact with the
// Log Handler service (CID 3 GetTextLogs), and it reaches the console as well because at that point
// nothing has been received on the app link yet.
//
// THE TWO STORES ARE ORDERED ON PURPOSE. A mark writes the site and then the uptime: a reset landing
// between them leaves the right phase with a slightly old time. The other order would leave the
// right time on a phase that had already finished - a lie about *where* the reset happened, which is
// the one thing the breadcrumb exists to answer.
//
// WHY RTC MEMORY AND NOT A LOG LINE ALONE. A panic only prints its banner if a host is reading that
// console at that instant, and the app link owns the same byte stream: the D3 probes read the port
// only inside their own dump windows, which is why the banner of the very reset this record exists
// for is not in any log. RTC memory needs nobody to be listening.

#include <cstdint>

#include "Core/Functions/RtcRetain.h" // where the retained record lives (not .rtc_noinit)

#define RESET_TRACE_MAGIC 0x52545354u // "RTST": an untouched (power-on) RTC record is invalid

// esp_reset_reason_t's values. Copied as plain numbers so the host test can drive the real record
// and the names without an IDF header; the device side static_asserts every one of them against the
// enum it actually passes in, so a drift in that enum is a compile error here.
#define RESET_TRACE_REASON_UNKNOWN 0u
#define RESET_TRACE_REASON_POWERON 1u
#define RESET_TRACE_REASON_EXT 2u
#define RESET_TRACE_REASON_SW 3u
#define RESET_TRACE_REASON_PANIC 4u
#define RESET_TRACE_REASON_INT_WDT 5u
#define RESET_TRACE_REASON_TASK_WDT 6u
#define RESET_TRACE_REASON_WDT 7u
#define RESET_TRACE_REASON_DEEPSLEEP 8u
#define RESET_TRACE_REASON_BROWNOUT 9u
#define RESET_TRACE_REASON_SDIO 10u
#define RESET_TRACE_REASON_USB 11u
#define RESET_TRACE_REASON_JTAG 12u
#define RESET_TRACE_REASON_EFUSE 13u
#define RESET_TRACE_REASON_PWR_GLITCH 14u
#define RESET_TRACE_REASON_CPU_LOCKUP 15u

// The phases worth naming. A mark costs two stores into RTC memory, so the ones below are placed
// where a reset would change what must be fixed next: the init step that hangs, the bus poll, the
// display send (interrupts masked for its whole bit timeline), and the tail of the pass.
#define RESET_TRACE_SITE_NONE 0u        // no boot of this image has written the record yet
#define RESET_TRACE_SITE_BOOT 1u        // app_main began (the record was just shifted)
#define RESET_TRACE_SITE_BOOT_REARM 2u  // the factory re-arm (esp_ota_set_boot_partition) is next
#define RESET_TRACE_SITE_TASK_START 3u  // ApplicationTask is about to be created
#define RESET_TRACE_SITE_STORAGE 4u     // Storage.Init
#define RESET_TRACE_SITE_BACKUPS 5u     // LoadAllBackups + the passkey / NVS recalls
#define RESET_TRACE_SITE_SCRIPT 6u      // Script.BootLoad - the boot's LAST load (scripts go last)
#define RESET_TRACE_SITE_LAYOUT 7u      // the static file loads: the `.RD_XX` render stacks, then the panel layouts
#define RESET_TRACE_SITE_APPIF 8u       // AppInterface.Init
#define RESET_TRACE_SITE_BLE 9u         // AppBLEInit (the NimBLE host task is started here)
#define RESET_TRACE_SITE_USB 10u        // AppUSBInit / the USB task
#define RESET_TRACE_SITE_RS485 11u      // SetupRS485 (UHCI + GDMA construction, ESP_ERROR_CHECK sites)
#define RESET_TRACE_SITE_PWM 12u        // SetupFanPWM
#define RESET_TRACE_SITE_IMU 13u        // InitLSM6DS3
#define RESET_TRACE_SITE_NET 14u        // the net settle: core discover + its 500 ms window
#define RESET_TRACE_SITE_LOOP_TOP 15u   // a main-loop pass began (the first ProcessBus is next)
#define RESET_TRACE_SITE_LOOP_BUS 16u   // after ProcessBus + the subscription/script/passthrough ticks
#define RESET_TRACE_SITE_LOOP_INPUT 17u // button, GPIO8 BLE reset and the IMU sample
#define RESET_TRACE_SITE_LOOP_DISPLAY 18u // the render pass is next
#define RESET_TRACE_SITE_LOOP_SEND 19u  // LED.SendParallel is next (interrupts masked ~6 ms)
#define RESET_TRACE_SITE_LOOP_TAIL 20u  // the second ProcessBus, Sleep(2) and the clock ticks
#define RESET_TRACE_SITE_RX_RESTART 21u // RS485RxRecover could not release the driver: esp_restart

// One boot's record. Word-sized fields and a magic: RTC slow memory is not zeroed by the startup
// code, so validity is the magic and nothing else. The layout is pinned because the record outlives
// the image in a debugger's RTC read-back - it is 7 words, and a field added later shifts nothing.
struct ResetTraceRecord
{
    uint32_t Magic;
    uint32_t Boots;        // boots since power-on (1 on a cold start)
    uint32_t Reason;       // why THIS boot happened (RESET_TRACE_REASON_*)
    uint32_t PrevReason;   // why the boot before this one happened
    uint32_t PrevSite;     // what that boot was doing when it ended (RESET_TRACE_SITE_*)
    uint32_t PrevUptimeMs; // its app uptime at the last mark
    uint32_t Site;         // what this boot is doing right now
    uint32_t SiteUptimeMs; // this boot's app uptime at the last mark
};
static_assert(sizeof(ResetTraceRecord) == 32, "the RTC record is 8 words on every target");

inline bool ResetTraceValid(const ResetTraceRecord &Record) { return Record.Magic == RESET_TRACE_MAGIC; }

// The record a boot starts from: the previous record is shifted into the Prev* fields and this
// boot's reason goes in. A record whose magic is wrong (a cold start, or a truncated write) keeps
// its counters out of the history - the boot is counted as the first one.
inline ResetTraceRecord ResetTraceOnBoot(const ResetTraceRecord &Old, uint32_t Reason)
{
    const bool Had = ResetTraceValid(Old);
    ResetTraceRecord New;
    New.Magic = RESET_TRACE_MAGIC;
    New.Boots = Had ? Old.Boots + 1 : 1;
    New.Reason = Reason;
    New.PrevReason = Had ? Old.Reason : RESET_TRACE_REASON_UNKNOWN;
    New.PrevSite = Had ? Old.Site : RESET_TRACE_SITE_NONE;
    New.PrevUptimeMs = Had ? Old.SiteUptimeMs : 0;
    New.Site = RESET_TRACE_SITE_BOOT;
    New.SiteUptimeMs = 0;
    return New;
}

// Marks what the boot is doing now. Site first, uptime second (see the header comment).
inline void ResetTraceMarkIn(ResetTraceRecord &Record, uint32_t Site, uint32_t NowMs)
{
    Record.Site = Site;
    Record.SiteUptimeMs = NowMs;
}

// Names for the printed line. Short on purpose: the text ring keeps 88 bytes per line
// (LOG_TEXT_LINE), and the numbers are printed beside the names so a reader can check the code
// itself against Core/Functions/ResetTrace.h.
inline const char *ResetTraceReasonName(uint32_t Reason)
{
    static const char *const Names[] = {
        "?",        // UNKNOWN
        "poweron",  //
        "ext",      //
        "sw",       // esp_restart
        "panic",    // Guru / abort / assert / stack overflow
        "int_wdt",  // interrupt watchdog (300 ms in this sdkconfig)
        "task_wdt", // task watchdog
        "wdt",      // another watchdog
        "deepsleep",//
        "brownout", //
        "sdio",     //
        "usb",      // the USB peripheral reset the chip (a host opening the port does)
        "jtag",     //
        "efuse",    //
        "pwr_glitch", //
        "cpu_lockup", //
    };
    return Reason < (sizeof(Names) / sizeof(Names[0])) ? Names[Reason] : "?";
}

inline const char *ResetTraceSiteName(uint32_t Site)
{
    static const char *const Names[] = {
        "-",           // NONE
        "boot",        //
        "boot-rearm",  //
        "task-start",  //
        "storage",     //
        "backups",     //
        "script",      //
        "layout",      //
        "appif",       //
        "ble",         //
        "usb",         //
        "rs485",       //
        "pwm",         //
        "imu",         //
        "net",         //
        "loop",        // the pass began
        "loop:bus",    //
        "loop:input",  //
        "loop:render", //
        "loop:send",   //
        "loop:tail",   //
        "rx-restart",  // the receive recovery's own esp_restart (RS485RxRecover)
    };
    return Site < (sizeof(Names) / sizeof(Names[0])) ? Names[Site] : "?";
}

// ---- the device side: one record in RTC slow memory ------------------------------------------
#ifdef ESP_PLATFORM
#include "esp_attr.h"
#include "esp_system.h"

// The reason table above is a copy of esp_reset_reason_t: pin every value it claims to know.
static_assert((int)ESP_RST_UNKNOWN == RESET_TRACE_REASON_UNKNOWN, "reason table: UNKNOWN");
static_assert((int)ESP_RST_POWERON == RESET_TRACE_REASON_POWERON, "reason table: POWERON");
static_assert((int)ESP_RST_EXT == RESET_TRACE_REASON_EXT, "reason table: EXT");
static_assert((int)ESP_RST_SW == RESET_TRACE_REASON_SW, "reason table: SW");
static_assert((int)ESP_RST_PANIC == RESET_TRACE_REASON_PANIC, "reason table: PANIC");
static_assert((int)ESP_RST_INT_WDT == RESET_TRACE_REASON_INT_WDT, "reason table: INT_WDT");
static_assert((int)ESP_RST_TASK_WDT == RESET_TRACE_REASON_TASK_WDT, "reason table: TASK_WDT");
static_assert((int)ESP_RST_WDT == RESET_TRACE_REASON_WDT, "reason table: WDT");
static_assert((int)ESP_RST_DEEPSLEEP == RESET_TRACE_REASON_DEEPSLEEP, "reason table: DEEPSLEEP");
static_assert((int)ESP_RST_BROWNOUT == RESET_TRACE_REASON_BROWNOUT, "reason table: BROWNOUT");
static_assert((int)ESP_RST_SDIO == RESET_TRACE_REASON_SDIO, "reason table: SDIO");
static_assert((int)ESP_RST_USB == RESET_TRACE_REASON_USB, "reason table: USB");
static_assert((int)ESP_RST_JTAG == RESET_TRACE_REASON_JTAG, "reason table: JTAG");
static_assert((int)ESP_RST_EFUSE == RESET_TRACE_REASON_EFUSE, "reason table: EFUSE");
static_assert((int)ESP_RST_PWR_GLITCH == RESET_TRACE_REASON_PWR_GLITCH, "reason table: PWR_GLITCH");
static_assert((int)ESP_RST_CPU_LOCKUP == RESET_TRACE_REASON_CPU_LOCKUP, "reason table: CPU_LOCKUP");

// The record as the dead boot left it. TAMU_RTC_RETAIN (`Core/Functions/RtcRetain.h`): `.rtc_noinit`,
// pinned at 0x50001000 by -Wl,--section-start in [env:Tamu_v2_0A] - moved off the START of RTC
// memory (0x50000000), which is exactly where the factory image loads its zeroed sleep words on
// every reset, and which wiped this record on this unit (card t_a7157fbc). No reset path clears it
// and the startup code does not zero it - only a power cycle does (that is what makes `Boots` a
// count since the power was applied, and why a brownout that drops the RTC rail reads as a cold
// start). Written and read only from the core's app task / app_main: one TU (src/Main.cpp includes
// Devices/Tamu_v2.0A/Main.h, the only includer).
TAMU_RTC_RETAIN_ATTR static ResetTraceRecord ResetTraceRtc;

// This boot's view of it. Kept in RAM as well so a read never re-reads the RTC domain and so the
// printed line is one consistent snapshot.
static ResetTraceRecord ResetTraceNow;

// Called first thing in app_main, before anything can reset again.
inline void ResetTraceBegin(uint32_t Reason)
{
    ResetTraceNow = ResetTraceOnBoot(ResetTraceRtc, Reason);
    ResetTraceRtc = ResetTraceNow;
}

// Marks the phase the boot is in now. Callers pass TimeFromBoot(), so this header needs no clock.
// Noinline on purpose: a mark is two stores into RTC memory, so one call is cheaper than inlining it
// at nineteen call sites inside the main loop's translation unit - the first shape also flipped
// LTO's inlining decision for the script loader (ExecFlow kept out of line, +670 B) for nothing.
__attribute__((noinline)) void ResetTraceMark(uint32_t Site, uint32_t NowMs)
{
    ResetTraceMarkIn(ResetTraceNow, Site, NowMs);
    // Only the two live fields have to reach RTC memory, and only they can be torn by a reset
    // landing mid-write (ResetTraceMarkIn's order is what makes that safe).
    ResetTraceRtc.Site = ResetTraceNow.Site;
    ResetTraceRtc.SiteUptimeMs = ResetTraceNow.SiteUptimeMs;
}
#endif
