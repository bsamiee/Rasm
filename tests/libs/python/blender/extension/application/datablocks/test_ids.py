"""Data-blocks found again after undo, a rename, a saved file and a library reload, and the ones a tool owns."""

from collections.abc import Callable
from pathlib import Path

import bpy
from expression import NOTHING, Some

from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName, IdReference
from rasm.datablocks.ids.scopes import Scenes
from rasm.records.faults import Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def new_world(name: str) -> Outcome[bpy.types.World]:
    """Make a world Blender names itself when the name is taken."""
    return bpy_call(name, bpy.data.worlds.new, name)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [REFERENCES]


def test_a_reference_survives_undo_and_ends_with_its_data_block(scene: bpy.types.Scene) -> None:
    """Undo frees what a script holds. A tree inside a material is found through the material, and goes with it."""
    item, material = bpy.data.objects.new("Walker", None), bpy.data.materials.new("Skin")
    scene.collection.objects.link(item)
    assert material.node_tree is not None
    walker, skin = IdReference[bpy.types.ID].of(item), IdReference[bpy.types.ID].of(material.node_tree)

    assert bpy.ops.ed.undo_push(message="Before move") == {"FINISHED"}
    item.location.x = 7.0
    assert bpy.ops.ed.undo_push(message="Moved") == {"FINISHED"}
    assert bpy.ops.ed.undo() == {"FINISHED"}

    item, material = bpy.data.objects["Walker"], bpy.data.materials["Skin"]
    assert item.location.x == 0.0
    assert IdReference.live((walker, skin)) == {walker: item, skin: material.node_tree}
    bpy.data.materials.remove(material)
    assert settled(walker.resolve()) == item
    refused(skin.resolve(), Reason.ABSENT)


def test_a_linked_data_block_is_told_from_a_local_namesake_and_found_after_its_library_reloads(detached_library: Callable[[], Path]) -> None:
    """Blender gives a linked data-block a new `session_uid` at each load of its library, and frees the old one."""
    settled(new_world("Dusk")).use_fake_user = True
    path = detached_library()
    local = settled(new_world("Dusk"))
    assert bpy.ops.wm.link(directory=f"{path}/World/", filename="Dusk") == {"FINISHED"}
    linked = bpy.data.worlds["Dusk", str(path)]
    linked.use_fake_user = True
    assert linked.library is not None
    assert [IdName.of(world).resolve(bpy.types.World) for world in (local, linked)] == [Some(local), Some(linked)]
    reference, before = IdReference.of(linked), linked.session_uid

    linked.library.reload()

    current = bpy.data.worlds["Dusk", str(path)]
    assert current.session_uid != before
    assert settled(reference.resolve()) == current
    assert IdReference.live((reference,)) == {reference: current}


def test_every_scene_leaves_out_the_ones_a_tool_keeps_for_itself(scene: bpy.types.Scene) -> None:
    """A preview scene is runtime data, which no command on the scenes of a file reaches."""
    bpy.data.scenes.new("Preview").is_runtime_data = True
    assert settled(Scenes().owners(bpy.context)) == (scene,)


# --- [OWNERSHIP]


def test_a_saved_file_keeps_what_each_persistence_says(scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """A runtime block goes with the session, a used one with its last user, and one with a fake user is found again in place of a new one."""
    kinds = {held: Ownership(kind=bpy.types.World, key=held.name.lower(), persistence=held) for held in Persistence}
    for held, worlds in kinds.items():
        settled(worlds.acquire("studio", lambda name=held.name: new_world(name)))
    scene.world = settled(Ownership(kind=bpy.types.World, key="shown", persistence=Persistence.USED).acquire("studio", lambda: new_world("Shown")))

    blend_file.reload()

    assert {world.name for world in bpy.data.worlds} == {"FAKE_USER", "Shown"}
    assert settled(kinds[Persistence.FAKE_USER].acquire("studio", lambda: new_world("Another"))).name == "FAKE_USER"
    assert "Another" not in bpy.data.worlds


def test_removal_takes_the_blocks_of_one_purpose_and_source(scene: bpy.types.Scene) -> None:
    """Blocks of another source, of another purpose and of nobody stay, and `unused` keeps those a scene shows."""
    skies = Ownership(kind=bpy.types.World, key="sky", persistence=Persistence.USED, single=False)
    other = bpy.data.scenes.new("Other")
    settled(new_world("Hand made"))
    settled(Ownership(kind=bpy.types.World, key="backdrop", persistence=Persistence.USED).acquire("studio", lambda: new_world("Backdrop")))
    scene.world = settled(skies.acquire("studio", lambda: new_world("Shown"), source=scene))
    settled(skies.acquire("studio", lambda: new_world("Spare"), source=scene))
    settled(skies.acquire("studio", lambda: new_world("Elsewhere"), source=other))

    assert settled(skies.remove("studio", source=scene, unused=True)) == 1
    assert {world.name for world in bpy.data.worlds} == {"Hand made", "Backdrop", "Shown", "Elsewhere"}
    assert settled(skies.remove("studio", source=scene)) == 1
    assert {world.name for world in bpy.data.worlds} == {"Hand made", "Backdrop", "Elsewhere"}


def test_removal_refuses_a_freed_block_before_any_other_goes() -> None:
    """Blender crashes on a freed data-block in `batch_remove`, as an undo leaves in the hands of a script."""
    freed, kept = settled(new_world("Freed")), settled(new_world("Kept"))
    bpy.data.worlds.remove(freed)
    refused(remove_ids((kept, freed)), BlenderReason.REFUSED)
    assert "Kept" in bpy.data.worlds


def test_a_replacement_takes_name_tag_and_users_or_changes_nothing(scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """A new world stands in for the held one. A taken name refuses it and leaves no new world behind."""
    worlds = Ownership(kind=bpy.types.World, key="sky", persistence=Persistence.FAKE_USER)
    original = settled(worlds.acquire("studio", lambda: new_world("Sky")))
    scene.world = original
    refused(worlds.replace("studio", settled(new_world("Hand made")), lambda: new_world("Fresh")), Reason.ABSENT)

    replaced = settled(worlds.replace("studio", original, lambda: new_world("Fresh")))
    assert (replaced.name, scene.world, worlds.find("studio")) == ("Sky", replaced, Some(replaced))
    assert {world.name for world in bpy.data.worlds} == {"Hand made", "Sky"}

    path = detached_library()
    settled(new_world("Sky"))
    assert bpy.ops.wm.link(directory=f"{path}/World/", filename="Sky") == {"FINISHED"}
    assert worlds.find("studio") == NOTHING
    refused(worlds.replace("studio", bpy.data.worlds["Sky", str(path)], lambda: new_world("Fresh")), BlenderReason.TAKEN)
    assert "Fresh" not in bpy.data.worlds


def test_an_override_stays_owned_through_a_library_reload(scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """Blender rebuilds overrides from the library, without a property the library lacks and with every one it has, so a person's own override of a tagged character is never the tool's."""
    characters = Ownership(kind=bpy.types.Collection, key="character", persistence=Persistence.USED)
    walker = settled(characters.acquire("studio", lambda: bpy_call("Walker", bpy.data.collections.new, "Walker")))
    walker.objects.link(bpy.data.objects.new("Body", bpy.data.meshes.new("Body")))
    scene.collection.children.link(walker)
    path = detached_library()
    assert bpy.ops.wm.link(directory=f"{path}/Collection/", filename="Walker") == {"FINISHED"}
    linked = bpy.data.collections["Walker", str(path)]
    shot = bpy.context.scene
    assert shot is not None
    assert linked.library is not None
    assert characters.blocks("studio") == ()

    own, other = (linked.override_hierarchy_create(shot, shot.view_layers[0]) for _ in range(2))
    assert isinstance(own, bpy.types.Collection)
    assert isinstance(other, bpy.types.Collection)
    own.name, other.name = "Tool", "Person"
    settled(characters.adopt("studio", own, source=shot))

    linked.library.reload()

    ((kept, tag),) = characters.blocks("studio")
    assert (kept.name, tag.source) == ("Tool", shot)
    settled(characters.remove("studio"))
    assert {collection.name for collection in bpy.data.collections if collection.library is None} == {"Person"}
    assert len([item for item in bpy.data.objects if item.override_library is not None]) == 1


def test_an_appended_scene_reuses_the_world_this_file_owns(registered: Registered, scene: bpy.types.Scene, detached_library: Callable[[], Path]) -> None:
    """An import brings no second copy of a block the file holds one of."""
    worlds = Ownership(kind=bpy.types.World, key="sky", persistence=Persistence.FAKE_USER)
    namespace = registered((worlds,)).manifest.id
    scene.name = "Imported scene"
    scene.world = settled(worlds.acquire(namespace, lambda: new_world("Exported world")))
    library = detached_library()
    local = settled(worlds.acquire(namespace, lambda: new_world("Local world")))

    assert bpy.ops.wm.append(directory=f"{library}/Scene/", filename="Imported scene") == {"FINISHED"}

    assert bpy.data.scenes["Imported scene"].world == local
    assert "Exported world" not in bpy.data.worlds
