"""Benchmarks of `rasm.rendering.lighting.solar`: NREL SPA positions over a day and a year of minutes, solar days, and a year of sun paths."""

from calendar import isleap
import datetime
from functools import partial
import math

import numpy
from numpy.typing import NDArray
import pytest

from rasm.rendering.lighting.solar import Daylight, Polar, Site, SolarDay, SunPaths, SunPosition
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, traced
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_SITE = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")
_ARCTIC = Site(latitude=math.radians(78.2232), longitude=math.radians(15.6267), zone="Arctic/Longyearbyen")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("samples", [1440, 525_600], ids="samples={}".format)
def test_sun_position_at(benchmark: BenchmarkFixture, samples: int) -> None:
    """Measures refracted NREL SPA sun vectors over one day and one year of minutes."""
    seconds = datetime.datetime(2026, 1, 1, tzinfo=datetime.UTC).timestamp() + 60.0 * numpy.arange(samples, dtype=numpy.float64)

    def run() -> NDArray[numpy.float64]:
        return SunPosition.at(_SITE, seconds).apparent().vectors

    vectors = benchmark(run)
    sample = slice(None, None, 256)
    elevation = SunPosition.at(_SITE, seconds[sample]).apparent().elevation
    assert vectors.shape == (samples, 3)
    numpy.testing.assert_allclose(numpy.linalg.norm(vectors, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(vectors[sample, 2], numpy.sin(elevation), atol=1e-10)
    benchmark.extra_info |= {"digest": digest_array(vectors), **counted(run, calls=8), **traced(run)}


@pytest.mark.parametrize("site", [_SITE, _ARCTIC], ids=("site=golden-solstice", "site=svalbard-polar-day"))
def test_solar_day_of(benchmark: BenchmarkFixture, site: Site) -> None:
    """Measures solar noon and horizon crossings of one date, a daylight day and a polar day."""
    date = datetime.date(2026, 6, 21)
    day = settled(benchmark(SolarDay.of, site, date))
    assert day.noon.date() == date
    light = day.light
    assert (site is _ARCTIC and light is Polar.DAY) or (site is _SITE and isinstance(light, Daylight) and light.sunrise < day.noon < light.sunset)
    benchmark.extra_info["digest"] = digest_array(numpy.asarray((day.noon.timestamp(),), dtype=numpy.float64))


@pytest.mark.parametrize("year", [2026, 2028], ids="site=golden-year={}".format)
def test_sun_paths_of(benchmark: BenchmarkFixture, year: int) -> None:
    """Measures the hourly analemmas and the sky band of a common and a leap year."""
    run = partial(SunPaths.of, _SITE, year)
    paths = benchmark(run)
    assert paths.analemmas.shape == (24, 365 + isleap(year), 3)
    numpy.testing.assert_allclose(numpy.linalg.norm(paths.analemmas, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(numpy.linalg.norm(paths.sky_band, axis=-1), 1.0, atol=1e-10)
    assert paths.faces.max() < math.prod(paths.sky_band.shape[:2])
    benchmark.extra_info |= {"digest": digest_array(paths.analemmas), **counted(run, calls=4)}
