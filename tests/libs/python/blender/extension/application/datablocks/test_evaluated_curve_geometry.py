"""Curve geometry across dependency graph evaluations."""

from collections.abc import Callable

import bpy
import numpy

from rasm.datablocks.evaluation.geometry import Geometry
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_evaluated_curves_keep_topology_and_attributes_after_reevaluation(linked: Callable[[bpy.types.Curves], bpy.types.Object]) -> None:
    """A second evaluation must preserve the captured curves and their attributes."""
    hair = bpy.data.hair_curves.new("Curve Geometry")
    hair.add_curves((2, 3))
    positions = ((0, 0, 0), (2, 0, -1), (0, 1, 2), (1, 4, 0), (-1, 3, 1))
    hair.position_data.foreach_set("vector", numpy.asarray(positions, dtype=numpy.float32).ravel())
    weight = hair.attributes.new("weight", "FLOAT", "CURVE")
    assert isinstance(weight, bpy.types.FloatAttribute)
    weight.data.foreach_set("value", numpy.asarray((0.25, 0.75), dtype=numpy.float32))
    enabled = hair.attributes.new("enabled", "BOOLEAN", "POINT")
    assert isinstance(enabled, bpy.types.BoolAttribute)
    enabled.data.foreach_set("value", numpy.asarray((True, False, True, True, False)))
    source = linked(hair)
    graph = bpy.context.evaluated_depsgraph_get()

    copied = settled(Geometry.of(source, graph, attributes=("position", "weight", "enabled", "weight"))).components["CURVE"]
    hair.remove_curves()
    graph.update()

    columns = copied.attributes
    assert [(name, column.domain, column.data_type) for name, column in columns.items()] == [("position", "POINT", "FLOAT_VECTOR"), ("weight", "CURVE", "FLOAT"), ("enabled", "POINT", "BOOLEAN")]
    numpy.testing.assert_array_equal(columns["position"].values, positions)
    numpy.testing.assert_array_equal(copied.offsets, (0, 2, 5))
    numpy.testing.assert_array_equal(columns["weight"].values, (0.25, 0.75))
    numpy.testing.assert_array_equal(columns["enabled"].values, (True, False, True, True, False))
