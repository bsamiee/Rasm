"""Broadcast caller columns on an explicit Geometry Nodes point domain."""

import bpy
import numpy
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields

from rasm.addons.addon import Addon
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_sampled_broadcasts_scalars_and_vectors_without_losing_native_integers(addon: Addon) -> None:
    """Broadcast singleton inputs across an explicit point domain without truncating integers."""
    size = 4
    exact_integer = 2**24 + 1
    integer = bpy.types.NodeSocketInt
    vector = bpy.types.NodeSocketVector
    index = Expr(kind=bpy.types.GeometryNodeInputIndex, socket="Index", socket_type=integer)
    values, integers, directions, indices = settled(
        evaluate_fields(
            addon.manifest.id,
            {"offset": 3.0, ".sampled_0": [exact_integer], "direction": (1.0, -2.0, 3.0)},
            named_attribute("offset") + 0.5,
            named_attribute(".sampled_0", integer),
            named_attribute("direction", vector),
            index,
            native=True,
            column_types={"direction": vector},
            size=size,
        )
    )

    numpy.testing.assert_array_equal(values, numpy.full(size, 3.5, dtype=numpy.float32), strict=True)
    numpy.testing.assert_array_equal(integers, numpy.full(size, exact_integer, dtype=numpy.int32), strict=True)
    numpy.testing.assert_array_equal(directions, numpy.tile(numpy.array([1, -2, 3], dtype=numpy.float32), (size, 1)), strict=True)
    numpy.testing.assert_array_equal(indices, numpy.arange(size, dtype=numpy.int32), strict=True)
