"""Systems of Goetia. Malphas calls `tick`, and the tests use the rest."""

from .audio_modal import (
    MODAL_MAT_GLASS,
    MODAL_MAT_METAL,
    MODAL_MAT_STONE,
    MODAL_MAT_WOOD,
    MODAL_QUEUE_CAP,
    ModalEventQueue,
    ModalImpactEvent,
    make_strike_impact,
    material_from_argb,
)
from .blocks import BLOCK_COUNT, LAMP_ARGB, Block, placeable_block
from .chunk_pool import (
    CHUNK_FLAG_MODIFIED,
    CHUNK_FLAG_RESIDENT,
    CHUNK_FLAG_SURFACE_DIRTY,
    CHUNK_MASK,
    CHUNK_SHIFT,
    CHUNK_SIZE,
    CHUNK_VOXELS,
    SWARM_SLOT_NONE,
    ChunkHeader64,
    ChunkPool,
    verify_chunk_layouts,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from .controls import ACTION_CAMERA, ACTION_MINE, ACTION_PLACE, make_input_map, read_player_input
from .creatures import BITE, CORPSE_PARTS, CORPSE_TICKS, CREATURE_HEALTH, MAX_CREATURES, SPAWN_TICKS, Creatures
from .destruction import (
    DEBRIS_BURST_COUNT,
    DEBRIS_TTL_TICKS,
    MAX_DEBRIS_BODIES,
    DebrisPool,
    DebrisRecord,
    DestructionSystem,
    StrikeResult,
)
from .edits import CELL_EDIT_BYTES, CHUNK_EDIT_BYTES, MAX_EDIT_BYTES, WorldEdits, pack_cell
from .gameplay import DEFAULT_WORLD_SEED, NOTICE_TICKS, GoetiaSession, GoetiaWorld, tick
from .hud_overlay import HudSnapshot, build_hud_snapshot, draw_hud, hud_color
from .player import (
    CAM_MODE_FIRST_PERSON,
    CAM_MODE_THIRD_PERSON,
    COYOTE_TICKS,
    JUMP_BUFFER_TICKS,
    PLAYER_EYE_HEIGHT,
    PLAYER_HEALTH,
    PLAYER_HEIGHT,
    PLAYER_RADIUS,
    SPRING_ARM_LENGTH,
    CameraPose,
    PlayerController,
    PlayerInput,
)
from .raycast_dda import MAX_REACH, VoxelRayHit, can_place_voxel_at, raycast_voxel_dda
from .spawned import Spawned, despawn_spawned
from .terrain_colliders import TerrainColliders, chunk_collider_bits
from .voxel_swarm import MALPHAS_SWARM_MAX_VOXELS, VOXEL_FLAG_VISIBLE, VoxelSwarmSync, hidden_voxel
from .world_gen import (
    BIOME_CRYSTALLINE_CAVERN,
    BIOME_OBSIDIAN_CRAGS,
    BIOME_OCHRE_BADLANDS,
    BIOME_VERDANT_HIGHLAND,
    VOXEL_AIR_ARGB,
    VOXEL_BEDROCK_ARGB,
    VOXEL_HARDNESS_BEDROCK,
    VOXEL_HARDNESS_SHATTERED,
    fnv64_chunk_seed,
    fnv64_mix_i32,
    sample_biome,
    sample_surface_height,
    sample_voxel,
)
