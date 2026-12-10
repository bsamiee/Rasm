"""Analytic subpixel motion, boundary gates, and Hypothesis convex-combination invariants for `temporal_denoise`."""

from pathlib import Path
from types import SimpleNamespace

import bpy
from colour import HSV_to_RGB
from hypothesis import given, HealthCheck, settings, strategies
import numpy as np
import numpy.typing as npt
import pytest
from rasm_blender_testing.pixels import assert_pixels_close

from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _configure_temporal(
    darkroom: SimpleNamespace,
    scene: bpy.types.Scene,
    *,
    hue: float = 0.1,
    saturation: float = 0.05,
    value: float = 0.05,
    max_weight: float = 0.25,
    tolerance: float = 0.125,
) -> None:
    bound = settled(darkroom.temporal.temporal_denoise.settings.bound(darkroom.identity)).struct(scene)
    bound.hue = hue
    bound.saturation = saturation
    bound.value = value
    bound.max_weight = max_weight
    bound.tolerance = tolerance


def _uniform_plane(rgb: tuple[float, float, float], alpha: float = 1.0, shape: tuple[int, int] = (4, 4)) -> npt.NDArray[np.float32]:
    height, width = shape
    color = np.array((rgb[0] * alpha, rgb[1] * alpha, rgb[2] * alpha, alpha), dtype=np.float32)
    return np.broadcast_to(color, (height, width, 4)).copy()


def _zero_motion(shape: tuple[int, int] = (4, 4)) -> npt.NDArray[np.float32]:
    return np.zeros((*shape, 4), dtype=np.float32)


def _finite_float(low: float, high: float) -> strategies.SearchStrategy[float]:
    return strategies.floats(low, high, allow_nan=False, allow_infinity=False, allow_subnormal=False)


# --- [TEMPORAL_MATH]


def test_temporal_denoise_matches_analytic_subpixel_edge_and_disocclusion_references(darkroom: SimpleNamespace, scene: bpy.types.Scene, blender_artifacts: Path) -> None:
    """Asymmetric XYZW motion matches closed-form subpixel bilinear warp, preserves center alpha, rejects out-of-bounds edges, and rejects disoccluded reverse motion."""
    _configure_temporal(darkroom, scene, value=1.0, max_weight=0.25, tolerance=0.125)

    row, column = np.mgrid[:9, :12].astype(np.float32)
    current_alpha = np.full(row.shape, 0.625, dtype=np.float32)
    previous_alpha = np.full(row.shape, 0.5, dtype=np.float32)
    next_alpha = np.full(row.shape, 0.75, dtype=np.float32)
    current = np.stack((current_alpha * 0.5, current_alpha * 0.5, current_alpha * 0.5, current_alpha), axis=-1)
    previous_value = previous_alpha * (0.16 + 0.02 * column + 0.025 * row)
    previous = np.stack((previous_value, previous_value, previous_value, previous_alpha), axis=-1)
    next_value = next_alpha * (0.35 + 0.03 * column + 0.015 * row)
    following = np.stack((next_value, next_value, next_value, next_alpha), axis=-1)

    motion = np.broadcast_to(np.array((-1.25, 1.5, -2.25, -0.5), dtype=np.float32), current.shape)
    reverse_previous = np.broadcast_to(np.array((4.0, -3.0, -1.25, 1.5), dtype=np.float32), current.shape)
    reverse_following = np.broadcast_to(np.array((-2.25, -0.5, 5.0, 2.0), dtype=np.float32), current.shape)

    actual = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (current, motion), (previous, reverse_previous), (following, reverse_following)))
    assert_pixels_close(actual[..., 3], current_alpha, rtol=0.0, atol=0.0, artifacts=blender_artifacts, label="temporal-alpha")
    assert_pixels_close(actual[4, 5], np.array((0.3037666015625, 0.3037666015625, 0.3037666015625, 0.625), dtype=np.float32), rtol=0.0, atol=1e-6, artifacts=blender_artifacts, label="temporal-subpixel")
    assert_pixels_close(actual[0, 0], np.array((0.3125, 0.3125, 0.3125, 0.625), dtype=np.float32), rtol=0.0, atol=1e-6, artifacts=blender_artifacts, label="temporal-edge")

    opposite = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (current, motion), (previous, reverse_following), None))
    assert_pixels_close(opposite, current, rtol=0.0, atol=0.0, artifacts=blender_artifacts, label="temporal-disocclusion")


def test_temporal_denoise_wraps_hsv_hue_distance_across_red_seam(darkroom: SimpleNamespace, scene: bpy.types.Scene) -> None:
    """Circular hue distance `min(|dh|, 1 - |dh|)` blends `0.98` with `0.02` (distance `0.04 < 0.1`) while rejecting opposite hue `0.50`."""
    _configure_temporal(darkroom, scene, hue=0.1, saturation=0.5, value=0.5, max_weight=0.25, tolerance=0.1)
    motion = _zero_motion()
    center_rgb = tuple(map(float, HSV_to_RGB(np.array((0.98, 0.8, 0.6), dtype=np.float64))))
    seam_neighbor_rgb = tuple(map(float, HSV_to_RGB(np.array((0.02, 0.8, 0.6), dtype=np.float64))))
    far_neighbor_rgb = tuple(map(float, HSV_to_RGB(np.array((0.50, 0.8, 0.6), dtype=np.float64))))

    center = _uniform_plane(center_rgb)
    seam_neighbor = _uniform_plane(seam_neighbor_rgb)
    far_neighbor = _uniform_plane(far_neighbor_rgb)

    blended = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, motion), (seam_neighbor, motion), None))
    expected_rgb = 0.85 * np.array(center_rgb, dtype=np.float32) + 0.15 * np.array(seam_neighbor_rgb, dtype=np.float32)
    assert_pixels_close(blended[1, 1, :3], expected_rgb, rtol=0.0, atol=1e-4, label="hue-seam-blend")

    rejected = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, motion), (far_neighbor, motion), None))
    assert_pixels_close(rejected, center, rtol=0.0, atol=0.0, label="hue-far-reject")


@pytest.mark.parametrize(
    "threshold_overrides",
    [
        pytest.param({"hue": 0.0, "saturation": 1.0, "value": 1.0}, id="zero-hue-threshold"),
        pytest.param({"hue": 1.0, "saturation": 0.0, "value": 1.0}, id="zero-saturation-threshold"),
        pytest.param({"hue": 1.0, "saturation": 1.0, "value": 0.0}, id="zero-value-threshold"),
        pytest.param({"hue": 1.0, "saturation": 1.0, "value": 1.0, "max_weight": 0.0}, id="zero-max-weight"),
    ],
)
def test_temporal_denoise_zero_threshold_or_weight_disables_blending(darkroom: SimpleNamespace, scene: bpy.types.Scene, threshold_overrides: dict[str, float]) -> None:
    """Setting any HSV threshold or `max_weight` to zero produces an output bit-identical to the center frame."""
    _configure_temporal(darkroom, scene, **threshold_overrides)
    motion = _zero_motion()
    center = _uniform_plane((0.4, 0.3, 0.2))
    neighbor = _uniform_plane((0.42, 0.32, 0.22))
    actual = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, motion), (neighbor, motion), (neighbor, motion)))
    assert np.array_equal(actual, center)


def test_temporal_denoise_tolerance_zero_boundary_and_nonfinite_motion_and_zero_alpha(darkroom: SimpleNamespace, scene: bpy.types.Scene) -> None:
    """`tolerance == 0` accepts exact velocity agreement and rejects `1e-4` error; NaN/Inf velocities and zero-alpha pixels produce finite outputs without corrupting center."""
    _configure_temporal(darkroom, scene, hue=1.0, saturation=1.0, value=1.0, max_weight=0.25, tolerance=0.0)
    center = _uniform_plane((0.2, 0.2, 0.2), alpha=1.0)
    neighbor = _uniform_plane((0.6, 0.6, 0.6), alpha=1.0)
    zero_v = _zero_motion()

    exact = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, zero_v), (neighbor, zero_v), None))
    assert float(exact[1, 1, 0]) == pytest.approx(0.26, abs=1e-5)

    drifted = zero_v.copy()
    drifted[..., 2] = 1e-4
    rejected = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, zero_v), (neighbor, drifted), None))
    assert np.array_equal(rejected, center)

    _configure_temporal(darkroom, scene, hue=1.0, saturation=1.0, value=1.0, max_weight=0.25, tolerance=1.0)
    bad_motion = np.full_like(zero_v, np.nan)
    bad_motion[0, 0] = np.inf
    bad_motion[0, 1] = -np.inf
    from_bad_motion = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, bad_motion), (neighbor, zero_v), (neighbor, zero_v)))
    assert np.isfinite(from_bad_motion).all()
    assert np.array_equal(from_bad_motion, center)

    transparent_center = _uniform_plane((0.5, 0.3, 0.1), alpha=0.0)
    from_transparent_center = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (transparent_center, zero_v), (neighbor, zero_v), None))
    assert np.isfinite(from_transparent_center).all()
    assert np.array_equal(from_transparent_center, transparent_center)

    transparent_neighbor = _uniform_plane((0.9, 0.9, 0.9), alpha=0.0)
    from_transparent_neighbor = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, zero_v), (transparent_neighbor, zero_v), None))
    assert np.array_equal(from_transparent_neighbor, center)


@settings(max_examples=25, deadline=None, suppress_health_check=[HealthCheck.function_scoped_fixture])
@given(
    center_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    prev_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    next_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    alpha=_finite_float(0.05, 1.0),
    max_weight=_finite_float(0.0, 1.0 / 3.0),
)
def test_temporal_denoise_convex_combination_and_exact_alpha_invariants(
    darkroom: SimpleNamespace,
    scene: bpy.types.Scene,
    center_rgb: tuple[float, float, float],
    prev_rgb: tuple[float, float, float],
    next_rgb: tuple[float, float, float],
    alpha: float,
    max_weight: float,
) -> None:
    """Blended straight RGB lies strictly within the convex hull of center and neighbors with center retaining at least `1 - 2 * max_weight >= 1/3` weight, and alpha is bit-exact."""
    _configure_temporal(darkroom, scene, hue=1.0, saturation=5.0, value=5.0, max_weight=max_weight, tolerance=1.0)
    center = _uniform_plane(center_rgb, alpha=alpha, shape=(2, 2))
    previous = _uniform_plane(prev_rgb, alpha=1.0, shape=(2, 2))
    following = _uniform_plane(next_rgb, alpha=1.0, shape=(2, 2))
    motion = _zero_motion(shape=(2, 2))

    blended = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, (center, motion), (previous, motion), (following, motion)))
    assert np.isfinite(blended).all()
    assert np.array_equal(blended[..., 3], center[..., 3])

    straight = blended[0, 0, :3] / np.float32(alpha)
    c, p, n = (np.asarray(rgb, dtype=np.float64) for rgb in (center_rgb, prev_rgb, next_rgb))
    lo = np.minimum.reduce((c, p, n))
    hi = np.maximum.reduce((c, p, n))
    assert np.all(straight >= lo - 1e-5)
    assert np.all(straight <= hi + 1e-5)

    max_shift = max_weight * (np.abs(p - c) + np.abs(n - c))
    assert np.all(np.abs(straight - c) <= max_shift + 1e-4)
