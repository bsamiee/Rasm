"""Motion-compensated reconstruction of a render queue frame."""

from functools import partial

import numpy
import pytest

from rasm.rasters.analysis.temporal import reconstruct, TemporalDenoise, TemporalFrame
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("height,width", [(720, 1280), (1080, 1920)], ids=("size=1280x720", "size=1920x1080"))
def test_temporal_two_motion_neighbors(benchmark: BenchmarkFixture, height: int, width: int) -> None:
    """Reconstruct a moving render with valid flows, a disocclusion and a rejected reverse flow."""
    settings = TemporalDenoise()
    luminance = synthetic_hdr_grid(height, width, gain=1.0, seed=2026)[..., 1] * 0.5 + 0.25
    alpha = numpy.ones((height, width), dtype=numpy.float32)
    offset = 9
    occluded = slice(height // 8, height // 4)
    inconsistent = slice(height // 2, height * 5 // 8)
    center_motion = numpy.broadcast_to(numpy.array((offset, 0, offset, 0), dtype=numpy.float32), (height, width, 4))
    center = TemporalFrame(color=numpy.stack((luminance, luminance, luminance, alpha), axis=-1), motion=numpy.ascontiguousarray(center_motion))

    previous_offset, following_offset = 0.01, -0.02
    previous_light = numpy.roll(luminance + numpy.float32(previous_offset), offset, axis=1)
    previous_alpha = alpha.copy()
    previous_alpha[occluded] = 0.0
    previous_light *= previous_alpha
    previous = TemporalFrame(color=numpy.stack((previous_light, previous_light, previous_light, previous_alpha), axis=-1), motion=center.motion)

    following_light = numpy.roll(luminance + numpy.float32(following_offset), -offset, axis=1)
    following_motion = center.motion.copy()
    following_motion[inconsistent, :, 0] = 0
    following = TemporalFrame(color=numpy.stack((following_light, following_light, following_light, alpha), axis=-1), motion=following_motion)

    expected = luminance.copy()
    previous_delta = numpy.full_like(expected, previous_offset * settings.max_weight * (1 - abs(previous_offset) / settings.value))
    previous_delta[occluded] = 0.0
    previous_delta[:, -offset:] = 0.0
    following_delta = numpy.full_like(expected, following_offset * settings.max_weight * (1 - abs(following_offset) / settings.value))
    following_delta[inconsistent] = 0.0
    following_delta[:, :offset] = 0.0
    expected += previous_delta + following_delta

    run = partial(reconstruct, settings, center, previous, following)
    frame = settled(benchmark(run))
    numpy.testing.assert_array_equal(frame[..., 3], alpha)
    columns, rows = numpy.arange(width), numpy.arange(height)
    x_boundaries = numpy.array((0, offset, width - offset, width))
    y_boundaries = numpy.array((0, occluded.start, occluded.stop, inconsistent.start, inconsistent.stop, height))
    exact = (numpy.abs(columns[:, None] + 0.5 - x_boundaries).min(axis=1) > 1.5)[None, :] & (numpy.abs(rows[:, None] + 0.5 - y_boundaries).min(axis=1) > 1.5)[:, None]
    observed = frame[..., :3][exact]
    numpy.testing.assert_allclose(observed, numpy.broadcast_to(expected[exact, None], observed.shape), atol=2e-5, rtol=0)
    benchmark.extra_info.update(digest=digest_array(frame), **traced(run))
