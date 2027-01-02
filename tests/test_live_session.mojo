"""Plays Goetia through `tick`, with the physics step and the input of a host and the templates of build_scene.py."""

from std.benchmark import keep
from std.ffi import external_call
from std.math import floor
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from anim_runtime.skin_runtime import SkinRuntime
from audio import MalphasAudioWorld
from ecs import Entity, Read, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_DISABLED, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_propagate_waves, ecs_spawn_archetype
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_KEY_DOWN, InputActionMap
from math.vec import Vec3f
from physics import (
    INVALID_BODY, PhysicsWorld, physics_get_position, physics_get_velocity, physics_raycast, physics_world_destroy,
)
from scene.scene_components import COLLIDER_BOX, COLLIDER_NONE, Collider, Joint, rhi_register_scene_components
from scene.scene_refs import ecs_bind_role, ecs_role_hash_bytes
from scene.scene_runtime import scene_world_init
from scene.scene_state import scene_set_root, scene_state_get
from sim_runtime import (
    FIXED_DT, HudBuffer, find_role, get_position, set_scale, sim_bind_cue_resource, sim_bind_hud_resource, sim_bind_motion_resource,
    sim_bind_physics_resource, sim_body_of, sim_build_physics, sim_cues, sim_hud, sim_step_physics_with_audio,
    sim_take_input, sim_world_destroy,
)
from sim_runtime.replay import sim_state_hash
from systems import (
    DEBRIS_BURST_COUNT, DEBRIS_TTL_TICKS, DEFAULT_WORLD_SEED, MAX_DEBRIS_BODIES, PLAYER_HEIGHT, ChunkPool, DebrisPool,
    GoetiaSession, Spawned, chunk_collider_bits, raycast_voxel_dda, tick, voxel_index,
)

comptime GROUP = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
comptime DRAWN = GROUP | COMP_RENDER
comptime UP = Vec3f(0.0, 1.0, 0.0)
comptime DOWN = Vec3f(0.0, -1.0, 0.0)
comptime MINE: UInt32 = UInt32(ord("F"))


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


struct Stage(Movable):
    """The scene, its bodies and the input of a host without a GPU."""

    var world: World
    var physics: PhysicsWorld
    var keys: InputActionMap
    var hud: HudBuffer
    var root: UInt64
    var ticks: UInt64
    var cues: Int  # Strikes that the ticks asked for

    def __init__(out self, creatures: Bool = True) raises:
        self.world = World.empty()
        self.physics = PhysicsWorld.empty()
        self.keys = InputActionMap.empty()
        self.hud = HudBuffer()
        self.hud.reserve(_alloc)
        self.ticks = 0
        self.cues = 0
        assert_equal(scene_world_init(self.world, _alloc, 1, 1024, _free), Int32(0))
        _ = rhi_register_scene_components(self.world, _alloc, _free)
        self.root = ecs_spawn_archetype(self.world.raw_mut(), _alloc, _free, GROUP, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
        scene_set_root(self.world, self.root)
        _ = self._template("chunk", GROUP | COMP_DISABLED)
        _ = self._template("debris", DRAWN | COMP_VELOCITY | COMP_DISABLED)
        var player = self._template("player", DRAWN)
        assert_true(self.world.insert(player, Collider(COLLIDER_NONE, 1.0, 1.0, 1.0, 0.7, 0.2, 0.0)))
        if creatures:
            self._creature_templates()
        assert_true(sim_build_physics(self.physics, self.world, _alloc, _free))
        sim_bind_motion_resource(self.world)

    def _template(mut self, role: StaticString, mask: UInt64) raises -> Entity:
        var made = ecs_spawn_archetype(self.world.raw_mut(), _alloc, _free, mask, 0, self.root, 0.0, 0.0, 0.0)
        var hash = ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length())
        assert_true(ecs_bind_role(self.world, _alloc, _free, hash, made))
        return Entity.from_raw(made)

    def _creature_templates(mut self) raises:
        """A live creature of one box, and a dead one with a chest, a head and two legs in place of the six parts of
        build_scene.py."""
        _ = self._part(self._template("creature", GROUP | COMP_DISABLED), DRAWN, Vec3f(0.0, 0.8, 0.0), Vec3f(0.5, 1.6, 0.3))
        var group = self._template("fallen", GROUP | COMP_DISABLED)
        var chest = self._part(group, DRAWN | COMP_VELOCITY, Vec3f(0.0, 0.95, 0.0), Vec3f(0.5, 0.6, 0.3))
        var head = self._part(group, DRAWN | COMP_VELOCITY, Vec3f(0.0, 1.47, 0.0), Vec3f(0.36, 0.36, 0.36))
        self._hang(head, chest, Vec3f(0.0, 0.32, 0.0), Vec3f(0.0, -0.2, 0.0), UP, 0.6)
        for side in [Float32(-0.14), Float32(0.14)]:
            var leg = self._part(group, DRAWN | COMP_VELOCITY, Vec3f(side, 0.32, 0.0), Vec3f(0.18, 0.6, 0.2))
            self._hang(leg, chest, Vec3f(side, -0.32, 0.0), Vec3f(0.0, 0.31, 0.0), DOWN, 0.7)

    def _part(mut self, group: Entity, mask: UInt64, at: Vec3f, size: Vec3f) raises -> Entity:
        var made = Entity.from_raw(ecs_spawn_archetype(
            self.world.raw_mut(), _alloc, _free, mask | COMP_DISABLED, 0, group.raw(), at.x, at.y, at.z
        ))
        set_scale(self.world, made, size)
        var shape = COLLIDER_BOX if mask & COMP_VELOCITY != 0 else COLLIDER_NONE
        assert_true(self.world.insert(made, Collider(shape, 1.0, 1.0, 1.0, 0.6, 0.2, 5.0)))
        return made

    def _hang(mut self, part: Entity, chest: Entity, held: Vec3f, own: Vec3f, axis: Vec3f, cone: Float32) raises:
        var joint = Joint.distance(chest.raw(), held, own, 0.0)
        joint.axis_x = axis.x
        joint.axis_y = axis.y
        joint.axis_z = axis.z
        joint.high_limit = cone
        assert_true(self.world.insert(part, joint))

    def step(mut self, ticks: Int):
        var audio = MalphasAudioWorld.empty()
        var scratch = Array[UInt8, 128](fill=0)
        for _ in range(ticks):
            _ = sim_step_physics_with_audio(
                self.world, self.physics, audio, UInt64(Int(scratch.unsafe_ptr())), 128, FIXED_DT
            )
            sim_bind_physics_resource(self.world, self.physics)
            sim_bind_cue_resource(self.world)
            self.keys.evaluate(FIXED_DT)
            sim_bind_hud_resource(self.world, self.hud, 1280, 720, 0, 0, True, self.keys)
            tick(self.world, self.keys, FIXED_DT)
            self.cues += sim_cues(self.world).value()[].count
            _ = sim_take_input(self.world, self.keys)
            self.keys.begin_frame(FIXED_DT, 0)
            _ = ecs_propagate_waves(self.world.raw_mut())
            self.ticks += 1
        keep(scratch)

    def hold(mut self, key: UInt32, ticks: Int):
        self.keys.push_event(INPUT_EVENT_KEY, key, 0.0, 0.0)
        self.step(ticks)
        self.keys.push_event(INPUT_EVENT_KEY_UP, key, 0.0, 0.0)

    def feet(self) -> Vec3f:
        return self.world.resource[GoetiaSession]().value().get().player.pos

    def broken(self) -> UInt64:
        return self.world.resource[GoetiaSession]().value().get().destruction.total_shattered

    def mine_one(mut self) raises:
        """Holds the key until a voxel breaks."""
        var before = self.broken()
        self.keys.push_event(INPUT_EVENT_KEY, MINE, 0.0, 0.0)
        for _ in range(200):
            self.step(1)
            if self.broken() != before:
                break
        self.keys.push_event(INPUT_EVENT_KEY_UP, MINE, 0.0, 0.0)
        assert_equal(self.broken(), before + 1)

    def copies(mut self) -> Int:
        var count = 0
        var found = self.world.query[Read[Spawned]]()
        for slab in found.read_slabs(self.world):
            count += len(slab)
        return count

    def state_hash(self) -> UInt64:
        return sim_state_hash(self.world, self.physics, SkinRuntime.empty(), self.ticks)

    def close(mut self):
        self.hud.release(_free)
        physics_world_destroy(self.physics, _free)
        sim_world_destroy(self.world, _free)


def test_collider_bits_go_by_x_y_z() raises:
    var pool = ChunkPool(1, 1, 1)
    pool.generate_chunk_at_slot(0, 0, 0, 0, DEFAULT_WORLD_SEED)
    _ = pool.clear_voxel_world(3, 5, 9)
    _ = pool.set_voxel_world(3, 9, 5, 0x10787E84, 128)
    var bits = chunk_collider_bits(pool, 0)
    for z in range(16):
        for y in range(16):
            for x in range(16):
                var voxel = x + 16 * (y + 16 * z)
                var solid = (bits[voxel >> 3] >> UInt8(voxel & 7)) & 1 != 0
                assert_equal(solid, pool.is_solid_local(0, voxel_index(x, y, z)), msg=String(x, " ", y, " ", z))


def test_player_stands_on_the_terrain() raises:
    var stage = Stage()
    stage.step(60)
    var feet = stage.feet()
    ref session = stage.world.resource[GoetiaSession]().value().get()
    assert_true(session.player.grounded)
    assert_true(feet.y >= 2.0, String("feet at ", feet.y))
    assert_equal(feet.y, floor(feet.y))
    assert_true(session.world.pool.is_solid_world(0, Int32(feet.y) - 1, 0))
    # The collider has the same ground, above the plane that the engine keeps at y = 0.
    var hit = physics_raycast(stage.physics, feet + Vec3f(0.0, 1.0, 0.0), DOWN, 30.0)
    assert_almost_equal(hit.distance, 1.0, atol=1e-3)

    var body = find_role(stage.world, "player").value()
    assert_almost_equal(get_position(stage.world, body).value().y, feet.y + PLAYER_HEIGHT * 0.5, atol=1e-4)
    var view = scene_state_get(stage.world)
    assert_equal((view.orbit_leads, view.capture_pointer), (UInt32(1), UInt32(1)))
    assert_true(sim_hud(stage.world).value()[].count >= 2)

    stage.hold(UInt32(ord("W")), 30)
    assert_true(stage.feet().z < feet.z - 0.5, "W walks toward -Z")
    stage.close()


def test_strike_opens_a_hole_and_debris_rests_in_it() raises:
    var stage = Stage()
    stage.step(30)
    var start = stage.feet()
    stage.hold(INPUT_KEY_DOWN, 60)
    stage.mine_one()
    assert_true(stage.cues >= 1)
    var below = Int32(start.y) - 1
    assert_false(stage.world.resource[GoetiaSession]().value().get().world.pool.is_solid_world(0, below, 0))
    assert_equal(stage.world.resource[GoetiaSession]().value().get().debris.active, DEBRIS_BURST_COUNT)

    stage.step(150)
    assert_true(stage.feet().y <= start.y - 1.0, "the player falls into the hole")
    var still = 0
    for i in range(DEBRIS_BURST_COUNT):
        ref session = stage.world.resource[GoetiaSession]().value().get()
        var body = sim_body_of(stage.physics, session.debris.records[i].entity)
        assert_true(body != INVALID_BODY)
        var at = physics_get_position(stage.physics, body)
        var place = String("debris ", i, " at ", at.x, " ", at.y, " ", at.z)
        assert_true(at.y > 1.0, place)
        var inside = session.world.pool.is_solid_world(Int32(floor(at.x)), Int32(floor(at.y)), Int32(floor(at.z)))
        assert_false(inside, place)
        # Half of a piece over the terrain, or more on top of others.
        assert_true(raycast_voxel_dda(session.world.pool, at, DOWN, 1.0).hit, place)
        if physics_get_velocity(stage.physics, body).length() < 0.1:
            still += 1
    assert_true(still >= DEBRIS_BURST_COUNT // 2, String(still, " pieces at rest"))

    # Without debris in the way, the collider is as deep as the voxels.
    stage.step(Int(DEBRIS_TTL_TICKS) - 140)
    ref session = stage.world.resource[GoetiaSession]().value().get()
    assert_equal(session.debris.active, 0)
    var top = Vec3f(0.5, start.y + 1.0, 0.5)
    var voxel = raycast_voxel_dda(session.world.pool, top, DOWN, 60.0)
    assert_true(voxel.dist > 1.99)
    assert_almost_equal(physics_raycast(stage.physics, top, DOWN, 60.0).distance, voxel.dist, atol=1e-3)
    stage.close()


def test_session_that_starts_again_leaves_no_copies() raises:
    """A hot reload hides the session from the new build, and its copies stay in the world."""
    var stage = Stage()
    stage.step(30)
    stage.hold(INPUT_KEY_DOWN, 60)
    stage.mine_one()
    assert_true(stage.copies() > DEBRIS_BURST_COUNT)
    _ = stage.world.take_resource[GoetiaSession]()
    stage.step(1)
    assert_equal(stage.broken(), 0)
    assert_equal(stage.copies(), 1)  # The collider that the first tick builds.
    stage.close()


def test_debris_ring_is_bounded() raises:
    var stage = Stage()
    var debris = DebrisPool()
    for burst in range(50):
        var thrown = debris.throw_burst(
            stage.world, Vec3f(0.0, 5.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0x10787E84, UInt64(burst)
        )
        assert_equal(thrown, DEBRIS_BURST_COUNT)
        assert_true(debris.active <= MAX_DEBRIS_BODIES)
    assert_equal(debris.active, MAX_DEBRIS_BODIES)
    assert_equal(stage.copies(), MAX_DEBRIS_BODIES)
    for _ in range(Int(DEBRIS_TTL_TICKS)):
        debris.expire(stage.world)
    assert_equal(debris.active, 0)
    assert_equal(stage.copies(), 0)
    stage.close()


def _play(turn_key: UInt32, turn: Int) raises -> UInt64:
    """Walks, turns with `turn_key` for `turn` ticks, digs twice and waits for the debris to fall."""
    var stage = Stage()
    stage.step(20)
    stage.hold(UInt32(ord("W")), 40)
    stage.hold(turn_key, turn)
    stage.hold(INPUT_KEY_DOWN, 60)
    stage.mine_one()
    stage.step(30)
    stage.mine_one()
    stage.step(60)
    var hash = stage.state_hash()
    stage.close()
    return hash


def test_same_input_ends_with_the_same_hash() raises:
    var right = UInt32(ord("D"))
    var left = UInt32(ord("A"))
    var first = _play(right, 20)
    assert_equal(_play(right, 20), first)
    assert_true(_play(left, 20) != first)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
