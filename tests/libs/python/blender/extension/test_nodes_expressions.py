"""Node expression DAG algebra (`Expr`, `where`, `menus`, matrices, `@grouped`, `EXPRESSIONS`) verified against NumPy via `nodes.sampled()`, plus `fielded`/`decoded` round-trips."""

from enum import auto, Enum
from typing import Annotated

import bpy
import msgspec
import numpy

from rasm.blender import nodes
from rasm.blender.data import Identity
from rasm.records import Reason
from rasm.testing import refused, settled

# --- [TYPES] ----------------------------------------------------------------------------


class _Choice(Enum):
    NEAR = auto()
    FAR = auto()


# --- [MODELS] ---------------------------------------------------------------------------


class _InnerRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Nested record decoded from a sub-panel."""

    gain: Annotated[float, msgspec.Meta(ge=0.0, le=10.0)] = 2.0
    active: bool = True


class _OuterRecord(msgspec.Struct, frozen=True, kw_only=True):
    """Root record with scalar, enum, vector, and nested record fields."""

    mix: Annotated[float, msgspec.Meta(ge=0.0, le=1.0)] = 0.5
    steps: Annotated[int, msgspec.Meta(ge=1, le=16)] = 4
    mode: _Choice = _Choice.NEAR
    offset: tuple[float, float, float] = (1.0, -2.0, 3.0)
    inner: _InnerRecord = _InnerRecord()


# --- [OPERATIONS] -----------------------------------------------------------------------


@nodes.grouped(kind=bpy.types.GeometryNodeTree)
def _quadratic(x: nodes.Expr, a: float = 2.0, b: float = -3.0, c: float = 1.5) -> nodes.Expr:
    return a * x * x + b * x + c


def test_expr_arithmetic_vector_color_and_where_nan_suppression_match_numpy(identity: Identity) -> None:
    """`Expr` arithmetic, comparisons, vectors, colors, and NaN-safe `where` match exact NumPy evaluation over asymmetric inputs."""
    rng = numpy.random.default_rng(7)
    xs = rng.uniform(-3.0, 3.0, size=32).astype(numpy.float32)
    ys = rng.uniform(0.25, 4.0, size=32).astype(numpy.float32)
    ys[::3] = xs[::3]
    ys[ys == 0.0] = 1.0
    vecs = rng.uniform(-2.0, 2.0, size=(32, 3)).astype(numpy.float32)
    positive = xs > 0.0
    gate_arr = positive.astype(numpy.float32)
    off_values = numpy.where(positive, numpy.float32(numpy.nan), -3.0 * xs)

    x = nodes.column("x")
    y = nodes.column("y")
    v = nodes.column("v", bpy.types.NodeSocketVector)
    g = nodes.column("g")
    off = nodes.column("off")

    poly = (x * y - (x + 2.0) / y) + (abs(x) % 1.5) - (-x)
    vec_out = (v * 2.0 + (1.0, -0.5, 0.25))["X"] + nodes.vector("DOT_PRODUCT", v, (0.5, -1.0, 2.0))
    safe_branch = nodes.where(g, nodes.math("LOGARITHM", nodes.math("MAXIMUM", x, 0.0), numpy.e), nodes.math("SQRT", nodes.math("MAXIMUM", -x, 0.0)))
    nan_dropped = nodes.where(g, x * 2.0, off)
    vec_where = nodes.where(g, v * 2.0, v * -1.0)
    eq_expr = nodes.equal(x, y)
    mix_expr = nodes.mixed(0.25, x, y)
    sw_expr = nodes.switched(g, x, y)
    col_expr = nodes.rgba(x, y, x + y, 0.5)

    out_poly, out_vec, out_safe, out_nan, out_off, out_vwhere, out_eq, out_mix, out_sw, out_col = settled(
        nodes.sampled(identity, {"x": xs, "y": ys, "v": vecs, "g": gate_arr, "off": off_values}, poly, vec_out, safe_branch, nan_dropped, off, vec_where, eq_expr, mix_expr, sw_expr, col_expr)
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


def test_matrices_expressions_namespace_menus_and_grouped_match_numpy(identity: Identity) -> None:
    """Matrix composition/inversion/transform, `EXPRESSIONS` Array-API functions, `menus` multi-output switch, and `@grouped` match NumPy."""
    pts = numpy.array([[1.0, 2.0, 3.0], [-2.0, 0.5, 4.0], [0.0, -3.0, 1.5]], dtype=numpy.float32)
    angles = numpy.array([-0.8, 0.0, 0.9], dtype=numpy.float32)

    m_vals = numpy.array([[2.0, 0.5, 0.0, 1.0], [-0.5, 1.5, 0.2, -2.0], [0.0, 0.3, 3.0, 0.5], [0.0, 0.0, 0.0, 1.0]], dtype=numpy.float64)
    mat_expr = nodes.matrix({(r + 1, c + 1): float(m_vals[r, c]) for r in range(4) for c in range(4)})
    inv_expr = nodes.inverted(mat_expr)
    prod_expr = nodes.composed(inv_expr, mat_expr)

    p = nodes.column("p", bpy.types.NodeSocketVector)
    a = nodes.column("a")
    xf_p = nodes.transformed(p, mat_expr)
    rt_p = nodes.transformed(xf_p, inv_expr)
    dir_p = nodes.transformed(p, mat_expr, kind=bpy.types.FunctionNodeTransformDirection)
    diag = nodes.xyz(nodes.cell(prod_expr, 1, 1), nodes.cell(prod_expr, 2, 2), nodes.cell(prod_expr, 3, 3))

    api_expr = (
        nodes.EXPRESSIONS.hypot(nodes.EXPRESSIONS.sin(a), nodes.EXPRESSIONS.cos(a))
        + nodes.EXPRESSIONS.exp2(a)
        - nodes.EXPRESSIONS.log(nodes.EXPRESSIONS.exp2(a))
        + nodes.EXPRESSIONS.less_equal(a, 0.0)
        + nodes.EXPRESSIONS.greater_equal(a, 0.0)
    )
    m_a, m_b = nodes.MenuItem(name="First"), nodes.MenuItem(name="Second")
    selected = nodes.menus(m_b, {m_a: (10.0, 20.0), m_b: (30.0, 40.0)})
    assert len(selected) == 2
    sel_first, sel_second = selected[0], selected[1]
    grp_out = _quadratic(a, a=2.0, b=-3.0, c=1.5)

    out_xf, out_rt, out_dir, out_diag, out_api, out_m1, out_m2, out_grp = settled(nodes.sampled(identity, {"p": pts, "a": angles}, xf_p, rt_p, dir_p, diag, api_expr, sel_first, sel_second, grp_out))

    expected_xf = (pts @ m_vals[:3, :3].T) + m_vals[:3, 3]
    numpy.testing.assert_allclose(out_xf, expected_xf, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_rt, pts, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_dir, pts @ m_vals[:3, :3].T, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_diag, numpy.ones((3, 3)), atol=1e-5)
    expected_api = 1.0 + numpy.exp2(angles) - numpy.log(numpy.exp2(angles)) + (angles <= 0.0) + (angles >= 0.0)
    numpy.testing.assert_allclose(out_api, expected_api, rtol=1e-4, atol=1e-5)
    numpy.testing.assert_allclose(out_m1, numpy.full(3, 30.0), atol=1e-6)
    numpy.testing.assert_allclose(out_m2, numpy.full(3, 40.0), atol=1e-6)
    numpy.testing.assert_allclose(out_grp, 2.0 * angles * angles - 3.0 * angles + 1.5, rtol=1e-4, atol=1e-5)


def test_stock_node_links_keep_unlisted_field_values(identity: Identity) -> None:
    """A field link supplies a per-point bound while other inputs keep the settings record values."""
    values = numpy.array([-0.5, 0.5, 2.5], dtype=numpy.float32)
    limits = numpy.array([8.0, 6.0, 4.0], dtype=numpy.float32)
    mapped = nodes.MapRange(from_max=2.0, to_min=2.0).node(nodes.column("values"), linked={nodes.MapRange.to_max: nodes.column("limits")}.get)
    (output,) = settled(nodes.sampled(identity, {"values": values, "limits": limits}, mapped))
    numpy.testing.assert_allclose(output, 2.0 + (limits - 2.0) * numpy.clip(values / 2.0, 0.0, 1.0))


def test_fielded_and_decoded_roundtrip_nested_structs_enums_and_refuse_invalid() -> None:
    """`fielded` derives sockets and nested panels from a `msgspec.Struct` and `decoded` reconstructs updated records while refusing out-of-range values."""
    seed = _OuterRecord()
    iface = nodes.fielded(seed)
    assert tuple(socket.key for socket in iface.inputs) == ("mix", "steps", "mode", "offset")
    assert tuple(panel.key for panel in iface.panels) == ("inner",)

    updated = settled(nodes.decoded(seed, {"mix": 0.75, "steps": 8, "mode": "Far", "offset": (-1.0, 2.5, 0.0), "inner_gain": 4.5, "inner_active": False}))
    assert updated == _OuterRecord(mix=0.75, steps=8, mode=_Choice.FAR, offset=(-1.0, 2.5, 0.0), inner=_InnerRecord(gain=4.5, active=False))

    refused(nodes.decoded(seed, {"mix": 5.0}), Reason.INVALID)
    refused(nodes.decoded(seed, {"inner_gain": -1.0}), Reason.INVALID)
