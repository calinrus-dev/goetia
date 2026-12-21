"""Goetia freestanding Mojo 1.3.0 simulation module (Milestones M1-M4)."""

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
from .destruction import (
    DEBRIS_BURST_COUNT,
    DEBRIS_TTL_TICKS,
    MAX_DEBRIS_BODIES,
    DebrisRecord,
    DestructionSystem,
    StrikeResult,
)
from .gameplay import (
    DEFAULT_PLACE_ARGB,
    DEFAULT_PLACE_HARDNESS,
    DEFAULT_WORLD_SEED,
    RESOURCE_GOETIA_SWARM_READY,
    GoetiaSession,
    GoetiaWorld,
    find_host_swarm_table,
    input_to_replay_event,
    replay_event_to_input,
    tick,
)
from .hud_overlay import HudSnapshot, build_hud_snapshot
from .player import (
    CAM_MODE_FIRST_PERSON,
    CAM_MODE_THIRD_PERSON,
    COYOTE_TICKS,
    JUMP_BUFFER_TICKS,
    PLAYER_EYE_HEIGHT,
    PLAYER_HEIGHT,
    PLAYER_RADIUS,
    SPRING_ARM_LENGTH,
    CameraPose,
    PlayerController,
    PlayerInput,
)
from .raycast_dda import MAX_REACH, VoxelRayHit, can_place_voxel_at, raycast_voxel_dda
from .voxel_swarm import (
    MALPHAS_SWARM_MAX_VOXELS,
    VOXEL_FLAG_EMISSIVE,
    VOXEL_FLAG_HIDDEN,
    VOXEL_FLAG_VISIBLE,
    VoxelInstance32,
    VoxelSwarmSync,
    verify_swarm_layouts,
)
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
