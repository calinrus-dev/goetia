"""Creatures on the stage of test_live_session: paths, bites, corpses on the terrain, saved games and equal hashes."""

from std.collections import List
from std.math import floor
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from ecs import ChildOf, Entity, StateReader, StateWriter
from hud.draw_list import HUD_SHAPE_GLYPH
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_KEY_LEFT
from math.vec import Vec3f
from physics import INVALID_BODY, physics_get_position, physics_get_velocity
from sim_runtime import get_position, sim_body_of, sim_hud
from systems import (
    BITE, CAM_MODE_THIRD_PERSON, CORPSE_PARTS, CORPSE_TICKS, CREATURE_HEALTH, MAX_CREATURES, PLAYER_HEALTH,
    SPAWN_TICKS, Creatures, GoetiaSession, PlayerController, raycast_voxel_dda,
)
from systems.creatures import MAX_CORPSES
from test_live_session import DOWN, MINE, Stage, _alloc, _free

comptime STONE: UInt32 = 0x10787E84
# What the release before the creatures saved after it broke the voxel (3, 27, 2).
comptime OLD_SAVE: StaticString = "474f45540100000001001ae7600000001300000000000000010000000000000000020000003f0000e0410000003f0000000000000000000000000000003f0000000007000000000000000100010000000000000001000000000000000100000000000000ffff230b"


def _level(mut session: GoetiaSession, x: Int32, z: Int32, height: Int32):
    """Makes `height` the top of a column, with three solid voxels below it."""
    for y in range(Int32(height), Int32(50)):
        _ = session.world.pool.clear_voxel_world(x, y, z)
    for y in range(Int32(height - 3), Int32(height)):
        if not session.world.pool.is_solid_world(x, y, z):
            _ = session.world.pool.set_voxel_world(x, y, z, STONE, 128)


def _flat_field(mut stage: Stage) raises -> Int32:
    """Levels the ground before the player and returns its height."""
    stage.step(1)
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    var height = Int32(session.player.pos.y)
    for x in range(Int32(-9), Int32(10)):
        for z in range(Int32(-15), Int32(4)):
            _level(session, x, z, height)
    return height


def _creature(stage: Stage) -> Vec3f:
    return stage.world.resource[GoetiaSession]().value().get().creatures.slots[0].at


def _health(stage: Stage) -> UInt8:
    return stage.world.resource[GoetiaSession]().value().get().player.health


def _colliders(stage: Stage) -> Int:
    return len(stage.world.resource[GoetiaSession]().value().get().colliders.entries)


def _flat_gap(a: Vec3f, b: Vec3f) -> Float32:
    return abs(a.x - b.x) + abs(a.z - b.z)


def test_creature_walks_around_a_pit_and_up_a_step() raises:
    var stage = Stage()
    var ground = _flat_field(stage)
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    for x in range(Int32(-9), Int32(10)):
        for z in range(Int32(-2), Int32(4)):
            _level(session, x, z, ground + 1)
    for x in range(Int32(-3), Int32(4)):
        for z in range(Int32(-8), Int32(-5)):
            _level(session, x, z, ground - 3)
    session.player = PlayerController.spawn_on_surface(session.world.pool, 0, 0)
    session.creatures.add(Vec3f(0.5, Float32(ground), -12.5))

    var widest = Float32(0.0)
    var last = _creature(stage)
    for _ in range(460):
        stage.step(1)
        var at = _creature(stage)
        var place = String(at.x, " ", at.y, " ", at.z)
        assert_false(abs(at.x - 0.5) < 3.5 and at.z > -8.0 and at.z < -5.0, String("over the pit at ", place))
        assert_true(abs(at.y - last.y) <= 0.11, String("jumps to ", place))
        widest = max(widest, abs(at.x - 0.5))
        last = at
        if _health(stage) != PLAYER_HEALTH:
            break
    assert_true(widest > 3.5)
    assert_equal(_health(stage), PLAYER_HEALTH - BITE)
    assert_equal(last.y, Float32(ground + 1))
    ref after = stage.world.resource[GoetiaSession]().value().get()
    var shown = get_position(stage.world, after.creatures.slots[0].entity).value()
    assert_equal((shown.x, shown.y, shown.z), (last.x, last.y, last.z))
    stage.close()


def test_no_bite_through_a_new_wall() raises:
    var stage = Stage()
    var ground = _flat_field(stage)
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    for x in range(Int32(-9), Int32(10)):
        _level(session, x, -1, ground + 2)
    session.creatures.add(Vec3f(0.5, Float32(ground), -1.25))  # Within reach, in a cell that the wall blocks
    stage.step(60)
    assert_equal(_health(stage), PLAYER_HEALTH)
    assert_true(_creature(stage).z < -2.0, "it walks away from the wall")
    stage.close()


def test_eight_creatures_plan_in_turn_and_a_respawn_removes_them() raises:
    var stage = Stage()
    var ground = Float32(_flat_field(stage))
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    session.creatures.spawn_wait = 0
    var starts = List[Vec3f]()
    for i in range(MAX_CREATURES + 1):
        starts.append(Vec3f(-7.5 + 5.0 * Float32(i % 4), ground, -12.5 + 4.0 * Float32(i // 4)))
        session.creatures.add(starts[i])
    for ticks in range(1, MAX_CREATURES + 1):
        stage.step(1)
        ref now = stage.world.resource[GoetiaSession]().value().get()
        var walking = 0  # A creature stands still until its first path.
        for i in range(MAX_CREATURES):
            walking += Int(_flat_gap(now.creatures.slots[i].at, starts[i]) > 0.0)
        assert_equal((walking, now.creatures.count()), (ticks, MAX_CREATURES))
    assert_equal(stage.copies(), MAX_CREATURES + _colliders(stage))

    var bodies = List[Entity]()
    ref hunted = stage.world.resource_mut[GoetiaSession]().value().get()
    hunted.player.health = 0
    for i in range(MAX_CREATURES):
        var part = Array[Entity, 1](fill=Entity.INVALID)
        _ = stage.world.relation_sources[ChildOf](hunted.creatures.slots[i].entity, Span(part))
        assert_true(stage.world.is_alive(part[0]))
        bodies.append(part[0])
    stage.step(1)
    assert_equal(stage.world.resource[GoetiaSession]().value().get().creatures.count(), 0)
    assert_equal(stage.copies(), _colliders(stage))
    for body in bodies:
        assert_false(stage.world.is_alive(body))
    stage.close()


def test_grid_is_built_again_only_after_a_change() raises:
    var stage = Stage()
    var ground = _flat_field(stage)
    stage.world.resource_mut[GoetiaSession]().value().get().creatures.add(Vec3f(0.5, Float32(ground), -12.5))
    stage.step(60)
    # A wrong height in a corner that no creature visits lasts until the next build.
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    var height = session.creatures.heights[0]
    session.creatures.heights[0] = -1.0
    stage.step(60)
    ref still = stage.world.resource_mut[GoetiaSession]().value().get()
    assert_equal(still.creatures.heights[0], -1.0)
    _ = still.world.pool.clear_voxel_world(5, ground - 1, -5)
    stage.step(1)
    assert_equal(stage.world.resource[GoetiaSession]().value().get().creatures.heights[0], height)
    stage.close()


def test_bites_kill_and_the_respawn_keeps_the_edits() raises:
    var stage = Stage()
    stage.step(1)
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    var home = session.player.pos
    var top = Int32(PlayerController.spawn_on_surface(session.world.pool, 3, 2).pos.y) - 1
    assert_true(session.world.pool.clear_voxel_world(3, top, 2))
    session.world.edits.record(session.world.pool, 3, top, 2)
    var edits = session.world.edits.bytes

    session.world.fill_ring(56.0, 0.0)  # A ring without the chunk of the edit
    session.player = PlayerController.spawn_on_surface(session.world.pool, 56, 0)
    session.player.camera_mode = CAM_MODE_THIRD_PERSON
    session.creatures.add(session.player.pos + Vec3f(1.0, 0.0, 0.0))
    stage.step(1)
    assert_equal(_health(stage), PLAYER_HEALTH - BITE)
    var ticks = 0
    while _health(stage) != PLAYER_HEALTH and ticks < 450:
        stage.step(1)
        ticks += 1
    ref after = stage.world.resource[GoetiaSession]().value().get()
    assert_equal(after.player.health, PLAYER_HEALTH)
    assert_equal((after.player.pos.x, after.player.pos.y, after.player.pos.z), (home.x, home.y, home.z))
    assert_equal((after.creatures.count(), after.player.camera_mode), (0, CAM_MODE_THIRD_PERSON))
    assert_true(after.notice == "YOU DIED")
    assert_equal(after.world.edits.bytes, edits)
    assert_false(after.world.pool.is_solid_world(3, top, 2))
    stage.close()


def _kill_ahead(mut stage: Stage) raises -> Array[Entity, CORPSE_PARTS]:
    """Strikes a creature that comes from -Z until it falls, and returns the parts of its corpse."""
    var ground = _flat_field(stage)
    stage.world.resource_mut[GoetiaSession]().value().get().creatures.add(Vec3f(0.5, Float32(ground), -5.5))
    stage.step(1)
    var text = String("")
    for quad in sim_hud(stage.world).value()[].view():
        if quad.shape == HUD_SHAPE_GLYPH:
            text += chr(Int(quad.glyph))
    assert_equal(text, "CREATURE1GRANITE")
    stage.keys.push_event(INPUT_EVENT_KEY, MINE, 0.0, 0.0)
    stage.step(1)
    assert_equal(stage.world.resource[GoetiaSession]().value().get().creatures.slots[0].health, CREATURE_HEALTH - 1)
    var ticks = 0
    while stage.world.resource[GoetiaSession]().value().get().creatures.count() != 0 and ticks < 100:
        stage.step(1)
        ticks += 1
    stage.keys.push_event(INPUT_EVENT_KEY_UP, MINE, 0.0, 0.0)
    ref session = stage.world.resource[GoetiaSession]().value().get()
    assert_equal(session.creatures.count(), 0)
    assert_equal((session.world.edits.bytes, session.destruction.total_shattered), (0, UInt64(0)))
    var parts = Array[Entity, CORPSE_PARTS](fill=Entity.INVALID)
    assert_equal(stage.world.relation_sources[ChildOf](session.creatures.corpses[0].group, Span(parts)), 4)
    return parts^


def _check_rest(stage: Stage, parts: Array[Entity, CORPSE_PARTS]) raises:
    """The bodies lie on the voxels, still and in one piece."""
    ref session = stage.world.resource[GoetiaSession]().value().get()
    ref pool = session.world.pool
    var chest = physics_get_position(stage.physics, sim_body_of(stage.physics, session.creatures.corpses[0].chest))
    for i in range(4):
        var body = sim_body_of(stage.physics, parts[i])
        assert_true(body != INVALID_BODY)
        var at = physics_get_position(stage.physics, body)
        var place = String("part ", i, " at ", at.x, " ", at.y, " ", at.z)
        assert_false(pool.is_solid_world(Int32(floor(at.x)), Int32(floor(at.y)), Int32(floor(at.z))), place)
        assert_true(raycast_voxel_dda(pool, at, DOWN, 1.0).hit, place)
        assert_true((at - chest).length() < 0.9, place)
        assert_true(physics_get_velocity(stage.physics, body).length() < 0.1, place)


def test_corpse_rests_on_the_terrain_and_goes_away() raises:
    var stage = Stage()
    var parts = _kill_ahead(stage)
    stage.step(300)
    _check_rest(stage, parts)
    stage.step(Int(CORPSE_TICKS) - 300)
    for i in range(4):
        assert_false(stage.world.is_alive(parts[i]))
    stage.close()


def test_corpse_keeps_its_colliders_when_the_player_leaves() raises:
    var stage = Stage()
    var parts = _kill_ahead(stage)
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    session.world.fill_ring(30.5, 0.5)  # Keeps the chunk of the corpse, 14 m from the player
    session.player = PlayerController.spawn_on_surface(session.world.pool, 30, 0)
    stage.step(300)
    _check_rest(stage, parts)
    stage.close()


def test_fifth_corpse_removes_the_first() raises:
    var stage = Stage()
    var creatures = Creatures()
    var groups = List[Entity]()
    var parts = Array[Entity, CORPSE_PARTS](fill=Entity.INVALID)
    for k in range(MAX_CORPSES + 1):
        creatures.add(Vec3f(2.0 * Float32(k), 5.0, 0.0))
        for strike in range(Int(CREATURE_HEALTH)):
            assert_equal(creatures.strike(stage.world, 0, DOWN), strike == Int(CREATURE_HEALTH) - 1)
        groups.append(creatures.corpses[k % MAX_CORPSES].group)
        if k == 0:
            assert_equal(stage.world.relation_sources[ChildOf](groups[0], Span(parts)), 4)
    for k in range(MAX_CORPSES + 1):
        assert_equal(stage.world.is_alive(groups[k]), k != 0)
    for i in range(4):
        assert_false(stage.world.is_alive(parts[i]))
    assert_equal(stage.copies(), MAX_CORPSES)
    stage.close()


def _bytes_of(hex: StaticString, out_: OpaquePointer[MutUntrackedOrigin]) raises -> Int:
    var size = hex.byte_length() // 2
    for i in range(size):
        out_.unsafe_bitcast[UInt8]()[unsafe_offset=i] = UInt8(atol(hex[byte=2 * i : 2 * i + 2], 16))
    return size


def test_old_save_loads_with_full_health_and_no_creatures() raises:
    var page = _alloc(4096, 64).value()
    var size = _bytes_of(OLD_SAVE, page)
    var reader = StateReader(page.unsafe_bitcast[UInt8](), size, True)
    var session = GoetiaSession(reader)
    assert_true(reader.ok and reader.remaining == 0)
    assert_equal((session.block, session.player.yaw, session.destruction.total_shattered), (2, Float32(0.5), UInt64(1)))
    assert_equal(len(session.world.edits.chunks), 1)
    assert_false(session.world.pool.is_solid_world(3, 27, 2))
    assert_equal(session.world.world_state_hash(), UInt64(15231673220508812569))
    assert_equal((session.player.health, session.creatures.count()), (PLAYER_HEALTH, 0))

    var data = StateWriter(page.unsafe_bitcast[UInt8](), 4096, 0)
    session.save(data)
    page.unsafe_bitcast[UInt32]()[unsafe_offset=1] = 1
    reader = StateReader(page.unsafe_bitcast[UInt8](), data.size, True)
    _ = GoetiaSession(reader)
    assert_false(reader.ok and reader.remaining == 0, "the new bytes under the old version")
    _free(page, 4096)


def test_old_save_stays_without_creatures() raises:
    """The world of an old save has no templates to copy. Every new creature then frees its slot again."""
    var stage = Stage(creatures=False)
    var page = _alloc(4096, 64).value()
    var reader = StateReader(page.unsafe_bitcast[UInt8](), _bytes_of(OLD_SAVE, page), True)
    var session = GoetiaSession(reader)
    assert_true(reader.ok)
    _ = stage.world.insert_resource(session^)
    var tries = 0
    for _ in range(2 * SPAWN_TICKS + 60):
        var wait = stage.world.resource[GoetiaSession]().value().get().creatures.spawn_wait
        stage.step(1)
        ref after = stage.world.resource[GoetiaSession]().value().get()
        tries += Int(after.creatures.spawn_wait > wait)
        assert_equal((after.creatures.count(), after.creatures.agents.count), (0, 0))
    assert_equal(tries, 2)
    assert_equal(stage.copies(), _colliders(stage))
    assert_equal(_health(stage), PLAYER_HEALTH)
    stage.close()
    _free(page, 4096)


def test_saved_creatures_go_on_with_the_hunt() raises:
    var stage = Stage()
    var ground = _flat_field(stage)
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    session.creatures.add(Vec3f(0.5, Float32(ground), -9.5))
    session.creatures.add(Vec3f(4.5, Float32(ground), -9.5))
    stage.step(30)
    ref saved = stage.world.resource_mut[GoetiaSession]().value().get()
    saved.player.health = 30
    var page = _alloc(4096, 64).value()
    var bytes = page.unsafe_bitcast[UInt8]()
    var edits = saved.world.edits.copy()
    saved.world.edits = type_of(edits)()
    var data = StateWriter(bytes, 4096, 0)
    saved.save(data)
    saved.world.edits = edits^
    var reader = StateReader(bytes, data.size, True)
    var loaded = GoetiaSession(reader)
    assert_true(reader.ok and reader.remaining == 0)
    assert_equal(loaded.creatures.mix_state_hash(0), saved.creatures.mix_state_hash(0))
    assert_equal((loaded.player.health, loaded.creatures.count()), (UInt8(30), 2))

    # Health of the player, ticks to the next creature, and the position, health and wait of the first one.
    var tail = data.size - 3 - 18 * MAX_CREATURES
    for case_ in [(tail, 0), (tail, 101), (tail + 2, 0xFF), (tail + 6, 0x7F), (tail + 19, 6), (tail + 20, 46)]:
        var good = bytes[unsafe_offset=case_[0]]
        bytes[unsafe_offset=case_[0]] = UInt8(case_[1])
        reader = StateReader(bytes, data.size, True)
        _ = GoetiaSession(reader)
        assert_false(reader.ok, String("byte ", case_[0] - tail))
        bytes[unsafe_offset=case_[0]] = good

    # The stage takes the loaded session in place of its own, as after L.
    loaded.world = saved.world.copy()
    var before = loaded.creatures.slots[0].at
    var old = Array[Entity, 1](fill=Entity.INVALID)
    _ = stage.world.relation_sources[ChildOf](saved.creatures.slots[0].entity, Span(old))
    assert_true(stage.world.is_alive(old[0]))
    _ = stage.world.take_resource[GoetiaSession]()
    _ = stage.world.insert_resource(loaded^)
    stage.step(1)
    assert_false(stage.world.is_alive(old[0]), "the body of a creature of the saved session")
    stage.step(59)
    ref after = stage.world.resource[GoetiaSession]().value().get()
    assert_equal(after.creatures.count(), 2)
    assert_true((_creature(stage) - after.player.pos).length() < (before - after.player.pos).length() - 1.0)
    stage.close()
    _free(page, 4096)


def _hunt(turn: Int) raises -> UInt64:
    """Waits for the creatures that come on their own, turns, and strikes what comes near."""
    var stage = Stage()
    stage.step(SPAWN_TICKS + 20)
    assert_true(stage.world.resource[GoetiaSession]().value().get().creatures.count() == 1)
    stage.hold(INPUT_KEY_LEFT, turn)
    stage.hold(UInt32(ord("W")), 60)
    stage.hold(MINE, 120)
    stage.world.resource_mut[GoetiaSession]().value().get().creatures.add(
        stage.feet() + Vec3f(1.5, 0.0, 0.0)
    )
    stage.step(SPAWN_TICKS)
    var hash = stage.state_hash()
    stage.close()
    return hash


def test_same_hunt_ends_with_the_same_hash() raises:
    var first = _hunt(20)
    assert_equal(_hunt(20), first)
    assert_true(_hunt(30) != first)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
