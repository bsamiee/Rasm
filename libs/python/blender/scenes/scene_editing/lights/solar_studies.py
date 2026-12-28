"""Site, date, time zone and sampling for a solar study."""

import datetime
from enum import Enum
from functools import partial
import math
from typing import Annotated, Final
import zoneinfo

import bpy
from expression import Error, Ok
from expression.extra.result import catch
from mathutils import Color

from rasm.datablocks.rna.enums import enum_items
from rasm.lighting.solar import Site, Study
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.scene_editing.worlds.atmosphere import SUN_SIZE

# --- [VALUES] ---------------------------------------------------------------------------

ZONES: Final = tuple(sorted(zoneinfo.available_timezones()))

# --- [TYPES] ----------------------------------------------------------------------------


class Timing(Enum):
    """Sun placement timing, valued by its label and description."""

    MOMENT = ("Moment", "Single sun moment")
    DAY = ("Day", "Moments stepped by elapsed minutes")
    SEASON = ("Season", "Moments stepped by days at one clock time")


class SunSetup(bpy.types.PropertyGroup):
    """Scene sun setup: observer site, local timing, refraction, SI distance, and path objects."""

    latitude: Annotated[float, bpy.props.FloatProperty(name="Latitude", description="Angle north of equator", subtype="ANGLE", min=-math.pi / 2.0, max=math.pi / 2.0)]
    longitude: Annotated[float, bpy.props.FloatProperty(name="Longitude", description="Angle east of Greenwich", subtype="ANGLE", min=-math.pi, max=math.pi)]
    altitude: Annotated[float, bpy.props.FloatProperty(name="Altitude (m)", description="Observer elevation above sea level")]
    delta_t: Annotated[float, bpy.props.FloatProperty(name="Delta T (s)", description="Terrestrial time minus UT1")]
    north: Annotated[float, bpy.props.FloatProperty(name="North", description="True north counterclockwise from +Y", subtype="ANGLE", min=-math.pi, max=math.pi)]
    zone: Annotated[
        str,
        bpy.props.StringProperty(
            name="Time Zone",
            description="IANA time zone of site clock",
            default="UTC",
            search=lambda _setup, _context, text: tuple(zone for zone in ZONES if text.casefold() in zone.casefold()),
            search_options={"SORT"},
        ),
    ]
    timing: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Timing", description="Moment, or study keying one moment per frame", items=enum_items((timing.name, *timing.value) for timing in Timing), default=Timing.MOMENT.name
        ),
    ]
    year: Annotated[int, bpy.props.IntProperty(name="Year", min=datetime.MINYEAR, max=datetime.MAXYEAR, default=2000)]
    month: Annotated[int, bpy.props.IntProperty(name="Month", min=1, max=12, default=1)]
    day: Annotated[int, bpy.props.IntProperty(name="Day", description="Day of month, rolling into next month", min=1, max=31, default=1)]
    hour: Annotated[int, bpy.props.IntProperty(name="Hour", description="Hour on site clock of the moment or first frame", min=0, max=23, default=12)]
    minute: Annotated[int, bpy.props.IntProperty(name="Minute", min=0, max=59)]
    minutes: Annotated[int, bpy.props.IntProperty(name="Minutes", description="Minutes between frames of a day study", min=1, max=1440, default=30)]
    days: Annotated[int, bpy.props.IntProperty(name="Days", description="Days between frames of a season study", min=1, max=366, default=30)]
    frames: Annotated[int, bpy.props.IntProperty(name="Frames", description="Frames a study keys", min=1, default=25)]
    refraction: Annotated[bool, bpy.props.BoolProperty(name="Refraction", description="Apparent elevation", default=True)]
    use_direct: Annotated[bool, bpy.props.BoolProperty(name="Standalone Sun", description="Supply direct light when the following World has no native solar disc", default=True)]
    energy: Annotated[float, bpy.props.FloatProperty(name="Direct Irradiance", description="Standalone Sun irradiance normal to its rays in watts per square meter", min=0.0, default=139.3)]
    angle: Annotated[
        float,
        bpy.props.FloatProperty(
            name="Angular Diameter", description="Standalone Sun angular diameter when no atmospheric sky supplies one", subtype="ANGLE", min=0.0, max=math.pi, default=SUN_SIZE.default
        ),
    ]
    color: Annotated[
        Color, bpy.props.FloatVectorProperty(name="Direct Color", description="Scene-linear color of the standalone Sun", subtype="COLOR", size=3, default=(1.0, 1.0, 1.0), min=0.0, max=1.0)
    ]
    distance: Annotated[float, bpy.props.FloatProperty(name="Distance", description="Sun and path distance from origin", subtype="DISTANCE", min=0.0, soft_max=250.0, default=15.0)]
    use_paths: Annotated[bool, bpy.props.BoolProperty(name="Paths", description="Path objects visible to camera alone")]
    sky_band: Annotated[bool, bpy.props.BoolProperty(name="Sky Band", description="Yearly sky band of sun", default=True)]
    analemmas: Annotated[bool, bpy.props.BoolProperty(name="Analemmas", description="Hourly sun positions over year", default=True)]
    bevel: Annotated[float, bpy.props.FloatProperty(name="Bevel", description="Analemma tube radius", subtype="DISTANCE", min=0.0, soft_min=0.005, soft_max=0.5, default=0.025)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def sited(setup: SunSetup) -> Outcome[tuple[Site, Study]]:
    """Returns the site and timing a setup states, a moment as a one-frame study, `outside` for a site or time zone the record refuses."""

    @catch(exception=OverflowError)
    def study() -> Study:
        start = datetime.datetime.combine(datetime.date(setup.year, setup.month, 1) + datetime.timedelta(days=setup.day - 1), datetime.time(setup.hour, setup.minute))
        step, frames = {
            Timing.MOMENT: (datetime.timedelta(), 1),
            Timing.DAY: (datetime.timedelta(minutes=setup.minutes), setup.frames),
            Timing.SEASON: (datetime.timedelta(days=setup.days), setup.frames),
        }[Timing[setup.timing]]
        return Study(start=start, step=step, frames=frames)

    def site() -> Outcome[Site]:
        try:
            return Ok(Site(latitude=setup.latitude, longitude=setup.longitude, north=setup.north, zone=setup.zone, altitude=setup.altitude, delta_t=datetime.timedelta(seconds=setup.delta_t)))
        except (ValueError, OverflowError) as error:
            return Error(Fault.of(Reason.OUTSIDE, setup, error, member="a site the time zone database holds"))

    return combined(site(), study().map_error(partial(Fault.of, Reason.OUTSIDE, setup, member="Blender's solar study calendar"))).outcome


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SunSetup", "Timing"]
