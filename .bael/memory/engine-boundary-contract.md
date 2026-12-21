+++
id = "engine-boundary-contract"
title = "Strict external engine boundary on Malphas v0.1.0"
kind = "invariant"
tags = [
    "malphas",
    "boundary",
    "abi",
]
paths = [
    "systems",
    "malphas.project",
]
created = "2026-12-21T19:05:54Z"
updated = "2026-12-21T19:05:54Z"
+++

Goetia is a strict external project on Malphas Engine v0.1.0. `systems/` may only import Malphas standalone packages (`math`, `ecs`, `input`, `physics`, `vfs`) plus sibling `systems/` modules (matching `scripts/project_editor.py` `-I packages -I runtime`). Never copy files from Malphas `pal/`, `shaders/`, `runtime/`, or `packages/`.
