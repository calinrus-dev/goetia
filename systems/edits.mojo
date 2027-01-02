"""Voxels that the player changed, kept by chunk for the chunks that stream in again and for saved games."""

from std.collections import List
from ecs import StateReader, StateWriter
from sim_runtime.replay import replay_fnv64_mix_u64
from .chunk_pool import (
    CHUNK_FLAG_MODIFIED,
    CHUNK_VOXELS,
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from .world_gen import VOXEL_AIR_ARGB, VOXEL_HARDNESS_SHATTERED, fnv64_mix_i32

comptime CHUNK_EDIT_BYTES: Int = 16  # Coordinates and number of cells
comptime CELL_EDIT_BYTES: Int = 8
comptime MAX_EDIT_BYTES: Int = 1024 * 1024 - 4096  # A saved game takes 1 MiB of project state, with the rest of the session


@always_inline
def pack_cell(idx: Int, argb: UInt32, mask: UInt8, base: UInt8) -> UInt64:
    """Color in bits 0 to 31, base hardness from 32, damage mask from 40 and voxel index from 48. The top 4 bits are 0."""
    return UInt64(argb) | (UInt64(base) << 32) | (UInt64(mask) << 40) | (UInt64(idx) << 48)


@always_inline
def _cell_index(cell: UInt64) -> Int:
    return Int(cell >> 48)


def _cell_valid(cell: UInt64) -> Bool:
    """Whether a cell of a file is one that mining or placing can leave."""
    var mask = UInt8((cell >> 40) & 0xFF)
    var base = UInt8((cell >> 32) & 0xFF)
    if _cell_index(cell) >= CHUNK_VOXELS:
        return False
    if UInt32(cell & 0xFFFFFFFF) == VOXEL_AIR_ARGB:
        return mask == VOXEL_HARDNESS_SHATTERED and base == VOXEL_HARDNESS_SHATTERED
    return base > 0 and base <= mask and mask < VOXEL_HARDNESS_SHATTERED


@always_inline
def _local_index(wx: Int32, wy: Int32, wz: Int32) -> Int:
    return voxel_index(world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz))


struct ChunkEdits(Copyable, Movable):
    """The changed cells of one chunk, each of them once."""

    var cx: Int32
    var cy: Int32
    var cz: Int32
    var cells: List[UInt64]

    def __init__(out self, cx: Int32, cy: Int32, cz: Int32):
        self.cx = cx
        self.cy = cy
        self.cz = cz
        self.cells = List[UInt64]()

    def find(self, idx: Int) -> Int:
        for i in range(len(self.cells)):
            if _cell_index(self.cells[i]) == idx:
                return i
        return -1


struct WorldEdits(Copyable, Movable):
    """Chunks and cells in the order of their first change, which is the same for the same input and after a load."""

    var chunks: List[ChunkEdits]
    var bytes: Int  # What `save` writes for the chunks
    var max_bytes: Int

    def __init__(out self, max_bytes: Int = MAX_EDIT_BYTES):
        self.chunks = List[ChunkEdits]()
        self.bytes = 0
        self.max_bytes = max_bytes

    def _find(self, cx: Int32, cy: Int32, cz: Int32) -> Int:
        for i in range(len(self.chunks)):
            ref chunk = self.chunks[i]
            if chunk.cx == cx and chunk.cy == cy and chunk.cz == cz:
                return i
        return -1

    def has_room(self, wx: Int32, wy: Int32, wz: Int32) -> Bool:
        """Whether `record` can keep this voxel. One that it has already needs no more room."""
        var at = self._find(world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz))
        if at < 0:
            return self.bytes + CHUNK_EDIT_BYTES + CELL_EDIT_BYTES <= self.max_bytes
        return self.bytes + CELL_EDIT_BYTES <= self.max_bytes or self.chunks[at].find(_local_index(wx, wy, wz)) >= 0

    def record(mut self, pool: ChunkPool, wx: Int32, wy: Int32, wz: Int32):
        """Keeps what a voxel of a resident chunk is now. Ask `has_room` before the change."""
        var cx = world_to_chunk_coord(wx)
        var cy = world_to_chunk_coord(wy)
        var cz = world_to_chunk_coord(wz)
        var idx = _local_index(wx, wy, wz)
        var voff = pool.find_resident_slot(cx, cy, cz) * CHUNK_VOXELS + idx
        var cell = pack_cell(idx, pool.color_argb[voff], pool.hardness_mask[voff], pool.base_hardness[voff])
        var at = self._find(cx, cy, cz)
        if at < 0:
            at = len(self.chunks)
            self.chunks.append(ChunkEdits(cx, cy, cz))
            self.bytes += CHUNK_EDIT_BYTES
        var known = self.chunks[at].find(idx)
        if known >= 0:
            self.chunks[at].cells[known] = cell
            return
        self.chunks[at].cells.append(cell)
        self.bytes += CELL_EDIT_BYTES

    def apply(self, mut pool: ChunkPool, slot: Int):
        """Changes a chunk that was just generated, before its surface is extracted."""
        var hdr = pool.headers[slot]
        var at = self._find(hdr.cx, hdr.cy, hdr.cz)
        if at < 0:
            return
        for i in range(len(self.chunks[at].cells)):
            var cell = self.chunks[at].cells[i]
            var idx = _cell_index(cell)
            var voff = slot * CHUNK_VOXELS + idx
            var argb = UInt32(cell & 0xFFFFFFFF)
            var solid = argb != VOXEL_AIR_ARGB
            var was_solid = pool.is_solid_local(slot, idx)
            pool.color_argb[voff] = argb
            pool.hardness_mask[voff] = UInt8((cell >> 40) & 0xFF)
            pool.base_hardness[voff] = UInt8((cell >> 32) & 0xFF)
            pool.set_solid_local(slot, idx, solid)
            if solid and not was_solid:
                pool.headers[slot].solid_count += 1
            elif was_solid and not solid:
                pool.headers[slot].solid_count -= 1
        pool.headers[slot].flags |= CHUNK_FLAG_MODIFIED
        _ = pool.recompute_chunk_digest(slot)

    def mix_state_hash(self, h_in: UInt64) -> UInt64:
        var h = h_in
        for i in range(len(self.chunks)):
            ref chunk = self.chunks[i]
            h = fnv64_mix_i32(fnv64_mix_i32(fnv64_mix_i32(h, chunk.cx), chunk.cy), chunk.cz)
            for k in range(len(chunk.cells)):
                h = replay_fnv64_mix_u64(h, chunk.cells[k])
        return h

    def save(self, mut data: StateWriter):
        data.write(UInt32(len(self.chunks)))
        for i in range(len(self.chunks)):
            ref chunk = self.chunks[i]
            data.write(chunk.cx)
            data.write(chunk.cy)
            data.write(chunk.cz)
            data.write(UInt32(len(chunk.cells)))
            for k in range(len(chunk.cells)):
                data.write(chunk.cells[k])

    def load(mut self, mut data: StateReader, ring_y: Int):
        """Reads what `save` wrote into an empty value. Chunks or cells that no game can leave clear `data.ok`."""
        var count = Int(data.read[UInt32]())
        for at in range(count):
            var cx = data.read[Int32]()
            var cy = data.read[Int32]()
            var cz = data.read[Int32]()
            var cells = Int(data.read[UInt32]())
            data.ok = data.ok and cy >= 0 and cy < Int32(ring_y) and cells > 0 and self._find(cx, cy, cz) < 0
            # Dividing the room that is left keeps a large count from overflowing.
            data.ok = data.ok and cells <= (self.max_bytes - self.bytes - CHUNK_EDIT_BYTES) // CELL_EDIT_BYTES
            if not data.ok:
                return
            self.chunks.append(ChunkEdits(cx, cy, cz))
            var seen = Array[UInt64, CHUNK_VOXELS // 64](fill=0)
            for _ in range(cells):
                var cell = data.read[UInt64]()
                data.ok = data.ok and _cell_valid(cell)
                if not data.ok:
                    return
                var idx = _cell_index(cell)
                var bit = UInt64(1) << UInt64(idx & 63)
                if seen[idx >> 6] & bit != 0:
                    data.ok = False
                    return
                seen[idx >> 6] |= bit
                self.chunks[at].cells.append(cell)
            self.bytes += CHUNK_EDIT_BYTES + cells * CELL_EDIT_BYTES
