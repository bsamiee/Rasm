"""Benchmarks for in-Blender Darkroom `temporal_denoise.blended_frame` across 512p, 720p, and 1080p motion triplets."""

import bpy
import numpy as np
import numpy.typing as npt
import pytest
from tests.benchmarks.python.blender.darkroom.conftest import DarkroomHost

from rasm.blender_host.pixels import assert_non_black
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _motion_triplet(
    height: int, width: int, /, *, seed: int = 2026
) -> tuple[tuple[npt.NDArray[np.float32], npt.NDArray[np.float32]], tuple[npt.NDArray[np.float32], npt.NDArray[np.float32]], tuple[npt.NDArray[np.float32], npt.NDArray[np.float32]]]:
    """Generates premultiplied RGBA/XYZW frames with subpixel shifts, deterministic noise, and a disocclusion band."""
    base = synthetic_hdr_grid(height, width, channels=4, gain=1.0, edge_alpha=0.5, seed=seed)
    rng = np.random.default_rng(seed + 17)
    current = base.copy()
    current[..., :3] *= current[..., 3:]
    previous, following = (np.roll(base, shift=shift, axis=(0, 1)) for shift in ((1, -1), (-1, 2)))
    for neighbor in (previous, following):
        noise = rng.normal(0.0, 0.015, size=(height, width, 3)).astype(np.float32)
        neighbor[..., :3] = np.clip(neighbor[..., :3] + noise, 0.0, 2.0) * neighbor[..., 3:]
    motion, prev_motion, next_motion = (
        np.broadcast_to(np.array(vectors, dtype=np.float32), (height, width, 4)).copy() for vectors in ((-1.25, 1.0, 2.0, -1.0), (0.0, 0.0, -1.25, 1.0), (2.0, -1.0, 0.0, 0.0))
    )
    motion[: height // 10, :, :] = (6.0, -4.0, -6.0, 4.0)
    return (current, motion), (previous, prev_motion), (following, next_motion)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "height,width,two_neighbors",
    [pytest.param(512, 512, False, id="easy-512x512-1neighbor"), pytest.param(720, 1280, True, id="mid-1280x720-2neighbors"), pytest.param(1080, 1920, True, id="hard-1920x1080-2neighbors")],
)
def test_bench_darkroom_temporal_host_blend(benchmark: BenchmarkFixture, darkroom: DarkroomHost, camera_scene: bpy.types.Scene, height: int, width: int, *, two_neighbors: bool) -> None:
    """Measures `darkroom.temporal.temporal_denoise.blended_frame` inside Blender across 512p, 720p, and 1080p frames."""
    bound = settled(darkroom.temporal.temporal_denoise.settings.bound(darkroom.identity)).struct(camera_scene)
    bound.hue = 0.1
    bound.saturation = 0.05
    bound.value = 0.05
    bound.max_weight = 0.25
    bound.tolerance = 1.0

    center, previous, following = _motion_triplet(height, width)
    second = following if two_neighbors else None

    blended = benchmark(lambda: settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, camera_scene, center, previous, second)))
    assert blended.shape == (height, width, 4)
    assert_non_black(blended, label=f"temporal-host-{width}x{height}")
    np.testing.assert_array_equal(blended[..., 3], center[0][..., 3])
    assert not np.array_equal(blended[..., :3], center[0][..., :3])
    bypass = settled(darkroom.temporal.temporal_denoise.blended_frame(darkroom.identity, camera_scene, center, None, None))
    np.testing.assert_array_equal(bypass, center[0])
    benchmark.extra_info["digest"] = digest_array(blended)
