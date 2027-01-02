"""The input map of Goetia, and what one tick reads from it."""

from input import (
    INPUT_KEY_DOWN, INPUT_KEY_LEFT, INPUT_KEY_RIGHT, INPUT_KEY_UP, INPUT_MOD_SHIFT, INPUT_MOUSE_LEFT, INPUT_MOUSE_RIGHT,
    INPUT_PAD_AXIS_RX, INPUT_PAD_AXIS_RY, INPUT_PAD_BTN_LB, INPUT_PAD_BTN_RB, INPUT_PAD_BTN_Y, InputActionMap,
)
from sim_runtime import GAMEPLAY_ACTION_JUMP, GAMEPLAY_ACTION_SPRINT, make_third_person_input_map
from .blocks import BLOCK_COUNT
from .player import PlayerInput

comptime ACTION_MINE: Int = 2
comptime ACTION_PLACE: Int = 3
comptime ACTION_CAMERA: Int = 4
comptime ACTION_SAVE: Int = 5
comptime ACTION_LOAD: Int = 6
comptime ACTION_BLOCK: Int = 7  # The first of `BLOCK_COUNT`, for the keys from 1 on
comptime AXIS_LOOK_X: Int = 2  # Grows to the right
comptime AXIS_LOOK_Y: Int = 3  # Grows down
comptime MOUSE_TURN: Float32 = 0.004  # Radians per pixel
comptime LOOK_SPEED: Float32 = 1.8  # Of the arrow keys and the right stick, in rad/s


def make_input_map() -> InputActionMap:
    """Adds mining, placing, looking, the camera mode, saved games and the block choice to the walk, sprint and jump of
    every project."""
    var map = make_third_person_input_map()
    _ = map.bind_mouse_action(ACTION_MINE, INPUT_MOUSE_LEFT)
    _ = map.bind_key_action(ACTION_MINE, UInt32(ord("F")))
    _ = map.bind_gamepad_action(ACTION_MINE, INPUT_PAD_BTN_RB)
    _ = map.bind_mouse_action(ACTION_PLACE, INPUT_MOUSE_RIGHT)
    _ = map.bind_key_action(ACTION_PLACE, UInt32(ord("G")))
    _ = map.bind_gamepad_action(ACTION_PLACE, INPUT_PAD_BTN_LB)
    _ = map.bind_key_action(ACTION_CAMERA, UInt32(ord("V")))
    _ = map.bind_gamepad_action(ACTION_CAMERA, INPUT_PAD_BTN_Y)
    _ = map.bind_key_action(ACTION_SAVE, UInt32(ord("K")))
    _ = map.bind_key_action(ACTION_LOAD, UInt32(ord("L")))
    for i in range(BLOCK_COUNT):
        _ = map.bind_key_action(ACTION_BLOCK + i, UInt32(ord("1") + i))
    _ = map.bind_key_axis(AXIS_LOOK_X, INPUT_KEY_RIGHT, INPUT_KEY_LEFT)
    _ = map.bind_key_axis(AXIS_LOOK_Y, INPUT_KEY_DOWN, INPUT_KEY_UP)
    _ = map.bind_gamepad_axis(AXIS_LOOK_X, INPUT_PAD_AXIS_RX)
    _ = map.bind_gamepad_axis(AXIS_LOOK_Y, INPUT_PAD_AXIS_RY)
    return map^


def pressed_once(keys: InputActionMap, action: Int) -> Bool:
    # X11 repeats a held key as a release and a press, which is an edge of an action that was already down.
    var held_before = (keys.action_prev_mask >> UInt32(action)) & 1 != 0
    return keys.action_just_pressed(action) and not held_before


def read_block_choice(keys: InputActionMap, current: Int) -> Int:
    for i in range(BLOCK_COUNT):
        if keys.action_just_pressed(ACTION_BLOCK + i):
            return i
    return current


def read_player_input(keys: InputActionMap, dt: Float32) -> PlayerInput:
    var move = keys.axis_2d(0, 1, True)
    return PlayerInput(
        move[0],
        move[1],
        keys.mouse_dx * MOUSE_TURN + keys.axis(AXIS_LOOK_X) * LOOK_SPEED * dt,
        -(keys.mouse_dy * MOUSE_TURN + keys.axis(AXIS_LOOK_Y) * LOOK_SPEED * dt),
        keys.action_down(GAMEPLAY_ACTION_SPRINT) or (keys.modifiers & INPUT_MOD_SHIFT) != 0,
        keys.action_just_pressed(GAMEPLAY_ACTION_JUMP),
        pressed_once(keys, ACTION_CAMERA),
        keys.action_down(ACTION_MINE),
        keys.action_down(ACTION_PLACE),
    )
