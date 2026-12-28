"""Collection trees copied with their pointers, wrapped around objects, and removed."""

import bpy

from rasm.datablocks.collections import copy_collection, create_collection, remove_collection
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_collections_duplicated_remaps_pointers_and_preserves_order(scene: bpy.types.Scene) -> None:
    """Copy a collection tree with the RNA and IDProperty pointers inside it, stand the copy behind the first one, and leave that one whole once a wrapper around its member and the copy are gone."""
    parent = settled(create_collection("RootCol", parent=scene.collection))
    child = settled(create_collection("SubCol", parent=parent))
    mesh = bpy.data.meshes.new("DupMesh")
    a, b = bpy.data.objects.new("ObjA", mesh), bpy.data.objects.new("ObjB", None)
    b.parent = a
    a["linked_peer"] = b
    parent.objects.link(a)
    child.objects.link(b)

    copied = settled(copy_collection(parent, parent=scene.collection, copies=(bpy.types.Collection, bpy.types.Object, bpy.types.Mesh)))
    ((copied_a,), (copied_child,)) = copied.objects, copied.children
    (copied_b,) = copied_child.objects
    assert copied_a != a
    assert copied_a.data != mesh
    assert copied_b.parent == copied_a
    assert copied_a["linked_peer"] == copied_b
    assert tuple(item for item in scene.collection.children if item in {parent, copied}) == (parent, copied)
    assert b.parent == a
    assert a["linked_peer"] == b

    wrapper = settled(create_collection("Wrapped object", parent=scene.collection, members=(a,)))
    assert tuple(wrapper.objects) == (a,)
    settled(remove_collection(wrapper, keep_members=True))
    assert a.name in parent.objects

    copied.objects.link(bpy.data.objects.new("Unreferenced member", None))
    settled(remove_collection(copied))
    assert set(bpy.data.collections) == {parent, child}
    assert set(bpy.data.objects) == {a, b}
    assert a in parent.objects.values()
    assert b in child.objects.values()
