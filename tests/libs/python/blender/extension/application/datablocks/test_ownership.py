"""Owned Blender IDs across creation, replacement, and file operations."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Some
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.plugin import BlendFile, Registered
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_made_rolls_back_only_new_allocation_when_fill_refuses(identity: Identity, scene: bpy.types.Scene) -> None:
    """When `filled` refuses, `Ownership.made` deletes only the newly allocated block and leaves existing blocks untouched."""
    worlds = Ownership(kind=bpy.types.World, key="owned_world", saved=Saved.ALWAYS)
    foreign = bpy.data.worlds.new("Ownership witness")
    foreign.color = (0.25, 0.5, 0.75)
    scene.world = foreign
    names_before = frozenset(bpy.data.worlds.keys())

    def reject(world: bpy.types.World) -> Outcome[bpy.types.World]:
        assert world != foreign
        assert world.name != foreign.name
        assert worlds.marked(identity.manifest.id, world).is_some()
        return Error(Fault.of(Reason.OUTSIDE, "fixture rejected world", member=world.name))

    refused(worlds.made(identity.manifest.id, lambda: Ok(bpy.data.worlds.new(foreign.name)), filled=reject), Reason.OUTSIDE)
    assert frozenset(bpy.data.worlds.keys()) == names_before
    assert scene.world == foreign
    assert worlds.found(identity.manifest.id) == NOTHING


def test_saved_always_survives_blend_reload_and_reuses_singleton(identity: Identity, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """A `Saved.ALWAYS` singleton survives `.blend` save/reopen with zero users, stays distinct from unowned blocks, and reuses on subsequent `created` calls."""
    worlds = Ownership(kind=bpy.types.World, key="owned_world", saved=Saved.ALWAYS)
    foreign = bpy.data.worlds.new("Ownership witness")
    foreign.color = (0.25, 0.5, 0.75)
    scene.world = foreign

    installed = settled(worlds.created(identity.manifest.id, bpy.data.worlds.new, foreign.name))
    assert installed.use_fake_user
    installed.color = (0.125, 0.375, 0.625)
    saved_names = (installed.name, foreign.name)

    reloaded = blend_file.reload()

    owner, unowned = (bpy.data.worlds[name] for name in saved_names)
    assert reloaded.world == unowned
    assert (unowned.color.r, unowned.color.g, unowned.color.b) == (0.25, 0.5, 0.75)
    assert (owner.color.r, owner.color.g, owner.color.b) == (0.125, 0.375, 0.625)
    assert worlds.found(identity.manifest.id) == Some(owner)
    assert settled(worlds.created(identity.manifest.id, bpy.data.worlds.new, "Unused name")) == owner
    assert "Unused name" not in bpy.data.worlds


def test_saved_never_and_used_enforce_runtime_flags_reload_and_zero_user_purge(identity: Identity, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """`Saved.NEVER` marks blocks runtime-only (dropped on save/reopen); `Saved.USED` sets neither flag and `removed()` purges only zero-user holders."""
    ephemeral = Ownership(kind=bpy.types.World, key="ephemeral_world", saved=Saved.NEVER)
    used_row = Ownership(kind=bpy.types.World, key="used_world", saved=Saved.USED, single=False)

    runtime_world = settled(ephemeral.created(identity.manifest.id, bpy.data.worlds.new, "Ephemeral"))
    assert runtime_world.is_runtime_data
    assert not runtime_world.use_fake_user

    kept = settled(used_row.created(identity.manifest.id, bpy.data.worlds.new, "KeptUsed"))
    orphan = settled(used_row.created(identity.manifest.id, bpy.data.worlds.new, "OrphanUsed"))
    orphan_name, kept_name = orphan.name, kept.name
    assert not kept.is_runtime_data
    assert not kept.use_fake_user
    scene.world = kept

    assert settled(used_row.removed(identity.manifest.id)) == 1
    assert orphan_name not in bpy.data.worlds
    assert settled(ephemeral.removed(identity.manifest.id)) == 0

    blend_file.reload()
    assert ephemeral.found(identity.manifest.id) == NOTHING
    assert used_row.found(identity.manifest.id).map(lambda block: block.name) == Some(kept_name)


def test_single_picks_lowest_session_uid_and_multi_serves_per_source(identity: Identity, scene: bpy.types.Scene) -> None:
    """`single=True` resolves the lowest `session_uid` holder, while `single=False` allocates distinct holders and filters `serving(source)`."""
    multi = Ownership(kind=bpy.types.World, key="multi_world", saved=Saved.USED, single=False)
    other_scene = bpy.data.scenes.new("Other")
    first = settled(multi.made(identity.manifest.id, lambda: Ok(bpy.data.worlds.new("A")), of=Some(scene)))
    second = settled(multi.made(identity.manifest.id, lambda: Ok(bpy.data.worlds.new("B")), of=Some(scene)))
    third = settled(multi.made(identity.manifest.id, lambda: Ok(bpy.data.worlds.new("C")), of=Some(other_scene)))

    assert multi.reused(identity.manifest.id, of=Some(scene)) == NOTHING
    assert set(multi.serving(identity.manifest.id, scene)) == {first, second}
    assert multi.serving(identity.manifest.id, other_scene) == (third,)

    single = Ownership(kind=bpy.types.World, key="multi_world", saved=Saved.USED)
    expected = min((first, second), key=lambda block: block.session_uid)
    assert single.found(identity.manifest.id, of=Some(scene)) == Some(expected)


def test_rebuilt_remaps_users_preserves_name_and_refuses_unmarked_or_taken_name(identity: Identity, scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """`rebuilt` remaps users and reclaims the replaced block's name, refuses unmarked blocks (`ABSENT`), and refuses taken local names (`TAKEN`) while restoring the built name."""
    worlds = Ownership(kind=bpy.types.World, key="rebuilt_world", saved=Saved.ALWAYS)
    unmarked = bpy.data.worlds.new("Unmarked")
    refused(worlds.rebuilt(identity.manifest.id, unmarked, lambda: Ok(bpy.data.worlds.new("Replacement"))), Reason.ABSENT)

    original = settled(worlds.created(identity.manifest.id, bpy.data.worlds.new, "OriginalWorld"))
    scene.world = original

    def build_replacement() -> Outcome[bpy.types.World]:
        fresh = bpy.data.worlds.new("FreshCandidate")
        fresh.color = (0.5, 0.25, 0.125)
        return Ok(fresh)

    replaced = settled(worlds.rebuilt(identity.manifest.id, original, build_replacement))
    assert replaced.name == "OriginalWorld"
    assert scene.world == replaced
    assert (replaced.color.r, replaced.color.g, replaced.color.b) == (0.5, 0.25, 0.125)
    assert worlds.found(identity.manifest.id) == Some(replaced)

    original_name = replaced.name
    library_path = detached_library()
    local_blocker = bpy.data.worlds.new(original_name)
    assert bpy.ops.wm.link(directory=f"{library_path}/World/", filename=local_blocker.name) == {"FINISHED"}
    linked_holder = bpy.data.worlds[local_blocker.name, str(library_path)]
    library = linked_holder.library
    assert library is not None
    assert worlds.marked(identity.manifest.id, linked_holder).is_some()
    assert not worlds.held(identity.manifest.id)
    assert worlds.found(identity.manifest.id) == NOTHING
    replacement = "UniqueBuilt"
    refused(worlds.rebuilt(identity.manifest.id, linked_holder, lambda: Ok(bpy.data.worlds.new(replacement))), HostReason.TAKEN)
    assert linked_holder.library == library
    assert local_blocker.name == original_name
    assert bpy.data.worlds[replacement] != local_blocker


def test_appended_scene_remaps_its_world_to_existing_singleton(registered: Registered, scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """Appending a scene must reuse the world already owned by the file."""
    worlds = Ownership(kind=bpy.types.World, key="merged_world", saved=Saved.ALWAYS)
    identity = registered((worlds,))
    scene.name = "Imported scene"
    scene_name = scene.name
    exported = settled(worlds.created(identity.manifest.id, bpy.data.worlds.new, "Exported world"))
    exported.color = (0.1, 0.2, 0.3)
    scene.world = exported
    exported_name = exported.name
    library = detached_library()
    local = settled(worlds.created(identity.manifest.id, bpy.data.worlds.new, "Local world"))
    local.color = (0.8, 0.7, 0.6)

    assert bpy.ops.wm.append(directory=f"{library}/Scene/", filename=scene_name) == {"FINISHED"}

    imported = bpy.data.scenes[scene_name]
    assert imported.world == local
    assert exported_name not in bpy.data.worlds
    assert local.color[:] == pytest.approx((0.8, 0.7, 0.6))
