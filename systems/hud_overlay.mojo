"""Compact HUD snapshot payload for Stolas SDF crosshair, swatch, and damage readout."""

from .chunk_pool import (
    CHUNK_VOXELS,
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from .raycast_dda import VoxelRayHit


@fieldwise_init
struct HudSnapshot(Copyable, Movable, TrivialRegisterPassable):
    """Frame-ready HUD state decoupled from rendering primitives."""

    var has_target: Bool
    var target_argb: UInt32
    var target_hardness_u8: UInt8
    var target_base_u8: UInt8
    var damage_ratio: Float32
    var camera_mode: UInt8
    var active_surface_voxels: UInt32
    var active_debris: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(False, 0, 0, 0, 0.0, 0, 0, 0)


def build_hud_snapshot(
    pool: ChunkPool,
    hit: VoxelRayHit,
    camera_mode: UInt8,
    active_surface: Int,
    active_debris: Int,
) -> HudSnapshot:
    """Builds a lightweight HUD snapshot from the active DDA aim ray and pool counters."""
    var surf_u32 = UInt32(active_surface if active_surface > 0 else 0)
    var deb_u32 = UInt32(active_debris if active_debris > 0 else 0)
    if not hit.hit:
        return HudSnapshot(False, 0, 0, 0, 0.0, camera_mode, surf_u32, deb_u32)

    var slot = pool.find_resident_slot(
        world_to_chunk_coord(hit.wx),
        world_to_chunk_coord(hit.wy),
        world_to_chunk_coord(hit.wz),
    )
    if slot < 0:
        return HudSnapshot(False, 0, 0, 0, 0.0, camera_mode, surf_u32, deb_u32)

    var idx = voxel_index(
        world_to_local_coord(hit.wx),
        world_to_local_coord(hit.wy),
        world_to_local_coord(hit.wz),
    )
    var voff = slot * CHUNK_VOXELS + idx
    var argb = pool.color_argb[voff]
    var cur = pool.hardness_mask[voff]
    var base = pool.base_hardness[voff]
    var ratio: Float32 = 0.0
    if cur > 0 and cur > base:
        var denom = Float32(255 - Int(base))
        if denom > Float32(0.0):
            ratio = Float32(Int(cur) - Int(base)) / denom
            if ratio > Float32(1.0):
                ratio = Float32(1.0)
    return HudSnapshot(True, argb, cur, base, ratio, camera_mode, surf_u32, deb_u32)
