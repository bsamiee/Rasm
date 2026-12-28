"""Rectangles, quads and their projections, and warps past an edge."""

from collections.abc import Callable

from hypothesis import given, strategies
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.rasters.frames import Homography, Quad, Raster, Rectangle, slope, StMap
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECTANGLES]


@pytest.mark.parametrize(
    "build, said", [(lambda: Rectangle(left=0.6, right=0.4), "left 0.6 and right 0.4"), (lambda: Raster(bounds=Rectangle(bottom=0.2, top=0.2), shape=(4, 4)), "bottom 0.2 and top 0.2")]
)
def test_a_refused_rectangle_names_its_sides(build: Callable[[], object], said: str) -> None:
    """Sides out of order hold nothing, and pixels need an area."""
    with pytest.raises(ValueError, match=said):
        build()


@given(sides=strategies.lists(strategies.floats(-0.5, 1.5), min_size=4, max_size=4), height=strategies.integers(1, 12), width=strategies.integers(1, 12))
def test_a_mask_holds_the_pixels_whose_centers_lie_strictly_inside(sides: list[float], height: int, width: int) -> None:
    """Rows count from the top while a rectangle counts from the bottom, and parts outside the frame hold nothing."""
    (left, right), (bottom, top) = sorted(sides[:2]), sorted(sides[2:])
    across, up = (numpy.arange(width) + 0.5) / width, 1.0 - (numpy.arange(height)[:, None] + 0.5) / height
    inside = (across > left) & (across < right) & (up > bottom) & (up < top)
    numpy.testing.assert_array_equal(Rectangle(left=left, bottom=bottom, right=right, top=top).mask(height, width), inside)


# --- [HOMOGRAPHIES]


@pytest.mark.parametrize(
    "corners, convex",
    [
        (((0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)), True),
        (((0.0, 0.0), (1.0, 0.0), (0.8, 1.0), (0.2, 1.0)), True),
        (((0.0, 1.0), (1.0, 1.0), (0.3, 0.7), (0.0, 0.0)), False),
        (((0.0, 1.0), (1.0, 0.0), (1.0, 1.0), (0.0, 0.0)), False),
        (((0.0, 0.0), (0.5, 0.5), (1.0, 1.0), (0.0, 1.0)), False),
    ],
    ids=["cw", "ccw", "concave", "crossed", "collinear"],
)
def test_only_strictly_convex_quads_produce_homographies(corners: tuple[tuple[float, float], tuple[float, float], tuple[float, float], tuple[float, float]], *, convex: bool) -> None:
    """No camera sees a rectangle as any other shape."""
    assert settled(Homography.of(Quad(corners=corners))).is_some() is convex


@given(u=strategies.floats(min_value=0.0, max_value=1.0), v=strategies.floats(min_value=0.0, max_value=1.0))
def test_homography_recovers_known_projective_camera_and_masks_beyond_horizon(u: float, v: float) -> None:
    """Recover a calibrated projection and exclude samples behind its horizon."""
    (homography,) = settled(Homography.of(Quad(corners=((1 / 7, 6 / 7), (5 / 9, 8 / 9), (5 / 6, 0.5), (0.25, 0.25))))).to_list()
    scale = 1 + 0.5 * u + 0.75 * v
    projected = numpy.array([[(u + 0.25) / scale, (0.5 * u + 1.25 * v + 0.25) / scale, 0.375]])
    sample = numpy.array([[u, v, 0.375]])
    numpy.testing.assert_allclose(homography.to_image(sample), projected, atol=1e-12)
    numpy.testing.assert_allclose(homography.to_plane(projected), sample, atol=1e-12)
    assert homography.to_image(numpy.array([[0.0, -2.0, 0.375]]))[0, 2] == 0.0


# --- [FIELDS]


@pytest.mark.parametrize("wrap", [OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Clamp, OpenImageIO.Wrap.Periodic, OpenImageIO.Wrap.Mirror])
def test_stmap_warp_honors_all_four_oiio_wrap_modes(wrap: OpenImageIO.Wrap) -> None:
    """A map one frame to the right reads nothing, the last column, the frame again or the frame mirrored."""
    axis = (numpy.arange(8, dtype=numpy.float32) + 0.5) / 8
    plane = numpy.stack((*numpy.meshgrid(axis, axis), numpy.ones((8, 8), dtype=numpy.float32)), axis=-1)

    def shifted(samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return samples + numpy.array([1.0, 0.0, 0.0], dtype=numpy.float64)

    warped = settled(StMap.bake(8, 8, shifted, (wrap, wrap), source_size=(8, 8)).warp(plane))
    expected = {
        OpenImageIO.Wrap.Black: numpy.zeros_like(plane),
        OpenImageIO.Wrap.Clamp: numpy.repeat(plane[:, -1:], 8, axis=1),
        OpenImageIO.Wrap.Periodic: plane,
        OpenImageIO.Wrap.Mirror: plane[:, ::-1],
    }
    numpy.testing.assert_allclose(warped, expected[wrap], atol=1e-5)


def test_a_raster_counts_rows_down_and_units_up() -> None:
    """The first pixel lies at the top left, and the slope of a plane is exact in units of the raster."""
    raster = Raster(bounds=Rectangle(left=-1.0, bottom=2.0, right=5.0, top=6.0), shape=(9, 11))
    numpy.testing.assert_allclose(raster.centers[0, 0], [-1.0 + 3 / 11, 6.0 - 2 / 9], atol=1e-12)
    numpy.testing.assert_allclose(slope(raster.centers @ [2.5, -1.25], raster)[1:-1, 1:-1], numpy.broadcast_to([2.5, -1.25], (7, 9, 2)), atol=1e-12)
