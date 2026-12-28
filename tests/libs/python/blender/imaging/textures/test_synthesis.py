"""Repeating materials from a surface whose color, relief, normals and labels are known at every point."""

from collections.abc import Generator
import math

import numpy
from numpy.typing import NDArray
import pytest

from rasm.records.faults import Outcome, Reason
from rasm.records.progress import run_steps
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.listing import Channel, Listing, Plane, Transform
from rasm.textures.materials.maps import COVERAGE, MaterialMaps
from rasm.textures.synthesis.cuts import cut
from rasm.textures.synthesis.exemplars import Exemplar, Placement
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.solver import Guide, Synthesis

# --- [VALUES] ---------------------------------------------------------------------------

PITCH = 0.002

# --- [FIXTURES] -------------------------------------------------------------------------


def channel(place: int, name: str, lanes: int, transform: Transform, *, color: bool = False, most: float | None = None) -> Channel:
    """States one property the way a shader library lists it, from its place in a texel."""
    return Channel(name=name, exchange=name, inputs=(), property=place, lanes=lanes, color=color, derived=False, transform=transform, code="1", meaning="", most=most, unformed=(0.0,) * lanes)


LISTING = Listing(
    properties=(
        channel(0, "height", 1, Transform.HEIGHT),
        channel(1, "color", 3, Transform.NONE, color=True),
        channel(4, "geometry_normal", 3, Transform.DIRECTION_UP),
        channel(7, "slope", 2, Transform.GRADIENT),
        channel(9, "element", 2, Transform.IDENTITY, most=65535.0),
        channel(11, COVERAGE, 1, Transform.NONE),
    )
)


def relief(right: NDArray[numpy.float64], down: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Meters of height at a point, never the same twice within the exemplar."""
    return 0.004 * (numpy.sin(right / 0.013) * numpy.cos(down / 0.017) + 0.6 * numpy.sin((right + 0.4 * down) / 0.021))


def rise(height: NDArray[numpy.float64]) -> Plane:
    """Meters gained for each meter right and down."""
    down, right = numpy.gradient(height, PITCH)
    return numpy.stack((right, down), axis=2, dtype=numpy.float32)


def facing(slope: Plane) -> Plane:
    """Normal of a slope, x to the right and y up."""
    normal = numpy.concatenate((slope * (-1.0, 1.0), numpy.ones((*slope.shape[:2], 1))), axis=2)
    return numpy.asarray(normal / numpy.linalg.norm(normal, axis=2, keepdims=True), numpy.float32)


def tint(height: Plane) -> Plane:
    """Color that states the height it lies on."""
    return numpy.concatenate((0.5 + 60.0 * height, 0.4 - 30.0 * height, 0.3 + 10.0 * height), axis=2, dtype=numpy.float32)


def label(height: Plane) -> Plane:
    """Label that states whether a texel lies high or low."""
    return numpy.where(height > 0.0, (7.0, 1.0), (900.0, 2.0)).astype(numpy.float32)


def surface(side: int = 160) -> MaterialMaps:
    """Every property of the known relief over a square."""
    down, right = numpy.mgrid[0:side, 0:side] * PITCH
    height = relief(right, down)
    plane = height[..., None].astype(numpy.float32)
    slope = rise(height)
    return MaterialMaps.of(LISTING, (("height", plane), ("color", tint(plane)), ("geometry_normal", facing(slope)), ("slope", slope), ("element", label(plane))), pitch=PITCH)


def shown(steps: Generator[float, None, Outcome[PatchPlan]]) -> MaterialMaps:
    """Runs a solve and reads the whole target."""
    return settled(settled(run_steps(steps)).raster().maps())


# --- [TESTS] ----------------------------------------------------------------------------


def test_every_property_of_a_texel_comes_from_one_place() -> None:
    """Color and label still state the height they lie on, over a target of the size asked for."""
    made = shown(Synthesis(size=(0.4, 0.36), whole=False, effort=0.5, leveled=False, seed=4).solve((Exemplar(maps=surface()),)))
    assert (made.pitch, made.extent) == (PITCH, (180, 200))
    numpy.testing.assert_allclose(made["color"], tint(made["height"]), atol=1e-5)
    numpy.testing.assert_array_equal(made["element"], label(made["height"]))


def test_leveled_relief_keeps_its_normals_across_seams_and_the_edges_of_the_tile() -> None:
    """Normals and slopes agree with the finished height wherever it is smooth, the wrap included."""
    made = shown(Synthesis(size=(0.36, 0.36), effort=1.0).solve((Exemplar(maps=surface()),)))
    height = numpy.pad(made["height"][..., 0].astype(numpy.float64), 1, mode="wrap")
    slope = rise(height)[1:-1, 1:-1]
    assert numpy.median(abs(made["slope"] - slope)) < 0.01
    assert numpy.quantile(abs(made["geometry_normal"] - facing(slope)), 0.95) < 0.15


@pytest.mark.parametrize("mirrored", [False, True])
@pytest.mark.parametrize("turn", [0.0, math.pi / 2.0, 0.7, -2.1])
def test_directions_turn_with_their_patch(turn: float, *, mirrored: bool) -> None:
    """Slopes, normals and axes of a turned patch are those of its turned relief."""
    side, window = 400, 120
    down, right = numpy.mgrid[0:side, 0:side] * PITCH
    height = relief(right, down)
    slope = rise(height)
    angle = numpy.arctan2(slope[..., 1], slope[..., 0])
    planes = {
        Transform.HEIGHT: height[..., None],
        Transform.GRADIENT: slope,
        Transform.DIRECTION_UP: facing(slope),
        Transform.MOMENT: numpy.stack((numpy.cos(2.0 * angle), numpy.sin(2.0 * angle)), axis=2) * numpy.square(slope).sum(axis=2, keepdims=True),
    }
    listing = Listing(properties=tuple(channel(4 * place, case, plane.shape[2], case) for place, (case, plane) in enumerate(planes.items())))
    maps = MaterialMaps.of(listing, ((case, plane.astype(numpy.float32)) for case, plane in planes.items()), pitch=PITCH)
    patch = Placement.turned(0, of=(0.4, 0.41), at=(0.12, 0.12), turn=turn, mirrored=mirrored)
    laid = settled(PatchPlan(exemplars=(Exemplar(maps=maps),), placements=(patch,), owners=numpy.zeros((window, window), numpy.int32), pitch=PITCH, period=(10.0, 10.0)).raster().maps(tuple(planes)))
    expected = rise(laid[Transform.HEIGHT][..., 0].astype(numpy.float64))
    inner = numpy.s_[3:-3, 3:-3]
    turned = numpy.arctan2(expected[..., 1], expected[..., 0])
    numpy.testing.assert_allclose(laid[Transform.GRADIENT][inner], expected[inner], atol=0.02)
    numpy.testing.assert_allclose(laid[Transform.DIRECTION_UP][inner], facing(expected)[inner], atol=0.02)
    moment = numpy.stack((numpy.cos(2.0 * turned), numpy.sin(2.0 * turned)), axis=2) * numpy.square(expected).sum(axis=2, keepdims=True)
    numpy.testing.assert_allclose(laid[Transform.MOMENT][inner], moment[inner], atol=0.02)


def test_a_cut_costs_no_more_than_any_other() -> None:
    """The texels taken cost the least of every choice a small window allows."""
    draw = numpy.random.default_rng(3)
    index = numpy.arange(12).reshape(3, 4)
    begins = numpy.concatenate((index[:-1].ravel(), index[:, :-1].ravel()))
    ends = numpy.concatenate((index[1:].ravel(), index[:, 1:].ravel()))
    new, old = numpy.arange(12) == 5, numpy.arange(12) == 11
    choices = (numpy.arange(2**12)[:, None] >> numpy.arange(12) & 1).astype(numpy.bool)
    choices = choices[choices[:, 5] & ~choices[:, 11]]
    for _ in range(20):
        entering, leaving = draw.random((2, len(begins)))
        kept, lean = draw.random(len(begins)) * (entering + leaving), draw.normal(size=12)

        def cost(taken: NDArray[numpy.bool]) -> NDArray[numpy.float64]:
            first, second = taken[..., begins], taken[..., ends]
            return numpy.where(first, numpy.where(second, 0.0, leaving), numpy.where(second, entering, kept)).sum(axis=-1) + (taken * lean).sum(axis=-1)

        numpy.testing.assert_allclose(cost(cut(new, old, begins, ends, kept, entering, leaving, lean)), cost(choices).min(), atol=1e-6)


def test_a_held_part_stays_while_the_rest_is_made_again() -> None:
    """Every property inside the mask is what it was, others change outside it, and relief and normals still agree across its edge."""
    exemplar = Exemplar(maps=surface())
    first = settled(run_steps(Synthesis(size=(0.4, 0.4), effort=0.5, seed=1).solve((exemplar,))))
    rows, columns = numpy.indices(first.owners.shape)
    middle = numpy.hypot(rows - rows.mean(), columns - columns.mean()) < 50
    second = settled(run_steps(Synthesis(size=(0.4, 0.4), effort=0.5, seed=2).solve((exemplar,), held=(first, middle))))
    before, after = (settled(plan.raster().maps()) for plan in (first, second))
    for name in LISTING.channels:
        numpy.testing.assert_array_equal(after[name][middle], before[name][middle], err_msg=name)
    assert (abs(after["color"] - before["color"]).max(axis=2) > 0.01)[~middle].mean() > 0.3
    slope = rise(after["height"][..., 0].astype(numpy.float64))
    edge = abs(numpy.hypot(rows - rows.mean(), columns - columns.mean()) - 50) < 4
    assert numpy.median(abs(after["slope"] - slope)[edge]) < 0.02


def test_a_patch_an_author_placed_is_kept() -> None:
    """The maps show the exemplar where a placement puts it, over the texels it was given."""
    exemplar = Exemplar(maps=surface())
    owners = numpy.full((200, 200), -1, numpy.int32)
    owners[60:120, 50:130] = 0
    placed = PatchPlan(exemplars=(exemplar,), placements=(Placement.turned(0, of=(0.16, 0.15), at=(0.18, 0.18)),), owners=owners, pitch=PITCH, period=(0.4, 0.4))
    made = shown(Synthesis(size=(0.4, 0.4), whole=False, effort=0.0).solve((exemplar,), held=(placed, owners >= 0)))
    numpy.testing.assert_allclose(made["height"][60:120, 50:130], exemplar.maps["height"][45:105, 40:120], atol=1e-7)


def test_a_painted_label_puts_that_label_where_it_was_painted() -> None:
    """Most of each half shows the label asked of it at the strength a guide starts with."""
    high, low = (label(numpy.full((1, 1, 1), height, numpy.float32))[0, 0] for height in (1.0, -1.0))
    asked = numpy.concatenate((numpy.broadcast_to(high, (40, 20, 2)), numpy.broadcast_to(low, (40, 20, 2))), axis=1).astype(numpy.float32)
    made = shown(Synthesis(size=(0.4, 0.4), patch=(0.05, 0.05), effort=1.0).solve((Exemplar(maps=surface()),), guide=Guide(wanted={"element": asked})))
    left, right = (half.mean() for half in numpy.array_split(made["element"][..., 0] == high[0], 2, axis=1))
    assert left > right + 0.3


def test_an_exemplar_of_unknown_size_is_refused() -> None:
    """Report the missing width in place of guessing a scale."""
    maps = MaterialMaps.of(LISTING, (("color", surface()["color"]),))
    refused(run_steps(Synthesis(size=(1.0, 1.0)).solve((Exemplar(maps=maps),))), Reason.ABSENT, subject="Exemplar")
