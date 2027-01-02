"""Goetia fixed-step world streamer, the session of a running game, and the tick that Malphas calls."""

from std.hash import Hasher
from ecs import SavedState, StateReader, StateWriter, World
from input import FNV64_OFFSET_BASIS, InputActionMap
from math.vec import Vec3f
from scene.scene_state import scene_capture_pointer, scene_set_camera
from sim_runtime import (
    SaveResult, find_role, set_position, set_scale, set_yaw, sim_bind_input, sim_cues, sim_load_game, sim_save_game,
    sim_save_result,
)
from sim_runtime.replay import replay_fnv64_mix_u64
from .audio_modal import make_strike_impact
from .blocks import BLOCK_COUNT, placeable_block
from .chunk_pool import CHUNK_FLAG_RESIDENT, ChunkPool, world_to_chunk_coord
from .controls import ACTION_LOAD, ACTION_SAVE, make_input_map, pressed_once, read_block_choice, read_player_input
from .creatures import Creatures
from .destruction import DebrisPool, DestructionSystem, voxel_center
from .edits import WorldEdits
from .hud_overlay import HudSnapshot, build_hud_snapshot, draw_hud
from .player import (
    CAM_MODE_THIRD_PERSON,
    PLAYER_HEALTH,
    PLAYER_HEIGHT,
    PLAYER_RADIUS,
    PlayerController,
    PlayerInput,
)
from .raycast_dda import MAX_REACH, VoxelRayHit, can_place_voxel_at
from .spawned import despawn_spawned
from .terrain_colliders import TerrainColliders
from .voxel_swarm import VoxelSwarmSync

comptime DEFAULT_WORLD_SEED: UInt64 = 0x60E71A_0001
comptime SAVE_SLOT: StaticString = "slot1"
comptime SAVE_MAGIC: UInt32 = 0x54454F47  # "GOET"
comptime SAVE_VERSION: UInt32 = 2  # 1 has neither the health of the player nor the creatures
comptime NOTICE_TICKS: Int = 120
comptime STRIKE_ENERGY: Float32 = 45.0
comptime CREATURE_ARGB: UInt32 = 0x20702018  # Sounds like wood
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
    var edits: WorldEdits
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
        self.edits = WorldEdits()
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
                    self.edits.apply(self.pool, slot)
                    _ = self.swarm.extract_chunk_surface(self.pool, slot)
                    _ = self.swarm.reconcile_neighbor_border(self.pool, slot)
                    self.chunks_generated += 1
                    built += 1

        self.tick_count += 1
        return built

    def fill_ring(mut self, x: Float32, z: Float32):
        """Streams every chunk of the ring around a column."""
        while self.stream_step(x, 0.0, z) != 0:
            pass

    def world_state_hash(self) -> UInt64:
        """Deterministic FNV-64 digest across world seed, ticks, edits, and resident chunks.

        It leaves out the number of exposed voxels, which depends on the order in which the chunks streamed in.
        """
        var h = replay_fnv64_mix_u64(FNV64_OFFSET_BASIS, self.world_seed)
        h = self.edits.mix_state_hash(replay_fnv64_mix_u64(h, self.tick_count))
        for slot in range(self.pool.capacity):
            if self.pool.is_slot_resident(slot):
                h = replay_fnv64_mix_u64(h, self.pool.headers[slot].state_digest)
        return h


struct GoetiaSession(Movable, SavedState):
    """A running game: voxels, player, creatures, debris and colliders. It is a resource of the ECS world.

    It owns heap memory, so a hot reload hides it from the new build and `tick` starts another one. Recordings and
    `play_state` compare its hash. A saved game keeps the seed, the edits, the player and the creatures, without
    the debris and the corpses.
    """

    comptime STATE_NAME: StaticString = "goetia.session"
    var world: GoetiaWorld
    var player: PlayerController
    var destruction: DestructionSystem
    var debris: DebrisPool
    var creatures: Creatures
    var colliders: TerrainColliders
    var hud: HudSnapshot
    var hand_wait: Int  # Ticks until the next strike or placement
    var block: Int  # What the player places, for `placeable_block`
    var bound: Bool  # The host has the input map, the pointer request and the voxels of this session. Not saved
    var saving: Bool  # Waits for `sim_save_result`
    var loading: Bool
    var notice: StaticString
    var notice_ticks: Int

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
            Vec3f(0.5, 32.0, 0.5), Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, False, 0, 0, 0, PLAYER_HEALTH
        )
        self.destruction = DestructionSystem()
        self.debris = DebrisPool()
        self.creatures = Creatures()
        self.colliders = TerrainColliders(self.world.pool.capacity)
        self.hud = HudSnapshot.empty()
        self.hand_wait = 0
        self.block = 0
        self.bound = False
        self.saving = False
        self.loading = False
        self.notice = ""
        self.notice_ticks = 0

    def __init__(out self, mut data: StateReader):
        """Reads what this or the earlier version of `save` wrote and streams the ring around the player. Bytes that do not
        fit clear `data.ok`, and then the engine drops the value and the game starts anew."""
        var magic = data.read[UInt32]()
        var version = data.read[UInt32]()
        self = Self(data.read[UInt64]())
        var ticks = data.read[UInt64]()
        self.destruction.total_shattered = data.read[UInt64]()
        self.hand_wait = Int(data.read[UInt8]())
        self.block = Int(data.read[UInt8]())
        self.player = PlayerController.load(data)
        data.ok = data.ok and magic == SAVE_MAGIC and (version == 1 or version == SAVE_VERSION)
        data.ok = data.ok and self.hand_wait <= HAND_TICKS and self.block < BLOCK_COUNT
        if data.ok:
            self.world.edits.load(data, self.world.pool.ring_y)
        if data.ok and version == SAVE_VERSION:
            self.player.health = data.read[UInt8]()
            data.ok = data.ok and self.player.health > 0 and self.player.health <= PLAYER_HEALTH
            self.creatures.load(data)
        if data.ok:
            self.world.fill_ring(self.player.pos.x, self.player.pos.z)
            self.world.tick_count = ticks

    def save(self, mut data: StateWriter):
        data.write(SAVE_MAGIC)
        data.write(SAVE_VERSION)
        data.write(self.world.world_seed)
        data.write(self.world.tick_count)
        data.write(self.destruction.total_shattered)
        data.write(UInt8(self.hand_wait))
        data.write(UInt8(self.block))
        self.player.save(data)
        self.world.edits.save(data)
        data.write(self.player.health)
        self.creatures.save(data)

    def init_runtime(mut self):
        """Streams the whole chunk ring and puts the player on the surface."""
        self.world.fill_ring(0.0, 0.0)
        self.player = PlayerController.spawn_on_surface(self.world.pool, 0, 0)

    def bind_host(mut self, mut ecs: World):
        """Takes the host over in the first tick of a new or loaded session. The world of a loaded game still has the debris,
        the creatures and the colliders of the saved one."""
        despawn_spawned(ecs)
        _ = sim_bind_input(ecs, make_input_map())
        scene_capture_pointer(ecs, True)
        _ = self.world.swarm.configure_host(ecs)  # Without a GPU the game still runs.
        self.bound = True

    def _respawn(mut self, mut ecs: World):
        """Starts over at the first column. The edits stay, and the creatures come back one by one."""
        var mode = self.player.camera_mode
        self.creatures.clear(ecs)
        self.init_runtime()
        self.player.camera_mode = mode
        self._notify("YOU DIED")

    def _notify(mut self, notice: StaticString):
        self.notice = notice
        self.notice_ticks = NOTICE_TICKS

    def save_or_load(mut self, mut ecs: World, keys: InputActionMap):
        """Asks the host for a saved game, and shows what became of the last request."""
        if self.notice_ticks > 0:
            self.notice_ticks -= 1
            if self.notice_ticks == 0:
                self.notice = ""
        if self.loading:  # A game that loads brings a session without this flag.
            self.loading = False
            self._notify("LOAD FAILED")
        if self.saving and sim_save_result(ecs) != SaveResult.none:
            self.saving = False
            var done = sim_save_result(ecs) == SaveResult.done
            self._notify(StaticString("SAVED") if done else StaticString("SAVE FAILED"))
        if pressed_once(keys, ACTION_SAVE):
            self.saving = sim_save_game(ecs, SAVE_SLOT)
            if not self.saving:
                self._notify("SAVE FAILED")
        if pressed_once(keys, ACTION_LOAD):
            self.loading = sim_load_game(ecs, SAVE_SLOT)
            if not self.loading:  # Also for a slot that has failed in this world already.
                self._notify("LOAD FAILED")

    def _aimed_creature(self, aim: VoxelRayHit) -> Int:
        """Slot of the creature in front of the aimed voxel, or -1."""
        return self.creatures.aim(self.player.eye(), self.player.forward_vec(), aim.dist if aim.hit else MAX_REACH)

    def _use_hands(mut self, mut ecs: World, inp: PlayerInput):
        """Strikes a creature, or mines or places at most one voxel per tick, so that one rebuilt collider is enough for it.
        Without room to keep the edit, the voxel stays as it is."""
        if self.hand_wait > 0:
            self.hand_wait -= 1
            return
        if not inp.primary_mine and not inp.secondary_place:
            return
        var aim = self.player.aim_raycast(self.world.pool)
        var creature = self._aimed_creature(aim) if inp.primary_mine else -1
        if creature >= 0:
            self.hand_wait = HAND_TICKS
            var at = self.creatures.slots[creature].at
            var dead = self.creatures.strike(ecs, creature, self.player.forward_vec())
            self.destruction.audio_queue.push(
                make_strike_impact(CREATURE_ARGB, UInt8(255) if dead else UInt8(128), 128, STRIKE_ENERGY, at)
            )
            return
        if not aim.hit:
            return
        self.hand_wait = HAND_TICKS
        if inp.primary_mine:
            if not self.world.edits.has_room(aim.wx, aim.wy, aim.wz):
                self._notify("EDITS FULL")
                return
            var strike = self.destruction.apply_mining_strike(self.world.pool, self.world.swarm, aim, STRIKE_ENERGY)
            if strike.hit and not strike.bedrock_deflected:
                self.world.edits.record(self.world.pool, aim.wx, aim.wy, aim.wz)
            if strike.shattered:
                var normal = Vec3f(Float32(aim.nx), Float32(aim.ny), Float32(aim.nz))
                _ = self.debris.throw_burst(ecs, voxel_center(aim), normal, strike.argb, self.world.tick_count)
            return
        var px = aim.wx + aim.nx
        var py = aim.wy + aim.ny
        var pz = aim.wz + aim.nz
        if can_place_voxel_at(self.world.pool, px, py, pz, self.player.pos, PLAYER_RADIUS, PLAYER_HEIGHT):
            if not self.world.edits.has_room(px, py, pz):
                self._notify("EDITS FULL")
                return
            var block = placeable_block(self.block)
            if self.world.pool.set_voxel_world(px, py, pz, block.argb, block.hardness):
                self.world.edits.record(self.world.pool, px, py, pz)
                _ = self.world.swarm.sync_voxel_placed(self.world.pool, px, py, pz)

    def step_fixed(mut self, mut ecs: World, inp: PlayerInput, dt: Float32):
        """Advances the game by one tick. Physics moves the debris and the corpses on its own, before the next one."""
        self.destruction.audio_queue.clear()
        _ = self.world.stream_step(self.player.pos.x, self.player.pos.y, self.player.pos.z)
        self.player.step(self.world.pool, inp, dt)
        self.debris.expire(ecs)
        self._use_hands(ecs, inp)
        try:
            self.creatures.step(
                ecs, self.world.pool, self.world.center_cx, self.world.center_cz, self.world.world_seed,
                self.world.tick_count, self.player, dt,
            )
        except error:
            print("CREATURES error", error)
        if self.player.health == 0:
            self._respawn(ecs)
        self.colliders.step(ecs, self.world.pool, self.player.pos, self.debris, self.creatures)
        var aim = self.player.aim_raycast(self.world.pool)
        var creature = self._aimed_creature(aim)
        self.hud = build_hud_snapshot(
            self.world.pool,
            aim,
            self.player.camera_mode,
            self.world.swarm.active_count,
            self.debris.active,
            self.player.health,
            self.creatures.slots[creature].health if creature >= 0 else 0,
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
        draw_hud(ecs, self.hud, self.block, self.notice)

    def combined_state_hash(self) -> UInt64:
        """Deterministic FNV-64 digest across world chunks, player state, creatures, and active debris."""
        var h = self.player.mix_state_hash(self.world.world_state_hash())
        h = replay_fnv64_mix_u64(h, self.destruction.total_shattered)
        h = replay_fnv64_mix_u64(h, UInt64(self.hand_wait))
        h = replay_fnv64_mix_u64(h, UInt64(self.block))
        return self.debris.mix_state_hash(self.creatures.mix_state_hash(h))

    def __hash__(self, mut hasher: Some[Hasher]):
        self.combined_state_hash().__hash__(hasher)


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    """Runs one fixed step in Workbench Play and in the Player."""
    if dt <= Float32(0.0):
        return
    var kept = world.take_resource[GoetiaSession]()
    if not kept:
        kept = GoetiaSession()
        kept.value().init_runtime()
    var session = kept.take()
    if not session.bound:
        session.bind_host(world)
    session.save_or_load(world, keys)
    session.block = read_block_choice(keys, session.block)
    session.step_fixed(world, read_player_input(keys, dt), dt)
    session.present(world)
    _ = world.insert_resource(session^)
