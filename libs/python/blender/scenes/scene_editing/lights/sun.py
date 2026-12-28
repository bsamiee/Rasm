"""Sun placement, animation and path geometry."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
import datetime
from functools import cache, cached_property, lru_cache, partial
import math
from types import MappingProxyType
from typing import ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.forms import reconciling
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.animation import curves
from rasm.datablocks.animation.curves import Animation, Keyframes
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import storable_floats
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import context_member, RnaOwner
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.rows import ConditionalRow, RowDraw
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.lighting.solar import Daylight, Polar, Site, SolarDay, Study, SunPaths, SunPosition
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.history import Retention
from rasm.records.transactions import commit
from rasm.scene_editing.lights.groups import Lobe
from rasm.scene_editing.lights.solar_studies import sited, SunSetup
from rasm.scene_editing.objects.creation import owned_object
from rasm.scene_editing.objects.geometry import shaped, VERTEX
from rasm.scene_editing.worlds.atmosphere import Sky
from rasm.scene_editing.worlds.environment import effective_worlds, followers, following_atmosphere, WorldEnvironment
from rasm.scene_editing.worlds.solar import clear_solar_keys, editable_world_trees, solar_channels

# --- [VALUES] ---------------------------------------------------------------------------

SPLINE_POINT: Final = Descriptor.of(bpy.types.SplinePoint, ("co",), bpy.types.FloatProperty).prop
CAMERA_ALONE: Final[Mapping[RnaPath, Value]] = MappingProxyType(dict[RnaPath, Value]({(name,): False for name in (*(lobe.value for lobe in Lobe), "visible_shadow")}))

# --- [TYPES] ----------------------------------------------------------------------------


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
        return combined(SolarDay.of(site, start.date()), moment.positions(site, refraction=refraction)).map(text)

    def drawn(self, identity: Identity) -> Outcome[RowDraw]:
        """Binds the scene's solar caption to its registered attachment."""

        def shown(attached: Attached[SunSetup], layout: bpy.types.UILayout, _holder: RnaOwner, context: bpy.types.Context) -> None:
            def lines(scene: bpy.types.Scene) -> Outcome[tuple[str, ...]]:
                setup = attached.struct(scene)
                return sited(setup).bind(lambda held: self.lines(held[0], held[1].start, refraction=setup.refraction))

            seq.iter(lambda text: layout.label(text=text))(context_member(context, bpy.types.Scene).to_option().bind(identity.telemetry.reported(lines)).default_value(()))

        return SceneSun.attachment.bound(identity).map(lambda attached: self.conditioned(partial(shown, attached)))


class SceneSun(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Register a scene's solar study, sun, path geometry and environment controls."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @staticmethod
    def resited(scene: IdReference[bpy.types.Scene], identity: Identity) -> Outcome[Option[str]]:
        """Update the sun after a change to its site or study period."""
        return scene.resolve().bind(lambda held: sun_placed(held, identity)).map(lambda _: Some("Update Sun"))

    attachment: ClassVar[Attachment[SunSetup]] = Attachment(key="sun", form=SunSetup, owner=bpy.types.Scene, changed=Some(partial(reconciling, bpy.types.Scene, resited)))
    sun: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun", persistence=Persistence.USED)
    sky_band: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun_sky_band", persistence=Persistence.USED)
    analemmas: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="sun_analemmas", persistence=Persistence.USED)
    light: ClassVar[Ownership[bpy.types.Light]] = Ownership(kind=bpy.types.Light, key="sun", persistence=Persistence.USED)
    mesh: ClassVar[Ownership[bpy.types.Mesh]] = Ownership(kind=bpy.types.Mesh, key="sun_sky_band", persistence=Persistence.USED)
    curve: ClassVar[Ownership[bpy.types.Curve]] = Ownership(kind=bpy.types.Curve, key="sun_analemmas", persistence=Persistence.USED)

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

# --- [PLACEMENT]


def sun_placed(scene: bpy.types.Scene, identity: Identity, *, paths: bool = True) -> Outcome[bpy.types.Object]:
    """Animate the scene sun and any linked environment nodes over the study period."""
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
                .bind(lambda _: curves.animate((owner, Animation(path=path, source=Keyframes(points=tuple(zip(frames, samples.tolist(), strict=True))))) for owner, path, samples in values))
                .bind(lambda _: accumulated(written(owner, path, float(samples[index])) for owner, path, samples in values))
                .bind(lambda _: written(scene, ("frame_end",), frames[-1]) if timing.step else Ok(NOTHING))
                .map(lambda _: sun)
            )

        return combined(
            accumulated(following_atmosphere(world, identity) for world in effective_worlds(scene)), accumulated(solar_channels(identity, tree) for tree in editable_world_trees(scene))
        ).bind(applied)

    def placed(setup: SunSetup) -> Outcome[bpy.types.Object]:
        def deploy(site: Site, timing: Study, position: SunPosition) -> Outcome[bpy.types.Object]:
            return (
                owned_object((SceneSun.sun, SceneSun.light), name, partial(bpy.data.lights.new, name, "SUN"), scene.collection, identity.manifest.id, of=Some(scene), scope=Some(rollback))
                .bind(partial(keyed, setup, timing, position))
                .bind(lambda sun: place_paths(scene, setup, site, timing.start.year, identity, rollback).map(lambda _: sun) if paths else Ok(sun))
            )

        return sited(setup).bind(lambda pair: pair[1].positions(pair[0], refraction=setup.refraction).bind(partial(deploy, *pair)))

    with ExitStack() as rollback:
        return commit(SceneSun.attachment.read(identity, scene).bind(placed), rollback)


def synchronize_sun(scene: bpy.types.Scene, identity: Identity, /) -> Outcome[None]:
    """Updates an existing Sun and its environment bindings after a World edit."""
    return sun_placed(scene, identity, paths=False).map(lambda _: None) if SceneSun.sun.blocks(identity.manifest.id, source=scene) else Ok(None)


# --- [PATHS]


def place_paths(scene: bpy.types.Scene, setup: SunSetup, site: Site, year: int, identity: Identity, rollback: ExitStack, /) -> Outcome[int]:
    traced = cache(partial(SunPaths.of, site, year))
    camera = Snapshot.of(bpy.types.Object, CAMERA_ALONE)
    band, loops = setup.use_paths and setup.sky_band, setup.use_paths and setup.analemmas
    sky_band, analemmas = f"{scene.name} Sun Sky Band", f"{scene.name} Sun Analemmas"

    def built[D: bpy.types.ID](rows: tuple[Ownership[bpy.types.Object], Ownership[D]], name: str, data: Callable[[], D], filled: Callable[[D], Outcome[None]]) -> Outcome[None]:
        return owned_object(rows, name, data, scene.collection, identity.manifest.id, of=Some(scene), scope=Some(rollback)).bind(
            lambda pair: filled(pair[1]).bind(lambda _: camera.apply(pair[0]).outcome)
        )

    def band_mesh(mesh: bpy.types.Mesh) -> Outcome[None]:
        paths = traced()
        return storable_floats(VERTEX, paths.sky_band.reshape(-1, 3) * setup.distance).bind(lambda points: shaped(mesh, points, paths.faces))

    def loop_curve(curve: bpy.types.Curve) -> Outcome[None]:
        return accumulated(storable_floats(SPLINE_POINT, numpy.column_stack((run * setup.distance, numpy.ones(len(run))))).map(lambda points: (points, cyclic)) for run, cyclic in traced().arcs).bind(
            partial(write_splines, curve, setup.bevel)
        )

    return combined(
        built((SceneSun.sky_band, SceneSun.mesh), sky_band, partial(bpy.data.meshes.new, sky_band), band_mesh) if band else Ok(None),
        built((SceneSun.analemmas, SceneSun.curve), analemmas, partial(bpy.data.curves.new, analemmas, "CURVE"), loop_curve) if loops else Ok(None),
    ).bind(
        lambda *_: removed_sun_blocks(
            tuple(item for row, shown in ((SceneSun.sky_band, band), (SceneSun.analemmas, loops)) if not shown for item, _ in row.blocks(identity.manifest.id, source=scene)), identity
        )
    )


def write_splines(curve: bpy.types.Curve, bevel: float, loops: tuple[tuple[NDArray[numpy.float32], bool], ...], /) -> Outcome[None]:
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


def removed_sun_blocks(blocks: tuple[bpy.types.Object, ...], identity: Identity) -> Outcome[int]:
    """Removes sun objects and unused sun data, returning removed count."""
    return remove_ids(blocks).bind(lambda count: accumulated(row.purge(identity.manifest.id) for row in (SceneSun.light, SceneSun.mesh, SceneSun.curve)).map(lambda counts: count + sum(counts)))


# --- [COMMANDS]


@Operator.of(Empty)
def sun_place(call: Call[Empty]) -> Outcome[Done]:
    """Places and keys the scene sun with following world nodes."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: sun_placed(scene, call.identity)).map(lambda _: Done())


@Operator.of(Empty)
def sun_sync(call: Call[Empty]) -> Outcome[Answer]:
    """Synchronizes an existing scene sun and its following world nodes with current scene world and frame start inside Undo."""
    return context_member(call.context, bpy.types.Scene).bind(
        lambda scene: (
            sun_placed(scene, call.identity).map(lambda _: Done()) if SceneSun.sun.blocks(call.identity.manifest.id, source=scene) else Ok(Unchanged(reason=f"{scene.name} holds no placed sun"))
        )
    )


@Operator.of(Empty)
def sun_remove(call: Call[Empty]) -> Outcome[Answer]:
    """Removes the scene sun, its paths, and its keys."""
    return context_member(call.context, bpy.types.Scene).bind(
        lambda scene: (
            accumulated(followers(tree, call.identity).bind(lambda nodes: clear_solar_keys(tree, (node for node, _ in nodes))) for tree in editable_world_trees(scene))
            .bind(lambda _: removed_sun_blocks(blocks, call.identity))
            .map(lambda count: Done(notes=(("INFO", f"Removed {count} sun objects"),)))
            if (blocks := tuple(item for row in (SceneSun.sun, SceneSun.sky_band, SceneSun.analemmas) for item, _ in row.blocks(call.identity.manifest.id, source=scene)))
            else Ok(Unchanged(reason=f"{scene.name} holds no sun"))
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SceneSun", "sun_place", "sun_remove"]
