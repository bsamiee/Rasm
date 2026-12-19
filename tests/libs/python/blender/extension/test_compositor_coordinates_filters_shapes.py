"""Compositor coordinates (`FrameSpace.placed` SVD/singular, `pinned` homography, `folded`/`extended` borders), filters (`ranked` Batcher sort, `bilateral`, `block_mean`), and all 10 `shapes` SDF primitives & `Join` booleans."""

from collections.abc import Callable
from math import pi
from typing import override

import bpy
from expression import Ok, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.nodes.expressions import column, sampled
from rasm.blender.nodes.graph import Expr, rgba, vector, xyz
from rasm.blender.render.compositor import filters, geometry
from rasm.blender.render.compositor.effects import CompositorRecord, GraphInputs, Mix
from rasm.blender.render.compositor.filters import bilateral, block_mean
from rasm.blender.render.compositor.geometry import Border, extended, folded, FrameSpace, Join, pin_rows, pinned
from rasm.blender_host.pixels import assert_pixels_close
from rasm.imaging.geometry.frames import Homography, Quad
from rasm.records import Outcome
from rasm.testing import settled

# --- [MODELS] ---------------------------------------------------------------------------


class _PlacedRecord(CompositorRecord, frozen=True, kw_only=True):
    """Places source via `FrameSpace.placed` with configurable scale and rotation."""

    scale: tuple[float, float] = (1.0, 1.0)
    rotation: float = 0.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        space = shell.space
        fwd = space.placement((0.0, 0.0, 0.0), self.rotation, (*self.scale, 1.0), (0.0, 0.0, 0.0), (0.5, 0.5, 0.0))
        return Ok(space.placed(shell.color, fwd))


class _ExtendedRecord(CompositorRecord, frozen=True, kw_only=True):
    """Samples shifted UV coordinates across one `Border` mode."""

    border: Border = Border.BLACK
    shift: float = 0.5

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        space = shell.space
        uv = space.sampled(vector("ADD", space.fraction, (self.shift, 0.0, 0.0)))
        return Ok(extended(shell.color, uv, self.border, clipped=False, interpolation="Nearest"))


class _RankedRecord(CompositorRecord, frozen=True, kw_only=True):
    """Evaluates Batcher merge sort `filters.ranked` over a 5-tap cross at one rank."""

    rank: int = 1

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        offsets = ((0.0, 0.0), (-1.0, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, 1.0))
        val, count = filters.ranked(shell.color["Red"], offsets, self.rank)
        return Ok(rgba(val, count, 0.0, 1.0))


class _BilateralRecord(CompositorRecord, frozen=True, kw_only=True):
    """Evaluates bilateral grid on a constant value plane."""

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        out = bilateral(shell.color["Red"], shell.color["Green"], shell.color["Alpha"], shell.space, 0.0, bounds=(0.0, 1.0), pairs=2, radius=0.5)
        return Ok(rgba(out, out, out, 1.0))


class _BlockMeanRecord(CompositorRecord, frozen=True, kw_only=True):
    """Evaluates `block_mean` at `length` and optional `frame_scale` (giving non-zero fractional `origin` when `frame_scale < 1`)."""

    length: float = 0.5
    frame_scale: float = 1.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        frame = shell.space if self.frame_scale == 1.0 else FrameSpace.of(shell.color, 1.0, self.frame_scale)
        return Ok(block_mean(frame, shell.color, self.length))


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_sdf_primitives_join_coverage_and_gradients_match_analytic_oracles(identity: Identity) -> None:
    """All 10 `geometry` SDF primitives, smooth `Join` booleans, `coverage`, gradients, match closed-form analytic values."""
    pts = numpy.array([[0.0, 0.0, 0.0], [0.5, 0.0, 0.0], [0.0, 0.5, 0.0], [0.25, 0.25, 0.0], [1.5, 0.0, 0.0]], dtype=numpy.float32)
    p = column("p", bpy.types.NodeSocketVector)
    box = geometry.box(p, xyz(0.8)["X"], xyz(0.4)["X"], xyz(0.0)["X"])
    ellipse = geometry.ellipse(p, xyz(1.0)["X"], xyz(1.0)["X"], xyz(2.0)["X"])
    heart = geometry.heart(p, xyz(1.0)["X"])
    lat_d, _ = geometry.lattice(p, xyz(0.5)["X"], xyz(0.5)["X"], xyz(0.0)["X"], xyz(0.1)["X"])
    grid = geometry.grid(p, xyz(0.5)["X"], xyz(0.5)["X"], xyz(0.1)["X"], xyz(0.0)["X"])
    joined = tuple(box.joined(ellipse, xyz(0.1)["X"], join).distance for join in (Join.UNION, Join.INTERSECTION, Join.DIFFERENCE))
    cases = (
        ("box", box.distance, (0, 1), (-0.2, 0.1), 1e-4),
        ("ellipse", ellipse.distance, (0, 1), (-0.5, 0.0), 1e-4),
        ("stroke", geometry.stroke(p, xyz(-0.2, 0.0), xyz(0.2, 0.0), 0.1, 0.1).distance, (0, 1), (-0.1, 0.2), 1e-4),
        ("cross", geometry.cross(p, xyz(1.0)["X"], xyz(0.2)["X"], xyz(1.0)["X"], xyz(0.0)["X"]).distance, (0, 4), (-0.1, 1.0), 1e-4),
        ("triangle", geometry.triangle(p, xyz(-0.5, -0.5), xyz(0.5, -0.5), xyz(0.0, 0.5), xyz(0.0)["X"]).distance, (0, 4), (-0.2236068, 1.118034), 1e-4),
        ("polygon", geometry.polygon(p, xyz(0.5)["X"], 4.0, xyz(0.0)["X"], xyz(0.0)["X"]).distance, (0, 1, 4), (-0.3535534, 0.0, 1.0), 1e-4),
        ("line", geometry.line(p, xyz(1.0)["X"], xyz(0.2)["X"], xyz(0.0)["X"], xyz(1.0)["X"]).distance, (0,), (-0.1,), 1e-4),
        ("coverage", geometry.coverage(box.distance, Some(box.width), 0.0, 0.02), (0, 4), (1.0, 0.0), 1e-5),
        ("linear", geometry.linear(p, xyz(1.0)["X"], xyz(0.0)["X"]), (1,), (0.5,), 1e-5),
        ("radial", geometry.radial(p, xyz(1.0)["X"], xyz(1.0)["X"]), (1,), (0.5,), 1e-5),
        ("angular", geometry.angular(p), (2,), (0.25,), 1e-5),
        ("diamond", geometry.diamond(p, xyz(1.0)["X"]), (3,), (0.5,), 1e-5),
        ("rectangular", geometry.rectangular(p, xyz(0.5)["X"], xyz(0.5)["X"]), (1,), (1.0,), 1e-5),
    )
    *values, d_heart, d_lat, d_grid, d_u, d_i, d_d = settled(sampled(identity, {"p": pts}, *(expr for _, expr, _, _, _ in cases), heart.distance, lat_d, grid.distance, *joined))

    def expected_measurement(pair: tuple[tuple[str, Expr, tuple[int, ...], tuple[float, ...], float], NDArray[numpy.float32]], /) -> None:
        (label, _, indices, expected, atol), values = pair
        numpy.testing.assert_allclose(values[list(indices)], expected, atol=atol, err_msg=label)

    seq.iter(expected_measurement)(zip(cases, values, strict=True))
    d_box, d_ell, *_ = values
    assert d_heart[0] < -0.3
    assert d_heart[4] > 0.9
    numpy.testing.assert_allclose(d_lat, d_grid, atol=1e-5)
    assert numpy.all(d_u <= numpy.minimum(d_box, d_ell) + 1e-5)
    assert numpy.all(d_i >= numpy.maximum(d_box, d_ell) - 1e-5)
    assert numpy.all(d_d >= numpy.maximum(d_box, -d_ell) - 1e-5)


@pytest.mark.parametrize(
    "border, expected, coverage",
    [
        (Border.BLACK, (0.0, 0.3, 1.0, 1.0), (0.0, 1.0, 0.0, 0.0)),
        (Border.CLAMP, (0.0, 0.3, 1.0, 1.0), (1.0, 1.0, 1.0, 1.0)),
        (Border.PERIODIC, (0.75, 0.3, 0.25, 0.75), (1.0, 1.0, 1.0, 1.0)),
        (Border.MIRROR, (0.25, 0.3, 0.75, 0.75), (1.0, 1.0, 1.0, 1.0)),
    ],
)
def test_folded_border_coordinates(identity: Identity, border: Border, expected: tuple[float, ...], coverage: tuple[float, ...]) -> None:
    """Each border mode extends coordinates outside the image according to its domain policy."""
    coords = numpy.array([-0.25, 0.3, 1.25, 2.75], dtype=numpy.float32)
    folded_coord, mask = folded(border, column("u"))
    out, visible = settled(sampled(identity, {"u": coords}, folded_coord, xyz(mask)["X"]))
    numpy.testing.assert_allclose(out, expected, atol=1e-5)
    numpy.testing.assert_allclose(visible, coverage, atol=1e-5)


def test_pinned_homography_matches_rasm_imaging_homography(identity: Identity) -> None:
    """`pinned(..., forward=True)` matches `rasm.imaging.Homography.to_image` on convex quad projections."""
    quad = Quad(corners=((0.1, 0.15), (0.85, 0.2), (0.9, 0.9), (0.15, 0.8)))
    hom_opt = settled(Homography.of(quad))
    assert hom_opt.is_some()
    rows = pin_rows(hom_opt)
    uvs = numpy.array([[0.2, 0.3, 1.0], [0.7, 0.4, 1.0], [0.5, 0.8, 1.0]], dtype=numpy.float32)

    frac = column("f", bpy.types.NodeSocketVector)
    first, second, third = (xyz(*msgspec.convert(rows[name], tuple[float, float, float])) for name in ("first", "second", "third"))
    mapped = pinned(frac, (first, second, third), forward=True)
    (out,) = settled(sampled(identity, {"f": uvs}, mapped))

    ref = hom_opt.value.to_image(uvs[:, :2].astype(numpy.float64))
    numpy.testing.assert_allclose(out[:, :2], ref, atol=1e-4)
    numpy.testing.assert_allclose(out[:, 2], numpy.ones(len(uvs), dtype=numpy.float32), atol=1e-5)


def test_framespace_placed_svd_reflection_and_singular_transparency(eval_effect: Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]) -> None:
    """`FrameSpace.placed` preserves pixels under 180-degree rotation and negative-determinant reflection, and outputs transparent black on singular scale."""
    plane = numpy.zeros((4, 4, 4), dtype=numpy.float32)
    plane[0, 0] = (1.0, 0.2, 0.1, 1.0)
    plane[0, 3] = (0.1, 1.0, 0.2, 1.0)
    plane[3, 0] = (0.2, 0.1, 1.0, 1.0)
    plane[3, 3] = (0.8, 0.8, 0.1, 1.0)

    singular = eval_effect(_PlacedRecord(scale=(0.0, 1.0)), plane, Mix.REPLACE)
    assert_pixels_close(singular, numpy.zeros_like(plane), atol=1e-5, label="svd-singular-transparent")

    reflected = eval_effect(_PlacedRecord(scale=(-1.0, 1.0)), plane, Mix.REPLACE)
    assert_pixels_close(reflected, plane[:, ::-1, :], atol=2e-2, label="svd-reflection-x")

    rotated_pi = eval_effect(_PlacedRecord(rotation=pi), plane, Mix.REPLACE)
    assert_pixels_close(rotated_pi, plane[::-1, ::-1, :], atol=2e-2, label="svd-rotate-pi")


@pytest.mark.parametrize(
    "border, expected_col", [(Border.BLACK, (0.0, 0.0, 0.0, 0.0)), (Border.CLAMP, (0.8, 0.0, 0.0, 1.0)), (Border.PERIODIC, (0.2, 0.0, 0.0, 1.0)), (Border.MIRROR, (0.8, 0.0, 0.0, 1.0))]
)
def test_extended_handles_all_four_border_modes(
    eval_effect: Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]], border: Border, expected_col: tuple[float, float, float, float]
) -> None:
    """`extended` produces exact black, clamp, periodic, and mirror samples past the right image edge."""
    ramp = numpy.array([[[0.2, 0.0, 0.0, 1.0], [0.4, 0.0, 0.0, 1.0], [0.6, 0.0, 0.0, 1.0], [0.8, 0.0, 0.0, 1.0]]] * 4, dtype=numpy.float32)
    out = eval_effect(_ExtendedRecord(border=border), ramp, Mix.REPLACE)
    assert_pixels_close(out[2, 2], numpy.array(expected_col, dtype=numpy.float32), atol=2e-2, label=f"border-{border.name}")


@pytest.mark.parametrize("rank", [1, 3, 5])
def test_ranked_batcher_sort_matches_numpy_order_statistics(eval_effect: Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]], rank: int) -> None:
    """`filters.ranked` returns exact k-th order statistics and interior/corner in-bounds tap counts."""
    vals = numpy.random.default_rng(19).uniform(0.1, 0.9, size=(4, 4)).astype(numpy.float32)
    plane = numpy.stack([vals, vals, vals, numpy.ones_like(vals)], axis=-1)
    out = eval_effect(_RankedRecord(rank=rank), plane, Mix.REPLACE)
    center_taps = sorted((vals[1, 1], vals[1, 0], vals[1, 2], vals[0, 1], vals[2, 1]), reverse=True)
    assert float(out[1, 1, 0]) == pytest.approx(center_taps[rank - 1], abs=1e-4)
    assert float(out[1, 1, 1]) == pytest.approx(5.0, abs=1e-4)
    assert float(out[0, 0, 1]) == pytest.approx(3.0, abs=1e-4)


def test_bilateral_preserves_constants_and_edges_and_block_mean_averages_quadrants(eval_effect: Callable[[CompositorRecord, NDArray[numpy.float32], Mix], NDArray[numpy.float32]]) -> None:
    """`bilateral` preserves constant fields and sharp guide edges while smoothing same-side perturbations, and `block_mean` averages 2x2 quadrants."""
    const = numpy.full((4, 4, 4), (0.35, 0.35, 0.35, 1.0), dtype=numpy.float32)
    assert_pixels_close(eval_effect(_BilateralRecord(), const, Mix.REPLACE)[..., 0], numpy.full((4, 4), 0.35, dtype=numpy.float32), atol=1e-3, label="bilateral-constant")

    step = numpy.full((8, 8, 4), (0.2, 0.2, 0.0, 1.0), dtype=numpy.float32)
    step[:, 4:, :2] = 0.8
    step[4, 2, 0] = 0.26
    bi_edge = eval_effect(_BilateralRecord(), step, Mix.REPLACE)[..., 0]
    assert float(bi_edge[4, 2]) < 0.23
    assert float(bi_edge[4, 5] - bi_edge[4, 2]) > 0.5

    quad_img = numpy.zeros((4, 4, 4), dtype=numpy.float32)
    quad_img[:2, :2] = (0.2, 0.4, 0.6, 1.0)
    quad_img[0, 0, 0] = 0.6
    quad_img[2:, 2:] = (0.8, 0.2, 0.4, 1.0)
    quad_img[..., 3] = 1.0
    bm_out = eval_effect(_BlockMeanRecord(), quad_img, Mix.REPLACE)
    assert_pixels_close(bm_out[:2, :2, 0], numpy.full((2, 2), 0.3, dtype=numpy.float32), atol=2e-3, label="block-mean-tl")
    assert_pixels_close(bm_out[2:, 2:, 0], numpy.full((2, 2), 0.8, dtype=numpy.float32), atol=2e-3, label="block-mean-br")

    def reference_block_mean(plane: NDArray[numpy.float32], *, length: float, frame_scale: float) -> NDArray[numpy.float32]:
        height, width = plane.shape[:2]
        bottom_up = plane[::-1]
        margin = 0.5 - 0.5 * frame_scale
        origin_x, origin_y = width * margin, height * margin
        span = max(width, height) * frame_scale * length
        xs = numpy.arange(width, dtype=numpy.float64) + 0.5
        ys = numpy.arange(height, dtype=numpy.float64) + 0.5
        cx = numpy.floor((xs - origin_x) / span)
        cy = numpy.floor((ys - origin_y) / span)
        x0 = numpy.maximum(numpy.ceil(cx * span + origin_x - 0.5).astype(int), 0)
        x1 = numpy.minimum(numpy.ceil((cx + 1.0) * span + origin_x - 0.5).astype(int), width)
        y0 = numpy.maximum(numpy.ceil(cy * span + origin_y - 0.5).astype(int), 0)
        y1 = numpy.minimum(numpy.ceil((cy + 1.0) * span + origin_y - 0.5).astype(int), height)
        expected = numpy.array([[bottom_up[y0[y] : y1[y], x0[x] : x1[x]].mean(axis=(0, 1)) for x in range(width)] for y in range(height)], dtype=numpy.float32)
        return expected[::-1]

    rng = numpy.random.default_rng(41)
    non_pow2 = rng.uniform(0.1, 2.5, size=(5, 7, 4)).astype(numpy.float32)
    bm_frac = eval_effect(_BlockMeanRecord(length=0.45, frame_scale=0.8), non_pow2, Mix.REPLACE)
    assert_pixels_close(bm_frac, reference_block_mean(non_pow2, length=0.45, frame_scale=0.8), atol=2e-3, label="block-mean-nonpow2-fractional-origin")

    odd_span = rng.uniform(0.05, 1.8, size=(7, 7, 4)).astype(numpy.float32)
    bm_odd = eval_effect(_BlockMeanRecord(length=3.0 / 7.0, frame_scale=1.0), odd_span, Mix.REPLACE)
    assert_pixels_close(bm_odd, reference_block_mean(odd_span, length=3.0 / 7.0, frame_scale=1.0), atol=2e-3, label="block-mean-span3-bit-headroom")
