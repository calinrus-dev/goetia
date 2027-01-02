"""HUD snapshot of the aimed voxel or creature, and the crosshair, target readout, block choice, notices and health as `hud`
quads."""

from ecs import World
from hud import HudAnchor, HudBarStyle, HudCanvas, HudDrawList, HudText, draw_bar, draw_text_ascii, rgba8
from sim_runtime import sim_hud
from .blocks import BLOCK_COUNT, placeable_block
from .chunk_pool import (
    CHUNK_VOXELS,
    ChunkPool,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from .creatures import CREATURE_HEALTH
from .player import PLAYER_HEALTH
from .raycast_dda import VoxelRayHit

comptime CREATURE_COLOR: UInt32 = rgba8(200, 44, 32)  # Also of the health that creatures take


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
    var health: UInt8  # Of the player
    var creature_health: UInt8  # Of the aimed creature, or 0 without one

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(False, 0, 0, 0, 0.0, 0, 0, 0, 0, 0)


def build_hud_snapshot(
    pool: ChunkPool,
    hit: VoxelRayHit,
    camera_mode: UInt8,
    active_surface: Int,
    active_debris: Int,
    health: UInt8,
    creature_health: UInt8,
) -> HudSnapshot:
    """Builds a lightweight HUD snapshot from the active DDA aim ray and pool counters."""
    var surf_u32 = UInt32(active_surface if active_surface > 0 else 0)
    var deb_u32 = UInt32(active_debris if active_debris > 0 else 0)
    if not hit.hit:
        return HudSnapshot(False, 0, 0, 0, 0.0, camera_mode, surf_u32, deb_u32, health, creature_health)

    var slot = pool.find_resident_slot(
        world_to_chunk_coord(hit.wx),
        world_to_chunk_coord(hit.wy),
        world_to_chunk_coord(hit.wz),
    )
    if slot < 0:
        return HudSnapshot(False, 0, 0, 0, 0.0, camera_mode, surf_u32, deb_u32, health, creature_health)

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
    return HudSnapshot(True, argb, cur, base, ratio, camera_mode, surf_u32, deb_u32, health, creature_health)


def hud_color(argb: UInt32) -> UInt32:
    """The color of a voxel without its material byte."""
    return rgba8(UInt8((argb >> 16) & 0xFF), UInt8((argb >> 8) & 0xFF), UInt8(argb & 0xFF))


def draw_hud(mut world: World, hud: HudSnapshot, block: Int, notice: StaticString):
    """Draws the crosshair, for an aimed voxel its color, what it still withstands and its hardness, or the health of an aimed
    creature, then the blocks with a white border around the chosen one, the notice and the health of the player."""
    if not sim_hud(world):
        return
    ref overlay = sim_hud(world).value()[]
    var canvas = HudCanvas.fit(overlay.width, overlay.height)
    var list = HudDrawList(overlay.storage(), canvas.area)
    var white = rgba8(230, 236, 255)
    list.push(canvas.place(HudAnchor.CENTER, 30.0, 4.0), white)
    list.push(canvas.place(HudAnchor.CENTER, 4.0, 30.0), white)
    var creature = hud.creature_health != 0
    if hud.has_target or creature:
        var color = CREATURE_COLOR if creature else hud_color(hud.target_argb)
        var withstands = Float32(hud.creature_health) / Float32(CREATURE_HEALTH) if creature else 1.0 - hud.damage_ratio
        list.push(canvas.place(HudAnchor.BOTTOM_LEFT, 64.0, 64.0, 36.0, 36.0), color)
        var bar = canvas.place(HudAnchor.BOTTOM_LEFT, 320.0, 24.0, 116.0, 36.0)
        draw_bar(list, bar, withstands, HudBarStyle(white, canvas.px(3.0)))
        var text = HudText()
        if creature:
            text.append("CREATURE")
        elif hud.target_hardness_u8 == 0:
            text.append("BEDROCK")
        else:
            text.append("HARDNESS ")
            text.append_int(Int(hud.target_hardness_u8))
        draw_text_ascii(list, text.view(), bar.x, bar.y - canvas.px(34.0), canvas.px(3.0), white)
    for i in range(BLOCK_COUNT):
        var x = Float32(i) * 76.0 - 114.0
        if i == block:
            list.push(canvas.place(HudAnchor.BOTTOM, 68.0, 68.0, x, 28.0), white)
        list.push(canvas.place(HudAnchor.BOTTOM, 52.0, 52.0, x, 36.0), hud_color(placeable_block(i).argb))
    var label = HudText()
    label.append_int(block + 1)
    label.append(" ")
    label.append(placeable_block(block).name)
    var row = canvas.place(HudAnchor.BOTTOM, 280.0, 22.0, 0.0, 108.0)
    draw_text_ascii(list, label.view(), row.x, row.y, canvas.px(3.0), white)
    var corner = canvas.place(HudAnchor.TOP_LEFT, 280.0, 22.0, 36.0, 36.0)
    draw_text_ascii(list, notice, corner.x, corner.y, canvas.px(3.0), white)
    var health = canvas.place(HudAnchor.BOTTOM_RIGHT, 320.0, 24.0, 36.0, 36.0)
    draw_bar(list, health, Float32(hud.health) / Float32(PLAYER_HEALTH), HudBarStyle(CREATURE_COLOR, canvas.px(3.0)))
    overlay.count = list.count
