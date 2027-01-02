# Goetia Engineering Architecture

This document specifies the internal data structures, procedural pipelines, GPU-first visibility stack, destruction mechanics, locomotion/collision model, and upstream engine boundary contract for **Goetia**—an external destructible voxel game built on [**Malphas**](https://github.com/calinrus-dev/malphas).

[Back to README](../README.md)

[System Overview](#system-overview) · [Chunk Memory Layout and Budgets](#chunk-memory-layout-and-budgets) · [Procedural World Generation Pipeline](#procedural-world-generation-pipeline) · [Visibility and GPU-First Optimization Stack](#visibility-and-gpu-first-optimization-stack) · [Grayscale Hardness and Progressive Destruction](#grayscale-hardness-and-progressive-destruction) · [Player Controller Camera Raycast and Replay](#player-controller-camera-raycast-and-replay) · [Engine Boundary Contract](#engine-boundary-contract)

---

## System Overview

Goetia is architected around four non-negotiable engineering invariants inherited from Malphas:

1. **Zero Heap Allocations per Frame:** All chunk storage, surface dirty queues, GPU Swarm slot free-lists, dynamic debris entities, and Phoenix audio resonators live in fixed-capacity pre-allocated pools/arenas.
2. **GPU-First Visibility Without Chunk Remeshing:** Traditional greedy-meshed voxel engines stall CPU frames rebuilding vertex/index buffers whenever a block breaks. Goetia maintains a dense 6-neighbor surface set per chunk and streams only exposed voxel instances (`MalphasVoxelInstance32`) into Malphas's GPU Swarm, delegating frustum culling, two-pass Hi-Z occlusion culling, Visibility Buffer rasterization, and Sirius GI completely to Vulkan 1.3.
3. **Freestanding Mojo 1.3.0 Simulation Core:** Gameplay simulation consumes Malphas standalone libraries (`math`, `ecs`, `physics`, `input`, `vfs`, `phx_audio`, `ui`) without OS/Python/C-allocator dependencies in the tick loop, enabling deterministic FNV-64 replay verification.
4. **Strict Engine Boundary:** Goetia never forks Malphas, never embeds Vulkan C11 host files, and communicates exclusively through documented Malphas Mojo facades, C11 ABI tables, and the `malphas` CLI.

```mermaid
flowchart TD
    Seed["FNV-64 World Seed + Chunk Coords"] --> Gen["Procedural World Gen (2D Heightmap + 3D Caves + Strata)"]
    Gen --> ChunkPool["Fixed-Pool 16x16x16 Chunk Ring (SoA + Bitsets)"]
    Input["Malphas Input Actions & Axes"] --> Player["Player Controller (O(1) Voxel Collision + 1st/3rd Camera)"]
    Player --> DDA["3D DDA Mining & Placement Raycast"]
    DDA --> Mask["Grayscale Hardness Mask (0..255)"]
    Mask -->|"Update mask / Shatter at 255"| ChunkPool
    Mask -->|"Fracture burst"| Debris["ECS + Physics Dynamic Debris Pool"]
    Mask -->|"Material + hardness + velocity"| Audio["Phoenix ModalSynthSimd (phx_audio)"]
    ChunkPool -->|"6-Neighbor Surface Delta (<= 7 writes/break)"| SwarmSync["External Voxel Swarm Writer"]
    SwarmSync -->|"MalphasVoxelInstance32 (32B)"| GpuSwarm["Malphas GPU Swarm (MODE_EXTERNAL_VOXEL)"]
    GpuSwarm --> Cull["Vulkan 1.3 Frustum + Two-Pass Hi-Z Occlusion Culling"]
    Cull --> VisBuf["Visibility Buffer Resolve (ARGB + Damage Whitening)"]
    VisBuf --> Sirius["Sirius GI (ReSTIR + SDF Clipmaps)"]
    ChunkPool --> Replay["Deterministic Replay Gate (sim_runtime/replay.mojo FNV-64)"]
    Debris --> Replay
    Player --> Replay
```

---

## Chunk Memory Layout and Budgets

### Coordinate System and Linear Indexing

Each chunk covers a fixed `16 × 16 × 16` voxel volume (`CHUNK_SIZE = 16`, `CHUNK_VOXELS = 4096`, `1 voxel = 1.0 m³` world scale). World integer coordinates `(wx, wy, wz)` map via arithmetic bit shifts:

- Chunk coordinate: `(cx, cy, cz) = (wx >> 4, wy >> 4, wz >> 4)`
- Local coordinate: `(lx, ly, lz) = (wx & 15, wy & 15, wz & 15)`
- Linear index (YXZ order): `idx = (ly << 8) | (lz << 4) | lx`

YXZ ordering places horizontal `(x, z)` slices contiguously in L1/L2 cache, matching 2D heightmap sweeps, 8-lane SIMD horizontal scans (`SIMD[DType.uint8, 8]` / `SIMD[DType.uint32, 8]`), and vertical player footprint checks.

### Per-Chunk Structure-of-Arrays (SoA) Layout

Every resident slot in the pre-allocated chunk pool stores flat, 64-byte-aligned arrays with zero pointers to heap allocations:

| Field | Element Type | Count | Size (Bytes) | Purpose |
| :--- | :--- | ---: | ---: | :--- |
| `header` | `ChunkHeader64` | 1 | `64` | `(cx, cy, cz)`, generation epoch, `solid_count`, `surface_count`, dirty flags, neighbor residency mask, FNV-64 chunk state digest. |
| `color_argb` | `UInt32` | 4,096 | `16,384` | Packed voxel color and material tag: `A[31:24]` material class + flags, `R[23:16]`, `G[15:8]`, `B[7:0]` sRGB albedo. `0x00000000` denotes air. |
| `hardness_mask` | `UInt8` | 4,096 | `4,096` | Active grayscale hardness/destruction state (`0` = indestructible black bedrock, `1..254` = intact-to-fracturing, `255` = shattered/empty). |
| `base_hardness` | `UInt8` | 4,096 | `4,096` | Immutable initial hardness assigned at generation/placement, used to compute normalized visual damage ratio and acoustic pitch decay. |
| `solid_bitset` | `UInt64` | 64 | `512` | 1 bit per voxel (`1` = solid collidable block, `0` = air). Enables branch-minimal 6-neighbor bitmask tests and O(1) player collision queries. |
| `surface_bitset` | `UInt64` | 64 | `512` | 1 bit per voxel (`1` = currently exposed and resident in GPU Swarm). Drives O(1) incremental GPU updates. |
| `swarm_slot_map` | `UInt32` | 4,096 | `16,384` | Direct map from local voxel index `0..4095` to GPU Swarm slot index (`0xFFFFFFFF` if unallocated/hidden). Guarantees O(1) in-place damage updates and despawns. |
| **Total per Resident Chunk** | — | — | **`42,048` (~41.06 KiB)** | Fits comfortably in L2 cache per active chunk; zero indirection overhead on edits. |

> **Compact Memory Profile (Optional Low-RAM Mode):** Replacing the dense `swarm_slot_map` with a sparse per-chunk open-addressed table (sized to active surface voxels, typically 6%–14% of 4,096) and deriving `base_hardness` from the `A[31:24]` material table reduces the core voxel arrays to **`21,568` B (~21.1 KiB/chunk)** plus the sparse slot table (~25–26 KiB total) for memory-constrained platforms (e.g., Android ARM64).

### Edits and Saved Games

`systems/edits.mojo` keeps what the player changed, apart from the pool. Each chunk with changes has its coordinates and a list of 8-byte cells, one for each voxel that was damaged, broken or placed:

| Bits | Content |
| :--- | :--- |
| `0..31` | `color_argb`, 0 for air |
| `32..39` | `base_hardness` |
| `40..47` | `hardness_mask` |
| `48..59` | Linear index of the voxel |
| `60..63` | 0 |

`GoetiaWorld.stream_step` generates a chunk, applies its cells and then extracts the surface. Chunks and cells stay in the order of their first change, so the same input gives the same hash, also after a load.

`GoetiaSession` has the `SavedState` trait. It writes a magic number, a format version, the seed, the counters, the chosen block, the player and the edits. Version 2 adds the health of the player, the ticks until the next creature and the 8 creature slots at the end, so the reader takes version 1 too, with full health and no creatures. The engine saves the ECS world next to these bytes and goes on with it after a load. The world of a version 1 game lacks the templates `creature` and `fallen`, so `sim_spawn` makes nothing and each new creature frees its slot again. Saving that game writes version 2, still without the templates. Edits take at most 1 MiB less 4 KiB, because a saved game has 1 MiB for the state of a project. Without room for a new cell, `_use_hands` leaves the voxel as it is.

The reader checks the magic number, the version, the range of each value of the player and the creatures, the chunk coordinates and every cell. Bytes that do not fit clear `StateReader.ok`, and the engine then drops the value and the game starts anew. After a load, the first tick removes the saved debris, creature and collider entities and binds the input map, the pointer and the voxels of the host again. Debris and corpses are not saved. Creatures get new entities and plan their paths anew. A game saved while chunks still stream in loads with the whole ring.

### Active View Radius Memory & GPU Swarm Budgets

Let horizontal chunk radius be `R` (active grid width `2R + 1`) and vertical loaded stack height be `H_c` chunks (`16 * H_c` meters vertical span).

| Profile | Grid `(2R+1)² × H_c` | Resident Chunks | Total Voxels | CPU Chunk Pool RAM (`41.06 KiB/chunk`) | Est. Exposed Surface Voxels (8%–12% solid) | GPU Swarm Buffer (`32 B/voxel`) |
| :--- | :---: | ---: | ---: | ---: | ---: | ---: |
| **Compact / Mobile** | `9 × 9 × 4` (`R=4`) | `324` | `1.33 M` | `13.0 MiB` | `~55k – 85k` | `~2.7 MiB` |
| **Default Desktop** | `13 × 13 × 6` (`R=6`) | `1,014` | `4.15 M` | `40.7 MiB` | `~180k – 280k` | `~9.0 MiB` |
| **Extended Showcase** | `17 × 17 × 6` (`R=8`) | `1,734` | `7.10 M` | `69.5 MiB` | `~310k – 480k` | `~15.4 MiB` |
| **Hard Engine Cap** | Bounded by Swarm | — | — | Fixed pool | **`1,044,480` max** (`1,048,576 - 4,096`) | **`31.9 MiB`** (`32.0 MiB` total) |

**Engine Capacity Guardrails:**
- Malphas GPU Swarm (`pal/vk_swarm.h`) reserves `MALPHAS_SWARM_CPU_RESERVE = 4,096` slots for CPU ECS entities (player, dynamic debris, tools, lights) out of `MALPHAS_SWARM_MAX_ENTITIES = 1,048,576`, leaving **`1,044,480` slots** available for external voxel instances.
- When the renderer's indirect draw/instance ceiling is configured below `1,048,576` (for example, a default `65,536` visible-instance budget), Goetia scales its streaming ring radius and LOD horizon automatically to stay strictly below the active `max_gpu_instances` limit with zero silent truncation.

---

## Procedural World Generation Pipeline

World generation is strictly pure, stateless per chunk, and deterministic across architectures (no platform RNG, no unordered hash iteration, IEEE-754 float32 math only).

### Stage 1 — Deterministic FNV-64 Seeding

Each chunk derives its local seed from the global 64-bit `world_seed` using the exact FNV-1a 64-bit constants used by Malphas Replay (`REPLAY_FNV64_OFFSET = 0xCBF29CE484222325`, `REPLAY_FNV64_PRIME = 0x100000001B3`):

```text
chunk_seed = fnv64_mix_i32(
    fnv64_mix_i32(
        fnv64_mix_i32(world_seed ^ REPLAY_FNV64_OFFSET, cx),
        cy
    ),
    cz
)
```

### Stage 2 — Macro Biome Climate & ARGB Palettes

Low-frequency 2D gradient noise samples `(continentalness, erosion, humidity, temperature)` per `(wx, wz)` column and selects a deterministic biome entry:

| Biome | Primary Surface ARGB (`0xAARRGGBB`) | Subsurface / Stone ARGB | Accent / Mineral ARGB | Material Class (`A` nibble) |
| :--- | :--- | :--- | :--- | :--- |
| **Obsidian Crags** | `0x1032353D` (charcoal slate) | `0x101E2026` (basalt) | `0x30C86428` (amber pyrite) | `MAT_STONE` / `MAT_METAL` |
| **Verdant Highland** | `0x204B7A3B` (mossy turf) | `0x206E5338` (loam) | `0x10787E84` (granite) | `MAT_WOOD` / `MAT_STONE` |
| **Ochre Badlands** | `0x10B66A3E` (terracotta) | `0x108C4D32` (red sandstone) | `0x40D9C89E` (quartzite) | `MAT_STONE` / `MAT_GLASS` |
| **Crystalline Cavern** | `0x40548FA8` (teal crystal) | `0x102E3947` (deep gneiss) | `0x30B8C4D0` (iron vein) | `MAT_GLASS` / `MAT_METAL` |

A deterministic per-voxel hash applies ±4–8 LSB luminance jitter to `R, G, B` while keeping `A` (material class + rendering flags) exact, ensuring readable surface silhouettes under Sirius GI without washing out the grayscale destruction feedback.

### Stage 3 — 2D Fractal Heightmap

A 4-octave 2D FBM heightfield computes surface altitude `H(wx, wz)` in integer voxels, modulated by `continentalness` and `erosion` to produce navigable plateaus, cliff faces, and river basins.

### Stage 4 — 3D Cave & Cavern Carving

For every cell with `wy < H(wx, wz)` and `wy > 1`, two 3D noise fields evaluate subterranean voids:
- **Cheese Caverns:** low-frequency 3D simplex density carving large chambers suitable for Sirius GI bounce lighting.
- **Spaghetti Tunnels:** dual ridged 3D noise intersection (`|n1| + |n2| < tunnel_threshold`) carving winding passages that occasionally breach the surface.

### Stage 5 — Depth-Stratified Hardness Curve

Solid voxels receive initial `base_hardness` (and equal initial `hardness_mask`) strictly ordered from `0` (indestructible bedrock) upward to `235` (fragile topsoil/crystal):

- `wy == 0` -> `0` (pure black indestructible bedrock floor; guarantees the player can never fall out of the world).
- `1 <= wy < 12` -> `16..48` (deep abyssal basalt / obsidian veins).
- `12 <= wy < H - 6` -> `64..128` (stratified granite, shale, and embedded metal ores).
- `H - 6 <= wy < H - 1` -> `144..188` (packed clay, sandstone, roots).
- `wy == H - 1` -> `196..232` (topsoil, gravel, turf, fragile crystalline formations).

---

## Visibility and GPU-First Optimization Stack

Goetia achieves high frame rates on dense destructible worlds by filtering geometry across **three cascading tiers**, ensuring occluded interior blocks never reach VRAM and occluded exterior blocks never reach pixel shading.

### Tier 1 — Chunk Frustum and Distance Streaming Ring

- **Fixed Toroidal Pool:** Chunks reside in a pre-allocated ring indexed by `((cx mod W), (cy mod H), (cz mod D))` (or a fixed-capacity open-addressed spatial hash table with zero dynamic resize).
- **Amortized Streaming Budget:** As the player crosses chunk boundaries, newly entering chunks queue into a fixed ring buffer and generate at most `K_gen` chunks per frame (default `2..4`, guarded by a millisecond CPU budget) so movement never spikes frame time.
- **Chunk-Level AABB Culling:** Before queuing surface sync work, each chunk's `16×16×16` AABB is tested against view distance and camera frustum planes; chunks leaving the streaming radius release their GPU Swarm slots back to the atomic free-list in bulk.

### Tier 2 — Per-Chunk 6-Neighbor Surface Extraction

Interior solid voxels surrounded on all 6 faces (`±X, ±Y, ±Z`) by solid neighbors are completely invisible and **never occupy GPU Swarm slots**:

- **Initial Chunk Extraction:** After terrain generation, a fast bitset sweep over `solid_bitset` (reading 1-voxel-thick border slices from adjacent resident chunks, treating unloaded distant borders conservatively as solid until the neighbor arrives) marks `surface_bitset[idx] = 1` iff voxel `idx` is solid AND at least one of its 6 face neighbors is air.
- **O(1) Destruction Update (Zero Remeshing):** When voxel `V` at `(wx, wy, wz)` reaches `hardness_mask == 255` and shatters:
  1. Clear `solid_bitset[V]`, `surface_bitset[V]`, and `color_argb[V]`.
  2. Write a single hidden/despawn update (`scale = 0.0f`) to `V`'s `swarm_slot_map[V]` and push that slot onto Goetia's CPU-side mirror free-list (releasing the GPU Swarm slot).
  3. Inspect the **at most 6 face-adjacent neighbors** `N ∈ {(±1,0,0), (0,±1,0), (0,0,±1)}` (crossing chunk boundaries seamlessly in O(1)).
  4. For each neighbor `N` that is solid and currently has `surface_bitset[N] == 0`: set `surface_bitset[N] = 1`, allocate one Swarm slot, record `swarm_slot_map[N]`, and append `MalphasVoxelInstance32` to the frame's dirty upload batch.
- **O(1) Placement Update:** Placing a solid block `P` allocates 1 Swarm slot for `P` and checks its 6 neighbors; any neighbor that now has all 6 faces occluded clears `surface_bitset[N]` and releases its Swarm slot (`<= 7` instance writes total).

This guarantees bounded **O(1) worst-case cost (`<= 7` instance mutations)** per voxel edit regardless of chunk complexity or world size.

### Tier 3 — GPU Swarm -> Frustum & Hi-Z Culling -> Visibility Buffer -> Sirius GI

Exposed surface voxels stream directly into Malphas's Vulkan 1.3 GPU-driven pipeline:

1. **Compact 32-Byte GPU Upload (`MalphasVoxelInstance32`):**
   - `pos[3]: Float32` (12 B) — world-space voxel center `(wx + 0.5, wy + 0.5, wz + 0.5)`.
   - `scale: Float32` (4 B) — uniform voxel edge length (`1.0` active, `<= 0.0` hidden/culled).
   - `color_argb: UInt32` (4 B) — `A` material/flags + `R, G, B` sRGB base color.
   - `damage_u8_packed: UInt32` (4 B) — bits `[7:0]` = grayscale `hardness_mask` (`0..255`), bits `[15:8]` = `base_hardness`, upper bits = chunk/material flags.
   - `mesh_id: UInt32` (4 B) — shared unit-cube mesh slot in the baked MPAK (single static mesh shared by all terrain voxels).
   - `flags: UInt32` (4 B): `MALPHAS_VOXEL_FLAG_HIDDEN` for a free slot, `MALPHAS_VOXEL_FLAG_EMISSIVE` for a lamp, 0 for other voxels. Bit 24 of `color_argb` marks a lamp in the chunk pool.
2. **GPU Swarm Compute Pass (`MALPHAS_SWARM_MODE_EXTERNAL_VOXEL = 2u`):**
   - Reads the uploaded `MalphasVoxelInstance32` BDA buffer, updates `inst_xform`, `inst_meta`, `bda_alive_bitset`, and `GpuSwarmControl64` without touching CPU ECS slabs.
   - Hidden slots (`scale <= 0.0`) emit degenerate bounds so they are discarded immediately in culling.
3. **Two-Pass GPU Frustum + Hi-Z Occlusion Culling:**
   - Malphas's compute culler tests every active voxel instance against the 6 view frustum planes (`frust_cull`) and the previous/current frame Hierarchical-Z depth pyramid (`hiz_p1`, `hiz_p2`, `hiz_occ`).
   - Entire underground caves, back-side hill faces, and cliffs hidden behind foreground ridges are culled on the GPU before rasterization.
4. **Visibility Buffer Resolve & Sirius GI:**
   - Only visible unoccluded voxels rasterize compact primitive/instance IDs into the Visibility Buffer.
   - `visibility_resolve.slang` decodes `color_argb` (sRGB to linear albedo) and `damage_u8` (`0..255`), applies progressive whitening and fracture micro-patterning, and feeds linear surface radiance into **Sirius GI** (`sirius_restir.slang` + SDF clipmaps) for real-time colored bounce lighting in carved caves and canyons.

---

## Grayscale Hardness and Progressive Destruction

### The `0..255` Grayscale Hardness & Damage Spectrum

A single `UInt8` grayscale domain governs both **inherent block strength** and **live visual fracture state**, making destruction legible without floating health bars:

| Mask Range (`0..255`) | Grayscale Tone | Material Tier / Structural State | Destruction Behavior |
| :---: | :--- | :--- | :--- |
| **`0`** | Pure Black (`#000000`) | **Indestructible Bedrock** | Immune to all hits; returns metallic-stone deflection clang. |
| **`1..63`** | Deep Charcoal | Obsidian, abyssal basalt, reinforced ore | High resistance; slow mask climb per strike; deep resonant modal pitch. |
| **`64..127`** | Dark Slate | Granite, limestone, dense masonry | Moderate resistance; steady whitening under sustained mining. |
| **`128..191`** | Mid Gray | Timber, brick, packed clay, sandstone | Fast excavation; crisp wood/stone fracture harmonics. |
| **`192..254`** | Light Gray -> Near White | Soft soil, gravel, crystal, or heavily fractured rock | Imminent structural failure; bright white stress veins visible on surface. |
| **`255`** | Pure White (`#FFFFFF`) | **Shatter Threshold** | Block breaks immediately; clears cell, reveals `<= 6` neighbors, bursts debris, plays shatter transient. |

### Hit Energy & Progressive Damage Formula

When the player strikes a solid voxel at index `idx` with tool/impact energy `E_hit > 0`:

1. **Bedrock Guard:** If `hardness_mask[idx] == 0`, abort mutation (emit deflection audio + spark feedback only).
2. **Resistance-Scaled Progression:** Harder blocks (lower `base_hardness`) absorb more energy per mask step:
   ```text
   toughness   = 1.0 + 3.0 * (1.0 - Float32(base_hardness[idx]) / 255.0)
   raw_delta   = Int(round(E_hit / toughness))
   step_delta  = max(1, raw_delta)
   next_mask   = min(255, Int(hardness_mask[idx]) + step_delta)
   hardness_mask[idx] = UInt8(next_mask)
   ```
3. **Visual Progressive Whitening (Shader Resolve):**
   - Normalize damage progression from the voxel's initial state:
     ```text
     damage_t = saturate(Float32(damage_u8 - base_u8) / Float32(max(1, 255 - base_u8)))
     ```
   - Blend base linear albedo toward pure white (`vec3(1.0)`) using a perceptual curve (`pow(damage_t, 1.35)`) combined with world-space triplanar Voronoi/fracture line weighting so cracks appear first and the whole block flashes near-white just prior to `255`.
   - Updating a damaged (non-broken) voxel writes **exactly 1** `MalphasVoxelInstance32` struct to its existing `swarm_slot_map[idx]`.

### Fracture Burst at `255` (ECS + Physics Debris)

When `next_mask == 255`:

1. Execute the O(1) chunk clear and `<= 6` neighbor surface reveal.
2. Spawn `N_debris` (`4..8`) dynamic micro-voxel cubes (`scale = 0.22..0.32 m`, inheriting the shattered block's `color_argb` and lightened damage tint) from a fixed-capacity ring buffer of **at most 256 active debris bodies** (oldest sleeping/expired debris recycled with zero heap allocations).
3. Each piece is a copy of the hidden `debris` template of `main.mscene` (`sim_spawn`). `sim_set_velocity` throws it outward and up from the struck face, and the engine physics moves it from the next step on. One burst per tick stays far below the 128 motions that the engine queues.
4. Debris lands on the static colliders of `systems/terrain_colliders.mojo`, sleeps on its own, and despawns after 180 ticks (3.0 s).

### Terrain Colliders

- Each chunk within 8 m of the player, or 2 m of a piece of debris or the chest of a corpse, gets a triangle collider with `sim_set_voxel_collider`, on a copy of the hidden empty group `chunk`.
- At most one collider is built per tick: first that of an edited chunk, then that of the nearest chunk without one.
- The entity of a chunk that left the range goes to the next chunk that needs one, so there are never more entities than chunks in the ring.
- The pool stores bits by x, then z, then y. The engine takes x, then y, then z, so `chunk_collider_bits` moves the 256 rows of 16 bits.

### Creatures

`systems/creatures.mojo` keeps up to 8 creatures in fixed slots and moves them with the `NavAgents` of Malphas.

- The navigation grid has 48 x 48 cells of 1 m over the ring of 3 x 3 chunks. The height of a cell is the top of its highest solid voxel, and a column with a chunk that is not resident is a hole. `bake_heights` with 60 degrees and 1 m keeps steps of one voxel open, also on a slope along both axes, whose 54.7 degrees would not pass 45. It blocks both sides of a higher step.
- The grid is built again only when a hash over the center chunk and the `generation` and `solid_edits` of each slot changes. Without a live creature, that only happens in the ticks that try to bring one in.
- Slot `tick % 8` plans its path in each tick, so at most one path is planned per tick and each creature plans 7.5 times per second. Between two plans, the crowd step keeps it out of blocked cells.
- The feet follow the highest column under the creature that is at most one voxel above its own, at 6 m/s, so a creature climbs while it crosses the border.
- A new creature comes in every 480 ticks. A hash of the seed and the tick picks one cell per tick, until one is open, at least 12 m away and connected with the place of the player.
- A creature within 2 m bites every 46 ticks: it waits for 45 and bites in the next one. Those 2 m are less than the distance through a wall of one voxel, because the cells at its sides are blocked. A creature that a new wall leaves in a blocked cell does not bite until it has walked out.
- The mining ray also tests the box of each creature and takes the closer hit.

A dead creature leaves a copy of the template `fallen`: six boxes, five of which hang from the chest by ball joints with cones. They are siblings below a group without a body, because Malphas only shows the yaw of a body that hangs from another one. `despawn_recursive` removes the group with its parts after 600 ticks, or earlier when a fifth corpse needs the slot. If its chunk leaves the ring before that, the collider goes too, and the corpse falls to the plane at `y = 0` and stays there for the rest of its ticks. The live template has the same boxes without bodies, so the corpse starts in the same pose.

When the health of the player reaches 0, the creatures go away, the ring streams in around the first column within one tick, and the player stands on its surface again. The edits apply to the chunks that come back.

### Modal Audio Resonance via Phoenix (`phx_audio`)

Goetia uses **zero WAV sample files** for mining and fracture audio. `systems/audio_modal.mojo` turns each strike into a material, a speed and a pitch, and `GoetiaSession.present` passes them to `CueQueue.strike`. The engine plays them on its Phoenix `ModalSynthSimd` banks:

- **Material Preset Selection:** High nibble of `color_argb` maps directly to Phoenix presets: `MAT_METAL` (0), `MAT_STONE` (1), `MAT_WOOD` (2), `MAT_GLASS` (3).
- **Hardness-Scaled Acoustic Parameters:**
  - **Pitch Scale:** Scales inversely with structural damage and block softness (`pitch_scale` shifts upward for dense low-mask stone/metal and detunes downward as cracks accumulate toward `255`, conveying loss of stiffness).
  - **Impact Velocity & Brightness:** Derived from `E_hit` and `1.0 - (hardness_mask / 255.0)`, creating dull thuds on soft soil, sharp ringing clangs on bedrock (`mask == 0`), and high-energy broadband + crystalline partial bursts when shattering at `255`.
- **Spatialization:** Every strike and debris bounce positions its modal voice in 3D space through Phoenix's zero-heap FOA/HRTF spatializer, room response, and true-peak limiter.

---

## Player Controller Camera Raycast and Replay

### O(1) Voxel-Grid Player Collision and Locomotion

Player physics uses a dedicated vertical capsule/AABB (`radius = 0.35 m`, `height = 1.75 m`, matching Malphas `CharacterConfig.humanoid()` proportions) resolved directly against chunk `solid_bitset` arrays rather than spawning thousands of static triangle colliders:

- **Separable Axis Sweep (O(1)):** Each fixed tick (`dt = 1/60 s`) sweeps `Y` (gravity + jump/landing), then `X`, then `Z` independently. Each axis tests only the integer voxel cells intersecting the player's swept bounding box (`<= 2 × 3 × 2 = 12` bitset lookups per axis), guaranteeing strictly constant time independent of world size.
- **Locomotion Mechanics:**
  - **Walk / Sprint:** Camera-basis planar acceleration with crisp ground friction and reduced air control.
  - **Jump, Coyote Time & Buffering:** Stepping off a ledge preserves a `110 ms` (`7` ticks at 60 Hz) coyote-time grace window; pressing jump up to `100 ms` (`6` ticks) before touching down buffers an immediate launch upon landing.
  - **Step-Up Assist:** Automatic smooth climb over 1-voxel/partial ledges when unobstructed above, preventing snagging on mined terrain stairs.
- **Dynamic Debris Isolation:** Debris collides with the terrain and with itself. The player has no body, so falling shards never launch or jitter the controller.

### First-Person and Third-Person Spring-Arm Camera

- **Seamless Mode Toggle:** Single action switches between First-Person (eye offset `+1.58 m` above feet) and Third-Person Spring-Arm (nominal arm length `4.2 m`, slight right-shoulder offset `0.45 m`).
- **Occlusion Pull-In:** In Third-Person mode, a 3D DDA voxel raycast from the pivot shoulder point to the desired camera position pulls the camera forward by a `0.25 m` skin margin whenever solid terrain intervenes, preventing any clipping into cave walls.

### 3D DDA Mining and Placement Raycast

Aiming casts an exact 3D Amanatides & Woo Digital Differential Analyzer ray from the active eye/aim origin along the view forward vector up to `MAX_REACH = 7.0` voxels:

- Steps strictly from voxel face to voxel face (`tMaxX`, `tMaxY`, `tMaxZ`, `tDeltaX`, `tDeltaY`, `tDeltaZ`) with zero floating-point tunneling through thin walls.
- Returns `VoxelRayHit(hit: Bool, wx: Int32, wy: Int32, wz: Int32, nx: Int32, ny: Int32, nz: Int32, dist: Float32)`.
- **Primary Action (Mine):** Applies `E_hit` to `(wx, wy, wz)`, advancing `hardness_mask` toward `255`.
- **Secondary Action (Place):** Computes adjacent target cell `(px, py, pz) = (wx + nx, wy + ny, wz + nz)`. Verifies `(px, py, pz)` is air, inside loaded chunk bounds, and does not intersect the player's AABB before writing the new voxel, updating `solid_bitset` + `surface_bitset`, and syncing `<= 7` Swarm slots. Keys 1 to 4 choose granite, loam, iron or a lamp (`systems/blocks.mojo`).

### Live Session and Replay

- **Session:** `GoetiaSession` holds the voxels, the player, the creatures, the debris ring and the collider entries. It is a resource of the ECS world that `tick` takes and puts back. It owns heap memory, so after a hot reload the new build does not find it: `tick` removes the copies of the old one and starts again.
- **State hash:** `GoetiaSession` is `Hashable`, so its voxels, hardness, edits, player, creatures and debris enter `state_hash` in `play_state` and the checkpoints of a recording, next to the entities and bodies of the engine.
- **Recording:** `play_record` in Workbench writes the input of each tick to an `.mlrp` file, and the `replay` step of `malphas playtest` plays it again. `tests/test_live_session.mojo` checks that two runs of the same input end with the same hash. `tests/dig.json` records a session that digs with the `record` step of Malphas `v0.11.0`, checks how deep the player falls, and replays it with equal hashes. `tests/hunt.json` does the same for a session in which the player kills a creature, walks away, dies and respawns.

---

## Engine Boundary Contract

Goetia treats Malphas as an immutable external dependency. Every integration point falls into an explicit boundary below; nothing outside these interfaces may be accessed or duplicated.

### Consumed Malphas Standalone Mojo Packages (Zero Engine/PAL Imports)

| Package | Malphas Source | Goetia Consumer Module | Exact Symbols / Capabilities Used |
| :--- | :--- | :--- | :--- |
| `math` | `packages/math/` | All `systems/*.mojo` | `Vec3f`, transforms, quaternions, projections, 8-lane SIMD math. |
| `input` | `packages/input/` | `systems/controls.mojo` | `InputActionMap`, key, mouse and gamepad bindings, look and move axes. |
| `nav` | `packages/nav/` | `systems/creatures.mojo` | `NavGrid`, `NavScratch`, `NavNode`, `NavError`. |
| `gameplay` | `modules/gameplay/` | `systems/creatures.mojo` | `NavAgents`, `nav_reachable`. |
| `procgen` | `packages/procgen/` | `systems/world_gen.mojo` | `ValueNoise`, `fbm`. |
| `ecs` | `packages/ecs/` | `systems/gameplay.mojo`, `systems/edits.mojo`, `systems/spawned.mojo` | `World` resources, `SavedState`, `StateReader`, `StateWriter`, `Entity`, queries over the `Spawned` component. |
| `hud` | `packages/hud/` | `systems/hud_overlay.mojo` | `HudDrawList`, `HudCanvas`, `draw_bar`, `draw_text_ascii`. |
| `scene` | `modules/scene/` | `systems/gameplay.mojo`, `systems/destruction.mojo`, `systems/creatures.mojo` | `scene_set_camera`, `scene_capture_pointer`, `PbrMaterial`, `Joint`. |
| `sim_runtime` | `modules/sim_runtime/` | `systems/*.mojo` | `sim_spawn`, `sim_set_velocity`, `sim_apply_impulse`, `sim_ragdoll_pose`, `sim_set_voxel_collider`, `sim_configure_voxels`, `sim_write_voxels`, `sim_cues`, `sim_hud`, `sim_bind_input`, `sim_save_game`, `sim_load_game`, `sim_save_result`, `find_role`, transforms, FNV-64 helpers. |

### Consumed Malphas Host C11 ABI & GPU Swarm Extensions

| Surface | Header / Module | Contract |
| :--- | :--- | :--- |
| **External Voxel Swarm Mode** | `pal/vk_swarm.h`, `pal/malphas_abi.h`, `runtime/abi/host.mojo` | `MALPHAS_SWARM_MODE_EXTERNAL_VOXEL = 2u`, 32-byte POD `MalphasVoxelInstance32`, reached through `sim_configure_voxels` and `sim_write_voxels`. |
| **Visibility Buffer Resolve** | `shaders/swarm_sim.slang`, `shaders/scene_common.slang`, `shaders/visibility_resolve.slang` | Engine-owned shaders unpack voxel `color_argb` (sRGB -> linear) and `damage_u8` (`0..255`) whitening/fracture overlay when `VOXEL_FLAG` is set, feeding directly into Sirius GI with zero custom shaders required in Goetia. |
| **Unified Developer CLI** | `scripts/malphas_cli.py` (`malphas`) | `malphas doctor`, `malphas new --template voxel`, `malphas dev`, `malphas play`, and `malphas pack --profile release`. |

### Explicit Non-Duplication Rules

1. **No Engine Fork:** Goetia never copies files from `pal/`, `shaders/`, `runtime/`, `packages/`, or `deps/`.
2. **No Game Logic in Malphas:** Procedural terrain generation, `16x16x16` chunk rings, 6-neighbor surface bitsets, DDA raycasts, biome tables, and Goetia gameplay rules live strictly in this repository (`goetia`).
3. **Engine Changes Must Be Generic:** Any future upstream request to Malphas (such as raising `max_gpu_instances` above `65,536` or adding an optional GPU compute 6-neighbor culling pass) must remain game-agnostic and reusable by any external Malphas project.
