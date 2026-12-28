"""Collections, meshes and object states written through Blender's own data."""

from contextlib import ExitStack

import bpy
from mathutils import Matrix
import numpy
import pytest

from rasm.datablocks.animation.curves import animate, Animation, Keyframes
from rasm.datablocks.evaluation.depsgraph import dynamic_overrides
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects.collections import change_members, collection_entries, copy_collection, create_collection, remove_collection
from rasm.datablocks.objects.creation import acquire_object
from rasm.datablocks.objects.meshes import write_mesh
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


def test_a_duplicated_collection_points_at_its_own_copies_and_goes_alone(scene: bpy.types.Scene) -> None:
    """Blender copies a data-block with its pointers to the first ones. Parents and custom properties inside the copy name copies, and removing it leaves the first collection whole."""
    parent = settled(create_collection("Crowd", parent=scene.collection))
    child = settled(create_collection("Props", parent=parent))
    a, b = bpy.data.objects.new("Body", bpy.data.meshes.new("Body")), bpy.data.objects.new("Hat", None)
    b.parent = a
    a["hat"] = b
    parent.objects.link(a)
    child.objects.link(b)

    copied = settled(copy_collection(parent, parent=scene.collection, copies=(bpy.types.Collection, bpy.types.Object, bpy.types.Mesh)))
    ((copied_a,), (copied_child,)) = copied.objects, copied.children
    (copied_b,) = copied_child.objects
    assert copied_a.data not in {a.data, None}
    assert (copied_b.parent, copied_a["hat"]) == (copied_a, copied_b)
    assert (b.parent, a["hat"]) == (a, b)

    copied.objects.link(bpy.data.objects.new("Loose", None))
    copied.objects.link(b)
    settled(remove_collection(copied))
    assert set(bpy.data.collections) == {parent, child}
    assert set(bpy.data.objects) == {a, b}


def test_a_closed_scope_puts_members_back_in_their_place(scene: bpy.types.Scene) -> None:
    """Blender forgets where the Outliner showed a member it unlinks."""
    home = settled(create_collection("Home", parent=scene.collection))
    first, second, third = (bpy.data.objects.new(name, None) for name in ("First", "Second", "Third"))
    settled(change_members(home, link=(first, second), entries={second: {"sort_index": 0}, first: {"sort_index": 1}}))

    with ExitStack() as scope:
        assert settled(change_members(home, link=(second, third), unlink=(first,), scope=scope)) == (first, third)
        assert set(home.objects) == {second, third}
    assert {item: entry.sort_index for item, entry in collection_entries(home).items()} == {second: 0, first: 1}


def test_a_mesh_keeps_its_shading_while_only_coordinates_change(box: bpy.types.Object) -> None:
    """Faces of mixed sizes and a loose edge move in place, and are built again when their vertices are others. Blender crashes on an index past the last vertex."""
    mesh = box.data
    assert isinstance(mesh, bpy.types.Mesh)
    vertices = numpy.array(((0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (2, 1, 0), (3, 1, 0)), dtype=numpy.float64)
    moved, faces, rewound = numpy.add(vertices, (1.0, 2.0, 3.0)), ((0, 1, 2, 3), (1, 4, 2)), ((0, 1, 2, 3), (1, 2, 4))

    assert settled(write_mesh(mesh, vertices, faces, edges=((4, 5),)))
    mesh.polygons[0].use_smooth = True
    assert not settled(write_mesh(mesh, vertices, faces, edges=((5, 4),)))
    assert settled(write_mesh(mesh, moved, faces, edges=((5, 4),)))
    assert mesh.polygons[0].use_smooth
    numpy.testing.assert_array_equal([vertex.co.to_tuple() for vertex in mesh.vertices], moved)

    assert settled(write_mesh(mesh, moved, rewound, edges=((3, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == rewound
    assert [tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose] == [(3, 5)]
    refused(write_mesh(mesh, moved, ((0, 1, 6),)), Reason.OUTSIDE)
    assert len(mesh.polygons) == len(rewound)


def test_a_new_entry_of_a_stack_starts_without_the_animation_of_the_one_it_replaces(scene: bpy.types.Scene, box: bpy.types.Object) -> None:
    """Blender keeps the F-curve of a removed modifier for the next of its name, and an object state clears it."""
    settled(ObjectState(modifiers={"Bend": StackEntry(kind="WAVE", values={"height": 1.0}), "Last": StackEntry(kind="TRIANGULATE")}).apply(box))
    settled(animate(((box, Animation(path='modifiers["Bend"].height', source=Keyframes(frames=(1.0, 9.0), values=(1.0, 5.0)))),)))

    settled(ObjectState(modifiers={"Last": StackEntry(kind="TRIANGULATE"), "Bend": StackEntry(kind="SOLIDIFY")}).apply(box))
    assert [(modifier.name, modifier.type) for modifier in box.modifiers] == [("Last", "TRIANGULATE"), ("Bend", "SOLIDIFY")]
    settled(ObjectState(modifiers={"Bend": StackEntry(kind="WAVE", values={"height": 2.0})}).apply(box))
    scene.frame_set(9)
    wave = box.modifiers["Bend"]
    assert isinstance(wave, bpy.types.WaveModifier)
    assert wave.height == 2.0


def test_an_object_state_places_below_a_parent_and_refuses_a_loop_before_it_writes(scene: bpy.types.Scene, box: bpy.types.Object) -> None:
    """The placement is in the parent's space. Blender clears a parent below its own child without an error."""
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
    scene.collection.objects.unlink(item)

    assert settled(acquire_object(owners, "Marker", lambda: bpy.data.meshes.new("Marker"), scene.collection, "studio")) == (item, mesh)
    assert item in scene.collection.objects.values()


def test_overrides_change_what_a_layer_evaluates_and_not_the_data(scene: bpy.types.Scene, box: bpy.types.Object) -> None:
    """The evaluated object moves inside the scope alone, and the scene has no override afterwards."""
    with dynamic_overrides(scene.view_layers[0], {box: {"location": (4.0, 0.0, 0.0)}}) as evaluated:
        assert box.evaluated_get(settled(evaluated)).matrix_world.translation.x == pytest.approx(4.0)
        assert box.location.x == 0.0
    assert scene.dynamic_override is None
