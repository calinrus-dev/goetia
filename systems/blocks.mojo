"""The blocks that the player can place."""

from .world_gen import PAL_CRYSTAL_ACCENT, PAL_VERDANT_ACCENT, PAL_VERDANT_SUB

comptime BLOCK_COUNT: Int = 4
comptime VOXEL_ARGB_EMISSIVE: UInt32 = 0x01000000  # Generated voxels have a low nibble of 0 in their material byte
comptime LAMP_ARGB: UInt32 = 0x41FFC878  # Glass with the emissive bit


@fieldwise_init
struct Block(Copyable, Movable, TrivialRegisterPassable):
    var argb: UInt32
    var hardness: UInt8
    var name: StaticString


def placeable_block(index: Int) -> Block:
    """Block `index` of the keys 1 to 4, counted from 0."""
    if index == 0:
        return Block(PAL_VERDANT_ACCENT, 128, "GRANITE")
    if index == 1:
        return Block(PAL_VERDANT_SUB, 176, "LOAM")
    if index == 2:
        return Block(PAL_CRYSTAL_ACCENT, 48, "IRON")
    return Block(LAMP_ARGB, 200, "LAMP")
