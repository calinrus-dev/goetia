"""Marks the entities that a session copies from the templates of the scene."""

from ecs import Entity, Read, World

comptime _BATCH: Int = 64


@fieldwise_init
struct Spawned(Copyable, Movable, TrivialRegisterPassable):
    """A copy that belongs to the running session."""

    var role: UInt32  # SPAWNED_*


comptime SPAWNED_CHUNK: UInt32 = 0
comptime SPAWNED_DEBRIS: UInt32 = 1
comptime SPAWNED_CREATURE: UInt32 = 2  # Alive or fallen. Only the root of the copy has the mark


def despawn_spawned(mut world: World):
    """Removes the copies of an earlier session. They outlive it after a hot reload, and a loaded game brings its own."""
    while True:
        var stale = Array[Entity, _BATCH](fill=Entity.INVALID)
        var count = 0
        var found = world.query[Read[Spawned]]()
        for slab in found.read_slabs(world):
            var entities = slab.entities()
            for i in range(len(entities)):
                if count == _BATCH:
                    break
                stale[count] = entities[i]
                count += 1
            if count == _BATCH:
                break
        if count == 0:
            return
        for i in range(count):
            _ = world.despawn_recursive(stale[i])
