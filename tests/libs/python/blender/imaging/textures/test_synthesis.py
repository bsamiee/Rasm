"""Repeating materials from a surface whose color, relief, normals and labels are known at every point."""

import math

import numpy
from numpy.typing import NDArray
import pytest

from rasm.records.faults import Reason
from rasm.records.progress import run_steps
from rasm.testing.outcomes import refused, settled
from rasm.textures.materials.listing import Listing, Plane, Transform
from rasm.textures.materials.maps import COVERAGE, MaterialMaps, Window
from rasm.textures.synthesis.cuts import cut
from rasm.textures.synthesis.exemplars import Exemplar, Placement
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.solver import Guide, Synthesis

# --- [VALUES] ---------------------------------------------------------------------------

PITCH = 0.002

# --- [OPERATIONS] -----------------------------------------------------------------------


def relief(right: NDArray[numpy.float64], down: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Meters of height at a point, never the same twice within the exemplar."""
    return 0.004 * (numpy.sin(right / 0.013) * numpy.cos(down / 0.017) + 0.6 * numpy.sin((right + 0.4 * down) / 0.021))


def rise(height: NDArray[numpy.float64]) -> Plane:
    """Meters gained for each meter right and down."""
    down, right = numpy.gradient(height, PITCH)
    return numpy.stack((right, down), axis=-1, dtype=numpy.float32)


def facing(slope: Plane) -> Plane:
    """Normal of a slope, x to the right and y up."""
    normal = numpy.concatenate((slope * (-1.0, 1.0), numpy.ones((*slope.shape[:-1], 1))), axis=-1)
    return numpy.asarray(normal / numpy.linalg.norm(normal, axis=-1, keepdims=True), numpy.float32)


def tint(height: Plane) -> Plane:
    """Color that states the height it lies on, at its whole weight."""
    return numpy.concatenate((0.5 + 60.0 * height, 0.4 - 30.0 * height, 0.3 + 10.0 * height, numpy.ones_like(height)), axis=-1, dtype=numpy.float32)


def label(height: Plane) -> Plane:
    """Label that states whether a texel lies high or low."""
    return numpy.where(height > 0.0, (7.0, 1.0), (900.0, 2.0)).astype(numpy.float32)


def surface(listing: Listing) -> MaterialMaps:
    """The known relief over a square, with its color and label."""
    down, right = numpy.mgrid[0:160, 0:160] * PITCH
    height = relief(right, down)
    plane = height[..., None].astype(numpy.float32)
    return MaterialMaps(listing, {"height": plane, "base_color": tint(plane), "slope": rise(height), "element": label(plane)}, pitch=PITCH)


# --- [TESTS] ----------------------------------------------------------------------------


def test_every_property_of_a_texel_comes_from_one_place(listing: Listing) -> None:
    """Color and label still state the height they lie on, over a target of the size asked for."""
    plan = settled(run_steps(Synthesis(size=(0.4, 0.36), whole=False, effort=0.5, leveled=False, seed=4).solve((Exemplar(maps=surface(listing)),))))
    made = settled(plan.raster().maps())
    assert (made.pitch, made.extent) == (PITCH, (180, 200))
    numpy.testing.assert_allclose(made["base_color"], tint(made["height"]), atol=1e-5)
    numpy.testing.assert_array_equal(made["element"], label(made["height"]))


def test_leveled_relief_keeps_its_normals_across_seams_and_the_edges_of_the_tile(listing: Listing) -> None:
    """Normals and slopes agree with the finished height wherever it is smooth, the wrap included."""
    plan = settled(run_steps(Synthesis(size=(0.36, 0.36), effort=1.0).solve((Exemplar(maps=surface(listing)),))))
    made = settled(plan.raster().maps(("height", "slope", "geometry_normal")))
    slope = rise(numpy.pad(made["height"][..., 0].astype(numpy.float64), 1, mode="wrap"))[1:-1, 1:-1]
    assert numpy.median(abs(made["slope"] - slope)) < 0.01
    assert numpy.quantile(abs(made["geometry_normal"] - facing(slope)), 0.95) < 0.15


@pytest.mark.parametrize("turn,mirrored", [(0.7, False), (-2.1, True), (math.pi / 2.0, False)])
def test_directions_turn_with_their_patch(turn: float, *, mirrored: bool) -> None:
    """Slopes, normals and axes of a turned patch are those of its turned relief."""
    side, step = 120, 1e-6
    rows, columns = numpy.indices((side, side)).reshape(2, -1)
    patch = Placement.turned(0, of=(0.4, 0.41), at=(0.12, 0.12), turn=turn, mirrored=mirrored)
    right, down = patch.located(rows, columns, PITCH, (10.0, 10.0))
    ends = relief(right + step, down) - relief(right - step, down), relief(right, down + step) - relief(right, down - step)
    found, turned = numpy.stack(ends, axis=-1, dtype=numpy.float32) / numpy.float32(2.0 * step), rise(relief(right, down).reshape(side, side)).reshape(-1, 2)
    inner = (rows % (side - 1) > 0) & (columns % (side - 1) > 0)

    def axis(slope: Plane) -> Plane:
        """Square of a slope at twice its angle."""
        across, along = slope[:, 0], slope[:, 1]
        return numpy.stack((across**2 - along**2, 2.0 * across * along), axis=-1)

    states = {Transform.GRADIENT: numpy.asarray, Transform.DIRECTION_UP: facing, Transform.MOMENT: axis}
    for transform, state in states.items():
        numpy.testing.assert_allclose(patch.carried(transform, state(found))[inner], state(turned)[inner], atol=0.01, err_msg=transform)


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


def test_what_is_held_stays_and_the_rest_meets_it(listing: Listing) -> None:
    """Show the exemplar where an author placed a patch of it, slopes and height agreeing across its edge, and keep half of the finished target through another solve."""
    exemplar, owners = Exemplar(maps=surface(listing)), numpy.full((200, 200), -1, numpy.int32)
    owners[60:120, 50:130] = 0
    placed = PatchPlan(exemplars=(exemplar,), placements=(Placement.turned(0, of=(0.16, 0.15), at=(0.18, 0.18)),), owners=owners, pitch=PITCH, period=(0.4, 0.4))
    plan = settled(run_steps(Synthesis(size=(0.4, 0.4), whole=False, effort=0.5).solve((exemplar,), held=(placed, owners >= 0))))
    made = settled(plan.raster().maps())
    for name, plane in exemplar.maps.values.items():
        numpy.testing.assert_allclose(made[name][60:120, 50:130], plane[45:105, 40:120], atol=1e-6, err_msg=name)
    edge = numpy.zeros(owners.shape, numpy.bool)
    edge[56:124, 46:134], edge[64:116, 54:126] = True, False
    assert numpy.median(abs(made["slope"] - rise(made["height"][..., 0].astype(numpy.float64)))[edge]) < 0.02

    half = numpy.broadcast_to(numpy.arange(200) < 100, owners.shape)
    again = settled(run_steps(Synthesis(size=(0.4, 0.4), whole=False, effort=0.5, seed=1).solve((exemplar,), held=(plan, half))))
    after = settled(again.raster().maps())
    for name in exemplar.maps.values:
        numpy.testing.assert_array_equal(after[name][half], made[name][half], err_msg=name)
    assert (abs(after["base_color"] - made["base_color"]).max(axis=2) > 0.01)[~half].mean() > 0.3


def test_a_painted_label_puts_that_label_where_it_was_painted(listing: Listing) -> None:
    """Most of each half shows the label asked of it at the strength a guide starts with."""
    high, low = label(numpy.array([[1.0], [-1.0]], numpy.float32))
    asked = numpy.where(numpy.arange(40)[None, :, None] < 20, high, low).repeat(40, axis=0)
    plan = settled(run_steps(Synthesis(size=(0.4, 0.4), patch=(0.05, 0.05), effort=1.0).solve((Exemplar(maps=surface(listing)),), guide=Guide(wanted={"element": asked}))))
    shown = settled(plan.raster().maps("element"))["element"][..., 0] == high[0]
    left, right = (half.mean() for half in numpy.array_split(shown, 2, axis=1))
    assert left > right + 0.3


def test_a_window_shows_what_the_whole_target_shows_there(listing: Listing) -> None:
    """Every property of a window is that part of the whole, where patches mix across its edge too."""
    raster = settled(run_steps(Synthesis(size=(0.36, 0.36), effort=0.5, feather=0.01).solve((Exemplar(maps=surface(listing)),)))).raster()
    whole, part = settled(raster.maps()), settled(raster.maps(window=Window(37, 51, 90, 70)))
    for name in whole.varying:
        numpy.testing.assert_array_equal(part[name], whole[name][51:121, 37:127], err_msg=name)


def test_a_stopped_solve_is_taken_up_under_another_guide(listing: Listing) -> None:
    """Closing a solve returns its plan so far, bare texels uncovered, and the next one goes on from it by its own guide."""
    exemplar, synthesis = Exemplar(maps=surface(listing)), Synthesis(size=(0.4, 0.4), patch=(0.05, 0.05), effort=1.0)
    steps = synthesis.solve((exemplar,))
    while next(steps) < 0.15:
        pass
    stopped, high = settled(steps.close()), label(numpy.ones((1, 1, 1), numpy.float32))
    assert (stopped.owners < 0).any()
    numpy.testing.assert_array_equal(settled(stopped.raster().maps(COVERAGE))[COVERAGE][..., 0] > 0.0, stopped.owners >= 0)
    made = settled(run_steps(synthesis.solve((exemplar,), guide=Guide(wanted={"element": high}), held=(stopped, numpy.zeros((1, 1), numpy.bool)))))
    shares = tuple((settled(plan.raster().maps("element"))["element"] == high)[plan.owners >= 0].mean() for plan in (stopped, made))
    assert shares[1] > shares[0] + 0.2


def test_an_exemplar_of_unknown_size_is_refused(listing: Listing) -> None:
    """Report the missing width in place of guessing a scale."""
    maps = MaterialMaps(listing, {"base_color": surface(listing)["base_color"]})
    refused(run_steps(Synthesis(size=(1.0, 1.0)).solve((Exemplar(maps=maps),))), Reason.ABSENT, subject="Exemplar")
