"""Deterministic FNV-64 procedural world generation (heightmap, caves, strata, biomes)."""

from sim_runtime.replay import REPLAY_FNV64_OFFSET, REPLAY_FNV64_PRIME, replay_fnv64_mix_u32

comptime BIOME_OBSIDIAN_CRAGS: UInt8 = 0
comptime BIOME_VERDANT_HIGHLAND: UInt8 = 1
comptime BIOME_OCHRE_BADLANDS: UInt8 = 2
comptime BIOME_CRYSTALLINE_CAVERN: UInt8 = 3

comptime WORLD_MIN_HEIGHT: Int32 = 16
comptime WORLD_MAX_HEIGHT: Int32 = 48

comptime VOXEL_AIR_ARGB: UInt32 = 0
comptime VOXEL_BEDROCK_ARGB: UInt32 = 0x1014161A
comptime VOXEL_HARDNESS_BEDROCK: UInt8 = 0
comptime VOXEL_HARDNESS_SHATTERED: UInt8 = 255

# Biome palettes from docs/ARCHITECTURE.md (0xAARRGGBB: A = material class + flags).
comptime PAL_OBSIDIAN_PRIMARY: UInt32 = 0x1032353D
comptime PAL_OBSIDIAN_SUB: UInt32 = 0x101E2026
comptime PAL_OBSIDIAN_ACCENT: UInt32 = 0x30C86428

comptime PAL_VERDANT_PRIMARY: UInt32 = 0x204B7A3B
comptime PAL_VERDANT_SUB: UInt32 = 0x206E5338
comptime PAL_VERDANT_ACCENT: UInt32 = 0x10787E84

comptime PAL_OCHRE_PRIMARY: UInt32 = 0x10B66A3E
comptime PAL_OCHRE_SUB: UInt32 = 0x108C4D32
comptime PAL_OCHRE_ACCENT: UInt32 = 0x40D9C89E

comptime PAL_CRYSTAL_PRIMARY: UInt32 = 0x40548FA8
comptime PAL_CRYSTAL_SUB: UInt32 = 0x102E3947
comptime PAL_CRYSTAL_ACCENT: UInt32 = 0x30B8C4D0


@always_inline
def _floor_i32(x: Float32) -> Int32:
    var i = Int32(x)
    return i - 1 if Float32(i) > x else i


@always_inline
def _smoothstep(t: Float32) -> Float32:
    return t * t * (Float32(3.0) - Float32(2.0) * t)


@always_inline
def _lerp(a: Float32, b: Float32, t: Float32) -> Float32:
    return a + (b - a) * t


@always_inline
def _abs_f32(x: Float32) -> Float32:
    return -x if x < Float32(0.0) else x


@always_inline
def fnv64_mix_i32(h: UInt64, v: Int32) -> UInt64:
    """Mixes a signed 32-bit coordinate into an FNV-1a 64-bit hash."""
    return replay_fnv64_mix_u32(h, UInt32(v))


@always_inline
def fnv64_chunk_seed(world_seed: UInt64, cx: Int32, cy: Int32, cz: Int32) -> UInt64:
    """Derives a deterministic chunk seed from global world seed and chunk coordinates."""
    var h = fnv64_mix_i32(world_seed ^ REPLAY_FNV64_OFFSET, cx)
    h = fnv64_mix_i32(h, cy)
    return fnv64_mix_i32(h, cz)


@always_inline
def _hash_2d(seed: UInt64, ix: Int32, iz: Int32) -> UInt64:
    var h = seed ^ REPLAY_FNV64_OFFSET
    h = (h ^ UInt64(UInt32(ix))) * REPLAY_FNV64_PRIME
    h = (h ^ UInt64(UInt32(iz))) * REPLAY_FNV64_PRIME
    h ^= h >> 30
    h *= 0xBF58476D1CE4E5B9
    h ^= h >> 27
    h *= 0x94D049BB133111EB
    return h ^ (h >> 31)


@always_inline
def _hash_3d(seed: UInt64, ix: Int32, iy: Int32, iz: Int32) -> UInt64:
    var h = seed ^ REPLAY_FNV64_OFFSET
    h = (h ^ UInt64(UInt32(ix))) * REPLAY_FNV64_PRIME
    h = (h ^ UInt64(UInt32(iy))) * REPLAY_FNV64_PRIME
    h = (h ^ UInt64(UInt32(iz))) * REPLAY_FNV64_PRIME
    h ^= h >> 30
    h *= 0xBF58476D1CE4E5B9
    h ^= h >> 27
    h *= 0x94D049BB133111EB
    return h ^ (h >> 31)


@always_inline
def _hash_to_snorm(h: UInt64) -> Float32:
    # Maps top 24 bits deterministically to [-1.0, 1.0].
    var u = UInt32((h >> 40) & 0xFFFFFF)
    return Float32(u) * Float32(2.0 / 16777215.0) - Float32(1.0)


def noise2d(seed: UInt64, x: Float32, z: Float32) -> Float32:
    """Deterministic smoothstep 2D value noise in [-1.0, 1.0]."""
    var ix = _floor_i32(x)
    var iz = _floor_i32(z)
    var fx = _smoothstep(x - Float32(ix))
    var fz = _smoothstep(z - Float32(iz))

    var v00 = _hash_to_snorm(_hash_2d(seed, ix, iz))
    var v10 = _hash_to_snorm(_hash_2d(seed, ix + 1, iz))
    var v01 = _hash_to_snorm(_hash_2d(seed, ix, iz + 1))
    var v11 = _hash_to_snorm(_hash_2d(seed, ix + 1, iz + 1))

    return _lerp(_lerp(v00, v10, fx), _lerp(v01, v11, fx), fz)


def noise3d(seed: UInt64, x: Float32, y: Float32, z: Float32) -> Float32:
    """Deterministic smoothstep 3D value noise in [-1.0, 1.0]."""
    var ix = _floor_i32(x)
    var iy = _floor_i32(y)
    var iz = _floor_i32(z)
    var fx = _smoothstep(x - Float32(ix))
    var fy = _smoothstep(y - Float32(iy))
    var fz = _smoothstep(z - Float32(iz))

    var c000 = _hash_to_snorm(_hash_3d(seed, ix, iy, iz))
    var c100 = _hash_to_snorm(_hash_3d(seed, ix + 1, iy, iz))
    var c010 = _hash_to_snorm(_hash_3d(seed, ix, iy + 1, iz))
    var c110 = _hash_to_snorm(_hash_3d(seed, ix + 1, iy + 1, iz))
    var c001 = _hash_to_snorm(_hash_3d(seed, ix, iy, iz + 1))
    var c101 = _hash_to_snorm(_hash_3d(seed, ix + 1, iy, iz + 1))
    var c011 = _hash_to_snorm(_hash_3d(seed, ix, iy + 1, iz + 1))
    var c111 = _hash_to_snorm(_hash_3d(seed, ix + 1, iy + 1, iz + 1))

    var x00 = _lerp(c000, c100, fx)
    var x10 = _lerp(c010, c110, fx)
    var x01 = _lerp(c001, c101, fx)
    var x11 = _lerp(c011, c111, fx)
    return _lerp(_lerp(x00, x10, fy), _lerp(x01, x11, fy), fz)


def fbm2d_4oct(seed: UInt64, x: Float32, z: Float32) -> Float32:
    """4-octave 2D fractal Brownian motion normalized approximately to [-1.0, 1.0]."""
    var total = Float32(0.0)
    var amp = Float32(0.5)
    var freq = Float32(1.0)
    var norm = Float32(0.0)
    for oct in range(4):
        total += noise2d(seed ^ UInt64(oct * 0x9E3779B9), x * freq, z * freq) * amp
        norm += amp
        amp *= Float32(0.5)
        freq *= Float32(2.0)
    return total / norm


def sample_biome(world_seed: UInt64, wx: Int32, wz: Int32) -> UInt8:
    """Selects deterministic biome from low-frequency temperature and humidity fields."""
    var fx = Float32(wx) * Float32(0.008)
    var fz = Float32(wz) * Float32(0.008)
    var temp = noise2d(world_seed ^ 0x10102020, fx, fz)
    var humid = noise2d(world_seed ^ 0x30304040, fx + Float32(17.3), fz - Float32(9.1))
    if temp < Float32(0.0):
        return BIOME_OBSIDIAN_CRAGS if humid < Float32(0.0) else BIOME_CRYSTALLINE_CAVERN
    return BIOME_OCHRE_BADLANDS if humid < Float32(0.0) else BIOME_VERDANT_HIGHLAND


def sample_surface_height(world_seed: UInt64, wx: Int32, wz: Int32) -> Int32:
    """Computes deterministic integer terrain altitude H(wx, wz) in [16, 48]."""
    var fx = Float32(wx) * Float32(0.025)
    var fz = Float32(wz) * Float32(0.025)
    var cont = noise2d(world_seed ^ 0x55AA55AA, fx * Float32(0.45), fz * Float32(0.45))
    var detail = fbm2d_4oct(world_seed ^ 0x77CC3311, fx, fz)
    var h01 = (detail * Float32(0.65) + cont * Float32(0.35)) * Float32(0.5) + Float32(0.5)
    if h01 < Float32(0.0):
        h01 = Float32(0.0)
    elif h01 > Float32(1.0):
        h01 = Float32(1.0)
    var span = Float32(WORLD_MAX_HEIGHT - WORLD_MIN_HEIGHT)
    var h = WORLD_MIN_HEIGHT + Int32(h01 * span + Float32(0.5))
    if h < WORLD_MIN_HEIGHT:
        return WORLD_MIN_HEIGHT
    if h > WORLD_MAX_HEIGHT:
        return WORLD_MAX_HEIGHT
    return h


def is_cave_void(
    world_seed: UInt64, wx: Int32, wy: Int32, wz: Int32, surface_h: Int32
) -> Bool:
    """Evaluates cheese caverns and dual-ridged spaghetti tunnels strictly inside (1, surface_h)."""
    if wy <= 1 or wy >= surface_h:
        return False
    var fx = Float32(wx)
    var fy = Float32(wy)
    var fz = Float32(wz)
    var cheese = noise3d(world_seed ^ 0xCA7E0001, fx * Float32(0.06), fy * Float32(0.08), fz * Float32(0.06))
    if cheese > Float32(0.58):
        return True
    var n1 = _abs_f32(noise3d(world_seed ^ 0xCA7E0002, fx * Float32(0.09), fy * Float32(0.09), fz * Float32(0.09)))
    var n2 = _abs_f32(noise3d(world_seed ^ 0xCA7E0003, fx * Float32(0.09) + Float32(11.7), fy * Float32(0.09), fz * Float32(0.09) - Float32(5.3)))
    return (n1 + n2) < Float32(0.14)


def apply_rgb_jitter(argb: UInt32, cell_hash: UInt64) -> UInt32:
    """Applies deterministic +/-6 LSB RGB luminance jitter while preserving the A material byte."""
    var a = argb & 0xFF000000
    var delta = Int32(cell_hash % 13) - 6
    var r = Int32((argb >> 16) & 0xFF) + delta
    var g = Int32((argb >> 8) & 0xFF) + delta
    var b = Int32(argb & 0xFF) + delta
    if r < 0:
        r = 0
    elif r > 255:
        r = 255
    if g < 0:
        g = 0
    elif g > 255:
        g = 255
    if b < 0:
        b = 0
    elif b > 255:
        b = 255
    return a | (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)


def _biome_color(biome: UInt8, wy: Int32, surface_h: Int32, cell_hash: UInt64) -> UInt32:
    var accent = (cell_hash & 0x1F) == 0
    if biome == BIOME_OBSIDIAN_CRAGS:
        if accent:
            return PAL_OBSIDIAN_ACCENT
        return PAL_OBSIDIAN_PRIMARY if wy >= surface_h - 2 else PAL_OBSIDIAN_SUB
    if biome == BIOME_VERDANT_HIGHLAND:
        if accent:
            return PAL_VERDANT_ACCENT
        return PAL_VERDANT_PRIMARY if wy >= surface_h - 2 else PAL_VERDANT_SUB
    if biome == BIOME_OCHRE_BADLANDS:
        if accent:
            return PAL_OCHRE_ACCENT
        return PAL_OCHRE_PRIMARY if wy >= surface_h - 2 else PAL_OCHRE_SUB
    if accent:
        return PAL_CRYSTAL_ACCENT
    return PAL_CRYSTAL_PRIMARY if wy >= surface_h - 2 else PAL_CRYSTAL_SUB


def sample_voxel(
    world_seed: UInt64,
    wx: Int32,
    wy: Int32,
    wz: Int32,
    surface_h: Int32,
    biome: UInt8,
) -> Tuple[UInt32, UInt8]:
    """Samples deterministic (color_argb, hardness_u8) for one world voxel coordinate."""
    if wy < 0 or wy >= surface_h:
        return (VOXEL_AIR_ARGB, VOXEL_HARDNESS_SHATTERED)
    if wy == 0:
        return (VOXEL_BEDROCK_ARGB, VOXEL_HARDNESS_BEDROCK)
    if is_cave_void(world_seed, wx, wy, wz, surface_h):
        return (VOXEL_AIR_ARGB, VOXEL_HARDNESS_SHATTERED)

    var h = _hash_3d(world_seed ^ 0xA11CE001, wx, wy, wz)
    var color = apply_rgb_jitter(_biome_color(biome, wy, surface_h, h), h)
    var jitter = UInt8((h >> 8) & 0xFF)
    var hardness: UInt8
    if wy < 12:
        hardness = UInt8(16) + (jitter % UInt8(33))
    elif wy < surface_h - 6:
        hardness = UInt8(64) + (jitter % UInt8(65))
    elif wy < surface_h - 1:
        hardness = UInt8(144) + (jitter % UInt8(45))
    else:
        hardness = UInt8(196) + (jitter % UInt8(37))
    return (color, hardness)
