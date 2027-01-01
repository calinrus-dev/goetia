"""6-neighbor surface extraction & O(1) GPU Swarm external-voxel sync."""

from std.collections import List
from std.memory import OpaquePointer
from std.sys import size_of
from abi.host import SWARM_MODE_EXTERNAL_VOXEL, SwarmTable
from .chunk_pool import (
    CHUNK_BITSET_WORDS,
    CHUNK_FLAG_SURFACE_DIRTY,
    CHUNK_SHIFT,
    CHUNK_SIZE,
    CHUNK_VOXELS,
    SWARM_SLOT_NONE,
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)

# Exact ABI flag polarity from Malphas pal/malphas_abi.h (0 = visible, 1 = hidden, 2 = emissive).
comptime VOXEL_FLAG_VISIBLE: UInt32 = 0
comptime VOXEL_FLAG_HIDDEN: UInt32 = 1
comptime VOXEL_FLAG_EMISSIVE: UInt32 = 2
comptime MALPHAS_SWARM_MAX_VOXELS: Int = 1044480
comptime MAX_DIRTY_SPANS: Int = 32


@fieldwise_init
struct VoxelInstance32(Copyable, Movable, TrivialRegisterPassable):
    """Exact 32-byte POD mirror of MalphasVoxelInstance32."""

    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32
    var scale: Float32
    var color_argb: UInt32
    var damage_u8_packed: UInt32
    var mesh_id: UInt32
    var flags: UInt32

    @staticmethod
    @always_inline
    def hidden() -> Self:
        return Self(0.0, 0.0, 0.0, 0.0, 0, 0, 0, VOXEL_FLAG_HIDDEN)


@fieldwise_init
struct DirtySpan(Copyable, Movable, TrivialRegisterPassable):
    """Inclusive range of Swarm slots that the host has not received."""

    var first: UInt32
    var last: UInt32


def verify_swarm_layouts():
    comptime assert size_of[VoxelInstance32]() == 32, "VoxelInstance32 must be exactly 32 bytes"


@always_inline
def _is_exposed(pool: ChunkPool, wx: Int32, wy: Int32, wz: Int32) -> Bool:
    if not pool.is_solid_world(wx + 1, wy, wz):
        return True
    if not pool.is_solid_world(wx - 1, wy, wz):
        return True
    if not pool.is_solid_world(wx, wy + 1, wz):
        return True
    if not pool.is_solid_world(wx, wy - 1, wz):
        return True
    if not pool.is_solid_world(wx, wy, wz + 1):
        return True
    if not pool.is_solid_world(wx, wy, wz - 1):
        return True
    return False


@always_inline
def _make_instance(
    pool: ChunkPool, chunk_slot: Int, idx: Int, wx: Int32, wy: Int32, wz: Int32
) -> VoxelInstance32:
    var voff = chunk_slot * CHUNK_VOXELS + idx
    var mask = UInt32(pool.hardness_mask[voff])
    var base = UInt32(pool.base_hardness[voff])
    return VoxelInstance32(
        Float32(wx) + Float32(0.5),
        Float32(wy) + Float32(0.5),
        Float32(wz) + Float32(0.5),
        Float32(1.0),
        pool.color_argb[voff],
        mask | (base << 8),
        0,
        VOXEL_FLAG_VISIBLE,
    )


struct VoxelSwarmSync(Copyable, Movable):
    """Fixed-capacity GPU Swarm slot free-list, instance mirror, and dirty-span tracker."""

    var capacity: Int
    var instances: List[VoxelInstance32]
    var free_stack: List[UInt32]
    var free_top: Int
    var active_count: Int
    var dirty_writes: Int
    var dirty_spans: List[DirtySpan]
    var span_count: Int
    var host_configured: Bool

    def __init__(out self, capacity: Int = 65536):
        var cap = capacity if capacity > 0 else 1
        if cap > MALPHAS_SWARM_MAX_VOXELS:
            cap = MALPHAS_SWARM_MAX_VOXELS
        self.capacity = cap
        self.instances = List[VoxelInstance32](length=cap, fill=VoxelInstance32.hidden())
        self.free_stack = List[UInt32](length=cap, fill=0)
        for i in range(cap):
            self.free_stack[i] = UInt32(cap - 1 - i)
        self.free_top = cap
        self.active_count = 0
        self.dirty_writes = 0
        # The spare entry holds a new span until the closest pair is merged.
        self.dirty_spans = List[DirtySpan](length=MAX_DIRTY_SPANS + 1, fill=DirtySpan(0, 0))
        self.span_count = 0
        self.host_configured = False

    def _remove_span(mut self, at: Int):
        self.span_count -= 1
        for k in range(at, self.span_count):
            self.dirty_spans[k] = self.dirty_spans[k + 1]

    def _merge_closest_spans(mut self):
        var best = 0
        var best_gap = UInt32.max
        for k in range(self.span_count - 1):
            var gap = self.dirty_spans[k + 1].first - self.dirty_spans[k].last
            if gap < best_gap:
                best = k
                best_gap = gap
        self.dirty_spans[best].last = self.dirty_spans[best + 1].last
        self._remove_span(best + 1)

    def _mark_dirty(mut self, slot: UInt32):
        """Adds a slot to the sorted spans, which never overlap or touch each other."""
        self.dirty_writes += 1
        var at = self.span_count
        while at > 0 and self.dirty_spans[at - 1].first > slot:
            at -= 1
        var meets_next = at < self.span_count and self.dirty_spans[at].first == slot + 1
        if at > 0 and slot <= self.dirty_spans[at - 1].last + 1:
            if meets_next:
                self.dirty_spans[at - 1].last = self.dirty_spans[at].last
                self._remove_span(at)
            elif slot > self.dirty_spans[at - 1].last:
                self.dirty_spans[at - 1].last = slot
            return
        if meets_next:
            self.dirty_spans[at].first = slot
            return
        for k in range(self.span_count, at, -1):
            self.dirty_spans[k] = self.dirty_spans[k - 1]
        self.dirty_spans[at] = DirtySpan(slot, slot)
        self.span_count += 1
        if self.span_count > MAX_DIRTY_SPANS:
            self._merge_closest_spans()

    def _clear_dirty(mut self):
        self.dirty_writes = 0
        self.span_count = 0

    @always_inline
    def write_slot(mut self, slot: UInt32, inst: VoxelInstance32):
        self.instances[Int(slot)] = inst
        self._mark_dirty(slot)

    def alloc_slot(mut self) -> UInt32:
        if self.free_top <= 0:
            return SWARM_SLOT_NONE
        self.free_top -= 1
        self.active_count += 1
        return self.free_stack[self.free_top]

    def free_slot(mut self, slot: UInt32):
        if slot == SWARM_SLOT_NONE or Int(slot) >= self.capacity:
            return
        self.instances[Int(slot)] = VoxelInstance32.hidden()
        self._mark_dirty(slot)
        self.free_stack[self.free_top] = slot
        self.free_top += 1
        self.active_count -= 1

    def flush_dirty_range(mut self) -> Tuple[UInt32, UInt32, Int]:
        """Returns (first_slot, slot_count, dirty_writes) from the first to the last dirty slot and resets tracking."""
        if self.span_count == 0:
            return (0, 0, 0)
        var first = self.dirty_spans[0].first
        var count = self.dirty_spans[self.span_count - 1].last - first + 1
        var writes = self.dirty_writes
        self._clear_dirty()
        return (first, count, writes)

    def sync_to_host_swarm(mut self, swarm_table_ptr: UInt64) -> Int32:
        """Uploads the full pool on first configure (returns 1), then each dirty span (returns the slots sent).

        A host error is returned as is and keeps every span dirty, so the next call sends them all again.
        """
        if swarm_table_ptr == 0:
            return 0
        var tbl = Pointer[SwarmTable, ImmAnyOrigin](unsafe_from_address=Int(swarm_table_ptr))[]
        if not self.host_configured:
            var cfg_rc = tbl.configure(tbl.ctx, UInt32(self.capacity), SWARM_MODE_EXTERNAL_VOXEL)
            if cfg_rc != 0:
                return cfg_rc
            var base_ptr = OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(self.instances.unsafe_ptr()))
            var init_rc = tbl.write_voxels(tbl.ctx, 0, base_ptr, UInt32(self.capacity))
            if init_rc != 0:
                return init_rc
            self.host_configured = True
            self._clear_dirty()
            return 1
        var sent: UInt32 = 0
        for k in range(self.span_count):
            var span = self.dirty_spans[k]
            var count = span.last - span.first + 1
            var span_addr = Int(self.instances.unsafe_ptr()) + Int(span.first) * size_of[VoxelInstance32]()
            var span_ptr = OpaquePointer[ImmAnyOrigin](unsafe_from_address=span_addr)
            var rc = tbl.write_voxels(tbl.ctx, span.first, span_ptr, count)
            if rc != 0:
                return rc
            sent += count
        self._clear_dirty()
        return Int32(sent)

    def _sync_single_cell(
        mut self, mut pool: ChunkPool, chunk_slot: Int, idx: Int, wx: Int32, wy: Int32, wz: Int32
    ) -> Int:
        var voff = chunk_slot * CHUNK_VOXELS + idx
        var exposed = pool.is_solid_local(chunk_slot, idx) and _is_exposed(pool, wx, wy, wz)
        var was_surface = pool.is_surface_local(chunk_slot, idx)
        if exposed and not was_surface:
            var s = self.alloc_slot()
            if s == SWARM_SLOT_NONE:
                return 0
            pool.swarm_slot_map[voff] = s
            pool.set_surface_local(chunk_slot, idx, True)
            pool.headers[chunk_slot].surface_count += 1
            self.write_slot(s, _make_instance(pool, chunk_slot, idx, wx, wy, wz))
            return 1
        if not exposed and was_surface:
            var old_s = pool.swarm_slot_map[voff]
            pool.swarm_slot_map[voff] = SWARM_SLOT_NONE
            pool.set_surface_local(chunk_slot, idx, False)
            pool.headers[chunk_slot].surface_count -= 1
            self.free_slot(old_s)
            return 1
        return 0

    def extract_chunk_surface(mut self, mut pool: ChunkPool, chunk_slot: Int) -> Int:
        """Scans solid_bitset words, skipping empty words, and allocates slots for exposed voxels."""
        var hdr = pool.headers[chunk_slot]
        var wx0 = hdr.cx << Int32(CHUNK_SHIFT)
        var wy0 = hdr.cy << Int32(CHUNK_SHIFT)
        var wz0 = hdr.cz << Int32(CHUNK_SHIFT)
        var bbase = chunk_slot * CHUNK_BITSET_WORDS
        var writes = 0

        for w in range(CHUNK_BITSET_WORDS):
            var word = pool.solid_bitset[bbase + w]
            if word == 0:
                continue
            var base_idx = w << 6
            for b in range(64):
                if ((word >> UInt64(b)) & 1) == 0:
                    continue
                var idx = base_idx + b
                var lx = idx & 15
                var lz = (idx >> 4) & 15
                var ly = idx >> 8
                writes += self._sync_single_cell(
                    pool, chunk_slot, idx, wx0 + Int32(lx), wy0 + Int32(ly), wz0 + Int32(lz)
                )

        pool.headers[chunk_slot].flags &= ~CHUNK_FLAG_SURFACE_DIRTY
        return writes

    def evict_chunk_surface(mut self, mut pool: ChunkPool, chunk_slot: Int) -> Int:
        """Releases all Swarm slots held by a resident chunk back to the free-list."""
        var bbase = chunk_slot * CHUNK_BITSET_WORDS
        var vbase = chunk_slot * CHUNK_VOXELS
        var freed = 0

        for w in range(CHUNK_BITSET_WORDS):
            var word = pool.surface_bitset[bbase + w]
            if word == 0:
                continue
            var base_idx = w << 6
            for b in range(64):
                if ((word >> UInt64(b)) & 1) == 0:
                    continue
                var idx = base_idx + b
                var old_s = pool.swarm_slot_map[vbase + idx]
                if old_s != SWARM_SLOT_NONE:
                    self.free_slot(old_s)
                    pool.swarm_slot_map[vbase + idx] = SWARM_SLOT_NONE
                    freed += 1
            pool.surface_bitset[bbase + w] = 0

        pool.headers[chunk_slot].surface_count = 0
        return freed

    def _reconcile_face(
        mut self, mut pool: ChunkPool, nslot: Int, axis: Int, fixed: Int
    ) -> Int:
        var nhdr = pool.headers[nslot]
        var wx0 = nhdr.cx << Int32(CHUNK_SHIFT)
        var wy0 = nhdr.cy << Int32(CHUNK_SHIFT)
        var wz0 = nhdr.cz << Int32(CHUNK_SHIFT)
        var writes = 0
        for u in range(CHUNK_SIZE):
            for v in range(CHUNK_SIZE):
                var lx = fixed if axis == 0 else u
                var ly = fixed if axis == 1 else (u if axis == 0 else v)
                var lz = fixed if axis == 2 else v
                var idx = voxel_index(lx, ly, lz)
                writes += self._sync_single_cell(
                    pool, nslot, idx, wx0 + Int32(lx), wy0 + Int32(ly), wz0 + Int32(lz)
                )
        return writes

    def reconcile_neighbor_border(mut self, mut pool: ChunkPool, chunk_slot: Int) -> Int:
        """Updates the 1-voxel touching boundary slices of already-resident neighbor chunks."""
        var hdr = pool.headers[chunk_slot]
        var writes = 0
        var s = pool.find_resident_slot(hdr.cx + 1, hdr.cy, hdr.cz)
        if s >= 0:
            writes += self._reconcile_face(pool, s, 0, 0)
        s = pool.find_resident_slot(hdr.cx - 1, hdr.cy, hdr.cz)
        if s >= 0:
            writes += self._reconcile_face(pool, s, 0, CHUNK_SIZE - 1)
        s = pool.find_resident_slot(hdr.cx, hdr.cy + 1, hdr.cz)
        if s >= 0:
            writes += self._reconcile_face(pool, s, 1, 0)
        s = pool.find_resident_slot(hdr.cx, hdr.cy - 1, hdr.cz)
        if s >= 0:
            writes += self._reconcile_face(pool, s, 1, CHUNK_SIZE - 1)
        s = pool.find_resident_slot(hdr.cx, hdr.cy, hdr.cz + 1)
        if s >= 0:
            writes += self._reconcile_face(pool, s, 2, 0)
        s = pool.find_resident_slot(hdr.cx, hdr.cy, hdr.cz - 1)
        if s >= 0:
            writes += self._reconcile_face(pool, s, 2, CHUNK_SIZE - 1)
        return writes

    def _sync_world_cell(mut self, mut pool: ChunkPool, wx: Int32, wy: Int32, wz: Int32) -> Int:
        var slot = pool.find_resident_slot(
            world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
        )
        if slot < 0:
            return 0
        var idx = voxel_index(
            world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz)
        )
        return self._sync_single_cell(pool, slot, idx, wx, wy, wz)

    def sync_voxel_damaged(mut self, mut pool: ChunkPool, wx: Int32, wy: Int32, wz: Int32) -> Int:
        """Updates one exposed voxel's damage mask in place (<= 1 Swarm write)."""
        var slot = pool.find_resident_slot(
            world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
        )
        if slot < 0:
            return 0
        var idx = voxel_index(
            world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz)
        )
        var s = pool.swarm_slot_map[slot * CHUNK_VOXELS + idx]
        if s == SWARM_SLOT_NONE:
            return 0
        self.write_slot(s, _make_instance(pool, slot, idx, wx, wy, wz))
        return 1

    def sync_voxel_broken(mut self, mut pool: ChunkPool, wx: Int32, wy: Int32, wz: Int32) -> Int:
        """Frees broken voxel slot and reveals up to 6 solid neighbors (<= 7 Swarm writes)."""
        var writes = self._sync_world_cell(pool, wx, wy, wz)
        writes += self._sync_world_cell(pool, wx + 1, wy, wz)
        writes += self._sync_world_cell(pool, wx - 1, wy, wz)
        writes += self._sync_world_cell(pool, wx, wy + 1, wz)
        writes += self._sync_world_cell(pool, wx, wy - 1, wz)
        writes += self._sync_world_cell(pool, wx, wy, wz + 1)
        writes += self._sync_world_cell(pool, wx, wy, wz - 1)
        return writes

    def sync_voxel_placed(mut self, mut pool: ChunkPool, wx: Int32, wy: Int32, wz: Int32) -> Int:
        """Allocates slot for placed voxel and hides newly occluded neighbors (<= 7 Swarm writes)."""
        var writes = self._sync_world_cell(pool, wx, wy, wz)
        writes += self._sync_world_cell(pool, wx + 1, wy, wz)
        writes += self._sync_world_cell(pool, wx - 1, wy, wz)
        writes += self._sync_world_cell(pool, wx, wy + 1, wz)
        writes += self._sync_world_cell(pool, wx, wy - 1, wz)
        writes += self._sync_world_cell(pool, wx, wy, wz + 1)
        writes += self._sync_world_cell(pool, wx, wy, wz - 1)
        return writes
