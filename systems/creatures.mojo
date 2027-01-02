"""Creatures that hunt the player over the top of the terrain, and the jointed bodies that they leave behind."""

from std.bit import count_trailing_zeros
from std.collections import List
from std.math import atan2, isfinite, nan, sqrt
from ecs import ChildOf, Entity, StateReader, StateWriter, World
from gameplay import NavAgents, nav_reachable
from math.vec import Vec3f
from nav import NavError, NavGrid, NavNode, NavScratch
from scene.scene_components import Joint
from sim_runtime import set_position, set_yaw, sim_apply_impulse, sim_ragdoll_pose, sim_spawn
from sim_runtime.replay import replay_fnv64_mix_f32, replay_fnv64_mix_u8, replay_fnv64_mix_u64
from .chunk_pool import CHUNK_BITSET_WORDS, CHUNK_SIZE, ChunkPool
from .player import MAX_SAVED_VALUE, PlayerController
from .spawned import SPAWNED_CREATURE, Spawned

comptime MAX_CREATURES: Int = 8
comptime CREATURE_HEALTH: UInt8 = 5  # Strikes that it withstands
comptime CREATURE_RADIUS: Float32 = 0.4
comptime CREATURE_HEIGHT: Float32 = 1.65
comptime CREATURE_SPEED: Float32 = 2.6
comptime CLIMB_SPEED: Float32 = 6.0  # One voxel while it walks over the border of the next column
comptime STAND_OFF: Float32 = 1.2  # Closer than this to the player it stops
comptime BITE: UInt8 = 10
comptime BITE_TICKS: UInt8 = 45
# Less than the 2.35 m between a player at a wall of one voxel and the closest open cell behind it.
comptime BITE_REACH: Float32 = 2.0
comptime SPAWN_TICKS: Int = 480
comptime SPAWN_DISTANCE: Float32 = 12.0
comptime MAX_CORPSES: Int = 4
comptime CORPSE_TICKS: UInt16 = 600
comptime CORPSE_PARTS: Int = 6  # In the template `fallen` of build_scene.py
comptime CORPSE_PUSH: Float32 = 60.0  # Of the last strike, in N s

comptime RING: Int = 3  # Chunks on each side of the streamed ring
comptime SIDE: Int = RING * CHUNK_SIZE  # Cells of 1 m
comptime CELLS: Int = SIDE * SIDE


@fieldwise_init
struct Creature(Copyable, Movable, TrivialRegisterPassable):
    """One creature, or a free slot while `health` is 0. Its slot is its key among the agents."""

    var entity: Entity  # Not valid before its first step, also after a load
    var at: Vec3f  # Of its feet
    var yaw: Float32
    var health: UInt8
    var wait: UInt8  # Ticks until the next bite

    @staticmethod
    def none() -> Self:
        return Self(Entity.INVALID, Vec3f(0.0, 0.0, 0.0), 0.0, 0, 0)


@fieldwise_init
struct Corpse(Copyable, Movable, TrivialRegisterPassable):
    """A copy of the template `fallen`: a group that stays where it is, and its bodies. Free while `chest` is not valid."""

    var group: Entity
    var chest: Entity
    var ttl_ticks: UInt16


def _flat_distance(a: Vec3f, b: Vec3f) -> Float32:
    return sqrt((a.x - b.x) * (a.x - b.x) + (a.z - b.z) * (a.z - b.z))


def read_heights(pool: ChunkPool, cx: Int32, cz: Int32, mut heights: List[Float32]):
    """Top of the highest solid voxel of each column in the ring around a chunk. NaN while a chunk of the column is missing."""
    for i in range(RING * RING):
        var x0 = (i % RING) * CHUNK_SIZE
        var z0 = (i // RING) * CHUNK_SIZE
        var resident = True
        for cy in range(pool.ring_y):
            var slot = pool.find_resident_slot(cx - 1 + Int32(i % RING), Int32(cy), cz - 1 + Int32(i // RING))
            resident &= slot >= 0
            if not resident:
                break
            for row in range(CHUNK_SIZE * CHUNK_SIZE):  # 16 voxels along x, by y and then z
                var word = pool.solid_bitset[slot * CHUNK_BITSET_WORDS + (row >> 2)]
                var bits = (word >> UInt64((row & 3) * CHUNK_SIZE)) & 0xFFFF
                while bits != 0:
                    var x = x0 + Int(count_trailing_zeros(bits))
                    heights[(z0 + row % CHUNK_SIZE) * SIDE + x] = Float32(cy * CHUNK_SIZE + row // CHUNK_SIZE + 1)
                    bits &= bits - 1
        if not resident:
            for cell in range(CHUNK_SIZE * CHUNK_SIZE):
                heights[(z0 + cell // CHUNK_SIZE) * SIDE + x0 + cell % CHUNK_SIZE] = nan[DType.float32]()


def _terrain_key(pool: ChunkPool, cx: Int32, cz: Int32) -> UInt64:
    """Changes with the center of the ring, and with each chunk that is generated or edited."""
    var key = replay_fnv64_mix_u64(1, (UInt64(UInt32(cx)) << 32) | UInt64(UInt32(cz)))
    for slot in range(pool.capacity):
        var hdr = pool.headers[slot]
        key = replay_fnv64_mix_u64(key, (UInt64(hdr.generation) << 32) | UInt64(hdr.solid_edits))
    return key


struct Creatures(Movable):
    """Up to 8 creatures and 4 corpses. A saved game keeps the creatures, and they plan their paths anew after a load."""

    var slots: Array[Creature, MAX_CREATURES]
    var corpses: Array[Corpse, MAX_CORPSES]
    var next_corpse: Int
    var spawn_wait: Int
    var agents: NavAgents[MAX_CREATURES]
    var heights: List[Float32]
    var cells: List[UInt32]  # Of the grid that was built last
    var terrain_key: UInt64

    def __init__(out self):
        self.slots = Array[Creature, MAX_CREATURES](fill=Creature.none())
        self.corpses = Array[Corpse, MAX_CORPSES](fill=Corpse(Entity.INVALID, Entity.INVALID, 0))
        self.next_corpse = 0
        self.spawn_wait = SPAWN_TICKS
        self.agents = NavAgents[MAX_CREATURES](neighbor_range=2.0)
        self.heights = List[Float32](length=CELLS, fill=0.0)
        self.cells = List[UInt32](length=CELLS, fill=0)
        self.terrain_key = 0

    def count(self) -> Int:
        var live = 0
        for i in range(MAX_CREATURES):
            live += Int(self.slots[i].health != 0)
        return live

    def add(mut self, at: Vec3f):
        """Puts a creature into the first free slot. Its entity and its agent follow in the next step."""
        for i in range(MAX_CREATURES):
            if self.slots[i].health == 0:
                self.slots[i] = Creature(Entity.INVALID, at, 0.0, CREATURE_HEALTH, 0)
                return

    def _remove(mut self, mut world: World, i: Int):
        """The next step removes the agent."""
        _ = world.despawn_recursive(self.slots[i].entity)
        self.slots[i] = Creature.none()

    def clear(mut self, mut world: World):
        for i in range(MAX_CREATURES):
            self._remove(world, i)
        self.spawn_wait = SPAWN_TICKS

    def step(
        mut self, mut world: World, pool: ChunkPool, cx: Int32, cz: Int32, seed: UInt64, tick: UInt64,
        mut player: PlayerController, dt: Float32,
    ) raises NavError:
        """Moves every creature toward the player and lets those in reach bite. One of them plans a path in each tick."""
        self._expire_corpses(world)
        for i in range(MAX_CREATURES):
            if self.slots[i].health == 0:
                self.agents.remove(UInt64(i))
        var live = self.count()
        if live < MAX_CREATURES and self.spawn_wait > 0:
            self.spawn_wait -= 1
        if live == 0 and self.spawn_wait > 0:
            return

        var cells = Array[UInt32, CELLS](fill=0)
        var corner = Vec3f(Float32(cx - 1), 0.0, Float32(cz - 1)) * Float32(CHUNK_SIZE)
        var grid = NavGrid(Span(cells), SIDE, SIDE, corner, 1.0)
        var key = _terrain_key(pool, cx, cz)
        if key != self.terrain_key:
            read_heights(pool, cx, cz, self.heights)
            grid.bake_heights(Span(self.heights), 60.0, 1.0)
            grid.build()
            for c in range(CELLS):
                self.cells[c] = grid.cells[c]
            self.terrain_key = key
        else:
            for c in range(CELLS):
                grid.cells[c] = self.cells[c]

        if live < MAX_CREATURES and self.spawn_wait == 0:
            self._try_spawn(grid, Int(replay_fnv64_mix_u64(seed, tick) % UInt64(CELLS)), player.pos)
        for i in range(MAX_CREATURES):
            self._materialize(world, i)
        var turn = Int(tick % UInt64(MAX_CREATURES))
        if self.slots[turn].health != 0:
            var nodes = Array[NavNode, CELLS](fill=NavNode.empty())
            var scratch = NavScratch(Span(nodes))
            var at = self.slots[turn].at
            var goal = at if _flat_distance(at, player.pos) < STAND_OFF else player.pos
            _ = self.agents.send(UInt64(turn), goal, grid, scratch)
        self.agents.step(grid, dt)
        for i in range(MAX_CREATURES):
            if self.slots[i].health != 0:
                self._follow_agent(world, grid, i, player, dt)

    def _try_spawn(mut self, grid: NavGrid, cell: Int, player: Vec3f):
        """Adds a creature on a cell far from the player, if it can walk from there to the player. Another tick tries another."""
        var home = grid.cell_at(nav_reachable(grid, player, player))
        var at = grid.center(cell)
        if not grid.is_open(cell) or grid.region(cell) != grid.region(home) or _flat_distance(at, player) < SPAWN_DISTANCE:
            return
        self.add(Vec3f(at.x, self.heights[cell], at.z))
        self.spawn_wait = SPAWN_TICKS

    def _materialize(mut self, mut world: World, i: Int) raises NavError:
        """Gives a new or loaded creature its entity and its agent. Without room in the scene it goes away."""
        var creature = self.slots[i]
        if creature.health == 0 or creature.entity.is_valid():
            return
        var made = sim_spawn(world, "creature", creature.at, creature.yaw)
        if not made:
            self.slots[i] = Creature.none()
            return
        _ = world.insert(made.value(), Spawned(SPAWNED_CREATURE))
        self.slots[i].entity = made.value()
        self.agents.add(UInt64(i), creature.at, CREATURE_RADIUS, CREATURE_SPEED)

    def _ground(self, grid: NavGrid, at: Vec3f, cell: Int) -> Float32:
        """Height of the highest column under the feet that is at most a step above the one in the middle."""
        var middle = self.heights[cell]
        var ground = middle
        for corner in range(4):
            var dx = CREATURE_RADIUS if corner & 1 != 0 else -CREATURE_RADIUS
            var dz = CREATURE_RADIUS if corner & 2 != 0 else -CREATURE_RADIUS
            var beside = grid.cell_at(at + Vec3f(dx, 0.0, dz))
            if beside >= 0 and self.heights[beside] > middle and self.heights[beside] <= middle + 1.0:
                ground = self.heights[beside]
        return ground

    def _follow_agent(mut self, mut world: World, grid: NavGrid, i: Int, mut player: PlayerController, dt: Float32):
        var creature = self.slots[i]
        var to = self.agents.position(UInt64(i)).value()
        var cell = grid.cell_at(to)
        if cell < 0:  # The ring went on without it.
            self._remove(world, i)
            return
        var ground = self._ground(grid, to, cell)
        to.y = creature.at.y
        if isfinite(ground):
            to.y += min(max(ground - to.y, -CLIMB_SPEED * dt), CLIMB_SPEED * dt)
        var near = _flat_distance(to, player.pos) < BITE_REACH
        if near:
            creature.yaw = atan2(player.pos.x - to.x, player.pos.z - to.z)
        elif _flat_distance(to, creature.at) > 0.5 * CREATURE_SPEED * dt:
            creature.yaw = atan2(to.x - creature.at.x, to.z - creature.at.z)
        creature.at = to
        if creature.wait > 0:
            creature.wait -= 1
        elif near and grid.is_open(cell) and abs(to.y - player.pos.y) < BITE_REACH:
            player.health -= min(player.health, BITE)
            creature.wait = BITE_TICKS
        self.slots[i] = creature
        set_position(world, creature.entity, to)
        set_yaw(world, creature.entity, creature.yaw)

    def aim(self, eye: Vec3f, forward: Vec3f, reach: Float32) -> Int:
        """Slot of the first creature that a ray meets before `reach`, or -1."""
        var dir = SIMD[DType.float32, 4](forward.x, forward.y, forward.z, 1.0)
        dir = dir.eq(0.0).select(SIMD[DType.float32, 4](1.0e-12), dir)
        var found = -1
        var least = reach
        for i in range(MAX_CREATURES):
            if self.slots[i].health == 0:
                continue
            var to = self.slots[i].at - eye
            var low = SIMD[DType.float32, 4](to.x - CREATURE_RADIUS, to.y, to.z - CREATURE_RADIUS, 0.0) / dir
            var high = SIMD[DType.float32, 4](
                to.x + CREATURE_RADIUS, to.y + CREATURE_HEIGHT, to.z + CREATURE_RADIUS, reach
            ) / dir
            var enters = min(low, high).reduce_max()
            if enters <= max(low, high).reduce_min() and enters < least:
                least = enters
                found = i
        return found

    def strike(mut self, mut world: World, i: Int, push: Vec3f) -> Bool:
        """Takes one of the strikes that a creature withstands. The last one leaves its corpse, and then it returns True."""
        self.slots[i].health -= 1
        if self.slots[i].health != 0:
            return False
        var at = self.slots[i].at
        var yaw = self.slots[i].yaw
        self._remove(world, i)
        self._fall(world, at, yaw, push)
        return True

    def _fall(mut self, mut world: World, at: Vec3f, yaw: Float32, push: Vec3f):
        var made = sim_spawn(world, "fallen", at, yaw)
        if not made:
            return
        _ = world.insert(made.value(), Spawned(SPAWNED_CREATURE))
        var parts = Array[Entity, CORPSE_PARTS](fill=Entity.INVALID)
        var chest = Entity.INVALID
        for i in range(world.relation_sources[ChildOf](made.value(), Span(parts))):
            if not world.has[Joint](parts[i]):  # All the others hang from it.
                chest = parts[i]
        _ = sim_apply_impulse(world, chest, push * CORPSE_PUSH)
        if self.corpses[self.next_corpse].chest.is_valid():
            _ = world.despawn_recursive(self.corpses[self.next_corpse].group)
        self.corpses[self.next_corpse] = Corpse(made.value(), chest, CORPSE_TICKS)
        self.next_corpse = (self.next_corpse + 1) % MAX_CORPSES

    def _expire_corpses(mut self, mut world: World):
        for i in range(MAX_CORPSES):
            if not self.corpses[i].chest.is_valid():
                continue
            self.corpses[i].ttl_ticks -= 1
            if self.corpses[i].ttl_ticks == 0:
                _ = world.despawn_recursive(self.corpses[i].group)
                self.corpses[i].chest = Entity.INVALID

    def corpse_position(self, world: World, i: Int) -> Optional[Vec3f]:
        """Where the chest of corpse `i` is, or None for a free one."""
        var at = Vec3f(0.0, 0.0, 0.0)
        var yaw = Float32(0.0)
        if not self.corpses[i].chest.is_valid() or not sim_ragdoll_pose(world, self.corpses[i].chest, at, yaw):
            return None
        return at

    def save(self, mut data: StateWriter):
        data.write(UInt16(self.spawn_wait))
        for i in range(MAX_CREATURES):
            var creature = self.slots[i]
            data.write(creature.at.x)
            data.write(creature.at.y)
            data.write(creature.at.z)
            data.write(creature.yaw)
            data.write(creature.health)
            data.write(creature.wait)

    def load(mut self, mut data: StateReader):
        """Reads what `save` wrote. Values out of range clear `data.ok`."""
        self.spawn_wait = Int(data.read[UInt16]())
        data.ok = data.ok and self.spawn_wait <= SPAWN_TICKS
        for i in range(MAX_CREATURES):
            var f = Array[Float32, 4](fill=0.0)
            for k in range(4):
                f[k] = data.read[Float32]()
                data.ok = data.ok and abs(f[k]) <= MAX_SAVED_VALUE  # False for a NaN too
            var health = data.read[UInt8]()
            var wait = data.read[UInt8]()
            data.ok = data.ok and health <= CREATURE_HEALTH and wait <= BITE_TICKS
            self.slots[i] = Creature(Entity.INVALID, Vec3f(f[0], f[1], f[2]), f[3], health, wait)

    def mix_state_hash(self, h_in: UInt64) -> UInt64:
        """Mixes the creatures, and which corpses lie for how long. The hash of the ECS world has the poses of their bodies."""
        var h = replay_fnv64_mix_u64(h_in, UInt64(self.spawn_wait))
        for i in range(MAX_CREATURES):
            var creature = self.slots[i]
            h = replay_fnv64_mix_u8(replay_fnv64_mix_u8(h, creature.health), creature.wait)
            h = replay_fnv64_mix_f32(replay_fnv64_mix_f32(h, creature.at.x), creature.at.y)
            h = replay_fnv64_mix_f32(replay_fnv64_mix_f32(h, creature.at.z), creature.yaw)
        for i in range(MAX_CORPSES):
            if self.corpses[i].chest.is_valid():
                h = replay_fnv64_mix_u64(h, self.corpses[i].chest.raw())
                h = replay_fnv64_mix_u64(h, UInt64(self.corpses[i].ttl_ticks))
        return h
