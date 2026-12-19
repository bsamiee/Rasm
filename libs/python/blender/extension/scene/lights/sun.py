"""Keyed site sun light, undo-safe property updates, following world nodes, and SI sun paths."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
import datetime
from enum import Enum
from functools import cache, cached_property, lru_cache, partial
import math
from types import MappingProxyType
from typing import Annotated, ClassVar, Final
import zoneinfo

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason
from rasm.records.fields import Retention
from rasm.rendering.lighting.solar import Daylight, Polar, Site, SolarDay, Study, SunPaths, SunPosition

from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...data.ids.ownership import Mark, Ownership, released, retained, Saved
from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna import animation
from ...data.rna.animation import Animation, Keys
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.enums import choices
from ...data.rna.paths import id_path, Native, RnaPath, root_in, rooted
from ...data.rna.properties import reconciling
from ...data.rna.snapshots import Snapshot
from ...settings.attachments import Attached, Attachment
from ...ui.layout.rows import ConditionalRow, OperatorButton, RowDraw
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ..objects import owned_object, shaped, VERTEX
from ..worlds import angular_sky, effective_worlds, followers, following_atmosphere, Sky, SUN_SIZE, WorldEnvironment
from .groups import Lobe

# --- [TYPES] ----------------------------------------------------------------------------


class Timing(Enum):
    """Sun placement timing, valued by its label and description."""

    MOMENT = ("Moment", "Single sun moment")
    DAY = ("Day", "Moments stepped by elapsed minutes")
    SEASON = ("Season", "Moments stepped by days at one clock time")


# --- [CONSTANTS] ------------------------------------------------------------------------

SPLINE_POINT: Final = Descriptor.of(bpy.types.SplinePoint, ("co",), bpy.types.FloatProperty).prop
CAMERA_ALONE: Final[Mapping[RnaPath, Value]] = MappingProxyType(dict[RnaPath, Value]({(name,): False for name in (*(lobe.value for lobe in Lobe), "visible_shadow")}))
ZONES: Final = tuple(sorted(zoneinfo.available_timezones()))

# --- [MODELS] ---------------------------------------------------------------------------


class SunSetup(bpy.types.PropertyGroup):
    """Scene sun setup: observer site, local timing, refraction, SI distance, and path objects."""

    latitude: Annotated[float, bpy.props.FloatProperty(name="Latitude", description="Angle north of equator", subtype="ANGLE", min=-math.pi / 2.0, max=math.pi / 2.0)]
    longitude: Annotated[float, bpy.props.FloatProperty(name="Longitude", description="Angle east of Greenwich", subtype="ANGLE", min=-math.pi, max=math.pi)]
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
        bpy.props.EnumProperty(name="Timing", description="Moment, or study keying one moment per frame", items=choices((timing.name, *timing.value) for timing in Timing), default=Timing.MOMENT.name),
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


class SolarCaption(ConditionalRow, frozen=True, kw_only=True):
    """Row of sunrise, solar noon, sunset, day length, and sun position at start."""

    @staticmethod
    @lru_cache
    def lines(site: Site, start: datetime.datetime, *, refraction: bool) -> Outcome[tuple[str, ...]]:
        """Returns the first moment's position and its day events, reused across redraws."""

        def text(day: SolarDay, position: SunPosition) -> tuple[str, ...]:
            sun = f"Azimuth {math.degrees(float(position.azimuth[0])):.2f}°, elevation {math.degrees(float(position.elevation[0])):.2f}°"
            match day.light:
                case Daylight(sunrise=sunrise, sunset=sunset):
                    return (f"Sunrise {sunrise:%H:%M}", f"Solar noon {day.noon:%H:%M}", f"Sunset {sunset:%H:%M}", f"Day length {sunset - sunrise}", sun)
                case Polar() as polar:
                    return (f"Solar noon {day.noon:%H:%M}", f"Polar {polar.name.lower()}", sun)

        moment = Study(start=start, frames=1, step=datetime.timedelta(0))
        return combined(text, SolarDay.of(site, start.date()), moment.positions(site, refraction=refraction))

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Binds the scene's solar caption to its registered attachment."""

        def shown(attached: Attached[SunSetup], layout: bpy.types.UILayout, _holder: Native, context: bpy.types.Context) -> None:
            def lines(scene: bpy.types.Scene) -> Outcome[tuple[str, ...]]:
                setup = attached.struct(scene)
                return sited(setup).bind(lambda held: self.lines(held[0], held[1].start, refraction=setup.refraction))

            seq.iter(lambda text: layout.label(text=text))(root_in(bpy.types.Scene, context).bind(identity.telemetry.reported(lines)).default_value(()))

        return SceneSun.attachment.bound(identity).map(lambda attached: self.conditioned(partial(shown, attached)))


class SceneSun(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Sun setup attachment with Undo-safe property `update=` reconciliation and explicit sun operators (zero `bpy.msgbus` scene mutations)."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @staticmethod
    def resited(scene: Handle[bpy.types.Scene], identity: Identity) -> Outcome[Option[str]]:
        """Places scene sun from stored setup through an Undo-tracked step.

        Args:
            scene: Handle of scene storing setup.
            identity: Identity binding attachment and marking owned objects.

        Returns:
            Undo step title `"Update Sun"`, or `absent` and `sun_placed` faults.
        """
        return scene.resolve().bind(lambda held: sun_placed(held, identity)).map(lambda _: Some("Update Sun"))

    attachment: ClassVar[Attachment[SunSetup]] = Attachment(key="sun", form=SunSetup, owner=bpy.types.Scene, changed=Some(partial(reconciling, bpy.types.Scene, resited)))
    sun: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun", saved=Saved.USED)
    sky_band: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun_sky_band", saved=Saved.USED)
    analemmas: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun_analemmas", saved=Saved.USED)
    light: ClassVar[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="sun", saved=Saved.USED)
    mesh: ClassVar[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="sun_sky_band", saved=Saved.USED)
    curve: ClassVar[Ownership[bpy.types.Curve]] = Ownership(kind=bpy.types.Curve, key="sun_analemmas", saved=Saved.USED)

    @cached_property
    def environment(self) -> WorldEnvironment:
        """World controls which synchronize the scene's placed Sun after an edit."""
        return WorldEnvironment(retention=self.retention, synchronize=Some(synchronize_sun))

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns attachments, ownerships, explicit operators, and section without Undo-bypassing msgbus subscriptions."""
        return (
            SceneSun.attachment,
            *self.environment.acquisitions(identity),
            SceneSun.sun,
            SceneSun.sky_band,
            SceneSun.analemmas,
            SceneSun.light,
            SceneSun.mesh,
            SceneSun.curve,
            sun_place,
            sun_sync,
            sun_remove,
            self.section(),
        )

    def section(self) -> Section:
        """Returns scene sun setup with solar caption and explicit place, sync, and remove buttons."""
        return Section(
            key="sun",
            rows=(SolarCaption(),),
            header=(OperatorButton(target=sun_place), OperatorButton(target=sun_sync), OperatorButton(target=sun_remove)),
            store=Some(Store(attachment=SceneSun.attachment, retention=self.retention)),
        )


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

    site = catch(Site, exception=ValueError)(latitude=setup.latitude, longitude=setup.longitude, north=setup.north, zone=setup.zone)
    return paired(
        site.map_error(partial(Fault.of, Reason.OUTSIDE, setup, member="a site the time zone database holds")),
        study().map_error(partial(Fault.of, Reason.OUTSIDE, setup, member="Blender's solar study calendar")),
    )


def sun_placed(scene: bpy.types.Scene, identity: Identity, *, paths: bool = True) -> Outcome[bpy.types.Object]:
    """Places and keys scene sun with following world nodes, study frame range, and paths.

    Args:
        scene: Scene storing setup.
        identity: Identity binding attachment and marking owned objects.
        paths: Rebuild the optional annual path geometry.

    Returns:
        Sun object, calendar faults before any write, or write faults.
    """
    name = f"{scene.name} Sun"

    def keyed(setup: SunSetup, timing: Study, position: SunPosition, pair: tuple[bpy.types.Object, bpy.types.Light]) -> Outcome[bpy.types.Object]:
        sun, light = pair
        frames = range(scene.frame_start, scene.frame_start + timing.frames)

        def applied(rows: tuple[Option[Sky], ...], following: tuple[tuple[tuple[bpy.types.NodeTree, RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...], ...]) -> Outcome[bpy.types.Object]:
            skies = tuple(sky for result in rows for sky in result.to_list())
            native = any(sky.sun_disc for sky in skies)
            diameter = next((sky.sun_size for sky in skies), setup.angle)
            radius = diameter * 0.5
            above = numpy.clip(position.elevation / max(radius, numpy.finfo(numpy.float64).eps), -1.0, 1.0)
            visible = (numpy.arccos(-above) + above * numpy.sqrt(1.0 - above**2)) / math.pi
            energy = setup.energy * visible * (setup.use_direct and not native)
            values = (
                *((sun, ("location", axis), values) for axis, values in enumerate((position.vectors * setup.distance).T)),
                (sun, ("rotation_euler", 0), position.elevation - math.pi / 2.0),
                (sun, ("rotation_euler", 1), numpy.zeros_like(position.elevation)),
                (sun, ("rotation_euler", 2), -position.rotation),
                (light, ("energy",), energy),
                *((tree, path, sampled(position)) for group in following for tree, path, sampled in group),
            )
            index = min(max(scene.frame_current - scene.frame_start, 0), timing.frames - 1)
            return (
                written(sun, ("rotation_mode",), "XYZ")
                .bind(lambda _: Snapshot.of(bpy.types.SunLight, {("angle",): diameter, ("color",): setup.color[:]}).apply(light).outcome)
                .bind(lambda _: animation.keyed((owner, Animation(path=path, source=Keys(points=tuple(zip(frames, samples.tolist(), strict=True))))) for owner, path, samples in values))
                .bind(lambda _: accumulated(written(owner, path, float(samples[index])) for owner, path, samples in values))
                .bind(lambda _: written(scene, ("frame_end",), frames[-1]) if timing.step else Ok(NOTHING))
                .map(lambda _: sun)
            )

        return paired(accumulated(following_atmosphere(world, identity) for world in effective_worlds(scene)), accumulated(_following(identity, tree) for tree in _world_trees(scene))).bind(
            lambda resolved: applied(*resolved)
        )

    def placed(setup: SunSetup) -> Outcome[bpy.types.Object]:
        def deploy(site: Site, timing: Study, position: SunPosition) -> Outcome[bpy.types.Object]:
            return (
                owned_object((SceneSun.sun, SceneSun.light), name, partial(bpy.data.lights.new, name, "SUN"), scene.collection, identity, of=Some(scene), scope=Some(rollback))
                .bind(partial(keyed, setup, timing, position))
                .bind(lambda sun: _place_paths(scene, setup, site, timing.start.year, identity, rollback).map(lambda _: sun) if paths else Ok(sun))
            )

        return sited(setup).bind(lambda pair: pair[1].positions(pair[0], refraction=setup.refraction).bind(partial(deploy, *pair)))

    with ExitStack() as rollback:
        return retained(SceneSun.attachment.read(identity, scene).bind(placed), rollback)


def synchronize_sun(scene: bpy.types.Scene, identity: Identity, /) -> Outcome[None]:
    """Updates an existing Sun and its environment bindings after a World edit."""
    return option.of_optional(next(iter(SceneSun.sun.serving(identity, scene)), None)).map(lambda _: sun_placed(scene, identity, paths=False).map(lambda _: None)).default_value(Ok(None))


def _place_paths(scene: bpy.types.Scene, setup: SunSetup, site: Site, year: int, identity: Identity, rollback: ExitStack, /) -> Outcome[int]:
    traced = cache(partial(SunPaths.of, site, year))
    camera = Snapshot.of(bpy.types.Object, CAMERA_ALONE)
    band, loops = setup.use_paths and setup.sky_band, setup.use_paths and setup.analemmas
    sky_band, analemmas = f"{scene.name} Sun Sky Band", f"{scene.name} Sun Analemmas"

    def built[D: bpy.types.ID](rows: tuple[Ownership[bpy.types.Object], Ownership[D]], name: str, data: Callable[[], D], filled: Callable[[D], Outcome[None]]) -> Outcome[None]:
        return owned_object(rows, name, data, scene.collection, identity, of=Some(scene), scope=Some(rollback)).bind(lambda pair: filled(pair[1]).bind(lambda _: camera.apply(pair[0]).outcome))

    def band_mesh(mesh: bpy.types.Mesh) -> Outcome[None]:
        paths = traced()
        return Descriptor.quantized(VERTEX, paths.sky_band.reshape(-1, 3) * setup.distance).bind(lambda points: shaped(mesh, points, paths.faces))

    def loop_curve(curve: bpy.types.Curve) -> Outcome[None]:
        return accumulated(
            Descriptor.quantized(SPLINE_POINT, numpy.column_stack((run * setup.distance, numpy.ones(len(run))))).map(lambda points: (points, cyclic)) for run, cyclic in traced().arcs
        ).bind(partial(_spline_points, curve, setup.bevel))

    return paired(
        built((SceneSun.sky_band, SceneSun.mesh), sky_band, partial(bpy.data.meshes.new, sky_band), band_mesh) if band else Ok(None),
        built((SceneSun.analemmas, SceneSun.curve), analemmas, partial(bpy.data.curves.new, analemmas, "CURVE"), loop_curve) if loops else Ok(None),
    ).bind(lambda _: removed_sun_blocks(tuple(item for row, shown in ((SceneSun.sky_band, band), (SceneSun.analemmas, loops)) if not shown for item in row.serving(identity, scene)), identity))


def _spline_points(curve: bpy.types.Curve, bevel: float, loops: tuple[tuple[NDArray[numpy.float32], bool], ...], /) -> Outcome[None]:
    splines = curve.splines
    current = tuple(splines)
    reusable = len(current) == len(loops) and all(spline.type == "POLY" and len(spline.points) == len(points) for spline, (points, _) in zip(current, loops, strict=True))
    scratch = numpy.empty(max((points.size for points, _ in loops), default=0), numpy.float32) if reusable else None
    coordinate = SPLINE_POINT.identifier

    def reconciled(indexed: tuple[int, tuple[NDArray[numpy.float32], bool]]) -> None:
        index, (points, cyclic) = indexed
        values = points.ravel()
        if scratch is None:
            spline = splines.new("POLY")
            spline.points.add(len(points) - 1)
            live = None
        else:
            spline = current[index]
            live = scratch[: values.size]
            spline.points.foreach_get(coordinate, live)
        if live is None or not numpy.array_equal(live.view(numpy.uint32), values.view(numpy.uint32)):
            spline.points.foreach_set(coordinate, values)
        if spline.use_cyclic_u != cyclic:
            spline.use_cyclic_u = cyclic

    if not reusable:
        splines.clear()
    seq.iter(reconciled)(enumerate(loops))
    return Snapshot.of(bpy.types.Curve, {("dimensions",): "3D", ("bevel_depth",): bevel}).apply(curve).outcome


def _following(identity: Identity, tree: bpy.types.NodeTree, /) -> Outcome[tuple[tuple[bpy.types.NodeTree, RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...]]:
    def selected(
        nodes: tuple[tuple[bpy.types.ShaderNodeTexSky | bpy.types.ShaderNodeTexEnvironment, float], ...],
    ) -> Outcome[tuple[tuple[bpy.types.NodeTree, RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...]]:
        active = frozenset(node for node, _ in nodes)
        stale = (node for node in tree.nodes if node not in active and Mark.read(identity, node).is_some())
        return cleared(tree, stale).map(lambda _: tuple((tree, path, value) for node, heading in nodes for path, value in channels(node, heading)))

    return followers(tree, identity).bind(selected)


def _world_trees(scene: bpy.types.Scene) -> tuple[bpy.types.NodeTree, ...]:
    shared = frozenset(world for other in bpy.data.scenes if other != scene for world in effective_worlds(other))
    return tuple(tree for world in effective_worlds(scene) if world.library is None and world not in shared for tree in option.of_optional(world.node_tree).to_list())


def cleared(tree: bpy.types.NodeTree, nodes: Iterable[bpy.types.Node], /) -> Outcome[None]:
    """Clears the solar animation channels of the selected world nodes."""
    return animation.clear_keys(tree, (path for node in nodes for path, _ in channels(node, 0.0, all_models=True)))


def channels(node: bpy.types.Node, heading: float, *, all_models: bool = False) -> tuple[tuple[RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...]:
    """Returns paths relative to the node tree and their solar values, including the image heading."""
    match node, id_path(node).to_optional():
        case bpy.types.ShaderNodeTexSky(), tuple(path):

            def component(position: SunPosition, *, axis: int) -> NDArray[numpy.float64]:
                return position.vectors[:, axis]

            angles: tuple[tuple[RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = (
                ((*path, "sun_elevation"), lambda position: position.elevation),
                ((*path, "sun_rotation"), lambda position: -position.rotation),
            )
            directions: tuple[tuple[RnaPath, Callable[[SunPosition], NDArray[numpy.float64]]], ...] = tuple(((*path, "sun_direction", axis), partial(component, axis=axis)) for axis in range(3))
            return (*angles, *directions) if all_models else (angles if angular_sky(node.sky_type) else directions)
        case bpy.types.ShaderNodeTexEnvironment(), tuple(path):
            return (((*path, "texture_mapping", "rotation", 2), lambda position: position.rotation - heading),)
        case _:
            return ()


def removed_sun_blocks(blocks: tuple[bpy.types.Object, ...], identity: Identity) -> Outcome[int]:
    """Removes sun objects and unused sun data, returning removed count."""
    return released(blocks).bind(lambda count: accumulated(row.removed(identity) for row in (SceneSun.light, SceneSun.mesh, SceneSun.curve)).map(lambda counts: count + sum(counts)))


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Empty)
def sun_place(call: Call[Empty]) -> Outcome[Done]:
    """Places and keys the scene sun with following world nodes."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: sun_placed(scene, call.identity)).map(lambda _: Done())


@Operator.of(Empty)
def sun_sync(call: Call[Empty]) -> Outcome[Answer]:
    """Synchronizes an existing scene sun and its following world nodes with current scene world and frame start inside Undo."""
    return rooted(bpy.types.Scene, call.context).bind(
        lambda scene: sun_placed(scene, call.identity).map(lambda _: Done()) if SceneSun.sun.serving(call.identity, scene) else Ok(Unchanged(reason=f"{scene.name} holds no placed sun"))
    )


@Operator.of(Empty)
def sun_remove(call: Call[Empty]) -> Outcome[Answer]:
    """Removes the scene sun, its paths, and its keys."""
    return rooted(bpy.types.Scene, call.context).bind(
        lambda scene: (
            accumulated(followers(tree, call.identity).bind(lambda nodes: cleared(tree, (node for node, _ in nodes))) for tree in _world_trees(scene))
            .bind(lambda _: removed_sun_blocks(blocks, call.identity))
            .map(lambda count: Done(notes=(("INFO", f"Removed {count} sun objects"),)))
            if (blocks := tuple(item for row in (SceneSun.sun, SceneSun.sky_band, SceneSun.analemmas) for item in row.serving(call.identity, scene)))
            else Ok(Unchanged(reason=f"{scene.name} holds no sun"))
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SceneSun", "SunSetup", "sun_place", "sun_remove", "sun_sync"]
