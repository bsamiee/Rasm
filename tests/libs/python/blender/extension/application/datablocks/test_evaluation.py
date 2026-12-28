"""Evaluated geometry and instances copied out of a dependency graph."""

from collections.abc import Callable

import bpy
import numpy

from rasm.datablocks.evaluation.depsgraph import ObjectInstances
from rasm.datablocks.evaluation.geometry import Geometry
from rasm.datablocks.ids.references import IdReference
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_curves_read_with_their_points_and_the_domain_of_each_attribute(linked: Callable[[bpy.types.Curves], bpy.types.Object]) -> None:
    """A curve of two points and one of three share one array, beside a number for each curve and a flag for each point."""
    hair = bpy.data.hair_curves.new("Hair")
    hair.add_curves((2, 3))
    positions, weights, flags = ((0, 0, 0), (2, 0, -1), (0, 1, 2), (1, 4, 0), (-1, 3, 1)), (0.25, 0.75), (True, False, True, True, False)
    hair.position_data.foreach_set("vector", numpy.asarray(positions, dtype=numpy.float32).ravel())
    weight = hair.attributes.new("weight", "FLOAT", "CURVE")
    assert isinstance(weight, bpy.types.FloatAttribute)
    weight.data.foreach_set("value", numpy.asarray(weights, dtype=numpy.float32))
    enabled = hair.attributes.new("enabled", "BOOLEAN", "POINT")
    assert isinstance(enabled, bpy.types.BoolAttribute)
    enabled.data.foreach_set("value", numpy.asarray(flags))

    curves = settled(Geometry.of(linked(hair), bpy.context.evaluated_depsgraph_get(), attributes=("position", "weight", "enabled"))).components["CURVE"]

    numpy.testing.assert_array_equal(curves.attributes["position"].values, positions)
    numpy.testing.assert_array_equal(curves.offsets, (0, 2, 5))
    held = {name: (column.domain, column.data_type, tuple(column.values)) for name, column in curves.attributes.items() if name != "position"}
    assert held == {"weight": ("CURVE", "FLOAT", weights), "enabled": ("POINT", "BOOLEAN", flags)}


def test_a_crowd_reads_as_arrays_that_outlast_the_graph(linked: Callable[[bpy.types.Mesh], bpy.types.Object]) -> None:
    """Every instance has the matrix and identity Blender gives it while iterating, and the instancer's own geometry places the same copies."""
    ground, walker = bpy.data.meshes.new("Crowd"), bpy.data.meshes.new("Walker")
    ground.from_pydata(((0.0, 0.0, 0.0), (3.0, 0.0, 0.0), (3.0, 2.0, 0.0), (0.0, 2.0, 1.0)), (), ((0, 1, 2, 3),))
    walker.from_pydata(((0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 0.0, 2.0)), (), ((0, 1, 2),))
    crowd, placed = linked(ground), linked(walker)
    crowd.location, crowd.rotation_euler.z, placed.parent, placed.location = (0.0, 5.0, 0.0), 0.5, crowd, (0.0, 0.0, 0.25)
    crowd.instance_type = "VERTS"
    depsgraph = bpy.context.evaluated_depsgraph_get()

    drawn = ObjectInstances.of(depsgraph)
    native = [([list(row.to_tuple()) for row in item.matrix_world], list(item.persistent_id), item.is_instance) for item in depsgraph.object_instances]
    geometry = settled(Geometry.of(crowd, depsgraph))
    crowd.instance_type = "NONE"
    depsgraph.update()

    assert [(matrix, row, index >= 0) for matrix, row, index in zip(drawn.matrix_world.tolist(), drawn.persistent_id.tolist(), drawn.instancer_indices, strict=True)] == native
    copies = drawn.matrix_world[drawn.instancer_indices >= 0]
    assert len(copies) == 4
    assert {drawn.instancers[index] for index in drawn.instancer_indices if index >= 0} == {(IdReference.of(crowd), None)}
    (root, world), (copied, transforms) = geometry.realized()
    assert (root, world.shape, copied) == (geometry, (1, 4, 4), IdReference.of(placed))
    numpy.testing.assert_allclose(transforms, copies, atol=1e-5)
