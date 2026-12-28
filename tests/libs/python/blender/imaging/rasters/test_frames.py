"""Rectangles, rasters, convex quads, projective homographies, ST-map warps, slopes, and samples of a field."""

from hypothesis import given, strategies
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.rasters.frames import Homography, Quad, Raster, Rectangle, slope, StMap, tapped
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [RECTANGLES]


@pytest.mark.parametrize("kwargs, named", [({"left": 0.6, "right": 0.4}, "left 0.6 and right 0.4"), ({"bottom": 0.8, "top": 0.2}, "bottom 0.8 and top 0.2")])
def test_rectangle_rejects_inverted_sides(kwargs: dict[str, float], named: str) -> None:
    """Out-of-order left/right or bottom/top sides raise a ValueError that names them."""
    with pytest.raises(ValueError, match=named):
        Rectangle(**kwargs)


@pytest.mark.parametrize(
    "region, height, width",
    [
        (Rectangle(left=0.25, bottom=0.25, right=0.75, top=0.75), 4, 4),
        (Rectangle(left=0.1, bottom=0.2, right=0.9, top=0.8), 7, 11),
        (Rectangle(left=0.5, bottom=0.5, right=0.5, top=0.5), 5, 5),
        (Rectangle(left=-0.5, bottom=-0.5, right=1.5, top=1.5), 3, 5),
        (Rectangle(left=0.125, bottom=0.125, right=0.875, top=0.875), 4, 4),
    ],
)
def test_rectangle_mask_matches_strict_pixel_center_inclusion(region: Rectangle, height: int, width: int) -> None:
    """Window and mask include exactly the pixels whose centers lie strictly inside the rectangle."""
    cx = (numpy.arange(width) + 0.5) / width
    cy = 1.0 - (numpy.arange(height) + 0.5) / height
    expected = (cx[None, :] > region.left) & (cx[None, :] < region.right) & (cy[:, None] > region.bottom) & (cy[:, None] < region.top)
    numpy.testing.assert_array_equal(region.mask(height, width), expected)
    pts = numpy.array([[region.left, region.bottom, 5.0], [region.right, region.top, -2.0]])
    assert Rectangle.bounding(pts) == region


@pytest.mark.parametrize("bounds, named", [(Rectangle(left=0.5, right=0.5), "left 0.5 and right 0.5"), (Rectangle(bottom=0.2, top=0.2), "bottom 0.2 and top 0.2")])
def test_raster_rejects_zero_area_bounds(bounds: Rectangle, named: str) -> None:
    """Zero-width or zero-height bounds raise a ValueError that names their sides."""
    with pytest.raises(ValueError, match=named):
        Raster(bounds=bounds, shape=(4, 4))


def test_raster_corners_and_centers_are_top_first_with_exact_steps() -> None:
    """Row 0 lies along the top edge and column 0 along the left edge."""
    raster = Raster(bounds=Rectangle(left=-2.0, bottom=10.0, right=6.0, top=16.0), shape=(3, 4))
    numpy.testing.assert_allclose(raster.step, [2.0, 2.0])
    numpy.testing.assert_allclose(raster.corners[[0, -1], [0, -1]], [[-2.0, 14.0], [4.0, 10.0]])
    numpy.testing.assert_allclose(raster.centers[[0, -1], [0, -1]], [[-1.0, 15.0], [5.0, 11.0]])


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
    """Convexity and homography availability agree for each edge topology."""
    quad = Quad(corners=corners)
    assert (quad.convex, settled(Homography.of(quad)).is_some()) == (convex, convex)


@given(u=strategies.floats(min_value=0.0, max_value=1.0, allow_nan=False), v=strategies.floats(min_value=0.0, max_value=1.0, allow_nan=False))
def test_homography_recovers_known_projective_camera_and_masks_beyond_horizon(u: float, v: float) -> None:
    """Recover a calibrated projection and exclude samples behind its horizon."""
    quad = Quad(corners=((1 / 7, 6 / 7), (5 / 9, 8 / 9), (5 / 6, 0.5), (0.25, 0.25)))
    (homography,) = settled(Homography.of(quad)).to_list()

    scale = 1 + 0.5 * u + 0.75 * v
    projected = numpy.array([[(u + 0.25) / scale, (0.5 * u + 1.25 * v + 0.25) / scale, 0.375]])
    sample = numpy.array([[u, v, 0.375]])
    numpy.testing.assert_allclose(homography.to_image(sample), projected, atol=1e-12)
    numpy.testing.assert_allclose(homography.to_plane(projected), sample, atol=1e-12)
    beyond = homography.to_image(numpy.array([[0.0, -2.0, 0.375]]))
    assert beyond[0, 2] == 0.0
    assert numpy.isfinite(beyond).all()


# --- [FIELDS]


@pytest.mark.parametrize("wrap", [OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Clamp, OpenImageIO.Wrap.Periodic, OpenImageIO.Wrap.Mirror])
def test_stmap_warp_honors_all_four_oiio_wrap_modes(wrap: OpenImageIO.Wrap) -> None:
    """Shifting coordinates outside [0, 1] produces exact Black, Clamp, Periodic, and Mirror samples."""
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


def test_slope_and_tapped_match_analytic_fields() -> None:
    """Slope, counted to the right and down, is exact on linear planes to their edges, and tapped on bilinear planes."""
    raster = Raster(bounds=Rectangle(left=-1.0, bottom=2.0, right=5.0, top=6.0), shape=(9, 11))
    centers = raster.centers
    x, y = centers[..., 0], centers[..., 1]

    linear = 2.5 * x - 1.25 * y + 7.0
    numpy.testing.assert_allclose(slope(linear, raster.step), numpy.broadcast_to([2.5, 1.25], (9, 11, 2)), atol=1e-12)

    bilinear = 1.5 * x + 0.75 * y - 0.5 * x * y + 3.0
    probes = numpy.array([[0.3, 3.4], [2.7, 4.8], [-0.2, 2.9]], dtype=numpy.float64)
    expected_tap = 1.5 * probes[:, 0] + 0.75 * probes[:, 1] - 0.5 * probes[:, 0] * probes[:, 1] + 3.0
    numpy.testing.assert_allclose(tapped(bilinear, raster, probes), expected_tap, atol=1e-12)
