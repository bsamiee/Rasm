"""Darkroom temporal denoise `blended_frame` over motion-compensated windows of one and two neighbors, at a cache-resident and a DRAM-resident frame size."""

from functools import partial
from types import SimpleNamespace

import bpy
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender_host.pixels import assert_non_black
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, counted

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_SHIFTS = ((1, -1), (-1, 2))
_VECTORS = ((-1.25, 1.0, 2.0, -1.0), (0.0, 0.0, -1.25, 1.0), (2.0, -1.0, 0.0, 0.0))
_SIZES = (pytest.param(512, 512, id="size=512x512"), pytest.param(1080, 1920, id="size=1920x1080"))
_FRAMES = (pytest.param(2, id="frames=2"), pytest.param(3, id="frames=3"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _window(height: int, width: int, /) -> tuple[tuple[NDArray[numpy.float32], NDArray[numpy.float32]], ...]:
    """Returns the premultiplied center frame and its previous and following neighbors, each neighbor shifted and noised, every frame paired with its motion vectors and the top tenth of the center's vectors disagreeing with both neighbors."""
    base = synthetic_hdr_grid(height, width, channels=4, gain=1.0, edge_alpha=0.5, seed=2026)
    noise = numpy.random.default_rng(2043)
    colors = (base[..., :3], *(numpy.clip(numpy.roll(base[..., :3], shift, axis=(0, 1)) + noise.normal(0.0, 0.015, size=(height, width, 3)).astype(numpy.float32), 0.0, 2.0) for shift in _SHIFTS))
    alphas = (base[..., 3:], *(numpy.roll(base[..., 3:], shift, axis=(0, 1)) for shift in _SHIFTS))
    motions = tuple(numpy.broadcast_to(numpy.asarray(vectors, dtype=numpy.float32), (height, width, 4)).copy() for vectors in _VECTORS)
    motions[0][: height // 10] = (6.0, -4.0, -6.0, 4.0)
    return tuple((numpy.concatenate((color * alpha, alpha), axis=2), motion) for color, alpha, motion in zip(colors, alphas, motions, strict=True))


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("frames", _FRAMES)
@pytest.mark.parametrize("height,width", _SIZES)
def test_temporal_blend(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, height: int, width: int, frames: int) -> None:
    """Measures one temporal blend of a center frame with its neighbors under the scene's default settings, alpha kept and color moved, a window without neighbors returning the center unchanged."""
    denoise = darkroom.temporal.temporal_denoise
    center, previous, following = _window(height, width)
    blended_frame = partial(denoise.blended_frame, darkroom.identity, camera_scene, center, previous, following if frames == 3 else None)
    blended = settled(benchmark(blended_frame))
    assert blended.shape == center[0].shape
    assert_non_black(blended, label=f"temporal-{frames}-{width}x{height}")
    numpy.testing.assert_array_equal(blended[..., 3], center[0][..., 3])
    assert not numpy.array_equal(blended[..., :3], center[0][..., :3])
    numpy.testing.assert_array_equal(settled(denoise.blended_frame(darkroom.identity, camera_scene, center, None, None)), center[0])
    benchmark.extra_info |= {"digest": digest_array(blended), **counted(blended_frame, calls=4)}
