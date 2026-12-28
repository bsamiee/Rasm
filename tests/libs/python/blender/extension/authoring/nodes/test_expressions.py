"""Expressions evaluated by Blender beside numpy and mathutils."""

from itertools import product

import bpy
from mathutils import Matrix, Vector
import numpy

from rasm.addons.addon import Addon
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import menu_switches, switch, where
from rasm.nodes.expressions.matrices import combine_matrix, combine_transform, invert_matrix, separate_matrix, transform_direction
from rasm.nodes.expressions.values import Expr, mix
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.interfaces.menus import MenuItem
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_the_array_namespace_computes_what_numpy_does(addon: Addon) -> None:
    """A formula takes numpy or this namespace, so each function goes by its name in the Python array API and reads its operands in that order. A remainder takes the sign of its divisor."""
    rng = numpy.random.default_rng(7)
    signed, unit, masks = rng.uniform(-3.0, 3.0, (2, 32)), rng.uniform(0.05, 0.95, 32), rng.integers(0, 2, (2, 32))
    columns = {name: numpy.asarray(values, dtype=numpy.float32) for name, values in zip("xyupq", (*signed, unit, *masks), strict=True)}
    functions = {
        "x": ("abs", "atan", "ceil", "cos", "exp", "exp2", "floor", "negative", "sign", "sin", "square", "tan", "tanh", "trunc"),
        "u": ("acos", "asin", "log", "log2", "sqrt"),
        "p": ("logical_not",),
        "xy": ("atan2", "greater", "greater_equal", "hypot", "less", "less_equal", "maximum", "minimum"),
        "pq": ("logical_and", "logical_or"),
    }
    calls = tuple((name, operands) for operands, names in functions.items() for name in names)
    terms = (getattr(array_api, name)(*map(named_attribute, operands)) for name, operands in calls)
    *computed, remainder = settled(evaluate_fields(addon.manifest.id, columns, *terms, named_attribute("x") % 1.5))

    for (name, operands), values in zip(calls, computed, strict=True):
        expected = numpy.asarray(getattr(numpy, name)(*(columns[operand] for operand in operands)), dtype=numpy.float32)
        numpy.testing.assert_allclose(values, expected, rtol=1e-4, atol=1e-5, err_msg=name)
    numpy.testing.assert_allclose(remainder, numpy.mod(columns["x"], 1.5), rtol=1e-4, atol=1e-5)


def test_a_choice_leaves_no_trace_of_what_it_did_not_choose(addon: Addon) -> None:
    """A mask drops NaN on the side it leaves out. A mix starts at its first operand, a switch takes the value for true last, and a menu gives every column the value of one item."""
    x = numpy.array([-2.0, -0.5, 1.0, 3.0], dtype=numpy.float32)
    on = x > 0.0
    columns = {"x": x, "on": on.astype(numpy.float32), "broken": numpy.where(on, numpy.nan, 5.0)}
    value, gate, broken = map(named_attribute, columns)
    low, high = MenuItem(name="Low"), MenuItem(name="High")
    menu = menu_switches(high, {low: (10.0, 20.0), high: (30.0, 40.0)})
    chosen, mixed, switched, *items = settled(evaluate_fields(addon.manifest.id, columns, where(gate, value, broken), mix(0.25, value, 8.0), switch(gate, value, -value), *menu))
    numpy.testing.assert_array_equal(chosen, numpy.where(on, x, 5.0))
    numpy.testing.assert_allclose(mixed, 0.75 * x + 2.0, rtol=1e-6)
    numpy.testing.assert_array_equal(switched, numpy.where(on, -x, x))
    numpy.testing.assert_array_equal(items, ([30.0] * 4, [40.0] * 4))


def test_matrices_compose_and_apply_as_mathutils_does(addon: Addon) -> None:
    """The right one of two matrices applies first, cells go by row and then column, and a direction takes no translation."""
    matrix, shift = Matrix(((2.0, 0.5, 0.0, 1.0), (-0.5, 1.5, 0.25, -2.0), (0.0, 0.25, 3.0, 0.5), (0.0, 0.0, 0.0, 1.0))), (4.0, -1.5, 2.0)
    points = ((1.0, 2.0, 3.0), (-2.0, 0.5, 4.0), (0.0, -3.0, 1.5))
    frame = combine_matrix({(row + 1, column + 1): matrix[row][column] for row, column in product(range(4), repeat=2)})
    place, moved = named_attribute("place", bpy.types.NodeSocketVector), frame @ combine_transform(translation=shift)
    terms = moved @ place, invert_matrix(frame) @ (frame @ place), transform_direction(place, frame), separate_matrix(moved, 1, 4)
    applied, returned, turned, corner = settled(evaluate_fields(addon.manifest.id, {"place": points}, *terms))

    whole, linear = matrix @ Matrix.Translation(shift), matrix.to_3x3()
    numpy.testing.assert_allclose(applied, [(whole @ Vector(point)).to_tuple() for point in points], atol=1e-5)
    numpy.testing.assert_allclose(returned, points, atol=1e-5)
    numpy.testing.assert_allclose(turned, [(linear @ Vector(point)).to_tuple() for point in points], atol=1e-5)
    numpy.testing.assert_allclose(corner, [whole[0][3]] * len(points), atol=1e-5)


def test_a_node_carries_the_type_of_its_operand(addon: Addon) -> None:
    """With no type named, an integer past single precision, a vector and a flag come back whole from the second point, and flags combine. A column of one value reads on every point."""
    first, second = numpy.array([True, True, False]), numpy.array([True, False, False])
    columns = {"count": numpy.array([2**24 + 1]), "way": numpy.array([[1.0, -2.0, 3.0], [0.5, 4.0, -8.0], [0.0, 0.0, 1.0]], dtype=numpy.float32), "first": first, "second": second}
    fields = (named_attribute("count", bpy.types.NodeSocketInt), named_attribute("way", bpy.types.NodeSocketVector))
    a, b = (named_attribute(name, bpy.types.NodeSocketBool) for name in ("first", "second"))
    read = (Expr.of(bpy.types.GeometryNodeFieldAtIndex, field, 1) for field in (*fields, a))
    count, way, flag, *combined = settled(evaluate_fields(addon.manifest.id, columns, *read, a & b, a | b, ~(a | b), native=True))
    numpy.testing.assert_array_equal(count, numpy.full(3, 2**24 + 1, dtype=numpy.int32), strict=True)
    numpy.testing.assert_array_equal(way, numpy.tile(numpy.array((0.5, 4.0, -8.0), dtype=numpy.float32), (3, 1)), strict=True)
    numpy.testing.assert_array_equal(flag, numpy.array([True] * 3), strict=True)
    numpy.testing.assert_array_equal(combined, (first & second, first | second, ~(first | second)))
