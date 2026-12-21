+++
id = "zero-alloc-and-determinism"
title = "Zero per-frame allocations and deterministic FNV-64 simulation"
kind = "invariant"
tags = [
    "freestanding",
    "determinism",
    "fnv64",
]
paths = ["systems"]
created = "2026-12-21T19:05:54Z"
updated = "2026-12-21T19:05:54Z"
+++

Zero heap allocations per frame: pre-allocate fixed toroidal `ChunkPool`, fixed `VoxelSwarmSync` free-list + instance mirror + dirty tracking at init. Use deterministic FNV-64 (`REPLAY_FNV64_OFFSET`, `REPLAY_FNV64_PRIME`) and IEEE-754 float32 math only; zero Python/OS stdlib/`external_call` in `systems/`.
