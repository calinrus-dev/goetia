"""Goetia fixed-step world streamer and Malphas Workbench/Player tick entrypoint."""

from std.benchmark import keep
from abi.host import RESOURCE_HOST_SWARM_HASH
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.replay import REPLAY_FNV64_OFFSET, ReplayTickEvent, replay_fnv64_mix_u64
from ecs.scene_refs import ROLE_MOVE, ROLE_SPIN, ecs_has_role_binding, ecs_resolve_role
from ecs.slab import (
    COL_YAW,
    DIRTY_CH_EDITOR,
    DIRTY_CH_RENDER,
    DIRTY_CH_XFORM,
    slab_col_f32,
    slab_mark_row_epoch,
)
from ecs.world import (
    EcsWorld, ecs_get_pos_checked, ecs_get_resource, ecs_is_alive,
    ecs_register_resource, ecs_set_local_pos, ecs_set_resource,
)
from input import InputActionMap
from math.vec import Vec3f
from .chunk_pool import CHUNK_FLAG_RESIDENT, ChunkPool, world_to_chunk_coord
from .destruction import DestructionSystem
from .hud_overlay import HudSnapshot, build_hud_snapshot
from .player import (
    PLAYER_HEIGHT,
    PLAYER_RADIUS,
    PlayerController,
    PlayerInput,
)
from .raycast_dda import can_place_voxel_at
from .voxel_swarm import VoxelSwarmSync

comptime DEFAULT_WORLD_SEED: UInt64 = 0x60E71A_0001
comptime DEFAULT_PLACE_ARGB: UInt32 = 0x10787E84
comptime DEFAULT_PLACE_HARDNESS: UInt8 = 128
comptime LEGACY_FOCUS_BLOCK: UInt64 = 2
comptime LEGACY_PLAYER_NODE: UInt64 = 3
comptime RESOURCE_GOETIA_SWARM_READY: UInt64 = 0x60E71A_5741524D

comptime REPLAY_ACT_SPRINT: UInt32 = 1
comptime REPLAY_ACT_JUMP: UInt32 = 2
comptime REPLAY_ACT_TOGGLE_CAM: UInt32 = 4
comptime REPLAY_BTN_MINE: UInt32 = 1
comptime REPLAY_BTN_PLACE: UInt32 = 2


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


def input_to_replay_event(tick: UInt32, inp: PlayerInput) -> ReplayTickEvent:
    """Packs a PlayerInput into Malphas's canonical 32-byte ReplayTickEvent."""
    var act: UInt32 = 0
    if inp.sprint:
        act |= REPLAY_ACT_SPRINT
    if inp.jump_pressed:
        act |= REPLAY_ACT_JUMP
    if inp.toggle_camera:
        act |= REPLAY_ACT_TOGGLE_CAM
    var btn: UInt32 = 0
    if inp.primary_mine:
        btn |= REPLAY_BTN_MINE
    if inp.secondary_place:
        btn |= REPLAY_BTN_PLACE
    return ReplayTickEvent(tick, act, inp.move_x, inp.move_z, inp.look_dx, inp.look_dy, btn, 0)


def replay_event_to_input(ev: ReplayTickEvent) -> PlayerInput:
    """Unpacks a 32-byte ReplayTickEvent back into a deterministic PlayerInput."""
    return PlayerInput(
        ev.axis_x,
        ev.axis_y,
        ev.pointer_x,
        ev.pointer_y,
        (ev.action_mask & REPLAY_ACT_SPRINT) != 0,
        (ev.action_mask & REPLAY_ACT_JUMP) != 0,
        (ev.action_mask & REPLAY_ACT_TOGGLE_CAM) != 0,
        (ev.buttons & REPLAY_BTN_MINE) != 0,
        (ev.buttons & REPLAY_BTN_PLACE) != 0,
    )


struct GoetiaSession(Copyable, Movable):
    """Unified deterministic M1-M4 gameplay session (world, player, destruction, HUD)."""

    var world: GoetiaWorld
    var player: PlayerController
    var destruction: DestructionSystem
    var hud: HudSnapshot
    var place_argb: UInt32
    var place_hardness: UInt8

    def __init__(
        out self,
        world_seed: UInt64 = DEFAULT_WORLD_SEED,
        ring_x: Int = 3,
        ring_y: Int = 4,
        ring_z: Int = 3,
        swarm_capacity: Int = 65536,
    ):
        self.world = GoetiaWorld(world_seed, ring_x, ring_y, ring_z, swarm_capacity, 8)
        self.player = PlayerController(
            Vec3f(0.5, 32.0, 0.5), Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, False, 0, 0, 0
        )
        self.destruction = DestructionSystem()
        self.hud = HudSnapshot.empty()
        self.place_argb = DEFAULT_PLACE_ARGB
        self.place_hardness = DEFAULT_PLACE_HARDNESS

    def init_runtime(mut self):
        """Initializes physics arena, streams initial chunk ring, and spawns player on surface."""
        self.destruction.init_physics()
        for _ in range(self.world.pool.capacity):
            if self.world.stream_step(0.0, 24.0, 0.0) == 0:
                break
        self.player = PlayerController.spawn_on_surface(self.world.pool, 0, 0)
        var aim = self.player.aim_raycast(self.world.pool)
        self.hud = build_hud_snapshot(
            self.world.pool,
            aim,
            self.player.camera_mode,
            self.world.swarm.active_count,
            self.destruction.active_debris,
        )

    def step_fixed(mut self, inp: PlayerInput, dt: Float32 = Float32(1.0 / 60.0)):
        """Advances the complete game simulation by one deterministic fixed tick."""
        self.destruction.audio_queue.clear()
        _ = self.world.stream_step(self.player.pos.x, self.player.pos.y, self.player.pos.z)
        self.player.step(self.world.pool, inp, dt)
        var aim = self.player.aim_raycast(self.world.pool)
        if inp.primary_mine and aim.hit:
            _ = self.destruction.apply_mining_strike(
                self.world.pool, self.world.swarm, aim, Float32(45.0), self.world.tick_count
            )
            aim = self.player.aim_raycast(self.world.pool)
        if inp.secondary_place and aim.hit:
            var px = aim.wx + aim.nx
            var py = aim.wy + aim.ny
            var pz = aim.wz + aim.nz
            if can_place_voxel_at(
                self.world.pool, px, py, pz, self.player.pos, PLAYER_RADIUS, PLAYER_HEIGHT
            ):
                if self.world.pool.set_voxel_world(
                    px, py, pz, self.place_argb, self.place_hardness
                ):
                    _ = self.world.swarm.sync_voxel_placed(self.world.pool, px, py, pz)
                    aim = self.player.aim_raycast(self.world.pool)
        self.destruction.step_debris(dt)
        self.hud = build_hud_snapshot(
            self.world.pool,
            aim,
            self.player.camera_mode,
            self.world.swarm.active_count,
            self.destruction.active_debris,
        )

    def sync_gpu_swarm(mut self, world: EcsWorld) -> Int32:
        """Uploads initial voxel pool or dirty slot span to MalphasSwarmTable when live."""
        return self.world.swarm.sync_to_host_swarm(find_host_swarm_table(world))

    def combined_state_hash(self) -> UInt64:
        """Deterministic FNV-64 digest across world chunks, player state, and active debris."""
        var h = self.world.world_state_hash()
        h = self.player.mix_state_hash(h)
        return self.destruction.mix_state_hash(h)


def _find_resource_id(world: EcsWorld, type_hash: UInt64) -> Int:
    var slots = world.resources()
    for i in range(Int(world.resource_count)):
        var slot = slots[unsafe_offset=i]
        if slot.active != 0 and slot.type_hash == type_hash:
            return i
    return -1


def find_host_swarm_table(world: EcsWorld) -> UInt64:
    """Reads the generic MalphasSwarmTable pointer bound by sim_runtime (0 if headless)."""
    var rid = _find_resource_id(world, RESOURCE_HOST_SWARM_HASH)
    if rid < 0:
        return 0
    var addr = ecs_get_resource(world, rid)
    if addr == 0:
        return 0
    return Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(addr))[]


def _ensure_live_swarm_uploaded(mut world: EcsWorld):
    var swarm_ptr = find_host_swarm_table(world)
    if swarm_ptr == 0:
        return
    var ready_id = _find_resource_id(world, RESOURCE_GOETIA_SWARM_READY)
    if ready_id >= 0:
        var raddr = ecs_get_resource(world, ready_id)
        if raddr != 0 and Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(raddr))[] != 0:
            return
    var preview = GoetiaWorld(DEFAULT_WORLD_SEED, 2, 4, 2, 16384, 16)
    _ = preview.stream_step(0.0, 24.0, 0.0)
    var rc = preview.swarm.sync_to_host_swarm(swarm_ptr)
    if rc >= 0:
        if ready_id < 0:
            ready_id = ecs_register_resource(world, RESOURCE_GOETIA_SWARM_READY, 8, 8)
        if ready_id >= 0:
            var one: UInt64 = 1
            _ = ecs_set_resource(world, ready_id, UInt64(Int(Pointer(to=one))), 8)
            keep(one)


def _resolve_role_or_legacy(world: EcsWorld, role: UInt64, fallback: UInt64) -> UInt64:
    if ecs_has_role_binding(world, role):
        return ecs_resolve_role(world, role)
    return fallback if ecs_is_alive(world, fallback) else INVALID_ENTITY


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    """Fixed-step project entrypoint for Malphas Workbench Play and standalone Player."""
    if dt <= Float32(0.0):
        return
    _ensure_live_swarm_uploaded(world)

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
