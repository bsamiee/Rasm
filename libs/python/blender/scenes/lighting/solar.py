"""NREL sun positions, solar days, sun paths, and studies."""

import calendar
import datetime
from enum import auto, Enum
import functools
import math
from typing import Annotated, Final, Self
import zoneinfo

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from pvlib import spa

from rasm.lighting.errors import LightingReason
from rasm.rasters.geometry.units import Bearing, Inclination
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Frozen

# --- [TYPES] ----------------------------------------------------------------------------


class Polar(Enum):
    """Day sun crosses no horizon."""

    DAY = auto()
    NIGHT = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

DAY: Final = datetime.timedelta(days=1)
DAY_SECONDS: Final = DAY.total_seconds()

# --- [MODELS] ---------------------------------------------------------------------------


class Site(msgspec.Struct, frozen=True, kw_only=True):
    """Place on Earth with clock time zone."""

    latitude: Inclination = 0.0
    longitude: Bearing = 0.0
    north: Bearing = 0.0
    zone: str = "UTC"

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


class SunPosition(Frozen, frozen=True, kw_only=True, eq=False):
    """True azimuth and geometric elevation in radians."""

    # --- [STATE]

    azimuth: NDArray[numpy.float64]
    elevation: NDArray[numpy.float64]
    north: float

    # --- [COORDINATES]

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
    def equatorial(longitude: float, seconds: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Returns NREL declination and hour angle in the input shape."""
        positions = spa.solar_position(seconds.ravel(), 0.0, 0.0, 0.0, 0.0, 0.0, delta_t=0.0, atmos_refract=0.0, sst=True)
        sidereal, ascension, declination = numpy.asarray(positions, dtype=numpy.float64)
        hour = spa.local_hour_angle(sidereal, math.degrees(longitude), ascension)
        declination_rad, hour_rad = numpy.radians((declination, hour)).reshape(2, *seconds.shape)
        return numpy.asarray(declination_rad), numpy.asarray(hour_rad)

    @classmethod
    def of(cls, site: Site, declination: NDArray[numpy.float64], hour: NDArray[numpy.float64]) -> Self:
        """Returns pole-safe positions, azimuth unwrapped along time axis."""
        east, north, up = _horizontal(site.latitude, declination, hour)
        azimuth = numpy.arctan2(east, north)
        return cls(azimuth=numpy.unwrap(numpy.atleast_1d(azimuth), axis=-1).reshape(azimuth.shape), elevation=numpy.arctan2(up, numpy.hypot(east, north)), north=site.north)

    @classmethod
    def at(cls, site: Site, seconds: NDArray[numpy.float64]) -> Self:
        """Returns positions shaped as POSIX seconds, time on last axis."""
        return cls.of(site, *cls.equatorial(site.longitude, seconds))

    # --- [REFRACTION]

    def apparent(self) -> Self:
        """Adds NREL standard-atmosphere refraction above the apparent horizon."""
        degrees = numpy.degrees(self.elevation)
        correction = spa.atmospheric_refraction_correction(1013.25, 12.0, numpy.fmax(degrees, -1.0), atmos_refract=0.5667)
        return msgspec.structs.replace(self, elevation=self.elevation + numpy.radians(correction))


class Daylight(msgspec.Struct, frozen=True, kw_only=True):
    """Sunrise and sunset."""

    sunrise: datetime.datetime
    sunset: datetime.datetime


class SolarDay(msgspec.Struct, frozen=True, kw_only=True):
    """Solar noon with daylight or polar case."""

    noon: datetime.datetime
    light: Daylight | Polar

    @classmethod
    def of(cls, site: Site, date: datetime.date) -> Outcome[Self]:
        """Solves solar noon and horizon crossings, `FAILED` fault on overflow."""
        zone = site.clock
        epoch = datetime.datetime(1970, 1, 1, tzinfo=datetime.UTC)

        def local(seconds: float) -> datetime.datetime:
            return (epoch + datetime.timedelta(seconds=seconds)).astimezone(zone)

        @catch(exception=OverflowError)
        def solved(constructor: type[Self]) -> Self:
            middle = datetime.datetime.combine(date, datetime.time(12), tzinfo=zone).timestamp()
            days = (math.floor(middle / DAY_SECONDS) + numpy.arange(1, -2, -1, dtype=numpy.float64)) * DAY_SECONDS
            transit, sunrise, sunset = spa.transit_sunrise_sunset(days, math.degrees(site.latitude), math.degrees(site.longitude), delta_t=0.0, numthreads=1)
            index = int(numpy.abs(transit - middle).argmin())
            noon = local(float(transit[index]))
            if not math.isnan(sunrise[index]):
                return constructor(noon=noon, light=Daylight(sunrise=local(float(sunrise[index])), sunset=local(float(sunset[index]))))
            elevation = SunPosition.at(site, transit[index : index + 1]).elevation.item()
            return constructor(noon=noon, light=Polar.DAY if elevation > math.radians(-0.8333) else Polar.NIGHT)

        return solved(cls).map_error(functools.partial(Fault.of, Reason.FAILED, date))


class SunPaths(Frozen, frozen=True, kw_only=True, eq=False):
    """Hourly analemmas and yearly sky band as scene unit vectors."""

    analemmas: NDArray[numpy.float64]
    sky_band: NDArray[numpy.float64]

    @property
    def faces(self) -> NDArray[numpy.int64]:
        """Sky band quads as rows of four corner indices."""
        grid = numpy.arange(math.prod(self.sky_band.shape[:2]), dtype=numpy.int64).reshape(self.sky_band.shape[:2])
        return numpy.stack((grid[:-1, :-1], grid[:-1, 1:], grid[1:, 1:], grid[1:, :-1]), axis=-1).reshape(-1, 4)

    @classmethod
    def of(cls, site: Site, year: int, *, spacing: float = math.radians(1.0)) -> Self:
        """Returns (24, days, 3) mean-time analemmas and (rows, columns, 3) sky band."""
        seconds = (
            datetime.datetime(year, 1, 1, tzinfo=datetime.UTC).timestamp()
            + datetime.timedelta(hours=1).total_seconds() * numpy.arange(24, dtype=numpy.float64)[:, None]
            + DAY_SECONDS * numpy.arange(365 + calendar.isleap(year), dtype=numpy.float64)
            - site.longitude * DAY_SECONDS / math.tau
        )
        declination, hour = SunPosition.equatorial(site.longitude, seconds)
        low = max(float(declination.min()), site.latitude - math.pi / 2.0)
        high = min(float(declination.max()), site.latitude + math.pi / 2.0)
        rows = numpy.linspace(low, high, math.ceil((high - low) / spacing) + 1)[:, None]
        half_day = numpy.arccos(numpy.clip(-math.tan(site.latitude) * numpy.tan(rows), -1.0, 1.0))
        phases = numpy.linspace(-1.0, 1.0, max(1, math.ceil(math.tau / spacing)) + 1)
        cosine, sine = math.cos(site.north), math.sin(site.north)
        heading = numpy.array(((cosine, sine, 0.0), (-sine, cosine, 0.0), (0.0, 0.0, 1.0)))
        analemmas, sky_band = (numpy.stack(_horizontal(site.latitude, delta, angle), axis=-1) @ heading for delta, angle in ((declination, hour), (rows, half_day * phases)))
        return cls(analemmas=analemmas, sky_band=sky_band)

    @property
    def arcs(self) -> tuple[tuple[NDArray[numpy.float64], bool], ...]:
        """Above-horizon runs of each analemma with their cyclic flag, a loop never setting whole and cyclic, else its open pieces of more than one point."""

        def split(loop: NDArray[numpy.float64]) -> tuple[tuple[NDArray[numpy.float64], bool], ...]:
            above = loop[:, 2] >= 0.0
            if above.all():
                return ((loop, True),)
            origin = int(numpy.argmin(above))
            runs = numpy.flatnonzero(numpy.diff(numpy.roll(above, -origin), prepend=False, append=False)).reshape(-1, 2)
            return tuple((loop.take(numpy.arange(origin + start, origin + stop), axis=0, mode="wrap"), False) for start, stop in runs if stop - start > 1)

        return tuple(arc for loop in self.analemmas for arc in split(loop))


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """Whole-day clock steps and other elapsed steps from a naive local start."""

    start: Annotated[datetime.datetime, msgspec.Meta(tz=False)]
    step: datetime.timedelta
    frames: Count

    def moments(self, zone: zoneinfo.ZoneInfo) -> Outcome[tuple[datetime.datetime, ...]]:
        """Returns study moments on the zone clock, `FAILED` fault on overflow."""
        first = self.start.replace(tzinfo=zone)

        @catch(exception=OverflowError)
        def stepped() -> tuple[datetime.datetime, ...]:
            origin = first.astimezone(datetime.UTC) if self.step % DAY else first
            return tuple((origin + frame * self.step).astimezone(zone) for frame in range(self.frames))

        return stepped().map_error(functools.partial(Fault.of, LightingReason.OVERFLOW, f"{first} + {self.frames} x {self.step}", member="datetime range"))

    def positions(self, site: Site, /, *, refraction: bool) -> Outcome[SunPosition]:
        """Returns the sun position at each study moment on the site clock, apparent with `refraction`, or `FAILED` fault."""

        def positioned(moments: tuple[datetime.datetime, ...]) -> SunPosition:
            seconds = numpy.fromiter(map(datetime.datetime.timestamp, moments), dtype=numpy.float64, count=len(moments))
            position = SunPosition.at(site, seconds)
            return position.apparent() if refraction else position

        return self.moments(site.clock).map(positioned)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _horizontal(latitude: float, declination: NDArray[numpy.float64], hour: NDArray[numpy.float64], /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
    sine, cosine = numpy.sin(declination), numpy.cos(declination)
    latitude_sine, latitude_cosine = math.sin(latitude), math.cos(latitude)
    meridian = cosine * numpy.cos(hour)
    return -cosine * numpy.sin(hour), latitude_cosine * sine - latitude_sine * meridian, latitude_sine * sine + latitude_cosine * meridian


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Daylight", "Polar", "Site", "SolarDay", "Study", "SunPaths", "SunPosition"]
