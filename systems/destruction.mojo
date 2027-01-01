"""Grayscale 0..255 destruction, modal impact events, and a bounded ring of debris entities."""

from std.collections import List
from ecs import Entity, World
from math.vec import Vec3f
from scene.scene_components import PbrMaterial
from sim_runtime import get_position, set_scale, sim_set_velocity, sim_spawn
from sim_runtime.replay import replay_fnv64_mix_u64
from .audio_modal import ModalEventQueue, make_strike_impact
from .chunk_pool import (
    CHUNK_VOXELS,
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from .raycast_dda import VoxelRayHit
from .spawned import SPAWNED_DEBRIS, Spawned
from .voxel_swarm import VoxelSwarmSync

comptime MAX_DEBRIS_BODIES: Int = 256
comptime DEBRIS_TTL_TICKS: UInt16 = 180
comptime DEBRIS_BURST_COUNT: Int = 6  # One burst per tick stays far below the 128 motions that the engine queues


@fieldwise_init
struct StrikeResult(Copyable, Movable, TrivialRegisterPassable):
    """Outcome summary of one mining strike against a world voxel."""

    var hit: Bool
    var bedrock_deflected: Bool
    var shattered: Bool
    var new_mask: UInt8
    var argb: UInt32  # Color of the voxel before the strike
    var swarm_writes: Int

    @staticmethod
    def miss() -> Self:
        return Self(False, False, False, 0, 0, 0)


def voxel_center(hit: VoxelRayHit) -> Vec3f:
    return Vec3f(Float32(hit.wx) + Float32(0.5), Float32(hit.wy) + Float32(0.5), Float32(hit.wz) + Float32(0.5))


struct DestructionSystem(Movable):
    """Applies progressive damage to voxels and queues the sound of each strike."""

    var total_shattered: UInt64
    var audio_queue: ModalEventQueue

    def __init__(out self):
        self.total_shattered = 0
        self.audio_queue = ModalEventQueue()

    def apply_mining_strike(
        mut self,
        mut pool: ChunkPool,
        mut swarm: VoxelSwarmSync,
        hit: VoxelRayHit,
        energy: Float32,
    ) -> StrikeResult:
        """Applies one mining hit: deflects bedrock, lightens intact voxels, or shatters at 255."""
        if not hit.hit:
            return StrikeResult.miss()
        var cslot = pool.find_resident_slot(
            world_to_chunk_coord(hit.wx),
            world_to_chunk_coord(hit.wy),
            world_to_chunk_coord(hit.wz),
        )
        if cslot < 0:
            return StrikeResult.miss()
        var idx = voxel_index(
            world_to_local_coord(hit.wx),
            world_to_local_coord(hit.wy),
            world_to_local_coord(hit.wz),
        )
        if not pool.is_solid_local(cslot, idx):
            return StrikeResult.miss()

        var voff = cslot * CHUNK_VOXELS + idx
        var argb = pool.color_argb[voff]
        var cur_mask = pool.hardness_mask[voff]
        var base_mask = pool.base_hardness[voff]
        var center = voxel_center(hit)

        if cur_mask == 0:
            self.audio_queue.push(make_strike_impact(argb, 0, 0, energy, center))
            return StrikeResult(True, True, False, 0, argb, 0)

        var next_mask = pool.damage_voxel_world(hit.wx, hit.wy, hit.wz, energy)
        self.audio_queue.push(make_strike_impact(argb, next_mask, base_mask, energy, center))
        if next_mask < 255:
            var w = swarm.sync_voxel_damaged(pool, hit.wx, hit.wy, hit.wz)
            return StrikeResult(True, False, False, next_mask, argb, w)

        _ = pool.clear_voxel_world(hit.wx, hit.wy, hit.wz)
        var writes = swarm.sync_voxel_broken(pool, hit.wx, hit.wy, hit.wz)
        self.total_shattered += 1
        return StrikeResult(True, False, True, 255, argb, writes)


@fieldwise_init
struct DebrisRecord(Copyable, Movable, TrivialRegisterPassable):
    """One piece of debris. The record is free while `entity` is not valid."""

    var entity: Entity
    var ttl_ticks: UInt16


def _hash_dir_component(seed: UInt64) -> Float32:
    var h = seed ^ (seed >> 30)
    h *= 0xBF58476D1CE4E5B9
    h ^= h >> 27
    var u = UInt32((h >> 40) & 0xFFFF)
    return Float32(u) * Float32(2.0 / 65535.0) - Float32(1.0)


def _linear(channel: UInt32) -> Float32:
    """A square is close enough to the sRGB curve for a piece of 0.3 m."""
    var c = Float32(channel & 0xFF) / Float32(255.0)
    return c * c


def _paint(mut world: World, piece: Entity, argb: UInt32):
    var look = PbrMaterial.default_dielectric(_linear(argb >> 16), _linear(argb >> 8), _linear(argb), 0.85)
    _ = world.insert(piece, look)


struct DebrisPool(Movable):
    """Ring of at most 256 copies of the `debris` template. Physics moves them, and each goes away after 3 s."""

    var records: List[DebrisRecord]
    var next_slot: Int
    var active: Int

    def __init__(out self):
        self.records = List[DebrisRecord](length=MAX_DEBRIS_BODIES, fill=DebrisRecord(Entity.INVALID, 0))
        self.next_slot = 0
        self.active = 0

    def position(self, world: World, i: Int) -> Optional[Vec3f]:
        """Where piece `i` is, or None for a free record."""
        if not self.records[i].entity.is_valid():
            return None
        return get_position(world, self.records[i].entity)

    def _free(mut self, mut world: World, i: Int):
        _ = world.despawn(self.records[i].entity)
        self.records[i] = DebrisRecord(Entity.INVALID, 0)
        self.active -= 1

    def throw_burst(mut self, mut world: World, center: Vec3f, normal: Vec3f, argb: UInt32, seed_tick: UInt64) -> Int:
        """Throws the pieces of a broken voxel away from the struck face. Returns how many the scene had room for."""
        for i in range(DEBRIS_BURST_COUNT):
            var h_base = seed_tick ^ UInt64(i * 0x9E3779B9)
            var offset = Vec3f(
                _hash_dir_component(h_base + 1), _hash_dir_component(h_base + 2), _hash_dir_component(h_base + 3)
            ) * Float32(0.28)
            var made = sim_spawn(world, "debris", center + offset, 0.0)
            if not made:
                return i
            var piece = made.value()
            var size = Float32(0.24) + Float32(i % 4) * Float32(0.02)
            set_scale(world, piece, Vec3f(size, size, size))
            _paint(world, piece, argb)
            _ = world.insert(piece, Spawned(SPAWNED_DEBRIS))
            var push = Vec3f(offset.x * Float32(4.0), 2.2, offset.z * Float32(4.0)) + normal * Float32(1.3)
            _ = sim_set_velocity(world, piece, push)

            if self.records[self.next_slot].entity.is_valid():
                self._free(world, self.next_slot)
            self.records[self.next_slot] = DebrisRecord(piece, DEBRIS_TTL_TICKS)
            self.next_slot = (self.next_slot + 1) % MAX_DEBRIS_BODIES
            self.active += 1
        return DEBRIS_BURST_COUNT

    def expire(mut self, mut world: World):
        """Counts one tick, and removes the pieces whose time is over."""
        if self.active == 0:
            return
        for i in range(MAX_DEBRIS_BODIES):
            var rec = self.records[i]
            if not rec.entity.is_valid():
                continue
            if rec.ttl_ticks <= 1:
                self._free(world, i)
            else:
                self.records[i].ttl_ticks = rec.ttl_ticks - 1

    def mix_state_hash(self, h_in: UInt64) -> UInt64:
        """Mixes which pieces live and for how long. The hash of the ECS world has their poses."""
        var h = replay_fnv64_mix_u64(h_in, UInt64(self.active))
        for i in range(MAX_DEBRIS_BODIES):
            var rec = self.records[i]
            if rec.entity.is_valid():
                h = replay_fnv64_mix_u64(h, rec.entity.raw())
                h = replay_fnv64_mix_u64(h, UInt64(rec.ttl_ticks))
        return h
