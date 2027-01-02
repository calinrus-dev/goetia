"""Edits that outlive their chunk, saved games, placement, collider reuse and the HUD, on the stage of test_live_session."""

from std.benchmark import keep
from std.collections import List
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from abi.host import VOXEL_FLAG_EMISSIVE, GpuTelemetry, SwarmTable
from ecs import StateReader, StateWriter
from ecs.world_storage import ecs_restore_resources, ecs_save_resources
from hud.draw_list import HUD_SHAPE_GLYPH
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_KEY_DOWN, INPUT_KEY_UP, InputActionMap
from math.vec import Vec3f
from physics import physics_raycast
from scene.scene_state import scene_capture_pointer, scene_state_get
from sim_runtime import get_position, sim_bind_host_swarm_resource, sim_hud
from sim_runtime.scene_request import sim_answer_save
from systems import (
    BLOCK_COUNT, CELL_EDIT_BYTES, CHUNK_EDIT_BYTES, CHUNK_VOXELS, DEBRIS_BURST_COUNT, DEFAULT_WORLD_SEED, LAMP_ARGB,
    MAX_CREATURES, NOTICE_TICKS, DebrisPool, GoetiaSession, GoetiaWorld, PlayerController, Creatures, TerrainColliders, hud_color, placeable_block,
    WorldEdits, voxel_index, world_to_chunk_coord, world_to_local_coord,
)
from systems.gameplay import HAND_TICKS
from test_live_session import DOWN, Stage, _alloc, _free

comptime MINE: UInt32 = UInt32(ord("F"))
comptime PLACE: UInt32 = UInt32(ord("G"))
comptime SAVE: UInt32 = UInt32(ord("K"))
comptime LOAD: UInt32 = UInt32(ord("L"))
comptime PAGE: Int = 65536
comptime ONE_EDIT: Int = CHUNK_EDIT_BYTES + CELL_EDIT_BYTES
comptime HEALTH_BAR_QUADS: Int = 6  # Four edges, the background and the fill
comptime RECORD_BYTES: Int = 40  # Before the value in a saved game


def _offset(world: GoetiaWorld, x: Int32, y: Int32, z: Int32) -> Int:
    var slot = world.pool.find_resident_slot(world_to_chunk_coord(x), world_to_chunk_coord(y), world_to_chunk_coord(z))
    return slot * CHUNK_VOXELS + voxel_index(world_to_local_coord(x), world_to_local_coord(y), world_to_local_coord(z))


def _dig(mut world: GoetiaWorld, x: Int32, y: Int32, z: Int32) raises:
    assert_true(world.pool.clear_voxel_world(x, y, z))
    _ = world.swarm.sync_voxel_broken(world.pool, x, y, z)
    world.edits.record(world.pool, x, y, z)


def test_hole_survives_a_walk_out_of_the_ring() raises:
    var world = GoetiaWorld(DEFAULT_WORLD_SEED, 3, 4, 3, 65536, 4)
    world.fill_ring(0.0, 0.0)
    var top = Int32(PlayerController.spawn_on_surface(world.pool, 0, 0).pos.y) - 1
    var plain = world.copy()
    _dig(world, 0, top, 0)
    var cy = world_to_chunk_coord(top)
    var digest = world.pool.headers[world.pool.find_resident_slot(0, cy, 0)].state_digest
    var solid = world.pool.headers[world.pool.find_resident_slot(0, cy, 0)].solid_count

    world.fill_ring(80.0, 0.0)
    plain.fill_ring(80.0, 0.0)
    assert_equal(world.pool.find_resident_slot(0, cy, 0), -1)
    assert_equal(world.tick_count, plain.tick_count)
    assert_true(world.world_state_hash() != plain.world_state_hash(), "the hash has the edits of chunks out of the ring")

    world.fill_ring(0.0, 0.0)
    var slot = world.pool.find_resident_slot(0, cy, 0)
    assert_false(world.pool.is_solid_world(0, top, 0))
    assert_equal(world.pool.headers[slot].state_digest, digest)
    assert_equal(world.pool.headers[slot].solid_count, solid)
    assert_equal(world.swarm.active_count + world.swarm.free_top, world.swarm.capacity)


def _count_configure(ctx: OpaquePointer[MutUntrackedOrigin], count: UInt32, mode: UInt32) abi("C") -> Int32:
    ctx.unsafe_bitcast[UInt32]()[] += 1
    return 0


def _accept_voxels(
    ctx: OpaquePointer[MutUntrackedOrigin], first: UInt32, voxels: OpaquePointer[ImmAnyOrigin], count: UInt32
) abi("C") -> Int32:
    return 0


def _save_and_drop(mut stage: Stage, page: OpaquePointer[MutUntrackedOrigin]) raises:
    """Leaves the world as the engine does after a load: with the entities of the save and the bytes of the session."""
    var data = StateWriter(page.unsafe_bitcast[UInt8](), PAGE, 0)
    assert_equal(ecs_save_resources(stage.world.raw(), data), UInt32(1))
    assert_true(data.size <= PAGE)
    _ = stage.world.take_resource[GoetiaSession]()


def test_load_keeps_edits_and_binds_the_host_again() raises:
    var stage = Stage()
    var calls = _alloc(64, 64).value()
    var table = _alloc(64, 64).value()
    table.unsafe_bitcast[SwarmTable]()[] = SwarmTable(calls, _count_configure, _accept_voxels, 1048576, 0)
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = UInt64(Int(table))
    sim_bind_host_swarm_resource(stage.world, UInt64(Int(Pointer(to=gpu))))
    keep(gpu)

    stage.step(30)
    var below = Int32(stage.feet().y) - 1
    stage.hold(INPUT_KEY_DOWN, 60)
    stage.mine_one()
    stage.hold(UInt32(ord("3")), 1)
    assert_equal(calls.unsafe_bitcast[UInt32]()[], UInt32(1))
    assert_true(stage.copies() > DEBRIS_BURST_COUNT)
    ref before = stage.world.resource[GoetiaSession]().value().get()
    var hash = before.player.mix_state_hash(before.world.world_state_hash())
    var edit_bytes = before.world.edits.bytes
    assert_true(edit_bytes >= ONE_EDIT)

    var page = _alloc(UInt64(PAGE), 64).value()
    _save_and_drop(stage, page)
    assert_true(ecs_restore_resources(stage.world.raw_mut(), page.unsafe_bitcast[UInt8](), 1))
    stage.keys = InputActionMap.empty()
    scene_capture_pointer(stage.world, False)

    ref loaded = stage.world.resource[GoetiaSession]().value().get()
    assert_equal(loaded.player.mix_state_hash(loaded.world.world_state_hash()), hash)
    assert_equal(loaded.world.edits.bytes, edit_bytes)
    assert_equal((loaded.block, loaded.debris.active, loaded.bound), (2, 0, False))
    assert_false(loaded.world.pool.is_solid_world(0, below, 0))

    stage.step(1)
    assert_true(stage.world.resource[GoetiaSession]().value().get().bound)
    assert_equal(stage.broken(), 1)
    assert_equal(stage.copies(), 1)  # The collider that the first tick builds.
    assert_true(stage.keys.action_binding_count > 0)
    assert_equal(scene_state_get(stage.world).capture_pointer, UInt32(1))
    assert_equal(calls.unsafe_bitcast[UInt32]()[], UInt32(2))
    stage.close()
    _free(page, UInt64(PAGE))
    _free(table, 64)
    _free(calls, 64)


def test_damaged_save_starts_a_new_game() raises:
    var stage = Stage()
    stage.step(30)
    stage.hold(INPUT_KEY_DOWN, 60)
    stage.mine_one()
    var page = _alloc(UInt64(PAGE), 64).value()
    _save_and_drop(stage, page)
    page.unsafe_bitcast[UInt8]()[unsafe_offset=RECORD_BYTES] ^= 1
    assert_true(ecs_restore_resources(stage.world.raw_mut(), page.unsafe_bitcast[UInt8](), 1))
    stage.step(1)
    assert_equal(stage.broken(), 0)
    assert_equal(stage.world.resource[GoetiaSession]().value().get().world.edits.bytes, 0)
    assert_equal(stage.copies(), 1)
    stage.close()
    _free(page, UInt64(PAGE))


def _fits(page: OpaquePointer[MutUntrackedOrigin], size: Int) -> Bool:
    """What the engine asks before it takes a loaded value."""
    var reader = StateReader(page.unsafe_bitcast[UInt8](), size, True)
    var session = GoetiaSession(reader)
    keep(session.block)
    return reader.ok and reader.remaining == 0


def test_bytes_that_do_not_fit_are_refused() raises:
    var session = GoetiaSession()
    session.init_runtime()
    var top = Int32(session.player.pos.y) - 1
    _dig(session.world, 0, top, 0)
    _dig(session.world, 1, Int32(PlayerController.spawn_on_surface(session.world.pool, 1, 0).pos.y) - 1, 0)
    var page = _alloc(UInt64(PAGE), 64).value()
    var bytes = page.unsafe_bitcast[UInt8]()
    var data = StateWriter(bytes, PAGE, 0)
    session.save(data)
    var size = data.size
    assert_true(_fits(page, size))

    for short in [0, 3, 40, 78, 90, 104, 111, size - 8, size - 1, size + 8]:
        assert_false(_fits(page, short), String("size ", short))

    # Version 1 ends after the edits.
    var old_size = size - 3 - 18 * MAX_CREATURES
    bytes[unsafe_offset=4] = 1
    assert_true(_fits(page, old_size))
    for short in [90, 104, old_size - 1]:
        assert_false(_fits(page, short), String("size ", short, " of version 1"))
    bytes[unsafe_offset=4] = 2

    # Offset of a byte and its bad value, in the order of `GoetiaSession.save`.
    var cases: List[Tuple[Int, Int]] = [
        (0, 0),  # Magic
        (4, 3),  # Version
        (32, 200),  # Ticks until the next strike
        (33, BLOCK_COUNT),
        (37, 0x7F),  # A position of 1e38
        (66, 99),  # Coyote ticks
        (75, 2),  # Camera mode
        (76, 9),  # More chunks than there are
        (84, 4),  # A chunk over the ring
        (92, 0),  # A chunk without cells
        (100, 1),  # Air with the base hardness of a solid voxel
        (103, 0xFF),  # Voxel index
    ]
    for case_ in cases:
        var good = bytes[unsafe_offset=case_[0]]
        bytes[unsafe_offset=case_[0]] = UInt8(case_[1])
        assert_false(_fits(page, size), String("byte ", case_[0]))
        bytes[unsafe_offset=case_[0]] = good
    assert_true(_fits(page, size))

    var first = session.world.edits.chunks[0].cells[0]
    session.world.edits.chunks[0].cells.append(first)
    data = StateWriter(bytes, PAGE, 0)
    session.save(data)
    assert_false(_fits(page, data.size), "one voxel twice")
    _free(page, UInt64(PAGE))


def _check_lamp(world: GoetiaWorld, y: Int32, solid_count: Int) raises:
    var at = _offset(world, 0, y, 0)
    assert_true(world.pool.is_solid_world(0, y, 0))
    assert_equal(world.pool.color_argb[at], LAMP_ARGB)
    assert_equal(Int(world.pool.headers[at // CHUNK_VOXELS].solid_count), solid_count)
    assert_equal(world.swarm.instances[Int(world.pool.swarm_slot_map[at])].flags, VOXEL_FLAG_EMISSIVE)


def test_lamp_survives_a_walk_and_a_load_within_max_bytes() raises:
    var session = GoetiaSession()
    session.init_runtime()
    var y = Int32(session.player.pos.y)
    var slot = _offset(session.world, 0, y, 0) // CHUNK_VOXELS
    var solid = Int(session.world.pool.headers[slot].solid_count) + 1
    assert_false(session.world.pool.is_solid_world(0, y, 0))
    assert_true(session.world.pool.set_voxel_world(0, y, 0, LAMP_ARGB, placeable_block(3).hardness))
    session.world.edits.record(session.world.pool, 0, y, 0)
    _ = session.world.swarm.sync_voxel_placed(session.world.pool, 0, y, 0)
    _check_lamp(session.world, y, solid)

    session.world.fill_ring(80.0, 0.0)
    assert_equal(session.world.pool.find_resident_slot(0, world_to_chunk_coord(y), 0), -1)
    session.world.fill_ring(0.0, 0.0)
    _check_lamp(session.world, y, solid)

    var page = _alloc(UInt64(PAGE), 64).value()
    var bytes = page.unsafe_bitcast[UInt8]()
    var data = StateWriter(bytes, PAGE, 0)
    session.save(data)
    var reader = StateReader(bytes, data.size, True)
    var loaded = GoetiaSession(reader)
    assert_true(reader.ok)
    _check_lamp(loaded.world, y, solid)

    data = StateWriter(bytes, PAGE, 0)
    session.world.edits.save(data)
    for room in [ONE_EDIT, ONE_EDIT - 1]:
        var edits = WorldEdits(room)
        reader = StateReader(bytes, data.size, True)
        edits.load(reader, session.world.pool.ring_y)
        assert_equal(reader.ok, room == ONE_EDIT)
        assert_equal(len(edits.chunks), 1 if room == ONE_EDIT else 0)
    _free(page, UInt64(PAGE))


def _face_a_wall(mut stage: Stage, hardness: UInt8 = 128) raises -> Int32:
    """Puts a voxel 3 m in front of the eyes, with air before it, and returns its height."""
    stage.step(30)
    var y = Int32(stage.feet().y) + 1
    ref session = stage.world.resource_mut[GoetiaSession]().value().get()
    for z in [Int32(-1), Int32(-2)]:
        if session.world.pool.clear_voxel_world(0, y, z):
            _ = session.world.swarm.sync_voxel_broken(session.world.pool, 0, y, z)
    assert_true(session.world.pool.set_voxel_world(0, y, -3, 0x10787E84, hardness))
    _ = session.world.swarm.sync_voxel_placed(session.world.pool, 0, y, -3)
    return y


def test_keys_choose_and_place_blocks() raises:
    var stage = Stage()
    var y = _face_a_wall(stage)
    stage.hold(UInt32(ord("4")), 1)
    stage.hold(PLACE, 1)
    ref lit = stage.world.resource[GoetiaSession]().value().get()
    var at = _offset(lit.world, 0, y, -2)
    assert_equal(lit.world.pool.color_argb[at], LAMP_ARGB)
    assert_equal(lit.world.pool.hardness_mask[at], placeable_block(3).hardness)
    assert_equal(lit.world.swarm.instances[Int(lit.world.pool.swarm_slot_map[at])].flags, VOXEL_FLAG_EMISSIVE)
    assert_equal(lit.world.edits.bytes, ONE_EDIT)

    stage.step(12)
    stage.hold(UInt32(ord("1")), 1)
    stage.hold(PLACE, 1)
    ref built = stage.world.resource[GoetiaSession]().value().get()
    at = _offset(built.world, 0, y, -1)
    assert_equal(built.world.pool.color_argb[at], placeable_block(0).argb)
    assert_equal(built.world.swarm.instances[Int(built.world.pool.swarm_slot_map[at])].flags, UInt32(0))
    assert_equal(built.world.edits.bytes, ONE_EDIT + CELL_EDIT_BYTES)

    stage.step(12)
    stage.hold(PLACE, 1)  # The next cell is the one of the player.
    ref last = stage.world.resource[GoetiaSession]().value().get()
    assert_false(last.world.pool.is_solid_world(0, y, 0))
    assert_equal(last.world.edits.bytes, ONE_EDIT + CELL_EDIT_BYTES)
    stage.close()


def _gap_ahead(stage: Stage, y: Int32) -> Float32:
    """Distance that the physics of the engine measures from the axis of the player to the next surface toward -Z."""
    return physics_raycast(stage.physics, Vec3f(0.5, Float32(y) + 0.5, 0.5), Vec3f(0.0, 0.0, -1.0), 10.0).distance


def test_held_key_builds_solid_blocks_that_can_be_mined() raises:
    var stage = Stage()
    var y = _face_a_wall(stage)
    stage.step(12)
    assert_almost_equal(_gap_ahead(stage, y), 2.5, atol=1e-3)

    stage.keys.push_event(INPUT_EVENT_KEY, PLACE, 0.0, 0.0)
    stage.step(1 + HAND_TICKS)
    assert_almost_equal(_gap_ahead(stage, y), 1.5, atol=1e-3)
    assert_false(stage.world.resource[GoetiaSession]().value().get().world.pool.is_solid_world(0, y, -1))
    stage.step(1)
    assert_true(stage.world.resource[GoetiaSession]().value().get().world.pool.is_solid_world(0, y, -1))
    stage.keys.push_event(INPUT_EVENT_KEY_UP, PLACE, 0.0, 0.0)
    stage.step(1)
    assert_almost_equal(_gap_ahead(stage, y), 0.5, atol=1e-3)

    stage.mine_one()
    ref mined = stage.world.resource[GoetiaSession]().value().get()
    assert_false(mined.world.pool.is_solid_world(0, y, -1))
    assert_true(mined.world.pool.is_solid_world(0, y, -2))
    assert_equal(mined.world.edits.bytes, ONE_EDIT + CELL_EDIT_BYTES)
    stage.close()


def test_full_edits_leave_the_world_as_it_is() raises:
    var stage = Stage()
    var y = _face_a_wall(stage)
    stage.world.resource_mut[GoetiaSession]().value().get().world.edits.max_bytes = ONE_EDIT
    stage.hold(PLACE, 1)
    stage.step(12)
    stage.hold(PLACE, 1)
    ref full = stage.world.resource[GoetiaSession]().value().get()
    assert_true(full.world.pool.is_solid_world(0, y, -2))
    assert_false(full.world.pool.is_solid_world(0, y, -1))
    assert_equal(full.world.edits.bytes, ONE_EDIT)
    assert_true(full.notice == "EDITS FULL")

    # A voxel that has its edit already can still change.
    stage.step(12)
    stage.hold(MINE, 1)
    ref mined = stage.world.resource[GoetiaSession]().value().get()
    var mask = mined.world.pool.hardness_mask[_offset(mined.world, 0, y, -2)]
    assert_true(mask > placeable_block(0).hardness)
    assert_equal(UInt8((mined.world.edits.chunks[0].cells[0] >> 40) & 0xFF), mask)
    assert_equal(mined.world.edits.bytes, ONE_EDIT)
    stage.close()


def test_colliders_reuse_entities_across_a_chunk_border() raises:
    var stage = Stage()
    var world = GoetiaWorld(DEFAULT_WORLD_SEED, 3, 4, 3, 65536, 4)
    var colliders = TerrainColliders(world.pool.capacity)
    var debris = DebrisPool()
    var creatures = Creatures()
    var known = 0
    for x in [Int32(8), Int32(24), Int32(56)]:  # The next chunk, and then a ring without a chunk of the first one
        world.fill_ring(Float32(x), 8.0)
        var feet = PlayerController.spawn_on_surface(world.pool, x, 8).pos
        var old = colliders.entries.copy()
        for _ in range(world.pool.capacity):
            colliders.step(stage.world, world.pool, feet, debris, creatures)
        var used = 0
        for i in range(len(colliders.entries)):
            var entry = colliders.entries[i]
            if i < len(old):
                assert_true(entry.entity.raw() == old[i].entity.raw(), "an entity stays in its entry")
            if entry.chunk < 0:
                continue
            used += 1
            var hdr = world.pool.headers[entry.chunk]
            assert_equal((entry.generation, entry.solid_edits), (hdr.generation, hdr.solid_edits))
            var at = get_position(stage.world, entry.entity).value()
            assert_equal((at.x, at.y, at.z), (Float32(hdr.cx) * 16.0, Float32(hdr.cy) * 16.0, Float32(hdr.cz) * 16.0))
        assert_true(used > 0)
        assert_true(len(colliders.entries) <= world.pool.capacity)
        assert_equal(stage.copies(), len(colliders.entries))
        if x == 56:
            assert_equal(len(colliders.entries), max(known, used))  # No new entity while an old one was free
        known = len(colliders.entries)
    stage.close()


def _check_ground(stage: Stage, feet: Vec3f) raises:
    var hit = physics_raycast(stage.physics, feet + Vec3f(0.0, 1.0, 0.0), DOWN, 60.0)
    assert_almost_equal(hit.distance, 1.0, atol=1e-3)


def test_recycled_colliders_follow_the_player() raises:
    var stage = Stage()
    stage.step(30)
    var home = stage.feet()
    _check_ground(stage, home)
    var copies = stage.copies()

    for x in [Int32(56), Int32(0)]:  # A ring without any chunk of the first one, and back
        ref session = stage.world.resource_mut[GoetiaSession]().value().get()
        session.world.fill_ring(Float32(x), 0.0)
        session.player = PlayerController.spawn_on_surface(session.world.pool, x, 0)
        stage.step(2)
        if x != 0:
            # Before its entity gets another chunk, only the plane that the engine keeps at y = 0 is under the first column.
            var old = physics_raycast(stage.physics, home + Vec3f(0.0, 1.0, 0.0), DOWN, 60.0)
            assert_almost_equal(old.distance, home.y + 1.0, atol=1e-3)
        stage.step(28)
        _check_ground(stage, stage.feet())
        if x != 0:
            copies = max(copies, stage.copies())
    assert_equal(stage.feet().y, home.y)
    assert_equal(stage.copies(), copies)  # The way back takes the entities that it finds.
    stage.close()


def _text(stage: Stage) -> String:
    """The characters on the HUD, without spaces."""
    var text = String("")
    for quad in sim_hud(stage.world).value()[].view():
        if quad.shape == HUD_SHAPE_GLYPH:
            text += chr(Int(quad.glyph))
    return text^


def _color(stage: Stage, i: Int) -> UInt32:
    return sim_hud(stage.world).value()[].view()[i].color


def test_hud_shows_target_block_and_save_result() raises:
    var stage = Stage()
    stage.step(1)
    stage.hold(INPUT_KEY_UP, 60)
    assert_equal(_text(stage), "1GRANITE")
    assert_equal(sim_hud(stage.world).value()[].count, 2 + 1 + BLOCK_COUNT + 8 + HEALTH_BAR_QUADS)
    var white = _color(stage, 0)
    assert_equal((_color(stage, 2), _color(stage, 3)), (white, hud_color(placeable_block(0).argb)))

    stage.hold(UInt32(ord("4")), 1)
    assert_equal(_text(stage), "4LAMP")
    assert_equal((_color(stage, 5), _color(stage, 6)), (white, hud_color(LAMP_ARGB)))

    stage.hold(SAVE, 1)
    assert_equal(_text(stage), "4LAMP")
    sim_answer_save(stage.world, True)
    stage.step(1)
    assert_equal(_text(stage), "4LAMPSAVED")
    stage.step(NOTICE_TICKS)
    assert_equal(_text(stage), "4LAMP")
    stage.hold(SAVE, 1)
    sim_answer_save(stage.world, False)
    stage.step(1)
    assert_equal(_text(stage), "4LAMPSAVEFAILED")
    stage.hold(LOAD, 1)
    stage.step(1)  # No host replaced the world.
    assert_equal(_text(stage), "4LAMPLOADFAILED")
    stage.step(NOTICE_TICKS)

    stage.hold(INPUT_KEY_DOWN, 110)
    var aimed = stage.world.resource[GoetiaSession]().value().get().hud
    assert_true(aimed.has_target)
    assert_equal(_color(stage, 2), hud_color(aimed.target_argb))
    assert_equal(_text(stage), String("HARDNESS", aimed.target_hardness_u8, "4LAMP"))
    stage.hold(MINE, 1)
    var struck = stage.world.resource[GoetiaSession]().value().get().hud
    assert_true(struck.target_hardness_u8 != aimed.target_hardness_u8)
    assert_equal(_text(stage), String("HARDNESS", struck.target_hardness_u8, "4LAMP"))
    stage.close()


def _bar(stage: Stage) -> Tuple[Float32, Float32]:
    """Widths of the background and the fill of the hardness bar, which follow the crosshair, the swatch and four edges."""
    var quads = sim_hud(stage.world).value()[].view()
    return (quads[7].w, quads[8].w)


def test_hud_bar_shrinks_with_damage() raises:
    var stage = Stage()
    _ = _face_a_wall(stage)
    stage.step(1)
    assert_equal(_color(stage, 2), hud_color(0x10787E84))
    var full = _bar(stage)
    assert_equal(full[1], full[0])
    var left = full[1]
    for _ in range(3):
        stage.hold(MINE, 1)
        stage.step(HAND_TICKS)
        var hud = stage.world.resource[GoetiaSession]().value().get().hud
        var bar = _bar(stage)
        assert_true(bar[1] < left)
        var withstands = Float32(255 - Int(hud.target_hardness_u8)) / Float32(255 - 128)
        assert_almost_equal(bar[1], bar[0] * withstands, atol=1.0)
        left = bar[1]
    stage.close()


def test_hud_names_bedrock_that_strikes_leave_whole() raises:
    var stage = Stage()
    var y = _face_a_wall(stage, 0)
    stage.hold(MINE, 1)
    stage.step(1)
    assert_true(stage.cues >= 1)
    assert_equal(_text(stage), "BEDROCK1GRANITE")
    var bar = _bar(stage)
    assert_equal(bar[1], bar[0])
    ref session = stage.world.resource[GoetiaSession]().value().get()
    assert_true(session.world.pool.is_solid_world(0, y, -3))
    assert_equal(session.world.edits.bytes, 0)
    stage.close()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
