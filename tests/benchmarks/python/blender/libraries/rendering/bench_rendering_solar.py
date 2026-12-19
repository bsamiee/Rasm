"""Benchmarks of `rasm.rendering.lighting.solar`: NREL SPA positions over a day and a year of minutes, solar days, and a year of sun paths."""

from collections.abc import Callable
import datetime
from functools import partial
import math

import numpy
from numpy.typing import NDArray
import pytest

from rasm.rendering.lighting.solar import Daylight, Site, SolarDay, SunPaths, SunPosition
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture, counted, traced
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_SITE = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")
_ARCTIC = Site(latitude=math.radians(78.2232), longitude=math.radians(15.6267), zone="Arctic/Longyearbyen")
_START = datetime.datetime(2026, 1, 1, tzinfo=datetime.UTC).timestamp()
_SAMPLES = (pytest.param(1440, id="samples=1440"), pytest.param(525_600, id="samples=525600"))
_DATES = (pytest.param(_SITE, datetime.date(2026, 6, 21), id="site=golden-solstice"), pytest.param(_ARCTIC, datetime.date(2026, 6, 21), id="site=svalbard-polar-day"))
_YEARS = (pytest.param(_SITE, 2026, id="site=golden-year=2026"), pytest.param(_SITE, 2028, id="site=golden-year=2028"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _apparent(site: Site, seconds: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
    return SunPosition.at(site, seconds).apparent().vectors


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("samples", _SAMPLES)
def test_sun_position_at(benchmark: BenchmarkFixture, samples: int) -> None:
    """Measures refracted NREL SPA sun vectors over one day and one year of minutes."""
    seconds = _START + 60.0 * numpy.arange(samples, dtype=numpy.float64)
    run: Callable[[], NDArray[numpy.float64]] = partial(_apparent, _SITE, seconds)
    vectors = benchmark(run)
    elevation = SunPosition.at(_SITE, seconds[::256]).apparent().elevation
    assert vectors.shape == (samples, 3)
    numpy.testing.assert_allclose(numpy.linalg.norm(vectors, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(vectors[::256, 2], numpy.sin(elevation), atol=1e-10)
    benchmark.extra_info |= {"digest": digest_array(vectors), **counted(run, calls=8), **traced(run)}


@pytest.mark.parametrize("site,date", _DATES)
def test_solar_day_of(benchmark: BenchmarkFixture, site: Site, date: datetime.date) -> None:
    """Measures solar noon and horizon crossings of one date, a daylight day and a polar day."""
    day = benchmark(lambda: settled(SolarDay.of(site, date)))
    assert day.noon.date() == date
    match day.light:
        case Daylight(sunrise=sunrise, sunset=sunset):
            assert sunrise < day.noon < sunset
        case polar:
            assert site is _ARCTIC, polar
    benchmark.extra_info["digest"] = digest_array(numpy.asarray((day.noon.timestamp(),), dtype=numpy.float64))


@pytest.mark.parametrize("site,year", _YEARS)
def test_sun_paths_of(benchmark: BenchmarkFixture, site: Site, year: int) -> None:
    """Measures the hourly analemmas and the sky band of a common and a leap year."""
    run: Callable[[], SunPaths] = partial(SunPaths.of, site, year)
    paths = benchmark(run)
    assert paths.analemmas.shape == (24, 365 + (year % 4 == 0), 3)
    numpy.testing.assert_allclose(numpy.linalg.norm(paths.analemmas, axis=-1), 1.0, atol=1e-10)
    numpy.testing.assert_allclose(numpy.linalg.norm(paths.sky_band, axis=-1), 1.0, atol=1e-10)
    assert paths.faces.max() < math.prod(paths.sky_band.shape[:2])
    benchmark.extra_info |= {"digest": digest_array(paths.analemmas), **counted(run, calls=4)}
