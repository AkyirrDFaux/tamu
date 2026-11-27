# The core's unexplained reset (D3, 2026-11-26): the paths, the evidence, and the record that now names it

Card t_f77e3134. Software side only - no rig, no flashing. Everything below is either a source line
(quoted with its file and line), an IDF 6.0.1 line, or a line from a log in `firmware/.pio/probe/`.

**State of the answer.** The single reset in the final ten-minute run is **not explained** by this
document, and it was not explicable from what the firmware recorded. What it does deliver: the full
path table with what each path leaves behind, proof that four of the enumerated paths are excluded
for that run, and a 32-byte record in RTC memory that makes the next occurrence name itself (reason
+ the main-loop phase it died in). The rig step that closes the original question is at the end.

---

## 1. Every way this core can come back, and what each leaves behind

"Silent" means: nothing in the firmware records it; the only trace is on a console that a host must
be reading at that instant (the app link owns the same byte stream, and the D3 probes read the port
only inside their own dump windows - see §3).

| # | path | where | trace today | reset reason |
|---|------|-------|-------------|--------------|
| 1 | **Panic**: exception, `abort()`, failed `assert`, heap corruption, FreeRTOS `configASSERT` | any firmware or IDF code; the firmware's own fatal call sites are `RSBus.h:685`, `:686`, `:698` (`ESP_ERROR_CHECK` in `SetupRS485`, boot only) | **console only**: `esp_system/panic.c:325` `Guru Meditation Error: Core 0 panic'ed (...)` then `:450` `Rebooting...`; no backtrace (`CONFIG_ESP_SYSTEM_NO_BACKTRACE=y`, sdkconfig:2260) and no coredump (`CONFIG_ESP_COREDUMP_ENABLE_TO_NONE=y`, sdkconfig:2497). Silent without a reader. | `ESP_RST_PANIC` (hint) - read by nobody before this card |
| 2 | **Interrupt watchdog** (300 ms) | `CONFIG_ESP_INT_WDT=y`, `CONFIG_ESP_INT_WDT_TIMEOUT_MS=300` (sdkconfig:2286, :2288) | **console only**: IDT entry found as `Interrupt wdt timeout on CPU0`; reboots through the panic path. Silent without a reader. | `ESP_RST_INT_WDT` |
| 3 | **Task watchdog** (5 s) | `CONFIG_ESP_TASK_WDT_EN=y`, `_INIT=y`, `_TIMEOUT_S=5` (sdkconfig:2290-2296) | prints a backtrace... **and does not reset**: `CONFIG_ESP_TASK_WDT_PANIC` is *not set* (sdkconfig:2294), and `esp_system/task_wdt/task_wdt.c:406` `task_wdt_timeout_handling(cpus_fail, panic)` only calls `task_wdt_timeout_abort()` under `if (panic)`. **Not a reset path in this image** | (never produces a reset) |
| 4 | **Brownout** | `CONFIG_ESP_BROWNOUT_DET=y`, `CONFIG_ESP_BROWNOUT_USE_INTR=y` (sdkconfig:2027, :2043) | **console only**: `esp_hw_support/power_supply/brownout.c:63` sets the hint `ESP_RST_BROWNOUT`, `:70` prints `Brownout detector was triggered`, `:80` `esp_rom_software_reset_system()`. Silent without a reader. | `ESP_RST_BROWNOUT` |
| 5 | **`esp_restart()`** - the app's own software reset | `RSBus.h:493` (`RS485RxRecover`, the receive recovery) and `Main.h:48` (`DeviceEnterBootloaderJump`, Device CID 4) | **silent by design** - no line is printed by either. The ROM banner (`rst:0xc ...`) is the only trace. | `ESP_RST_SW` |
| 6 | **`esp_restart()`** - the factory bootloader's hop | `Bootloader/CoreBootloader.cpp:521` (jump to app) and `:599` (boot app from update mode) | the second `rst:0xc` banner of every boot (measured, §3) | `ESP_RST_SW` (a different image) |
| 7 | **Stack overflow** | `CONFIG_ESP_SYSTEM_HW_STACK_GUARD=y` (sdkconfig:2308; `SOC_ASSIST_DEBUG_SUPPORTED=1`) and `CONFIG_FREERTOS_CHECK_STACKOVERFLOW_CANARY=y` (sdkconfig:2622) | both end in the **panic** path (#1): console only | `ESP_RST_PANIC` |
| 8 | **RTC watchdog** | only armed by the bootloader (`CONFIG_BOOTLOADER_WDT_ENABLE=y`, sdkconfig:648); the app never arms it | console (ROM banner) | `ESP_RST_WDT` |
| 9 | **The USB peripheral resetting the chip** - the host's DTR/RTS sequence on the USB-Serial-JTAG console | no firmware code runs at all; this is the host opening/asserting the port | **silent by design**; the ROM banner is the only trace and it is specific: `rst:0x15 (USB_UART_CHIP_RESET)` | `ESP_RST_USB` |
| 10 | Not used: deep sleep, external pin, efuse error, CPU lockup | - | - | `ESP_RST_DEEPSLEEP` / `_EXT` / `_EFUSE` / `_CPU_LOCKUP` |

Two notes that matter for reading evidence:

* **The ROM banner cannot tell panic from a plain restart.** Panic, an interrupt-watchdog timeout and
  `esp_restart()` all reach the ROM as `rst:0xc (RTC_SW_CPU_RST)`. Only the IDF hint in
  `RTC_CNTL_STORE6` separates them, and only `esp_reset_reason()` reads it:
  `esp_system/port/soc/esp32c3/reset_reason.c:19-60` maps `RESET_REASON_CORE_SW` / `_CPU0_SW` to the
  hint when it is PANIC / BROWNOUT / TASK_WDT / INT_WDT, else to `ESP_RST_SW`.
* **Two resets per boot are normal on this board.** `app_main` re-arms the factory slot
  (`Main.h:558`), so every reset boots the factory image first and that image hops back to `ota_0`
  (`CoreBootloader.cpp:599`) - the `loadcap1.log` capture shows exactly that pair (§3).

## 2. What the firmware recorded before this card

* `esp_reset_reason()` was **never called anywhere in the tree** (`grep -rn esp_reset_reason
  firmware/src` - zero hits before this change). The reason code was available at every boot and
  unread.
* The only reset record was the receive recovery's own counter, in RTC slow memory:
  `RSBus.h:151-152` `RTC_NOINIT_ATTR static uint32_t RS485RxLatchMagic; RS485RxLatchCount;`,
  incremented at `RSBus.h:485` and printed only in the BUSGATE dump as `rxtrans ... restart=N`.
* The boot path printed the `INIT b1..b8` steps, the panel layout line, the net ID, and one log entry
  with no arguments (`Main.h:418` `ReportLog(MakeLog(false, ServiceType::Device, 0, 0), ...)`) -
  nothing about why the boot happened.
* The DAS node by contrast has had a reset-cause report for months (`Devices/DAS_v0.1/ResetCause.h`,
  pinned by `test/native/reset_test.cpp`). The core had no equivalent.

So every path in §1 except #3 could happen and leave the firmware with nothing to say. That is the
defect this card fixes.

## 3. What the evidence actually shows (all of it, from `firmware/.pio/probe/`)

**The two ten-minute runs of the final image each reset once, mid-run.** The BUSGATE dump carries an
`esp_log` timestamp (ms since boot) and its records carry `at=` (TimeFromBoot), so the uptime at each
dump dates the reset:

| log | dump uptimes (ms) | run length between them | what it means |
|-----|-------------------|-------------------------|----------------|
| `acc3.log` | 13129-13239, then 324249-325079 | 300 s, 300 s | the boot before dump 1 was **13 s old** after 300 s of run - one reset at run ≈ 287 s |
| `acc2.log` | 20948-21068, then 89580-90410, 406830-407660 | 300 s, 300 s | boot at dump 1 was **90 s old** after 300 s - one reset at run ≈ 210 s |
| `acc.log` | 53598-53968, 372858-373698, 688188-689038 | 300 s, 300 s | continuous - **no reset** |

In the boot that followed acc3's reset, `rxtrans stuck=0 restart=0 partial=0` (dump 1) - the receive
recovery's RTC counter did **not** move, in either the rebuild or the restart form.

**The console was not being read when those resets happened.** acc/acc2/acc3 contain no unsolicited
console text at all: every timestamped line in them carries a dump label (`[acc-d0]`, `[acc3-d1]`,
...), i.e. it was read inside a dump window. The same session's load-shape run read raw for its whole
length (`loadcap2.log`, "1008089 raw bytes, 188 interesting lines") and does carry
`E (...) uhci: uhci_wait_all_tx_transaction_done(585): flush timeout` lines. A panic banner from the
acc2/acc3 resets was therefore never captured - absence of a panic line there proves nothing.

**One reset was captured with the console open (`loadcap1.log`, same day, same image):**

```
E (480030) uhci: uhci_wait_all_tx_transaction_done(585): flush timeout
rst:0xc (RTC_SW_CPU_RST),boot:0xd (SPI_FAST_FLASH_BOOT)
...
I (27) boot: Defaulting to factory image
I (106) boot: Loaded app from partition at offset 0x10000      <- the factory hop
...
rst:0xc (RTC_SW_CPU_RST),boot:0xd (SPI_FAST_FLASH_BOOT)
I (198) boot: Loaded app from partition at offset 0x90000      <- ota_0, the app
```

Two facts from it: the reset class under that load shape is a **CPU software reset** (`0xc`, not
`0x15` USB, not a brownout or power-on banner), and it arrived with the UHCI transmit path already
failing to flush. The second banner is the bootloader's normal hop, not a second fault.

**Every reset banner ever captured on this rig** (`grep -rhoE 'rst:0x[0-9a-f]+ \([A-Z_]+\)'` over all
of `.pio/probe/`, all dates): 21 x `0x15 (USB_UART_CHIP_RESET)` - the host opening the port, which is
why every probe session starts with a boot - and 14 x `0xc (RTC_SW_CPU_RST)`. No panic, watchdog or
brownout banner has ever been captured, for the reason above: nobody was reading at those instants.

### Verdict per path for the acc3 reset

| path | verdict | reason |
|------|---------|--------|
| #5 `RS485RxRecover`'s `esp_restart` | **excluded** | `restart=0` in the dump taken 13 s after that boot: RTC slow memory is not cleared by a software reset, so a recovery restart would have left 1. The dump also shows the watchdog ran *after* the boot and only took the rebuild branch (`stuck=2`, `restart=0`). |
| #3 task watchdog | **excluded** | cannot reset this image at all: `CONFIG_ESP_TASK_WDT_PANIC` not set (sdkconfig:2294) and `task_wdt.c:406-431` aborts only under `if (panic)`. |
| #9 USB DTR/RTS reset | **excluded for the `loadcap1` capture** (its banner is `0xc`, not `0x15`); **not excluded for acc3** | the acc3 boot left no banner. A USB-triggered reset also keeps the CDC port enumerated, so a surviving probe session does not rule it out. |
| #5 Device CID 4 (`Main.h:48`) | **not excluded**, argued against | it needs a Device CID 4 request; the run's traffic was node register reads and the probe never sent one. The next boot would look exactly like any other: the bootloader ignores `force_update` (Issues E96), so it hops straight back to the app. |
| #8 RTC watchdog | **excluded** | the app never arms it; the only arm is the bootloader's, which is fed by the bootloader itself. |
| #6 bootloader hop | **not a separate fault** | it is the second banner of every boot, including the ones that follow a healthy reset. |
| #1 panic (incl. #7 stack overflow) | **survives** | no console was read at the moment, and nothing else recorded it. |
| #2 interrupt watchdog | **survives**, and fits the load shape | the UHCI TX flush already fails in that run (`uhci.c:585`), and a 300 ms ISR stall is the one watchdog that could catch a driver spin. |
| #4 brownout | **survives** | no voltage is measurable from a worker session (the jail exposes the tty and USB, not a meter), and a brownout leaves its line only on a console nobody read. |

**So four remain: panic, interrupt watchdog, brownout, and (argued against) a CID-4 software reset.**
They are distinguishable, and only after the fact now that the record exists: `reason=panic`,
`int_wdt`, `brownout`, or `sw` in the next boot's `RESET` line. A brownout under the panel's send
current would most likely leave the breadcrumb in `loop:send`; a panic or an INT_WDT in the UHCI
driver in `loop`/`loop:bus`. This document does not pick one.

## 4. The record that was added

`firmware/src/Core/Functions/ResetTrace.h` - one struct, 8 words, in RTC slow memory:

```c
struct ResetTraceRecord { Magic, Boots, Reason, PrevReason, PrevSite, PrevUptimeMs, Site, SiteUptimeMs }
```

* `Reason` = `esp_reset_reason()` read in `app_main` (`Main.h:545`) - the distinction the ROM banner
  cannot make. Its 16 values are `static_assert`ed against `esp_reset_reason_t`, so an IDF change is
  a compile error, not a silent misread.
* `PrevReason` / `PrevSite` / `PrevUptimeMs` = the previous boot's reason and the last phase it
  marked, with its uptime. One reset deep, always the most recent.
* `Boots` = boots since the power was applied, so a reset loop is a number.
* Breadcrumbs: `app_main` marks the re-arm and the task creation; `ApplicationTask` marks each init
  step (storage, backups, script, layout, appif, ble, usb, rs485, pwm, imu, net settle); the main loop
  marks five phases per pass (`loop`, `loop:bus`, `loop:input`, `loop:render`, `loop:send`,
  `loop:tail`); `RS485RxRecover` marks `rx-restart` before its `esp_restart` (`RSBus.h:492`).
* The boot line, through `DeviceLog` so it is in the text ring whatever the link is doing (read back
  with the Log Handler service, CID 3 `GetTextLogs`) and on the console at boot:

```
boot 7: int_wdt; prev sw at loop:bus, up 279340 ms
```

* The store order is site-then-uptime, in both the RAM view and the RTC copy: a reset between the two
  stores leaves the right phase with an older time, never a finished phase with a fresh time. Pinned
  by a source guard in `test/native/run.sh`.
* Host-side tests: `test/native/reset_trace_test.cpp` (507 checks) - cold and corrupted records are
  not believed, the shift is exercised over three boots, the recovery's `(sw, rx-restart)` pair is
  distinguished from a plain software reset, every name is present and distinct, and the printed line
  is measured against the text ring's 88-byte slot (68 bytes at worst). Proven RED: three header
  mutants (reusing the stale PrevSite, believing a wrong magic, dropping a name) fail it; four wiring
  mutants (store order reversed, the recovery's mark removed, the boot-line format changed, the shift
  moved after the re-arm) fail the source guard.

### Cost (clean builds, both trees, same toolchain)

| | base `98d7140` | with the record | delta |
|---|---|---|---|
| `Tamu_v2_0A` flash | 738802 B (28.1 %) | 740584 B (28.1 %) | **+1782 B** |
| `Tamu_v2_0A` RAM | 98204 B (30.0 %) | 98340 B (30.0 %) | **+136 B** |
| `.rtc_noinit` | 8 B | 40 B | **+32 B** (RTC slow memory, not SRAM) |
| `DAS_v0_1` | 13808 B flash / 2048 B RAM | 13808 B / 2048 B | **0** (image differs in exactly one byte: the version stamp) |

Sections, base vs after: `.flash.text` +1050, `.flash.rodata` +576, `.iram0.text` +60,
`.dram0.data` +96, `.dram0.bss` +40. Of the flash figure, ~240 B is IDF's `esp_reset_reason` machinery
that the image had compiled out (`esp_reset_reason_init` +132 appeared in the symbol table), 152 B is
the two name tables, and the rest is the marks, the print, and LTO layout movement in
`ScriptService::Load`/`ExecFlow` that the extra call sites nudge. The record itself is placed at
`0x50000008` in `.rtc_noinit`, beside `RS485RxLatchCount` at `0x50000000` - same retention as the
counter the D3 card already relied on, and NOLOAD (no flash bytes).

## 5. What still needs the rig (one line)

Boot the recorded image once and read the reason back: after any session that starts with the port
opening (a `rst:0x15` reset), the boot line says `boot 2: usb; ...` - proving the chain end to end;
then re-run the D3 load shape (`probe/d3_stress.py --seconds 600` at 20 ms gaps) with the port read
raw for the whole run, and the next reset's `RESET` line plus its `rst:0x..` banner name the cause of
that occurrence.
