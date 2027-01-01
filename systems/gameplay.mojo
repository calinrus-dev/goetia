"""Goetia fixed-step world streamer, the session of a running game, and the tick that Malphas calls."""

from std.hash import Hashable, Hasher
from ecs import World
from input import FNV64_OFFSET_BASIS, InputActionMap
from math.vec import Vec3f
from scene.scene_state import scene_capture_pointer, scene_set_camera
from sim_runtime import find_role, set_position, set_scale, set_yaw, sim_bind_input, sim_cues
from sim_runtime.replay import replay_fnv64_mix_u64
from .chunk_pool import CHUNK_FLAG_RESIDENT, ChunkPool, world_to_chunk_coord
from .controls import make_input_map, read_player_input
from .destruction import DebrisPool, DestructionSystem, voxel_center
from .hud_overlay import HudSnapshot, build_hud_snapshot, draw_hud
from .player import (
    CAM_MODE_THIRD_PERSON,
    PLAYER_HEIGHT,
    PLAYER_RADIUS,
    PlayerController,
    PlayerInput,
)
from .raycast_dda import can_place_voxel_at
from .spawned import despawn_spawned
from .terrain_colliders import TerrainColliders
from .voxel_swarm import VoxelSwarmSync

comptime DEFAULT_WORLD_SEED: UInt64 = 0x60E71A_0001
comptime DEFAULT_PLACE_ARGB: UInt32 = 0x10787E84
comptime DEFAULT_PLACE_HARDNESS: UInt8 = 128
comptime STRIKE_ENERGY: Float32 = 45.0
comptime HAND_TICKS: Int = 10  # Between two strikes or placements while the button is held
comptime CHUNKS_PER_TICK: Int = 2  # Crossing a chunk border brings in 12
comptime CAMERA_ARM: Float32 = 0.2  # The shortest orbit that `scene_set_camera` draws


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
        var h = replay_fnv64_mix_u64(FNV64_OFFSET_BASIS, self.world_seed)
        h = replay_fnv64_mix_u64(h, self.tick_count)
        h = replay_fnv64_mix_u64(h, UInt64(self.swarm.active_count))
        for slot in range(self.pool.capacity):
            if self.pool.is_slot_resident(slot):
                h = replay_fnv64_mix_u64(h, self.pool.headers[slot].state_digest)
        return h


struct GoetiaSession(Hashable, Movable):
    """A running game: voxels, player, debris and colliders. It is a resource of the ECS world.

    It owns heap memory, so a hot reload hides it from the new build and `tick` starts another one. Recordings and
    `play_state` compare its hash.
    """

    var world: GoetiaWorld
    var player: PlayerController
    var destruction: DestructionSystem
    var debris: DebrisPool
    var colliders: TerrainColliders
    var hud: HudSnapshot
    var hand_wait: Int  # Ticks until the next strike or placement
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
        self.world = GoetiaWorld(world_seed, ring_x, ring_y, ring_z, swarm_capacity, CHUNKS_PER_TICK)
        self.player = PlayerController(
            Vec3f(0.5, 32.0, 0.5), Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, False, 0, 0, 0
        )
        self.destruction = DestructionSystem()
        self.debris = DebrisPool()
        self.colliders = TerrainColliders(self.world.pool.capacity)
        self.hud = HudSnapshot.empty()
        self.hand_wait = 0
        self.place_argb = DEFAULT_PLACE_ARGB
        self.place_hardness = DEFAULT_PLACE_HARDNESS

    def init_runtime(mut self):
        """Streams the whole chunk ring and puts the player on the surface."""
        while self.world.stream_step(0.0, 24.0, 0.0) != 0:
            pass
        self.player = PlayerController.spawn_on_surface(self.world.pool, 0, 0)

    def _use_hands(mut self, mut ecs: World, inp: PlayerInput):
        """Mines or places at most one voxel per tick, so that one rebuilt collider is enough for it."""
        if self.hand_wait > 0:
            self.hand_wait -= 1
            return
        if not inp.primary_mine and not inp.secondary_place:
            return
        var aim = self.player.aim_raycast(self.world.pool)
        if not aim.hit:
            return
        self.hand_wait = HAND_TICKS
        if inp.primary_mine:
            var strike = self.destruction.apply_mining_strike(self.world.pool, self.world.swarm, aim, STRIKE_ENERGY)
            if strike.shattered:
                var normal = Vec3f(Float32(aim.nx), Float32(aim.ny), Float32(aim.nz))
                _ = self.debris.throw_burst(ecs, voxel_center(aim), normal, strike.argb, self.world.tick_count)
            return
        var px = aim.wx + aim.nx
        var py = aim.wy + aim.ny
        var pz = aim.wz + aim.nz
        if can_place_voxel_at(self.world.pool, px, py, pz, self.player.pos, PLAYER_RADIUS, PLAYER_HEIGHT):
            if self.world.pool.set_voxel_world(px, py, pz, self.place_argb, self.place_hardness):
                _ = self.world.swarm.sync_voxel_placed(self.world.pool, px, py, pz)

    def step_fixed(mut self, mut ecs: World, inp: PlayerInput, dt: Float32):
        """Advances the game by one tick. Physics moves the debris on its own, before the next one."""
        self.destruction.audio_queue.clear()
        _ = self.world.stream_step(self.player.pos.x, self.player.pos.y, self.player.pos.z)
        self.player.step(self.world.pool, inp, dt)
        self.debris.expire(ecs)
        self._use_hands(ecs, inp)
        self.colliders.step(ecs, self.world.pool, self.player.pos, self.debris)
        self.hud = build_hud_snapshot(
            self.world.pool,
            self.player.aim_raycast(self.world.pool),
            self.player.camera_mode,
            self.world.swarm.active_count,
            self.debris.active,
        )

    def present(mut self, mut ecs: World):
        """Gives the host what the tick changed: voxels, sounds, the body of the player, the camera and the HUD."""
        _ = self.world.swarm.sync_to_host(ecs)
        var cues = sim_cues(ecs)
        if cues:
            for i in range(self.destruction.audio_queue.count):
                var hit = self.destruction.audio_queue.items[i]
                _ = cues.value()[].strike(
                    hit.material, Vec3f(hit.pos_x, hit.pos_y, hit.pos_z), hit.velocity, hit.pitch_scale
                )

        var body = find_role(ecs, "player")
        if body:
            set_position(ecs, body.value(), self.player.pos + Vec3f(0.0, PLAYER_HEIGHT * 0.5, 0.0))
            set_yaw(ecs, body.value(), -self.player.yaw)
            # In first person the camera is inside the body, which then takes a size that no pixel shows.
            var shown = self.player.camera_mode == CAM_MODE_THIRD_PERSON
            var size = Vec3f(0.6, PLAYER_HEIGHT, 0.6) if shown else Vec3f(0.001, 0.001, 0.001)
            set_scale(ecs, body.value(), size)

        var pose = self.player.compute_camera(self.world.pool)
        var focus = pose.eye + pose.forward * CAMERA_ARM
        scene_set_camera(ecs, -self.player.yaw, -self.player.pitch, CAMERA_ARM, focus.x, focus.y, focus.z)
        draw_hud(ecs, self.hud)

    def combined_state_hash(self) -> UInt64:
        """Deterministic FNV-64 digest across world chunks, player state, and active debris."""
        var h = self.player.mix_state_hash(self.world.world_state_hash())
        h = replay_fnv64_mix_u64(h, self.destruction.total_shattered)
        h = replay_fnv64_mix_u64(h, UInt64(self.hand_wait))
        return self.debris.mix_state_hash(h)

    def __hash__(self, mut hasher: Some[Hasher]):
        self.combined_state_hash().__hash__(hasher)


def _start_session(mut world: World) -> GoetiaSession:
    despawn_spawned(world)
    _ = sim_bind_input(world, make_input_map())
    scene_capture_pointer(world, True)
    var session = GoetiaSession()
    session.init_runtime()
    _ = session.world.swarm.configure_host(world)  # Without a GPU the game still runs.
    return session^


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    """Runs one fixed step in Workbench Play and in the Player."""
    if dt <= Float32(0.0):
        return
    var kept = world.take_resource[GoetiaSession]()
    if not kept:
        kept = _start_session(world)
    var session = kept.take()
    session.step_fixed(world, read_player_input(keys, dt), dt)
    session.present(world)
    _ = world.insert_resource(session^)
