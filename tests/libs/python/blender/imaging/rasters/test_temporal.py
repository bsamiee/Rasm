"""Analytic subpixel motion, boundary gates, and Hypothesis convex-combination invariants for `reconstruct`."""

from functools import partial

from hypothesis import given, strategies
import numpy
from numpy.typing import NDArray
import pytest

from rasm.rasters.analysis.temporal import reconstruct, TemporalDenoise, TemporalFrame
from rasm.rasters.color.colour_science import colour
from rasm.rasters.errors import RasterReason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


def _zero_motion(shape: tuple[int, int] = (4, 4)) -> NDArray[numpy.float32]:
    return numpy.zeros((*shape, 4), dtype=numpy.float32)


def _finite_float(low: float, high: float) -> strategies.SearchStrategy[float]:
    return strategies.floats(low, high, allow_nan=False, allow_infinity=False, allow_subnormal=False)


# --- [TESTS] ----------------------------------------------------------------------------


def test_temporal_denoise_matches_analytic_subpixel_edge_and_disocclusion_references() -> None:
    """Asymmetric XYZW motion matches closed-form subpixel bilinear warp, preserves center alpha, rejects out-of-bounds edges, and rejects disoccluded reverse motion."""
    blend = partial(reconstruct, TemporalDenoise(value=1.0, max_weight=0.25, tolerance=0.125))

    row, column = numpy.mgrid[:9, :12].astype(numpy.float32)
    current_alpha = numpy.full(row.shape, 0.625, dtype=numpy.float32)
    previous_alpha = numpy.full(row.shape, 0.5, dtype=numpy.float32)
    next_alpha = numpy.full(row.shape, 0.75, dtype=numpy.float32)
    current = numpy.stack((current_alpha * 0.5, current_alpha * 0.5, current_alpha * 0.5, current_alpha), axis=-1)
    previous_value = previous_alpha * (0.16 + 0.02 * column + 0.025 * row)
    previous = numpy.stack((previous_value, previous_value, previous_value, previous_alpha), axis=-1)
    next_value = next_alpha * (0.35 + 0.03 * column + 0.015 * row)
    following = numpy.stack((next_value, next_value, next_value, next_alpha), axis=-1)

    motion = numpy.broadcast_to(numpy.array((-1.25, 1.5, -2.25, -0.5), dtype=numpy.float32), current.shape)
    reverse_previous = numpy.broadcast_to(numpy.array((4.0, -3.0, -1.25, 1.5), dtype=numpy.float32), current.shape)
    reverse_following = numpy.broadcast_to(numpy.array((-2.25, -0.5, 5.0, 2.0), dtype=numpy.float32), current.shape)

    center = TemporalFrame(color=current, motion=motion)
    actual = settled(blend(center, TemporalFrame(color=previous, motion=reverse_previous), TemporalFrame(color=following, motion=reverse_following)))
    numpy.testing.assert_array_equal(actual[..., 3], current_alpha)
    numpy.testing.assert_allclose(actual[4, 5], (0.3037666015625, 0.3037666015625, 0.3037666015625, 0.625), rtol=0.0, atol=1e-6)
    numpy.testing.assert_allclose(actual[0, 0], (0.3125, 0.3125, 0.3125, 0.625), rtol=0.0, atol=1e-6)
    numpy.testing.assert_array_equal(settled(blend(center, TemporalFrame(color=previous, motion=reverse_following))), current)


def test_temporal_denoise_wraps_hsv_hue_distance_across_red_seam() -> None:
    """Circular hue distance `min(|dh|, 1 - |dh|)` blends `0.98` with `0.02` (distance `0.04 < 0.1`) while rejecting opposite hue `0.50`."""
    settings = TemporalDenoise(saturation=0.5, value=0.5, max_weight=0.25, tolerance=0.1)
    colors = colour.HSV_to_RGB(numpy.array(((0.98, 0.8, 0.6), (0.02, 0.8, 0.6), (0.50, 0.8, 0.6)), dtype=numpy.float64))
    motion = _zero_motion()
    center, close, far = (TemporalFrame(color=numpy.full((4, 4, 4), (float(r), float(g), float(b), 1.0), dtype=numpy.float32), motion=motion) for r, g, b in colors)
    blended = settled(reconstruct(settings, center, close))
    numpy.testing.assert_allclose(blended[1, 1, :3], 0.85 * colors[0] + 0.15 * colors[1], rtol=0.0, atol=1e-4)
    numpy.testing.assert_array_equal(settled(reconstruct(settings, center, far)), center.color)


@pytest.mark.parametrize(
    "settings",
    [
        pytest.param(TemporalDenoise(hue=0.0, saturation=1.0, value=1.0), id="zero-hue-threshold"),
        pytest.param(TemporalDenoise(hue=1.0, saturation=0.0, value=1.0), id="zero-saturation-threshold"),
        pytest.param(TemporalDenoise(hue=1.0, saturation=1.0, value=0.0), id="zero-value-threshold"),
        pytest.param(TemporalDenoise(hue=1.0, saturation=1.0, value=1.0, max_weight=0.0), id="zero-max-weight"),
    ],
)
def test_temporal_denoise_zero_threshold_or_weight_disables_blending(settings: TemporalDenoise) -> None:
    """Setting any HSV threshold or `max_weight` to zero produces an output bit-identical to the center frame."""
    motion = _zero_motion()
    center = TemporalFrame(color=numpy.full((4, 4, 4), (0.4, 0.3, 0.2, 1.0), dtype=numpy.float32), motion=motion)
    neighbor = TemporalFrame(color=numpy.full((4, 4, 4), (0.42, 0.32, 0.22, 1.0), dtype=numpy.float32), motion=motion)
    numpy.testing.assert_array_equal(settled(reconstruct(settings, center, neighbor, neighbor)), center.color)


def test_temporal_denoise_tolerance_zero_boundary_and_nonfinite_motion_and_zero_alpha() -> None:
    """`tolerance == 0` accepts exact velocity agreement and rejects `1e-4` error; NaN/Inf velocities and zero-alpha pixels produce finite outputs without corrupting center."""
    strict = TemporalDenoise(hue=1.0, saturation=1.0, value=1.0, max_weight=0.25, tolerance=0.0)
    center = numpy.full((4, 4, 4), (0.2, 0.2, 0.2, 1.0), dtype=numpy.float32)
    neighbor = numpy.full((4, 4, 4), (0.6, 0.6, 0.6, 1.0), dtype=numpy.float32)
    zero_v = _zero_motion()

    current = TemporalFrame(color=center, motion=zero_v)
    adjacent = TemporalFrame(color=neighbor, motion=zero_v)
    exact = settled(reconstruct(strict, current, adjacent))
    assert float(exact[1, 1, 0]) == pytest.approx(0.26, abs=1e-5)

    drifted = zero_v.copy()
    drifted[..., 2] = 1e-4
    numpy.testing.assert_array_equal(settled(reconstruct(strict, current, TemporalFrame(color=neighbor, motion=drifted))), center)

    blend = partial(reconstruct, TemporalDenoise(hue=1.0, saturation=1.0, value=1.0, max_weight=0.25))
    bad_motion = numpy.full_like(zero_v, numpy.nan)
    bad_motion[0, 0] = numpy.inf
    bad_motion[0, 1] = -numpy.inf
    occluded = TemporalFrame(color=center, motion=bad_motion)
    transparent = TemporalFrame(color=numpy.full((4, 4, 4), 0.0, dtype=numpy.float32), motion=zero_v)
    numpy.testing.assert_array_equal(settled(blend(occluded, adjacent, adjacent)), center)
    numpy.testing.assert_array_equal(settled(blend(transparent, adjacent)), transparent.color)
    numpy.testing.assert_array_equal(settled(blend(current, transparent)), center)


@given(
    center_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    prev_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    next_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    alpha=_finite_float(0.05, 1.0),
    max_weight=_finite_float(0.0, 1.0 / 3.0),
)
def test_temporal_denoise_convex_combination_and_exact_alpha_invariants(
    center_rgb: tuple[float, float, float], prev_rgb: tuple[float, float, float], next_rgb: tuple[float, float, float], alpha: float, max_weight: float
) -> None:
    """Blended straight RGB lies strictly within the convex hull of center and neighbors with center retaining at least `1 - 2 * max_weight >= 1/3` weight, and alpha is bit-exact."""
    settings = TemporalDenoise(hue=1.0, saturation=5.0, value=5.0, max_weight=max_weight)
    center = numpy.full((2, 2, 4), (*(channel * alpha for channel in center_rgb), alpha), dtype=numpy.float32)
    previous = numpy.full((2, 2, 4), (*prev_rgb, 1.0), dtype=numpy.float32)
    following = numpy.full((2, 2, 4), (*next_rgb, 1.0), dtype=numpy.float32)
    motion = _zero_motion(shape=(2, 2))

    blended = settled(reconstruct(settings, *(TemporalFrame(color=plane, motion=motion) for plane in (center, previous, following))))
    assert numpy.isfinite(blended).all()
    assert numpy.array_equal(blended[..., 3], center[..., 3])

    straight = blended[0, 0, :3] / numpy.float32(alpha)
    c, p, n = (numpy.asarray(rgb, dtype=numpy.float64) for rgb in (center_rgb, prev_rgb, next_rgb))
    lo = numpy.minimum.reduce((c, p, n))
    hi = numpy.maximum.reduce((c, p, n))
    assert numpy.all(straight >= lo - 1e-5)
    assert numpy.all(straight <= hi + 1e-5)

    max_shift = max_weight * (numpy.abs(p - c) + numpy.abs(n - c))
    assert numpy.all(numpy.abs(straight - c) <= max_shift + 1e-4)


def test_temporal_refuses_a_frame_without_pixels() -> None:
    """Reject an empty frame before temporal filtering."""
    empty = numpy.empty((0, 4, 4), dtype=numpy.float32)
    refused(reconstruct(TemporalDenoise(), TemporalFrame(color=empty, motion=empty)), RasterReason.SHAPE_MISMATCH)
