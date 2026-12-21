#!/usr/bin/env python3
"""Host-side check for Tamu.write_field's flag handling (t_e03a4abd).

Simulates the Register service the way firmware behaves: a CID 3 write replaces the row's
whole descriptor (MemoryBlocks.h DynamicBlockDescriptor::SetEntry), so sending flags 0 on an
existing Persistent row clears it. `write_field` must therefore read the live row and send its
flags back when the caller does not pass `flags`, while still creating a missing row with 0.

Run with a Python that has pyserial:
    /home/akyirr/.platformio/penv/bin/python3 test/test_write_field_flags.py
"""
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tamu_proto as tp


class FakeRegisterLink:
    """In-memory Register service: one row per BlockInfo: (type_tag, flags, value)."""

    def __init__(self):
        self.rows = {}
        self.writes = []          # flags byte of every CID 3 request, in order
        self.rx = bytearray()
        self.drop_reads = False   # True: never answer a CID 2 Read (forces a timeout)

    def _reply(self, flags, trid, payload):
        body = (bytes([flags, 0, len(payload)]) +
                struct.pack("<HHHH", 1, tp.APP_ADDR, (tp.Srv.Register << 8) | 0, trid) +
                payload)
        return bytes([tp.crc8(body)]) + body

    def write_stream(self, stream):
        size = stream[3]
        cid = stream[8]  # service << 8 | cid, service is Register (0x01)
        trid = stream[10] | (stream[11] << 8)
        payload = stream[12:12 + size]
        bi = struct.unpack_from("<I", payload)[0]
        if cid == tp.RegCid.Read:
            row = self.rows.get(bi)
            if self.drop_reads:
                return
            if row is None:
                self.rx += self._reply(tp.FLAG_TYPE | tp.FLAG_FAIL, trid, b"")
                return
            type_tag, flags, value = row
            body = (struct.pack("<I", bi) +
                    bytes([type_tag & 0xFF, (type_tag >> 8) & 0xFF, len(value), flags]) +
                    value)
            self.rx += self._reply(tp.FLAG_TYPE | tp.FLAG_SUCCESS, trid, body)
        elif cid == tp.RegCid.Write:
            type_tag = payload[4] | (payload[5] << 8)
            flags = payload[7]
            value = payload[8:8 + payload[6]]
            self.writes.append(flags)
            self.rows[bi] = (type_tag, flags, value)
            self.rx += self._reply(tp.FLAG_TYPE | tp.FLAG_SUCCESS, trid, payload)

    def read(self, timeout=0.05):
        out = bytes(self.rx)
        self.rx.clear()
        return out

    def close(self):
        pass


def main():
    link = FakeRegisterLink()
    t = tp.Tamu(link=link, timeout=0.2)
    btype, inst, field, key = 0x300, 1, 2, 7
    bi = tp.block_info(btype, inst, field, key)
    link.rows[bi] = (0x0100, 0x02, struct.pack("<I", 100))

    # 1. Existing Persistent row, flags omitted: the live 0x2 is sent back and kept.
    t.write_field(1, btype, inst, field, key, 0x0100, struct.pack("<I", 200))
    assert link.writes[-1] == 0x02, f"expected flags 0x02, sent {link.writes[-1]:#04x}"
    meta, val = t.read_field(1, btype, inst, field, key)
    assert meta is not None and meta[3] == 0x02, f"read-back meta {meta}"
    assert val[:4] == struct.pack("<I", 200), val

    # 2. Brand-new row, flags omitted: created with flags 0 (unchanged behaviour).
    t.write_field(1, btype, inst, 3, 7, 0x0100, struct.pack("<I", 1))
    assert link.writes[-1] == 0x00
    assert link.rows[tp.block_info(btype, inst, 3, 7)][1] == 0x00

    # 3. Explicit flags still override (0 clears the row deliberately).
    t.write_field(1, btype, inst, field, key, 0x0100, struct.pack("<I", 300), flags=0)
    assert link.writes[-1] == 0x00 and link.rows[bi][1] == 0x00

    # 4. A failed live read raises before any write, rather than sending flags 0.
    link.rows[bi] = (0x0100, 0x02, struct.pack("<I", 400))
    link.drop_reads = True
    before = len(link.writes)
    try:
        t.write_field(1, btype, inst, field, key, 0x0100, struct.pack("<I", 500))
    except TimeoutError:
        pass
    else:
        raise AssertionError("write_field wrote without knowing the live flags")
    assert len(link.writes) == before and link.rows[bi][1] == 0x02

    print("PASS: write_field preserves live flags (0x2 kept, new row 0, explicit 0, "
          "failed read refused)")


if __name__ == "__main__":
    main()
