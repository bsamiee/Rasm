"""Compare authored Geometry Nodes expressions with independent array results."""

from enum import auto, Enum
from typing import Annotated

import bpy
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.nodes.expressions import array_api
from rasm.nodes.expressions.conditions import compare, menu_switches, switch, where
from rasm.nodes.expressions.matrices import combine_matrix, combine_transform, invert_matrix, separate_matrix, transform_direction
from rasm.nodes.expressions.textures import MapRange
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, math, mix, vector_math
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.controls import decode_controls
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.panels import Interface
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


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
    gate_arr = positive.astype(numpy.float32)
    off_values = numpy.where(positive, numpy.float32(numpy.nan), -3.0 * xs)

    x = named_attribute("x")
    y = named_attribute("y")
    v = named_attribute("v", bpy.types.NodeSocketVector)
    g = named_attribute("g")
    off = named_attribute("off")

    poly = (x * y - (x + 2.0) / y) + (abs(x) % 1.5) - (-x)
    vec_out = (v * 2.0 + (1.0, -0.5, 0.25))["X"] + vector_math("DOT_PRODUCT", v, (0.5, -1.0, 2.0))
    safe_branch = where(g, math("LOGARITHM", math("MAXIMUM", x, 0.0), numpy.e), math("SQRT", math("MAXIMUM", -x, 0.0)))
    nan_dropped = where(g, x * 2.0, off)
    vec_where = where(g, v * 2.0, v * -1.0)
    eq_expr = compare("EQUAL", x, y, data_type=bpy.types.NodeSocketFloat, epsilon=0.0)
    mix_expr = mix(0.25, x, y)
    sw_expr = switch(g, x, y)
    col_expr = combine_color(x, y, x + y, 0.5)

    out_poly, out_vec, out_safe, out_nan, out_off, out_vwhere, out_eq, out_mix, out_sw, out_col = settled(
        evaluate_fields(
            addon.manifest.id, {"x": xs, "y": ys, "v": vecs, "g": gate_arr, "off": off_values}, poly, vec_out, safe_branch, nan_dropped, off, vec_where, eq_expr, mix_expr, sw_expr, col_expr
        )
    )

    numpy.testing.assert_allclose(out_poly, (xs * ys - (xs + 2.0) / ys) + numpy.mod(numpy.abs(xs), 1.5) + xs, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_vec, (vecs[:, 0] * 2.0 + 1.0) + (vecs[:, 0] * 0.5 - vecs[:, 1] + vecs[:, 2] * 2.0), rtol=1e-4, atol=1e-5)
    expected_safe = numpy.where(xs > 0.0, numpy.log(numpy.maximum(xs, 1e-30)), numpy.sqrt(numpy.maximum(-xs, 0.0)))
    numpy.testing.assert_allclose(out_safe, expected_safe, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_array_equal(out_off, off_values)
    numpy.testing.assert_allclose(out_nan, numpy.where(positive, xs * 2.0, -3.0 * xs), rtol=1e-4, atol=1e-5, equal_nan=False)
    numpy.testing.assert_allclose(out_vwhere, numpy.where(xs[:, None] > 0.0, vecs * 2.0, -vecs), rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_eq, (xs == ys).astype(numpy.float32), atol=1e-6)
    numpy.testing.assert_allclose(out_mix, 0.75 * xs + 0.25 * ys, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_sw, numpy.where(xs > 0.0, ys, xs), atol=1e-6)
    numpy.testing.assert_allclose(out_col, numpy.stack([xs, ys, xs + ys, numpy.full_like(xs, 0.5)], axis=-1), rtol=1e-4, atol=1e-5)


def test_matrices_expressions_namespace_menus_and_grouped_match_numpy(addon: Addon) -> None:
    """Compare noncommuting matrices, array functions, and native group outputs."""
    pts = numpy.array([[1.0, 2.0, 3.0], [-2.0, 0.5, 4.0], [0.0, -3.0, 1.5]], dtype=numpy.float32)
    angles = numpy.array([-0.8, 0.0, 0.9], dtype=numpy.float32)

    m_vals = numpy.array([[2.0, 0.5, 0.0, 1.0], [-0.5, 1.5, 0.2, -2.0], [0.0, 0.3, 3.0, 0.5], [0.0, 0.0, 0.0, 1.0]], dtype=numpy.float64)
    mat_expr = combine_matrix({(r + 1, c + 1): float(m_vals[r, c]) for r in range(4) for c in range(4)})
    inv_expr = invert_matrix(mat_expr)
    translation = (4.0, -1.5, 2.0)
    prod_expr = mat_expr @ combine_transform(translation=translation)

    p = named_attribute("p", bpy.types.NodeSocketVector)
    a = named_attribute("a")
    xf_p = mat_expr @ p
    rt_p = inv_expr @ xf_p
    dir_p = transform_direction(p, mat_expr)
    composition = prod_expr @ p
    matrix_offset = combine_xyz(separate_matrix(prod_expr, 1, 4), separate_matrix(prod_expr, 2, 4), separate_matrix(prod_expr, 3, 4))

    math_terms = (array_api.hypot(array_api.sin(a), 2.0 * array_api.cos(a)), array_api.exp2(a), array_api.log(a + 1.0), array_api.less_equal(a, 0.0), array_api.greater_equal(a, 0.0))
    m_a, m_b = MenuItem(name="First"), MenuItem(name="Second")
    selected = menu_switches(m_b, {m_a: (10.0, 20.0), m_b: (30.0, 40.0)})
    grp_out = _quadratic(a)

    out_xf, out_rt, out_dir, out_composed, offset, *math_values, first, second, out_grp = settled(
        evaluate_fields(addon.manifest.id, {"p": pts, "a": angles}, xf_p, rt_p, dir_p, composition, matrix_offset, *math_terms, *selected, grp_out)
    )

    linear, origin = m_vals[:3, :3], m_vals[:3, 3]
    numpy.testing.assert_allclose(out_xf, pts @ linear.T + origin, atol=1e-5)
    numpy.testing.assert_allclose(out_rt, pts, atol=1e-5)
    numpy.testing.assert_allclose(out_dir, pts @ linear.T, atol=1e-5)
    numpy.testing.assert_allclose(out_composed, (pts + translation) @ linear.T + origin, atol=1e-5)
    numpy.testing.assert_allclose(offset, numpy.tile(linear @ translation + origin, (3, 1)), atol=1e-5)
    expected_math = (numpy.hypot(numpy.sin(angles), 2.0 * numpy.cos(angles)), numpy.exp2(angles), numpy.log1p(angles), angles <= 0.0, angles >= 0.0)
    numpy.testing.assert_allclose(math_values, expected_math, atol=1e-5)
    numpy.testing.assert_array_equal(first, [30.0] * len(angles))
    numpy.testing.assert_array_equal(second, [40.0] * len(angles))
    numpy.testing.assert_allclose(out_grp, 2.0 * angles * angles - 3.0 * angles + 1.5, atol=1e-5)


def test_a_node_carries_the_type_of_its_operand(addon: Addon) -> None:
    """Read the second point of an integer past single precision, a vector and a flag, and combine flags, with no type named."""
    first, second = numpy.array([True, True, False]), numpy.array([True, False, False])
    columns = {
        "count": numpy.array([7, 2**24 + 1, -3], dtype=numpy.int32),
        "way": numpy.array([[1.0, -2.0, 3.0], [0.5, 4.0, -8.0], [0.0, 0.0, 1.0]], dtype=numpy.float32),
        "first": first,
        "second": second,
    }
    count, way = named_attribute("count", bpy.types.NodeSocketInt), named_attribute("way", bpy.types.NodeSocketVector)
    a, b = (named_attribute(name, bpy.types.NodeSocketBool) for name in ("first", "second"))
    read = (Expr.of(bpy.types.GeometryNodeFieldAtIndex, field, 1) for field in (count, way, a))
    *points, both, either, neither = settled(evaluate_fields(addon.manifest.id, columns, *read, a & b, a | b, ~(a | b), native=True))
    for point, column in zip(points, (columns["count"], columns["way"], first), strict=True):
        numpy.testing.assert_array_equal(point, numpy.broadcast_to(column[1], column.shape), strict=True)
    numpy.testing.assert_array_equal((both, either, neither), (first & second, first | second, ~(first | second)))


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
    assert updated == _OuterRecord(mix=0.75, steps=8, mode=_Choice.FAR, offset=(-1.0, 2.5, 0.0), inner=_InnerRecord(gain=4.5, active=False))

    assert settled(decode_controls(updated, {"inner_active": True})) == _OuterRecord(mix=0.75, steps=8, mode=_Choice.FAR, offset=(-1.0, 2.5, 0.0), inner=_InnerRecord(gain=4.5))
    refused(decode_controls(seed, {"mix": 5.0}), Reason.INVALID)
    refused(decode_controls(seed, {"inner_gain": -1.0}), Reason.INVALID)
