"""Benchmarks for in-Blender Darkroom `temporal_denoise.blended_frame` across 512p, 720p, and 1080p motion triplets."""

from types import SimpleNamespace

import bpy
import numpy as np
import pytest
from rasm_bench_blender_support import assert_non_black, BenchmarkFixture, digest_array
from rasm_testing import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _build_motion_triplet(height: int, width: int) -> tuple[tuple[np.ndarray, np.ndarray], tuple[np.ndarray, np.ndarray], tuple[np.ndarray, np.ndarray]]:
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    alpha = np.where((x - 0.5) ** 2 + (y - 0.5) ** 2 < 0.42, 0.875, 0.5).astype(np.float32)
    r = (0.12 + 0.72 * x) * alpha
    g = (0.10 + 0.65 * y) * alpha
    b = (0.08 + 0.55 * (1.0 - x)) * alpha
    current = np.ascontiguousarray(np.stack((r, g, b, alpha), axis=-1), dtype=np.float32)
    previous = np.ascontiguousarray(np.roll(current, shift=(1, -1), axis=(0, 1)), dtype=np.float32)
    following = np.ascontiguousarray(np.roll(current, shift=(-1, 2), axis=(0, 1)), dtype=np.float32)
    motion = np.broadcast_to(np.array((-1.25, 1.0, 2.0, -1.0), dtype=np.float32), current.shape).copy()
    prev_vel = np.broadcast_to(np.array((0.0, 0.0, -1.25, 1.0), dtype=np.float32), current.shape).copy()
    next_vel = np.broadcast_to(np.array((2.0, -1.0, 0.0, 0.0), dtype=np.float32), current.shape).copy()
    return (current, motion), (previous, prev_vel), (following, next_vel)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,two_neighbors",
    [pytest.param(512, 512, False, id="easy-512x512-1neighbor"), pytest.param(720, 1280, True, id="mid-1280x720-2neighbors"), pytest.param(1080, 1920, True, id="hard-1920x1080-2neighbors")],
)
def test_bench_darkroom_temporal_host_blend(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, scene: bpy.types.Scene, height: int, width: int, *, two_neighbors: bool) -> None:
    """Measures `darkroom.temporal.temporal_denoise.blended_frame` inside Blender across 512p, 720p, and 1080p frames."""
    bound = settled(darkroom.temporal.temporal_denoise.settings.bound(darkroom.identity)).struct(scene)
    bound.hue = 0.1
    bound.saturation = 0.05
    bound.value = 0.05
    bound.max_weight = 0.25
    bound.tolerance = 1.0

    center, previous, following = _build_motion_triplet(height, width)
    second = following if two_neighbors else None

    blended = benchmark(lambda: settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, scene, center, previous, second)))
    assert blended.shape == (height, width, 4)
    assert_non_black(blended, label=f"temporal-host-{width}x{height}")
    np.testing.assert_array_equal(blended[..., 3], center[0][..., 3])
    assert len(digest_array(blended)) == 16
