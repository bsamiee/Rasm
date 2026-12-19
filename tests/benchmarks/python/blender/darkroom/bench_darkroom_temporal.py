"""Darkroom temporal denoise `blended_frame` over motion-compensated windows of one and two neighbors, at a cache-resident and a DRAM-resident frame size."""

from collections.abc import Callable
from functools import partial
from types import ModuleType

import bpy
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender_host.pixels import assert_non_black
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_SIZES = (pytest.param(512, 512, id="size=512x512"), pytest.param(1080, 1920, id="size=1920x1080"))
_FRAMES = (pytest.param(2, id="frames=2"), pytest.param(3, id="frames=3"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("frames", _FRAMES)
@pytest.mark.parametrize("height,width", _SIZES)
def test_temporal_blend(benchmark: BenchmarkFixture, installed: Callable[[str], ModuleType], identity: Identity, camera_scene: bpy.types.Scene, height: int, width: int, frames: int) -> None:
    """Measures one temporal blend of a center frame with its neighbors under the scene's default settings, alpha kept and color moved, a window without neighbors returning the center unchanged."""
    denoise = installed("render.temporal").temporal_denoise
    base = synthetic_hdr_grid(height, width, channels=4, gain=1.0, edge_alpha=0.5, seed=2026)
    rng = numpy.random.default_rng(2043)

    def motion(vectors: tuple[float, float, float, float]) -> NDArray[numpy.float32]:
        return numpy.broadcast_to(numpy.asarray(vectors, dtype=numpy.float32), base.shape).copy()

    def neighbor(shift: tuple[int, int], vectors: tuple[float, float, float, float]) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
        plane = numpy.roll(base, shift, axis=(0, 1))
        rgb = plane[..., :3]
        rgb += rng.normal(0.0, 0.015, size=rgb.shape).astype(numpy.float32)
        numpy.clip(rgb, 0.0, 2.0, out=rgb)
        rgb *= plane[..., 3:]
        return plane, motion(vectors)

    center_motion = motion((-1.25, 1.0, 2.0, -1.0))
    center_motion[: height // 10] = (6.0, -4.0, -6.0, 4.0)
    previous = neighbor((1, -1), (0.0, 0.0, -1.25, 1.0))
    following = neighbor((-1, 2), (2.0, -1.0, 0.0, 0.0)) if frames == 3 else None
    base[..., :3] *= base[..., 3:]
    center = base, center_motion
    blended_frame = partial(denoise.blended_frame, identity, camera_scene, center, previous, following)
    blended = settled(benchmark(blended_frame))
    assert blended.shape == center[0].shape
    assert_non_black(blended, label=f"temporal-{frames}-{width}x{height}")
    numpy.testing.assert_array_equal(blended[..., 3], center[0][..., 3])
    assert not numpy.array_equal(blended[..., :3], center[0][..., :3])
    benchmark.extra_info |= {"digest": digest_array(blended), **counted(blended_frame, calls=4)}
