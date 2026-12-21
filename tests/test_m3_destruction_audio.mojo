"""Milestone M3 verification suite: grayscale destruction, debris pool, and Phoenix modal audio."""

from std.collections import List
from math.vec import Vec3f
from phx_audio import AudioArena, ModalSynthSimd
from systems import (
    CHUNK_VOXELS,
    DEBRIS_TTL_TICKS,
    DEFAULT_WORLD_SEED,
    MAX_DEBRIS_BODIES,
    MODAL_MAT_METAL,
    MODAL_MAT_STONE,
    DestructionSystem,
    GoetiaWorld,
    VoxelRayHit,
    voxel_index,
    world_to_chunk_coord,
    world_to_local_coord,
)


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def _eval_modal_rms(mut synth: ModalSynthSimd, mat: Int32, vel: Float32, pitch: Float32, mut pcm: List[Float32]) -> Float32:
    synth.load_material_preset(mat)
    synth.strike(Float64(vel), 0.31, Float64(pitch))
    synth.process_mono(Int(pcm.unsafe_ptr()), len(pcm))
    var energy: Float32 = 0.0
    var peak: Float32 = 0.0
    for i in range(len(pcm)):
        var s = pcm[i]
        var a = s if s >= Float32(0.0) else -s
        if a > peak:
            peak = a
        energy += s * s
    return peak + energy * Float32(0.001)


def test_bedrock_and_progressive_shatter() raises:
    var w = GoetiaWorld(DEFAULT_WORLD_SEED, 3, 4, 3, 65536, 16)
    for _ in range(4):
        _ = w.stream_step(0.0, 24.0, 0.0)

    var dest = DestructionSystem()
    dest.init_physics()

    # 1. Bedrock deflection at wy == 0.
    var bedrock_hit = VoxelRayHit(True, 0, 0, 0, 0, 1, 0, 2.0)
    var b_res = dest.apply_mining_strike(w.pool, w.swarm, bedrock_hit, Float32(80.0), 1)
    _assert(b_res.hit and b_res.bedrock_deflected and not b_res.shattered, "bedrock must deflect")
    _assert(dest.audio_queue.count == 1 and dest.audio_queue.items[0].is_bedrock, "must queue bedrock clang")
    _assert(dest.audio_queue.items[0].material == MODAL_MAT_METAL, "bedrock clang uses metal preset")

    # 2. Place a test stone block at (4, 52, 4) with hardness = 200 and strike to shatter.
    dest.audio_queue.clear()
    _ = w.pool.set_voxel_world(4, 52, 4, 0x10787E84, 200)
    _ = w.swarm.sync_voxel_placed(w.pool, 4, 52, 4)
    var hit = VoxelRayHit(True, 4, 52, 4, 0, 1, 0, 2.0)

    var r1 = dest.apply_mining_strike(w.pool, w.swarm, hit, Float32(25.0), 2)
    _assert(r1.hit and not r1.shattered and r1.new_mask > 200 and r1.new_mask < 255, "first strike must damage")
    _assert(r1.swarm_writes == 1, "damage strike must emit 1 Swarm write")
    _assert(dest.audio_queue.items[0].material == MODAL_MAT_STONE, "stone block must use stone preset")

    var r2 = dest.apply_mining_strike(w.pool, w.swarm, hit, Float32(120.0), 3)
    _assert(r2.shattered and r2.new_mask == 255, "second strike must shatter at 255")
    _assert(r2.swarm_writes >= 1 and r2.swarm_writes <= 7, "shatter must emit 1..7 Swarm writes")
    _assert(r2.debris_spawned == 6 and dest.active_debris == 6, "shatter must spawn 6 debris bodies")
    _assert(dest.total_shattered == 1, "total_shattered must increment")

    # Step debris physics through full TTL and confirm clean expiry.
    for _ in range(Int(DEBRIS_TTL_TICKS) + 2):
        dest.step_debris(Float32(1.0 / 60.0))
    _assert(dest.active_debris == 0, "all debris must expire after DEBRIS_TTL_TICKS")
    print("PASS | bedrock clang, progressive damage (1 write), shatter (6 debris) & TTL expiry")


def test_bounded_debris_ring() raises:
    var w = GoetiaWorld(DEFAULT_WORLD_SEED, 2, 4, 2, 32768, 16)
    for _ in range(2):
        _ = w.stream_step(0.0, 24.0, 0.0)
    var dest = DestructionSystem()
    dest.init_physics()

    for i in range(50):
        var wx = Int32(i % 16)
        var wz = Int32((i // 16) + 2)
        var wy: Int32 = 55
        _ = w.pool.set_voxel_world(wx, wy, wz, 0x10787E84, 240)
        _ = w.swarm.sync_voxel_placed(w.pool, wx, wy, wz)
        var res = dest.apply_mining_strike(
            w.pool, w.swarm, VoxelRayHit(True, wx, wy, wz, 0, 1, 0, 2.0), Float32(120.0), UInt64(i)
        )
        _assert(res.shattered, "expected test block shatter")
        _assert(dest.active_debris <= MAX_DEBRIS_BODIES, "debris pool must stay bounded <= 256")
    _assert(dest.active_debris == MAX_DEBRIS_BODIES, "expected ring saturated at 256 active debris")
    print("PASS | bounded debris ring saturation (50 shatters -> active=" + String(dest.active_debris) + ")")


def test_phoenix_modal_audio_synth() raises:
    # Real zero-heap Phoenix phx_audio synthesis driven by Goetia ModalImpactEvents.
    var arena_mem = List[UInt8](length=65536, fill=0)
    var arena = AudioArena(Int(arena_mem.unsafe_ptr()), len(arena_mem))
    var synth = ModalSynthSimd()
    _assert(synth.init_in_arena(arena, 48000, 16, MODAL_MAT_STONE) == 0, "ModalSynthSimd init failed")

    var pcm = List[Float32](length=256, fill=0.0)
    var e_bedrock = _eval_modal_rms(synth, MODAL_MAT_METAL, 0.9, 1.45, pcm)
    var e_stone = _eval_modal_rms(synth, MODAL_MAT_STONE, 0.5, 1.05, pcm)
    var e_shatter = _eval_modal_rms(synth, MODAL_MAT_STONE, 0.95, 0.72, pcm)
    _assert(e_bedrock > Float32(1.0e-4), "bedrock modal synth output must be audible")
    _assert(e_stone > Float32(1.0e-4), "stone modal synth output must be audible")
    _assert(e_shatter > Float32(1.0e-4), "shatter modal synth output must be audible")
    print("PASS | Phoenix ModalSynthSimd zero-heap synthesis (bedrock/stone/shatter audible)")


def main() raises:
    test_bedrock_and_progressive_shatter()
    test_bounded_debris_ring()
    test_phoenix_modal_audio_synth()
    print("PASS GOETIA M3 | all 3 destruction & modal audio gates passed")
