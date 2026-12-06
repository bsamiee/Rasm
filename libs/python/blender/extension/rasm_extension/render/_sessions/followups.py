"""Plan temporal delivery and reconstruct it from native render passes."""

from collections.abc import Callable, Mapping
from functools import cached_property
from itertools import chain, starmap
from types import MappingProxyType
from typing import Annotated

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy as np
import numpy.typing as npt

from rasm_extension.data._lifecycle.identity import Identity, Key
from rasm_extension.data._lifecycle.registration import Acquisitions
from rasm_extension.data._rna.snapshots import SNAPSHOT_DECODER
from rasm_extension.nodes._trees import nested
from rasm_extension.render._outputs.paths import OutputPath, Pathed, ScenePaths
from rasm_extension.render._sessions.plans import JobScope, Plan, ranged, scene_of
from rasm_extension.render._view_layers.passes import layer_of, used
from rasm_extension.settings._attachments import Attachment
from rasm_extension.settings._presets import Preset
from rasm_extension.ui._layout.sections import Section
from rasm_extension.ui._layout.values import Store
from rasm_records import accumulated, content_hash, Fault, Outcome, Reason, RecordFile
from rasm_rendering import FixedCamera, Frames, JobCamera, MarkedCamera, NumberKey, OutputName, supervision, TextKey

# --- [TYPES] ----------------------------------------------------------------------------

type Pixels = npt.NDArray[np.float32]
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

        def declared(index: int, scope: JobScope, scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            frames = ranged(scene)
            required = tuple(sorted({held for frame in frames.numbers for held in (frame, *neighbors(frames, scope.camera, frame)) if held is not None}))

            def reserved(pathed: Pathed) -> Outcome[tuple[JobScope, ...]]:
                def versioned(path: OutputPath) -> Outcome[tuple[JobScope, ...]]:
                    if NumberKey.VERSION not in path.name.keys:
                        return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))
                    return Ok((msgspec.structs.replace(scope, raw_frames=required), msgspec.structs.replace(scope, raw_source=index, prerequisites=(index,))))

                return pathed.path(scene, day).bind(versioned)

            return _validated(scene, scope).bind(lambda _: ScenePaths().bound(identity).bind(reserved))

        def scoped(index: int, scope: JobScope) -> Outcome[tuple[JobScope, ...]]:
            return scene_of(scope.scene).bind(lambda scene: self.settings.read(identity, scene).bind(lambda settings: declared(index, scope, scene) if settings.enabled else Ok((scope,))))

        def ordered(groups: tuple[tuple[JobScope, ...], ...]) -> Plan:
            return msgspec.structs.replace(plan, scopes=(*(group[0] for group in groups), *chain.from_iterable(group[1:] for group in groups)))

        return accumulated(starmap(scoped, enumerate(plan.scopes))).map(ordered)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires the scene settings."""
        return (self.settings,)


# --- [OPERATIONS] -----------------------------------------------------------------------


def reserved(plan: Plan, pathed: Pathed) -> Outcome[Plan]:
    """Reserves each queued take and its temporal companion before writing snapshots."""
    day = plan.moment.astimezone().date()
    producers = {index for index, scope in enumerate(plan.scopes) if scope.raw_frames}
    if any(scope.raw_source not in producers for scope in plan.scopes if scope.raw_source is not None):
        return Error(Fault.of(Reason.INVALID, plan, member="temporal producer position"))

    def claimed(scope: JobScope, scene: bpy.types.Scene, path: OutputPath) -> Outcome[Option[int]]:
        if NumberKey.VERSION not in path.name.keys:
            return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template")) if scope.raw_frames else Ok(NOTHING)
        view_layers = tuple(layer.name for layer in used(scene)) if scope.layer is None else (scope.layer,)
        cameras = tuple({TextKey.CAMERA: name} for name in _cameras(scope.camera)) if TextKey.CAMERA in path.name.keys else ({},)
        layers = tuple({TextKey.LAYER: name} for name in view_layers) if TextKey.LAYER in path.name.keys else ({},)
        destinations = tuple(
            msgspec.structs.replace(path, fields=msgspec.structs.replace(path.fields, texts={**path.fields.texts, **camera, **layer})) for camera in cameras or ({},) for layer in layers or ({},)
        )
        keys = tuple(
            content_hash(OutputName, held.name, tuple(sorted((key, value) for key, value in held.fields.texts.items() if key in held.name.keys and key is not TextKey.DATE))).hex()
            for held in destinations
        )
        ledger = RecordFile(path=path.base.resolve() / "snapshots" / ".versions.json", decoder=msgspec.json.Decoder(_VersionReservations))

        def written(found: _VersionReservations) -> Outcome[Option[int]]:
            floor = scope.version if scope.version is not None else path.fields.numbers.get(NumberKey.VERSION, 1)
            version = max(floor, *(held.next_version(scene) for held in destinations), *(found.next.get(key, 1) for key in keys))
            following = version + (2 if scope.raw_frames else 1)
            return ledger.written(_VersionReservations(next={**found.next, **dict.fromkeys(keys, following)})).map(lambda _: Some(version))

        return supervision.leased(ledger.path.with_suffix(".lock"), lambda: ledger.found().bind(lambda existing: written(existing.default_with(_VersionReservations))), wait=True)

    def scoped(index: int, scope: JobScope) -> Outcome[Option[tuple[int, int]]]:
        return scene_of(scope.scene).bind(lambda scene: pathed.path(scene, day).bind(lambda path: claimed(scope, scene, path))).map(lambda version: version.map(lambda take: (index, take)))

    def assigned(versions: dict[int, int]) -> Plan:
        return msgspec.structs.replace(
            plan,
            scopes=tuple(
                msgspec.structs.replace(scope, version=versions[scope.raw_source] + 1)
                if scope.raw_source is not None
                else msgspec.structs.replace(scope, version=versions[index])
                if index in versions
                else scope
                for index, scope in enumerate(plan.scopes)
            ),
        )

    return accumulated(starmap(scoped, ((index, scope) for index, scope in enumerate(plan.scopes) if scope.raw_source is None))).map(
        lambda versions: assigned(dict(version for held in versions for version in held.to_list()))
    )


def neighbors(frames: Frames, camera: JobCamera, frame: int) -> tuple[int | None, int | None]:
    """Returns immediate scene-frame neighbors on the same side of every camera cut."""
    current = camera.at(frame) if isinstance(camera, MarkedCamera) else None
    return (
        frame - 1 if frame > frames.start and (not isinstance(camera, MarkedCamera) or camera.at(frame - 1) == current) else None,
        frame + 1 if frame < frames.end and (not isinstance(camera, MarkedCamera) or camera.at(frame + 1) == current) else None,
    )


def _cameras(bound: JobCamera) -> tuple[str, ...]:
    """Camera names the planned render can evaluate in any frame."""
    match bound:
        case FixedCamera(camera=name):
            return (name,)
        case MarkedCamera(camera=camera, markers=markers):
            return tuple(dict.fromkeys(marker.camera for marker in markers)) if markers else (camera,) if camera is not None else ()


def _validated(scene: bpy.types.Scene, scope: JobScope) -> Outcome[None]:
    """Checks that independent frame evaluation can produce compatible pixel vectors."""
    names = _cameras(scope.camera)
    bad_cameras = tuple(
        name
        for name in names
        if name not in scene.objects or not isinstance(optics := scene.objects[name].data, bpy.types.Camera) or optics.type not in {"PERSP", "ORTHO"} or optics.stereo.use_spherical_stereo
    )
    if not names or bad_cameras:
        return Error(Fault.of(Reason.OUTSIDE, scene, bad_cameras, member="temporal perspective or orthographic camera"))
    if scene.render.engine not in {"CYCLES", "BLENDER_EEVEE"}:
        return Error(Fault.of(Reason.OUTSIDE, scene, scene.render.engine, member="temporal renderer with a native Vector pass"))
    if scene.render.use_motion_blur:
        return Error(Fault.of(Reason.OUTSIDE, scene, member="temporal Vector pass requires Motion Blur off"))
    layers = Ok(used(scene)) if scope.layer is None else layer_of(scene, scope.layer).map(lambda layer: (layer,))
    frames = ranged(scene)
    sequence = scene.sequence_editor
    if (
        scene.render.use_sequencer
        and sequence is not None
        and any(not strip.mute and not isinstance(strip, bpy.types.SoundStrip) and strip.frame_final_start <= frames.end and strip.frame_final_end > frames.start for strip in sequence.strips)
    ):
        return Error(Fault.of(Reason.OUTSIDE, scene, member="temporal render without active video sequencer output"))

    def checked(selected: tuple[bpy.types.ViewLayer, ...]) -> Outcome[None]:
        if not selected:
            return Error(Fault.of(Reason.ABSENT, scene, member="temporal view layer"))
        objects = {obj for layer in selected for obj in layer.objects if not obj.hide_render}
        caches = (
            *((scene.name, world.point_cache) for world in (scene.rigidbody_world,) if world is not None and world.enabled),
            *((obj.name, particle.point_cache) for obj in objects for particle in obj.particle_systems),
            *((obj.name, modifier.point_cache) for obj in objects for modifier in obj.modifiers if modifier.show_render and isinstance(modifier, bpy.types.ClothModifier | bpy.types.SoftBodyModifier)),
            *(
                (obj.name, surface.point_cache)
                for obj in objects
                for modifier in obj.modifiers
                if isinstance(modifier, bpy.types.DynamicPaintModifier) and modifier.show_render and (canvas := modifier.canvas_settings) is not None
                for surface in canvas.canvas_surfaces
            ),
        )
        return accumulated((
            *(
                Error(Fault.of(Reason.OUTSIDE, owner, member="temporal simulation cache baked over the scene range"))
                for owner, cache in caches
                if not (cache.is_baked and cache.frame_start <= frames.start <= frames.end <= cache.frame_end)
            ),
            *(
                Error(Fault.of(Reason.OUTSIDE, obj.name, modifier.name, member="temporal simulation with reproducible random access"))
                for obj in objects
                for modifier in obj.modifiers
                if modifier.show_render
                if (isinstance(modifier, bpy.types.FluidModifier) and modifier.domain_settings is not None)
                or (
                    isinstance(modifier, bpy.types.NodesModifier)
                    and modifier.node_group is not None
                    and any(isinstance(node, bpy.types.GeometryNodeSimulationOutput) for tree in nested((modifier.node_group,)) for node in tree.nodes)
                )
            ),
        )).map(lambda _: None)

    return layers.bind(checked)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FollowUp", "FollowUpSettings", "Pixels", "Temporal", "TemporalPlane", "neighbors", "reserved"]
