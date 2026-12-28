"""Where the sun stands over a site by NREL's algorithm: its positions, days, paths and studies."""

import calendar
import datetime
from enum import auto, Enum
from functools import partial
import math
from typing import Annotated, Final, Self
import zoneinfo

from expression import Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from pvlib import spa

from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, Haze
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Bearing, Count, Finite, Inclination
from rasm.records.structs import ArrayRecord

# --- [VALUES] ---------------------------------------------------------------------------

_DAY: Final = datetime.timedelta(days=1)
_DAY_SECONDS: Final = _DAY.total_seconds()

# --- [TYPES] ----------------------------------------------------------------------------


class Polar(Enum):
    """Day sun crosses no horizon."""

    DAY = auto()
    NIGHT = auto()


class Site(msgspec.Struct, frozen=True, kw_only=True):
    """Observer longitude and latitude in radians, altitude in meters, and terrestrial time minus UT1."""

    latitude: Inclination = 0.0
    longitude: Bearing = 0.0
    north: Bearing = 0.0
    zone: str = "UTC"
    altitude: Finite = 0.0
    delta_t: datetime.timedelta = datetime.timedelta()

    def __post_init__(self) -> None:
        """Validates zone as a key the time zone database holds."""
        try:
            zoneinfo.ZoneInfo(self.zone)
        except zoneinfo.ZoneInfoNotFoundError as error:
            raise ValueError(*error.args) from error

    @property
    def clock(self) -> zoneinfo.ZoneInfo:
        """Time zone of site clock."""
        return zoneinfo.ZoneInfo(self.zone)

    def daylight(self, moment: Annotated[datetime.datetime, msgspec.Meta(tz=True)], /, *, heading: Bearing = 0.0, haze: Haze = CLEAR_HAZE) -> Outcome[Rig]:
        """Returns the day over the site at a moment, its sun where the air bends it to, seen by a camera that looks along a heading clockwise from true north. An `OUTSIDE` fault holds the height of a sun below the horizon."""
        position = SunPosition.at(self, numpy.array([moment.timestamp()])).apparent()
        azimuth, elevation = position.azimuth.item(), position.elevation.item()
        day = partial(Rig.daylight, azimuth=math.remainder(heading + math.pi - azimuth, math.tau), haze=haze, altitude=self.altitude)
        return Ok(elevation).filter_with(lambda height: height >= 0.0, lambda height: Fault.of(Reason.OUTSIDE, moment, f"{math.degrees(height):.1f}°", member="a sun above the horizon")).map(day)


class SunPosition(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """True azimuth and elevation in radians, with clockwise scene rotation."""

    azimuth: NDArray[numpy.float64]
    elevation: NDArray[numpy.float64]
    north: float

    @classmethod
    def of(cls, site: Site, declination: NDArray[numpy.float64], hour: NDArray[numpy.float64]) -> Self:
        """Returns pole-safe positions, azimuth unwrapped along time axis."""
        sine, meridian = numpy.sin(declination), numpy.cos(declination) * numpy.cos(hour)
        east = -numpy.cos(declination) * numpy.sin(hour)
        north = math.cos(site.latitude) * sine - math.sin(site.latitude) * meridian
        up = math.sin(site.latitude) * sine + math.cos(site.latitude) * meridian
        azimuth = numpy.arctan2(east, north)
        return cls(azimuth=_unwrapped(azimuth), elevation=numpy.arctan2(up, numpy.hypot(east, north)), north=site.north)

    @classmethod
    def at(cls, site: Site, seconds: NDArray[numpy.float64]) -> Self:
        """Returns topocentric positions shaped as POSIX seconds, with time on the last axis."""
        _, _, _, elevation, azimuth, _ = numpy.asarray(
            spa.solar_position(
                seconds.ravel(), math.degrees(site.latitude), math.degrees(site.longitude), site.altitude, pressure=0.0, temp=12.0, delta_t=site.delta_t.total_seconds(), atmos_refract=0.5667
            ),
            dtype=numpy.float64,
        )
        bearing = numpy.where(azimuth < 180.0, azimuth, azimuth - 360.0)
        return cls(azimuth=_unwrapped(numpy.radians(bearing).reshape(seconds.shape)), elevation=numpy.radians(elevation).reshape(seconds.shape), north=site.north)

    @property
    def rotation(self) -> NDArray[numpy.float64]:
        """Clockwise angle from scene +Y for sky and sun light."""
        return self.azimuth - self.north

    @property
    def vectors(self) -> NDArray[numpy.float64]:
        """Unit vectors toward sun in scene axes, shaped (..., 3), +Z up."""
        return SunPosition.toward(self.rotation, self.elevation)

    @staticmethod
    def toward(rotation: NDArray[numpy.float64], elevation: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Returns unit vectors at clockwise rotation from scene +Y and elevation, shaped (..., 3), +Z up."""
        horizontal = numpy.cos(elevation)
        return numpy.stack((numpy.sin(rotation) * horizontal, numpy.cos(rotation) * horizontal, numpy.sin(elevation)), axis=-1)

    @staticmethod
    def equatorial(longitude: float, seconds: NDArray[numpy.float64], *, delta_t: datetime.timedelta = datetime.timedelta()) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Returns NREL declination and hour angle in the input shape."""
        sidereal, ascension, declination = numpy.asarray(
            spa.solar_position(seconds.ravel(), 0.0, 0.0, 0.0, 0.0, 0.0, delta_t=delta_t.total_seconds(), atmos_refract=0.0, sst=True), dtype=numpy.float64
        )
        hour = spa.local_hour_angle(sidereal, math.degrees(longitude), ascension)
        return numpy.radians(declination).reshape(seconds.shape), numpy.radians(hour).reshape(seconds.shape)

    def apparent(self, *, pressure: float = 1013.25, temperature: float = 12.0, refraction: float = 0.5667) -> Self:
        """Applies atmospheric refraction given millibars, Celsius, and horizon refraction in degrees."""
        degrees = numpy.degrees(self.elevation)
        visible = degrees >= -(0.26667 + refraction)
        correction = spa.atmospheric_refraction_correction(pressure, temperature, numpy.where(visible, degrees, 0.0), atmos_refract=refraction)
        return msgspec.structs.replace(self, elevation=self.elevation + numpy.radians(numpy.where(visible, correction, 0.0)))


class Daylight(msgspec.Struct, frozen=True, kw_only=True):
    """Sunrise and sunset."""

    sunrise: datetime.datetime
    sunset: datetime.datetime


class SolarDay(msgspec.Struct, frozen=True, kw_only=True):
    """Solar noon with daylight or polar case."""

    noon: datetime.datetime
    light: Daylight | Polar

    @classmethod
    def of(cls, site: Site, date: datetime.date) -> Outcome["SolarDay"]:
        """Solves solar noon and horizon crossings on the site clock, `OUTSIDE` fault past its calendar."""
        zone = site.clock
        epoch = datetime.datetime(1970, 1, 1, tzinfo=datetime.UTC)

        def local(seconds: float) -> datetime.datetime:
            return (epoch + datetime.timedelta(seconds=seconds)).astimezone(zone)

        @catch(exception=OverflowError)
        def solved() -> "SolarDay":
            middle = datetime.datetime.combine(date, datetime.time(12), tzinfo=zone).timestamp()
            days = (math.floor(middle / _DAY_SECONDS) + numpy.arange(1, -2, -1, dtype=numpy.float64)) * _DAY_SECONDS
            transit, sunrise, sunset = spa.transit_sunrise_sunset(days, math.degrees(site.latitude), math.degrees(site.longitude), delta_t=site.delta_t.total_seconds(), numthreads=1)
            index = int(numpy.abs(transit - middle).argmin())
            noon = local(float(transit[index]))
            if not math.isnan(sunrise[index]):
                return cls(noon=noon, light=Daylight(sunrise=local(float(sunrise[index])), sunset=local(float(sunset[index]))))
            elevation = SunPosition.at(site, transit[index : index + 1]).elevation.item()
            return cls(noon=noon, light=Polar.DAY if elevation > math.radians(-0.8333) else Polar.NIGHT)

        return solved().map_error(partial(Fault.of, Reason.OUTSIDE, date, member="a day of the calendar"))


class SunPaths(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Hourly analemmas and yearly sky band as scene unit vectors."""

    analemmas: NDArray[numpy.float64]
    sky_band: NDArray[numpy.float64]

    @classmethod
    def of(cls, site: Site, year: int, *, spacing: float = math.radians(1.0)) -> Self:
        """Returns (24, days, 3) mean-time analemmas and (rows, columns, 3) sky band."""
        seconds = (
            datetime.datetime(year, 1, 1, tzinfo=datetime.UTC).timestamp()
            + datetime.timedelta(hours=1).total_seconds() * numpy.arange(24, dtype=numpy.float64)[:, None]
            + _DAY_SECONDS * numpy.arange(365 + calendar.isleap(year), dtype=numpy.float64)
            - site.longitude * _DAY_SECONDS / math.tau
        )
        declination, hour = SunPosition.equatorial(site.longitude, seconds, delta_t=site.delta_t)
        low = max(float(declination.min()), site.latitude - math.pi / 2.0)
        high = min(float(declination.max()), site.latitude + math.pi / 2.0)
        rows = numpy.linspace(low, high, math.ceil((high - low) / spacing) + 1)[:, None]
        half_day = numpy.arccos(numpy.clip(-math.tan(site.latitude) * numpy.tan(rows), -1.0, 1.0))
        phases = numpy.linspace(-1.0, 1.0, max(1, math.ceil(math.tau / spacing)) + 1)
        return cls(analemmas=SunPosition.of(site, declination, hour).vectors, sky_band=SunPosition.of(site, rows, half_day * phases).vectors)

    @property
    def faces(self) -> NDArray[numpy.int64]:
        """Sky band quads as rows of four corner indices."""
        grid = numpy.arange(math.prod(self.sky_band.shape[:2]), dtype=numpy.int64).reshape(self.sky_band.shape[:2])
        return numpy.stack((grid[:-1, :-1], grid[:-1, 1:], grid[1:, 1:], grid[1:, :-1]), axis=-1).reshape(-1, 4)

    @property
    def arcs(self) -> tuple[tuple[NDArray[numpy.float64], bool], ...]:
        """Above-horizon runs of at least two points with a flag for closed loops."""

        def split(loop: NDArray[numpy.float64]) -> tuple[tuple[NDArray[numpy.float64], bool], ...]:
            above = loop[:, 2] >= 0.0
            if above.all():
                return ((loop, True),)
            origin = int(numpy.argmin(above))
            runs = numpy.flatnonzero(numpy.diff(numpy.roll(above, -origin), prepend=False, append=False)).reshape(-1, 2)
            return tuple((loop.take(numpy.arange(origin + start, origin + stop), axis=0, mode="wrap"), False) for start, stop in runs if stop - start > 1)

        return tuple(arc for loop in self.analemmas for arc in split(loop))


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """Moments at a site from a naive local start, by whole days on its clock or by any other time that passes, one moment unless more are asked for. `refraction` shows the sun where the air bends it to."""

    site: Site = Site()
    start: Annotated[datetime.datetime, msgspec.Meta(tz=False)]
    step: datetime.timedelta = datetime.timedelta()
    frames: Count = 1
    refraction: bool = True

    def moments(self) -> Outcome[tuple[datetime.datetime, ...]]:
        """Returns the moments on the site's clock, with a fault past its calendar."""
        zone = self.site.clock
        first = self.start.replace(tzinfo=zone)

        @catch(exception=OverflowError)
        def stepped() -> tuple[datetime.datetime, ...]:
            origin = first.astimezone(datetime.UTC) if self.step % _DAY else first
            return tuple((origin + frame * self.step).astimezone(zone) for frame in range(self.frames))

        return stepped().map_error(partial(Fault.of, Reason.OUTSIDE, f"{first} + {self.frames} x {self.step}", member="moments of the calendar"))

    def positions(self) -> Outcome[SunPosition]:
        """Returns where the sun stands at each moment."""

        def positioned(moments: tuple[datetime.datetime, ...]) -> SunPosition:
            position = SunPosition.at(self.site, numpy.asarray([moment.timestamp() for moment in moments], dtype=numpy.float64))
            return position.apparent() if self.refraction else position

        return self.moments().map(positioned)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _unwrapped(azimuth: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
    return numpy.asarray(numpy.unwrap(numpy.atleast_1d(azimuth), axis=-1), dtype=numpy.float64).reshape(azimuth.shape)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Daylight", "Polar", "Site", "SolarDay", "Study", "SunPaths", "SunPosition"]
