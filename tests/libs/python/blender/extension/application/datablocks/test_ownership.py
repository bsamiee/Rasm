"""Owned Blender IDs across creation, replacement, removal, and file and library operations."""

from collections.abc import Callable
from functools import partial
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Some
import pytest

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

CHARACTERS = Ownership(kind=bpy.types.Collection, key="character", persistence=Persistence.USED, single=False)

# --- [OPERATIONS] -----------------------------------------------------------------------


def new_world(name: str) -> Outcome[bpy.types.World]:
    """Make a world Blender names itself when the name is taken."""
    return bpy_call(name, bpy.data.worlds.new, name)


def saved_cast(names: tuple[str, ...], detached_library: Callable[[], Path]) -> Path:
    """Save a character of one object for each name, tagged in its own file, and open an empty one."""
    for name in names:
        held = settled(CHARACTERS.adopt("studio", bpy.data.collections.new(name)))
        held.objects.link(bpy.data.objects.new(f"{name} body", bpy.data.meshes.new(name)))
        held.use_fake_user = True
    return detached_library()


def character(name: str, path: Path) -> bpy.types.Collection:
    """Link a character and override it with all it holds."""
    assert bpy.ops.wm.link(directory=f"{path}/Collection/", filename=name) == {"FINISHED"}
    shot = bpy.context.scene
    assert shot is not None
    made = bpy.data.collections[name, str(path)].override_hierarchy_create(shot, shot.view_layers[0])
    assert isinstance(made, bpy.types.Collection)
    return made


def bodies() -> list[str]:
    """Name what each override in the file is of."""
    return sorted(item.override_library.reference.name for item in bpy.data.objects if item.override_library is not None and item.override_library.reference is not None)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [WORLDS]


def test_acquire_rolls_back_only_new_allocation_when_fill_refuses(scene: bpy.types.Scene) -> None:
    """When `fill` refuses, `Ownership.acquire` deletes only the newly allocated block and leaves existing blocks untouched."""
    worlds = Ownership(kind=bpy.types.World, key="owned_world", persistence=Persistence.FAKE_USER)
    foreign = settled(new_world("Ownership witness"))
    scene.world = foreign
    names_before = frozenset(bpy.data.worlds.keys())

    def reject(world: bpy.types.World) -> Outcome[bpy.types.World]:
        assert world != foreign
        assert world.name != foreign.name
        assert worlds.tag("studio", world).is_some()
        return Error(Fault.of(Reason.OUTSIDE, "fixture rejected world", member=world.name))

    refused(worlds.acquire("studio", lambda: new_world(foreign.name), fill=reject), Reason.OUTSIDE)
    assert frozenset(bpy.data.worlds.keys()) == names_before
    assert scene.world == foreign
    assert worlds.find("studio") == NOTHING


def test_saved_always_survives_blend_reload_and_reuses_singleton(scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """A singleton with a fake user survives `.blend` save/reopen with no other user, stays distinct from unowned blocks, and is reused by later `acquire` calls."""
    worlds = Ownership(kind=bpy.types.World, key="owned_world", persistence=Persistence.FAKE_USER)
    foreign = settled(new_world("Ownership witness"))
    foreign.color = (0.25, 0.5, 0.75)
    scene.world = foreign

    installed = settled(worlds.acquire("studio", lambda: new_world(foreign.name)))
    assert installed.use_fake_user
    installed.color = (0.125, 0.375, 0.625)
    saved_names = (installed.name, foreign.name)

    reloaded = blend_file.reload()

    owner, unowned = (bpy.data.worlds[name] for name in saved_names)
    assert reloaded.world == unowned
    assert (unowned.color.r, unowned.color.g, unowned.color.b) == (0.25, 0.5, 0.75)
    assert (owner.color.r, owner.color.g, owner.color.b) == (0.125, 0.375, 0.625)
    assert worlds.find("studio") == Some(owner)
    assert settled(worlds.acquire("studio", lambda: new_world("Unused name"))) == owner
    assert "Unused name" not in bpy.data.worlds


def test_saved_never_and_used_enforce_runtime_flags_reload_and_zero_user_purge(scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """`Persistence.RUNTIME` marks blocks runtime-only (dropped on save/reopen). `Persistence.USED` sets neither flag, and `remove(unused=True)` purges only holders without a user."""
    ephemeral = Ownership(kind=bpy.types.World, key="ephemeral_world", persistence=Persistence.RUNTIME)
    used_row = Ownership(kind=bpy.types.World, key="used_world", persistence=Persistence.USED, single=False)

    runtime_world = settled(ephemeral.acquire("studio", lambda: new_world("Ephemeral")))
    assert runtime_world.is_runtime_data
    assert not runtime_world.use_fake_user

    kept = settled(used_row.acquire("studio", lambda: new_world("KeptUsed")))
    orphan = settled(used_row.acquire("studio", lambda: new_world("OrphanUsed")))
    orphan_name, kept_name = orphan.name, kept.name
    assert not kept.is_runtime_data
    assert not kept.use_fake_user
    scene.world = kept

    assert settled(used_row.remove("studio", unused=True)) == 1
    assert orphan_name not in bpy.data.worlds
    assert ephemeral.find("studio") == Some(runtime_world)

    blend_file.reload()
    assert ephemeral.find("studio") == NOTHING
    assert [block.name for block, _ in used_row.blocks("studio")] == [kept_name]


def test_single_picks_lowest_session_uid_and_multi_serves_per_source(scene: bpy.types.Scene) -> None:
    """`single=True` finds the lowest `session_uid` holder, whatever the order of names. `single=False` makes distinct holders, and `blocks(source=)` lists those of one source."""
    multi = Ownership(kind=bpy.types.World, key="multi_world", persistence=Persistence.USED, single=False)
    other_scene = bpy.data.scenes.new("Other")
    first, second, third = (settled(multi.acquire("studio", partial(new_world, name), source=source)) for name, source in (("B", scene), ("A", scene), ("C", other_scene)))

    assert multi.find("studio", source=scene) == NOTHING
    assert {block for block, _ in multi.blocks("studio", source=scene)} == {first, second}
    assert [block for block, _ in multi.blocks("studio", source=other_scene)] == [third]

    single = Ownership(kind=bpy.types.World, key="multi_world", persistence=Persistence.USED)
    expected = min((first, second), key=lambda block: block.session_uid)
    assert single.find("studio", source=scene) == Some(expected)


def test_replace_remaps_users_preserves_name_and_refuses_unmarked_or_taken_name(scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """`replace` remaps users and reclaims the replaced block's name, refuses unmarked blocks (`ABSENT`), and refuses taken local names (`TAKEN`) while changing nothing."""
    worlds = Ownership(kind=bpy.types.World, key="rebuilt_world", persistence=Persistence.FAKE_USER)
    unmarked = settled(new_world("Unmarked"))
    refused(worlds.replace("studio", {unmarked: lambda: new_world("Replacement")}), Reason.ABSENT)

    original = settled(worlds.acquire("studio", lambda: new_world("OriginalWorld")))
    scene.world = original

    def build_replacement() -> Outcome[bpy.types.World]:
        fresh = settled(new_world("FreshCandidate"))
        fresh.color = (0.5, 0.25, 0.125)
        return Ok(fresh)

    (replaced,) = settled(worlds.replace("studio", {original: build_replacement}))
    assert replaced.name == "OriginalWorld"
    assert scene.world == replaced
    assert (replaced.color.r, replaced.color.g, replaced.color.b) == (0.5, 0.25, 0.125)
    assert worlds.find("studio") == Some(replaced)

    original_name = replaced.name
    library_path = detached_library()
    local_blocker = settled(new_world(original_name))
    assert bpy.ops.wm.link(directory=f"{library_path}/World/", filename=local_blocker.name) == {"FINISHED"}
    linked_holder = bpy.data.worlds[local_blocker.name, str(library_path)]
    library = linked_holder.library
    assert library is not None
    assert worlds.tag("studio", linked_holder).is_some()
    assert worlds.blocks("studio") == ()
    assert worlds.find("studio") == NOTHING
    refused(worlds.replace("studio", {linked_holder: lambda: new_world("UniqueBuilt")}), BlenderReason.TAKEN)
    assert linked_holder.library == library
    assert local_blocker.name == original_name
    assert {world.name for world in bpy.data.worlds} == {original_name}
    assert worlds.blocks("studio") == ()


def test_appended_scene_remaps_its_world_to_existing_singleton(registered: Registered, scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """Appending a scene must reuse the world already owned by the file."""
    worlds = Ownership(kind=bpy.types.World, key="merged_world", persistence=Persistence.FAKE_USER)
    namespace = registered((worlds,)).manifest.id
    scene.name = "Imported scene"
    scene_name = scene.name
    exported = settled(worlds.acquire(namespace, lambda: new_world("Exported world")))
    exported.color = (0.1, 0.2, 0.3)
    scene.world = exported
    exported_name = exported.name
    library = detached_library()
    local = settled(worlds.acquire(namespace, lambda: new_world("Local world")))
    local.color = (0.8, 0.7, 0.6)

    assert bpy.ops.wm.append(directory=f"{library}/Scene/", filename=scene_name) == {"FINISHED"}

    imported = bpy.data.scenes[scene_name]
    assert imported.world == local
    assert exported_name not in bpy.data.worlds
    assert local.color[:] == pytest.approx((0.8, 0.7, 0.6))


def test_removal_refuses_a_freed_block_before_any_other_goes() -> None:
    """Blender crashes on a freed data-block in `batch_remove`, as an undo leaves in the hands of a script."""
    freed, kept = settled(new_world("Freed")), settled(new_world("Kept"))
    bpy.data.worlds.remove(freed)
    refused(remove_ids((kept, freed)), BlenderReason.REFUSED)
    assert "Kept" in bpy.data.worlds


# --- [OVERRIDES]


def test_an_override_stays_owned_through_a_library_reload_a_rename_and_once_it_is_local(detached_library: Callable[[], Path]) -> None:
    """Blender rebuilds overrides from the library, without a property the library lacks and with every one it has, so a person's own override of a tagged character is never the tool's."""
    path = saved_cast(("Walker",), detached_library)
    own, other = character("Walker", path), character("Walker", path)
    assert CHARACTERS.blocks("studio") == ()
    settled(CHARACTERS.adopt("studio", own, slot=7))
    own.name, other.name = "Tool", "Person"

    bpy.data.libraries[0].reload()

    ((kept, tag),) = CHARACTERS.blocks("studio")
    assert (kept.name, tag.slot, CHARACTERS.tag("studio", kept)) == ("Tool", 7, Some(tag))
    kept.make_local()
    assert CHARACTERS.tag("studio", kept) == Some(tag)
    assert CHARACTERS.blocks("studio") == ((kept, tag),)


def test_characters_change_costume_together_and_one_purpose_goes_alone(detached_library: Callable[[], Path]) -> None:
    """Blender takes an override out without the objects it made for it. A swap that is refused puts every character back, and one that is done leaves nothing of the old ones."""
    path = saved_cast(("Walker", "Guest"), detached_library)
    seats = Ownership(kind=bpy.types.Collection, key="seat", persistence=Persistence.USED)
    walkers = tuple(settled(CHARACTERS.adopt("studio", character("Walker", path), slot=slot)) for slot in range(2))
    seated = settled(seats.adopt("studio", character("Walker", path)))
    before = [(held.name, tag.slot) for held, tag in CHARACTERS.blocks("studio")]

    refused(CHARACTERS.replace("studio", {walkers[0]: lambda: Ok(character("Guest", path)), walkers[1]: lambda: Error(Fault.of(Reason.ABSENT, "costume"))}), Reason.ABSENT)
    assert bodies() == ["Walker body"] * 3
    assert [(held.name, tag.slot) for held, tag in CHARACTERS.blocks("studio")] == before

    settled(CHARACTERS.replace("studio", dict.fromkeys(walkers, lambda: Ok(character("Guest", path)))))
    assert bodies() == ["Guest body", "Guest body", "Walker body"]
    assert [(held.name, tag.slot) for held, tag in CHARACTERS.blocks("studio")] == before

    settled(CHARACTERS.remove("studio"))
    assert bodies() == ["Walker body"]
    assert [held for held, _ in seats.blocks("studio")] == [seated]
