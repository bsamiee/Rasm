"""Annual sky paths generated for a sun study."""

from calendar import isleap
from functools import partial
import math

import numpy
import pytest

from rasm.lighting_design.solar import Site, SunPaths
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted

# --- [VALUES] ---------------------------------------------------------------------------

_SITE = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("year", [2026, 2028], ids="site=golden-year={}".format)
def test_sun_paths_of(benchmark: BenchmarkFixture, year: int) -> None:
    """Generate the annual sky band and hourly solar paths used by the scene guide."""
    run = partial(SunPaths.of, _SITE, year)
    paths = benchmark(run)
    assert paths.analemmas.shape == (24, 365 + isleap(year), 3)
    numpy.testing.assert_allclose(numpy.linalg.norm(paths.analemmas, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(numpy.linalg.norm(paths.sky_band, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(paths.sky_band[:, (0, -1), 2], 0, atol=1e-10)
    noon = paths.analemmas[12]
    obliquity = math.radians(23.44)
    assert float(noon[:, 2].max()) == pytest.approx(math.cos(_SITE.latitude - obliquity), abs=0.002)
    assert float(noon[:, 2].min()) == pytest.approx(math.cos(_SITE.latitude + obliquity), abs=0.002)
    assert numpy.all(noon[:, 1] < 0)
    assert numpy.all(paths.analemmas[0, :, 2] < 0)
    benchmark.extra_info.update(digest=digest_array(paths.analemmas), **counted(run, calls=4))
