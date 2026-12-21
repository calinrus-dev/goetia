"""Zero-heap modal impact event bridge matching Phoenix phx_audio presets."""

from std.collections import List
from math.vec import Vec3f

# Exact material preset IDs matching deps/phoenix/src/phx_audio/physics_synth.mojo.
comptime MODAL_MAT_METAL: Int32 = 0
comptime MODAL_MAT_STONE: Int32 = 1
comptime MODAL_MAT_WOOD: Int32 = 2
comptime MODAL_MAT_GLASS: Int32 = 3
comptime MODAL_QUEUE_CAP: Int = 32


@always_inline
def material_from_argb(argb: UInt32) -> Int32:
    """Maps voxel high nibble (A[31:28]) to a Phoenix ModalSynthSimd material ID."""
    var cls = (argb >> 28) & 0xF
    if cls == 2:
        return MODAL_MAT_WOOD
    if cls == 3:
        return MODAL_MAT_METAL
    if cls == 4:
        return MODAL_MAT_GLASS
    return MODAL_MAT_STONE


@fieldwise_init
struct ModalImpactEvent(Copyable, Movable, TrivialRegisterPassable):
    """Hardness-scaled procedural impact event consumed by Phoenix ModalSynthSimd."""

    var material: Int32
    var pitch_scale: Float32
    var velocity: Float32
    var hit_pos: Float32
    var brightness: Float32
    var is_shatter: Bool
    var is_bedrock: Bool
    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(MODAL_MAT_STONE, 1.0, 0.0, 0.31, 0.5, False, False, 0.0, 0.0, 0.0)


def make_strike_impact(
    argb: UInt32,
    hardness_mask: UInt8,
    base_hardness: UInt8,
    energy: Float32,
    pos: Vec3f,
) -> ModalImpactEvent:
    """Synthesizes acoustic resonance parameters from voxel material and grayscale damage mask."""
    var vel = energy / Float32(60.0)
    if vel < Float32(0.15):
        vel = Float32(0.15)
    elif vel > Float32(1.0):
        vel = Float32(1.0)

    if hardness_mask == 0:
        return ModalImpactEvent(
            MODAL_MAT_METAL, 1.45, vel, 0.27, 0.95, False, True, pos.x, pos.y, pos.z
        )

    var mat = material_from_argb(argb)
    var base_f = Float32(base_hardness) / Float32(255.0)
    var denom = Float32(255 - Int(base_hardness))
    if denom < Float32(1.0):
        denom = Float32(1.0)
    var damage_t = (Float32(hardness_mask) - Float32(base_hardness)) / denom
    if damage_t < Float32(0.0):
        damage_t = Float32(0.0)
    elif damage_t > Float32(1.0):
        damage_t = Float32(1.0)

    var is_shatter = hardness_mask == 255
    # Dense low-base materials ring higher; accumulating cracks detune pitch downward.
    var pitch = Float32(1.25) - Float32(0.35) * base_f - Float32(0.28) * damage_t
    if is_shatter:
        vel = Float32(0.95)
        pitch *= Float32(0.85)
    var bright = Float32(1.0) - Float32(hardness_mask) / Float32(255.0)
    if bright < Float32(0.2):
        bright = Float32(0.2)
    return ModalImpactEvent(
        mat, pitch, vel, 0.31, bright, is_shatter, False, pos.x, pos.y, pos.z
    )


struct ModalEventQueue(Copyable, Movable):
    """Fixed-capacity per-tick impact event queue (zero heap allocations)."""

    var items: List[ModalImpactEvent]
    var count: Int

    def __init__(out self):
        self.items = List[ModalImpactEvent](length=MODAL_QUEUE_CAP, fill=ModalImpactEvent.empty())
        self.count = 0

    @always_inline
    def clear(mut self):
        self.count = 0

    def push(mut self, ev: ModalImpactEvent):
        if self.count < MODAL_QUEUE_CAP:
            self.items[self.count] = ev
            self.count += 1
