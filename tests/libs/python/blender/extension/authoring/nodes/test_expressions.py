"""Compare authored Geometry Nodes expressions with independent array results."""

from copy import replace
from enum import auto, Enum
from typing import Annotated

import bpy
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import compare, menu_switches, switch, where
from rasm.nodes.expressions.textures import MapRange
from rasm.nodes.expressions.values import combine_color, combine_matrix, combine_transform, combine_xyz, Expr, invert_matrix, math, mix, separate_matrix, transform_direction, vector_math
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.geometry.fields import named_attribute
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.interfaces.controls import decode_controls
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.panels import Interface
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------


class _Choice(Enum):
    """Declare a menu for the nested record decode case."""

    NEAR = auto()
    FAR = auto()


class _InnerRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Declare values within an interface panel."""

    gain: Annotated[float, msgspec.Meta(ge=0.0, le=10.0)] = 2.0
    active: bool = True


class _OuterRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Declare scalar, enum, vector, and nested values."""

    mix: Annotated[float, msgspec.Meta(ge=0.0, le=1.0)] = 0.5
    steps: Annotated[int, msgspec.Meta(ge=1, le=16)] = 4
    mode: _Choice = _Choice.NEAR
    offset: tuple[float, float, float] = (1.0, -2.0, 3.0)
    inner: _InnerRecord = _InnerRecord()


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.GeometryNodeTree)
def _quadratic(x: Expr, a: float = 2.0, b: float = -3.0, c: float = 1.5) -> Expr:
    return a * x * x + b * x + c


# --- [TESTS] ----------------------------------------------------------------------------


def test_expr_arithmetic_vector_color_and_where_nan_suppression_match_numpy(addon: Addon) -> None:
    """Compare arithmetic and branch selection with NumPy, including unselected NaNs."""
    rng = numpy.random.default_rng(7)
    xs = rng.uniform(-3.0, 3.0, size=32).astype(numpy.float32)
    ys = rng.uniform(0.25, 4.0, size=32).astype(numpy.float32)
    ys[::3] = xs[::3]
    ys[ys == 0.0] = 1.0
    vecs = rng.uniform(-2.0, 2.0, size=(32, 3)).astype(numpy.float32)
    positive = xs > 0.0
    off_values = numpy.where(positive, numpy.float32(numpy.nan), -3.0 * xs)
    columns = {"x": xs, "y": ys, "v": vecs, "g": positive.astype(numpy.float32), "off": off_values}
    x, y, gate, off = map(named_attribute, ("x", "y", "g", "off"))
    vector = named_attribute("v", bpy.types.NodeSocketVector)
    cases: dict[str, tuple[Expr, NDArray[numpy.float32 | numpy.float64]]] = {
        "arithmetic": ((x * y - (x + 2.0) / y) + (abs(x) % 1.5) - (-x), xs * ys - (xs + 2.0) / ys + numpy.mod(numpy.abs(xs), 1.5) + xs),
        "dot product": ((vector * 2.0 + (1.0, -0.5, 0.25))["X"] + vector_math("DOT_PRODUCT", vector, (0.5, -1.0, 2.0)), vecs[:, 0] * 2.0 + 1.0 + vecs @ numpy.array((0.5, -1.0, 2.0))),
        "log or root": (
            where(gate, math("LOGARITHM", math("MAXIMUM", x, 0.0), numpy.e), math("SQRT", math("MAXIMUM", -x, 0.0))),
            numpy.where(positive, numpy.log(numpy.maximum(xs, 1e-30)), numpy.sqrt(numpy.maximum(-xs, 0.0))),
        ),
        "unselected NaN": (where(gate, x * 2.0, off), numpy.where(positive, xs * 2.0, -3.0 * xs)),
        "vector selection": (where(gate, vector * 2.0, vector * -1.0), numpy.where(positive[:, None], vecs * 2.0, -vecs)),
        "mix": (mix(0.25, x, y), 0.75 * xs + 0.25 * ys),
        "color": (combine_color(x, y, x + y, 0.5), numpy.column_stack((xs, ys, xs + ys, numpy.full_like(xs, 0.5)))),
    }
    roots = (term for term, _ in cases.values())
    *values, unselected, equal, switched = settled(evaluate_fields(addon.manifest.id, columns, *roots, off, compare("EQUAL", x, y, epsilon=0.0), switch(gate, x, y)))
    for (name, (_, expected)), found in zip(cases.items(), values, strict=True):
        numpy.testing.assert_allclose(found, expected, rtol=1e-4, atol=1e-5, equal_nan=False, err_msg=name)
    numpy.testing.assert_array_equal(unselected, off_values)
    numpy.testing.assert_array_equal(equal, xs == ys)
    numpy.testing.assert_allclose(switched, numpy.where(positive, ys, xs), atol=1e-6)


def test_matrices_expressions_namespace_menus_and_grouped_match_numpy(addon: Addon) -> None:
    """Compare noncommuting matrices, array functions, and native group outputs."""
    points = numpy.array([[1.0, 2.0, 3.0], [-2.0, 0.5, 4.0], [0.0, -3.0, 1.5]], dtype=numpy.float32)
    angles = numpy.array([-0.8, 0.0, 0.9], dtype=numpy.float32)
    matrix = numpy.array([[2.0, 0.5, 0.0, 1.0], [-0.5, 1.5, 0.2, -2.0], [0.0, 0.3, 3.0, 0.5], [0.0, 0.0, 0.0, 1.0]])
    linear, origin = matrix[:3, :3], matrix[:3, 3]
    translation = (4.0, -1.5, 2.0)
    transform = combine_matrix({(r, c): float(value) for r, row in enumerate(matrix, 1) for c, value in enumerate(row, 1)})
    composed = transform @ combine_transform(translation=translation)
    point, angle = named_attribute("p", bpy.types.NodeSocketVector), named_attribute("a")
    moved = transform @ point
    first, second = MenuItem(name="First"), MenuItem(name="Second")
    selected = menu_switches(second, {first: (10.0, 20.0), second: (30.0, 40.0)})
    cases: dict[str, tuple[Expr, NDArray[numpy.float32 | numpy.float64 | numpy.bool_]]] = {
        "point": (moved, points @ linear.T + origin),
        "inverse": (invert_matrix(transform) @ moved, points),
        "direction": (transform_direction(point, transform), points @ linear.T),
        "composition": (composed @ point, (points + translation) @ linear.T + origin),
        "offset": (combine_xyz(*(separate_matrix(composed, row, 4) for row in (1, 2, 3))), numpy.broadcast_to(linear @ translation + origin, points.shape)),
        "hypot": (array_api.hypot(array_api.sin(angle), 2.0 * array_api.cos(angle)), numpy.hypot(numpy.sin(angles), 2.0 * numpy.cos(angles))),
        "exp2": (array_api.exp2(angle), numpy.exp2(angles)),
        "log": (array_api.log(angle + 1.0), numpy.log1p(angles)),
        "less or equal": (array_api.less_equal(angle, 0.0), angles <= 0.0),
        "greater or equal": (array_api.greater_equal(angle, 0.0), angles >= 0.0),
        "quadratic": (_quadratic(angle), 2.0 * angles * angles - 3.0 * angles + 1.5),
    }
    roots = (term for term, _ in cases.values())
    *values, left, right = settled(evaluate_fields(addon.manifest.id, {"p": points, "a": angles}, *roots, *selected))
    for (name, (_, expected)), found in zip(cases.items(), values, strict=True):
        numpy.testing.assert_allclose(found, expected, atol=1e-5, equal_nan=False, err_msg=name)
    numpy.testing.assert_array_equal(left, [30.0] * len(angles))
    numpy.testing.assert_array_equal(right, [40.0] * len(angles))


def test_stock_node_links_keep_unlisted_field_values(addon: Addon) -> None:
    """Keep the declared values of unlinked stock node inputs."""
    values = numpy.array([-0.5, 0.5, 2.5], dtype=numpy.float32)
    limits = numpy.array([8.0, 6.0, 4.0], dtype=numpy.float32)
    mapped = MapRange(from_max=2.0, to_min=2.0, to_max=named_attribute("limits")).node(named_attribute("values"))
    (output,) = settled(evaluate_fields(addon.manifest.id, {"values": values, "limits": limits}, mapped))
    numpy.testing.assert_allclose(output, 2.0 + (limits - 2.0) * numpy.clip(values / 2.0, 0.0, 1.0))


def test_fielded_and_decoded_roundtrip_nested_structs_enums_and_refuse_invalid() -> None:
    """Decode nested partial edits and reject values outside field bounds."""
    seed = _OuterRecord()
    iface = Interface.from_record(seed)
    assert tuple(socket.key for socket in iface.inputs) == ("mix", "steps", "mode", "offset")
    (panel,) = iface.panels
    assert panel.key == "inner"
    assert tuple((socket.key, socket.base, socket.default_value) for socket in panel.inputs) == (("inner_gain", bpy.types.NodeSocketFloat, 2.0), ("inner_active", bpy.types.NodeSocketBool, True))

    updated = settled(decode_controls(seed, {"mix": 0.75, "steps": 8, "mode": "Far", "offset": (-1.0, 2.5, 0.0), "inner_gain": 4.5, "inner_active": False}))
    expected = _OuterRecord(mix=0.75, steps=8, mode=_Choice.FAR, offset=(-1.0, 2.5, 0.0), inner=_InnerRecord(gain=4.5, active=False))
    assert updated == expected
    assert settled(decode_controls(updated, {"inner_active": True})) == replace(expected, inner=_InnerRecord(gain=4.5))
    refused(decode_controls(seed, {"mix": 5.0}), Reason.INVALID)
    refused(decode_controls(seed, {"inner_gain": -1.0}), Reason.INVALID)
