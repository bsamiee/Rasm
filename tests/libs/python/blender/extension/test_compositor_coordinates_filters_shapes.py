"""Compositor coordinates (`FrameSpace.placed` SVD/singular, `pinned` homography, `folded`/`extended` borders), filters (`ranked` Batcher sort, `bilateral`, `block_mean`), and all 10 `shapes` SDF primitives & `Join` booleans."""

from collections.abc import Callable
from functools import partial
from math import pi

import bpy
from expression import Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.pixels import assert_pixels_close
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.records import Mix
from rasm.compositing.operations import filters, shapes
from rasm.compositing.operations.coordinates import Border, extended, folded, FrameSpace, pin_rows, pinned
from rasm.compositing.operations.filters import bilateral, block_mean
from rasm.compositing.operations.shapes import Join
from rasm.nodes.expressions.terms import Expr, rgba, vector, xyz
from rasm.nodes.geometry.fields import column
from rasm.nodes.geometry.sampling import sampled
from rasm.rasters.geometry.frames import Homography, Quad
from rasm.testing.arrays import swatch_row
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_sdf_primitives_join_coverage_and_gradients_match_analytic_oracles(identity: Identity) -> None:
    """All 10 `geometry` SDF primitives, smooth `Join` booleans, `coverage`, gradients, match closed-form analytic values."""
    pts = numpy.array([[0.0, 0.0, 0.0], [0.5, 0.0, 0.0], [0.0, 0.5, 0.0], [0.25, 0.25, 0.0], [1.5, 0.0, 0.0]], dtype=numpy.float32)
    p = column("p", bpy.types.NodeSocketVector)
    box = shapes.box(p, xyz(0.8)["X"], xyz(0.4)["X"], xyz(0.0)["X"])
    ellipse = shapes.ellipse(p, xyz(1.0)["X"], xyz(1.0)["X"], xyz(2.0)["X"])
    heart = shapes.heart(p, xyz(1.0)["X"])
    lat_d, _ = shapes.lattice(p, xyz(0.5)["X"], xyz(0.5)["X"], xyz(0.0)["X"], xyz(0.1)["X"])
    grid = shapes.grid(p, xyz(0.5)["X"], xyz(0.5)["X"], xyz(0.1)["X"], xyz(0.0)["X"])
    joined = tuple(box.joined(ellipse, xyz(0.1)["X"], join).distance for join in (Join.UNION, Join.INTERSECTION, Join.DIFFERENCE))
    cases = (
        ("box", box.distance, (0, 1), (-0.2, 0.1), 1e-4),
        ("ellipse", ellipse.distance, (0, 1), (-0.5, 0.0), 1e-4),
        ("stroke", shapes.stroke(p, xyz(-0.2, 0.0), xyz(0.2, 0.0), 0.1, 0.1).distance, (0, 1), (-0.1, 0.2), 1e-4),
        ("cross", shapes.cross(p, xyz(1.0)["X"], xyz(0.2)["X"], xyz(1.0)["X"], xyz(0.0)["X"]).distance, (0, 4), (-0.1, 1.0), 1e-4),
        ("triangle", shapes.triangle(p, xyz(-0.5, -0.5), xyz(0.5, -0.5), xyz(0.0, 0.5), xyz(0.0)["X"]).distance, (0, 4), (-0.2236068, 1.118034), 1e-4),
        ("polygon", shapes.polygon(p, xyz(0.5)["X"], 4.0, xyz(0.0)["X"], xyz(0.0)["X"]).distance, (0, 1, 4), (-0.3535534, 0.0, 1.0), 1e-4),
        ("line", shapes.line(p, xyz(1.0)["X"], xyz(0.2)["X"], xyz(0.0)["X"], xyz(1.0)["X"]).distance, (0,), (-0.1,), 1e-4),
        ("coverage", shapes.coverage(box.distance, Some(box.width), 0.0, 0.02), (0, 4), (1.0, 0.0), 1e-5),
        ("linear", shapes.linear(p, xyz(1.0)["X"], xyz(0.0)["X"]), (1,), (0.5,), 1e-5),
        ("radial", shapes.radial(p, xyz(1.0)["X"], xyz(1.0)["X"]), (1,), (0.5,), 1e-5),
        ("angular", shapes.angular(p), (2,), (0.25,), 1e-5),
        ("diamond", shapes.diamond(p, xyz(1.0)["X"]), (3,), (0.5,), 1e-5),
        ("rectangular", shapes.rectangular(p, xyz(0.5)["X"], xyz(0.5)["X"]), (1,), (1.0,), 1e-5),
    )
    *values, d_heart, d_lat, d_grid, d_u, d_i, d_d = settled(sampled(identity.manifest.id, {"p": pts}, *(expr for _, expr, _, _, _ in cases), heart.distance, lat_d, grid.distance, *joined))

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
    out, visible = settled(sampled(identity.manifest.id, {"u": coords}, folded_coord, xyz(mask)["X"]))
    numpy.testing.assert_allclose(out, expected, atol=1e-5)
    numpy.testing.assert_allclose(visible, coverage, atol=1e-5)


def test_pinned_homography_matches_rasm_imaging_homography(identity: Identity) -> None:
    """Forward corner pinning follows the homography of a convex quadrilateral."""
    quad = Quad(corners=((0.1, 0.15), (0.85, 0.2), (0.9, 0.9), (0.15, 0.8)))
    homography = settled(Homography.of(quad))
    rows = pin_rows(homography)
    uvs = numpy.array([[0.2, 0.3, 1.0], [0.7, 0.4, 1.0], [0.5, 0.8, 1.0]], dtype=numpy.float32)

    frac = column("f", bpy.types.NodeSocketVector)
    first, second, third = (xyz(*msgspec.convert(rows[name], tuple[float, float, float])) for name in ("first", "second", "third"))
    mapped = pinned(frac, (first, second, third), forward=True)
    (out,) = settled(sampled(identity.manifest.id, {"f": uvs}, mapped))

    ref = homography.value.to_image(uvs[:, :2].astype(numpy.float64))
    numpy.testing.assert_allclose(out[:, :2], ref, atol=1e-4)
    numpy.testing.assert_allclose(out[:, 2], numpy.ones(len(uvs), dtype=numpy.float32), atol=1e-5)


def test_framespace_placed_svd_reflection_and_singular_transparency(eval_graph: Callable[[Callable[[GraphInputs], Expr], NDArray[numpy.float32], Mix], NDArray[numpy.float32]]) -> None:
    """`FrameSpace.placed` preserves pixels under 180-degree rotation and negative-determinant reflection, and outputs transparent black on singular scale."""
    plane = numpy.zeros((4, 4, 4), dtype=numpy.float32)
    plane[0, 0] = (1.0, 0.2, 0.1, 1.0)
    plane[0, 3] = (0.1, 1.0, 0.2, 1.0)
    plane[3, 0] = (0.2, 0.1, 1.0, 1.0)
    plane[3, 3] = (0.8, 0.8, 0.1, 1.0)

    def placed(shell: GraphInputs, rotation: float, scale: float) -> Expr:
        space = shell.space
        transform = space.placement((0.0, 0.0, 0.0), rotation, (scale, 1.0, 1.0), (0.0, 0.0, 0.0), (0.5, 0.5, 0.0))
        return space.placed(shell.color, transform)

    cases = ((0.0, 0.0, numpy.zeros_like(plane), 1e-5, "svd-singular-transparent"), (0.0, -1.0, plane[:, ::-1, :], 2e-2, "svd-reflection-x"), (pi, 1.0, plane[::-1, ::-1, :], 2e-2, "svd-rotate-pi"))

    for rotation, scale, expected, tolerance, label in cases:
        assert_pixels_close(eval_graph(partial(placed, rotation=rotation, scale=scale), plane, Mix.REPLACE), expected, atol=tolerance, label=label)


@pytest.mark.parametrize(
    "border, expected_col", [(Border.BLACK, (0.0, 0.0, 0.0, 0.0)), (Border.CLAMP, (0.8, 0.0, 0.0, 1.0)), (Border.PERIODIC, (0.2, 0.0, 0.0, 1.0)), (Border.MIRROR, (0.8, 0.0, 0.0, 1.0))]
)
def test_extended_handles_all_four_border_modes(
    eval_graph: Callable[[Callable[[GraphInputs], Expr], NDArray[numpy.float32], Mix], NDArray[numpy.float32]], border: Border, expected_col: tuple[float, float, float, float]
) -> None:
    """`extended` produces exact black, clamp, periodic, and mirror samples past the right image edge."""
    ramp = swatch_row(tuple((red, 0.0, 0.0, 1.0) for red in (0.2, 0.4, 0.6, 0.8)))

    def graph(shell: GraphInputs) -> Expr:
        space = shell.space
        uv = space.sampled(vector("ADD", space.fraction, (0.5, 0.0, 0.0)))
        return extended(shell.color, uv, border, clipped=False, interpolation="Nearest")

    out = eval_graph(graph, ramp, Mix.REPLACE)
    assert_pixels_close(out[2, 2], numpy.array(expected_col, dtype=numpy.float32), atol=2e-2, label=f"border-{border.name}")


@pytest.mark.parametrize("rank", [1, 3, 5])
def test_ranked_batcher_sort_matches_numpy_order_statistics(eval_graph: Callable[[Callable[[GraphInputs], Expr], NDArray[numpy.float32], Mix], NDArray[numpy.float32]], rank: int) -> None:
    """The native compositor returns order statistics and in-bounds tap counts."""
    vals = numpy.random.default_rng(19).uniform(0.1, 0.9, size=(4, 4)).astype(numpy.float32)
    plane = numpy.stack([vals, vals, vals, numpy.ones_like(vals)], axis=-1)

    def graph(shell: GraphInputs) -> Expr:
        offsets = ((0.0, 0.0), (-1.0, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, 1.0))
        value, count = filters.ranked(shell.color["Red"], offsets, rank)
        return rgba(value, count, 0.0, 1.0)

    out = eval_graph(graph, plane, Mix.REPLACE)
    center_taps = sorted((vals[1, 1], vals[1, 0], vals[1, 2], vals[0, 1], vals[2, 1]), reverse=True)
    assert float(out[1, 1, 0]) == pytest.approx(center_taps[rank - 1], abs=1e-4)
    assert float(out[1, 1, 1]) == pytest.approx(5.0, abs=1e-4)
    assert float(out[0, 0, 1]) == pytest.approx(3.0, abs=1e-4)


def test_bilateral_preserves_constants_and_edges_and_block_mean_averages_quadrants(eval_graph: Callable[[Callable[[GraphInputs], Expr], NDArray[numpy.float32], Mix], NDArray[numpy.float32]]) -> None:
    """`bilateral` preserves constant fields and sharp guide edges while smoothing same-side perturbations, and `block_mean` averages 2x2 quadrants."""

    def filtered(shell: GraphInputs) -> Expr:
        value = bilateral(shell.color["Red"], shell.color["Green"], shell.color["Alpha"], shell.space, 0.0, bounds=(0.0, 1.0), pairs=2, radius=0.5)
        return rgba(value, value, value, 1.0)

    const = numpy.full((4, 4, 4), (0.35, 0.35, 0.35, 1.0), dtype=numpy.float32)
    assert_pixels_close(eval_graph(filtered, const, Mix.REPLACE)[..., 0], const[..., 0], atol=1e-3, label="bilateral-constant")

    step = numpy.full((8, 8, 4), (0.2, 0.2, 0.0, 1.0), dtype=numpy.float32)
    step[:, 4:, :2] = 0.8
    step[4, 2, 0] = 0.26
    bi_edge = eval_graph(filtered, step, Mix.REPLACE)[..., 0]
    assert float(bi_edge[4, 2]) < 0.23
    assert float(bi_edge[4, 5] - bi_edge[4, 2]) > 0.5

    quad_img = numpy.zeros((4, 4, 4), dtype=numpy.float32)
    quad_img[:2, :2] = (0.2, 0.4, 0.6, 1.0)
    quad_img[0, 0, 0] = 0.6
    quad_img[2:, 2:] = (0.8, 0.2, 0.4, 1.0)
    quad_img[..., 3] = 1.0

    def averaged(shell: GraphInputs, length: float, scale: float = 1.0) -> Expr:
        frame = shell.space if scale == 1.0 else FrameSpace.of(shell.color, 1.0, scale)
        return block_mean(frame, shell.color, length)

    bm_out = eval_graph(partial(averaged, length=0.5), quad_img, Mix.REPLACE)
    assert_pixels_close(bm_out[:2, :2, 0], numpy.full((2, 2), 0.3, dtype=numpy.float32), atol=2e-3, label="block-mean-tl")
    assert_pixels_close(bm_out[2:, 2:, 0], numpy.full((2, 2), 0.8, dtype=numpy.float32), atol=2e-3, label="block-mean-br")

    def reference_block_mean(plane: NDArray[numpy.float32], length: float, scale: float, /) -> NDArray[numpy.float32]:
        height, width = plane.shape[:2]
        shape = numpy.array((height, width))
        centers = numpy.indices((height, width), dtype=numpy.float64).reshape(2, -1).T + 0.5
        origin = shape * (1.0 - scale) / 2.0
        span = max(height, width) * scale * length
        tiles = numpy.floor((centers - origin) / span)
        _, index, counts = numpy.unique(tiles, axis=0, return_inverse=True, return_counts=True)
        means = numpy.stack(tuple(numpy.bincount(index, weights=channel) / counts for channel in plane[::-1].reshape(-1, plane.shape[-1]).T), axis=-1)
        return means[index].reshape(plane.shape)[::-1].astype(numpy.float32)

    rng = numpy.random.default_rng(41)

    cases = ((0.1, 2.5, (5, 7, 4), 0.45, 0.8, "block-mean-fractional-origin"), (0.05, 1.8, (7, 7, 4), 3.0 / 7.0, 1.0, "block-mean-odd-span"))
    for low, high, shape, length, scale, label in cases:
        plane = rng.uniform(low, high, size=shape).astype(numpy.float32)
        out = eval_graph(partial(averaged, length=length, scale=scale), plane, Mix.REPLACE)
        assert_pixels_close(out, reference_block_mean(plane, length, scale), atol=2e-3, label=label)
