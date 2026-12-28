"""Collections, meshes and object states written through Blender's own data."""

from contextlib import ExitStack

import bpy
from mathutils import Matrix
import numpy
import pytest
from rasm.datablocks.evaluation.overrides import dynamic_overrides

from rasm.datablocks.animation.curves import animate, Animation, Keyframes
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects.collections import change_members, collection_entries, create_collection, duplicate_collection, group_objects, order_members, remove_collection, ungroup_collection
from rasm.datablocks.objects.creation import acquire_object
from rasm.datablocks.objects.geometry import bound_corners, write_mesh
from rasm.datablocks.objects.state import ObjectState, StackEntry
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def box(scene: bpy.types.Scene) -> bpy.types.Object:
    """Stand an empty mesh object in the scene."""
    item = bpy.data.objects.new("Box", bpy.data.meshes.new("Box"))
    scene.collection.objects.link(item)
    return item


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_duplicated_collection_points_at_its_own_copies_and_leaves_the_first_alone(scene: bpy.types.Scene) -> None:
    """Parents and custom properties inside the copy name copies, the copy stands behind the first collection, and removing it takes only what it holds alone."""
    parent = settled(create_collection("Crowd", parent=scene.collection))
    child = settled(create_collection("Props", parent=parent))
    mesh = bpy.data.meshes.new("Body")
    a, b = bpy.data.objects.new("Body", mesh), bpy.data.objects.new("Hat", None)
    b.parent = a
    a["hat"] = b
    parent.objects.link(a)
    child.objects.link(b)

    copied = settled(duplicate_collection(parent, scene.collection, copies=frozenset({bpy.types.Mesh})))
    ((copied_a,), (copied_child,)) = copied.objects, copied.children
    (copied_b,) = copied_child.objects
    assert copied_a.data not in {mesh, None}
    assert copied_b.parent == copied_a
    assert copied_a["hat"] == copied_b
    assert (b.parent, a["hat"]) == (a, b)
    assert tuple(item for item in scene.collection.children if item in {parent, copied}) == (parent, copied)

    loose = bpy.data.objects.new("Loose", None)
    copied.objects.link(loose)
    names = copied.name, copied_child.name
    settled(remove_collection(copied))
    assert not set(names) & set(bpy.data.collections.keys())
    assert "Loose" not in bpy.data.objects
    assert a in parent.objects.values()

    detached, count = settled(create_collection("Detached")), len(bpy.data.collections)
    refused(duplicate_collection(detached, scene.collection), Reason.ABSENT)
    assert len(bpy.data.collections) == count


def test_a_closed_scope_puts_members_back_in_their_place(scene: bpy.types.Scene) -> None:
    """Members swapped in one call come back with the Outliner index each had."""
    home = settled(create_collection("Home", parent=scene.collection))
    first, second, third = (bpy.data.objects.new(name, None) for name in ("First", "Second", "Third"))
    settled(change_members(home, link=(first, second)))
    settled(order_members(home, {second: 0, first: 1}))

    with ExitStack() as scope:
        assert settled(change_members(home, link=(second, third), unlink=(first,), scope=scope)) == (first, third)
        assert set(home.objects) == {second, third}
    assert {item: entry.sort_index for item, entry in collection_entries(home).items()} == {second: 0, first: 1}

    group = settled(group_objects((first, second), scene, "Pair"))
    assert group in home.children.values()
    settled(change_members(home, unlink=(first,)))
    settled(ungroup_collection(group))
    assert first in home.objects.values()


def test_a_mesh_keeps_its_attributes_while_only_coordinates_change(box: bpy.types.Object) -> None:
    """Faces of mixed sizes and loose edges are written once, moved in place, and rebuilt when the topology is another."""
    mesh = box.data
    assert isinstance(mesh, bpy.types.Mesh)
    vertices = numpy.array(((0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (2, 1, 0), (3, 1, 0)), dtype=numpy.float64)
    faces = ((0, 1, 2, 3), (1, 4, 2))

    assert settled(write_mesh(mesh, vertices, faces, edges=((4, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == faces
    assert {tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose} == {(4, 5)}
    assert not settled(write_mesh(mesh, vertices, faces, edges=((5, 4),)))

    mesh.polygons[0].use_smooth = True
    moved = numpy.add(vertices, (1.0, 2.0, 3.0))
    assert settled(write_mesh(mesh, moved, faces, edges=((5, 4),)))
    assert mesh.polygons[0].use_smooth
    numpy.testing.assert_array_equal([vertex.co.to_tuple() for vertex in mesh.vertices], moved)
    numpy.testing.assert_array_equal(bound_corners((box,), bpy.context.evaluated_depsgraph_get()).max(axis=0), moved.max(axis=0))

    rewound = (faces[0], (1, 2, 4))
    settled(write_mesh(mesh, vertices, rewound, edges=((3, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == rewound
    assert {tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose} == {(3, 5)}

    refused(write_mesh(mesh, vertices, ((0, 1, 6),)), Reason.OUTSIDE)
    assert len(mesh.polygons) == len(rewound)


def test_a_new_entry_of_a_stack_starts_without_the_animation_of_the_one_it_replaces(scene: bpy.types.Scene, box: bpy.types.Object) -> None:
    """Blender keeps the F-curve of a removed modifier for the next of its name, and an object state clears it."""
    settled(ObjectState(modifiers={"Bend": StackEntry(kind="WAVE", values={"height": 1.0}), "Last": StackEntry(kind="TRIANGULATE")}).apply(box))
    settled(animate(((box, Animation(path='modifiers["Bend"].height', source=Keyframes(frames=(1.0, 9.0), values=(1.0, 5.0)))),)))

    prior = settled(ObjectState(modifiers={"Last": StackEntry(kind="TRIANGULATE"), "Bend": StackEntry(kind="SOLIDIFY", values={"thickness": 0.5})}).apply(box))
    assert [(modifier.name, modifier.type) for modifier in box.modifiers] == [("Last", "TRIANGULATE"), ("Bend", "SOLIDIFY")]
    assert set(prior) == {'modifiers["Bend"].thickness'}
    settled(ObjectState(modifiers={"Bend": StackEntry(kind="WAVE", values={"height": 2.0})}).apply(box))
    scene.frame_set(9)
    wave = box.modifiers["Bend"]
    assert isinstance(wave, bpy.types.WaveModifier)
    assert wave.height == pytest.approx(2.0)


def test_an_object_state_places_below_a_parent_and_refuses_a_loop_before_it_writes(scene: bpy.types.Scene, box: bpy.types.Object) -> None:
    """The placement is in the parent's space, and an object below its own child is refused with nothing written."""
    rig = bpy.data.objects.new("Rig", None)
    scene.collection.objects.link(rig)
    rig.location = (0.0, 0.0, 5.0)
    settled(ObjectState(values={"parent": rig, "pass_index": 3}, placement=Matrix.Translation((1.0, 0.0, 0.0))).apply(box))
    scene.view_layers[0].update()
    assert (box.parent, box.pass_index) == (rig, 3)
    assert box.matrix_world.translation.to_tuple() == pytest.approx((1.0, 0.0, 5.0))

    refused(ObjectState(values={"parent": box, "pass_index": 7}).apply(rig), Reason.OUTSIDE)
    assert (rig.parent, rig.pass_index) == (None, 0)


def test_an_owned_object_unlinked_everywhere_comes_back_into_the_scene(scene: bpy.types.Scene) -> None:
    """The second call finds the object the first one made, and links it again after someone took it out."""
    owners = Ownership(kind=bpy.types.Object, key="marker", persistence=Persistence.USED), Ownership(kind=bpy.types.Mesh, key="marker", persistence=Persistence.USED)
    item, mesh = settled(acquire_object(owners, "Marker", lambda: bpy.data.meshes.new("Marker"), scene.collection, "studio"))
    item.use_fake_user = True
    scene.collection.objects.unlink(item)

    assert settled(acquire_object(owners, "Marker", lambda: bpy.data.meshes.new("Marker"), scene.collection, "studio")) == (item, mesh)
    assert item in scene.collection.objects.values()


def test_overrides_change_what_a_layer_evaluates_and_not_the_data(scene: bpy.types.Scene, box: bpy.types.Object) -> None:
    """The evaluated object moves inside the scope alone, and the scene has no override afterwards."""
    with dynamic_overrides(scene.view_layers[0], {box: {"location": (4.0, 0.0, 0.0)}}) as evaluated:
        assert box.evaluated_get(settled(evaluated)).matrix_world.translation.x == pytest.approx(4.0)
        assert box.location.x == pytest.approx(0.0)
    assert scene.dynamic_override is None
