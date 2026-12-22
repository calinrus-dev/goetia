"""Grayscale 0..255 destruction, bounded ECS/Physics debris pool, and modal audio dispatch."""

from std.collections import List
from sim_runtime.replay import replay_fnv64_mix_f32, replay_fnv64_mix_u64
from math.vec import Vec3f
from physics import (
    INVALID_BODY,
    BodyDesc,
    PhysicsWorld,
    physics_apply_impulse,
    physics_despawn_body,
    physics_get_position,
    physics_is_alive,
    physics_spawn_body,
    physics_step,
    physics_world_init_in_buffer,
    physics_world_required_bytes,
)
from .audio_modal import ModalEventQueue, make_strike_impact
from .chunk_pool import (
    CHUNK_VOXELS,
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from .raycast_dda import VoxelRayHit
from .voxel_swarm import VoxelSwarmSync

comptime MAX_DEBRIS_BODIES: Int = 256
comptime DEBRIS_TTL_TICKS: UInt16 = 180
comptime DEBRIS_BURST_COUNT: Int = 6


@fieldwise_init
struct DebrisRecord(Copyable, Movable, TrivialRegisterPassable):
    """Fixed-pool dynamic micro-voxel debris record."""

    var body_handle: UInt64
    var color_argb: UInt32
    var scale: Float32
    var ttl_ticks: UInt16
    var alive: Bool

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(INVALID_BODY, 0, 0.0, 0, False)


@fieldwise_init
struct StrikeResult(Copyable, Movable, TrivialRegisterPassable):
    """Outcome summary of one mining strike against a world voxel."""

    var hit: Bool
    var bedrock_deflected: Bool
    var shattered: Bool
    var new_mask: UInt8
    var swarm_writes: Int
    var debris_spawned: Int


def _hash_dir_component(seed: UInt64) -> Float32:
    var h = seed ^ (seed >> 30)
    h *= 0xBF58476D1CE4E5B9
    h ^= h >> 27
    var u = UInt32((h >> 40) & 0xFFFF)
    return Float32(u) * Float32(2.0 / 65535.0) - Float32(1.0)


struct DestructionSystem(Copyable, Movable):
    """Manages progressive damage, bounded 256-body debris bursts, and modal impact events."""

    var phys_buf: List[UInt8]
    var phys: PhysicsWorld
    var floor_plane: UInt64
    var phys_ready: Bool
    var debris: List[DebrisRecord]
    var next_slot: Int
    var active_debris: Int
    var total_shattered: UInt64
    var audio_queue: ModalEventQueue

    def __init__(out self):
        var req = Int(physics_world_required_bytes(MAX_DEBRIS_BODIES + 16)) + 64
        self.phys_buf = List[UInt8](length=req, fill=0)
        self.phys = PhysicsWorld.empty()
        self.floor_plane = INVALID_BODY
        self.phys_ready = False
        self.debris = List[DebrisRecord](length=MAX_DEBRIS_BODIES, fill=DebrisRecord.empty())
        self.next_slot = 0
        self.active_debris = 0
        self.total_shattered = 0
        self.audio_queue = ModalEventQueue()

    def init_physics(mut self):
        """Initializes PhysicsWorld inside self.phys_buf once placed at its stable address."""
        if self.phys_ready:
            return
        _ = physics_world_init_in_buffer(
            self.phys,
            Int(self.phys_buf.unsafe_ptr()),
            UInt64(len(self.phys_buf)),
            MAX_DEBRIS_BODIES + 16,
            Float32(2.0),
        )
        self.floor_plane = physics_spawn_body(
            self.phys,
            BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0)),
        )
        self.phys_ready = True

    def _spawn_debris_burst(
        mut self,
        center: Vec3f,
        normal: Vec3f,
        argb: UInt32,
        seed_tick: UInt64,
    ) -> Int:
        if not self.phys_ready:
            self.init_physics()
        var spawned = 0
        for i in range(DEBRIS_BURST_COUNT):
            var slot = self.next_slot
            self.next_slot = (self.next_slot + 1) % MAX_DEBRIS_BODIES
            var old = self.debris[slot]
            if old.alive:
                _ = physics_despawn_body(self.phys, old.body_handle)
                self.active_debris -= 1

            var h_base = seed_tick ^ UInt64(i * 0x9E3779B9)
            var ox = _hash_dir_component(h_base + 1) * Float32(0.28)
            var oy = _hash_dir_component(h_base + 2) * Float32(0.28)
            var oz = _hash_dir_component(h_base + 3) * Float32(0.28)
            var scale = Float32(0.24) + Float32(i % 4) * Float32(0.02)
            var half = scale * Float32(0.5)
            var pos = Vec3f(center.x + ox, center.y + oy, center.z + oz)
            var handle = physics_spawn_body(
                self.phys,
                BodyDesc.dynamic_box(pos, Vec3f(half, half, half), Float32(0.45)),
            )
            if handle == INVALID_BODY:
                self.debris[slot] = DebrisRecord.empty()
                continue
            var impulse = Vec3f(
                ox * Float32(4.0) + normal.x * Float32(1.4),
                Float32(2.2) + normal.y * Float32(1.2),
                oz * Float32(4.0) + normal.z * Float32(1.4),
            )
            physics_apply_impulse(self.phys, handle, impulse)
            self.debris[slot] = DebrisRecord(handle, argb, scale, DEBRIS_TTL_TICKS, True)
            self.active_debris += 1
            spawned += 1
        return spawned

    def apply_mining_strike(
        mut self,
        mut pool: ChunkPool,
        mut swarm: VoxelSwarmSync,
        hit: VoxelRayHit,
        energy: Float32,
        seed_tick: UInt64,
    ) -> StrikeResult:
        """Applies one mining hit: deflects bedrock, lightens intact voxels, or shatters at 255."""
        if not hit.hit:
            return StrikeResult(False, False, False, 0, 0, 0)
        var cslot = pool.find_resident_slot(
            world_to_chunk_coord(hit.wx),
            world_to_chunk_coord(hit.wy),
            world_to_chunk_coord(hit.wz),
        )
        if cslot < 0:
            return StrikeResult(False, False, False, 0, 0, 0)
        var idx = voxel_index(
            world_to_local_coord(hit.wx),
            world_to_local_coord(hit.wy),
            world_to_local_coord(hit.wz),
        )
        if not pool.is_solid_local(cslot, idx):
            return StrikeResult(False, False, False, 0, 0, 0)

        var voff = cslot * CHUNK_VOXELS + idx
        var argb = pool.color_argb[voff]
        var cur_mask = pool.hardness_mask[voff]
        var base_mask = pool.base_hardness[voff]
        var center = Vec3f(
            Float32(hit.wx) + Float32(0.5),
            Float32(hit.wy) + Float32(0.5),
            Float32(hit.wz) + Float32(0.5),
        )

        if cur_mask == 0:
            self.audio_queue.push(make_strike_impact(argb, 0, 0, energy, center))
            return StrikeResult(True, True, False, 0, 0, 0)

        var next_mask = pool.damage_voxel_world(hit.wx, hit.wy, hit.wz, energy)
        self.audio_queue.push(make_strike_impact(argb, next_mask, base_mask, energy, center))
        if next_mask < 255:
            var w = swarm.sync_voxel_damaged(pool, hit.wx, hit.wy, hit.wz)
            return StrikeResult(True, False, False, next_mask, w, 0)

        _ = pool.clear_voxel_world(hit.wx, hit.wy, hit.wz)
        var writes = swarm.sync_voxel_broken(pool, hit.wx, hit.wy, hit.wz)
        var normal = Vec3f(Float32(hit.nx), Float32(hit.ny), Float32(hit.nz))
        var spawned = self._spawn_debris_burst(center, normal, argb, seed_tick)
        self.total_shattered += 1
        return StrikeResult(True, False, True, 255, writes, spawned)

    def step_debris(mut self, dt: Float32):
        """Steps dynamic debris rigid bodies and expires finished TTL records."""
        if not self.phys_ready or dt <= Float32(0.0):
            return
        if self.active_debris > 0:
            physics_step(self.phys, dt)
        for i in range(MAX_DEBRIS_BODIES):
            var rec = self.debris[i]
            if not rec.alive:
                continue
            if rec.ttl_ticks <= 1:
                _ = physics_despawn_body(self.phys, rec.body_handle)
                self.debris[i] = DebrisRecord.empty()
                self.active_debris -= 1
            else:
                rec.ttl_ticks -= 1
                self.debris[i] = rec

    def mix_state_hash(self, h_in: UInt64) -> UInt64:
        """Mixes active debris state and shattered count into an FNV-64 replay digest."""
        var h = replay_fnv64_mix_u64(h_in, UInt64(self.active_debris))
        h = replay_fnv64_mix_u64(h, self.total_shattered)
        if not self.phys_ready:
            return h
        for i in range(MAX_DEBRIS_BODIES):
            var rec = self.debris[i]
            if rec.alive and physics_is_alive(self.phys, rec.body_handle):
                var p = physics_get_position(self.phys, rec.body_handle)
                h = replay_fnv64_mix_f32(h, p.x)
                h = replay_fnv64_mix_f32(h, p.y)
                h = replay_fnv64_mix_f32(h, p.z)
        return h
