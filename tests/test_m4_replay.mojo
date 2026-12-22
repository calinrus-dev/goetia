"""Milestone M4 verification suite: deterministic .mlrp replay, mismatch detection & HUD."""

from std.collections import List
from sim_runtime.replay import (
    ReplayCheckpoint,
    ReplayHeader,
    ReplayStatus,
    ReplayTickEvent,
    replay_decode,
    replay_encode,
    replay_encoded_size,
    replay_verify_checkpoints,
)
from systems import (
    CAM_MODE_THIRD_PERSON,
    DEFAULT_WORLD_SEED,
    GoetiaSession,
    PlayerInput,
    input_to_replay_event,
    replay_event_to_input,
)


def _assert(cond: Bool, msg: String) raises:
    if not cond:
        raise Error("FAIL: " + msg)


def _build_scripted_input(t: Int) -> PlayerInput:
    var inp = PlayerInput.empty()
    if t < 45:
        inp.move_z = 1.0
    elif t < 90:
        inp.move_x = 1.0
        inp.sprint = True
    if t == 20:
        inp.jump_pressed = True
    if t == 50:
        inp.toggle_camera = True
    if t >= 100 and t < 115:
        inp.look_dy = -0.05
    if t == 120 or t == 125 or t == 130 or t == 135:
        inp.primary_mine = True
    if t == 150:
        inp.secondary_place = True
    return inp


def test_replay_roundtrip_and_hud() raises:
    comptime TICKS: Int = 180
    comptime CP_INTERVAL: Int = 30
    comptime CP_COUNT: Int = TICKS // CP_INTERVAL

    # Record run 1.
    var s1 = GoetiaSession(DEFAULT_WORLD_SEED, 3, 4, 3, 65536)
    s1.init_runtime()
    var init_hash = s1.combined_state_hash()

    var events = List[ReplayTickEvent](length=TICKS, fill=ReplayTickEvent.empty())
    var cps1 = List[ReplayCheckpoint](length=CP_COUNT, fill=ReplayCheckpoint.empty())
    var saw_cam_toggle = False
    for t in range(TICKS):
        var inp = _build_scripted_input(t)
        events[t] = input_to_replay_event(UInt32(t), inp)
        s1.step_fixed(inp)
        if s1.player.camera_mode == CAM_MODE_THIRD_PERSON:
            saw_cam_toggle = True
        if (t + 1) % CP_INTERVAL == 0:
            var idx = (t + 1) // CP_INTERVAL - 1
            cps1[idx] = ReplayCheckpoint(
                UInt32(t + 1),
                UInt32(s1.world.swarm.active_count),
                s1.combined_state_hash(),
                Float32(t + 1) * Float32(1.0 / 60.0),
                0,
            )
    var final_hash_1 = s1.combined_state_hash()
    _assert(saw_cam_toggle, "scripted replay must exercise camera toggle")
    _assert(s1.hud.active_surface_voxels > 0, "HUD snapshot must report active surface voxels")

    # Encode to canonical binary .mlrp buffer.
    var hdr = ReplayHeader.empty()
    hdr.seed = DEFAULT_WORLD_SEED
    hdr.tick_count = UInt32(TICKS)
    hdr.checkpoint_interval = UInt32(CP_INTERVAL)
    hdr.event_count = UInt32(TICKS)
    hdr.checkpoint_count = UInt32(CP_COUNT)
    hdr.initial_hash = init_hash
    hdr.final_hash = final_hash_1

    var need = replay_encoded_size(TICKS, CP_COUNT)
    var buf = List[UInt8](length=need, fill=0)
    var written = 0
    var enc_st = replay_encode(
        hdr,
        Pointer[ReplayTickEvent, ImmAnyOrigin](unsafe_from_address=Int(events.unsafe_ptr())),
        TICKS,
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps1.unsafe_ptr())),
        CP_COUNT,
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr())),
        len(buf),
        written,
    )
    _assert(enc_st == ReplayStatus.ok and written == need, "replay_encode failed")

    # Decode binary .mlrp buffer.
    var d_hdr = ReplayHeader.empty()
    var d_events = List[ReplayTickEvent](length=TICKS, fill=ReplayTickEvent.empty())
    var d_cps = List[ReplayCheckpoint](length=CP_COUNT, fill=ReplayCheckpoint.empty())
    var dec_st = replay_decode(
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr())),
        written,
        d_hdr,
        Pointer[ReplayTickEvent, MutUntrackedOrigin](unsafe_from_address=Int(d_events.unsafe_ptr())),
        TICKS,
        Pointer[ReplayCheckpoint, MutUntrackedOrigin](unsafe_from_address=Int(d_cps.unsafe_ptr())),
        CP_COUNT,
    )
    _assert(dec_st == ReplayStatus.ok and d_hdr.final_hash == final_hash_1, "replay_decode failed")

    # Replay run 2 from decoded events and verify bit-for-bit checkpoint parity.
    var s2 = GoetiaSession(d_hdr.seed, 3, 4, 3, 65536)
    s2.init_runtime()
    var cps2 = List[ReplayCheckpoint](length=CP_COUNT, fill=ReplayCheckpoint.empty())
    for t in range(TICKS):
        s2.step_fixed(replay_event_to_input(d_events[t]))
        if (t + 1) % CP_INTERVAL == 0:
            var idx = (t + 1) // CP_INTERVAL - 1
            cps2[idx] = ReplayCheckpoint(
                UInt32(t + 1),
                UInt32(s2.world.swarm.active_count),
                s2.combined_state_hash(),
                Float32(t + 1) * Float32(1.0 / 60.0),
                0,
            )
    var mismatch_tick: UInt32 = 0
    var ver_st = replay_verify_checkpoints(
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(d_cps.unsafe_ptr())),
        CP_COUNT,
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps2.unsafe_ptr())),
        CP_COUNT,
        mismatch_tick,
    )
    _assert(ver_st == ReplayStatus.ok, "replay checkpoints must match bit-for-bit")
    _assert(s2.combined_state_hash() == final_hash_1, "final combined state hash must match")

    # Negative test: mutate 1 input bit at tick 10 and confirm err_mismatch.
    var s3 = GoetiaSession(d_hdr.seed, 3, 4, 3, 65536)
    s3.init_runtime()
    var cps3 = List[ReplayCheckpoint](length=CP_COUNT, fill=ReplayCheckpoint.empty())
    for t in range(TICKS):
        var inp3 = replay_event_to_input(d_events[t])
        if t == 10:
            inp3.move_x = -1.0
        s3.step_fixed(inp3)
        if (t + 1) % CP_INTERVAL == 0:
            var idx = (t + 1) // CP_INTERVAL - 1
            cps3[idx] = ReplayCheckpoint(
                UInt32(t + 1),
                UInt32(s3.world.swarm.active_count),
                s3.combined_state_hash(),
                Float32(t + 1) * Float32(1.0 / 60.0),
                0,
            )
    var bad_tick: UInt32 = 0
    var neg_st = replay_verify_checkpoints(
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(d_cps.unsafe_ptr())),
        CP_COUNT,
        Pointer[ReplayCheckpoint, ImmAnyOrigin](unsafe_from_address=Int(cps3.unsafe_ptr())),
        CP_COUNT,
        bad_tick,
    )
    _assert(neg_st == ReplayStatus.err_mismatch and bad_tick == 30, "1-bit divergence must trigger err_mismatch")
    print(
        "PASS | .mlrp binary replay (180 ticks, bytes="
        + String(written)
        + ", mismatch_tick="
        + String(bad_tick)
        + ") & HUD snapshot"
    )


def main() raises:
    test_replay_roundtrip_and_hud()
    print("PASS GOETIA M4 | deterministic replay & HUD gates passed")
