# Goetia

**Goetia** is a GPU-first destructible voxel showcase game designed as an external project on top of [**Malphas**](https://github.com/calinrus-dev/malphas) (Mojo 1.3.0, Vulkan 1.3 Visibility Buffer, GPU Swarm, Sirius GI, and [Phoenix Audio](https://github.com/calinrus-dev/phoenix)).

> **Status:** the game runs from its live `tick` in Workbench Play and in the Player of Malphas `v0.12.0`: walk, look, mine, place blocks and lamps, debris that lands on the terrain, creatures that hunt the player, saved games, sound and HUD.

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
- **O(1) Voxel-Grid Collision & Dynamic Debris**: Player locomotion sweeps directly against dense chunk `solid_bitset` grids in O(1) time per step, while shattered voxel fragments are copies of a scene template that the engine physics moves. Chunks near the player or the debris get a static collider with `sim_set_voxel_collider`, one per tick.
- **DDA 3D Mining & Placement Raycast** — Exact 3D Digital Differential Analyzer grid traversal returns the hit voxel coordinate and entry face normal for instant block mining (mask progression) and collision-checked placement.
- **First/Third-Person Locomotion** — Responsive walk, sprint/run, jump, coyote time, jump buffering, and seamless toggle between first-person eye camera and occlusion-aware third-person spring-arm camera.
- **Phoenix Modal Audio Scaled by Hardness** — Zero-WAV procedural impact and shatter synthesis using `phx_audio` (`ModalSynthSimd`), dynamically scaling eigenfrequencies, damping, and spatial impulse energy from block material class and current grayscale hardness mask.
- **Deterministic Simulation & Replay Gate**: Fixed-timestep (`1/60 s`) simulation whose session hash enters the state hash of Malphas, so `malphas playtest` records a session, replays it and compares every hash.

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

The directory tree below reflects the current repository layout:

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
│   ├── blocks.mojo                  # The three materials and the lamp that the player places
│   ├── edits.mojo                   # Changed voxels by chunk, 8 bytes each, for reloads and saved games
│   ├── voxel_swarm.mojo             # 6-neighbor surface delta sync to VoxelInstance32
│   ├── raycast_dda.mojo             # Exact 3D DDA voxel mining and placement raycast
│   ├── player.mojo                  # O(1) voxel collision, coyote/buffer jump, 1st/3rd camera
│   ├── audio_modal.mojo             # Hardness-scaled modal impact event bridge (phx_audio IDs)
│   ├── destruction.mojo             # Grayscale 0..255 damage and a ring of 256 debris entities
│   ├── creatures.mojo               # Up to 8 creatures: navigation grid, paths, bites and jointed corpses
│   ├── terrain_colliders.mojo       # Static colliders of the chunks near the player, the debris and the corpses
│   ├── spawned.mojo                 # Marks the copies of a session, which a restart removes
│   ├── controls.mojo                # Input map and what a tick reads from it
│   ├── hud_overlay.mojo             # Crosshair, target and its hardness or health, blocks, save result, health
│   └── gameplay.mojo                # World streaming, GoetiaSession and the tick that Malphas calls
├── build_scene.py                   # Rebuilds main.mscene with the templates that the systems copy
└── tests/
    ├── test_m1_world.mojo           # M1 layout, determinism, culling, O(1) edits & eviction
    ├── test_m2_player_dda.mojo      # M2 DDA normals, wall collision, jump feel & spring-arm
    ├── test_m3_destruction_audio.mojo # M3 bedrock/shatter & Phoenix ModalSynthSimd
    ├── test_live_session.mojo       # The live tick: stand, dig, debris at rest, restart, equal hashes
    ├── test_world_edits.mojo        # Edits after a reload, saved games, placement, collider reuse, HUD
    ├── test_creatures.mojo          # Paths, bites, respawn, corpses at rest, old and new saves, equal hashes
    ├── dig.json                     # Records a session that digs, and replays it with malphas playtest
    └── hunt.json                    # The same for a session with a kill, a death and a respawn
```

---

## Quickstart Contract

With the [Malphas](https://github.com/calinrus-dev/malphas) `v0.12.0` release and Mojo 1.3.0 on `PATH`, Goetia needs no engine checkout:

| Step | Command | Purpose |
| :--- | :--- | :--- |
| 1. Verify environment | `malphas doctor` | Checks OS/arch, Vulkan 1.3 loader and ICDs (hardware or Lavapipe), compiled SPIR-V shaders, Player/Workbench libraries, and Mojo toolchain availability. |
| 2. Develop interactively | `malphas dev` | Launches Malphas Workbench bound to the Goetia project with live system hot-reload, filterable console drawer, and GPU Swarm profiler telemetry. |
| 3. Play standalone | `malphas play` | Runs Goetia directly on the lightweight Malphas Player runtime (zero editor symbols, full Visibility Buffer + GPU Swarm + Sirius GI + Phoenix audio). |
| 4. Package release | `malphas pack . --profile release -o dist/goetia-release` | Bakes project assets and compiles a relocatable Player release bundle with checksum verification. |

Checks for a change, in this order. The last two record a session and replay it in a headless Workbench. One digs four voxels down. In the other, the player kills a creature, and the next one kills the player:

```sh
malphas check .
malphas build .
malphas test .
malphas pack . --profile release -o dist/goetia-release
malphas playtest tests/dig.json .
malphas playtest tests/hunt.json .
```

After a change to `build_scene.py`, rebuild the scene with `MALPHAS_HOME=<release folder> python3 build_scene.py`.

| Action | Keyboard and mouse | Gamepad |
| :--- | :--- | :--- |
| Walk, sprint, jump | WASD, Shift or Q, Space | Left stick, none, A |
| Look | Mouse or arrow keys | Right stick |
| Mine or strike, place | Left and right button, or F and G | RB, LB |
| Block to place: granite, loam, iron, lamp | 1, 2, 3, 4 | none |
| First or third person | V | Y |
| Save, load | K, L | none |

Edits stay when a chunk leaves the ring of 3 x 3 columns and comes back. K writes the seed, the player, the edits and the creatures to the slot `slot1`, and L goes back to it, without the debris that was in the air and without corpses. Saved games from before the creatures still load, with full health. A saved game brings its own scene, and those have no creature templates, so no creature ever comes in there, also after saving again. A new game has them. The HUD shows the result of a save, and the load errors that the host reports.

Every 8 s a creature comes in at 12 m or more from the player, up to 8 of them. They walk over the top of the terrain, around pits and up steps of one voxel. A bite takes 10 of the 100 points of health, which do not come back. Without any left, the player starts again at the first column, and the edits stay. The mining button strikes a creature that is closer than the aimed voxel, and the fifth strike kills it.

In Malphas `v0.12.0`, voxels block the sun and indirect light, so a closed cave is dark. A lamp lights what is near it.

Limits:

- A game keeps up to about 130,000 changed voxels, which fit in the 1 MiB that a saved game has for a project. Beyond that the HUD shows `EDITS FULL`, and only voxels that have changed before can change again.
- Malphas `v0.12.0` samples up to 1,024 emissive voxels near the camera directly. With more of them, only indirect bounces find them, and small lamps are noisy.
- Creatures only know the highest voxel of each column, so they do not enter caves or go below a roof. They cannot climb two voxels, and a player in a hole two or more voxels deep is out of their reach. One that the ring of chunks leaves behind goes away.
- The `record` step of the playtests needs Malphas `v0.11.0` or newer. The recording goes away with the run, because its state hashes only hold for the build that recorded them.
- The systems use `List`, which does not link in a Windows pack. Goetia packs for Linux only.

---

## Development Roadmap

| Milestone | Scope | Exit Criteria |
| :--- | :--- | :--- |
| **M0 — Blueprint & Contract** *(Done)* | Repository initialization, core pillars, engineering architecture specification, engine boundary contract, dual licensing. | Clean `main` branch with documentation only, valid internal links, and zero secret leaks (`gitleaks`). |
| **M1 — World Streaming & GPU Surface Pipeline** *(Done)* | `malphas.project` bootstrap, fixed-pool `16x16x16` chunk ring, deterministic FNV-64 terrain + cave generator, 6-neighbor surface extraction, `VoxelInstance32` delta sync. | Passing freestanding M1 Mojo gates, `project_editor` shared-lib build, and `malphas pack --profile release` verification. |
| **M2 — Player Locomotion & DDA Interaction** *(Done)* | O(1) voxel-grid player collision, walk/run/jump/coyote time/buffer, 1st/3rd-person spring-arm camera with terrain occlusion pull-in, 3D DDA mining & placement raycast. | Passing M2 DDA normal, zero-tunnel, wall-clamp, jump-feel, and spring-arm occlusion gates. |
| **M3 — Grayscale Destruction, Debris & Modal Audio** *(Done)* | `0..255` hardness mask progression, bedrock deflection, O(1) neighbor reveal on break, bounded 256-body `packages/physics` debris bursts, Phoenix `ModalSynthSimd` hardness-scaled audio check. | Passing M3 damage/shatter and real zero-heap `ModalSynthSimd` synthesis gates (ring bound and restart moved to `test_live_session.mojo`). |
| **M4: Live Session, HUD & Packaging** | `GoetiaSession` as a resource of the live `tick`, terrain colliders, debris entities, HUD, input and camera, and a session that `malphas playtest` records and replays. | `tests/test_live_session.mojo` passes on the published `v0.11.0` archive, and `malphas playtest tests/dig.json` replays its recording with equal hashes. |
| **M5: Creatures** | Up to 8 creatures on a navigation grid of the chunk ring, player health and respawn, ragdolls of jointed boxes, and a save format with both. | `tests/test_creatures.mojo` passes on the published `v0.12.0` archive, and `malphas playtest tests/hunt.json` replays its recording with equal hashes. |

---

## License

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option, matching [Malphas](https://github.com/calinrus-dev/malphas).
