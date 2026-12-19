"""NREL SPA sun positions, refraction cutoffs, polar days, sun paths, and DST studies."""

import datetime
from itertools import pairwise
import math
import zoneinfo

from hypothesis import given, strategies
import msgspec
import numpy
import pytest

from rasm.rendering.errors import RenderReason
from rasm.rendering.lighting.solar import Daylight, Polar, Site, SolarDay, Study, SunPaths, SunPosition
from rasm.testing.outcomes import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SITE_VALIDATION]


@pytest.mark.parametrize("zone", ["", "Mars/Olympus", "Invalid/Timezone"])
def test_site_refuses_unknown_iana_time_zones(zone: str) -> None:
    """Site rejects time zone keys absent from the IANA database."""
    with pytest.raises(ValueError, match=r"No time zone found|ZoneInfo keys"):
        Site(zone=zone)


@pytest.mark.parametrize("raw", [{"latitude": 2.0}, {"latitude": -2.0}, {"longitude": 4.0}, {"north": -4.0}])
def test_site_bounds_latitude_longitude_and_north_on_decode(raw: dict[str, float]) -> None:
    """Decoding a Site enforces Inclination [-pi/2, pi/2] and Bearing [-pi, pi]."""
    with pytest.raises(msgspec.ValidationError, match="Expected"):
        msgspec.convert(raw, Site)


# --- [SUN_POSITION_ORACLES]


def test_sun_position_matches_nrel_spa_golden_reference_vector() -> None:
    """Reda & Andreas (2004) Appendix A.5 (2003-10-17 12:30:30 MST, Golden CO): apparent elevation ~39.89 deg, azimuth ~194.34 deg."""
    site = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), zone="America/Denver")
    moment = datetime.datetime(2003, 10, 17, 19, 30, 30, tzinfo=datetime.UTC)
    position = SunPosition.at(site, numpy.array([moment.timestamp()])).apparent()
    elevation_deg = math.degrees(float(position.elevation[0]))
    azimuth_deg = math.degrees(float(position.azimuth[0])) % 360.0
    assert elevation_deg == pytest.approx(39.888378, abs=0.05)
    assert azimuth_deg == pytest.approx(194.340241, abs=0.35)


@pytest.mark.parametrize(
    "moment, expected_declination_deg",
    [
        (datetime.datetime(2024, 3, 20, 3, 6, tzinfo=datetime.UTC), 0.0),
        (datetime.datetime(2024, 6, 20, 20, 51, tzinfo=datetime.UTC), 23.436),
        (datetime.datetime(2024, 9, 22, 12, 44, tzinfo=datetime.UTC), 0.0),
        (datetime.datetime(2024, 12, 21, 9, 20, tzinfo=datetime.UTC), -23.436),
    ],
)
def test_equatorial_declination_matches_equinoxes_and_solstices(moment: datetime.datetime, expected_declination_deg: float) -> None:
    """Solar declination is 0 deg at equinoxes and +/-23.436 deg at solstices."""
    declination, _ = SunPosition.equatorial(0.0, numpy.array([moment.timestamp()]))
    assert math.degrees(float(declination[0])) == pytest.approx(expected_declination_deg, abs=0.05)


@pytest.mark.parametrize(
    "rotation, elevation, expected",
    [(0.0, 0.0, (0.0, 1.0, 0.0)), (math.pi / 2.0, 0.0, (1.0, 0.0, 0.0)), (math.pi, 0.0, (0.0, -1.0, 0.0)), (-math.pi / 2.0, 0.0, (-1.0, 0.0, 0.0)), (0.0, math.pi / 2.0, (0.0, 0.0, 1.0))],
)
def test_sun_position_toward_maps_clockwise_from_plus_y_with_plus_z_up(rotation: float, elevation: float, expected: tuple[float, float, float]) -> None:
    """Rotation 0 points along +Y (north), +pi/2 along +X (east), and elevation +pi/2 along +Z (zenith)."""
    vector = SunPosition.toward(numpy.array(rotation), numpy.array(elevation))
    assert tuple(vector.tolist()) == pytest.approx(expected, abs=1e-12)


@given(
    latitude=strategies.floats(min_value=-math.pi / 2.0, max_value=math.pi / 2.0, allow_nan=False, allow_infinity=False),
    north=strategies.floats(min_value=-math.pi, max_value=math.pi, allow_nan=False, allow_infinity=False),
    declination=strategies.floats(min_value=-0.41, max_value=0.41, allow_nan=False, allow_infinity=False),
    hour=strategies.floats(min_value=-math.pi, max_value=math.pi, allow_nan=False, allow_infinity=False),
)
def test_sun_position_obeys_unit_vector_and_spherical_astronomy_law(latitude: float, north: float, declination: float, hour: float) -> None:
    """Every position yields a unit vector, obeys sin(el) = sin(phi)sin(dec) + cos(phi)cos(dec)cos(H), and shifts rotation by north."""
    site = Site(latitude=latitude, north=north)
    position = SunPosition.of(site, numpy.array([declination]), numpy.array([hour]))
    vector = position.vectors[0]
    expected_sin_el = math.sin(latitude) * math.sin(declination) + math.cos(latitude) * math.cos(declination) * math.cos(hour)
    assert math.hypot(*vector.tolist()) == pytest.approx(1.0, abs=1e-12)
    assert math.sin(float(position.elevation[0])) == pytest.approx(expected_sin_el, abs=1e-12)
    assert float(position.rotation[0]) == pytest.approx(float(position.azimuth[0]) - north, abs=1e-12)


@pytest.mark.parametrize("latitude", [math.pi / 2.0, -math.pi / 2.0])
def test_sun_position_is_pole_safe_with_continuous_unwrapped_azimuth(latitude: float) -> None:
    """At exact geographic poles, 24 hourly positions stay finite with continuous unwrapped azimuth."""
    site = Site(latitude=latitude)
    start = datetime.datetime(2024, 6, 21, 0, 0, tzinfo=datetime.UTC).timestamp()
    seconds = start + 3600.0 * numpy.arange(24, dtype=numpy.float64)
    position = SunPosition.at(site, seconds)
    assert numpy.all(numpy.isfinite(position.azimuth))
    assert numpy.all(numpy.isfinite(position.elevation))
    assert numpy.all(numpy.abs(numpy.diff(position.azimuth)) < math.pi)
    assert numpy.allclose(numpy.linalg.norm(position.vectors, axis=-1), 1.0, atol=1e-12)


def test_apparent_refraction_applies_above_horizon_cutoff_and_vanishes_below() -> None:
    """Refraction raises elevation strictly above -0.83337 deg, matches Reda & Andreas (2004) Eq. 16 at 0 deg, and equals zero below cutoff."""
    below = numpy.radians(numpy.array([-30.0, -5.0, -0.84]))
    above = numpy.radians(numpy.array([-0.5, 0.0, 5.0, 45.0]))
    elevations = numpy.concatenate((below, above))
    geometric = SunPosition(azimuth=numpy.zeros_like(elevations), elevation=elevations, north=0.0)
    apparent = geometric.apparent()
    deltas = numpy.degrees(apparent.elevation - geometric.elevation)
    assert numpy.all(deltas[: len(below)] == 0.0)
    assert numpy.all(deltas[len(below) :] > 0.0)
    assert deltas[len(below)] > deltas[-1]
    expected_zero = (1013.25 / 1010.0) * (283.0 / 285.0) * (1.02 / (60.0 * math.tan(math.radians(10.3 / 5.11))))
    assert deltas[len(below) + 1] == pytest.approx(expected_zero, abs=1e-4)


# --- [SOLAR_DAY]


def test_solar_day_mid_latitude_equinox_matches_sunrise_noon_sunset_physics() -> None:
    """At London on the vernal equinox, sunrise < noon < sunset, daylight is ~12h08m, and noon peaks above +/-1h."""
    site = Site(latitude=math.radians(51.5074), longitude=math.radians(-0.1278), zone="Europe/London")
    day = settled(SolarDay.of(site, datetime.date(2024, 3, 20)))
    assert isinstance(day.light, Daylight)
    assert day.light.sunrise < day.noon < day.light.sunset
    assert day.noon.date() == datetime.date(2024, 3, 20)
    daylight_hours = (day.light.sunset - day.light.sunrise).total_seconds() / 3600.0
    assert daylight_hours == pytest.approx(12.13, abs=0.1)
    stamps = numpy.array([(day.noon - datetime.timedelta(hours=1)).timestamp(), day.noon.timestamp(), (day.noon + datetime.timedelta(hours=1)).timestamp()])
    elevations = SunPosition.at(site, stamps).elevation
    assert elevations[1] > elevations[0]
    assert elevations[1] > elevations[2]
    horizon_el = numpy.degrees(SunPosition.at(site, numpy.array([day.light.sunrise.timestamp(), day.light.sunset.timestamp()])).elevation)
    assert horizon_el == pytest.approx((-0.8333, -0.8333), abs=0.1)


@pytest.mark.parametrize(
    "latitude_deg, date, expected",
    [
        (78.22, datetime.date(2024, 6, 21), Polar.DAY),
        (78.22, datetime.date(2024, 12, 21), Polar.NIGHT),
        (90.0, datetime.date(2024, 6, 21), Polar.DAY),
        (90.0, datetime.date(2024, 12, 21), Polar.NIGHT),
        (-77.85, datetime.date(2024, 12, 21), Polar.DAY),
        (-77.85, datetime.date(2024, 6, 21), Polar.NIGHT),
    ],
)
def test_solar_day_classifies_arctic_and_antarctic_polar_extremes(latitude_deg: float, date: datetime.date, expected: Polar) -> None:
    """High-latitude summer and winter solstices resolve to Polar.DAY and Polar.NIGHT."""
    day = settled(SolarDay.of(Site(latitude=math.radians(latitude_deg)), date))
    assert day.light is expected


@pytest.mark.parametrize("latitude_deg, longitude_deg, zone", [(-36.8485, 174.7633, "Pacific/Auckland"), (-14.2756, -170.7020, "Pacific/Pago_Pago")])
def test_solar_day_handles_international_date_line_longitudes(latitude_deg: float, longitude_deg: float, zone: str) -> None:
    """Sites on both sides of the +/-180 deg meridian find noon on the requested local calendar date."""
    target = datetime.date(2024, 6, 15)
    site = Site(latitude=math.radians(latitude_deg), longitude=math.radians(longitude_deg), zone=zone)
    day = settled(SolarDay.of(site, target))
    assert isinstance(day.light, Daylight)
    assert day.noon.date() == target
    assert day.light.sunrise < day.noon < day.light.sunset


# --- [SUN_PATHS]


@pytest.mark.parametrize("year, expected_days", [(2025, 365), (2024, 366)])
def test_sun_paths_shapes_unit_vectors_and_quad_faces(year: int, expected_days: int) -> None:
    """Analemmas span 24 hours by leap-aware day count, all vectors have unit norm, and sky-band faces index valid quads."""
    site = Site(latitude=math.radians(40.0), longitude=math.radians(-74.0))
    paths = SunPaths.of(site, year)
    assert paths.analemmas.shape == (24, expected_days, 3)
    assert numpy.allclose(numpy.linalg.norm(paths.analemmas, axis=-1), 1.0, atol=1e-12)
    assert numpy.allclose(numpy.linalg.norm(paths.sky_band, axis=-1), 1.0, atol=1e-12)
    rows, cols, _ = paths.sky_band.shape
    faces = paths.faces
    assert faces.shape == ((rows - 1) * (cols - 1), 4)
    assert int(faces.min()) == 0
    assert int(faces.max()) == rows * cols - 1
    assert numpy.all(faces[:, 0] != faces[:, 2])


def test_sun_paths_arcs_distinguish_cyclic_daytime_loops_from_open_horizon_crossings() -> None:
    """At the equator, midday analemmas never set (cyclic=True), dawn/dusk loops split into open arcs, and every arc point stays above horizon."""
    paths = SunPaths.of(Site(), 2025)
    arcs = paths.arcs
    cyclic = tuple(piece for piece, is_cyclic in arcs if is_cyclic)
    opened = tuple(piece for piece, is_cyclic in arcs if not is_cyclic)
    assert len(cyclic) >= 10
    assert opened
    assert all(len(piece) > 1 and numpy.all(piece[:, 2] >= 0.0) for piece, _ in arcs)


# --- [STUDIES_AND_DST]


@pytest.mark.parametrize(
    "start, step, expected, elapsed",
    [
        (datetime.datetime.combine(datetime.date(2024, 3, 9), datetime.time(9, 0)), datetime.timedelta(days=1), ((3, 9, 9, 0, 0), (3, 10, 9, 0, 0), (3, 11, 9, 0, 0)), (23, 24)),
        (datetime.datetime.combine(datetime.date(2024, 11, 2), datetime.time(9, 0)), datetime.timedelta(days=1), ((11, 2, 9, 0, 0), (11, 3, 9, 0, 0), (11, 4, 9, 0, 0)), (25, 24)),
        (datetime.datetime.combine(datetime.date(2024, 3, 10), datetime.time(1, 0)), datetime.timedelta(hours=1), ((3, 10, 1, 0, 0), (3, 10, 3, 0, 0), (3, 10, 4, 0, 0)), (1, 1)),
        (
            datetime.datetime.combine(datetime.date(2024, 11, 3), datetime.time(0, 30)),
            datetime.timedelta(hours=1),
            ((11, 3, 0, 30, 0), (11, 3, 1, 30, 0), (11, 3, 1, 30, 1), (11, 3, 2, 30, 0)),
            (1, 1, 1),
        ),
    ],
)
def test_study_daily_steps_keep_wall_clock_and_subday_steps_keep_elapsed_time(
    start: datetime.datetime, step: datetime.timedelta, expected: tuple[tuple[int, int, int, int, int], ...], elapsed: tuple[int, ...]
) -> None:
    """Daily steps keep local time through 23h/25h days; hourly steps traverse missing and repeated hours in UTC."""
    moments = settled(Study(start=start, step=step, frames=len(expected)).moments(zoneinfo.ZoneInfo("America/New_York")))
    assert tuple((m.month, m.day, m.hour, m.minute, m.fold) for m in moments) == expected
    assert tuple(b.astimezone(datetime.UTC) - a.astimezone(datetime.UTC) for a, b in pairwise(moments)) == tuple(datetime.timedelta(hours=hours) for hours in elapsed)


def test_study_moments_overflow_returns_overflow_fault() -> None:
    """Stepping past datetime.MAXYEAR returns a `RenderReason.OVERFLOW` fault."""
    study = Study(start=datetime.datetime.combine(datetime.date(9999, 12, 31), datetime.time(12, 0)), step=datetime.timedelta(days=1), frames=3)
    assert len(refused(study.moments(zoneinfo.ZoneInfo("UTC")), RenderReason.OVERFLOW)) == 1


def test_study_positions_honors_refraction_flag() -> None:
    """`Study.positions` returns one position per frame and elevates above-horizon moments when refraction is enabled."""
    site = Site(latitude=math.radians(40.0), longitude=math.radians(-74.0), zone="America/New_York")
    study = Study(start=datetime.datetime.combine(datetime.date(2024, 6, 21), datetime.time(10, 0)), step=datetime.timedelta(hours=2), frames=3)
    geometric = settled(study.positions(site, refraction=False))
    apparent = settled(study.positions(site, refraction=True))
    assert geometric.elevation.shape == (3,)
    assert numpy.all(apparent.elevation > geometric.elevation)
