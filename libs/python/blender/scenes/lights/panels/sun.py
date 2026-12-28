"""Settings of a scene's sun, its day in words, and the commands that place, sync and remove it."""

from collections.abc import Callable
import datetime
from enum import Enum
from functools import cached_property, lru_cache, partial
from itertools import chain
import math
from typing import Annotated, Final
import zoneinfo

import bpy
from expression import Error, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Color
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.text import Label
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.forms import reconciling
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member
from rasm.lighting_design.solar import Daylight, Polar, Site, SolarDay, Study, SunPosition
from rasm.lights.emitters import effective_worlds
from rasm.lights.sun import ANALEMMA_CURVE, ANALEMMAS, move_sun, place_sun, remove_sun, SKY_BAND, SKY_BAND_MESH, SolarStudy, SUN, SUN_LIGHT, SunPathStyle
from rasm.lights.worlds.atmosphere import SUN_SIZE
from rasm.lights.worlds.environment import followers, WorldEnvironment
from rasm.lights.worlds.solar import clear_solar_keys, editable_world_trees, SunFollower
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.history import Retention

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


class SceneSun(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Sun of a scene in an add-on: its settings, commands and paths, and the world that follows it."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None

    @cached_property
    def environment(self) -> WorldEnvironment:
        """World controls which synchronize the scene's placed Sun after an edit."""
        return WorldEnvironment(retention=self.retention, synchronize=Some(synchronize_sun))

    def declarations(self, addon: Addon) -> Declarations:
        """Returns attachments, ownerships, explicit operators, and panel without Undo-bypassing msgbus subscriptions."""
        return (SUN_SETTINGS, *self.environment.declarations(addon), SUN, SKY_BAND, ANALEMMAS, SUN_LIGHT, SKY_BAND_MESH, ANALEMMA_CURVE, sun_place, sun_sync, sun_remove, self.panel)

    @property
    def panel(self) -> Panel:
        """Settings of the scene sun under its day, with buttons that place, sync and remove it."""
        return Panel(key="sun", items=(Label(solar_caption), Form(SUN_SETTINGS, retention=self.retention)), header=(Button(sun_place), Button(sun_sync), Button(sun_remove)), default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SETTINGS]


def stated_study(setup: SunSetup) -> Outcome[SolarStudy]:
    """Returns the study a setup states, a moment as one frame, with a fault for a site or time zone the record refuses."""

    @catch(exception=OverflowError)
    def timing() -> Study:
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

    def study(place: Site, held: Study) -> SolarStudy:
        return SolarStudy(
            start=held.start,
            step=held.step,
            frames=held.frames,
            site=place,
            refraction=setup.refraction,
            irradiance=setup.energy if setup.use_direct else 0.0,
            angle=setup.angle,
            color=(setup.color.r, setup.color.g, setup.color.b),
            distance=setup.distance,
            paths=SunPathStyle(sky_band=setup.sky_band, analemmas=setup.analemmas, bevel=setup.bevel) if setup.use_paths else None,
        )

    return combined(site(), timing().map_error(partial(Fault.of, Reason.OUTSIDE, setup, member="Blender's solar study calendar"))).map(study)


def scene_followers(scene: bpy.types.Scene, addon: Addon) -> Outcome[tuple[SunFollower, ...]]:
    """Finds what follows the sun in the worlds of a scene, and clears the keys of nodes that no longer do."""
    editable = editable_world_trees(scene)

    def read(tree: bpy.types.NodeTree) -> Outcome[tuple[SunFollower, ...]]:
        def release(held: tuple[SunFollower, ...]) -> Outcome[tuple[SunFollower, ...]]:
            active = frozenset(item.node for item in held)
            former = (node for node in tree.nodes if node not in active and OwnershipTag.read(addon.manifest.id, node).is_some())
            return clear_solar_keys(former if tree in editable else ()).map(lambda _: held)

        return followers(tree, addon).bind(release)

    return accumulated(read(tree) for world in effective_worlds(scene) for tree in option.of_optional(world.node_tree).to_list()).map(lambda rows: tuple(chain.from_iterable(rows)))


def place_from_settings(scene: bpy.types.Scene, addon: Addon) -> Outcome[bpy.types.Object]:
    """Places the sun the scene's settings state, with the worlds that follow it."""
    study = SUN_SETTINGS.read(addon, scene).bind(stated_study)
    return combined(study, scene_followers(scene, addon)).bind(lambda stated, held: place_sun(scene, stated, namespace=addon.manifest.id, followers=held))


def synchronize_sun(scene: bpy.types.Scene, addon: Addon, /) -> Outcome[None]:
    """Moves a placed sun and what follows it after a World edit."""
    if not SUN.blocks(addon.manifest.id, source=scene):
        return Ok(None)
    study = SUN_SETTINGS.read(addon, scene).bind(stated_study)
    return combined(study, scene_followers(scene, addon)).bind(lambda stated, held: move_sun(scene, stated, namespace=addon.manifest.id, followers=held)).map(lambda _: None)


def refresh_sun(scene: IdReference[bpy.types.Scene], addon: Addon) -> Outcome[Option[str]]:
    """Places the sun again after a change to its settings."""
    return scene.resolve().bind(lambda held: place_from_settings(held, addon)).map(lambda _: Some("Update Sun"))


# --- [CAPTION]


def solar_caption(addon: Addon, context: bpy.types.Context) -> tuple[str, ...]:
    """Returns sunrise, solar noon, sunset, day length and the sun's position at the start of the scene's study."""

    def read(setup: SunSetup) -> Outcome[tuple[str, ...]]:
        return stated_study(setup).bind(lambda study: _solar_events(study.site, study.start, refraction=study.refraction))

    scene = context_member(context, bpy.types.Scene).to_option()
    return scene.bind(lambda held: addon.log.to_option(SUN_SETTINGS.read(addon, held).bind(read))).default_value(())


@lru_cache
def _solar_events(site: Site, start: datetime.datetime, *, refraction: bool) -> Outcome[tuple[str, ...]]:
    def text(day: SolarDay, position: SunPosition) -> tuple[str, ...]:
        sun = f"Azimuth {math.degrees(float(position.azimuth[0])):.2f}°, elevation {math.degrees(float(position.elevation[0])):.2f}°"
        match day.light:
            case Daylight(sunrise=sunrise, sunset=sunset):
                return (f"Sunrise {sunrise:%H:%M}", f"Solar noon {day.noon:%H:%M}", f"Sunset {sunset:%H:%M}", f"Day length {sunset - sunrise}", sun)
            case Polar() as polar:
                return (f"Solar noon {day.noon:%H:%M}", f"Polar {polar.name.lower()}", sun)

    moment = Study(start=start)
    return combined(SolarDay.of(site, start.date()), moment.positions(site, refraction=refraction)).map(text)


# --- [COMMANDS]


@Operator.of()
def sun_place(call: Call) -> Outcome[Finished]:
    """Places and keys the scene sun with following world nodes."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: place_from_settings(scene, call.addon)).map(lambda _: Finished())


@Operator.of()
def sun_sync(call: Call) -> Outcome[OperatorResult]:
    """Synchronizes an existing scene sun and its following world nodes with current scene world and frame start inside Undo."""
    return context_member(call.context, bpy.types.Scene).bind(
        lambda scene: (
            place_from_settings(scene, call.addon).map(lambda _: Finished()) if SUN.blocks(call.addon.manifest.id, source=scene) else Ok(Cancelled(reason=f"{scene.name} holds no placed sun"))
        )
    )


@Operator.of()
def sun_remove(call: Call) -> Outcome[OperatorResult]:
    """Removes the scene sun, its paths, and its keys."""
    namespace = call.addon.manifest.id
    return context_member(call.context, bpy.types.Scene).bind(
        lambda scene: (
            scene_followers(scene, call.addon)
            .bind(lambda held: remove_sun(scene, namespace=namespace, followers=held))
            .map(lambda count: Finished(reports=(("INFO", f"Removed {count} sun objects"),)))
            if any(row.blocks(namespace, source=scene) for row in (SUN, SKY_BAND, ANALEMMAS))
            else Ok(Cancelled(reason=f"{scene.name} holds no sun"))
        )
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

SUN_SETTINGS: Final[Attachment[SunSetup]] = Attachment(key="sun", form=SunSetup, owner=bpy.types.Scene, update=reconciling(bpy.types.Scene, refresh_sun))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SUN_SETTINGS", "SceneSun", "SunSetup", "Timing", "place_from_settings", "sun_place", "sun_remove", "sun_sync"]
