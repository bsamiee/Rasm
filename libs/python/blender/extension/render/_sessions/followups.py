"""Plan temporal delivery and reconstruct it from native render passes."""

from collections.abc import Callable, Mapping
import copy
from functools import cached_property, partial
from itertools import chain, product
from types import MappingProxyType
from typing import Annotated

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import portalocker

from rasm.records import accumulated, content_hash, Fault, Outcome, Reason, RecordFile
from rasm.rendering.batch import supervision
from rasm.rendering.batch.queue import FixedCamera, Frames, JobCamera, MarkedCamera
from rasm.rendering.outputs import NumberKey, OutputName, TextKey

from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions
from ...data._rna.snapshots import SNAPSHOT_DECODER
from ...nodes._trees import nested
from ...settings._attachments import Attachment
from ...settings._presets import Preset
from ...ui._layout.sections import Section
from ...ui._layout.values import Store
from .._outputs.paths import OutputPath, Pathed, ScenePaths
from .._view_layers.passes import layer_of, used
from .plans import JobScope, Plan, ranged, scene_of

# --- [TYPES] ----------------------------------------------------------------------------

type Pixels = NDArray[numpy.float32]
type TemporalPlane = tuple[Pixels, Pixels]
type Temporal = Callable[[Identity, bpy.types.Scene, TemporalPlane, TemporalPlane | None, TemporalPlane | None], Outcome[Pixels]]

# --- [MODELS] ---------------------------------------------------------------------------


class _VersionReservations(msgspec.Struct, frozen=True, kw_only=True):
    """Next unclaimed takes by output name and fixed template fields."""

    next: Mapping[str, int] = MappingProxyType({})


class FollowUpSettings(bpy.types.PropertyGroup):
    """Scene controls for a second delivery using adjacent native frames."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Enabled", description="Queue temporal denoise after the regular delivery")]


class FollowUp[G: FollowUpSettings](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Plans temporal deliveries and binds the reconstruction to the job scene's settings."""

    key: Key
    form: type[G]
    blended: Callable[[G, TemporalPlane, TemporalPlane | None, TemporalPlane | None], Pixels]

    @cached_property
    def settings(self) -> Attachment[G]:
        """Scene settings for this follow-up."""
        return Attachment(key=self.key, form=self.form, owner=bpy.types.Scene)

    @cached_property
    def section(self) -> Section[G]:
        """Scene settings and presets."""
        return Section(key=self.key, store=Some(Store(attachment=self.settings, presets=Some(Preset(key=self.key, decoder=SNAPSHOT_DECODER)))))

    def blended_frame(self, identity: Identity, scene: bpy.types.Scene, center: TemporalPlane, previous: TemporalPlane | None, following: TemporalPlane | None) -> Outcome[Pixels]:
        """Reconstructs the current layer and view from the available neighbors."""
        return self.settings.read(identity, scene).map(lambda settings: self.blended(settings, center, previous, following))

    def planned(self, identity: Identity, plan: Plan) -> Outcome[Plan]:
        """Declares producer and delivery scopes without writing authored scene data."""
        day = plan.moment.astimezone().date()

        def validated(scene: bpy.types.Scene, scope: JobScope) -> Outcome[tuple[bpy.types.PointCache, ...]]:
            frames = ranged(scene)
            names = _cameras(scope.camera)
            unfit = tuple(
                name
                for name in names
                if name not in scene.objects or not isinstance(optics := scene.objects[name].data, bpy.types.Camera) or optics.type not in {"PERSP", "ORTHO"} or optics.stereo.use_spherical_stereo
            )
            strips = (strip for editor in option.of_optional(scene.sequence_editor).to_list() for strip in editor.strips if not strip.mute and not isinstance(strip, bpy.types.SoundStrip))

            def baked(cache: bpy.types.PointCache) -> bool:
                return cache.is_baked and cache.frame_start <= frames.start <= frames.end <= cache.frame_end

            def simulated(owner: str, modifier: bpy.types.Modifier) -> tuple[Outcome[bpy.types.PointCache], ...]:
                match modifier:
                    case bpy.types.ClothModifier(point_cache=cache) | bpy.types.SoftBodyModifier(point_cache=cache):
                        return (Ok(cache),)
                    case bpy.types.DynamicPaintModifier(canvas_settings=bpy.types.DynamicPaintCanvasSettings(canvas_surfaces=surfaces)):
                        return tuple(Ok(surface.point_cache) for surface in surfaces)
                    case bpy.types.NodesModifier(node_group=bpy.types.NodeTree() as group) if not any(
                        isinstance(node, bpy.types.GeometryNodeSimulationOutput) for tree in nested((group,)) for node in tree.nodes
                    ):
                        return ()
                    case bpy.types.FluidModifier(domain_settings=bpy.types.FluidDomainSettings()) | bpy.types.NodesModifier(node_group=bpy.types.NodeTree()):
                        return (Error(Fault.of(Reason.OUTSIDE, owner, modifier.name, member="temporal simulation with reproducible random access")),)
                    case _:
                        return ()

            return (
                Ok(unfit)
                .filter_with(lambda refused: bool(names) and not refused, partial(Fault.of, Reason.OUTSIDE, scene, member="temporal perspective or orthographic camera"))
                .map(lambda _: scene.render)
                .filter_with(
                    lambda render: render.engine in {"CYCLES", "BLENDER_EEVEE"}, lambda render: Fault.of(Reason.OUTSIDE, scene, render.engine, member="temporal renderer with a native Vector pass")
                )
                .filter_with(lambda render: not render.use_motion_blur, lambda _: Fault.of(Reason.UNMET, scene, member="Motion Blur off for the temporal Vector pass"))
                .filter_with(
                    lambda _: not scene.render.use_sequencer or all(strip.left_handle > frames.end or strip.right_handle <= frames.start for strip in strips),
                    lambda _: Fault.of(Reason.UNMET, scene, member="temporal render without active video sequencer output"),
                )
                .bind(lambda _: Ok(used(scene)) if scope.layer is None else layer_of(scene, scope.layer).map(lambda layer: (layer,)))
                .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, scene, member="temporal view layer"))
                .map(lambda layers: dict.fromkeys(obj for layer in layers for obj in layer.objects if not obj.hide_render))
                .bind(
                    lambda objects: accumulated(
                        outcome.filter_with(baked, lambda _: Fault.of(Reason.UNMET, owner, member="temporal simulation cache baked over the scene range"))
                        for owner, outcome in (
                            *((scene.name, Ok(world.point_cache)) for world in option.of_optional(scene.rigidbody_world).to_list() if world.enabled),
                            *((obj.name, Ok(particle.point_cache)) for obj in objects for particle in obj.particle_systems),
                            *((obj.name, held) for obj in objects for modifier in obj.modifiers if modifier.show_render for held in simulated(obj.name, modifier)),
                        )
                    )
                )
            )

        def scoped(index: int, scope: JobScope, scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            match self.settings.read(identity, scene).map(lambda settings: settings.enabled):
                case Ok(True):
                    frames = ranged(scene)
                    return (
                        validated(scene, scope)
                        .bind(lambda _: ScenePaths().bound(identity))
                        .bind(lambda pathed: pathed.path(scene, day))
                        .filter_with(lambda path: NumberKey.VERSION in path.name.keys, lambda _: Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))
                        .map(
                            lambda _: (
                                copy.replace(scope, raw_frames=tuple(sorted({held for frame in frames.numbers for held in (frame, *neighbors(frames, scope.camera, frame)) if held is not None}))),
                                copy.replace(scope, raw_source=index, prerequisites=(index,)),
                            )
                        )
                    )
                case outcome:
                    return outcome.map(lambda _: (scope,))

        return accumulated(scene_of(scope.scene).bind(partial(scoped, index, scope)) for index, scope in enumerate(plan.scopes)).map(
            lambda groups: copy.replace(plan, scopes=(*(group[0] for group in groups), *chain.from_iterable(group[1:] for group in groups)))
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires the scene settings."""
        return (self.settings,)


# --- [OPERATIONS] -----------------------------------------------------------------------


def reserved(plan: Plan, pathed: Pathed) -> Outcome[Plan]:
    """Reserves each queued take and its temporal companion before writing snapshots."""
    day = plan.moment.astimezone().date()

    def claimed(scope: JobScope, scene: bpy.types.Scene, path: OutputPath) -> Outcome[Option[int]]:
        keys = path.name.keys

        def written(ledger: RecordFile[_VersionReservations], found: _VersionReservations) -> Outcome[Option[int]]:
            fixed = keys - {TextKey.DATE}
            layers = tuple(layer.name for layer in used(scene)) if scope.layer is None else (scope.layer,)
            varied = (tuple((key, name) for name in names) for key, names in ((TextKey.CAMERA, _cameras(scope.camera)), (TextKey.LAYER, layers)) if names and key in keys)
            floors = {
                content_hash(OutputName, path.name, tuple(sorted((key, value) for key, value in fields.texts.items() if key in fixed))).hex(): copy.replace(path, fields=fields).next_version(scene)
                for row in product(*varied)
                for fields in (copy.replace(path.fields, texts={**path.fields.texts, **dict(row)}),)
            }
            floor = scope.version if scope.version is not None else path.fields.numbers.get(NumberKey.VERSION, 1)
            version = max(floor, *floors.values(), *(found.next.get(key, 1) for key in floors))
            return ledger.written(_VersionReservations(next={**found.next, **dict.fromkeys(floors, version + 1 + bool(scope.raw_frames))})).map(lambda _: Some(version))

        match NumberKey.VERSION in keys, scope.raw_frames:
            case True, _:
                ledger = RecordFile(path=path.base.resolve() / "snapshots" / ".versions.json", decoder=msgspec.json.Decoder(_VersionReservations))
                return supervision.leased(
                    ledger.path.with_suffix(".lock"),
                    lambda: ledger.found().map(lambda held: held.default_with(_VersionReservations)).bind(partial(written, ledger)),
                    flags=portalocker.LockFlags.EXCLUSIVE,
                )
            case _, ():
                return Ok(NOTHING)
            case _:
                return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))

    return (
        Ok(plan.scopes)
        .filter_with(
            lambda scopes: {scope.raw_source for scope in scopes} <= {None, *(index for index, scope in enumerate(scopes) if scope.raw_frames)},
            lambda _: Fault.of(Reason.INVALID, plan, member="temporal producer position"),
        )
        .bind(
            lambda scopes: accumulated(
                scene_of(scope.scene).bind(lambda scene: pathed.path(scene, day).bind(partial(claimed, scope, scene))) if scope.raw_source is None else Ok(NOTHING) for scope in scopes
            )
        )
        .map(
            lambda takes: copy.replace(
                plan,
                scopes=tuple(
                    takes[source].map(lambda take: copy.replace(scope, version=take + (source != index))).default_value(scope)
                    for index, scope in enumerate(plan.scopes)
                    for source in (index if scope.raw_source is None else scope.raw_source,)
                ),
            )
        )
    )


def neighbors(frames: Frames, camera: JobCamera, frame: int) -> tuple[int | None, int | None]:
    """Returns immediate scene-frame neighbors on the same side of every camera cut."""
    before, current, after = (camera.at(held) if isinstance(camera, MarkedCamera) else NOTHING for held in (frame - 1, frame, frame + 1))
    return frame - 1 if frame > frames.start and before == current else None, frame + 1 if frame < frames.end and after == current else None


def _cameras(bound: JobCamera) -> tuple[str, ...]:
    """Camera names the planned render can evaluate in any frame."""
    match bound:
        case FixedCamera(camera=name) | MarkedCamera(camera=str(name), markers=()):
            return (name,)
        case MarkedCamera(markers=markers):
            return tuple(dict.fromkeys(marker.camera for marker in markers))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FollowUp", "FollowUpSettings", "Pixels", "Temporal", "TemporalPlane", "neighbors", "reserved"]
