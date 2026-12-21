+++
id = "voxel-layout-and-flags"
title = "Chunk YXZ layout, VoxelInstance32 ABI, and flag polarity"
kind = "invariant"
tags = [
    "voxel",
    "abi",
    "swarm",
    "layout",
]
paths = [
    "systems/chunk_pool.mojo",
    "systems/voxel_swarm.mojo",
]
created = "2026-12-21T19:05:54Z"
updated = "2026-12-21T19:05:54Z"
+++

`16x16x16` YXZ chunks (`idx = (ly << 8) | (lz << 4) | lx`), `ChunkHeader64` = 64B, `VoxelInstance32` = 32B POD mirroring `MalphasVoxelInstance32` (`flags = 0` visible, `1` = `MALPHAS_VOXEL_FLAG_HIDDEN`, `2` = `MALPHAS_VOXEL_FLAG_EMISSIVE`). `hardness_mask`: `0` = indestructible bedrock, `1..254` = intact-to-damaged, `255` = shatter.
