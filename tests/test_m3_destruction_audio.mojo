"""Milestone M3 verification suite: grayscale destruction and Phoenix modal audio. test_live_session has the debris."""

from std.collections import List
from phx_audio import AudioArena, ModalSynthSimd
from systems import (
    DEFAULT_WORLD_SEED,
    MODAL_MAT_METAL,
    MODAL_MAT_STONE,
    DestructionSystem,
    GoetiaWorld,
    VoxelRayHit,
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

    # 1. Bedrock deflection at wy == 0.
    var bedrock_hit = VoxelRayHit(True, 0, 0, 0, 0, 1, 0, 2.0)
    var b_res = dest.apply_mining_strike(w.pool, w.swarm, bedrock_hit, Float32(80.0))
    _assert(b_res.hit and b_res.bedrock_deflected and not b_res.shattered, "bedrock must deflect")
    _assert(dest.audio_queue.count == 1 and dest.audio_queue.items[0].is_bedrock, "must queue bedrock clang")
    _assert(dest.audio_queue.items[0].material == MODAL_MAT_METAL, "bedrock clang uses metal preset")

    # 2. Place a test stone block at (4, 52, 4) with hardness = 200 and strike to shatter.
    dest.audio_queue.clear()
    _ = w.pool.set_voxel_world(4, 52, 4, 0x10787E84, 200)
    _ = w.swarm.sync_voxel_placed(w.pool, 4, 52, 4)
    var hit = VoxelRayHit(True, 4, 52, 4, 0, 1, 0, 2.0)

    var r1 = dest.apply_mining_strike(w.pool, w.swarm, hit, Float32(25.0))
    _assert(r1.hit and not r1.shattered and r1.new_mask > 200 and r1.new_mask < 255, "first strike must damage")
    _assert(r1.swarm_writes == 1, "damage strike must emit 1 Swarm write")
    _assert(dest.audio_queue.items[0].material == MODAL_MAT_STONE, "stone block must use stone preset")

    var r2 = dest.apply_mining_strike(w.pool, w.swarm, hit, Float32(120.0))
    _assert(r2.shattered and r2.new_mask == 255, "second strike must shatter at 255")
    _assert(r2.swarm_writes >= 1 and r2.swarm_writes <= 7, "shatter must emit 1..7 Swarm writes")
    _assert(r2.argb == 0x10787E84, "a shatter must report the color of the broken voxel")
    _assert(dest.total_shattered == 1, "total_shattered must increment")
    print("PASS | bedrock clang, progressive damage (1 write) & shatter")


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
    test_phoenix_modal_audio_synth()
    print("PASS GOETIA M3 | both destruction & modal audio gates passed")
