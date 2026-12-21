"""Goetia fixed-step world streamer and Malphas Workbench/Player tick entrypoint."""

from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.replay import REPLAY_FNV64_OFFSET, replay_fnv64_mix_u64
from ecs.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_has_role_binding, ecs_resolve_role
from ecs.slab import (
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_mark_row_epoch,
)
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_is_alive, ecs_set_local_pos
from input import InputActionMap
from .chunk_pool import CHUNK_FLAG_RESIDENT, ChunkPool, world_to_chunk_coord
from .voxel_swarm import VoxelSwarmSync

comptime DEFAULT_WORLD_SEED: UInt64 = 0x60E71A_0001
comptime LEGACY_FOCUS_BLOCK: UInt64 = 2
comptime LEGACY_PLAYER_NODE: UInt64 = 3


@always_inline
def _floor_i32(x: Float32) -> Int32:
    var i = Int32(x)
    return i - 1 if Float32(i) > x else i


struct GoetiaWorld(Copyable, Movable):
    """Pre-allocated M1 streaming voxel world (zero per-frame heap allocations)."""

    var world_seed: UInt64
    var pool: ChunkPool
    var swarm: VoxelSwarmSync
    var center_cx: Int32
    var center_cz: Int32
    var has_streamed: Bool
    var tick_count: UInt64
    var chunks_generated: UInt64
    var chunks_evicted: UInt64
    var max_chunks_per_tick: Int

    def __init__(
        out self,
        world_seed: UInt64 = DEFAULT_WORLD_SEED,
        ring_x: Int = 9,
        ring_y: Int = 4,
        ring_z: Int = 9,
        swarm_capacity: Int = 65536,
        max_chunks_per_tick: Int = 4,
    ):
        self.world_seed = world_seed
        self.pool = ChunkPool(ring_x, ring_y, ring_z)
        self.swarm = VoxelSwarmSync(swarm_capacity)
        self.center_cx = 0
        self.center_cz = 0
        self.has_streamed = False
        self.tick_count = 0
        self.chunks_generated = 0
        self.chunks_evicted = 0
        self.max_chunks_per_tick = max_chunks_per_tick if max_chunks_per_tick > 0 else 1

    def stream_step(
        mut self, cam_x: Float32, cam_y: Float32, cam_z: Float32
    ) -> Int:
        """Streams up to max_chunks_per_tick chunks inside the toroidal ring around camera XZ."""
        var tcx = world_to_chunk_coord(_floor_i32(cam_x))
        var tcz = world_to_chunk_coord(_floor_i32(cam_z))
        _ = cam_y
        self.center_cx = tcx
        self.center_cz = tcz
        self.has_streamed = True

        var rx_half = Int32(self.pool.ring_x // 2)
        var rz_half = Int32(self.pool.ring_z // 2)
        var built = 0

        for cy in range(self.pool.ring_y):
            var cyi = Int32(cy)
            for dz in range(self.pool.ring_z):
                var cz = tcz - rz_half + Int32(dz)
                for dx in range(self.pool.ring_x):
                    if built >= self.max_chunks_per_tick:
                        self.tick_count += 1
                        return built
                    var cx = tcx - rx_half + Int32(dx)
                    var slot = self.pool.toroidal_slot(cx, cyi, cz)
                    var hdr = self.pool.headers[slot]
                    var matches = (
                        (hdr.flags & CHUNK_FLAG_RESIDENT) != 0
                        and hdr.cx == cx
                        and hdr.cy == cyi
                        and hdr.cz == cz
                    )
                    if matches:
                        continue
                    if (hdr.flags & CHUNK_FLAG_RESIDENT) != 0:
                        _ = self.swarm.evict_chunk_surface(self.pool, slot)
                        self.chunks_evicted += 1
                    self.pool.generate_chunk_at_slot(slot, cx, cyi, cz, self.world_seed)
                    _ = self.swarm.extract_chunk_surface(self.pool, slot)
                    _ = self.swarm.reconcile_neighbor_border(self.pool, slot)
                    self.chunks_generated += 1
                    built += 1

        self.tick_count += 1
        return built

    def world_state_hash(self) -> UInt64:
        """Deterministic FNV-64 digest across world seed, counters, and resident chunks."""
        var h = replay_fnv64_mix_u64(REPLAY_FNV64_OFFSET, self.world_seed)
        h = replay_fnv64_mix_u64(h, self.tick_count)
        h = replay_fnv64_mix_u64(h, UInt64(self.swarm.active_count))
        for slot in range(self.pool.capacity):
            if self.pool.is_slot_resident(slot):
                h = replay_fnv64_mix_u64(h, self.pool.headers[slot].state_digest)
        return h


def _resolve_role_or_legacy(world: EcsWorld, role: UInt64, fallback: UInt64) -> UInt64:
    if ecs_has_role_binding(world, role):
        return ecs_resolve_role(world, role)
    return fallback if ecs_is_alive(world, fallback) else INVALID_ENTITY


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    """Fixed-step project entrypoint for Malphas Workbench Play and standalone Player."""
    if dt <= Float32(0.0):
        return

    var focus = _resolve_role_or_legacy(world, ROLE_SPIN, LEGACY_FOCUS_BLOCK)
    if focus != INVALID_ENTITY and ecs_is_alive(world, focus):
        var rec = world.entities()[unsafe_offset=Int(entity_index(focus))]
        if rec.slab_ptr != 0:
            var row = Int(rec.row_in_slab)
            var angles = slab_col_f32(rec.slab_ptr, COL_YAW)
            var yaw = angles[unsafe_offset=row] + dt * Float32(0.75)
            comptime turn = Float32(6.28318530718)
            angles[unsafe_offset=row] = yaw - turn if yaw >= turn else yaw
            slab_mark_row_epoch(
                rec.slab_ptr, row, world.change_epoch,
                DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR,
            )

    var move = keys.axis_2d(0, 1, True)
    if move[0] != Float32(0.0) or move[1] != Float32(0.0):
        var explorer = _resolve_role_or_legacy(world, ROLE_MOVE, LEGACY_PLAYER_NODE)
        if explorer != INVALID_ENTITY and ecs_is_alive(world, explorer):
            var x: Float32 = 0.0
            var y: Float32 = 0.0
            var z: Float32 = 0.0
            if ecs_get_pos_checked(world, explorer, x, y, z):
                var speed = Float32(4.0) * dt
                ecs_set_local_pos(world, explorer, x + speed * move[0], y, z - speed * move[1])
