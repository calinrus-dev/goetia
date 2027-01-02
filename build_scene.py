"""Rebuild main.mscene through the headless Workbench of a Malphas release. MALPHAS_HOME is the folder of the release."""

import os
from pathlib import Path
import shutil
import sys
import tempfile

PROJECT = Path(__file__).resolve().parent
HOME = Path(os.environ.get("MALPHAS_HOME", "")).resolve()
SHARE = HOME / "share" / "malphas"
if not (SHARE / "scripts" / "playtest_runner.py").is_file():
    sys.exit("error: set MALPHAS_HOME to an extracted Malphas release, v0.12.0 or newer")
sys.path.insert(0, str(SHARE / "scripts"))

from playtest_runner import HOST_OPTIONS, _editor, wait_for_play_state  # noqa: E402

SCALE, MATERIAL = 3, 65
COLLIDER_BOX, COLLIDER_NONE = 1, 4
BALL_JOINT = 1  # A distance joint of length 0
STONE, COAT = (0.19, 0.21, 0.23), (0.55, 0.20, 0.08)
HIDE, DEAD_HIDE, EYE = (0.30, 0.03, 0.03), (0.10, 0.03, 0.03), (1.0, 0.55, 0.05)
# The boxes of a creature that faces +Z. Center over the point between its feet, size, and mass in kg. All but the chest hang
# from it by a ball joint: place, axis and half angle of its cone in radians.
PARTS = (
    ((0, 0.95, 0), (0.5, 0.6, 0.3), 20, None),
    ((0, 1.47, 0.04), (0.36, 0.36, 0.36), 5, ((0, 1.27, 0), (0, 1, 0), 0.6)),
    ((-0.35, 0.92, 0), (0.14, 0.6, 0.16), 3, ((-0.3, 1.18, 0), (0, -1, 0), 1.4)),
    ((0.35, 0.92, 0), (0.14, 0.6, 0.16), 3, ((0.3, 1.18, 0), (0, -1, 0), 1.4)),
    ((-0.14, 0.32, 0), (0.18, 0.6, 0.2), 7, ((-0.14, 0.63, 0), (0, -1, 0), 0.7)),
    ((0.14, 0.32, 0), (0.18, 0.6, 0.2), 7, ((0.14, 0.63, 0), (0, -1, 0), 0.7)),
)
EYES = ((-0.09, 1.5, 0.22), (0.09, 1.5, 0.22))


def author(ask) -> None:
    def send(tool, **args):
        reply = ask(dict(tool=tool, **args))
        if not reply.get("ok"):
            raise SystemExit(f"{tool} failed: {reply}")
        return reply

    def spawn(role, kind, at):
        entity = send("spawn_primitive", kind=kind, x=at[0], y=at[1], z=at[2])["entity_id"]
        send("bind_role", entity_id=entity, role=role)
        return entity

    def look(entity, size, color):
        for component, values in ((SCALE, size), (MATERIAL, (*color, 0.8, 0.0))):
            for index, value in enumerate(values):
                send("set_field", entity_id=entity, comp_id=component, field_idx=index, value=value)

    def fields(entity, component, **values):
        for field, value in values.items():
            send("set_field", entity_id=entity, component=component, field=field, value=value)

    def collide(entity, shape):
        send("add_collider", entity_id=entity)
        send("set_scene_choice", entity_id=entity, field="shape", value=shape)

    def part(group, at, size, color):
        entity = send("spawn_primitive", kind="cube", x=at[0], y=at[1], z=at[2])["entity_id"]
        send("reparent", entity_id=entity, parent_id=group)
        look(entity, size, color)
        return entity

    def creature(role, color, dead):
        """A hidden group between the feet. A body below another body only shows its yaw, so the parts of a dead one are
        siblings."""
        group = spawn(role, "group", (0, 0, 0))
        parts = [part(group, at, size, color) for at, size, _, _ in PARTS]
        if dead:
            for entity, (at, _, mass, joint) in zip(parts, PARTS):
                send("toggle_velocity", entity_id=entity)
                collide(entity, COLLIDER_BOX)
                fields(entity, "Collider", mass=mass)
                if joint:
                    place, axis, cone = joint
                    held = [a - b for a, b in zip(place, PARTS[0][0])]
                    own = [a - b for a, b in zip(place, at)]
                    send("add_component", entity_id=entity, component="Joint")
                    # Another kind or target moves the anchors, so those come last.
                    fields(entity, "Joint", kind=BALL_JOINT, target_entity=parts[0], rest_length=0, high_limit=cone)
                    fields(entity, "Joint", axis_x=axis[0], axis_y=axis[1], axis_z=axis[2])
                    fields(entity, "Joint", anchor_ax=held[0], anchor_ay=held[1], anchor_az=held[2])
                    fields(entity, "Joint", anchor_bx=own[0], anchor_by=own[1], anchor_bz=own[2])
        else:
            for at in EYES:
                parts.append(part(group, at, (0.07, 0.05, 0.05), EYE))
                for index, value in enumerate((*EYE, 4.0), 6):
                    send("set_field", entity_id=parts[-1], comp_id=MATERIAL, field_idx=index, value=value)
            for entity in parts:
                collide(entity, COLLIDER_NONE)
        for entity in (group, *parts):
            send("set_visibility", entity_id=entity, visible=0)

    send("new_scene")
    # The systems copy the hidden templates. A chunk stands at its corner, and its scale is the size of a voxel.
    chunk = spawn("chunk", "group", (0, 0, 0))
    send("set_visibility", entity_id=chunk, visible=0)
    debris = spawn("debris", "cube", (0, 1, 0))
    look(debris, (0.27, 0.27, 0.27), STONE)
    send("toggle_velocity", entity_id=debris)
    send("set_visibility", entity_id=debris, visible=0)
    creature("creature", HIDE, dead=False)
    creature("fallen", DEAD_HIDE, dead=True)
    # Voxels stop the player, so this body collides with nothing.
    player = spawn("player", "cube", (0.5, 32, 0.5))
    look(player, (0.6, 1.75, 0.6), COAT)
    collide(player, COLLIDER_NONE)
    send("set_camera", yaw=0.6, pitch=0.5, dist=30, target_x=0, target_y=30, target_z=0)
    send("save_scene", name="main")


def main() -> None:
    command = [
        str(HOME / "libexec" / "malphas_pal"), "--core", str(HOME / "lib" / "libmalphas_editor.so"),
        "--shaders", str(SHARE / "shaders"), "--pak", "@builtin", *HOST_OPTIONS,
    ]
    with tempfile.TemporaryDirectory(prefix="goetia-") as directory:
        with _editor(command, {**os.environ, "MALPHAS_RESOURCE_DIR": str(SHARE)}, Path(directory)) as ask:
            wait_for_play_state(ask)
            author(ask)
        shutil.copyfile(Path(directory, "main.mscene"), PROJECT / "main.mscene")


if __name__ == "__main__":
    main()
