"""Goetia freestanding Mojo 1.3.0 simulation module (Milestone M1)."""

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
from .gameplay import DEFAULT_WORLD_SEED, GoetiaWorld, tick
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
