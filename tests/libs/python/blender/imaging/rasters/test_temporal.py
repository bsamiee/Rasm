"""Frames denoised from their neighbors along Blender's motion vectors."""

from functools import partial

import numpy
from numpy.typing import NDArray
import pytest

from rasm.rasters.analysis.temporal import reconstruct, TemporalDenoise, TemporalFrame
from rasm.rasters.color.colour_science import colour
from rasm.rasters.errors import RasterReason
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _still(color: tuple[float, ...] | NDArray[numpy.float64], motion: float = 0.0, /) -> TemporalFrame:
    """Fills an opaque frame with one color and all its vectors with one length."""
    return TemporalFrame(color=numpy.full((4, 4, 4), (*color, 1.0), dtype=numpy.float32), motion=numpy.full((4, 4, 4), motion, dtype=numpy.float32))


# --- [TESTS] ----------------------------------------------------------------------------


def test_temporal_denoise_matches_analytic_subpixel_edge_and_disocclusion_references() -> None:
    """Ramps moved by fractions of a pixel blend as calculated by hand, and a pixel from outside the frame or with other vectors leaves the center alone."""
    blend = partial(reconstruct, TemporalDenoise(value=1.0, max_weight=0.25, tolerance=0.125))
    row, column = numpy.mgrid[:9, :12].astype(numpy.float32)

    def frame(level: NDArray[numpy.float32], alpha: float, motion: tuple[float, float, float, float]) -> TemporalFrame:
        covered = numpy.full(row.shape, alpha, dtype=numpy.float32)
        light = covered * level
        return TemporalFrame(color=numpy.stack((light, light, light, covered), axis=-1), motion=numpy.broadcast_to(numpy.array(motion, dtype=numpy.float32), (9, 12, 4)))

    center = frame(numpy.full_like(row, 0.5), 0.625, (-1.25, 1.5, -2.25, -0.5))
    before, turned = (frame(0.16 + 0.02 * column + 0.025 * row, 0.5, motion) for motion in ((4.0, -3.0, -1.25, 1.5), (-2.25, -0.5, 5.0, 2.0)))
    after = frame(0.35 + 0.03 * column + 0.015 * row, 0.75, (-2.25, -0.5, 5.0, 2.0))
    actual = settled(blend(center, before, after))
    numpy.testing.assert_array_equal(actual[..., 3], center.color[..., 3])
    numpy.testing.assert_allclose(actual[4, 5, :3], 0.3037666015625, rtol=0.0, atol=1e-6)
    numpy.testing.assert_allclose(actual[0, 0, :3], 0.3125, rtol=0.0, atol=1e-6)
    numpy.testing.assert_array_equal(settled(blend(center, turned)), center.color)


def test_temporal_denoise_wraps_hsv_hue_distance_across_red_seam() -> None:
    """Hues of 0.98 and 0.02 lie 0.04 apart and blend, while 0.50 is the opposite one."""
    settings = TemporalDenoise(saturation=0.5, value=0.5, max_weight=0.25, tolerance=0.1)
    colors = colour.HSV_to_RGB(numpy.array(((0.98, 0.8, 0.6), (0.02, 0.8, 0.6), (0.50, 0.8, 0.6))))
    center, close, far = map(_still, colors)
    numpy.testing.assert_allclose(settled(reconstruct(settings, center, close))[1, 1, :3], 0.85 * colors[0] + 0.15 * colors[1], rtol=0.0, atol=1e-4)
    numpy.testing.assert_array_equal(settled(reconstruct(settings, center, far)), center.color)


@pytest.mark.parametrize("off", [TemporalDenoise(hue=0.0), TemporalDenoise(saturation=0.0), TemporalDenoise(value=0.0), TemporalDenoise(max_weight=0.0)], ids=("hue", "saturation", "value", "weight"))
def test_a_setting_at_zero_blends_nothing(off: TemporalDenoise) -> None:
    """A threshold divides the distance it allows, and at zero allows none in place of all."""
    center = _still((0.4, 0.3, 0.2))
    numpy.testing.assert_array_equal(settled(reconstruct(off, center, _still((0.41, 0.31, 0.21)))), center.color)


@pytest.mark.parametrize("motion", [numpy.nan, numpy.inf, 1e-4])
def test_a_pixel_without_a_true_vector_keeps_its_color(motion: float) -> None:
    """Without tolerance the vector there and back has to agree exactly, which a broken one never does."""
    blend = partial(reconstruct, TemporalDenoise(hue=1.0, saturation=1.0, value=1.0, max_weight=0.25, tolerance=0.0))
    center, neighbor = _still((0.2, 0.2, 0.2)), _still((0.6, 0.6, 0.6))
    assert settled(blend(center, neighbor))[1, 1, 0] == pytest.approx(0.26, abs=1e-5)
    numpy.testing.assert_array_equal(settled(blend(center, _still((0.6, 0.6, 0.6), motion))), center.color)
    broken = _still((0.2, 0.2, 0.2), motion)
    numpy.testing.assert_array_equal(settled(blend(broken, neighbor, neighbor)), broken.color)


def test_a_neighbor_of_another_size_is_refused() -> None:
    """A sequence rendered again at another resolution holds both."""
    center = _still((0.2, 0.2, 0.2))
    wide = numpy.zeros((4, 5, 4), dtype=numpy.float32)
    refused(reconstruct(TemporalDenoise(), center, TemporalFrame(color=wide, motion=wide)), RasterReason.SHAPE_MISMATCH)
