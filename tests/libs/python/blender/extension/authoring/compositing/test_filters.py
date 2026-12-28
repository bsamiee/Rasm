"""Compare native shape fields and compositor pixels with geometric and array references."""

from collections.abc import Callable
from functools import partial
from math import pi

import bpy
from expression import Some
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.pixels import assert_pixels_close
from rasm.compositing.effects.graph_inputs import GraphInputs
from rasm.compositing.effects.records import Mix
from rasm.compositing.operations import filters, shapes
from rasm.compositing.operations.coordinates import Border, extended, folded, FrameSpace, pin_rows, pinned
from rasm.compositing.operations.filters import bilateral, block_mean
from rasm.compositing.operations.shapes import Join
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, vector_math
from rasm.nodes.geometry.attributes import named_attribute
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.rasters.frames import Homography, Quad
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------

type EvaluateGraph = Callable[[Callable[[GraphInputs], Expr | Outcome[Expr]], NDArray[numpy.float32], Mix], NDArray[numpy.float32]]

# --- [TESTS] ----------------------------------------------------------------------------


def test_sdf_primitives_join_coverage_and_gradients_match_analytic_oracles(addon: Addon) -> None:
    """Compare signed distances, coverage, gradients, and smooth joins with analytic values."""
    pts = numpy.array([[0.0, 0.0, 0.0], [0.5, 0.0, 0.0], [0.0, 0.5, 0.0], [0.25, 0.25, 0.0], [1.5, 0.0, 0.0], [0.4, 0.2, 0.0], [0.25, 0.7, 0.0]], dtype=numpy.float32)
    p = named_attribute("p", bpy.types.NodeSocketVector)
    box = shapes.box(p, combine_xyz(0.8)["X"], combine_xyz(0.4)["X"], combine_xyz(0.0)["X"])
    ellipse = shapes.ellipse(p, combine_xyz(1.0)["X"], combine_xyz(1.0)["X"], combine_xyz(2.0)["X"])
    heart = shapes.heart(p, combine_xyz(1.0)["X"])
    lattice_distance, cell = shapes.lattice(p, combine_xyz(0.5)["X"], combine_xyz(0.5)["X"], combine_xyz(0.5)["X"], combine_xyz(0.1)["X"])
    grid = shapes.grid(p, combine_xyz(0.5)["X"], combine_xyz(0.5)["X"], combine_xyz(0.1)["X"], combine_xyz(0.5)["X"])
    joined = tuple(box.joined(ellipse, combine_xyz(0.1)["X"], join).distance for join in (Join.UNION, Join.INTERSECTION, Join.DIFFERENCE))
    cases = (
        ("box", box.distance, (0, 1), (-0.2, 0.1), 1e-4),
        ("ellipse", ellipse.distance, (0, 1), (-0.5, 0.0), 1e-4),
        ("stroke", shapes.stroke(p, combine_xyz(-0.2, 0.0), combine_xyz(0.2, 0.0), 0.1, 0.1).distance, (0, 1), (-0.1, 0.2), 1e-4),
        ("cross", shapes.cross(p, combine_xyz(1.0)["X"], combine_xyz(0.2)["X"], combine_xyz(1.0)["X"], combine_xyz(0.0)["X"]).distance, (0, 4), (-0.1, 1.0), 1e-4),
        ("triangle", shapes.triangle(p, combine_xyz(-0.5, -0.5), combine_xyz(0.5, -0.5), combine_xyz(0.0, 0.5), combine_xyz(0.0)["X"]).distance, (0, 4), (-0.2236068, 1.118034), 1e-4),
        ("polygon", shapes.polygon(p, combine_xyz(0.5)["X"], 4.0, combine_xyz(0.0)["X"], combine_xyz(0.0)["X"]).distance, (0, 1, 4), (-0.3535534, 0.0, 1.0), 1e-4),
        ("line", shapes.line(p, combine_xyz(1.0)["X"], combine_xyz(0.2)["X"], combine_xyz(0.0)["X"], combine_xyz(1.0)["X"]).distance, (0,), (-0.1,), 1e-4),
        ("coverage", shapes.coverage(box.distance, Some(box.width), 0.0, 0.02), (0, 4, 5), (1.0, 0.0, 0.5), 1e-5),
        ("linear", shapes.linear(p, combine_xyz(1.0)["X"], combine_xyz(0.0)["X"]), (1,), (0.5,), 1e-5),
        ("radial", shapes.radial(p, combine_xyz(1.0)["X"], combine_xyz(1.0)["X"]), (1,), (0.5,), 1e-5),
        ("angular", shapes.angular(p), (2,), (0.25,), 1e-5),
        ("diamond", shapes.diamond(p, combine_xyz(1.0)["X"]), (3,), (0.5,), 1e-5),
        ("rectangular", shapes.rectangular(p, combine_xyz(0.5)["X"], combine_xyz(0.5)["X"]), (1,), (1.0,), 1e-5),
    )
    *values, heart_distance, mortar, grid_distance, cells, union, intersection, difference = settled(
        evaluate_fields(addon.manifest.id, {"p": pts}, *(expr for _, expr, _, _, _ in cases), heart.distance, lattice_distance, grid.distance, cell, *joined)
    )
    for (label, _, indices, expected, atol), value in zip(cases, values, strict=True):
        numpy.testing.assert_allclose(value[list(indices)], expected, atol=atol, err_msg=label)

    assert heart_distance[0] < -0.3
    assert heart_distance[4] > 0.9
    expected_mortar = (-0.05, -0.05, -0.05, 0.2, -0.05, 0.05, -0.05)
    numpy.testing.assert_allclose(mortar, expected_mortar, atol=1e-5)
    numpy.testing.assert_allclose(grid_distance, expected_mortar, atol=1e-5)
    numpy.testing.assert_array_equal(cells, [[0, 0, 0], [1, 0, 0], [-1, 1, 0], [0, 0, 0], [3, 0, 0], [0, 0, 0], [0, 1, 0]])

    delta = 0.5 - numpy.hypot(0.4, 0.2)
    correction = (0.1 - delta) ** 2 / 0.4
    numpy.testing.assert_allclose((union[5], intersection[5], difference[5]), (-delta - correction, correction, delta + correction), atol=1e-5)
    numpy.testing.assert_allclose((union[4], intersection[4], difference[4]), (1.0, 1.1, 1.1), atol=1e-5)


@pytest.mark.parametrize(
    "border, expected, coverage",
    [
        (Border.BLACK, (0.0, 0.3, 1.0, 1.0), (0.0, 1.0, 0.0, 0.0)),
        (Border.CLAMP, (0.0, 0.3, 1.0, 1.0), (1.0, 1.0, 1.0, 1.0)),
        (Border.PERIODIC, (0.75, 0.3, 0.25, 0.75), (1.0, 1.0, 1.0, 1.0)),
        (Border.MIRROR, (0.25, 0.3, 0.75, 0.75), (1.0, 1.0, 1.0, 1.0)),
    ],
)
def test_folded_border_coordinates(addon: Addon, border: Border, expected: tuple[float, ...], coverage: tuple[float, ...]) -> None:
    """Check folded coordinates and coverage across four border modes."""
    coords = numpy.array([-0.25, 0.3, 1.25, 2.75], dtype=numpy.float32)
    folded_coord, mask = folded(border, named_attribute("u"))
    out, visible = settled(evaluate_fields(addon.manifest.id, {"u": coords}, folded_coord, combine_xyz(mask)["X"]))
    numpy.testing.assert_allclose(out, expected, atol=1e-5)
    numpy.testing.assert_allclose(visible, coverage, atol=1e-5)


def test_corner_pin_maps_both_directions_and_preserves_coverage(addon: Addon) -> None:
    """Project points through a known homography in both directions."""
    matrix = numpy.array([[0.72, 0.06, 0.12], [-0.04, 0.7, 0.19], [0.24, -0.15, 1.0]])

    def project(points: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        homogeneous = points @ matrix.T
        return numpy.asarray(homogeneous[:, :2] / homogeneous[:, 2, None], dtype=numpy.float64)

    unit_corners = numpy.array([[0.0, 1.0, 1.0], [1.0, 1.0, 1.0], [1.0, 0.0, 1.0], [0.0, 0.0, 1.0]])
    rows = pin_rows(settled(Homography.of(Quad.of(project(unit_corners)))))
    first, second, third = (combine_xyz(*msgspec.convert(rows[name], tuple[float, float, float])) for name in ("first", "second", "third"))
    corners = (first, second, third)
    unit = numpy.array([[0.2, 0.3, 1.0], [0.7, 0.4, 1.0], [0.5, 0.8, 1.0]])
    coverage = numpy.array([1.0, 0.25, 0.0])
    mapped = numpy.column_stack((project(unit), coverage))
    unit[:, 2] = coverage
    vector_type = bpy.types.NodeSocketVector

    forward, inverse = settled(
        evaluate_fields(
            addon.manifest.id,
            {"unit": unit, "warped": mapped},
            pinned(named_attribute("unit", vector_type), corners, forward=True),
            pinned(named_attribute("warped", vector_type), corners, forward=False),
        )
    )
    numpy.testing.assert_allclose(forward, mapped, atol=1e-5)
    numpy.testing.assert_allclose(inverse, unit, atol=1e-5)


def test_framespace_placed_svd_reflection_and_singular_transparency(eval_graph: EvaluateGraph) -> None:
    """Compare native reflection, rotation, and singular placement with an asymmetric plate."""
    plane = numpy.zeros((4, 4, 4), dtype=numpy.float32)
    plane[0, 0] = (1.0, 0.2, 0.1, 1.0)
    plane[0, 3] = (0.1, 1.0, 0.2, 1.0)
    plane[3, 0] = (0.2, 0.1, 1.0, 1.0)
    plane[3, 3] = (0.8, 0.8, 0.1, 1.0)
    plane[1, 2] = (1.7, 0.15, 0.4, 0.25)

    def placed(shell: GraphInputs, rotation: float, scale: float) -> Expr:
        space = shell.space
        transform = space.placement((0.0, 0.0, 0.0), rotation, (scale, 1.0, 1.0), (0.0, 0.0, 0.0), (0.5, 0.5, 0.0))
        return space.placed(shell.color, transform)

    cases = ((0.0, 0.0, numpy.zeros_like(plane), 1e-5, "svd-singular-transparent"), (0.0, -1.0, plane[:, ::-1, :], 2e-2, "svd-reflection-x"), (pi, 1.0, plane[::-1, ::-1, :], 2e-2, "svd-rotate-pi"))

    for rotation, scale, expected, tolerance, label in cases:
        assert_pixels_close(eval_graph(partial(placed, rotation=rotation, scale=scale), plane, Mix.REPLACE), expected, atol=tolerance, label=label)


@pytest.mark.parametrize(
    "border, expected_red, expected_alpha",
    [
        (Border.BLACK, (0.6, 0.8, 0.0, 0.0), (1.0, 1.0, 0.0, 0.0)),
        (Border.CLAMP, (0.6, 0.8, 0.8, 0.8), (1.0,) * 4),
        (Border.PERIODIC, (0.6, 0.8, 0.2, 0.4), (1.0,) * 4),
        (Border.MIRROR, (0.6, 0.8, 0.8, 0.6), (1.0,) * 4),
    ],
)
def test_extended_samples_the_full_shifted_row(eval_graph: EvaluateGraph, border: Border, expected_red: tuple[float, ...], expected_alpha: tuple[float, ...]) -> None:
    """Compare shifted compositor samples across the entire data window."""
    ramp = numpy.tile(numpy.asarray(tuple((red, 0.0, 0.0, 1.0) for red in (0.2, 0.4, 0.6, 0.8)), dtype=numpy.float32), (4, 1, 1))

    def graph(shell: GraphInputs) -> Expr:
        space = shell.space
        uv = space.sampled(vector_math("ADD", space.fraction, (0.5, 0.0, 0.0)))
        return extended(shell.color, uv, border, clipped=False, interpolation="Nearest")

    expected = numpy.zeros_like(ramp)
    expected[..., 0], expected[..., 3] = expected_red, expected_alpha
    assert_pixels_close(eval_graph(graph, ramp, Mix.REPLACE), expected, atol=1e-4, label=border.name)


@pytest.mark.parametrize("rank", [1, 3, 5])
def test_ranked_matches_signed_order_statistics_at_each_pixel(eval_graph: EvaluateGraph, rank: int) -> None:
    """Rank signed samples while excluding taps outside the image."""
    values = numpy.random.default_rng(19).uniform(-0.9, 0.9, size=(5, 7)).astype(numpy.float32)
    plane = numpy.stack([values, values, values, numpy.ones_like(values)], axis=-1)
    offsets = ((0, 0), (-1, 0), (2, 0), (0, -1), (1, 1))

    def graph(shell: GraphInputs) -> Expr:
        value, count = filters.ranked(shell.color["Red"], offsets, rank)
        return combine_color(value, count, 0.0, 1.0)

    height, width = values.shape
    y, x = numpy.indices(values.shape)
    taps = numpy.stack([
        numpy.where((x + dx >= 0) & (x + dx < width) & (y - dy >= 0) & (y - dy < height), values[numpy.clip(y - dy, 0, height - 1), numpy.clip(x + dx, 0, width - 1)], -numpy.inf) for dx, dy in offsets
    ])
    ordered = numpy.sort(taps, axis=0)[-rank]
    out = eval_graph(graph, plane, Mix.REPLACE)
    numpy.testing.assert_allclose(out[..., 0], numpy.where(numpy.isfinite(ordered), ordered, 0.0), atol=1e-4)
    numpy.testing.assert_array_equal(out[..., 1], numpy.isfinite(taps).sum(axis=0))


def test_bilateral_preserves_constants_and_edges_and_block_mean_averages_quadrants(eval_graph: EvaluateGraph) -> None:
    """Keep guide edges sharp and average rectangular pixel blocks."""

    def filtered(shell: GraphInputs) -> Expr:
        value = bilateral(shell.color["Red"], shell.color["Green"], shell.color["Alpha"], shell.space, 0.0, bounds=(0.0, 1.0), pairs=2, radius=0.5)
        return combine_color(value, value, value, 1.0)

    const = numpy.full((4, 4, 4), (0.35, 0.35, 0.35, 1.0), dtype=numpy.float32)
    assert_pixels_close(eval_graph(filtered, const, Mix.REPLACE)[..., 0], const[..., 0], atol=1e-3, label="bilateral-constant")

    step = numpy.full((8, 8, 4), (0.2, 0.2, 0.0, 1.0), dtype=numpy.float32)
    step[:, 4:, :2] = 0.8
    step[4, 2, 0] = 0.26
    bi_edge = eval_graph(filtered, step, Mix.REPLACE)[..., 0]
    assert float(bi_edge[4, 2]) < 0.23
    assert float(bi_edge[4, 5] - bi_edge[4, 2]) > 0.5

    def averaged(shell: GraphInputs, length: float, scale: float = 1.0) -> Expr:
        frame = shell.space if scale == 1.0 else FrameSpace.of(shell.color, 1.0, scale)
        return block_mean(frame, shell.color, length)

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
