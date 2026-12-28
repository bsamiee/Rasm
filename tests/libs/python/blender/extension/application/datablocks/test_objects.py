"""Meshes, collections and object states written through Blender's own data."""

import bpy
import numpy

from rasm.datablocks.animation.curves import animate, Animation, Keyframes
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects.collections import create_collection, remove_collection
from rasm.datablocks.objects.creation import acquire_object
from rasm.datablocks.objects.meshes import write_mesh
from rasm.datablocks.objects.state import ObjectState, StackEntry
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_mesh_updates_mixed_faces_and_preserves_attributes_for_vertex_edits(scene: bpy.types.Scene) -> None:
    """Coordinate changes must preserve attributes on the existing topology. An index past the last vertex, on which Blender crashes, is refused with the mesh as it was."""
    mesh = bpy.data.meshes.new("Mixed topology")
    scene.collection.objects.link(bpy.data.objects.new(mesh.name, mesh))
    vertices = numpy.array(((0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (2, 1, 0), (3, 1, 0)), dtype=numpy.float32)
    faces = ((0, 1, 2, 3), (1, 4, 2))

    settled(write_mesh(mesh, vertices, faces, edges=((4, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == faces
    assert {tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose} == {(4, 5)}

    mesh.polygons[0].use_smooth = True
    moved = numpy.add(vertices, (1.0, 2.0, 3.0))
    settled(write_mesh(mesh, moved.astype(numpy.float32), faces, edges=((5, 4),)))
    assert mesh.polygons[0].use_smooth
    numpy.testing.assert_array_equal([vertex.co.to_tuple() for vertex in mesh.vertices], moved)

    rewound = (faces[0], (1, 2, 4))
    settled(write_mesh(mesh, vertices, rewound, edges=((3, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == rewound
    assert {tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose} == {(3, 5)}

    refused(write_mesh(mesh, vertices, ((0, 1, 6),)), Reason.OUTSIDE)
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == rewound


def test_a_removed_collection_takes_an_object_only_a_removed_one_points_at(scene: bpy.types.Scene) -> None:
    """A custom property counts as a user, so the hat is free once the body is gone. What another collection shows stays."""
    crowd = settled(create_collection("Crowd", parent=scene.collection))
    body, hat, sun = (bpy.data.objects.new(name, None) for name in ("Body", "Hat", "Sun"))
    body["hat"], body["light"] = hat, sun
    for item in (body, hat, sun):
        crowd.objects.link(item)
    scene.collection.objects.link(sun)

    settled(remove_collection(crowd))

    assert not bpy.data.collections
    assert tuple(bpy.data.objects) == (sun,)


def test_a_new_entry_of_a_stack_starts_without_the_animation_of_the_one_it_replaces(scene: bpy.types.Scene) -> None:
    """Blender keeps the F-curve of a removed modifier for the next of its name, and an object state clears it."""
    box = bpy.data.objects.new("Box", bpy.data.meshes.new("Box"))
    scene.collection.objects.link(box)
    settled(ObjectState(modifiers={"Bend": StackEntry(kind="WAVE", values={"height": 1.0}), "Last": StackEntry(kind="TRIANGULATE")}).apply(box))
    settled(animate(((box, Animation(path='modifiers["Bend"].height', source=Keyframes(frames=(1.0, 9.0), values=(1.0, 5.0)))),)))

    settled(ObjectState(modifiers={"Last": StackEntry(kind="TRIANGULATE"), "Bend": StackEntry(kind="SOLIDIFY")}).apply(box))
    assert [(modifier.name, modifier.type) for modifier in box.modifiers] == [("Last", "TRIANGULATE"), ("Bend", "SOLIDIFY")]
    settled(ObjectState(modifiers={"Bend": StackEntry(kind="WAVE", values={"height": 2.0})}).apply(box))
    scene.frame_set(9)
    wave = box.modifiers["Bend"]
    assert isinstance(wave, bpy.types.WaveModifier)
    assert wave.height == 2.0


def test_an_owned_object_unlinked_everywhere_comes_back_into_the_scene(scene: bpy.types.Scene) -> None:
    """The second call finds the object the first one made, and links it again after someone took it out."""
    owners = Ownership(kind=bpy.types.Object, key="marker", persistence=Persistence.USED), Ownership(kind=bpy.types.Mesh, key="marker", persistence=Persistence.USED)
    item, mesh = settled(acquire_object(owners, "Marker", lambda: bpy.data.meshes.new("Marker"), scene.collection, "studio"))
    scene.collection.objects.unlink(item)

    assert settled(acquire_object(owners, "Marker", lambda: bpy.data.meshes.new("Marker"), scene.collection, "studio")) == (item, mesh)
    assert item in scene.collection.objects.values()
