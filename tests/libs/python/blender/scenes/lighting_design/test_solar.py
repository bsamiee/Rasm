"""Where the sun stands by NREL's algorithm, the days of a site, and the paths and moments of a study."""

from collections import Counter
import datetime
import math

from hypothesis import given, strategies
import numpy
import pytest

from rasm.lighting_design.solar import Daylight, Polar, Site, SolarDay, Study, SunPaths, SunPosition
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------

# --- [POSITIONS]


def test_apparent_position_matches_nrel_reference_for_elevated_observer() -> None:
    """The Golden, Colorado observer in Appendix A.5 gives sub-millidegree coordinates."""
    site = Site(latitude=math.radians(39.742476), longitude=math.radians(-105.1786), altitude=1830.14, delta_t=datetime.timedelta(seconds=67))
    seconds = datetime.datetime(2003, 10, 17, 19, 30, 30, tzinfo=datetime.UTC).timestamp()
    geometric = SunPosition.at(site, numpy.full((1, 1), seconds))
    apparent = geometric.apparent(pressure=820.0, temperature=11.0)
    assert apparent.elevation.shape == apparent.azimuth.shape == (1, 1)
    assert math.degrees(apparent.elevation.item()) == pytest.approx(39.888378, abs=0.0003)
    assert math.degrees(apparent.azimuth.item()) % 360.0 == pytest.approx(194.340241, abs=0.0003)
    assert math.degrees(geometric.elevation.item()) == pytest.approx(39.872046, abs=0.0003)


@given(latitude=strategies.floats(-math.pi / 2.0, math.pi / 2.0), longitude=strategies.floats(-math.pi, math.pi), seconds=strategies.floats(0.0, 4.0e9))
def test_a_declination_and_hour_angle_stand_the_sun_where_an_observer_sees_it(latitude: float, longitude: float, seconds: float) -> None:
    """Yearly paths read the sun from the middle of the Earth, which parallax moves by less than 9 seconds of arc."""
    site, moment = Site(latitude=latitude, longitude=longitude), numpy.array([seconds])
    seen, drawn = SunPosition.at(site, moment), SunPosition.of(site, *SunPosition.equatorial(longitude, moment))
    assert numpy.linalg.norm(seen.vectors - drawn.vectors) < math.radians(9.0 / 3600.0)


@pytest.mark.parametrize("latitude, hourly", [(math.pi / 2.0, 15.0), (-math.pi / 2.0, -15.0)])
def test_the_sun_circles_a_pole_at_an_even_pace(latitude: float, hourly: float) -> None:
    """Azimuth runs on past a half turn, so a keyed sun never spins back."""
    seconds = datetime.datetime(2024, 6, 21, tzinfo=datetime.UTC).timestamp() + 3600.0 * numpy.arange(48, dtype=numpy.float64)
    assert numpy.degrees(numpy.diff(SunPosition.at(Site(latitude=latitude), seconds).azimuth)) == pytest.approx(hourly, abs=0.01)


@pytest.mark.parametrize("north, expected", [(0.0, (1.0, 0.0, 0.0)), (math.pi / 2.0, (0.0, 1.0, 0.0))])
def test_a_sun_in_the_east_stands_where_the_scene_has_its_east(north: float, expected: tuple[float, float, float]) -> None:
    """East is +X of a scene whose +Y points north, and +Y of one turned a quarter clockwise."""
    assert SunPosition(azimuth=numpy.array(math.pi / 2.0), elevation=numpy.array(0.0), north=north).vectors == pytest.approx(expected, abs=1e-12)


def test_air_lifts_the_sun_on_the_horizon_and_leaves_one_that_has_set() -> None:
    """Equation 42 of Reda and Andreas gives half a degree at 0, where the sun has set below -0.8334."""
    elevation = numpy.radians(numpy.array([-0.84, 0.0]))
    lifted = SunPosition(azimuth=numpy.zeros(2), elevation=elevation, north=0.0).apparent().elevation - elevation
    assert numpy.degrees(lifted) == pytest.approx((0.0, 0.4811), abs=1e-3)


# --- [DAYS]


def test_site_refuses_a_time_zone_nobody_knows() -> None:
    """A name missing from the IANA database reads as an invalid site, also from a file."""
    with pytest.raises(ValueError, match="No time zone found"):
        Site(zone="Mars/Olympus")


@pytest.mark.parametrize(
    "latitude, longitude, zone, date, minutes",
    [(51.5074, -0.1278, "Europe/London", datetime.date(2024, 3, 20), (362.3, 727.8, 1094.3)), (-36.8485, 174.7633, "Pacific/Auckland", datetime.date(2024, 6, 15), (452.0, 741.5, 1030.9))],
    ids=["London", "Auckland"],
)
def test_a_day_has_the_sunrise_noon_and_sunset_of_its_own_date(latitude: float, longitude: float, zone: str, date: datetime.date, minutes: tuple[float, float, float]) -> None:
    """NOAA's solar equations give these minutes of the local day, also where the sun rises on the day before by UTC."""
    day = settled(SolarDay.of(Site(latitude=math.radians(latitude), longitude=math.radians(longitude), zone=zone), date))
    assert isinstance(day.light, Daylight)
    moments = day.light.sunrise, day.noon, day.light.sunset
    assert {moment.date() for moment in moments} == {date}
    assert [moment.hour * 60.0 + moment.minute + moment.second / 60.0 for moment in moments] == pytest.approx(minutes, abs=1.0)


@pytest.mark.parametrize("latitude, expected", [(78.22, Polar.DAY), (-90.0, Polar.NIGHT)])
def test_a_june_solstice_has_no_night_in_the_north_and_no_day_in_the_south(latitude: float, expected: Polar) -> None:
    """A day without a crossing says which side of the horizon the sun keeps to."""
    assert settled(SolarDay.of(Site(latitude=math.radians(latitude)), datetime.date(2024, 6, 21))).light is expected


# --- [STUDIES]


def test_the_paths_of_a_leap_year_are_a_band_of_quads_and_arcs_that_open_at_the_horizon() -> None:
    """At 50 degrees north the sun of 9 to 15 o'clock never sets, and that of the five hours on either side does in winter."""
    paths = SunPaths.of(Site(latitude=math.radians(50.0)), 2024)
    assert paths.analemmas.shape == (24, 366, 3)
    corners = paths.sky_band.reshape(-1, 3)[paths.faces]
    assert numpy.linalg.norm(corners - numpy.roll(corners, 1, axis=1), axis=-1).max() < math.radians(2.0)
    assert corners[..., 2].min() == pytest.approx(0.0, abs=1e-12)
    assert Counter(closed for _, closed in paths.arcs) == {True: 7, False: 10}
    assert all(points[:, 2].min() >= 0.0 for points, _ in paths.arcs)


@pytest.mark.parametrize(
    "start, step, expected",
    [
        ("2024-03-09T09:00", datetime.timedelta(days=1), ["2024-03-09T09:00:00-05:00", "2024-03-10T09:00:00-04:00"]),
        ("2024-11-03T00:30", datetime.timedelta(hours=1), ["2024-11-03T00:30:00-04:00", "2024-11-03T01:30:00-04:00", "2024-11-03T01:30:00-05:00"]),
    ],
    ids=["days", "hours"],
)
def test_a_study_steps_days_by_the_clock_and_hours_by_the_time_that_passes(start: str, step: datetime.timedelta, expected: list[str]) -> None:
    """New York keeps 9 o'clock through a day of 23 hours, and shows half past one twice when clocks go back."""
    study = Study(site=Site(zone="America/New_York"), start=datetime.datetime.fromisoformat(start), step=step, frames=len(expected))
    assert [moment.isoformat() for moment in settled(study.moments())] == expected


def test_a_study_past_the_last_year_of_the_calendar_is_refused() -> None:
    """No clock shows the year after 9999."""
    refused(Study(start=datetime.datetime.fromisoformat("9999-12-31T12:00"), step=datetime.timedelta(days=1), frames=2).moments(), Reason.OUTSIDE)
