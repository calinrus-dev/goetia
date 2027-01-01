# Goetia

**Goetia** is a GPU-first destructible voxel showcase game designed as an external project on top of [**Malphas**](https://github.com/calinrus-dev/malphas) (Mojo 1.3.0, Vulkan 1.3 Visibility Buffer, GPU Swarm, Sirius GI, and [Phoenix Audio](https://github.com/calinrus-dev/phoenix)).

> **Repository Status — Milestones M0–M4 Implemented (Freestanding Simulation Complete):** All freestanding Mojo 1.3.0 simulation modules (`world_gen`, `chunk_pool`, `voxel_swarm`, `raycast_dda`, `player`, `audio_modal`, `destruction`, `hud_overlay`, `gameplay`), Malphas project manifest (`malphas.project`), `.bael/` governance, and M1–M4 verification suites pass against Malphas `v0.5.0`.

[Core Pillars](#core-pillars) · [Architecture](docs/ARCHITECTURE.md) · [Planned Repository Layout](#planned-repository-layout) · [Quickstart Contract](#quickstart-contract) · [Development Roadmap](#development-roadmap) · [License](#license)

---

## Overview

Goetia demonstrates how an external game repository consumes Malphas cleanly without forking the engine, duplicating renderer internals, or embedding custom Vulkan boilerplate. World simulation, procedural chunk generation, O(1) voxel collision, mining raycasts, and gameplay state run in freestanding Mojo 1.3.0, while surface visibility, occlusion culling, shading, global illumination, and modal impact audio are delegated to Malphas's GPU-first pipeline and standalone libraries.

---

## Core Pillars

- **Procedural `16x16x16` Voxel Chunks** — Deterministic FNV-64 seeded world generation combining 2D fractal heightmaps, 3D cave carving, biome palettes, and depth-stratified rock strata inside fixed-capacity pre-allocated chunk pools (zero heap allocations per frame).
- **Compact ARGB Voxel Palette** — Every voxel stores a 32-bit `color_argb` value (`A` = material class and flags, `R/G/B` = sRGB base color), enabling rich biome variation and per-voxel material dispatch without heavy per-block texture atlases.
- **Grayscale Hardness & Progressive Destruction Mask (`0..255`)** — A single `UInt8` grayscale field unifies material toughness and structural damage:
  - `0` (`#000000`, pure black) = indestructible bedrock.
  - `1..254` = progressively softer or damaged material; every mining strike increases the mask value, visually whitening the voxel surface and amplifying fracture cracks in the Visibility Buffer resolve pass.
  - `255` (`#FFFFFF`, pure white) = structural fracture threshold; the block shatters, clears its voxel cell, and spawns physical micro-debris.
- **GPU-First Visibility Pipeline** — Zero CPU chunk remeshing on destruction:
  1. Fixed-pool chunk frustum and distance streaming ring.
  2. Per-chunk 6-neighbor surface culling so only exposed voxels occupy GPU Swarm slots; breaking a voxel reveals at most 6 neighbors in O(1) time.
  3. External voxel streaming via `MALPHAS_SWARM_MODE_EXTERNAL_VOXEL` (`MalphasVoxelInstance32`) into Malphas's Vulkan 1.3 GPU Frustum + Two-Pass Hi-Z Occlusion Culler, Visibility Buffer, and **Sirius GI**.
- **O(1) Voxel-Grid Collision & Dynamic Debris** — Player locomotion sweeps directly against dense chunk `solid_bitset` grids in O(1) time per step, while shattered voxel fragments spawn as bounded dynamic rigid bodies in Malphas `packages/physics` + `packages/ecs`.
- **DDA 3D Mining & Placement Raycast** — Exact 3D Digital Differential Analyzer grid traversal returns the hit voxel coordinate and entry face normal for instant block mining (mask progression) and collision-checked placement.
- **First/Third-Person Locomotion** — Responsive walk, sprint/run, jump, coyote time, jump buffering, and seamless toggle between first-person eye camera and occlusion-aware third-person spring-arm camera.
- **Phoenix Modal Audio Scaled by Hardness** — Zero-WAV procedural impact and shatter synthesis using `phx_audio` (`ModalSynthSimd`), dynamically scaling eigenfrequencies, damping, and spatial impulse energy from block material class and current grayscale hardness mask.
- **Deterministic Simulation & Replay Gate** — Fixed-timestep (`1/60 s`) simulation verified with Malphas `sim_runtime/replay.mojo` FNV-64 state checkpoints for reproducible headless CI tests.

---

## Architecture

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the complete engineering specification, including:

- Chunk SoA memory layout, byte budgets per chunk and view radius, and GPU Swarm VRAM budgets.
- Deterministic FNV-64 procedural generation stages and depth-stratified hardness curves.
- Three-tier visibility and GPU-first optimization stack (chunk ring, 6-neighbor surface extraction, GPU Swarm + Frustum/Hi-Z + Visibility Buffer + Sirius GI).
- Grayscale hardness/damage mechanics, fracture burst physics, and Phoenix modal audio resonance mapping.
- Player collision, spring-arm camera occlusion, 3D DDA raycast, and deterministic FNV-64 replay verification.
- Strict Engine Boundary Contract separating Goetia game code from Malphas internals.

---

## Planned Repository Layout

The directory tree below reflects the active M1–M4 repository layout:

```text
goetia/
├── README.md                        # Project overview, pillars, CLI contract, and roadmap
├── LICENSE-MIT                      # MIT dual license
├── LICENSE-APACHE                   # Apache-2.0 dual license
├── .gitignore                       # Mojo, C, Pixi, shader, and build ignores
├── .bael/                           # Bael presets, audit rules, and shared agent memory
├── malphas.project                  # External Malphas project manifest (schema, scenes, systems)
├── main.mscene                      # Bootstrap scene descriptor for Workbench & Player
├── assets/                          # Project assets root (placeholder for biome tables & icons)
├── docs/
│   └── ARCHITECTURE.md              # Memory layout, pipelines, mechanics, and engine contract
├── systems/                         # Freestanding Mojo 1.3.0 game simulation modules (M1–M4)
│   ├── __init__.mojo                # Game module exports wired into Malphas project host
│   ├── world_gen.mojo               # Deterministic FNV-64 heightmap, caves, strata, ARGB biomes
│   ├── chunk_pool.mojo              # 16x16x16 SoA chunk ring, solid/surface bitsets, O(1) edits
│   ├── voxel_swarm.mojo             # 6-neighbor surface delta sync to VoxelInstance32
│   ├── raycast_dda.mojo             # Exact 3D DDA voxel mining and placement raycast
│   ├── player.mojo                  # O(1) voxel collision, coyote/buffer jump, 1st/3rd camera
│   ├── audio_modal.mojo             # Hardness-scaled modal impact event bridge (phx_audio IDs)
│   ├── destruction.mojo             # Grayscale 0..255 damage, bounded 256-body physics debris
│   ├── hud_overlay.mojo             # Target block swatch/hardness HUD snapshot
│   └── gameplay.mojo                # GoetiaSession, .mlrp replay codec & Malphas tick entrypoint
└── tests/
    ├── test_m1_world.mojo           # M1 layout, determinism, culling, O(1) edits & eviction
    ├── test_m2_player_dda.mojo      # M2 DDA normals, wall collision, jump feel & spring-arm
    ├── test_m3_destruction_audio.mojo # M3 bedrock/shatter, debris ring & Phoenix ModalSynthSimd
    └── test_m4_replay.mojo          # M4 .mlrp encode/decode, bit-exact replay & HUD snapshot
```

---

## Quickstart Contract

With the [Malphas](https://github.com/calinrus-dev/malphas) `v0.5.0` SDK on `PATH`, Goetia needs no engine checkout:

| Step | Command | Purpose |
| :--- | :--- | :--- |
| 1. Verify environment | `malphas doctor` | Checks OS/arch, Vulkan 1.3 loader and ICDs (hardware or Lavapipe), compiled SPIR-V shaders, Player/Workbench libraries, and Mojo toolchain availability. |
| 2. Develop interactively | `malphas dev` | Launches Malphas Workbench bound to the Goetia project with live system hot-reload, filterable console drawer, and GPU Swarm profiler telemetry. |
| 3. Play standalone | `malphas play` | Runs Goetia directly on the lightweight Malphas Player runtime (zero editor symbols, full Visibility Buffer + GPU Swarm + Sirius GI + Phoenix audio). |
| 4. Package release | `malphas pack . --profile release -o dist/goetia-release` | Bakes project assets and compiles a relocatable Player release bundle with checksum verification. |

These commands were verified with the `v0.5.0` Linux x86_64 release tarball and no Malphas source tree:

```sh
malphas doctor
malphas check .
malphas build .
malphas pack . --profile release -o dist/goetia-release
```

`-o` expects a directory: `-o goetia.tar.gz` creates a directory with that name.

Upstream issues that affect Goetia:

- [calinrus-dev/malphas#653](https://github.com/calinrus-dev/malphas/issues/653): `SwarmTable` wrappers and generation, 64-bit `procgen` seeds, and the `ecs_find_resource_by_hash` re-export.
- [calinrus-dev/malphas#765](https://github.com/calinrus-dev/malphas/issues/765): `malphas test` does not exist, so the suites in `tests/` run through `mojo` with the SDK include paths, and `pack -o` does not write an archive.

---

## Development Roadmap

| Milestone | Scope | Exit Criteria |
| :--- | :--- | :--- |
| **M0 — Blueprint & Contract** *(Done)* | Repository initialization, core pillars, engineering architecture specification, engine boundary contract, dual licensing. | Clean `main` branch with documentation only, valid internal links, and zero secret leaks (`gitleaks`). |
| **M1 — World Streaming & GPU Surface Pipeline** *(Done)* | `malphas.project` bootstrap, fixed-pool `16x16x16` chunk ring, deterministic FNV-64 terrain + cave generator, 6-neighbor surface extraction, `VoxelInstance32` delta sync. | Passing freestanding M1 Mojo gates, `project_editor` shared-lib build, and `malphas pack --profile release` verification. |
| **M2 — Player Locomotion & DDA Interaction** *(Done)* | O(1) voxel-grid player collision, walk/run/jump/coyote time/buffer, 1st/3rd-person spring-arm camera with terrain occlusion pull-in, 3D DDA mining & placement raycast. | Passing M2 DDA normal, zero-tunnel, wall-clamp, jump-feel, and spring-arm occlusion gates. |
| **M3 — Grayscale Destruction, Debris & Modal Audio** *(Done)* | `0..255` hardness mask progression, bedrock deflection, O(1) neighbor reveal on break, bounded 256-body `packages/physics` debris bursts, Phoenix `ModalSynthSimd` hardness-scaled audio check. | Passing M3 damage/shatter, ring saturation, TTL expiry, and real zero-heap `ModalSynthSimd` synthesis gates. |
| **M4 — Deterministic Replay, HUD & Packaging** *(Done)* | `sim_runtime/replay.mojo` FNV-64 `.mlrp` binary replay verification, `HudSnapshot` overlay payload, unified `GoetiaSession`, `malphas pack --profile release` verification. | Bit-for-bit identical 180-tick headless replay checksums, `err_mismatch` negative gate, and verified standalone release bundle. |

---

## License

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option, matching [Malphas](https://github.com/calinrus-dev/malphas).
