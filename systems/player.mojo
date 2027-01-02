"""O(1) voxel-grid player controller with coyote time, jump buffer, and 1st/3rd camera."""

from std.math import cos, sin
from sim_runtime.replay import replay_fnv64_mix_f32, replay_fnv64_mix_u8
from ecs import StateReader, StateWriter
from math.vec import Vec3f
from .chunk_pool import CHUNK_SIZE, ChunkPool
from .raycast_dda import MAX_REACH, VoxelRayHit, raycast_voxel_dda

comptime PLAYER_RADIUS: Float32 = 0.35
comptime PLAYER_HEIGHT: Float32 = 1.75
comptime PLAYER_EYE_HEIGHT: Float32 = 1.58

comptime PLAYER_HEALTH: UInt8 = 100

comptime WALK_SPEED: Float32 = 4.8
comptime SPRINT_SPEED: Float32 = 8.2
comptime JUMP_SPEED: Float32 = 7.6
comptime GRAVITY: Float32 = 22.0

comptime COYOTE_TICKS: Int32 = 7
comptime JUMP_BUFFER_TICKS: Int32 = 6

comptime SPRING_ARM_LENGTH: Float32 = 4.2
comptime SPRING_ARM_RIGHT_OFFSET: Float32 = 0.45
comptime CAMERA_SKIN_MARGIN: Float32 = 0.25

comptime CAM_MODE_FIRST_PERSON: UInt8 = 0
comptime CAM_MODE_THIRD_PERSON: UInt8 = 1

comptime MAX_SAVED_VALUE: Float32 = 1.0e6  # Of a position, speed or angle. Voxel coordinates stay far from Int32 limits


@always_inline
def _floor_i32(x: Float32) -> Int32:
    var i = Int32(x)
    return i - 1 if Float32(i) > x else i


@always_inline
def _clamp_f32(x: Float32, lo: Float32, hi: Float32) -> Float32:
    if x < lo:
        return lo
    if x > hi:
        return hi
    return x


@fieldwise_init
struct PlayerInput(Copyable, Movable, TrivialRegisterPassable):
    """Per-tick player locomotion, camera look, and interaction inputs."""

    var move_x: Float32
    var move_z: Float32
    var look_dx: Float32
    var look_dy: Float32
    var sprint: Bool
    var jump_pressed: Bool
    var toggle_camera: Bool
    var primary_mine: Bool
    var secondary_place: Bool

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0.0, 0.0, 0.0, 0.0, False, False, False, False, False)


@fieldwise_init
struct CameraPose(Copyable, Movable, TrivialRegisterPassable):
    """Resolved eye/spring-arm camera pose with occlusion pull-in state."""

    var eye: Vec3f
    var forward: Vec3f
    var right: Vec3f
    var arm_dist: Float32
    var occluded: Bool


@fieldwise_init
struct PlayerController(Copyable, Movable, TrivialRegisterPassable):
    """Humanoid voxel-grid controller resolved directly against chunk solid bitsets in O(1)."""

    var pos: Vec3f
    var vel: Vec3f
    var yaw: Float32
    var pitch: Float32
    var grounded: Bool
    var coyote_ticks: Int32
    var jump_buffer_ticks: Int32
    var camera_mode: UInt8
    var health: UInt8

    @staticmethod
    def spawn_on_surface(pool: ChunkPool, wx: Int32, wz: Int32) -> Self:
        """Spawns the player standing atop the highest solid voxel in column (wx, wz)."""
        var top_y: Int32 = Int32(pool.ring_y * CHUNK_SIZE - 2)
        while top_y > 0:
            if pool.is_solid_world(wx, top_y, wz):
                break
            top_y -= 1
        var spawn_pos = Vec3f(
            Float32(wx) + Float32(0.5),
            Float32(top_y + 1),
            Float32(wz) + Float32(0.5),
        )
        return Self(
            spawn_pos,
            Vec3f(0.0, 0.0, 0.0),
            0.0,
            0.0,
            True,
            COYOTE_TICKS,
            0,
            CAM_MODE_FIRST_PERSON,
            PLAYER_HEALTH,
        )

    @always_inline
    def forward_vec(self) -> Vec3f:
        var cy = Float32(cos(Float64(self.yaw)))
        var sy = Float32(sin(Float64(self.yaw)))
        var cp = Float32(cos(Float64(self.pitch)))
        var sp = Float32(sin(Float64(self.pitch)))
        return Vec3f(sy * cp, sp, -cy * cp).normalized()

    @always_inline
    def flat_forward(self) -> Vec3f:
        var cy = Float32(cos(Float64(self.yaw)))
        var sy = Float32(sin(Float64(self.yaw)))
        return Vec3f(sy, 0.0, -cy)

    @always_inline
    def flat_right(self) -> Vec3f:
        var cy = Float32(cos(Float64(self.yaw)))
        var sy = Float32(sin(Float64(self.yaw)))
        return Vec3f(cy, 0.0, sy)

    @staticmethod
    def aabb_collides(pool: ChunkPool, p: Vec3f) -> Bool:
        """O(1) bitset overlap test against integer voxel cells intersecting the player AABB."""
        var min_x = _floor_i32(p.x - PLAYER_RADIUS)
        var max_x = _floor_i32(p.x + PLAYER_RADIUS - Float32(1.0e-4))
        var min_y = _floor_i32(p.y)
        var max_y = _floor_i32(p.y + PLAYER_HEIGHT - Float32(1.0e-3))
        var min_z = _floor_i32(p.z - PLAYER_RADIUS)
        var max_z = _floor_i32(p.z + PLAYER_RADIUS - Float32(1.0e-4))

        var wy = min_y
        while wy <= max_y:
            var wz = min_z
            while wz <= max_z:
                var wx = min_x
                while wx <= max_x:
                    if pool.is_solid_world(wx, wy, wz):
                        return True
                    wx += 1
                wz += 1
            wy += 1
        return False

    def _sweep_axis_y(mut self, pool: ChunkPool, dy: Float32):
        var next_y = self.pos.y + dy
        var cand = Vec3f(self.pos.x, next_y, self.pos.z)
        if not Self.aabb_collides(pool, cand):
            self.pos.y = next_y
            self.grounded = False
            return
        if dy < Float32(0.0):
            # Snap cleanly to top of floor voxel below.
            var foot_cell = _floor_i32(next_y)
            self.pos.y = Float32(foot_cell + 1)
            self.grounded = True
        else:
            var head_cell = _floor_i32(next_y + PLAYER_HEIGHT - Float32(1.0e-3))
            self.pos.y = Float32(head_cell) - PLAYER_HEIGHT
        self.vel.y = Float32(0.0)

    def _sweep_axis_x(mut self, pool: ChunkPool, dx: Float32, allow_step: Bool):
        if dx == Float32(0.0):
            return
        var next_x = self.pos.x + dx
        var cand = Vec3f(next_x, self.pos.y, self.pos.z)
        if not Self.aabb_collides(pool, cand):
            self.pos.x = next_x
            return
        if allow_step:
            var stepped = Vec3f(next_x, self.pos.y + Float32(1.0), self.pos.z)
            if not Self.aabb_collides(pool, stepped):
                self.pos = stepped
                return
        if dx > Float32(0.0):
            var wall_x = _floor_i32(next_x + PLAYER_RADIUS - Float32(1.0e-4))
            self.pos.x = Float32(wall_x) - PLAYER_RADIUS - Float32(1.0e-4)
        else:
            var wall_x = _floor_i32(next_x - PLAYER_RADIUS)
            self.pos.x = Float32(wall_x + 1) + PLAYER_RADIUS + Float32(1.0e-4)
        self.vel.x = Float32(0.0)

    def _sweep_axis_z(mut self, pool: ChunkPool, dz: Float32, allow_step: Bool):
        if dz == Float32(0.0):
            return
        var next_z = self.pos.z + dz
        var cand = Vec3f(self.pos.x, self.pos.y, next_z)
        if not Self.aabb_collides(pool, cand):
            self.pos.z = next_z
            return
        if allow_step:
            var stepped = Vec3f(self.pos.x, self.pos.y + Float32(1.0), next_z)
            if not Self.aabb_collides(pool, stepped):
                self.pos = stepped
                return
        if dz > Float32(0.0):
            var wall_z = _floor_i32(next_z + PLAYER_RADIUS - Float32(1.0e-4))
            self.pos.z = Float32(wall_z) - PLAYER_RADIUS - Float32(1.0e-4)
        else:
            var wall_z = _floor_i32(next_z - PLAYER_RADIUS)
            self.pos.z = Float32(wall_z + 1) + PLAYER_RADIUS + Float32(1.0e-4)
        self.vel.z = Float32(0.0)

    def step(mut self, pool: ChunkPool, inp: PlayerInput, dt: Float32):
        """Advances player locomotion one fixed tick with separable Y -> X -> Z sweep."""
        if dt <= Float32(0.0):
            return

        self.yaw += inp.look_dx
        self.pitch = _clamp_f32(self.pitch + inp.look_dy, Float32(-1.48), Float32(1.48))
        if inp.toggle_camera:
            self.camera_mode = (
                CAM_MODE_THIRD_PERSON
                if self.camera_mode == CAM_MODE_FIRST_PERSON
                else CAM_MODE_FIRST_PERSON
            )

        if self.grounded:
            self.coyote_ticks = COYOTE_TICKS
        elif self.coyote_ticks > 0:
            self.coyote_ticks -= 1

        if inp.jump_pressed:
            self.jump_buffer_ticks = JUMP_BUFFER_TICKS
        elif self.jump_buffer_ticks > 0:
            self.jump_buffer_ticks -= 1

        if self.jump_buffer_ticks > 0 and self.coyote_ticks > 0:
            self.vel.y = JUMP_SPEED
            self.grounded = False
            self.coyote_ticks = 0
            self.jump_buffer_ticks = 0

        var fwd = self.flat_forward()
        var right = self.flat_right()
        var speed = SPRINT_SPEED if inp.sprint else WALK_SPEED
        var wish = right * inp.move_x + fwd * inp.move_z
        var wlen = wish.length()
        if wlen > Float32(1.0):
            wish = wish * (Float32(1.0) / wlen)
        var target_vx = wish.x * speed
        var target_vz = wish.z * speed
        var blend = _clamp_f32((Float32(14.0) if self.grounded else Float32(4.5)) * dt, 0.0, 1.0)
        self.vel.x += (target_vx - self.vel.x) * blend
        self.vel.z += (target_vz - self.vel.z) * blend
        self.vel.y -= GRAVITY * dt

        var was_grounded = self.grounded
        self._sweep_axis_y(pool, self.vel.y * dt)
        self._sweep_axis_x(pool, self.vel.x * dt, was_grounded)
        self._sweep_axis_z(pool, self.vel.z * dt, was_grounded)

    def eye(self) -> Vec3f:
        return Vec3f(self.pos.x, self.pos.y + PLAYER_EYE_HEIGHT, self.pos.z)

    def compute_camera(self, pool: ChunkPool) -> CameraPose:
        """Resolves 1st-person eye or occlusion-pulled 3rd-person spring-arm camera pose."""
        var fwd = self.forward_vec()
        var right = self.flat_right()
        var eye_origin = self.eye()
        if self.camera_mode == CAM_MODE_FIRST_PERSON:
            return CameraPose(eye_origin, fwd, right, 0.0, False)

        var shoulder = eye_origin + right * SPRING_ARM_RIGHT_OFFSET
        var back = fwd * Float32(-1.0)
        var hit = raycast_voxel_dda(pool, shoulder, back, SPRING_ARM_LENGTH)
        var arm_dist = SPRING_ARM_LENGTH
        var occluded = False
        if hit.hit:
            arm_dist = hit.dist - CAMERA_SKIN_MARGIN
            if arm_dist < Float32(0.15):
                arm_dist = Float32(0.15)
            occluded = True
        return CameraPose(shoulder + back * arm_dist, fwd, right, arm_dist, occluded)

    def aim_raycast(self, pool: ChunkPool) -> VoxelRayHit:
        """Casts the player's mining/placement 3D DDA ray up to MAX_REACH."""
        return raycast_voxel_dda(pool, self.eye(), self.forward_vec(), MAX_REACH)

    def save(self, mut data: StateWriter):
        """Writes each field on its own, since the struct has padding. The session writes the health, which the first format
        did not have."""
        data.write(self.pos.x)
        data.write(self.pos.y)
        data.write(self.pos.z)
        data.write(self.vel.x)
        data.write(self.vel.y)
        data.write(self.vel.z)
        data.write(self.yaw)
        data.write(self.pitch)
        data.write(self.coyote_ticks)
        data.write(self.jump_buffer_ticks)
        data.write(UInt8(1) if self.grounded else UInt8(0))
        data.write(self.camera_mode)

    @staticmethod
    def load(mut data: StateReader) -> Self:
        """Reads what `save` wrote. Values out of range clear `data.ok`."""
        var f = Array[Float32, 8](fill=0.0)
        for i in range(8):
            f[i] = data.read[Float32]()
            data.ok = data.ok and abs(f[i]) <= MAX_SAVED_VALUE  # False for a NaN too
        var coyote = data.read[Int32]()
        var buffered = data.read[Int32]()
        var grounded = data.read[UInt8]()
        var mode = data.read[UInt8]()
        data.ok = data.ok and coyote >= 0 and coyote <= COYOTE_TICKS and buffered >= 0 and buffered <= JUMP_BUFFER_TICKS
        data.ok = data.ok and grounded <= 1 and mode <= CAM_MODE_THIRD_PERSON
        return Self(
            Vec3f(f[0], f[1], f[2]), Vec3f(f[3], f[4], f[5]), f[6], f[7], grounded == 1, coyote, buffered, mode, PLAYER_HEALTH
        )

    def mix_state_hash(self, h_in: UInt64) -> UInt64:
        """Mixes player kinematics and camera state into an FNV-64 replay digest."""
        var h = replay_fnv64_mix_f32(h_in, self.pos.x)
        h = replay_fnv64_mix_f32(h, self.pos.y)
        h = replay_fnv64_mix_f32(h, self.pos.z)
        h = replay_fnv64_mix_f32(h, self.vel.x)
        h = replay_fnv64_mix_f32(h, self.vel.y)
        h = replay_fnv64_mix_f32(h, self.vel.z)
        h = replay_fnv64_mix_f32(h, self.yaw)
        h = replay_fnv64_mix_f32(h, self.pitch)
        h = replay_fnv64_mix_u8(h, UInt8(1) if self.grounded else UInt8(0))
        return replay_fnv64_mix_u8(replay_fnv64_mix_u8(h, self.camera_mode), self.health)
