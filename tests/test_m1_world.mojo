"""Milestone M1 verification suite for Goetia freestanding voxel systems."""

from std.benchmark import keep
from std.collections import List
from std.ffi import external_call
from std.memory import OpaquePointer
from abi.host import (
    SWARM_MODE_EXTERNAL_VOXEL, VOXEL_FLAG_HIDDEN, GpuTelemetry, SwarmTable, VoxelInstance32,
)
from ecs import World
from scene.scene_runtime import scene_world_init
from sim_runtime import sim_bind_host_swarm_resource, sim_world_destroy
from systems import (
    CHUNK_VOXELS,
    DEFAULT_WORLD_SEED,
    SWARM_SLOT_NONE,
    VOXEL_FLAG_VISIBLE,
    GoetiaWorld,
    hidden_voxel,
    sample_biome,
    sample_surface_height,
    sample_voxel,
    verify_chunk_layouts,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)
from systems.voxel_swarm import MAX_DIRTY_SPANS


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def test_layouts() raises:
    verify_chunk_layouts()
    print("PASS | layouts (ChunkHeader64=64B)")


def test_world_gen_determinism_and_strata() raises:
    var w1 = GoetiaWorld(DEFAULT_WORLD_SEED, 2, 4, 2, 32768, 16)
    var w2 = GoetiaWorld(DEFAULT_WORLD_SEED, 2, 4, 2, 32768, 16)
    var w3 = GoetiaWorld(DEFAULT_WORLD_SEED ^ 0x12345678, 2, 4, 2, 32768, 16)
    _ = w1.stream_step(0.0, 24.0, 0.0)
    _ = w2.stream_step(0.0, 24.0, 0.0)
    _ = w3.stream_step(0.0, 24.0, 0.0)

    var h1 = w1.world_state_hash()
    var h2 = w2.world_state_hash()
    var h3 = w3.world_state_hash()
    _assert(h1 == h2, "world_state_hash must match bit-for-bit for same seed")
    _assert(h1 != h3, "world_state_hash must differ across different seeds")

    # Verify depth-stratified hardness curve.
    for wx in range(-8, 9, 4):
        for wz in range(-8, 9, 4):
            var biome = sample_biome(DEFAULT_WORLD_SEED, Int32(wx), Int32(wz))
            var surf = sample_surface_height(DEFAULT_WORLD_SEED, Int32(wx), Int32(wz))
            _assert(surf >= 16 and surf <= 48, "surface height out of [16, 48]")
            var bedrock = sample_voxel(DEFAULT_WORLD_SEED, Int32(wx), 0, Int32(wz), surf, biome)
            _assert(bedrock[0] != 0 and bedrock[1] == 0, "wy==0 must be indestructible bedrock")
            var top = sample_voxel(DEFAULT_WORLD_SEED, Int32(wx), surf - 1, Int32(wz), surf, biome)
            if top[0] != 0:
                _assert(top[1] >= 196 and top[1] <= 232, "topsoil hardness must be in [196, 232]")
            var air = sample_voxel(DEFAULT_WORLD_SEED, Int32(wx), surf, Int32(wz), surf, biome)
            _assert(air[0] == 0 and air[1] == 255, "wy>=surface_h must be air")

    print("PASS | world_gen determinism & strata (hash match, bedrock=0, topsoil=196..232)")


def test_world_gen_ranges_and_seed_width() raises:
    var biome_counts = List[Int](length=4, fill=0)
    var changed = 0
    for wx in range(-512, 512, 32):
        for wz in range(-512, 512, 32):
            var x = Int32(wx)
            var z = Int32(wz)
            var biome = sample_biome(DEFAULT_WORLD_SEED, x, z)
            _assert(biome <= 3, "biome id out of [0, 3]")
            biome_counts[Int(biome)] += 1
            var surf = sample_surface_height(DEFAULT_WORLD_SEED, x, z)
            _assert(surf >= 16 and surf <= 48, "surface height out of [16, 48]")
            # procgen takes 32-bit seeds, so the upper half of the world seed must still count.
            if surf != sample_surface_height(DEFAULT_WORLD_SEED ^ (UInt64(1) << 32), x, z):
                changed += 1
    for biome in range(4):
        _assert(biome_counts[biome] > 0, "every biome must appear within 512 m of the origin")
    _assert(changed > 512, "upper half of the world seed must change the terrain")

    var caves = 0
    for wx in range(-32, 32, 2):
        for wz in range(-32, 32, 2):
            var x = Int32(wx)
            var z = Int32(wz)
            var biome = sample_biome(DEFAULT_WORLD_SEED, x, z)
            var surf = sample_surface_height(DEFAULT_WORLD_SEED, x, z)
            _assert(sample_voxel(DEFAULT_WORLD_SEED, x, 1, z, surf, biome)[0] != 0, "caves must stay above wy == 1")
            for wy in range(2, Int(surf)):
                if sample_voxel(DEFAULT_WORLD_SEED, x, Int32(wy), z, surf, biome)[0] == 0:
                    caves += 1
    _assert(caves > 0, "expected carved caves below the surface")
    print("PASS | world_gen ranges, biomes, caves & 64-bit seed (cave cells=" + String(caves) + ")")


def test_surface_culling_and_streaming() raises:
    var w = GoetiaWorld(DEFAULT_WORLD_SEED, 3, 4, 3, 65536, 4)
    var total_built = 0
    for _ in range(10):
        total_built += w.stream_step(8.0, 24.0, 8.0)
        _assert(
            w.swarm.active_count + w.swarm.free_top == w.swarm.capacity,
            "free-list conservation violated during streaming",
        )
    _assert(total_built == 36, "expected all 36 chunks in 3x4x3 ring to stream")
    _assert(w.swarm.active_count > 0, "expected exposed surface voxels > 0")

    var total_solid = 0
    for slot in range(w.pool.capacity):
        _assert(w.pool.is_slot_resident(slot), "expected every slot resident")
        total_solid += Int(w.pool.headers[slot].solid_count)
    _assert(w.swarm.active_count < total_solid, "surface culling must reject interior voxels")

    var ratio = Float32(w.swarm.active_count) / Float32(total_solid)
    _assert(ratio <= Float32(0.30), "exposed surface ratio should be <= 30% (>= 70% culled)")
    print(
        "PASS | streaming & 6-neighbor culling (chunks=36, solid="
        + String(total_solid)
        + ", exposed="
        + String(w.swarm.active_count)
        + ")"
    )


def test_o1_break_damage_and_place() raises:
    var w = GoetiaWorld(DEFAULT_WORLD_SEED, 3, 4, 3, 65536, 12)
    for _ in range(4):
        _ = w.stream_step(8.0, 24.0, 8.0)

    # Pick an exposed topsoil voxel at wy = surf - 1 whose bottom neighbor is solid.
    var wx: Int32 = 8
    var wz: Int32 = 8
    var surf = sample_surface_height(DEFAULT_WORLD_SEED, wx, wz)
    var wy = surf - 1
    var cslot = w.pool.find_resident_slot(
        world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
    )
    _assert(cslot >= 0, "target chunk must be resident")
    # Ensure we have a solid block above bedrock with at least 1 solid neighbor below.
    while wy >= 4:
        var idx_try = voxel_index(world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz))
        if (
            w.pool.is_solid_local(cslot, idx_try)
            and w.pool.is_surface_local(cslot, idx_try)
            and w.pool.is_solid_world(wx, wy - 1, wz)
        ):
            break
        wy -= 1
    _assert(wy >= 4, "failed to locate exposed surface voxel")
    cslot = w.pool.find_resident_slot(
        world_to_chunk_coord(wx), world_to_chunk_coord(wy), world_to_chunk_coord(wz)
    )
    var idx = voxel_index(world_to_local_coord(wx), world_to_local_coord(wy), world_to_local_coord(wz))
    var voff = cslot * CHUNK_VOXELS + idx
    var orig_argb = w.pool.color_argb[voff]
    var orig_hard = w.pool.hardness_mask[voff]
    var orig_slot = w.pool.swarm_slot_map[voff]
    _assert(orig_slot != SWARM_SLOT_NONE, "target voxel must hold a Swarm slot")

    # 1. Damage in place -> exactly 1 dirty write.
    _ = w.swarm.flush_dirty_range()
    var new_hard = w.pool.damage_voxel_world(wx, wy, wz, Float32(10.0))
    _assert(new_hard > orig_hard, "damage must increase hardness_mask toward 255")
    var dmg_writes = w.swarm.sync_voxel_damaged(w.pool, wx, wy, wz)
    _assert(dmg_writes == 1, "damage sync must emit exactly 1 write")
    var inst_after_dmg = w.swarm.instances[Int(orig_slot)]
    _assert((inst_after_dmg.damage_u8_packed & 0xFF) == UInt32(new_hard), "packed damage mismatch")

    # 2. Break -> <= 7 writes, cell cleared, neighbor below exposed & visible, zero leaks.
    # (LIFO free-list may immediately reuse orig_slot for the revealed neighbor.)
    _ = w.swarm.flush_dirty_range()
    var cleared = w.pool.clear_voxel_world(wx, wy, wz)
    _assert(cleared, "destructible voxel must clear")
    var brk_writes = w.swarm.sync_voxel_broken(w.pool, wx, wy, wz)
    _assert(brk_writes >= 1 and brk_writes <= 7, "break must emit 1..7 Swarm writes")
    _assert(not w.pool.is_solid_local(cslot, idx), "broken voxel must not remain solid")
    _assert(not w.pool.is_surface_local(cslot, idx), "broken voxel must not remain exposed")
    _assert(w.pool.swarm_slot_map[voff] == SWARM_SLOT_NONE, "broken voxel must release slot mapping")
    var bslot = w.pool.find_resident_slot(
        world_to_chunk_coord(wx), world_to_chunk_coord(wy - 1), world_to_chunk_coord(wz)
    )
    var bidx = voxel_index(
        world_to_local_coord(wx), world_to_local_coord(wy - 1), world_to_local_coord(wz)
    )
    var below_s = w.pool.swarm_slot_map[bslot * CHUNK_VOXELS + bidx]
    _assert(
        w.pool.is_surface_local(bslot, bidx) and below_s != SWARM_SLOT_NONE,
        "neighbor below broken voxel must be exposed with a valid Swarm slot",
    )
    var below_inst = w.swarm.instances[Int(below_s)]
    _assert(
        below_inst.scale == Float32(1.0) and below_inst.flags == VOXEL_FLAG_VISIBLE,
        "revealed neighbor instance must be visible",
    )
    _assert(
        w.swarm.active_count + w.swarm.free_top == w.swarm.capacity,
        "free-list conservation violated after break",
    )

    # 2b. Isolated air block break -> zero neighbors revealed, slot must hold hidden tombstone.
    var iso_y = surf + 2
    _assert(w.pool.set_voxel_world(wx, iso_y, wz, orig_argb, orig_hard), "isolated placement must succeed")
    _assert(w.swarm.sync_voxel_placed(w.pool, wx, iso_y, wz) == 1, "isolated place must emit 1 write")
    var islot_chunk = w.pool.find_resident_slot(
        world_to_chunk_coord(wx), world_to_chunk_coord(iso_y), world_to_chunk_coord(wz)
    )
    var iidx = voxel_index(
        world_to_local_coord(wx), world_to_local_coord(iso_y), world_to_local_coord(wz)
    )
    var iso_slot = w.pool.swarm_slot_map[islot_chunk * CHUNK_VOXELS + iidx]
    _assert(iso_slot != SWARM_SLOT_NONE, "isolated block must hold a Swarm slot")
    _assert(w.pool.clear_voxel_world(wx, iso_y, wz), "isolated block must clear")
    _assert(w.swarm.sync_voxel_broken(w.pool, wx, iso_y, wz) == 1, "isolated break must emit 1 write")
    var tombstone = w.swarm.instances[Int(iso_slot)]
    _assert(
        tombstone.scale == Float32(0.0) and tombstone.flags == VOXEL_FLAG_HIDDEN,
        "broken isolated slot must be hidden tombstone",
    )
    _assert(
        w.swarm.active_count + w.swarm.free_top == w.swarm.capacity,
        "free-list conservation violated after isolated break",
    )

    # 3. Place back -> <= 7 writes, solid & exposed again, zero leaks.
    _ = w.swarm.flush_dirty_range()
    var placed = w.pool.set_voxel_world(wx, wy, wz, orig_argb, orig_hard)
    _assert(placed, "voxel placement must succeed")
    var plc_writes = w.swarm.sync_voxel_placed(w.pool, wx, wy, wz)
    _assert(plc_writes >= 1 and plc_writes <= 7, "place must emit 1..7 Swarm writes")
    _assert(w.pool.is_solid_local(cslot, idx) and w.pool.is_surface_local(cslot, idx), "placed voxel must be solid & exposed")
    _assert(
        w.swarm.active_count + w.swarm.free_top == w.swarm.capacity,
        "free-list conservation violated after place",
    )

    # 4. Bedrock guard at wy == 0.
    _assert(w.pool.damage_voxel_world(wx, 0, wz, Float32(100.0)) == 0, "bedrock must resist damage")
    _assert(not w.pool.clear_voxel_world(wx, 0, wz), "bedrock must resist clear")
    print(
        "PASS | O(1) damage/break/place & bedrock guard (dmg="
        + String(dmg_writes)
        + ", brk="
        + String(brk_writes)
        + ", plc="
        + String(plc_writes)
        + ")"
    )


def test_streaming_eviction_zero_leaks() raises:
    var w = GoetiaWorld(DEFAULT_WORLD_SEED, 3, 4, 3, 65536, 4)
    for _ in range(10):
        _ = w.stream_step(0.0, 24.0, 0.0)
    var initial_gen = w.chunks_generated
    # Move camera +48m (+3 chunks) in X and Z so entire ring cycles.
    for _ in range(20):
        _ = w.stream_step(48.0, 24.0, 48.0)
        _assert(
            w.swarm.active_count + w.swarm.free_top == w.swarm.capacity,
            "free-list leak detected during eviction streaming",
        )
    _assert(w.chunks_evicted > 0, "expected chunks evicted when camera shifts")
    _assert(w.chunks_generated > initial_gen, "expected new chunks generated after camera shift")
    print(
        "PASS | streaming eviction zero leaks (gen="
        + String(w.chunks_generated)
        + ", evicted="
        + String(w.chunks_evicted)
        + ", active="
        + String(w.swarm.active_count)
        + ")"
    )


@fieldwise_init
struct MockSwarmHost(TrivialRegisterPassable):
    var cfg_calls: UInt32
    var cfg_count: UInt32
    var cfg_mode: UInt32
    var write_calls: UInt32
    var prev_first: UInt32
    var prev_count: UInt32
    var last_first: UInt32
    var last_count: UInt32
    var mirror_addr: Int


def _mock_cfg(ctx: OpaquePointer[MutUntrackedOrigin], count: UInt32, mode: UInt32) abi("C") -> Int32:
    var h = Pointer[MockSwarmHost, MutUntrackedOrigin](unsafe_from_address=Int(ctx))
    h[].cfg_calls += 1
    h[].cfg_count = count
    h[].cfg_mode = mode
    return 0


def _mock_write(
    ctx: OpaquePointer[MutUntrackedOrigin],
    first_slot: UInt32,
    voxels_ptr: OpaquePointer[ImmAnyOrigin],
    count: UInt32,
) abi("C") -> Int32:
    var h = Pointer[MockSwarmHost, MutUntrackedOrigin](unsafe_from_address=Int(ctx))
    h[].write_calls += 1
    h[].prev_first = h[].last_first
    h[].prev_count = h[].last_count
    h[].last_first = first_slot
    h[].last_count = count
    var src = Pointer[VoxelInstance32, ImmAnyOrigin](unsafe_from_address=Int(voxels_ptr))
    var dst = Pointer[VoxelInstance32, MutUntrackedOrigin](unsafe_from_address=h[].mirror_addr)
    for i in range(Int(count)):
        dst[unsafe_offset=Int(first_slot) + i] = src[unsafe_offset=i]
    return 0


def _marked_voxel(slot: Int) -> VoxelInstance32:
    return VoxelInstance32(Float32(slot), 0.0, 0.0, 1.0, 0xFF112233, 64, 0, VOXEL_FLAG_VISIBLE)


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def test_host_swarm_sync() raises:
    var w = GoetiaWorld(DEFAULT_WORLD_SEED, 2, 4, 2, 1024, 16)
    _ = w.stream_step(0.0, 24.0, 0.0)
    var ecs = World.empty()
    _assert(scene_world_init(ecs, _alloc, 1, 256, _free) == 0, "ECS world init failed")
    _assert(not w.swarm.configure_host(ecs), "a host without a GPU has no voxels to configure")
    _assert(w.swarm.sync_to_host(ecs) == 0, "sync without configured voxels must be a no-op")

    var mirror = List[VoxelInstance32](length=1024, fill=hidden_voxel())
    var mirror_addr = Int(mirror.unsafe_ptr())
    var host_buf = List[MockSwarmHost](length=1, fill=MockSwarmHost(0, 0, 0, 0, 0, 0, 0, 0, mirror_addr))
    var tbl_buf = List[SwarmTable](
        length=1,
        fill=SwarmTable(
            OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(host_buf.unsafe_ptr())),
            _mock_cfg,
            _mock_write,
            1048576,
            0,
        ),
    )
    var tbl_addr = UInt64(Int(tbl_buf.unsafe_ptr()))
    var host_addr = Int(host_buf.unsafe_ptr())
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = tbl_addr
    sim_bind_host_swarm_resource(ecs, UInt64(Int(Pointer(to=gpu))))
    keep(gpu)
    # The terrain fills all 1024 slots, which are one dirty span.
    _assert(w.swarm.configure_host(ecs), "configure failed")
    _assert(w.swarm.sync_to_host(ecs) == 1024, "initial host sync failed")
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    var h0 = Pointer[MockSwarmHost, ImmAnyOrigin](unsafe_from_address=host_addr)[]
    _assert(h0.cfg_calls == 1 and h0.cfg_count == 1024 and h0.cfg_mode == SWARM_MODE_EXTERNAL_VOXEL, "cfg mismatch")
    _assert(h0.write_calls == 1 and h0.last_first == 0 and h0.last_count == 1024, "init upload mismatch")
    # Static frame emits zero host writes
    _assert(w.swarm.sync_to_host(ecs) == 0, "static host sync must skip write")
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    var h1 = Pointer[MockSwarmHost, ImmAnyOrigin](unsafe_from_address=host_addr)[]
    _assert(h1.write_calls == 1, "static frame emitted unexpected write")
    # Single slot write emits exact 1-slot dirty span
    w.swarm.write_slot(7, VoxelInstance32(1.0, 2.0, 3.0, 1.0, 0xFF112233, 64, 0, VOXEL_FLAG_VISIBLE))
    _assert(w.swarm.sync_to_host(ecs) == 1, "dirty host sync span mismatch")
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    var h2 = Pointer[MockSwarmHost, ImmAnyOrigin](unsafe_from_address=host_addr)[]
    _assert(h2.write_calls == 2 and h2.last_first == 7 and h2.last_count == 1, "sub-range span mismatch")

    # Edits at opposite ends of the pool stay two 1-slot writes.
    w.swarm.write_slot(1000, _marked_voxel(1000))
    w.swarm.write_slot(10, _marked_voxel(10))
    _assert(w.swarm.sync_to_host(ecs) == 2, "two distant edits must send 2 slots")
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    var h3 = Pointer[MockSwarmHost, ImmAnyOrigin](unsafe_from_address=host_addr)[]
    _assert(h3.write_calls == 4, "two distant edits must emit 2 writes")
    _assert(h3.prev_first == 10 and h3.prev_count == 1, "first distant span mismatch")
    _assert(h3.last_first == 1000 and h3.last_count == 1, "second distant span mismatch")

    # A slot that closes the gap between two spans joins them.
    w.swarm.write_slot(20, _marked_voxel(20))
    w.swarm.write_slot(22, _marked_voxel(22))
    w.swarm.write_slot(21, _marked_voxel(21))
    _assert(w.swarm.sync_to_host(ecs) == 3, "adjacent edits must send 3 slots")
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    var h4 = Pointer[MockSwarmHost, ImmAnyOrigin](unsafe_from_address=host_addr)[]
    _assert(h4.write_calls == 5 and h4.last_first == 20 and h4.last_count == 3, "adjacent span mismatch")

    # 40 disjoint edits in shuffled order exceed the span limit, and none may be lost.
    for i in range(40):
        var slot = ((i * 17) % 40) * 25 + 3
        w.swarm.write_slot(UInt32(slot), _marked_voxel(slot))
        _assert(w.swarm.span_count <= MAX_DIRTY_SPANS, "dirty spans must stop at MAX_DIRTY_SPANS")
    var sent = w.swarm.sync_to_host(ecs)
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    keep(mirror.unsafe_ptr())
    var h5 = Pointer[MockSwarmHost, ImmAnyOrigin](unsafe_from_address=host_addr)[]
    _assert(Int(h5.write_calls - h4.write_calls) == MAX_DIRTY_SPANS, "overflow must emit 32 writes")
    _assert(sent == 40 + 8 * 24, "overflow must add only the 8 closest gaps")
    var seen = Pointer[VoxelInstance32, ImmAnyOrigin](unsafe_from_address=mirror_addr)
    for i in range(40):
        var slot = i * 25 + 3
        _assert(seen[unsafe_offset=slot].pos_x == Float32(slot), "overflow lost an edited slot")
    keep(mirror.unsafe_ptr())
    _assert(w.swarm.sync_to_host(ecs) == 0, "sync must clear every span")
    keep(tbl_buf.unsafe_ptr())
    keep(host_buf.unsafe_ptr())
    sim_world_destroy(ecs, _free)
    print("PASS | host voxel sync (full upload, static skip, 2 distant spans, 40 edits in 32 spans)")


def main() raises:
    test_layouts()
    test_world_gen_determinism_and_strata()
    test_world_gen_ranges_and_seed_width()
    test_surface_culling_and_streaming()
    test_o1_break_damage_and_place()
    test_streaming_eviction_zero_leaks()
    test_host_swarm_sync()
    print("PASS GOETIA M1 | all 7 freestanding voxel gates passed")
