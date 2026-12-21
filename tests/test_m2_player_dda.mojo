"""Milestone M2 verification suite: 3D DDA raycast, O(1) collision, jump feel, spring-arm."""

from math.vec import Vec3f
from systems import (
    CAM_MODE_FIRST_PERSON,
    CAM_MODE_THIRD_PERSON,
    COYOTE_TICKS,
    DEFAULT_WORLD_SEED,
    JUMP_BUFFER_TICKS,
    MAX_REACH,
    PLAYER_HEIGHT,
    PLAYER_RADIUS,
    SPRING_ARM_LENGTH,
    ChunkPool,
    PlayerController,
    PlayerInput,
    can_place_voxel_at,
    raycast_voxel_dda,
)


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def _make_flat_pool(floor_y: Int32 = 10) -> ChunkPool:
    var pool = ChunkPool(2, 2, 2)
    for cy in range(2):
        for cz in range(2):
            for cx in range(2):
                var slot = pool.toroidal_slot(Int32(cx), Int32(cy), Int32(cz))
                pool.generate_chunk_at_slot(slot, Int32(cx), Int32(cy), Int32(cz), DEFAULT_WORLD_SEED)
    # Clear upper arena to air and build a deterministic flat floor at floor_y.
    for wx in range(0, 32):
        for wz in range(0, 32):
            for wy in range(1, 30):
                _ = pool.clear_voxel_world(Int32(wx), Int32(wy), Int32(wz))
            _ = pool.set_voxel_world(Int32(wx), floor_y, Int32(wz), 0x10787E84, 128)
    return pool^


def test_dda_raycast_and_placement() raises:
    var pool = _make_flat_pool(10)

    # Downward hit onto floor_y = 10 -> normal (0, 1, 0).
    var h_down = raycast_voxel_dda(pool, Vec3f(8.5, 14.0, 8.5), Vec3f(0.0, -1.0, 0.0), MAX_REACH)
    _assert(h_down.hit, "downward ray must hit flat floor")
    _assert(h_down.wx == 8 and h_down.wy == 10 and h_down.wz == 8, "downward hit coord mismatch")
    _assert(h_down.nx == 0 and h_down.ny == 1 and h_down.nz == 0, "downward hit normal must be +Y")

    # 1-voxel-thick wall at x = 12 -> zero tunneling, normal (-1, 0, 0).
    _ = pool.set_voxel_world(12, 12, 8, 0x10787E84, 128)
    _ = pool.set_voxel_world(12, 13, 8, 0x10787E84, 128)
    var h_wall = raycast_voxel_dda(pool, Vec3f(8.5, 12.5, 8.5), Vec3f(1.0, 0.0, 0.0), MAX_REACH)
    _assert(h_wall.hit, "horizontal ray must hit 1-voxel wall")
    _assert(h_wall.wx == 12 and h_wall.wy == 12 and h_wall.wz == 8, "wall hit coord mismatch")
    _assert(h_wall.nx == -1 and h_wall.ny == 0 and h_wall.nz == 0, "wall hit normal must be -X")

    # Reach cutoff test.
    var h_far = raycast_voxel_dda(pool, Vec3f(1.5, 12.5, 8.5), Vec3f(1.0, 0.0, 0.0), 5.0)
    _assert(not h_far.hit, "ray beyond max_dist must miss")

    # Placement guard rejects player AABB overlap, accepts free adjacent air cell.
    var ppos = Vec3f(8.5, 11.0, 8.5)
    _assert(
        not can_place_voxel_at(pool, 8, 11, 8, ppos, PLAYER_RADIUS, PLAYER_HEIGHT),
        "must reject placing voxel inside player feet",
    )
    _assert(
        not can_place_voxel_at(pool, 8, 10, 8, ppos, PLAYER_RADIUS, PLAYER_HEIGHT),
        "must reject placing voxel on occupied floor cell",
    )
    _assert(
        can_place_voxel_at(pool, 11, 12, 8, ppos, PLAYER_RADIUS, PLAYER_HEIGHT),
        "must allow placing voxel in free air cell",
    )
    print("PASS | DDA raycast (normals, zero-tunnel, reach) & placement AABB guard")


def test_collision_and_jump_feel() raises:
    var pool = _make_flat_pool(10)
    var dt = Float32(1.0 / 60.0)
    var p = PlayerController.spawn_on_surface(pool, 8, 8)
    _assert(p.pos.y == Float32(11.0) and p.grounded, "player should spawn grounded on y=11")

    # Place a 3-high wall at x = 11 preventing walking/stepping through.
    for wy in range(11, 15):
        _ = pool.set_voxel_world(11, Int32(wy), 8, 0x10787E84, 128)
    p.yaw = Float32(1.5707963)  # face +X
    var walk = PlayerInput.empty()
    walk.move_z = 1.0
    for _ in range(90):
        p.step(pool, walk, dt)
    _assert(p.pos.x < Float32(11.0), "player must stop in front of solid wall at x=11")
    _assert(not PlayerController.aabb_collides(pool, p.pos), "player must never clip inside wall")

    # Gravity + jump buffer: drop from y=14, press jump 3 ticks before landing.
    var p2 = PlayerController.spawn_on_surface(pool, 16, 16)
    p2.pos = Vec3f(16.5, 14.0, 16.5)
    p2.grounded = False
    p2.coyote_ticks = 0
    var landed_and_jumped = False
    var idle = PlayerInput.empty()
    for t in range(40):
        var inp = idle
        if not p2.grounded and p2.pos.y < Float32(11.45) and p2.pos.y > Float32(11.02) and p2.jump_buffer_ticks == 0:
            inp.jump_pressed = True
        p2.step(pool, inp, dt)
        if p2.vel.y > Float32(4.0):
            landed_and_jumped = True
            _ = t
            break
    _assert(landed_and_jumped, "jump buffer must launch player immediately on landing")

    # Coyote time: step off ledge (grounded=False with coyote_ticks=COYOTE_TICKS-2) and jump.
    var p3 = PlayerController.spawn_on_surface(pool, 16, 16)
    p3.grounded = False
    p3.coyote_ticks = COYOTE_TICKS - 2
    p3.jump_buffer_ticks = 0
    var j = PlayerInput.empty()
    j.jump_pressed = True
    p3.step(pool, j, dt)
    _assert(p3.vel.y > Float32(5.0), "coyote time must allow jumping shortly after leaving ledge")
    _ = JUMP_BUFFER_TICKS
    print("PASS | O(1) collision, wall clamp, jump buffering & coyote time")


def test_spring_arm_occlusion() raises:
    var pool = _make_flat_pool(10)
    var p = PlayerController.spawn_on_surface(pool, 16, 16)
    p.yaw = 0.0  # facing -Z, camera pulls back along +Z
    p.camera_mode = CAM_MODE_FIRST_PERSON
    var c1 = p.compute_camera(pool)
    _assert(not c1.occluded and c1.arm_dist == Float32(0.0), "1st-person camera must have zero arm")

    p.camera_mode = CAM_MODE_THIRD_PERSON
    var c_open = p.compute_camera(pool)
    _assert(not c_open.occluded and c_open.arm_dist == SPRING_ARM_LENGTH, "open 3rd-person arm mismatch")

    # Place a solid wall 2 voxels behind player (+Z at z=18).
    for wx in range(15, 19):
        for wy in range(11, 15):
            _ = pool.set_voxel_world(Int32(wx), Int32(wy), 18, 0x10787E84, 128)
    var c_occ = p.compute_camera(pool)
    _assert(c_occ.occluded and c_occ.arm_dist < SPRING_ARM_LENGTH, "3rd-person camera must pull in on wall")
    print("PASS | 1st/3rd-person camera & spring-arm occlusion (arm=" + String(c_occ.arm_dist) + "m)")


def main() raises:
    test_dda_raycast_and_placement()
    test_collision_and_jump_feel()
    test_spring_arm_occlusion()
    print("PASS GOETIA M2 | all 3 player & DDA gates passed")
