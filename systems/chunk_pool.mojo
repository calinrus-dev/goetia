"""Fixed-pool 16x16x16 SoA chunk ring with YXZ bitsets and O(1) voxel mutation."""

from std.collections import List
from std.sys import size_of
from input import FNV64_OFFSET_BASIS
from sim_runtime.replay import replay_fnv64_mix_u8, replay_fnv64_mix_u64
from .world_gen import (
    VOXEL_AIR_ARGB,
    VOXEL_HARDNESS_BEDROCK,
    VOXEL_HARDNESS_SHATTERED,
    fnv64_chunk_seed,
    fnv64_mix_i32,
    sample_biome,
    sample_surface_height,
    sample_voxel,
)

comptime CHUNK_SIZE: Int = 16
comptime CHUNK_SHIFT: Int = 4
comptime CHUNK_MASK: Int = 15
comptime CHUNK_VOXELS: Int = 4096
comptime CHUNK_BITSET_WORDS: Int = 64
comptime SWARM_SLOT_NONE: UInt32 = 0xFFFFFFFF

comptime CHUNK_FLAG_RESIDENT: UInt32 = 1
comptime CHUNK_FLAG_SURFACE_DIRTY: UInt32 = 2
comptime CHUNK_FLAG_MODIFIED: UInt32 = 4


@always_inline
def world_to_chunk_coord(w: Int32) -> Int32:
    """Maps world integer coordinate to chunk coordinate via arithmetic shift."""
    return w >> Int32(CHUNK_SHIFT)


@always_inline
def world_to_local_coord(w: Int32) -> Int:
    """Maps world integer coordinate to local [0, 15] coordinate."""
    return Int(w & Int32(CHUNK_MASK))


@always_inline
def voxel_index(lx: Int, ly: Int, lz: Int) -> Int:
    """Computes YXZ linear chunk index for cache-friendly horizontal slices."""
    return (ly << 8) | (lz << 4) | lx


@always_inline
def _pos_mod(v: Int32, m: Int) -> Int:
    var mi = Int32(m)
    var r = v % mi
    return Int(r + mi if r < 0 else r)


@fieldwise_init
struct ChunkHeader64(Copyable, Movable, TrivialRegisterPassable):
    """Exact 64-byte cache-aligned chunk header."""

    var cx: Int32
    var cy: Int32
    var cz: Int32
    var generation: UInt32
    var solid_count: UInt16
    var surface_count: UInt16
    var flags: UInt32
    var neighbor_mask: UInt32
    var solid_edits: UInt32  # Voxels placed or broken since the chunk was generated
    var state_digest: UInt64
    var world_seed_low: UInt64
    var reserved0: UInt64
    var reserved1: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


def verify_chunk_layouts():
    comptime assert size_of[ChunkHeader64]() == 64, "ChunkHeader64 must be exactly 64 bytes"


struct ChunkPool(Copyable, Movable):
    """Pre-allocated toroidal 16x16x16 SoA chunk ring with zero per-frame allocations."""

    var ring_x: Int
    var ring_y: Int
    var ring_z: Int
    var capacity: Int
    var headers: List[ChunkHeader64]
    var color_argb: List[UInt32]
    var hardness_mask: List[UInt8]
    var base_hardness: List[UInt8]
    var solid_bitset: List[UInt64]
    var surface_bitset: List[UInt64]
    var swarm_slot_map: List[UInt32]

    def __init__(out self, ring_x: Int = 9, ring_y: Int = 4, ring_z: Int = 9):
        var rx = ring_x if ring_x > 0 else 1
        var ry = ring_y if ring_y > 0 else 1
        var rz = ring_z if ring_z > 0 else 1
        var cap = rx * ry * rz
        self.ring_x = rx
        self.ring_y = ry
        self.ring_z = rz
        self.capacity = cap
        self.headers = List[ChunkHeader64](length=cap, fill=ChunkHeader64.empty())
        self.color_argb = List[UInt32](length=cap * CHUNK_VOXELS, fill=0)
        self.hardness_mask = List[UInt8](length=cap * CHUNK_VOXELS, fill=VOXEL_HARDNESS_SHATTERED)
        self.base_hardness = List[UInt8](length=cap * CHUNK_VOXELS, fill=VOXEL_HARDNESS_SHATTERED)
        self.solid_bitset = List[UInt64](length=cap * CHUNK_BITSET_WORDS, fill=0)
        self.surface_bitset = List[UInt64](length=cap * CHUNK_BITSET_WORDS, fill=0)
        self.swarm_slot_map = List[UInt32](length=cap * CHUNK_VOXELS, fill=SWARM_SLOT_NONE)

    @always_inline
    def toroidal_slot(self, cx: Int32, cy: Int32, cz: Int32) -> Int:
        var ix = _pos_mod(cx, self.ring_x)
        var iy = _pos_mod(cy, self.ring_y)
        var iz = _pos_mod(cz, self.ring_z)
        return (iy * self.ring_z + iz) * self.ring_x + ix

    @always_inline
    def is_slot_resident(self, slot: Int) -> Bool:
        return (self.headers[slot].flags & CHUNK_FLAG_RESIDENT) != 0

    def find_resident_slot(self, cx: Int32, cy: Int32, cz: Int32) -> Int:
        if cy < 0 or cy >= Int32(self.ring_y):
            return -1
        var slot = self.toroidal_slot(cx, cy, cz)
        var hdr = self.headers[slot]
        if (hdr.flags & CHUNK_FLAG_RESIDENT) == 0:
            return -1
        if hdr.cx == cx and hdr.cy == cy and hdr.cz == cz:
            return slot
        return -1

    @always_inline
    def is_solid_local(self, slot: Int, idx: Int) -> Bool:
        var word_off = slot * CHUNK_BITSET_WORDS + (idx >> 6)
        return ((self.solid_bitset[word_off] >> UInt64(idx & 63)) & 1) != 0

    @always_inline
    def set_solid_local(mut self, slot: Int, idx: Int, solid: Bool):
        var word_off = slot * CHUNK_BITSET_WORDS + (idx >> 6)
        var bit = UInt64(1) << UInt64(idx & 63)
        if solid:
            self.solid_bitset[word_off] |= bit
        else:
            self.solid_bitset[word_off] &= ~bit

    @always_inline
    def is_surface_local(self, slot: Int, idx: Int) -> Bool:
        var word_off = slot * CHUNK_BITSET_WORDS + (idx >> 6)
        return ((self.surface_bitset[word_off] >> UInt64(idx & 63)) & 1) != 0

    @always_inline
    def set_surface_local(mut self, slot: Int, idx: Int, exposed: Bool):
        var word_off = slot * CHUNK_BITSET_WORDS + (idx >> 6)
        var bit = UInt64(1) << UInt64(idx & 63)
        if exposed:
            self.surface_bitset[word_off] |= bit
        else:
            self.surface_bitset[word_off] &= ~bit

    def is_solid_world(self, wx: Int32, wy: Int32, wz: Int32) -> Bool:
        """O(1) world solidity query. Treats y < 0 and unloaded horizontal borders as solid."""
        if wy < 0:
            return True
        if wy >= Int32(self.ring_y * CHUNK_SIZE):
            return False
        var slot = self.find_resident_slot(
            world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
        )
        if slot < 0:
            return True
        var idx = voxel_index(
            world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz)
        )
        return self.is_solid_local(slot, idx)

    def recompute_chunk_digest(mut self, slot: Int) -> UInt64:
        """Computes deterministic FNV-64 digest over chunk identity, bitset, and hardness."""
        var hdr = self.headers[slot]
        var h = fnv64_mix_i32(FNV64_OFFSET_BASIS, hdr.cx)
        h = fnv64_mix_i32(h, hdr.cy)
        h = fnv64_mix_i32(h, hdr.cz)
        h = fnv64_mix_i32(h, Int32(hdr.solid_count))
        var bbase = slot * CHUNK_BITSET_WORDS
        for w in range(CHUNK_BITSET_WORDS):
            h = replay_fnv64_mix_u64(h, self.solid_bitset[bbase + w])
        var vbase = slot * CHUNK_VOXELS
        for i in range(CHUNK_VOXELS):
            h = replay_fnv64_mix_u8(h, self.hardness_mask[vbase + i])
        self.headers[slot].state_digest = h
        return h

    def generate_chunk_at_slot(
        mut self, slot: Int, cx: Int32, cy: Int32, cz: Int32, world_seed: UInt64
    ):
        """Deterministically fills all 4,096 cells for chunk (cx, cy, cz) at ring slot."""
        var vbase = slot * CHUNK_VOXELS
        var bbase = slot * CHUNK_BITSET_WORDS
        for w in range(CHUNK_BITSET_WORDS):
            self.solid_bitset[bbase + w] = 0
            self.surface_bitset[bbase + w] = 0

        var wx0 = cx << Int32(CHUNK_SHIFT)
        var wy0 = cy << Int32(CHUNK_SHIFT)
        var wz0 = cz << Int32(CHUNK_SHIFT)
        var solid_cnt: UInt16 = 0

        for lz in range(CHUNK_SIZE):
            var wz = wz0 + Int32(lz)
            for lx in range(CHUNK_SIZE):
                var wx = wx0 + Int32(lx)
                var biome = sample_biome(world_seed, wx, wz)
                var surf_h = sample_surface_height(world_seed, wx, wz)
                for ly in range(CHUNK_SIZE):
                    var wy = wy0 + Int32(ly)
                    var idx = voxel_index(lx, ly, lz)
                    var voff = vbase + idx
                    var sample = sample_voxel(world_seed, wx, wy, wz, surf_h, biome)
                    var argb = sample[0]
                    var hard = sample[1]
                    self.color_argb[voff] = argb
                    self.hardness_mask[voff] = hard
                    self.base_hardness[voff] = hard
                    self.swarm_slot_map[voff] = SWARM_SLOT_NONE
                    if argb != VOXEL_AIR_ARGB:
                        self.set_solid_local(slot, idx, True)
                        solid_cnt += 1

        var prev_gen = self.headers[slot].generation
        var cseed = fnv64_chunk_seed(world_seed, cx, cy, cz)
        self.headers[slot] = ChunkHeader64(
            cx,
            cy,
            cz,
            prev_gen + 1,
            solid_cnt,
            0,
            CHUNK_FLAG_RESIDENT | CHUNK_FLAG_SURFACE_DIRTY,
            0,
            0,
            0,
            cseed,
            0,
            0,
        )
        _ = self.recompute_chunk_digest(slot)

    def set_voxel_world(
        mut self, wx: Int32, wy: Int32, wz: Int32, argb: UInt32, hardness: UInt8
    ) -> Bool:
        """Places a solid voxel at (wx, wy, wz) if the chunk is resident and argb is non-zero."""
        if argb == VOXEL_AIR_ARGB:
            return False
        var slot = self.find_resident_slot(
            world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
        )
        if slot < 0:
            return False
        var idx = voxel_index(
            world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz)
        )
        var voff = slot * CHUNK_VOXELS + idx
        var was_solid = self.is_solid_local(slot, idx)
        self.color_argb[voff] = argb
        self.hardness_mask[voff] = hardness
        self.base_hardness[voff] = hardness
        self.set_solid_local(slot, idx, True)
        if not was_solid:
            self.headers[slot].solid_count += 1
            self.headers[slot].solid_edits += 1
        self.headers[slot].flags |= CHUNK_FLAG_MODIFIED
        _ = self.recompute_chunk_digest(slot)
        return True

    def clear_voxel_world(mut self, wx: Int32, wy: Int32, wz: Int32) -> Bool:
        """Clears a destructible solid voxel at (wx, wy, wz). Refuses bedrock (hardness == 0)."""
        var slot = self.find_resident_slot(
            world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
        )
        if slot < 0:
            return False
        var idx = voxel_index(
            world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz)
        )
        if not self.is_solid_local(slot, idx):
            return False
        var voff = slot * CHUNK_VOXELS + idx
        if self.hardness_mask[voff] == VOXEL_HARDNESS_BEDROCK:
            return False
        self.color_argb[voff] = VOXEL_AIR_ARGB
        self.hardness_mask[voff] = VOXEL_HARDNESS_SHATTERED
        self.base_hardness[voff] = VOXEL_HARDNESS_SHATTERED
        self.set_solid_local(slot, idx, False)
        self.headers[slot].solid_count -= 1
        self.headers[slot].solid_edits += 1
        self.headers[slot].flags |= CHUNK_FLAG_MODIFIED
        _ = self.recompute_chunk_digest(slot)
        return True

    def damage_voxel_world(
        mut self, wx: Int32, wy: Int32, wz: Int32, energy: Float32
    ) -> UInt8:
        """Applies resistance-scaled damage energy, returning the new hardness_mask (0 = immune/air)."""
        if energy <= Float32(0.0):
            return 0
        var slot = self.find_resident_slot(
            world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
        )
        if slot < 0:
            return 0
        var idx = voxel_index(
            world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz)
        )
        if not self.is_solid_local(slot, idx):
            return 0
        var voff = slot * CHUNK_VOXELS + idx
        var cur = self.hardness_mask[voff]
        if cur == VOXEL_HARDNESS_BEDROCK:
            return 0
        var base = self.base_hardness[voff]
        var toughness = Float32(1.0) + Float32(3.0) * (Float32(1.0) - Float32(base) / Float32(255.0))
        var raw_delta = Int(energy / toughness + Float32(0.5))
        var step_delta = raw_delta if raw_delta > 1 else 1
        var next_val = Int(cur) + step_delta
        if next_val > 255:
            next_val = 255
        var result = UInt8(next_val)
        self.hardness_mask[voff] = result
        self.headers[slot].flags |= CHUNK_FLAG_MODIFIED
        _ = self.recompute_chunk_digest(slot)
        return result
