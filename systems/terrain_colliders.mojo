"""Static colliders for the chunks around the player, the debris and the fallen creatures, with one entity per chunk."""

from std.collections import List
from ecs import Entity, World
from math.vec import Vec3f
from sim_runtime import set_position, sim_set_voxel_collider, sim_spawn
from .chunk_pool import CHUNK_BITSET_WORDS, CHUNK_SIZE, ChunkPool
from .creatures import MAX_CORPSES, Creatures
from .destruction import DebrisPool
from .spawned import SPAWNED_CHUNK, Spawned

comptime CHUNK_COLLIDER_BYTES: Int = CHUNK_SIZE * CHUNK_SIZE * CHUNK_SIZE // 8
comptime PLAYER_RANGE: Float32 = 8.0  # Measured from the feet; what falls pulls in other chunks within reach
comptime DEBRIS_RANGE: Float32 = 2.0  # Also around the chest of a fallen creature, whose limbs reach 1 m
comptime _FAR: Float32 = 1.0e30


@fieldwise_init
struct ChunkCollider(Copyable, Movable, TrivialRegisterPassable):
    """An entity and the version of the chunk that its collider has."""

    var entity: Entity
    var chunk: Int  # Slot in the pool, or -1 while the entity has no collider
    var generation: UInt32
    var solid_edits: UInt32


def chunk_collider_bits(pool: ChunkPool, slot: Int) -> Array[UInt8, CHUNK_COLLIDER_BYTES]:
    """The voxels of a chunk in the order of `sim_set_voxel_collider`: x, then y, then z. The pool stores x, then z, then y."""
    var solid = Array[UInt8, CHUNK_COLLIDER_BYTES](fill=0)
    for y in range(CHUNK_SIZE):
        for z in range(CHUNK_SIZE):
            var first = (y * CHUNK_SIZE + z) * CHUNK_SIZE
            var row = pool.solid_bitset[slot * CHUNK_BITSET_WORDS + (first >> 6)] >> UInt64(first & 63)
            var at = 2 * (y + CHUNK_SIZE * z)
            solid[at] = UInt8(row & 0xFF)
            solid[at + 1] = UInt8((row >> 8) & 0xFF)
    return solid^


def _axis_gap(p: Float32, low: Float32) -> Float32:
    return max(low - p, max(p - (low + Float32(CHUNK_SIZE)), Float32(0.0)))


def _chunk_gap(origin: Vec3f, p: Vec3f) -> Float32:
    """Distance from a point to the box of a chunk."""
    return Vec3f(_axis_gap(p.x, origin.x), _axis_gap(p.y, origin.y), _axis_gap(p.z, origin.z)).length()


struct TerrainColliders(Movable):
    """Builds at most one collider per tick. Entities of chunks out of range go to the next chunks that need one."""

    var entries: List[ChunkCollider]
    var gaps: List[Float32]  # By pool slot: distance to what needs the collider, or _FAR

    def __init__(out self, pool_capacity: Int):
        self.entries = List[ChunkCollider](capacity=pool_capacity)
        self.gaps = List[Float32](length=pool_capacity, fill=_FAR)

    def _origin(self, pool: ChunkPool, slot: Int) -> Vec3f:
        var hdr = pool.headers[slot]
        return Vec3f(Float32(hdr.cx), Float32(hdr.cy), Float32(hdr.cz)) * Float32(CHUNK_SIZE)

    def _measure(mut self, pool: ChunkPool, p: Vec3f, reach: Float32):
        """Marks the chunks that something at `p` needs."""
        for slot in range(pool.capacity):
            if not pool.is_slot_resident(slot) or pool.headers[slot].solid_count == 0:
                continue
            var gap = _chunk_gap(self._origin(pool, slot), p)
            if gap < reach:
                self.gaps[slot] = min(self.gaps[slot], gap)

    def _build(mut self, mut world: World, pool: ChunkPool, entry: Int, slot: Int):
        var bits = chunk_collider_bits(pool, slot)
        var entity = self.entries[entry].entity
        var hdr = pool.headers[slot]
        var built = sim_set_voxel_collider(world, entity, Span(bits), CHUNK_SIZE, CHUNK_SIZE, CHUNK_SIZE)
        self.entries[entry] = ChunkCollider(entity, slot if built else -1, hdr.generation, hdr.solid_edits)

    def step(
        mut self, mut world: World, pool: ChunkPool, player: Vec3f, debris: DebrisPool, creatures: Creatures
    ):
        """Updates an edited chunk, or else gives the nearest chunk without a collider its own."""
        for slot in range(pool.capacity):
            self.gaps[slot] = _FAR
        self._measure(pool, player, PLAYER_RANGE)
        for i in range(len(debris.records) if debris.active > 0 else 0):
            var at = debris.position(world, i)
            if at:
                self._measure(pool, at.value(), DEBRIS_RANGE)
        for i in range(MAX_CORPSES):
            var at = creatures.corpse_position(world, i)
            if at:
                self._measure(pool, at.value(), DEBRIS_RANGE)
        var edited = -1
        var free = -1
        for i in range(len(self.entries)):
            var entry = self.entries[i]
            if entry.chunk >= 0 and pool.headers[entry.chunk].generation != entry.generation:
                # Another chunk has the slot. The old surface would overlap its own chunk if that streams in again.
                var none = Array[UInt8, CHUNK_COLLIDER_BYTES](fill=0)
                _ = sim_set_voxel_collider(world, entry.entity, Span(none), CHUNK_SIZE, CHUNK_SIZE, CHUNK_SIZE)
                entry.chunk = -1
                self.entries[i] = entry
            if entry.chunk < 0:
                free = i
                continue
            if pool.headers[entry.chunk].solid_edits != entry.solid_edits:
                edited = i
            if self.gaps[entry.chunk] == _FAR:
                free = i
            self.gaps[entry.chunk] = _FAR  # It has a collider.
        if edited >= 0:
            self._build(world, pool, edited, self.entries[edited].chunk)
            return

        var nearest = 0
        for slot in range(1, pool.capacity):
            if self.gaps[slot] < self.gaps[nearest]:
                nearest = slot
        if self.gaps[nearest] == _FAR:
            return
        var origin = self._origin(pool, nearest)
        if free >= 0:
            set_position(world, self.entries[free].entity, origin)
        else:
            var made = sim_spawn(world, "chunk", origin, 0.0)
            if not made:
                return
            _ = world.insert(made.value(), Spawned(SPAWNED_CHUNK))
            free = len(self.entries)
            self.entries.append(ChunkCollider(made.value(), -1, 0, 0))
        self._build(world, pool, free, nearest)
