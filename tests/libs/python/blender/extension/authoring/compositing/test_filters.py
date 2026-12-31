"""Shapes, placements and filters of the compositor against geometry and plain array code."""

from collections.abc import Callable
from contextlib import ExitStack
from math import pi
from typing import override

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.compositing import EffectPreview
from rasm.blender_host.pixels import assert_pixels_close, solid_frame
from rasm.compositing.effects.catalog import EffectCatalog, Phase, SceneEffects
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations import filters, shapes
from rasm.compositing.operations.coordinates import Border, extended, FrameSpace, pin_rows, pinned, Placement, wrapped
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, vector_math
from rasm.nodes.geometry.evaluation import evaluate_fields
from rasm.nodes.geometry.fields import named_attribute
from rasm.rasters.frames import Homography, Quad
from rasm.records.faults import Outcome
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _sample(shown: EffectPreview, graph: Callable[[GraphInputs], Expr], plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Evaluate a graph as an effect without controls that replaces the picture."""

    class GraphSample(CompositorRecord, frozen=True, kw_only=True):
        @override
        def graph(self, inputs: GraphInputs) -> Outcome[Expr]:
            return Ok(graph(inputs))

    effect: CompositorEffect = CompositorEffect(GraphSample, mix=Mix.REPLACE)
    catalog = EffectCatalog(phases=(Phase(key="sample", members=(effect,)),))
    with ExitStack() as scope:
        settled(SceneEffects(shown.scene, catalog, shown.addon.manifest.id).place(Entry(GraphSample()), scope=scope))
        return shown.sample(tuple(shown.scene.compositor_effects), plane)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [GEOMETRY]


def test_shapes_and_gradients_measure_the_distances_geometry_gives(addon: Addon) -> None:
    """Distances to each outline at points worked out by hand, below zero inside, and the round seam a smooth join adds."""
    middle, right, top, inner, far, off, high, low, lobe = range(9)
    points = numpy.array([[0.0, 0.0], [0.5, 0.0], [0.0, 0.5], [0.25, 0.25], [1.5, 0.0], [0.4, 0.2], [0.25, 0.7], [0.0, -0.5], [0.226541, 0.5]])
    point = named_attribute("point", bpy.types.NodeSocketVector)
    box, circle = shapes.box(point, 0.8, 0.4, 0.0), shapes.ellipse(point, 1.0, 1.0)
    mortar, cell = shapes.lattice(point, 0.5, 0.5, 0.5, 0.1)
    radial = float(numpy.hypot(0.4, 0.2)) - 0.5
    seam = (0.1 + radial) ** 2 / 0.4
    joints = {middle: -0.05, right: -0.05, top: -0.05, inner: 0.2, far: -0.05, off: 0.05, high: -0.05}
    outlines: dict[str, tuple[Expr, dict[int, float]]] = {
        "box": (box.distance, {middle: -0.2, right: 0.1}),
        "circle": (circle.distance, {middle: -0.5, right: 0.0, far: 1.0}),
        "stroke": (shapes.stroke(point, combine_xyz(-0.2), combine_xyz(0.2), 0.1, 0.1).distance, {middle: -0.1, right: 0.2}),
        "line": (shapes.line(point, 1.0, 0.2, 0.0, 1.0).distance, {middle: -0.1}),
        "cross": (shapes.cross(point, 1.0, 0.2, 1.0, 0.0).distance, {middle: -0.1, far: 1.0}),
        "triangle": (shapes.triangle(point, combine_xyz(-0.5, -0.5), combine_xyz(0.5, -0.5), combine_xyz(0.0, 0.5), 0.0).distance, {middle: -0.2236068, far: 1.118034}),
        "square": (shapes.polygon(point, 0.5, 4.0, 0.0, 0.0).distance, {middle: -0.3535534, right: 0.0, far: 1.0}),
        "heart": (shapes.heart(point, 1.0).distance, {middle: -0.3535534, low: 0.0, lobe: 0.0}),
    }
    measures: dict[str, tuple[Expr, dict[int, float]]] = {
        "coverage": (shapes.coverage(box.distance, box.width, 0.0, 0.02), {middle: 1.0, far: 0.0, off: 0.5}),
        "grid": (shapes.grid(point, 0.5, 0.5, 0.1, 0.5).distance, joints),
        "bricks": (mortar, joints),
        "union": (box.joined(circle, 0.1, shapes.Join.UNION).distance, {off: radial - seam, far: 1.0}),
        "intersection": (box.joined(circle, 0.1, shapes.Join.INTERSECTION).distance, {off: seam, far: 1.1}),
        "difference": (box.joined(circle, 0.1, shapes.Join.DIFFERENCE).distance, {off: seam - radial, far: 1.1}),
        "linear": (shapes.linear(point, 1.0, 0.0), {right: 0.5}),
        "radial": (shapes.radial(point, 1.0, 1.0), {right: 0.5}),
        "angular": (shapes.angular(point), {top: 0.25}),
        "diamond": (shapes.diamond(point, 1.0), {inner: 0.5}),
        "rectangular": (shapes.rectangular(point, 0.5, 0.5), {right: 1.0}),
    }
    cases = tuple((name, atol, *case) for atol, held in ((1e-4, outlines), (1e-5, measures)) for name, case in held.items())
    fields = numpy.column_stack((points, numpy.zeros(len(points))))
    *found, cells = settled(evaluate_fields(addon.manifest.id, {"point": fields}, *(expression for _, _, expression, _ in cases), cell))
    for (name, atol, _, expected), values in zip(cases, found, strict=True):
        numpy.testing.assert_allclose(values[list(expected)], list(expected.values()), atol=atol, err_msg=name)
    numpy.testing.assert_array_equal(cells[list(joints)], [[0, 0, 0], [1, 0, 0], [-1, 1, 0], [0, 0, 0], [3, 0, 0], [0, 0, 0], [0, 1, 0]])


@pytest.mark.parametrize(
    "border, coordinates, coverage, reds, alphas",
    [
        (Border.BLACK, (0.0, 0.3, 1.0, 1.0), (0.0, 1.0, 0.0, 0.0), (0.6, 0.8, 0.0, 0.0), (1.0, 1.0, 0.0, 0.0)),
        (Border.CLAMP, (0.0, 0.3, 1.0, 1.0), (1.0,) * 4, (0.6, 0.8, 0.8, 0.8), (1.0,) * 4),
        (Border.PERIODIC, (0.75, 0.3, 0.25, 0.75), (1.0,) * 4, (0.6, 0.8, 0.2, 0.4), (1.0,) * 4),
        (Border.MIRROR, (0.25, 0.3, 0.75, 0.75), (1.0,) * 4, (0.6, 0.8, 0.8, 0.6), (1.0,) * 4),
    ],
)
def test_borders_repeat_a_picture_as_openimageio_wraps_it(
    shown: EffectPreview, border: Border, coordinates: tuple[float, ...], coverage: tuple[float, ...], reds: tuple[float, ...], alphas: tuple[float, ...]
) -> None:
    """Coordinates fold back at each edge. A row shifted half a frame continues with transparency, its last pixel, itself or its mirror."""
    term = combine_xyz(*wrapped(border, named_attribute("place")))
    (field,) = settled(evaluate_fields(shown.addon.manifest.id, {"place": numpy.array([-0.25, 0.3, 1.25, 2.75])}, term))
    numpy.testing.assert_allclose(field[:, :2], numpy.column_stack((coordinates, coverage)), atol=1e-5)

    def shifted(inputs: GraphInputs) -> Expr:
        space = inputs.space
        return extended(inputs.color, space.sampled(vector_math("ADD", space.fraction, (0.5, 0.0, 0.0))), border, clipped=False, interpolation="Nearest")

    row = solid_frame(4, 0.0)
    row[..., 0] = (0.2, 0.4, 0.6, 0.8)
    continued = numpy.zeros_like(row)
    continued[..., 0], continued[..., 3] = reds, alphas
    assert_pixels_close(_sample(shown, shifted, row), continued, label=border.name)


def test_corner_pin_projects_both_ways(addon: Addon) -> None:
    """Points go through a known projection and back, with their coverage."""
    matrix = numpy.array([[0.72, 0.06, 0.12], [-0.04, 0.7, 0.19], [0.24, -0.15, 1.0]])

    def projected(points: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        lifted = numpy.column_stack((points, numpy.ones(len(points)))) @ matrix.T
        return numpy.asarray(lifted[:, :2] / lifted[:, 2:], dtype=numpy.float64)

    rows = pin_rows(settled(Homography.of(Quad.of(projected(numpy.array([[0.0, 1.0], [1.0, 1.0], [1.0, 0.0], [0.0, 0.0]]))))))
    first, second, third = (combine_xyz(*msgspec.convert(rows[name], tuple[float, float, float])) for name in ("first", "second", "third"))
    places, coverage = numpy.array([[0.2, 0.3], [0.7, 0.4], [0.5, 0.8]]), numpy.array([1.0, 0.25, 0.0])
    flat, warped = numpy.column_stack((places, coverage)), numpy.column_stack((projected(places), coverage))
    sides = (pinned(named_attribute(name, bpy.types.NodeSocketVector), (first, second, third), forward=forward) for name, forward in (("flat", True), ("warped", False)))
    forward, inverse = settled(evaluate_fields(addon.manifest.id, {"flat": flat, "warped": warped}, *sides))
    numpy.testing.assert_allclose(forward, warped, atol=1e-5)
    numpy.testing.assert_allclose(inverse, flat, atol=1e-5)


@pytest.mark.parametrize(
    "rotation, scale, transform, atol",
    [
        pytest.param(0.0, 0.0, numpy.zeros_like, 1e-5, id="flat"),
        pytest.param(0.0, -1.0, numpy.fliplr, 2e-2, id="mirror"),
        pytest.param(pi, 1.0, lambda plate: numpy.flip(plate, axis=(0, 1)), 2e-2, id="half-turn"),
    ],
)
def test_a_mirrored_or_turned_picture_keeps_its_pixels_and_a_flat_one_is_clear(
    shown: EffectPreview, rotation: float, scale: float, transform: Callable[[NDArray[numpy.float32]], NDArray[numpy.float32]], atol: float
) -> None:
    """A size below zero mirrors, half a turn reverses both sides, and a size of zero leaves nothing."""
    plate = numpy.random.default_rng(23).uniform(size=(4, 4, 4)).astype(numpy.float32)
    plate[..., 3] = 1.0
    plate[1, 2] = (1.7, 0.15, 0.4, 0.25)

    def placed(inputs: GraphInputs) -> Expr:
        return Placement(rotation=rotation, scale=(scale, 1.0)).placed(inputs.color, inputs.space)

    assert_pixels_close(_sample(shown, placed, plate), transform(plate), atol=atol)


# --- [FILTERS]


@pytest.mark.parametrize("rank", [1, 3, 5], ids=["largest", "median", "smallest"])
def test_ranked_finds_the_order_statistics_of_the_pixels_around(shown: EffectPreview, rank: int) -> None:
    """The largest, middle and smallest of five signed neighbors, those outside the picture left out, and how many there were."""
    values = numpy.random.default_rng(19).uniform(-0.9, 0.9, size=(5, 7)).astype(numpy.float32)
    offsets = ((0, 0), (-1, 0), (2, 0), (0, -1), (1, 1))
    padded = numpy.pad(values, 2, constant_values=-numpy.inf)
    around = numpy.sort(numpy.stack([numpy.roll(padded, (dy, -dx), axis=(0, 1))[2:-2, 2:-2] for dx, dy in offsets]), axis=0)[::-1]
    plane = numpy.stack((values, values, values, numpy.ones_like(values)), axis=-1)

    def graph(inputs: GraphInputs) -> Expr:
        value, count = filters.ranked(inputs.color["Red"], offsets, rank)
        return combine_color(value, count, 0.0)

    ranked, count = numpy.moveaxis(_sample(shown, graph, plane)[..., :2], -1, 0)
    expected = around[rank - 1]
    numpy.testing.assert_allclose(ranked, numpy.where(numpy.isfinite(expected), expected, 0.0), atol=1e-4)
    numpy.testing.assert_array_equal(count, numpy.isfinite(around).sum(axis=0))


def test_bilateral_smooths_within_an_edge_and_never_across_it(shown: EffectPreview) -> None:
    """Two even areas come back as they were, and a pixel off its area moves toward it."""

    def graph(inputs: GraphInputs) -> Expr:
        value = filters.bilateral(inputs.color["Red"], inputs.color["Green"], inputs.color["Alpha"], inputs.space, 0.0, bounds=(0.0, 1.0), pairs=2, radius=0.5)
        return combine_color(value, value, value)

    step = solid_frame(8, 0.2, 0.2, 0.0)
    step[:, 4:, :2] = 0.8
    assert_pixels_close(_sample(shown, graph, step)[..., 0], step[..., 0], atol=1e-3)
    step[4, 2, 0] = 0.26
    assert float(_sample(shown, graph, step)[4, 2, 0]) < 0.23


def test_block_mean_averages_the_pixels_whose_centers_lie_in_each_block(shown: EffectPreview) -> None:
    """Blocks of a fractional side, started within a cropped frame or at the corner of a whole one, hold the mean of their pixels."""
    generator = numpy.random.default_rng(41)
    for shape, length, scale in (((5, 7, 4), 0.45, 0.8), ((7, 7, 4), 3.0 / 7.0, 1.0)):
        plane = generator.uniform(0.05, 2.5, size=shape).astype(numpy.float32)
        side, corner = max(shape[:2]) * scale * length, numpy.array(shape[:2]) * (1.0 - scale) / 2.0
        blocks = numpy.floor((numpy.indices(shape[:2]).reshape(2, -1).T + 0.5 - corner) / side)
        _, index, counts = numpy.unique(blocks, axis=0, return_inverse=True, return_counts=True)
        rows = plane[::-1].reshape(-1, 4)
        means = numpy.stack([numpy.bincount(index, weights=channel) / counts for channel in rows.T], axis=-1)
        expected = means[index].reshape(plane.shape)[::-1].astype(numpy.float32)

        def graph(inputs: GraphInputs, length: float = length, scale: float = scale) -> Expr:
            return filters.block_mean(FrameSpace.of(inputs.color, 1.0, scale), inputs.color, length)

        assert_pixels_close(_sample(shown, graph, plane), expected, atol=2e-3, label=f"{shape} at {scale}")
