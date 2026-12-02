#pragma once

// The RS-485 receive recovery's self-restart count, kept in RTC memory (card t_0ad9537d).
//
// WHAT IT REPORTS. `rxtrans restart=` on the BUSGATE line is how many times this core had to
// restart itself because the UHCI driver would not release a latched receiver (RSBus.h
// RS485RxRecover). The count has to survive the restart it pays for - RTC slow memory is not
// cleared by esp_restart() - so the words live in `.rtc_noinit` and this header owns the two
// operations on them: counting a restart, and ADOPTING the count a previous life left behind.
//
// THE DEFECT THIS FIXES. Adoption used to be gated on the record's `Magic` alone, and the boot
// path wrote that magic on EVERY boot - so from the second boot of an image on, adoption read a
// count word that the boot path had never written. Measured on the rig (card t_58d3ed1f):
// `BUSGATE: rxtrans stuck=0 restart=2507158452 partial=0 races=0` on every boot of an image whose
// only writer of the count is the self-restart path. A counter that prints garbage cannot rule the
// receive recovery in or out, which is exactly what Core/Functions/ResetTrace.h cites it for.
//
// THE SHAPE THAT IS TRUTHFUL. A count is believed only when the word beside it says the count was
// written by this code: `CountMagic == RXLATCH_COUNT_MAGIC`, written AFTER the count (a reset that
// lands between the two stores leaves the previous count, never a half-written one) and by the
// restart path only. `Magic` keeps naming the record; it is not validity, because an image that
// predates this rule left it set on every boot beside a count nobody wrote - the measured 2507158452.
//
// ADOPTING DOES NOT CONSUME THE RECORD. The count is "how many self-restarts since the power was
// applied", so boot 2 adopts 1, boot 3 still adopts 1 (no new restart), and a restart in boot 3
// makes it 2. Clearing the marker at adoption would make the FIRST restart of the next boot start
// again at 1 and hide every restart before it.
//
// Host-testable: the words are passed in, so test/native/rx_latch_test.cpp drives the real adopt
// and restart arithmetic across a sequence of boots without an ESP-IDF header.

#include <cstdint>

// "RXST": these words belong to the RS-485 receive latch. Written by the boot path and by the
// restart path; names the record, does not validate the count.
#define RXLATCH_MAGIC 0x52585354u
// "RXSC": the count word holds a count this code wrote. Written only by RxLatchOnRestart.
#define RXLATCH_COUNT_MAGIC 0x52585343u

// True when the count word was written by RxLatchOnRestart and can be believed.
inline bool RxLatchCountWritten(uint32_t Magic, uint32_t CountMagic)
{
    return Magic == RXLATCH_MAGIC && CountMagic == RXLATCH_COUNT_MAGIC;
}

// The self-restart path: count this restart as the (N+1)th since the power was applied and record
// it. Returns the count the next boot will adopt. The stores are ordered count-then-marker so a
// reset can never validate a count that has not been written; `Magic` is written last for the same
// reason and stays as the record's name.
inline uint32_t RxLatchOnRestart(uint32_t &Magic, uint32_t &Count, uint32_t &CountMagic)
{
    Count = RxLatchCountWritten(Magic, CountMagic) ? Count + 1 : 1;
    CountMagic = RXLATCH_COUNT_MAGIC;
    Magic = RXLATCH_MAGIC;
    return Count;
}

// The boot path: the count a previous life actually wrote, or 0. A cold start, a new image, and an
// RTC word that some other code (or an older image's boot path) left behind all read as 0 - the
// honest answer when nothing counted a restart.
inline uint32_t RxLatchAdopt(uint32_t Magic, uint32_t Count, uint32_t CountMagic)
{
    return RxLatchCountWritten(Magic, CountMagic) ? Count : 0;
}
