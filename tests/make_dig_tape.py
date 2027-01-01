"""Write dig.mlrp: a session that walks, looks down, digs for four seconds and waits for the debris.

`play_step` refuses to run while a recording is on, so a headless Workbench cannot record keys. This writes the same file
from a list of keys, in version 2 of the format of modules/sim_runtime/replay.mojo. Its state hashes are empty: replay it
without `hashes`.
"""

from pathlib import Path
import struct

KEY, KEY_UP, VIEW = 3, 7, 0x101  # The HUD of the host, with the pointer on the game
DOWN = 10
FNV_OFFSET, FNV_PRIME = 0xCBF29CE484222325, 0x100000001B3
CHECK_TICKS = 60
HEADER = "<QIfQ4I3Q"
# Key, first tick and the tick that sees its release
HELD = ((ord("W"), 30, 60), (DOWN, 70, 130), (ord("F"), 140, 380))
TICKS = 600


def fnv(data: bytes) -> int:
    value = FNV_OFFSET
    for byte in data:
        value = (value ^ byte) * FNV_PRIME & 0xFFFFFFFFFFFFFFFF
    return value


def tape() -> bytes:
    events = [(0, VIEW, 1280 | 720 << 16)]
    for key, first, end in HELD:
        events += [(first, KEY, key), (end, KEY_UP, key)]
    events.sort(key=lambda event: event[0])
    body = b"".join(struct.pack("<4I2f", tick, 0, kind, code, 0.0, 0.0) for tick, kind, code in events)
    checks = TICKS // CHECK_TICKS
    for i in range(1, checks + 1):
        body += struct.pack("<2IQfI", i * CHECK_TICKS, 0, 0, i * CHECK_TICKS / 60, 0)
    head = struct.pack(
        HEADER, int.from_bytes(b"MLRP0001", "little"), 2, 1 / 60, 0, TICKS, CHECK_TICKS, len(events), checks, 0, 0, 0,
    )[:-8]
    return head + struct.pack("<Q", fnv(head + body)) + body


if __name__ == "__main__":
    Path(__file__).resolve().parents[1].joinpath("dig.mlrp").write_bytes(tape())
