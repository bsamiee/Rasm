"""Analytic subpixel motion, boundary gates, and Hypothesis convex-combination invariants for `temporal_denoise`."""

from functools import partial
from pathlib import Path

import bpy
from colour import HSV_to_RGB
from hypothesis import given, strategies
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Installed
from rasm.imaging.analysis.temporal import TemporalFrame
from rasm.records.faults import Outcome
from rasm.testing.arrays import uniform_rgba
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _reconstruction(
    installed: Installed, identity: Identity, camera_scene: bpy.types.Scene, *, hue: float = 0.1, saturation: float = 0.05, value: float = 0.05, max_weight: float = 0.25, tolerance: float = 0.125
) -> partial[Outcome[NDArray[numpy.float32]]]:
    followup = installed("render.temporal").temporal_denoise
    bound = settled(followup.settings.bound(identity)).struct(camera_scene)
    bound.hue = hue
    bound.saturation = saturation
    bound.value = value
    bound.max_weight = max_weight
    bound.tolerance = tolerance
    return partial(followup.blended_frame, identity, camera_scene)


def _zero_motion(shape: tuple[int, int] = (4, 4)) -> NDArray[numpy.float32]:
    return numpy.zeros((*shape, 4), dtype=numpy.float32)


def _finite_float(low: float, high: float) -> strategies.SearchStrategy[float]:
    return strategies.floats(low, high, allow_nan=False, allow_infinity=False, allow_subnormal=False)


# --- [TEMPORAL_MATH]


def test_temporal_denoise_matches_analytic_subpixel_edge_and_disocclusion_references(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene, blender_artifacts: Path) -> None:
    """Asymmetric XYZW motion matches closed-form subpixel bilinear warp, preserves center alpha, rejects out-of-bounds edges, and rejects disoccluded reverse motion."""
    reconstruct = _reconstruction(installed, identity, camera_scene, value=1.0)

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

    actual = settled(reconstruct(TemporalFrame(color=current, motion=motion), TemporalFrame(color=previous, motion=reverse_previous), TemporalFrame(color=following, motion=reverse_following)))
    assert_pixels_close(actual[..., 3], current_alpha, rtol=0.0, atol=0.0, artifacts=blender_artifacts, label="temporal-alpha")
    assert_pixels_close(
        actual[4, 5], numpy.array((0.3037666015625, 0.3037666015625, 0.3037666015625, 0.625), dtype=numpy.float32), rtol=0.0, atol=1e-6, artifacts=blender_artifacts, label="temporal-subpixel"
    )
    assert_pixels_close(actual[0, 0], numpy.array((0.3125, 0.3125, 0.3125, 0.625), dtype=numpy.float32), rtol=0.0, atol=1e-6, artifacts=blender_artifacts, label="temporal-edge")

    opposite = settled(reconstruct(TemporalFrame(color=current, motion=motion), TemporalFrame(color=previous, motion=reverse_following), None))
    assert_pixels_close(opposite, current, rtol=0.0, atol=0.0, artifacts=blender_artifacts, label="temporal-disocclusion")


def test_temporal_denoise_wraps_hsv_hue_distance_across_red_seam(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene) -> None:
    """Circular hue distance `min(|dh|, 1 - |dh|)` blends `0.98` with `0.02` (distance `0.04 < 0.1`) while rejecting opposite hue `0.50`."""
    reconstruct = _reconstruction(installed, identity, camera_scene, saturation=0.5, value=0.5, tolerance=0.1)
    motion = _zero_motion()
    center_rgb = tuple(map(float, HSV_to_RGB(numpy.array((0.98, 0.8, 0.6), dtype=numpy.float64))))
    seam_neighbor_rgb = tuple(map(float, HSV_to_RGB(numpy.array((0.02, 0.8, 0.6), dtype=numpy.float64))))
    far_neighbor_rgb = tuple(map(float, HSV_to_RGB(numpy.array((0.50, 0.8, 0.6), dtype=numpy.float64))))

    center = uniform_rgba((center_rgb[0], center_rgb[1], center_rgb[2]))
    seam_neighbor = uniform_rgba((seam_neighbor_rgb[0], seam_neighbor_rgb[1], seam_neighbor_rgb[2]))
    far_neighbor = uniform_rgba((far_neighbor_rgb[0], far_neighbor_rgb[1], far_neighbor_rgb[2]))

    blended = settled(reconstruct(TemporalFrame(color=center, motion=motion), TemporalFrame(color=seam_neighbor, motion=motion), None))
    expected_rgb = 0.85 * numpy.array(center_rgb, dtype=numpy.float32) + 0.15 * numpy.array(seam_neighbor_rgb, dtype=numpy.float32)
    assert_pixels_close(blended[1, 1, :3], expected_rgb, rtol=0.0, atol=1e-4, label="hue-seam-blend")

    rejected = settled(reconstruct(TemporalFrame(color=center, motion=motion), TemporalFrame(color=far_neighbor, motion=motion), None))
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
def test_temporal_denoise_zero_threshold_or_weight_disables_blending(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene, threshold_overrides: dict[str, float]) -> None:
    """Setting any HSV threshold or `max_weight` to zero produces an output bit-identical to the center frame."""
    reconstruct = _reconstruction(installed, identity, camera_scene, **threshold_overrides)
    motion = _zero_motion()
    center = uniform_rgba((0.4, 0.3, 0.2))
    neighbor = uniform_rgba((0.42, 0.32, 0.22))
    actual = settled(reconstruct(TemporalFrame(color=center, motion=motion), TemporalFrame(color=neighbor, motion=motion), TemporalFrame(color=neighbor, motion=motion)))
    assert numpy.array_equal(actual, center)


def test_temporal_denoise_tolerance_zero_boundary_and_nonfinite_motion_and_zero_alpha(installed: Installed, identity: Identity, camera_scene: bpy.types.Scene) -> None:
    """`tolerance == 0` accepts exact velocity agreement and rejects `1e-4` error; NaN/Inf velocities and zero-alpha pixels produce finite outputs without corrupting center."""
    reconstruct = _reconstruction(installed, identity, camera_scene, hue=1.0, saturation=1.0, value=1.0, tolerance=0.0)
    center = uniform_rgba((0.2, 0.2, 0.2), alpha=1.0)
    neighbor = uniform_rgba((0.6, 0.6, 0.6), alpha=1.0)
    zero_v = _zero_motion()

    exact = settled(reconstruct(TemporalFrame(color=center, motion=zero_v), TemporalFrame(color=neighbor, motion=zero_v), None))
    assert float(exact[1, 1, 0]) == pytest.approx(0.26, abs=1e-5)

    drifted = zero_v.copy()
    drifted[..., 2] = 1e-4
    rejected = settled(reconstruct(TemporalFrame(color=center, motion=zero_v), TemporalFrame(color=neighbor, motion=drifted), None))
    assert numpy.array_equal(rejected, center)

    reconstruct = _reconstruction(installed, identity, camera_scene, hue=1.0, saturation=1.0, value=1.0, tolerance=1.0)
    bad_motion = numpy.full_like(zero_v, numpy.nan)
    bad_motion[0, 0] = numpy.inf
    bad_motion[0, 1] = -numpy.inf
    from_bad_motion = settled(reconstruct(TemporalFrame(color=center, motion=bad_motion), TemporalFrame(color=neighbor, motion=zero_v), TemporalFrame(color=neighbor, motion=zero_v)))
    assert numpy.isfinite(from_bad_motion).all()
    assert numpy.array_equal(from_bad_motion, center)

    transparent_center = uniform_rgba((0.5, 0.3, 0.1), alpha=0.0, premultiply=True)
    from_transparent_center = settled(reconstruct(TemporalFrame(color=transparent_center, motion=zero_v), TemporalFrame(color=neighbor, motion=zero_v), None))
    assert numpy.isfinite(from_transparent_center).all()
    assert numpy.array_equal(from_transparent_center, transparent_center)

    transparent_neighbor = uniform_rgba((0.9, 0.9, 0.9), alpha=0.0, premultiply=True)
    from_transparent_neighbor = settled(reconstruct(TemporalFrame(color=center, motion=zero_v), TemporalFrame(color=transparent_neighbor, motion=zero_v), None))
    assert numpy.array_equal(from_transparent_neighbor, center)


@given(
    center_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    prev_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    next_rgb=strategies.tuples(_finite_float(0.01, 2.0), _finite_float(0.01, 2.0), _finite_float(0.01, 2.0)),
    alpha=_finite_float(0.05, 1.0),
    max_weight=_finite_float(0.0, 1.0 / 3.0),
)
def test_temporal_denoise_convex_combination_and_exact_alpha_invariants(
    installed: Installed, identity: Identity, center_rgb: tuple[float, float, float], prev_rgb: tuple[float, float, float], next_rgb: tuple[float, float, float], alpha: float, max_weight: float
) -> None:
    """Blended straight RGB lies strictly within the convex hull of center and neighbors with center retaining at least `1 - 2 * max_weight >= 1/3` weight, and alpha is bit-exact."""
    camera_scene = bpy.context.scene
    assert camera_scene is not None
    reconstruct = _reconstruction(installed, identity, camera_scene, hue=1.0, saturation=5.0, value=5.0, max_weight=max_weight, tolerance=1.0)
    center = uniform_rgba(center_rgb, alpha=alpha, premultiply=True, shape=(2, 2))
    previous = uniform_rgba(prev_rgb, alpha=1.0, shape=(2, 2))
    following = uniform_rgba(next_rgb, alpha=1.0, shape=(2, 2))
    motion = _zero_motion(shape=(2, 2))

    blended = settled(reconstruct(TemporalFrame(color=center, motion=motion), TemporalFrame(color=previous, motion=motion), TemporalFrame(color=following, motion=motion)))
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
