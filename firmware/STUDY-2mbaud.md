# RSBus at 2 MBaud: obstacles, buffers, and the measurement plan

Card `t_25a57417`, branch `exp/rsbus-2mbaud`. Status of every claim below is labelled: **measured**
is a number quoted from a device or a build, **derived** is arithmetic re-done against the tree, and
**UNMEASURED** is something this session could not run.

## 0. Status in one paragraph

The code is in: one baud symbol drives all three images, the receive path is UHCI + AHB GDMA sized
for the measured worst loop, every rate-dependent constant is derived from the byte time with a
stated physical floor, and the DAS bootloader moves with the rate. Both rates build from clean and
the native suite is green at both. **Nothing in this study was measured on the rig**: this session
has no serial device (`/dev/ttyACM*` absent, `lsusb` shows no `303a:xxxx` Espressif and no WCH-Link),
so the four acceptance items that need hardware - the loss counts at gap 0/20/200, the latency delta,
`rxarmfail`/`rxdestroyed` at both rates, and the recovery-path test - are handed over as a recipe in
§10, not as results. Nothing here should be quoted as a 2 MBaud measurement.

---

## 1. The obstacle list, re-checked against the tree

Every figure in the card's brief was re-derived from the tree rather than carried over. Byte time,
frame time and the FIFO cover are arithmetic on `RSBUS_BAUD`; the loop windows and the ISR size are
quoted from a build or a probe transcript.

| # | Obstacle | Figure at 2 MBaud | At 460800 | Where it comes from |
|---|----------|-------------------|-----------|---------------------|
| 1 | One wire byte (8N1, 10 bit times) | 5.00 us | 21.70 us | derived: 10e6 / BAUD |
| 2 | One longest frame (0xAA + 12 header + 116 payload = 129 B) | 645 us | 2800 us | derived: 129 x 10 / BAUD |
| 3 | Hardware UART FIFO (fixed silicon, `SOC_UART_FIFO_LEN`) | 128 B = **640 us** | 2784 us | 128 x byte time |
| 4 | WS2812 bit-bang in `portENTER_CRITICAL`, one window | 2.50-2.89 ms = **500-578 B** | 115-133 B | measured (1 MBaud study), x byte time |
| 5 | Same, worst pass seen (two windows back to back) | 8.000 ms = **1600 B** | 369 B | **measured**: `System 3:3` MaxLoop raw 524288 = Q16.16 8.000 ms (probe transcript of 2026-10-23) |
| 6 | Core main-loop average | 3.007 ms | 3.007 ms | **measured**: MaxLoop/AvgLoop raw 197093 = 3.007 ms; it is the LED mask, which does not scale |
| 7 | DAS RX ring (`BUFFER_SIZE`) | 260 B = **1.30 ms** | 260 B = 5.64 ms | derived; the ring is 2 whole frames + 2 by protocol |
| 8 | DAS USART ISR | 31 instructions / 92 B of code; 1 byte = **240 clocks**, so the ISR is ~15-25 % of a byte | ~5 % of a byte | **measured**: `riscv-wch-elf-objdump -d` of `USART1_IRQHandler` in the 2 MBaud ELF (0x2E86..0x2EE0); cycles are the instruction count against 240 clocks/byte at 48 MHz |
| 9 | CSMA silence window (8 + p/8 + 0..3 bytes) | 40-60 us | 176-264 us | derived |
| 10 | Retry backoff grid (2..33 ms) | **3.1-51 frames** | 0.7-11.8 frames | derived: the grid is in whole ms and a frame is now 645 us |
| 11 | DAS post-TC DE hold (`SleepMicro(1000)`) | **1.55 frames** | 0.36 frames | measured constant in `DAS_v0.1/RSBus.h:175`; it does not scale, deliberately (§3) |
| 12 | Echo / tx-done windows | 3 / 5 ms | 10 / 20 ms | derived from the frame time; identical to the shipped figures at 460800 |
| 13 | Transmit stint worst case | 345 / 348 ms | 374 / 384 ms | derived (packet / raw); `static_assert` pins both <= 400 |

### Two corrections to the brief

**The "5 ms DE guard in `Tamu_v2.0A/RSBus.h`" does not exist in this tree.** The core holds no
post-transmit DE at all: it releases `RS485_EN` on the UART's own wire-empty bits as soon as the last
bit is out, and the only bounded wait is the tx-done window. What the brief is describing is the
**DAS's** `SleepMicro(1000)` after `USART_FLAG_TC` (`src/Devices/DAS_v0.1/RSBus.h:175`) - a 1 ms DE
hold, not 5 ms, and it is the node's own reply path. It is the single biggest non-scaling cost in a
2 MBaud round trip: 1 ms is 1.55 frames at 2 MBaud against 0.36 at 460800. It is left at 1 ms on
purpose (§3), and it is the first thing to attack if the measurement in §10 shows the baud change
bought nothing.

**The FIFO's cover is 640 us, not 320 us.** 128 B at 5 us is 640 us - which is (just) shorter than a
645 us frame. That 5 us margin is the whole reason obstacle 2 below is a buffer problem and not a
rounding argument.

Note also that the brief's own conclusion holds and gets sharper: a frame is 645 us and one LED
window is 500-578 B of it, so the FIFO is overrun by ~4.5x per window and by ~12x across the 8.000 ms
worst pass. No interrupt-drain scheme can help: the mask is `portENTER_CRITICAL`, so **no ISR runs
while the FIFO fills**. The only thing that moves bytes with the CPU masked is a peripheral writing
memory by itself, which is why the receive path is UHCI + AHB GDMA and not a threshold or a priority
change.

---

## 2. What had to break first, and what was done about it

### 2.1 The receive transaction is sized from the measurement, not from a frame

`RSBUS_RX_TRANS` is **2048 B** = 10.24 ms of wire at 2 MBaud (5.12 ms at 1 MBaud, 47 ms at 460800).
The number comes from obstacle 5: the worst main-loop pass the probe has recorded is 8.000 ms, which
is 1600 B at 2 MBaud, and it must fit in ONE DMA transaction because the ISR that would re-arm
between frames cannot run while the mask is held. 1024 B (the `exp/rsbus-1mbaud-ring` size) covers
5.12 ms - enough for one LED window, not for the double window the probe actually caught.

`RSBUS_RX_RING` is 4096 B: two whole transactions, so a burst that completes one while the assembler
is behind is not dropped at the boundary. `RSBUS_RX_DMA_POOL` is 4096 B (the driver's "at least twice
the largest transaction" rule, which is what double-buffers a transaction still being copied out).

What the transaction buffer **cannot** cover is a second frame that starts after an idle-EOF while the
mask is still held. That one is captured only by the 128 B FIFO, and it is why `RxOverflows` exists:
`RSBusRxOverruns()` counts bytes dropped for a full ring, `BusRxDestroyed` counts bytes the keep ring
had to refuse. Both are printed on the BUSGATE totals line (`rxdestroyed=`, `rxarmfail=`).

### 2.2 The receive transaction is armed before the driver is keyed - and the arm is checked

At 5 us/byte a 129-byte echo is 645 us of wire against a 640 us FIFO, so an attempt that keys `DE`
with no DMA transaction armed does not merely risk the echo: it loses the echo's tail to the FIFO and
reports a collision the wire never had. The order is therefore

```
silence wait -> drain the ring into the keep ring -> RS485RxArm() -> DE high -> one uhci_transmit()
```

and the arm is **checked**. A refusal (the previous transaction has not closed yet) is that attempt's
failure: it backs off and does not key the driver. Four sites are checked - both sends' pre-DE arm,
both sends' post-TX arm (the reply behind the echo), plus the re-arm task - and a source guard fails
the suite if an unchecked `RS485RxArm();` ever comes back.

Honest limit: this does **not** double-buffer the transactions. `uhci_receive()` cannot be called from
the `on_rx_trans_event` callback (the driver only returns its RX state machine to ENABLE after the
callback returns), so between the idle-EOF and the task's re-arm there is a window where the receiver
is unarmed. What the fix removes is the *silent* version of that failure: it is now a refused attempt
with a counter, not a phantom collision. Whether it is zero in practice is `rxarmfail=` and
`rxdestroyed=` in §10 - UNMEASURED.

### 2.3 The DAS side: ring depth and ISR budget

The ring is 260 B = 1.30 ms of wire at 2 MBaud. The owner's ruling (2026-11-21) is that this is slack
against the **polling gap**, not against throughput, and that the gap must be measured before any RAM
is spent - the DAS has 2048/2048 B with no free byte, so a bigger ring is only affordable out of a
measured stack high-water mark. That measurement needs the device, so the ring stays at 260 B and the
recipe is in §10. The arithmetic that makes the ruling plausible: the DAS loop is a bare `while(1)`
whose average is **61 us** (measured, `System 3:3` = 4021/65536), i.e. 21 polling gaps per ring-full;
the one blocking item in the tree is a 64-byte flash page erase (~1-2 ms) during a storage save, and
even then the core is waiting for the reply, so at most one 129-byte frame (129 B of 260) can arrive.

The ISR budget is comfortable but not free: 31 instructions per received byte against 240 clocks per
byte at 2 MBaud (~15-25 %), where 460800 gave it ~5 %. The CH32V003 has no integer divide, which is
why the ring wrap is a compare (`59de043`); that was already necessary at 1 MBaud.

### 2.4 The timing constants: derived, with the floor stated

`RS485_BYTE_TIME_US` is now `(10e6 + BAUD/2) / BAUD` - 22 / 10 / 5 - and the frame time is
`129 x 10e6 / BAUD` rounded up (2800 / 1290 / 645). Everything else follows, and each constant says
which part of it scales and which does not:

| Constant | Rule | 460800 | 1 MBaud | 2 MBaud | Floor, and why it does not scale |
|---|---|---|---|---|---|
| `RS485_SILENCE_FLOOR_US` | max(protocol, floor) | 10 us | 10 us | 10 us | SP3485EN driver enable (~1 us) + cable (~5 ns/m) + a node's ISR entry. At 2 MBaud the protocol's 8-12 byte times are 40-60 us, 4-6x the floor; at 5 MBaud they would be 16-24 us and the floor would start to bind |
| `RS485_ECHO_TIMEOUT_MS` | ceil(3.5 frames), floor 2 ms | 10 ms | 5 ms | 3 ms | one 16-byte chunk of echo is 347 us at the slowest supported rate (460800) plus the UHCI wake; a bootloader reply waits ~704 us at 460800 |
| `RS485_TX_DONE_TIMEOUT_MS` | ceil(7 frames), floor 4 ms | 20 ms | 10 ms | 5 ms | as above, twice over |
| `BL_SILENCE_US` (bootloader) | max(32 byte times, 50 us) | 704 us | 320 us | 160 us | the core's DE release after its last bit is tens of us whatever the rate |
| DAS post-TC DE hold | **fixed 1 ms** | 1 ms | 1 ms | 1 ms | not scaled, deliberately: it is a settle allowance for an unterminated, unbiased line, and its cost is stated in §1 row 11 rather than hidden by shrinking it |
| `RS485_TX_STINT_MS` | fixed deadline | 300 ms | 300 ms | 300 ms | the app-link budget, a wall-clock bound, not a line time |

**The 460800 column reproduces the shipped constants exactly** (10 ms, 20 ms, 22 us, 2800 us), which
is the check that the derivation is faithful rather than a retune. The per-rate values are pinned by
`static_assert` in `BusRate.h` and `Bus.h`, so a typo in `RSBUS_BAUD` is a compile error.

One correction found in the arithmetic: the stint's published bound ("deadline + the last attempt's
non-wait work" = 373 ms) was 1 ms short. The last attempt starts while the spent time is still under
the deadline, so it can still spend its clipped silence window; the sum is the deadline again, and the
least a millisecond-gridded send can spend there is 1 ms. The bound is now 374 ms (345 at 2 MBaud)
and the raw send 384 (348). Both are inside the 400 ms ceiling and the assertion names the 1 ms.

### 2.5 The baud symbol

Before: hard-coded in five places across three images (`Tamu_v2.0A/RSBus.h` `.baud_rate = 460800`,
`DAS_v0.1/RSBus.h` `RS485Baud = 460800u` + its `static_assert(RS485Brr == 0x68)`,
`DAS_v0.1/Bootloader.cpp` `BL_BYTE_TIME_US 22u` and `USART1->BRR = (48000000u + 460800u/2)/460800u`,
and `Core/Functions/Bus.h`). Now: one symbol, `Core/Functions/BusRate.h RSBUS_BAUD`, and everything
else derives.

`BusRate.h` is deliberately dependency-free: the DAS **bootloader** includes it and must not drag
`Bus.h`'s assembler templates, keep ring and counters in behind it - that image has 2 B of spare
flash. The derivation measured **0 B of code** there (the divider and the byte time are compile-time
constants either way): `DAS_bootloader` is 2044/2048 B at both rates.

### 2.6 The bootloader moves with the bus (owner ruling 2026-11-21)

A node's bootloader is its recovery path, and the first draft of this branch pinned it at 460800 so a
2 MBaud core could still reach it. The owner's ruling is the opposite, and it is the better call: the
bootloader derives from `RSBUS_BAUD` like everything else (`BRR` 0x68 / 0x30 / 0x18, byte time
22 / 10 / 5, its 32-byte answer silence floored at 50 us). The consequence is stated plainly in §9:
the core now speaks one rate, so the rollout is all-nodes-at-once, and a mixed bus has no core image
that can reach both halves.

---

## 3. Both ends' baud error

Derived from the dividers the code writes, and pinned by `static_assert` in both images
(`firmware/.pio/probe/study2_baud.py`):

| Rate | Core (ESP32-C3, APB 80 MHz, 12.4 divider) | DAS (CH32V003, PCLK2 48 MHz, BRR) |
|---|---|---|
| 460800 | div_int 173, div_frag 9 -> **460,929 Hz, +0.028 %** | BRR 104 -> **461,538 Hz, +0.160 %** |
| 1 MBaud | int 80, frac 0 -> 1,000,000 Hz, 0.000 % | BRR 48 -> 1,000,000 Hz, 0.000 % |
| **2 MBaud** | **int 40, frac 0 -> 2,000,000 Hz, 0.000 %** | **BRR 24 -> 2,000,000 Hz, 0.000 %** |

So at 2 MBaud both ends are exact - and, worth noting, they are exact *relative to each other*, where
460800 has the two ends 0.132 % apart in opposite directions. A UART that samples at 16x tolerates
~2 % over a 10-bit character, so neither rate is close to the limit; the reason to prefer 2 MBaud is
that the error stops being a variable, not that 0.16 % was dangerous.

---

## 4. The worst-case loop and its buffer occupancy, quoted

- `System 3:3` (`AvgLoopTimeMs`, `MaxLoopTimeMs`, Q16.16) on the core, probe transcript of
  2026-10-23 (version 26-10-23:14): `loop=197093` = **3.007 ms**, `max_loop=524288` = **8.000 ms**.
  The probe used to print these raw as "ms" and the 1 MBaud study quoted 197093 ms; `study2_probe.py`
  now divides by 65536 and prints both.
- Buffer occupancy of that 8.000 ms pass at 2 MBaud: **1600 B**, against a **2048 B** transaction
  (1.28x headroom) and a 4096 B ring (2.56x). At 1 MBaud the same pass is 800 B, which the old 1024 B
  transaction covered with 1.28x - the same ratio, which is the coincidence that made 1 MBaud look
  survivable.
- The DAS at the same time: `loop=4021` = **61 us** average, `max_loop=196608` = **3.000 ms**.

UNMEASURED: the same three fields on the 2 MBaud images. They are the first thing the probe prints.

---

## 5. The owner's four questions, answered with numbers

**(a) Can the core FIFO be increased, or offloaded with interrupts?** Neither. 128 B is fixed silicon
(`SOC_UART_FIFO_LEN`), and an ISR drain cannot run during the failure because the failure *is*
`portENTER_CRITICAL` with interrupts disabled for 2.5-2.89 ms (8.000 ms worst). At 2 MBaud the FIFO
is 640 us and the mask is 500-1600 B, so it overruns ~4.5x-12x. The only mechanism that moves bytes
with the CPU masked is a peripheral writing memory directly: UHCI + AHB GDMA. That is what the branch
uses, and no interrupt scheme was proposed because none of them would address this.

**(b) Is the DAS's 2 kB RAM ceiling a problem for the ring?** Probably not, and the number that
decides is the **measured worst polling gap** against 1.30 ms. Arithmetic in favour: 61 us average
loop, one blocking item (a 1-2 ms page erase) during which at most one 129-byte frame can arrive into
a 260 B ring. The measurement needs the device: paint or pin-toggle the loop, timestamp each pass with
`SysTick->CNT`, hold a 2 MBaud reply in flight against a storage save, and report the worst gap. **If
the gap is under 1.30 ms the ring stays at 260 B** and no stack is spent. Only if it exceeds it does
the size matter, and then the size comes from a measured stack high-water mark (paint the stack,
run the worst path, read the paint), never from a guessed `__stack_size`.

**(c) The timing floor - does it limit only the sending speed?** Yes: it is paid once per *send*, by
the initiator, and it does not touch the bits or the receive path. But on **this** build it is not
~1 ms. `CONFIG_FREERTOS_HZ=100`, so `pdMS_TO_TICKS(1) == 0`, and `vTaskDelay(0)` is a yield, not a
one-tick sleep: `RS485WaitForSilence`'s yield costs nothing, and the window it waits out is its own
40-60 us (2 MBaud) / 176-264 us (460800) - 6-9 % of a frame at either rate, because both scale with
the byte time. So the fee is **~45 us per send at 2 MBaud**, two sends per register read = ~90 us of
a 7.5 ms transaction, and a tick-free silence wait would buy nothing on this build (it already is
one). What the arithmetic *would* be worth: at 1000 Hz the same `pdMS_TO_TICKS(1)` becomes 1 tick, the
wait would end on a tick boundary, and a send would pay up to 1 ms - 155 % of a 2 MBaud frame, which
is the owner's 60 % figure and then some. That is a trap for a future `CONFIG_FREERTOS_HZ` change,
not a cost today, and it is written down here so the next person to touch the tick rate knows.

**(d) Physical layer.** Closed by the owner: external termination was added, so the absent on-board
termination is no longer an obstacle and nothing is added to the boards. What remains unverified
because only a person can see it: harness length, stub length, and whether A/B are a pair (the
connectors are 4-pin PH2.0 / XH2.54, not twisted pair). The tree itself carries **no** datasheet and
**no** "no termination" note (`grep -r SP3485` and `grep -ri termination` match nothing in `Docs/`),
so the SP3485EN part number and its timing quoted in §2.4 are owner-supplied and unverified here. Note
it only if a measurement points there; nothing in the code depends on it.

---

## 6. What the delta is expected to be - and the one number that decides

The prior study's measurement stands: a DAS register read is 7.57 ms at 460800, of which 1.17 ms is
wire. At 2 MBaud the wire is 4.34x faster, so the *best possible* result is

```
wire at 460800            1.170 ms
wire at 2 MBaud           0.270 ms     (1.17 / 4.34)
saving                    0.900 ms     = 11.9 % of 7.57 ms
```

and that is the optimistic end, because the ~3 ms loop quantisation, the DE turnaround, the DAS's 1 ms
post-TC hold and the 40-60 us CSMA fee all do not scale. The 1 MBaud attempt delivered 4.2 % against
8.3 % predicted - about half - for the same reason.

The number that decides whether this was worth doing is therefore **the measured median DAS read at
2 MBaud against the same image at 460800**, and the threshold is already knowable: anything under
**-8 %** means the change paid for itself; anything above **-4 %** means it did not, and the answer is
to attack the loop quantisation (the LED mask) and the DAS's 1 ms DE hold instead, both of which are
worth more than the wire ever was. UNMEASURED.

---

## 7. What changed, in code

| File | Change |
|---|---|
| `Core/Functions/BusRate.h` | **new.** `RSBUS_BAUD`, byte time, frame time, silence floor, per-rate `static_assert`s. Dependency-free so the bootloader can include it |
| `Core/Functions/Bus.h` | includes `BusRate.h`; silence window floored; echo/tx-done derived from the frame time with floors; stint `static_assert`s carry the 1 ms they were dropping |
| `Devices/Tamu_v2.0A/RSBus.h` | UHCI + GDMA ported onto master's gate/stint/keep-ring structure (§2.1, §2.2); checked arms with `RS485RxArmFails`; one DMA transaction per burst so a 2 MBaud frame has no inter-chunk gap |
| `Core/Functions/AppInterface.h` | `rxarmfail=` on the BUSGATE totals line |
| `Devices/DAS_v0.1/RSBus.h` | USART divisor from the one symbol, three rates pinned by `static_assert` |
| `Devices/DAS_v0.1/Bootloader.cpp` | byte time and `BRR` from the one symbol; `BL_SILENCE_US` floored at 50 us |
| `test/native/bus_repeat_test.cpp`, `tx_stint_test.cpp` | follow the rate instead of pinning 460800 |
| `test/native/run.sh` | guards re-pointed at the DMA transport (byte source, no `uart_read_bytes`, checked arms, `rxarmfail=`, the link tick in `RS485TxWaitWireEmpty`) |

### Build results and sizes (clean builds, both rates)

```
                 RSBUS_BAUD=2000000                     RSBUS_BAUD=460800
Tamu_v2_0A   RAM 102716/327680 (31.3%)             RAM 102716/327680 (31.3%)
             Flash 732846/2633728 (27.8%)           Flash 732850/2633728 (27.8%)
             firmware.bin 733,520 B                 firmware.bin 733,536 B
DAS_v0_1     RAM 2048/2048 (100.0%)                RAM 2048/2048 (100.0%)
             Flash 13808/14336 (96.3%)              Flash 13812/14336 (96.3%)
             firmware.bin 13,812 B                  firmware.bin 13,816 B
DAS_bootloader RAM 568/2048 (27.7%)                RAM 568/2048 (27.7%)
             Flash 2044/2048 (99.8%)                Flash 2044/2048 (99.8%)
             firmware.bin 2,046 B                   firmware.bin 2,046 B
```

The DAS app is 4 B larger at 460800 than at 2 MBaud; that reproduces on a rebuild of each rate and
comes from the rate constants, not from the version stamp (which changes every build and changes no
size). 524 B of spare at 2 MBaud, 2 B on the bootloader - both images stay inside their regions, and
the bootloader's 2044 B is the same figure it shipped with, so the rate derivation cost it nothing.

### Tests

`test/native/run.sh`: **127 checks, exit 0** at `RSBUS_BAUD=2000000` and again at 460800 (built with
a compiler wrapper carrying `-DRSBUS_BAUD=460800`). The suite is rate-agnostic by construction now:
the two tests that pinned 460800 figures (`bus_repeat_test`'s frame time, `tx_stint_test`'s 383 ms
ceiling) state the per-rate value themselves, and the header pins the same numbers with
`static_assert`.

---

## 8. Not run, and why

| Item | Why |
|---|---|
| Loss at gap 0 / 20 / 200 at either rate | no serial device in this session |
| Latency medians / p95, the delta | same |
| `rxarmfail=` / `rxdestroyed=` / `rxringover=` at 2 MBaud | same |
| The DAS worst polling gap (owner's ring question) | needs the device to run the worst path |
| Recovery path, tested once | needs the core and a node |

---

## 9. The recovery path, written down

With **every** image at `RSBUS_BAUD` (owner ruling), the core speaks one rate and so does every node:

1. **The core is always recoverable.** It is flashed over USB (`./upload.sh`, or esptool at `0x90000`)
   and that path does not use the bus at all. Nothing in this branch can take it away.
2. **A node is reflashed over the bus, at the same rate:** Device CID 4 puts the node in its
   bootloader (which now answers at `RSBUS_BAUD`), then the core's passthrough (`0x21` write / `0x22`
   read / `0x23` erase, 32 B chunks) writes its app. This is the path §10 tests.
3. **A node whose bootloader is at the *other* rate is reachable by re-flashing the core to that
   rate first** - the USB step is rate-independent, so this always works, and it is the reason the
   single-rate decision is safe rather than merely simple.
4. **What cannot be done over the bus is changing a node's bootloader.** Its write window is the app
   space only (`APP_BASE 0x800` .. `APP_CODE_LIMIT 0x3E00`), so a node's bootloader is SWD-only
   (`minichlink -w <pad2k> 0x08000000`, then `-b`). **Consequence for the rollout:** migrating a node
   from 460800 to 2 MBaud is not a bus operation for its bootloader - it needs SWD once per node (or a
   factory image). A node left with a 2 MBaud app and a 460800 bootloader is reachable by re-flashing
   the core to 460800, but its bootloader cannot be reached by a 2 MBaud core, so a half-migrated node
   is a half-migrated *fleet*, not a brick.
5. **Never leave a node that only SWD can reach.** The order that keeps this true: flash each node's
   bootloader and app with SWD while the core is still at 460800 (SWD does not care about the rate),
   and switch the core to 2 MBaud last. At every intermediate step either the bus or SWD reaches every
   node, and the core is always USB-reflashable.

---

## 10. The measurement, and the exact recipe

Everything below is read-only on the device except the two flashes. Run it in one session per rate so
the images are provably the ones quoted.

```
# 0. images (already built, both rates, clean):
#    .pio/probe/study2/{Tamu_v2_0A,DAS_v0_1,DAS_bootloader}.{two,base}.bin
#    two  = RSBUS_BAUD=2000000   base = RSBUS_BAUD=460800

# 1. baseline: core at 460800 (nodes must be at 460800 too - same images otherwise)
PLATFORMIO_BUILD_FLAGS=-DRSBUS_BAUD=460800 pio run -e Tamu_v2_0A -e DAS_v0_1 -e DAS_bootloader
esptool.py --chip esp32c3 write_flash 0x90000 .pio/probe/study2/Tamu_v2_0A.base.bin
python3 firmware/.pio/probe/study2_probe.py 60 40 | tee .pio/probe/study2/result_base.txt

# 2. nodes: SWD, bootloader + app at 460800, then at 2 MBaud (see §9 item 5 for the order)
minichlink -w <das_bootloader_padded_to_2k> 0x08000000 ; minichlink -b
minichlink -w <das_app_padded_to_region>   0x08000800 ; minichlink -b

# 3. 2 MBaud: core (USB) + nodes (SWD), then the same probe, same arguments
esptool.py --chip esp32c3 write_flash 0x90000 .pio/probe/study2/Tamu_v2_0A.two.bin
python3 firmware/.pio/probe/study2_probe.py 60 40 | tee .pio/probe/study2/result_two.txt

# 4. the counters that decide the RX/echo question (BUSGATE totals line, one app frame then ~16 s
#    of an OPEN, SILENT port - the dump only re-emits into a port whose host has stopped talking):
#      rxarmfail=  rxdestroyed=  rxrejects=  txstint=
#    Success criterion (owner): zero rxarmfail and zero rxdestroyed over the whole 2 MBaud run,
#    quoted against the same run at 460800.

# 5. recovery, tested once at 2 MBaud: with the core at 2 MBaud, Device CID 4 to a 2 MBaud node,
#    then 0x21/0x22 write+read-back of one 32-byte chunk and the node's own ack. Quote the write
#    reply's offset and the read-back bytes.

# 6. the DAS polling gap (owner's ring question), if the ring is to be touched at all:
#    timestamp each pass with SysTick->CNT, save a storage file while a 2 MBaud reply is in flight,
#    report (worst gap, ring bytes needed = gap_ms x 200 B/ms). Only if it exceeds 1.30 ms does the
#    ring size matter, and then from a measured stack high-water mark, never a guessed stack size.
```

The probe reports DAS ping, read SN (14 B), read RAM (8 B), the core ping reference, and loss at gaps
0 / 20 / 200 ms, with median / p95 / min / max and a timeout count per line - the same read-only
requests the 1 MBaud study used, so the two runs are comparable.

---

## 11. What I would tell the owner in one line

The wire is now 4.34x faster and both ends are bit-exact, but 85 % of a register read was never the
wire: the ceilings are the 3.007 ms loop (86 WS2812s inside `portENTER_CRITICAL`), the 1 ms DE hold
the DAS pays after every reply, and the 40-60 us CSMA fee per send - none of which scale with the
baud. Budget the run in §10 to measure a delta in the -4 % to -8 % band, decide on that number, and
if it disappoints, the next card should be the LED mask, not the rate.
