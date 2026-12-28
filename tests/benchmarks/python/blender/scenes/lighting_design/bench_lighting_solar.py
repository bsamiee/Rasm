"""Sun paths of a year, which a scene draws again each time its sun is placed."""

from functools import partial
import math

import numpy
import pytest

from rasm.lighting_design.solar import Site, SunPaths
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_sun_paths_of(benchmark: BenchmarkFixture) -> None:
    """Follows the sun over Golden, Colorado, at each hour of a leap year, its noons between the two tropics."""
    site = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")
    run = partial(SunPaths.of, site, 2028)
    paths = benchmark(run)
    assert paths.analemmas.shape == (24, 366, 3)
    for directions in (paths.analemmas, paths.sky_band):
        numpy.testing.assert_allclose(numpy.linalg.norm(directions, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(paths.sky_band[:, (0, -1), 2], 0.0, atol=1e-10)
    noon, tropic = paths.analemmas[12, :, 2], math.radians(23.44)
    assert (float(noon.min()), float(noon.max())) == pytest.approx((math.cos(site.latitude + tropic), math.cos(site.latitude - tropic)), abs=0.002)
    assert numpy.all(paths.analemmas[0, :, 2] < 0)
    benchmark.extra_info |= {"digest": digest_array(paths.analemmas), **counted(run, calls=4)}
