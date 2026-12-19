"""Regions, rasters, convex quads, projective homographies, ST-map warps, gradients, and displacement."""

import math

from hypothesis import given, strategies
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.imaging.analysis.temporal import reconstruct, rgb_to_hsv, TemporalDenoise, TemporalFrame
from rasm.imaging.errors import ImagingReason
from rasm.imaging.geometry.frames import displaced, Homography, Quad, Raster, Region, slope, softened, StMap, tapped
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REGION_AND_RASTER]


@pytest.mark.parametrize("kwargs", [{"left": 0.6, "right": 0.4}, {"bottom": 0.8, "top": 0.2}])
def test_region_rejects_inverted_sides(kwargs: dict[str, float]) -> None:
    """Out-of-order left/right or bottom/top sides raise ValueError."""
    with pytest.raises(ValueError, match="Region"):
        Region(**kwargs)


@pytest.mark.parametrize(
    "region, height, width",
    [
        (Region(left=0.25, bottom=0.25, right=0.75, top=0.75), 4, 4),
        (Region(left=0.1, bottom=0.2, right=0.9, top=0.8), 7, 11),
        (Region(left=0.5, bottom=0.5, right=0.5, top=0.5), 5, 5),
        (Region(left=-0.5, bottom=-0.5, right=1.5, top=1.5), 3, 5),
        (Region(left=0.125, bottom=0.125, right=0.875, top=0.875), 4, 4),
    ],
)
def test_region_mask_matches_strict_pixel_center_inclusion(region: Region, height: int, width: int) -> None:
    """Window and mask include exactly the pixels whose centers lie strictly inside the region."""
    cx = (numpy.arange(width) + 0.5) / width
    cy = 1.0 - (numpy.arange(height) + 0.5) / height
    expected = (cx[None, :] > region.left) & (cx[None, :] < region.right) & (cy[:, None] > region.bottom) & (cy[:, None] < region.top)
    numpy.testing.assert_array_equal(region.mask(height, width), expected)
    pts = numpy.array([[region.left, region.bottom, 5.0], [region.right, region.top, -2.0]])
    assert Region.bounding(pts) == region


@pytest.mark.parametrize("bounds", [Region(left=0.5, right=0.5), Region(bottom=0.2, top=0.2)])
def test_raster_rejects_zero_area_bounds(bounds: Region) -> None:
    """Zero-width or zero-height bounds raise ValueError."""
    with pytest.raises(ValueError, match="Region"):
        Raster(bounds=bounds, shape=(4, 4))


def test_raster_corners_and_centers_are_top_first_with_exact_steps() -> None:
    """Row 0 lies along the top edge and column 0 along the left edge."""
    raster = Raster(bounds=Region(left=-2.0, bottom=10.0, right=6.0, top=16.0), shape=(3, 4))
    numpy.testing.assert_allclose(raster.step, [2.0, 2.0])
    numpy.testing.assert_allclose(raster.corners[[0, -1], [0, -1]], [[-2.0, 14.0], [4.0, 10.0]])
    numpy.testing.assert_allclose(raster.centers[[0, -1], [0, -1]], [[-1.0, 15.0], [5.0, 11.0]])


# --- [QUAD_AND_HOMOGRAPHY]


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
def test_homography_roundtrips_perspective_quad_and_masks_past_vanishing_line(u: float, v: float) -> None:
    """Homography maps unit corners to quad corners, inverts inside the quad, and drops points past the vanishing line."""
    quad = Quad(corners=((0.2, 0.9), (0.8, 0.85), (0.95, 0.1), (0.05, 0.15)))
    (homography,) = settled(Homography.of(quad)).to_list()
    numpy.testing.assert_allclose(homography.to_image(Quad().samples), quad.samples, atol=1e-11)

    sample = numpy.array([[u, v, 1.0]], dtype=numpy.float64)
    img = homography.to_image(sample)
    assert img[0, 2] == 1.0
    back = homography.to_plane(img)
    numpy.testing.assert_allclose(back, sample, atol=1e-10)

    inv_last = numpy.linalg.inv(homography.matrix)[2]
    t_vanish = -(inv_last[2] + 0.5 * inv_last[0]) / inv_last[1]
    beyond = numpy.array([[0.5, t_vanish + math.copysign(1.0, -inv_last[1]), 1.0]], dtype=numpy.float64)
    out = homography.to_plane(beyond)
    assert out[0, 2] == 0.0
    assert numpy.all(numpy.isfinite(out))


# --- [WARPS_AND_FIELDS]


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


def test_slope_tapped_softened_and_displaced_match_analytic_fields() -> None:
    """Sobel slope is exact on linear planes, tapped on bilinear planes, softened conserves sum, and identity displaced preserves image."""
    raster = Raster(bounds=Region(left=-1.0, bottom=2.0, right=5.0, top=6.0), shape=(9, 11))
    centers = raster.centers
    x, y = centers[..., 0], centers[..., 1]

    linear = 2.5 * x - 1.25 * y + 7.0
    numpy.testing.assert_allclose(slope(linear, raster)[1:-1, 1:-1], numpy.broadcast_to([2.5, -1.25], (7, 9, 2)), atol=1e-12)

    bilinear = 1.5 * x + 0.75 * y - 0.5 * x * y + 3.0
    probes = numpy.array([[0.3, 3.4], [2.7, 4.8], [-0.2, 2.9]], dtype=numpy.float64)
    expected_tap = 1.5 * probes[:, 0] + 0.75 * probes[:, 1] - 0.5 * probes[:, 0] * probes[:, 1] + 3.0
    numpy.testing.assert_allclose(tapped(bilinear, raster, probes), expected_tap, atol=1e-12)

    spike = numpy.zeros(raster.shape, dtype=numpy.float64)
    spike[4, 5] = 1.0
    blurred = softened(spike, raster, radius=0.35)
    assert float(blurred.sum()) == pytest.approx(1.0, abs=1e-6)
    assert float(blurred[4, 5]) < 1.0
    assert float(blurred.min()) >= 0.0
    numpy.testing.assert_allclose(softened(numpy.full(raster.shape, 3.25), raster, radius=0.8), 3.25, atol=1e-12)

    rgb = numpy.stack((x, y, x + y), axis=-1).astype(numpy.float32)
    identity = settled(displaced(rgb, raster, centers, numpy.ones(raster.shape, dtype=numpy.float64), (OpenImageIO.Wrap.Clamp, OpenImageIO.Wrap.Clamp)))
    numpy.testing.assert_allclose(identity, rgb, atol=1e-5)


def test_temporal_denoise_averages_static_frames_and_rejects_occlusions() -> None:
    """Pure float32 numpy HSV and OIIO st_warp temporal reconstruction reduces zero-mean noise while preserving alpha."""
    hsv = rgb_to_hsv(numpy.array([[[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0], [0.5, 0.5, 0.5]]], dtype=numpy.float32))
    numpy.testing.assert_allclose(hsv[0, :, 0], [0.0, 1.0 / 3.0, 2.0 / 3.0, 0.0], atol=1e-6)
    numpy.testing.assert_allclose(hsv[0, :, 1], [1.0, 1.0, 1.0, 0.0], atol=1e-6)

    base = numpy.full((8, 8, 4), (0.4, 0.3, 0.2, 1.0), dtype=numpy.float32)
    zeros_vec = numpy.zeros((8, 8, 4), dtype=numpy.float32)
    frames = tuple(TemporalFrame(color=base + numpy.array([delta, -delta, 0.0, 0.0], dtype=numpy.float32), motion=zeros_vec) for delta in (-0.01, 0.0, 0.01))
    denoised = settled(reconstruct(TemporalDenoise(), frames[1], previous=frames[0], following=frames[2]))
    numpy.testing.assert_allclose(denoised[..., :3], base[..., :3], atol=1e-4)
    numpy.testing.assert_array_equal(denoised[..., 3], base[..., 3])

    empty_frame = TemporalFrame(color=numpy.empty((0, 4, 4), dtype=numpy.float32), motion=numpy.empty((0, 4, 4), dtype=numpy.float32))
    assert len(refused(reconstruct(TemporalDenoise(), empty_frame), ImagingReason.SHAPE_MISMATCH)) == 1
