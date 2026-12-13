"""Benchmarks of `rasm.imaging.analysis.lighting`: key, fill, rim, palette, and mood reading of a studio plate."""

from collections.abc import Callable

import numpy
import PyOpenColorIO

from rasm.imaging.analysis.lighting import Lighting, LightingReading
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_lighting_read(benchmark: BenchmarkFixture, ocio_config: PyOpenColorIO.Config, shape: tuple[int, int]) -> None:
    """Measures one lighting reading of a studio plate keyed from the upper right, filled from the left, and rimmed from the lower left, its light read from above."""
    y = numpy.linspace(0.0, 1.0, shape[0], dtype=numpy.float32)[:, None]
    x = numpy.linspace(0.0, 1.0, shape[1], dtype=numpy.float32)[None, :]
    key = numpy.exp(-(((x - 0.72) ** 2) / 0.03 + ((y - 0.28) ** 2) / 0.04)) * 2.4
    fill = 0.08 + 0.22 * (1.0 - x) + 0.10 * y
    rim = numpy.exp(-(((x - 0.18) ** 2) / 0.015 + ((y - 0.80) ** 2) / 0.02)) * 1.1
    plane = numpy.stack(tuple(fill * gains[0] + key * gains[1] + rim * gains[2] for gains in ((1.05, 1.15, 0.85), (1.0, 1.0, 0.95), (0.95, 0.82, 1.25))), axis=-1, dtype=numpy.float32)
    run: Callable[[], LightingReading] = lambda: settled(Lighting().read(ocio_config, plane)).to_list()[0]
    reading = benchmark(run)
    assert reading.mean_luminance > 0.0
    assert reading.contrast > 0.0
    assert reading.key.mean() > reading.fill.mean() > reading.ambient.mean() > 0.0
    assert 0.0 < reading.direction[1] <= numpy.hypot(*reading.direction) <= 1.0
    benchmark.extra_info |= {"digest": digest_array(numpy.asarray((*reading.key, *reading.fill, *reading.direction), dtype=numpy.float64)), **counted(run, calls=4)}
