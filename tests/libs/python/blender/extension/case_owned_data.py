"""Owned data survive by mark and failed fills release only their own allocations."""

from pathlib import Path
from types import ModuleType

import bpy
from expression import Error, NOTHING, Ok, Some

from rasm_extension.data import Identity, Ownership, Saved
from rasm_records import Fault, Outcome, Reason

# --- [OPERATIONS] ------------------------------------------------------------------------


def run(addon: ModuleType, artifacts: Path) -> None:
    """Reject a fill then reopen a blend containing owned and ordinary worlds."""
    read = Identity.read(addon.__name__)
    assert isinstance(read, Ok), read
    identity = read.ok
    worlds = Ownership(kind=bpy.types.World, key="owned_world", saved=Saved.ALWAYS)
    scene = bpy.context.scene
    assert scene is not None
    foreign = bpy.data.worlds.new("Ownership witness")
    foreign.color = (0.25, 0.5, 0.75)
    scene.world = foreign
    names = set(bpy.data.worlds.keys())

    def refuse(world: bpy.types.World) -> Outcome[bpy.types.World]:
        """Fail after the conflicting allocation reaches the caller's fill."""
        assert world != foreign
        assert world.name != foreign.name
        assert worlds.marked(identity, world).is_some()
        return Error(Fault.of(Reason.OUTSIDE, "fixture rejected world", member=world.name))

    result = worlds.made(identity, lambda: Ok(bpy.data.worlds.new(foreign.name)), filled=refuse)
    assert isinstance(result, Error), result
    assert result.error[0].reason == Reason.OUTSIDE
    assert set(bpy.data.worlds.keys()) == names
    assert scene.world == foreign
    assert worlds.found(identity) == NOTHING

    created = worlds.created(identity, bpy.data.worlds.new, foreign.name)
    assert isinstance(created, Ok), created
    installed = created.ok
    installed.color = (0.125, 0.375, 0.625)
    names = installed.name, foreign.name
    path = artifacts / "owned_world.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(path)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(path)) == {"FINISHED"}

    owner, unowned = (bpy.data.worlds[name] for name in names)
    assert bpy.context.scene is not None
    assert bpy.context.scene.world == unowned
    assert (unowned.color.r, unowned.color.g, unowned.color.b) == (0.25, 0.5, 0.75)
    assert (owner.color.r, owner.color.g, owner.color.b) == (0.125, 0.375, 0.625)
    assert worlds.found(identity) == Some(owner)
    assert worlds.marked(identity, unowned) == NOTHING
    assert worlds.created(identity, bpy.data.worlds.new, "Unused name") == Ok(owner)
    assert "Unused name" not in bpy.data.worlds
