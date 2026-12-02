#!/usr/bin/env python3
"""Guard: the core's retained RTC record must sit outside every window either image loads.

Card t_a7157fbc. The ROM boots the factory image (the updater) before the app, and that image
LOADS its own zero-initialised RTC data over the bottom of RTC memory - `.rtc.force_slow`, which
on this build is `s_sleep_sub_mode_ref_cnt` (0x24 B of zeros at 0x50000000). The app kept its
retained record in `.rtc_noinit`, which the IDF linker script places at the same start of RTC
memory, so every reset wiped the boot record: `RESET: boot 1` on every boot, forever.

The fix pins the app's `.rtc_noinit` at 0x50001000 (`-Wl,--section-start=.rtc_noinit=...` in
[env:Tamu_v2_0A], Core/Functions/RtcRetain.h). This script checks the two BUILT ELFs, so a later
rebuild of EITHER image cannot silently re-overlap the windows:

  * every loaded (SHT_PROGBITS + SHF_ALLOC) section of either image that addresses RTC memory is a
    wipe window - the updater's `.rtc.force_slow` and the app's own are both in that set;
  * the app's `.rtc_noinit` must be NOLOAD (nothing writes the record, not even its own startup),
    must sit at the pinned address, must fit TAMU_RTC_RETAIN_MAX, and must intersect no wipe
    window and not the `.rtc_reserved` tail (0x50001FE8..0x50002000).

Usage (from firmware/, after a build):
  python3 test/native/rtc_window_guard.py [app-elf] [factory-elf]

Exit 0 = disjoint (or not built yet: SKIP), 1 = a real overlap.
Only the stdlib is used - no device toolchain, no objdump - so it runs anywhere python3 does.
"""

import struct
import sys

SHT_NOBITS = 8
SHF_ALLOC = 0x2

RTC_LO = 0x50000000
RTC_HI = 0x50002000  # 8 KiB of RTC memory on the ESP32-C3
RTC_RESERVED_LO = 0x50001FE8  # rtc_reserved_seg: rtc_timer + bootloader retain words
RTC_RESERVED_HI = 0x50002000

# Kept equal to Core/Functions/RtcRetain.h and the -Wl,--section-start flag in [env:Tamu_v2_0A];
# the ELF is the truth, these name the expectation so a silent move fails here.
RETAIN_SECTION = ".rtc_noinit"
RETAIN_AT = 0x50001000
RETAIN_MAX = 0x100


class Section:
    def __init__(self, name, sh_type, flags, addr, size):
        self.name = name
        self.type = sh_type
        self.flags = flags
        self.addr = addr
        self.size = size

    @property
    def end(self):
        return self.addr + self.size

    @property
    def loaded(self):
        """True when the image itself writes these bytes on every boot."""
        return self.type != SHT_NOBITS and bool(self.flags & SHF_ALLOC)


def read_elf_sections(path):
    with open(path, "rb") as handle:
        blob = handle.read()
    if blob[:4] != b"\x7fELF":
        raise SystemExit("FAIL %s: not an ELF file" % path)
    if blob[4] != 1 or blob[5] != 1:
        raise SystemExit("FAIL %s: not a 32-bit little-endian ELF" % path)
    (e_shoff,) = struct.unpack_from("<I", blob, 0x20)
    (e_shentsize, e_shnum, e_shstrndx) = struct.unpack_from("<HHH", blob, 0x2E)
    raw = []
    for index in range(e_shnum):
        raw.append(struct.unpack_from("<10I", blob, e_shoff + index * e_shentsize))
    strtab_off = raw[e_shstrndx][4]

    def name_at(offset):
        end = blob.index(b"\0", strtab_off + offset)
        return blob[strtab_off + offset:end].decode("ascii", "replace")

    sections = []
    for (sh_name, sh_type, sh_flags, sh_addr, _off, sh_size, _link, _info, _align, _ent) in raw:
        if sh_size == 0 and sh_name == 0:
            continue
        sections.append(Section(name_at(sh_name), sh_type, sh_flags, sh_addr, sh_size))
    return sections


def span(section):
    return "0x%08X..0x%08X (%d B)" % (section.addr, section.end, section.size)


def overlaps(a_lo, a_hi, b_lo, b_hi):
    return a_lo < b_hi and b_lo < a_hi


def loaded_rtc_windows(owner, sections):
    """Every section this image LOADS into RTC memory - the bytes it rewrites on each boot."""
    windows = []
    for section in sections:
        if not section.loaded or not (RTC_LO <= section.addr < RTC_HI):
            continue
        windows.append(section)
        print("  %-8s %-20s %s" % (owner, section.name, span(section)))
    return windows


def find(sections, name):
    for section in sections:
        if section.name == name:
            return section
    return None


def exists(path):
    try:
        with open(path, "rb"):
            return True
    except OSError:
        return False


def main(argv):
    app_path = argv[1] if len(argv) > 1 else ".pio/build/Tamu_v2_0A/firmware.elf"
    factory_path = argv[2] if len(argv) > 2 else ".pio/build/Tamu_bootloader/firmware.elf"

    print("== retained-RTC window guard (card t_a7157fbc) ==")
    missing = [p for p in (app_path, factory_path) if not exists(p)]
    if missing:
        for path in missing:
            print("SKIP %s: not built (build the env first; this guard reads both ELFs)" % path)
        print("SKIP: nothing to compare - the placement is still pinned at 0x%08X by"
              " -Wl,--section-start=%s" % (RETAIN_AT, RETAIN_SECTION))
        return 0
    print("app      %s" % app_path)
    print("factory  %s" % factory_path)
    app = read_elf_sections(app_path)
    factory = read_elf_sections(factory_path)

    print("loaded RTC windows (loaded sections inside 0x%08X..0x%08X):" % (RTC_LO, RTC_HI))
    app_windows = loaded_rtc_windows("app", app)
    factory_windows = loaded_rtc_windows("factory", factory)
    if not app_windows:
        print("  (none)   - the app loads nothing into RTC memory")
    if not factory_windows:
        print("  (none)   - the updater loads nothing into RTC memory")

    failures = []
    retained = find(app, RETAIN_SECTION)
    print("retained record:")
    if retained is None or retained.size == 0:
        failures.append(
            "%s: the app has no %s section - its retained record is not placed outside the loaded"
            " windows" % (app_path, RETAIN_SECTION)
        )
        print("  %-8s %-20s MISSING" % ("app", RETAIN_SECTION))
    else:
        print("  %-8s %-20s %s" % ("app", RETAIN_SECTION, span(retained)))
        if retained.loaded:
            failures.append(
                "%s: %s is LOADED - the app would rewrite the record it means to retain"
                % (app_path, RETAIN_SECTION)
            )
        if retained.addr != RETAIN_AT:
            failures.append(
                "%s: %s starts at 0x%08X, not the pinned 0x%08X (-Wl,--section-start)"
                % (app_path, RETAIN_SECTION, retained.addr, RETAIN_AT)
            )
        if retained.size > RETAIN_MAX:
            failures.append(
                "%s: %s is %d B, over its %d B window"
                % (app_path, RETAIN_SECTION, retained.size, RETAIN_MAX)
            )
        if not (RTC_LO <= retained.addr and retained.end <= RTC_HI):
            failures.append(
                "%s: %s is not inside RTC memory (0x%08X..0x%08X)"
                % (app_path, RETAIN_SECTION, RTC_LO, RTC_HI)
            )
        if overlaps(retained.addr, retained.end, RTC_RESERVED_LO, RTC_RESERVED_HI):
            failures.append(
                "%s: %s overlaps the .rtc_reserved tail 0x%08X..0x%08X (the retain words)"
                % (app_path, RETAIN_SECTION, RTC_RESERVED_LO, RTC_RESERVED_HI)
            )
        for owner, windows in (("app", app_windows), ("factory", factory_windows)):
            for window in windows:
                if overlaps(retained.addr, retained.end, window.addr, window.end):
                    failures.append(
                        "%s is inside a window the %s loads: %s %s - every boot would wipe it"
                        % (RETAIN_SECTION, owner, window.name, span(window))
                    )

    reserved = find(factory, ".rtc_reserved")
    if reserved is not None and reserved.size:
        print("  %-8s %-20s %s  (the retain tail)"
              % ("factory", reserved.name, span(reserved)))

    print()
    if failures:
        for line in failures:
            print("FAIL %s" % line)
        return 1
    print("PASS: %s %s is NOLOAD, pinned, and intersects no loaded RTC window of either image"
          % (RETAIN_SECTION, span(retained)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
