"""The sun and the environment of a scene in panels: their settings, the day in words, and the commands that place, follow and remove them."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
import datetime
from enum import auto
from functools import lru_cache, partial
from itertools import chain
import math
from typing import Annotated, Final
import zoneinfo

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from mathutils import Color
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Label, Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.operators.dialogs import Popup
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.definitions import reconciling
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.enums import DescribedEnum, enum_items
from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.datablocks.rna.writes import write
from rasm.lighting_design.solar import Daylight, Polar, Site, SolarDay, Study, SunPosition
from rasm.lights.clouds import cloud_density, CLOUD_MATERIAL, CLOUD_MESH, CLOUD_OBJECT, CloudLayer, place_cloud_layer
from rasm.lights.emitters import effective_worlds
from rasm.lights.environment import active_slots, Backdrop, BackdropSource, Environment, RaySlot, SKY_FIELDS, SOLAR_ANGLES, SUN_NUMBERS, SUN_SIZE, write_environment
from rasm.lights.sun import clear_solar_keys, editable_world_trees, place_sun, remove_sun, SolarStudy, SUN, SUN_DATA, SUN_OBJECTS, SunFollower, SunPathStyle
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.history import Retention
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

ZONES: Final = tuple(sorted(zoneinfo.available_timezones()))
ENVIRONMENT_WORLD: Final[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="environment", persistence=Persistence.USED)

# --- [TYPES] ----------------------------------------------------------------------------


class Timing(DescribedEnum):
    """Sun placement timing."""

    MOMENT = auto(), "Single sun moment"
    DAY = auto(), "Moments stepped by elapsed minutes"
    SEASON = auto(), "Moments stepped by days at one clock time"


class SunSetup(bpy.types.PropertyGroup):
    """Scene sun setup: observer site, local timing, refraction, SI distance, and path objects."""

    latitude: Annotated[float, bpy.props.FloatProperty(name="Latitude", description="Angle north of equator", subtype="ANGLE", min=-math.pi / 2.0, max=math.pi / 2.0)]
    longitude: Annotated[float, bpy.props.FloatProperty(name="Longitude", description="Angle east of Greenwich", subtype="ANGLE", min=-math.pi, max=math.pi)]
    altitude: Annotated[float, bpy.props.FloatProperty(name="Altitude (m)", description="Observer elevation above sea level")]
    delta_t: Annotated[float, bpy.props.FloatProperty(name="Delta T (s)", description="Terrestrial time minus UT1")]
    north: Annotated[float, bpy.props.FloatProperty(name="North", description="True north clockwise from +Y", subtype="ANGLE", min=-math.pi, max=math.pi)]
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
    timing: Annotated[str, bpy.props.EnumProperty(name="Timing", description="Moment, or study keying one moment per frame", items=enum_items(Timing), default=Timing.MOMENT)]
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


class WorldEnvironment(msgspec.Struct, frozen=True, kw_only=True):
    """World an add-on owns, its settings for each kind of ray, its cloud layers and its commands. A sun placed in the scene follows each edit."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None

    @staticmethod
    def declarations(_addon: Addon) -> Declarations:
        """Returns attachment, ownerships, and operators."""
        return ENVIRONMENT, ENVIRONMENT_WORLD, CLOUD_OBJECT, CLOUD_MESH, CLOUD_MATERIAL, *cloud_density.group.imported_ownership(), cloud_place, environment_place, environment_restore

    @property
    def panel(self) -> Panel:
        """Buttons that place and restore the environment over its settings and those of the world."""
        return Panel(
            key="environment",
            items=(
                Layout.row(Button(environment_place, text="Place Environment"), Button(cloud_place, text="Clouds..."), Button(environment_restore, text="", icon="LOOP_BACK"), align=True),
                *tuple(
                    Property(DataPath(bpy.types.Context, f"scene.world.{prop.identifier}"))
                    for prop in bpy.types.World.bl_rna.properties
                    if prop.identifier.startswith(("sun_", "use_sun_")) or prop.identifier in {"lightgroup", "probe_resolution", "use_eevee_finite_volume"}
                ),
                Form(ENVIRONMENT, host=DataPath(bpy.types.Context, "scene.world.node_tree"), retention=self.retention, controls={slot.name.lower(): backdrop_panel for slot in RaySlot}),
            ),
            default_closed=True,
        )


class SceneSun(msgspec.Struct, frozen=True, kw_only=True):
    """Sun of a scene in an add-on: its settings, commands and paths, and the world that follows it."""

    retention: Callable[[Addon], Outcome[Retention]] | None = None

    @property
    def environment(self) -> WorldEnvironment:
        """World whose skies and images follow the sun."""
        return WorldEnvironment(retention=self.retention)

    def declarations(self, addon: Addon) -> Declarations:
        """Returns attachments, ownerships, explicit operators, and panel without Undo-bypassing msgbus subscriptions."""
        return SUN_SETTINGS, *self.environment.declarations(addon), *SUN_OBJECTS, *SUN_DATA, sun_place, sun_sync, sun_remove, self.panel

    @property
    def panel(self) -> Panel:
        """Buttons that place, sync and remove the scene sun over its day in words and its settings."""
        commands = Layout.row(Button(sun_place, text="Place Sun"), Button(sun_sync, text="Sync"), Button(sun_remove, text="", icon="X"), align=True)
        return Panel(key="sun", items=(commands, Label(solar_caption), Form(SUN_SETTINGS, retention=self.retention)), default_closed=True)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SUN]


def stated_study(setup: SunSetup) -> Outcome[SolarStudy]:
    """Returns the study a setup states, a moment as one frame, with a fault for a site, time zone or date the records refuse."""
    step, frames = {
        Timing.MOMENT: (datetime.timedelta(), 1),
        Timing.DAY: (datetime.timedelta(minutes=setup.minutes), setup.frames),
        Timing.SEASON: (datetime.timedelta(days=setup.days), setup.frames),
    }[Timing(setup.timing)]
    try:
        return Ok(
            SolarStudy(
                site=Site(latitude=setup.latitude, longitude=setup.longitude, north=setup.north, zone=setup.zone, altitude=setup.altitude, delta_t=datetime.timedelta(seconds=setup.delta_t)),
                start=datetime.datetime.combine(datetime.date(setup.year, setup.month, 1) + datetime.timedelta(days=setup.day - 1), datetime.time(setup.hour, setup.minute)),
                step=step,
                frames=frames,
                refraction=setup.refraction,
                irradiance=setup.energy if setup.use_direct else 0.0,
                angle=setup.angle,
                color=(setup.color.r, setup.color.g, setup.color.b),
                distance=setup.distance,
                paths=SunPathStyle(sky_band=setup.sky_band, analemmas=setup.analemmas, bevel=setup.bevel) if setup.use_paths else None,
            )
        )
    except (ValueError, OverflowError) as error:
        return Error(Fault.of(Reason.OUTSIDE, setup, error, member="a site the time zone database holds and a day of the calendar"))


def scene_followers(scene: bpy.types.Scene, addon: Addon) -> Outcome[tuple[SunFollower, ...]]:
    """Finds the skies and images that follow the sun in the worlds of a scene, and clears the keys of nodes that no longer do."""
    editable = editable_world_trees(scene)

    def follower(owned: Mapping[str, bpy.types.Node], slot: RaySlot, backdrop: Backdrop) -> tuple[SunFollower, ...]:
        lights = slot is RaySlot.LIGHTING
        match owned.get(slot.source), backdrop.source:
            case bpy.types.ShaderNodeTexSky() as source, BackdropSource.CLEAR.name:
                numbers = {name: node for name in SUN_NUMBERS if (node := owned.get(item_key(slot.name.lower(), name))) is not None}
                return (SunFollower(node=source, lights=lights and backdrop.sky.sun_disc, measured=backdrop.clear_sky, numbers=numbers),)
            case bpy.types.ShaderNodeTexSky(sky_type=model) as source, str(stated) if model == stated:
                return (SunFollower(node=source, lights=lights),)
            case bpy.types.ShaderNodeTexEnvironment() as source, BackdropSource.HDRI.name:
                return (SunFollower(node=source, heading=backdrop.heading, lights=lights),)
            case _:
                return ()

    def following(tree: bpy.types.NodeTree, environment: Environment) -> tuple[SunFollower, ...]:
        owned = KeyedTree.of(tree, addon.manifest.id).nodes
        return tuple(held for slot, backdrop in active_slots(environment) if backdrop.use_sun for held in follower(owned, slot, backdrop))

    def read(tree: bpy.types.NodeTree) -> Outcome[tuple[SunFollower, ...]]:
        stated: Outcome[tuple[SunFollower, ...]] = (
            ENVIRONMENT.bound(addon).map(lambda attached: following(tree, attached.struct(tree)) if attached.stored(tree) else ()) if _registered(ENVIRONMENT, addon) else Ok(())
        )

        def release(held: tuple[SunFollower, ...]) -> Outcome[tuple[SunFollower, ...]]:
            active = frozenset(node for item in held for node in item.nodes)
            former = (node for node in tree.nodes if node not in active and OwnershipTag.read(addon.manifest.id, node).is_some())
            return clear_solar_keys(former if tree in editable else ()).map(lambda _: held)

        return stated.bind(release)

    return accumulated(read(tree) for world in effective_worlds(scene) for tree in option.of_optional(world.node_tree).to_list()).map(lambda rows: tuple(chain.from_iterable(rows)))


def place_from_settings(scene: bpy.types.Scene, addon: Addon, *, draw_paths: bool = True) -> Outcome[bpy.types.Object]:
    """Places the sun the scene's settings state, with the worlds that follow it."""
    study = SUN_SETTINGS.read(addon, scene).bind(stated_study)
    return combined(study, scene_followers(scene, addon)).bind(lambda stated, held: place_sun(scene, stated, namespace=addon.manifest.id, followers=held, draw_paths=draw_paths))


def synchronize_sun(scene: bpy.types.Scene, addon: Addon) -> Outcome[None]:
    """Moves a placed sun and what follows it after an edit of a world, its paths left as they are drawn."""
    placed = _registered(SUN_SETTINGS, addon) and bool(SUN.blocks(addon.manifest.id, source=scene))
    return place_from_settings(scene, addon, draw_paths=False).map(lambda _: None) if placed else Ok(None)


def refresh_sun(scene: IdReference[bpy.types.Scene], addon: Addon) -> Outcome[Option[str]]:
    """Places the sun again after a change to its settings."""
    return scene.resolve().bind(lambda held: place_from_settings(held, addon)).map(lambda _: Some("Update Sun"))


def _registered(attachment: Attachment, addon: Addon, /) -> bool:
    return addon.identifier(attachment.key) in attachment.owner.bl_rna.properties


def solar_caption(addon: Addon, context: bpy.types.Context) -> tuple[str, ...]:
    """Returns sunrise, solar noon, sunset, day length and the sun's position at the start of the scene's study."""

    def read(setup: SunSetup) -> Outcome[tuple[str, ...]]:
        return stated_study(setup).bind(lambda study: _solar_events(Study(site=study.site, start=study.start, refraction=study.refraction)))

    scene = context_member(context, bpy.types.Scene).to_option()
    return scene.bind(lambda held: addon.log.to_option(SUN_SETTINGS.read(addon, held).bind(read))).default_value(())


@lru_cache
def _solar_events(moment: Study, /) -> Outcome[tuple[str, ...]]:
    def text(day: SolarDay, position: SunPosition) -> tuple[str, ...]:
        sun = f"Azimuth {math.degrees(float(position.azimuth[0])):.2f}°, elevation {math.degrees(float(position.elevation[0])):.2f}°"
        match day.light:
            case Daylight(sunrise=sunrise, sunset=sunset):
                return (f"Sunrise {sunrise:%H:%M}", f"Solar noon {day.noon:%H:%M}", f"Sunset {sunset:%H:%M}", f"Day length {sunset - sunrise}", sun)
            case Polar() as polar:
                return (f"Solar noon {day.noon:%H:%M}", f"Polar {polar.name.lower()}", sun)

    return combined(SolarDay.of(moment.site, moment.start.date()), moment.positions()).map(text)


# --- [ENVIRONMENT]


def refresh_environment(world: IdReference[bpy.types.World], addon: Addon) -> Outcome[Option[str]]:
    """Builds a world from its stored environment again and moves the sun of each scene that shows it, naming no undo step."""

    def rebuilt(held: bpy.types.World) -> Outcome[tuple[None, ...]]:
        return (
            tree_of(held)
            .bind(partial(ENVIRONMENT.read, addon))
            .bind(lambda environment: write_environment(held, environment, addon.manifest.id))
            .bind(lambda _: accumulated(synchronize_sun(scene, addon) for scene in bpy.data.scenes if held in effective_worlds(scene)))
        )

    return world.resolve().bind(rebuilt).map(lambda _: NOTHING)


def backdrop_panel(member: DataPath, /) -> Panel:
    """Draws controls for the ray slot named by the backdrop member."""
    field = member.path
    return Panel(key=item_key("environment", field), title="Reflection" if field == RaySlot.GLOSSY.name.lower() else label(field), items=(_draw_backdrop,), data=member, default_closed=True)


def _draw_backdrop(layout: bpy.types.UILayout, _context: bpy.types.Context, holder: BpyStruct, _addon: Addon, /) -> None:
    if not isinstance(holder, Backdrop):
        return
    source, sky = BackdropSource.__members__.get(holder.source), holder.sky
    hidden = frozenset((
        *((*SOLAR_ANGLES, "sun_direction", "rotation") if holder.use_sun else ("heading",)),
        *(() if holder.use_temperature else ("temperature",)),
        *(() if sky.sun_disc else ("sun_intensity", *(() if holder.use_sun else ("sun_size",)))),
        *(("sun_disc",) if source is BackdropSource.CLEAR and not holder.use_sun else ()),
    ))

    def draw(struct: BpyStruct, members: Iterable[str]) -> None:
        seq.iter(lambda member: layout.prop(struct, member))(member for member in members if member not in hidden)

    draw(holder, ("source", "strength", "tint", "use_temperature", "temperature"))
    if source in {BackdropSource.HDRI, BackdropSource.IMAGE}:
        layout.template_ID(holder, "image", open="image.open")
        if holder.image is None:
            layout.template_filepath(holder, "path")
    draw(holder, ("use_sun",) if source is None else source.value[2])
    draw(sky, SKY_FIELDS.get(holder.source, ()))


# --- [COMMANDS]


@Operator.of()
def sun_place(call: Call) -> Outcome[None]:
    """Places and keys the scene sun with following world nodes."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: place_from_settings(scene, call.addon)).map(lambda _: None)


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
            if any(row.blocks(namespace, source=scene) for row in SUN_OBJECTS)
            else Ok(Cancelled(reason=f"{scene.name} holds no sun"))
        )
    )


@Operator.of()
def environment_place(call: Call) -> Outcome[None]:
    """Shows the owned environment world on the scene, built from its stored settings, in place of the world the scene has."""
    addon, namespace = call.addon, call.addon.manifest.id

    def place(scene: bpy.types.Scene) -> Outcome[None]:
        shown, name = scene.world, f"{scene.name} {label(ENVIRONMENT.key)}"
        with ExitStack() as rollback:

            def new_world() -> Outcome[bpy.types.World]:
                return ENVIRONMENT_WORLD.acquire(namespace, lambda: bpy_call(name, bpy.data.worlds.new, name).bind(emptied), source=shown, scope=rollback)

            def show(world: bpy.types.World) -> Outcome[None]:
                return (
                    tree_of(world)
                    .bind(partial(ENVIRONMENT.read, addon))
                    .bind(lambda environment: write_environment(world, environment, namespace, scope=rollback))
                    .bind(lambda _: write(scene, {"world": world}, scope=rollback))
                    .bind(lambda _: synchronize_sun(scene, addon))
                )

            return commit((Ok(shown) if shown is not None and ENVIRONMENT_WORLD.tag(namespace, shown).is_some() else new_world()).bind(show), rollback)

    return context_member(call.context, bpy.types.Scene).bind(place)


@Operator.of()
def environment_restore(call: Call) -> Outcome[OperatorResult]:
    """Shows the world the owned environment replaced."""
    namespace = call.addon.manifest.id

    def restore(scene: bpy.types.Scene) -> Outcome[OperatorResult]:
        match option.of_optional(scene.world).bind(partial(ENVIRONMENT_WORLD.tag, namespace)):
            case Some(OwnershipTag(source=replaced)):
                return write(scene, {"world": replaced}).bind(lambda _: ENVIRONMENT_WORLD.remove(namespace, unused=True)).bind(lambda _: synchronize_sun(scene, call.addon)).map(lambda _: Finished())
            case _:
                return Ok(Cancelled(reason="Scene shows no owned environment"))

    return context_member(call.context, bpy.types.Scene).bind(restore)


@Operator.of(CloudLayer, invoke=Popup[CloudLayer].dialog())
def cloud_place(call: Call[CloudLayer]) -> Outcome[None]:
    """Adds an editable atmospheric cloud volume to the scene."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: place_cloud_layer(scene, call.properties, call.addon.manifest.id)).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------

SUN_SETTINGS: Final[Attachment[SunSetup]] = Attachment(key="sun", form=SunSetup, owner=bpy.types.Scene, update=reconciling(bpy.types.Scene, refresh_sun))
ENVIRONMENT: Final[Attachment[Environment]] = Attachment(key="environment", form=Environment, owner=bpy.types.NodeTree, update=reconciling(bpy.types.World, refresh_environment))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SUN_SETTINGS", "SceneSun", "WorldEnvironment", "sun_place", "sun_remove"]
