"""Mesh edits across mixed polygon sizes."""

import bpy
import numpy

from rasm.scene_editing.objects.geometry import shaped
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_mesh_updates_mixed_faces_and_preserves_attributes_for_vertex_edits(scene: bpy.types.Scene) -> None:
    """Coordinate changes must preserve attributes on the existing topology."""
    mesh = bpy.data.meshes.new("Mixed topology")
    scene.collection.objects.link(bpy.data.objects.new(mesh.name, mesh))
    vertices = numpy.array(((0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0), (2, 1, 0), (3, 1, 0)), dtype=numpy.float32)
    faces = ((0, 1, 2, 3), (1, 4, 2))

    settled(shaped(mesh, vertices, faces, edges=((4, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == faces
    assert {tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose} == {(4, 5)}

    mesh.polygons[0].use_smooth = True
    moved = numpy.add(vertices, (1.0, 2.0, 3.0))
    settled(shaped(mesh, moved.astype(numpy.float32), faces, edges=((5, 4),)))
    assert mesh.polygons[0].use_smooth
    numpy.testing.assert_array_equal([vertex.co.to_tuple() for vertex in mesh.vertices], moved)

    rewound = (faces[0], (1, 2, 4))
    settled(shaped(mesh, vertices, rewound, edges=((3, 5),)))
    assert tuple(tuple(face.vertices) for face in mesh.polygons) == rewound
    assert {tuple(sorted(edge.vertices)) for edge in mesh.edges if edge.is_loose} == {(3, 5)}
