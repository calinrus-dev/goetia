# Goetia

**Goetia** is a GPU-first destructible voxel showcase game designed as an external project on top of [**Malphas Engine**](https://github.com/calinrus-dev/malphas-engine) (Mojo 1.3.0, Vulkan 1.3 Visibility Buffer, GPU Swarm, Sirius GI, and [Phoenix Audio](https://github.com/calinrus-dev/phoenix)).

> **Repository Status — Milestone M1 (World Streaming & GPU Surface Pipeline):** Core M1 freestanding Mojo 1.3.0 simulation modules (`world_gen`, `chunk_pool`, `voxel_swarm`, `gameplay`), Malphas project manifest (`malphas.project`), `.bael/` governance, and M1 verification tests are implemented and passing against Malphas Engine `v0.1.0`.

[Core Pillars](#core-pillars) · [Architecture](docs/ARCHITECTURE.md) · [Planned Repository Layout](#planned-repository-layout) · [Quickstart Contract](#quickstart-contract) · [Development Roadmap](#development-roadmap) · [License](#license)

---

## Overview

Goetia demonstrates how an external game repository consumes Malphas Engine cleanly without forking the engine, duplicating renderer internals, or embedding custom Vulkan boilerplate. World simulation, procedural chunk generation, O(1) voxel collision, mining raycasts, and gameplay state run in freestanding Mojo 1.3.0, while surface visibility, occlusion culling, shading, global illumination, and modal impact audio are delegated to Malphas Engine's GPU-first pipeline and standalone libraries.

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
  3. External voxel streaming via `MALPHAS_SWARM_MODE_EXTERNAL_VOXEL` (`MalphasVoxelInstance32`) into Malphas Engine's Vulkan 1.3 GPU Frustum + Two-Pass Hi-Z Occlusion Culler, Visibility Buffer, and **Sirius GI**.
- **O(1) Voxel-Grid Collision & Dynamic Debris** — Player locomotion sweeps directly against dense chunk `solid_bitset` grids in O(1) time per step, while shattered voxel fragments spawn as bounded dynamic rigid bodies in Malphas `packages/physics` + `packages/ecs`.
- **DDA 3D Mining & Placement Raycast** — Exact 3D Digital Differential Analyzer grid traversal returns the hit voxel coordinate and entry face normal for instant block mining (mask progression) and collision-checked placement.
- **First/Third-Person Locomotion** — Responsive walk, sprint/run, jump, coyote time, jump buffering, and seamless toggle between first-person eye camera and occlusion-aware third-person spring-arm camera.
- **Phoenix Modal Audio Scaled by Hardness** — Zero-WAV procedural impact and shatter synthesis using `phx_audio` (`ModalSynthSimd`), dynamically scaling eigenfrequencies, damping, and spatial impulse energy from block material class and current grayscale hardness mask.
- **Deterministic Simulation & Replay Gate** — Fixed-timestep (`1/60 s`) simulation verified with Malphas `packages/ecs/replay.mojo` FNV-64 state checkpoints for reproducible headless CI tests.

---

## Architecture

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the complete engineering specification, including:

- Chunk SoA memory layout, byte budgets per chunk and view radius, and GPU Swarm VRAM budgets.
- Deterministic FNV-64 procedural generation stages and depth-stratified hardness curves.
- Three-tier visibility and GPU-first optimization stack (chunk ring, 6-neighbor surface extraction, GPU Swarm + Frustum/Hi-Z + Visibility Buffer + Sirius GI).
- Grayscale hardness/damage mechanics, fracture burst physics, and Phoenix modal audio resonance mapping.
- Player collision, spring-arm camera occlusion, 3D DDA raycast, and deterministic FNV-64 replay verification.
- Strict Engine Boundary Contract separating Goetia game code from Malphas Engine internals.

---

## Planned Repository Layout

The directory tree below tracks the active M1 files and planned M2–M4 modules:

```text
goetia/
├── README.md                  # Project overview, pillars, CLI contract, and roadmap
├── LICENSE-MIT                # MIT dual license
├── LICENSE-APACHE             # Apache-2.0 dual license
├── .gitignore                 # Mojo, C, Pixi, shader, and build ignores
├── .bael/                     # Bael presets, audit rules, and shared agent memory
├── malphas.project            # External Malphas project manifest (schema, scenes, systems)
├── main.mscene                # Bootstrap scene descriptor for Workbench & Player
├── assets/                    # Project assets root (placeholder for biome tables & icons)
├── docs/
│   └── ARCHITECTURE.md        # Memory layout, pipelines, mechanics, and engine contract
├── systems/                   # Freestanding Mojo 1.3.0 game simulation modules (M1)
│   ├── __init__.mojo          # Game module exports wired into Malphas project host
│   ├── world_gen.mojo         # Deterministic FNV-64 heightmap, caves, strata, ARGB biomes
│   ├── chunk_pool.mojo        # 16x16x16 SoA chunk ring, solid/surface bitsets, O(1) edits
│   ├── voxel_swarm.mojo       # 6-neighbor surface delta sync to VoxelInstance32
│   └── gameplay.mojo          # Fixed-step world streamer and Malphas tick entrypoint
├── tests/
│   └── test_m1_world.mojo     # M1 layout, determinism, culling, O(1) edits & eviction gates
│
│   # Planned for M2–M4 (not yet created):
├── systems/destruction.mojo   # Fracture bursts (ECS + Physics debris pool)
├── systems/player.mojo        # O(1) voxel collision, walk/run/jump/coyote, 1st/3rd camera
├── systems/raycast_dda.mojo   # Exact 3D DDA voxel mining and placement raycast
├── systems/audio_modal.mojo   # Phoenix ModalSynthSimd material + hardness resonance bridge
└── replays/                   # Deterministic `.mlrp` golden traces for CI verification
```

---

## Quickstart Contract

Once Milestone M1 lands and the Malphas CLI (`malphas`) is installed from [Malphas Engine](https://github.com/calinrus-dev/malphas-engine), Goetia targets a four-command developer workflow with zero engine checkout required:

| Step | Command | Purpose |
| :--- | :--- | :--- |
| 1. Verify environment | `malphas doctor` | Checks OS/arch, Vulkan 1.3 loader and ICDs (hardware or Lavapipe), compiled SPIR-V shaders, Player/Workbench libraries, and Mojo toolchain availability. |
| 2. Develop interactively | `malphas dev` | Launches Malphas Workbench bound to the Goetia project with live system hot-reload, filterable console drawer, and GPU Swarm profiler telemetry. |
| 3. Play standalone | `malphas play` | Runs Goetia directly on the lightweight Malphas Player runtime (zero editor symbols, full Visibility Buffer + GPU Swarm + Sirius GI + Phoenix audio). |
| 4. Package release | `malphas pack --profile release` | Bakes project assets and compiles a relocatable Player release bundle with checksum verification. |

> **Contract Note:** The `malphas` unified CLI (`doctor`, `dev`, `play`, `pack`) and `MALPHAS_SWARM_MODE_EXTERNAL_VOXEL` GPU hooks are defined as the upstream engine prerequisites tracked in Malphas Engine.

---

## Development Roadmap

| Milestone | Scope | Exit Criteria |
| :--- | :--- | :--- |
| **M0 — Blueprint & Contract** *(Done)* | Repository initialization, core pillars, engineering architecture specification, engine boundary contract, dual licensing. | Clean `main` branch with documentation only, valid internal links, and zero secret leaks (`gitleaks`). |
| **M1 — World Streaming & GPU Surface Pipeline** *(Current)* | `malphas.project` bootstrap, fixed-pool `16x16x16` chunk ring, deterministic FNV-64 terrain + cave generator, 6-neighbor surface extraction, `VoxelInstance32` delta sync. | Passing freestanding M1 Mojo gates, `project_editor` shared-lib build, and `malphas pack --profile release` verification. |
| **M2 — Player Locomotion & DDA Interaction** | O(1) voxel-grid player collision, walk/run/jump/coyote time, 1st/3rd-person spring-arm camera with terrain occlusion pull-in, 3D DDA mining & placement raycast. | Smooth traversal across caves and cliffs, accurate targeted voxel highlighting, zero camera/player clipping. |
| **M3 — Grayscale Destruction, Debris & Modal Audio** | `0..255` hardness mask progression, Visibility Buffer progressive whitening & fracture feedback, O(1) neighbor reveal on break, bounded ECS/Physics debris bursts, Phoenix `ModalSynthSimd` hardness-scaled audio. | Mining visibly lightens blocks from base hardness to `255` shatter, reveals hidden neighbors without remeshing, spawns colliding debris, and synthesizes distinct material acoustics. |
| **M4 — Deterministic Replay, Polish & Packaging** | `packages/ecs/replay.mojo` FNV-64 golden replay CI gate, headless visual regression capture, HUD/crosshair via Stolas SDF UI, `malphas pack --profile release` bundle verification. | Bit-for-bit identical headless replay checksums across runs and verified standalone release archive. |

---

## License

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option, matching [Malphas Engine](https://github.com/calinrus-dev/malphas-engine).
