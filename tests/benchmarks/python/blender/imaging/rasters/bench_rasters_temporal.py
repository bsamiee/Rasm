"""Denoising a render queue adds to each frame from the two beside it."""

from functools import partial

import numpy
from numpy.typing import NDArray

from rasm.rasters.analysis.temporal import reconstruct, TemporalDenoise, TemporalFrame
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_temporal_two_motion_neighbors(benchmark: BenchmarkFixture) -> None:
    """Moves both neighbors of a 1920 by 1080 frame onto it and blends each by how near its light is."""
    settings, offset, shifts = TemporalDenoise(), 9, (0.01, -0.02)
    luminance = synthetic_hdr_grid(1080, 1920, gain=1.0, seed=2026)[..., 1] * 0.5 + 0.25
    motion = numpy.broadcast_to(numpy.array((offset, 0, offset, 0), dtype=numpy.float32), (*luminance.shape, 4)).copy()

    def frame(light: NDArray[numpy.float32], /) -> TemporalFrame:
        return TemporalFrame(color=numpy.stack((light, light, light, numpy.ones_like(light)), axis=-1), motion=motion)

    neighbors = (frame(numpy.roll(luminance + numpy.float32(shift), side, axis=1)) for shift, side in zip(shifts, (offset, -offset), strict=True))
    run = partial(reconstruct, settings, frame(luminance), *neighbors)
    result = settled(benchmark(run))
    blended = luminance + sum(shift * settings.max_weight * (1 - abs(shift) / settings.value) for shift in shifts)
    interior = numpy.s_[2:-2, offset + 2 : -offset - 2]
    numpy.testing.assert_allclose(result[..., 1][interior], blended[interior], atol=2e-5, rtol=0)
    benchmark.extra_info |= {"digest": digest_array(result), **traced(run)}
