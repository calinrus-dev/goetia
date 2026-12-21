"""Exact 3D Amanatides & Woo DDA voxel raycast and placement collision guard."""

from math.vec import Vec3f
from .chunk_pool import (
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)

comptime MAX_REACH: Float32 = 7.0
comptime _DDA_INF: Float32 = 1.0e30


@always_inline
def _floor_i32(x: Float32) -> Int32:
    var i = Int32(x)
    return i - 1 if Float32(i) > x else i


@fieldwise_init
struct VoxelRayHit(Copyable, Movable, TrivialRegisterPassable):
    """Result of an exact face-to-face 3D DDA voxel traversal."""

    var hit: Bool
    var wx: Int32
    var wy: Int32
    var wz: Int32
    var nx: Int32
    var ny: Int32
    var nz: Int32
    var dist: Float32

    @staticmethod
    @always_inline
    def miss() -> Self:
        return Self(False, 0, 0, 0, 0, 0, 0, 0.0)


def raycast_voxel_dda(
    pool: ChunkPool,
    origin: Vec3f,
    direction: Vec3f,
    max_dist: Float32 = MAX_REACH,
) -> VoxelRayHit:
    """Casts an exact 3D Amanatides & Woo DDA ray against resident chunk solid bitsets."""
    var dir_len = direction.length()
    if dir_len < Float32(1.0e-6) or max_dist <= Float32(0.0):
        return VoxelRayHit.miss()
    var d = direction * (Float32(1.0) / dir_len)

    var x = _floor_i32(origin.x)
    var y = _floor_i32(origin.y)
    var z = _floor_i32(origin.z)

    if pool.is_solid_world(x, y, z):
        return VoxelRayHit(True, x, y, z, 0, 0, 0, 0.0)

    var step_x: Int32 = Int32(1) if d.x > Float32(0.0) else (Int32(-1) if d.x < Float32(0.0) else Int32(0))
    var step_y: Int32 = Int32(1) if d.y > Float32(0.0) else (Int32(-1) if d.y < Float32(0.0) else Int32(0))
    var step_z: Int32 = Int32(1) if d.z > Float32(0.0) else (Int32(-1) if d.z < Float32(0.0) else Int32(0))

    var t_delta_x = (Float32(1.0) / (d.x if d.x > Float32(0.0) else -d.x)) if step_x != 0 else _DDA_INF
    var t_delta_y = (Float32(1.0) / (d.y if d.y > Float32(0.0) else -d.y)) if step_y != 0 else _DDA_INF
    var t_delta_z = (Float32(1.0) / (d.z if d.z > Float32(0.0) else -d.z)) if step_z != 0 else _DDA_INF

    var next_x = Float32(x + 1) if step_x > 0 else Float32(x)
    var next_y = Float32(y + 1) if step_y > 0 else Float32(y)
    var next_z = Float32(z + 1) if step_z > 0 else Float32(z)

    var t_max_x = ((next_x - origin.x) / d.x) if step_x != 0 else _DDA_INF
    var t_max_y = ((next_y - origin.y) / d.y) if step_y != 0 else _DDA_INF
    var t_max_z = ((next_z - origin.z) / d.z) if step_z != 0 else _DDA_INF

    var nx: Int32
    var ny: Int32
    var nz: Int32
    var t: Float32

    # Upper bound prevents runaway loops on extreme float edge inputs.
    var max_steps = Int(max_dist * Float32(4.0)) + 16
    for _ in range(max_steps):
        if t_max_x <= t_max_y and t_max_x <= t_max_z:
            t = t_max_x
            if t > max_dist:
                break
            x += step_x
            t_max_x += t_delta_x
            nx = -step_x
            ny = 0
            nz = 0
        elif t_max_y <= t_max_z:
            t = t_max_y
            if t > max_dist:
                break
            y += step_y
            t_max_y += t_delta_y
            nx = 0
            ny = -step_y
            nz = 0
        else:
            t = t_max_z
            if t > max_dist:
                break
            z += step_z
            t_max_z += t_delta_z
            nx = 0
            ny = 0
            nz = -step_z

        if pool.is_solid_world(x, y, z):
            return VoxelRayHit(True, x, y, z, nx, ny, nz, t)

    return VoxelRayHit.miss()


def can_place_voxel_at(
    pool: ChunkPool,
    px: Int32,
    py: Int32,
    pz: Int32,
    player_pos: Vec3f,
    player_radius: Float32,
    player_height: Float32,
) -> Bool:
    """Checks target cell is air, resident, above bedrock, and disjoint from player AABB."""
    if py < 1:
        return False
    var slot = pool.find_resident_slot(
        world_to_chunk_coord(px), world_to_chunk_coord(py), world_to_chunk_coord(pz)
    )
    if slot < 0:
        return False
    var idx = voxel_index(
        world_to_local_coord(px), world_to_local_coord(py), world_to_local_coord(pz)
    )
    if pool.is_solid_local(slot, idx):
        return False

    var v_min_x = Float32(px)
    var v_max_x = Float32(px + 1)
    var v_min_y = Float32(py)
    var v_max_y = Float32(py + 1)
    var v_min_z = Float32(pz)
    var v_max_z = Float32(pz + 1)

    var p_min_x = player_pos.x - player_radius
    var p_max_x = player_pos.x + player_radius
    var p_min_y = player_pos.y
    var p_max_y = player_pos.y + player_height
    var p_min_z = player_pos.z - player_radius
    var p_max_z = player_pos.z + player_radius

    var overlap_x = (v_min_x < p_max_x) and (v_max_x > p_min_x)
    var overlap_y = (v_min_y < p_max_y) and (v_max_y > p_min_y)
    var overlap_z = (v_min_z < p_max_z) and (v_max_z > p_min_z)
    return not (overlap_x and overlap_y and overlap_z)
