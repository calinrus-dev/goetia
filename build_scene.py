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
    sys.exit("error: set MALPHAS_HOME to an extracted Malphas release, v0.9.0 or newer")
sys.path.insert(0, str(SHARE / "scripts"))

from playtest_runner import HOST_OPTIONS, _editor, wait_for_play_state  # noqa: E402

SCALE, MATERIAL = 3, 65
COLLIDER_NONE = 4
STONE, COAT = (0.19, 0.21, 0.23), (0.55, 0.20, 0.08)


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

    send("new_scene")
    # The systems copy the two hidden templates. A chunk stands at its corner, and its scale is the size of a voxel.
    chunk = spawn("chunk", "group", (0, 0, 0))
    send("set_visibility", entity_id=chunk, visible=0)
    debris = spawn("debris", "cube", (0, 1, 0))
    look(debris, (0.27, 0.27, 0.27), STONE)
    send("toggle_velocity", entity_id=debris)
    send("set_visibility", entity_id=debris, visible=0)
    # Voxels stop the player, so this body collides with nothing.
    player = spawn("player", "cube", (0.5, 32, 0.5))
    look(player, (0.6, 1.75, 0.6), COAT)
    send("add_collider", entity_id=player)
    send("set_scene_choice", entity_id=player, field="shape", value=COLLIDER_NONE)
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
