"""Owned data-block lifetimes (`Saved.{NEVER,USED,ALWAYS}`), rollback, rebuild collision handling, linked-ID isolation, and import deduplication."""

from pathlib import Path
from types import ModuleType

import bpy
from expression import Error, NOTHING, Ok, Some
import pytest
from rasm_blender_testing.plugin import Registered

from rasm_extension.data import Identity, Ownership, Refusal, Saved
from rasm_records import Fault, Outcome, Reason
from rasm_testing import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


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
        assert worlds.marked(identity, world).is_some()
        return Error(Fault.of(Reason.OUTSIDE, "fixture rejected world", member=world.name))

    refused(worlds.made(identity, lambda: Ok(bpy.data.worlds.new(foreign.name)), filled=reject), Reason.OUTSIDE)
    assert frozenset(bpy.data.worlds.keys()) == names_before
    assert scene.world == foreign
    assert worlds.found(identity) == NOTHING


def test_saved_always_survives_blend_reload_and_reuses_singleton(identity: Identity, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """A `Saved.ALWAYS` singleton survives `.blend` save/reopen with zero users, stays distinct from unowned blocks, and reuses on subsequent `created` calls."""
    worlds = Ownership(kind=bpy.types.World, key="owned_world", saved=Saved.ALWAYS)
    foreign = bpy.data.worlds.new("Ownership witness")
    foreign.color = (0.25, 0.5, 0.75)
    scene.world = foreign

    installed = settled(worlds.created(identity, bpy.data.worlds.new, foreign.name))
    assert installed.use_fake_user is True
    assert installed.is_runtime_data is False
    installed.color = (0.125, 0.375, 0.625)
    saved_names = (installed.name, foreign.name)

    blend = tmp_path / "owned_world.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}

    owner, unowned = (bpy.data.worlds[name] for name in saved_names)
    assert bpy.context.scene is not None
    assert bpy.context.scene.world == unowned
    assert tuple(unowned.color) == (0.25, 0.5, 0.75)
    assert tuple(owner.color) == (0.125, 0.375, 0.625)
    assert worlds.found(identity) == Some(owner)
    assert worlds.marked(identity, unowned) == NOTHING
    assert settled(worlds.created(identity, bpy.data.worlds.new, "Unused name")) == owner
    assert "Unused name" not in bpy.data.worlds


def test_saved_never_and_used_enforce_runtime_flags_reload_and_zero_user_purge(identity: Identity, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`Saved.NEVER` marks blocks runtime-only (dropped on save/reopen); `Saved.USED` sets neither flag and `removed()` purges only zero-user holders."""
    ephemeral = Ownership(kind=bpy.types.World, key="ephemeral_world", saved=Saved.NEVER)
    used_row = Ownership(kind=bpy.types.World, key="used_world", saved=Saved.USED, single=False)

    runtime_world = settled(ephemeral.created(identity, bpy.data.worlds.new, "Ephemeral"))
    assert runtime_world.is_runtime_data is True
    assert runtime_world.use_fake_user is False

    kept = settled(used_row.created(identity, bpy.data.worlds.new, "KeptUsed"))
    orphan = settled(used_row.created(identity, bpy.data.worlds.new, "OrphanUsed"))
    orphan_name, kept_name = orphan.name, kept.name
    assert kept.is_runtime_data is False
    assert kept.use_fake_user is False
    scene.world = kept

    assert settled(used_row.removed(identity)) == 1
    assert orphan_name not in bpy.data.worlds
    assert kept_name in bpy.data.worlds
    assert settled(ephemeral.removed(identity)) == 0

    blend = tmp_path / "lifetimes.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(blend)) == {"FINISHED"}
    assert ephemeral.found(identity) == NOTHING
    assert used_row.found(identity).map(lambda block: block.name) == Some(kept_name)


def test_single_picks_lowest_session_uid_and_multi_serves_per_source(identity: Identity, scene: bpy.types.Scene) -> None:
    """`single=True` resolves the lowest `session_uid` holder, while `single=False` allocates distinct holders and filters `serving(source)`."""
    multi = Ownership(kind=bpy.types.World, key="multi_world", saved=Saved.USED, single=False)
    other_scene = bpy.data.scenes.new("Other")
    first = settled(multi.made(identity, lambda: Ok(bpy.data.worlds.new("A")), of=Some(scene)))
    second = settled(multi.made(identity, lambda: Ok(bpy.data.worlds.new("B")), of=Some(scene)))
    third = settled(multi.made(identity, lambda: Ok(bpy.data.worlds.new("C")), of=Some(other_scene)))

    assert first != second
    assert multi.reused(identity, of=Some(scene)) == NOTHING
    assert set(multi.serving(identity, scene)) == {first, second}
    assert multi.serving(identity, other_scene) == (third,)

    single = Ownership(kind=bpy.types.World, key="multi_world", saved=Saved.USED, single=True)
    expected = min((first, second), key=lambda block: block.session_uid)
    assert single.found(identity, of=Some(scene)) == Some(expected)


def test_linked_library_blocks_are_excluded_from_local_ownership(identity: Identity, tmp_path: Path) -> None:
    """Marked blocks linked from an external `.blend` library are ignored by `held()` and `found()`."""
    worlds = Ownership(kind=bpy.types.World, key="linked_probe", saved=Saved.ALWAYS)
    source_world = settled(worlds.created(identity, bpy.data.worlds.new, "LibraryWorld"))
    source_name = source_world.name
    lib_blend = tmp_path / "library.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(lib_blend)) == {"FINISHED"}

    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    with bpy.data.libraries.load(str(lib_blend), link=True) as (data_from, data_to):
        assert source_name in data_from.worlds
        data_to.worlds = [source_name]

    linked = bpy.data.worlds[source_name, str(lib_blend)]
    assert linked.library is not None
    assert worlds.marked(identity, linked).is_some()
    assert worlds.held(identity) == ()
    assert worlds.found(identity) == NOTHING


def test_rebuilt_remaps_users_preserves_name_and_refuses_unmarked_or_taken_name(identity: Identity, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`rebuilt` remaps users and reclaims the replaced block's name, refuses unmarked blocks (`ABSENT`), and refuses taken local names (`TAKEN`) while restoring the built name."""
    worlds = Ownership(kind=bpy.types.World, key="rebuilt_world", saved=Saved.ALWAYS)
    unmarked = bpy.data.worlds.new("Unmarked")
    refused(worlds.rebuilt(identity, unmarked, lambda: Ok(bpy.data.worlds.new("Replacement"))), Reason.ABSENT)

    original = settled(worlds.created(identity, bpy.data.worlds.new, "OriginalWorld"))
    scene.world = original

    def build_replacement() -> Outcome[bpy.types.World]:
        fresh = bpy.data.worlds.new("FreshCandidate")
        fresh.color = (0.5, 0.25, 0.125)
        return Ok(fresh)

    replaced = settled(worlds.rebuilt(identity, original, build_replacement))
    assert replaced.name == "OriginalWorld"
    assert scene.world == replaced
    assert tuple(replaced.color) == (0.5, 0.25, 0.125)
    assert worlds.found(identity) == Some(replaced)

    lib_blend = tmp_path / "collide.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(lib_blend)) == {"FINISHED"}
    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    local_blocker = bpy.data.worlds.new("OriginalWorld")
    with bpy.data.libraries.load(str(lib_blend), link=True) as (_data_from, data_to):
        data_to.worlds = ["OriginalWorld"]
    linked_holder = bpy.data.worlds["OriginalWorld", str(lib_blend)]
    built_holder: list[bpy.types.World] = []

    def build_colliding() -> Outcome[bpy.types.World]:
        candidate = bpy.data.worlds.new("UniqueBuilt")
        built_holder.append(candidate)
        return Ok(candidate)

    refused(worlds.rebuilt(identity, linked_holder, build_colliding), Refusal.TAKEN)
    assert local_blocker.name == "OriginalWorld"
    assert built_holder[0].name == "UniqueBuilt"


def test_import_merge_deduplicates_appended_saved_singleton(addon: ModuleType, registered: Registered, tmp_path: Path) -> None:
    """Appending a `.blend` holding a marked singleton remaps users to the earliest local holder and removes the imported duplicate."""
    worlds = Ownership(kind=bpy.types.World, key="merged_world", saved=Saved.ALWAYS, single=True)
    active_identity = registered((worlds,))
    exported = settled(worlds.created(active_identity, bpy.data.worlds.new, "SharedWorld"))
    exported.color = (0.1, 0.2, 0.3)
    exported_name = exported.name

    blend = tmp_path / "export_singleton.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(blend)) == {"FINISHED"}

    bpy.ops.wm.read_homefile(use_empty=True, use_factory_startup=True)
    local = settled(worlds.created(active_identity, bpy.data.worlds.new, "LocalShared"))
    local.color = (0.8, 0.7, 0.6)

    assert bpy.ops.wm.append(directory=f"{blend}/World/", filename=exported_name) == {"FINISHED"}
    holders = worlds.held(active_identity)
    assert len(holders) == 1
    assert holders[0][0] == local
    assert tuple(local.color) == pytest.approx((0.8, 0.7, 0.6))
    assert addon.__name__ == active_identity.package
