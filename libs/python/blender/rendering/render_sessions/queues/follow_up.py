"""Temporal reconstruction settings, source frames, and native pass requirements."""

from collections.abc import Callable, Iterable
import copy
from functools import cached_property, partial
from itertools import chain
from typing import Annotated

import bpy
from expression import Error, Ok, option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.nodes.trees.traversal import nested
from rasm.rasters.analysis.temporal import TemporalFrame
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render_jobs.outputs import NumberKey
from rasm.render_jobs.queues.inventory import Frames, JobCamera, MarkedCamera
from rasm.render_outputs.paths.templates import OutputPath, ScenePaths
from rasm.render_outputs.view_layers.selection import layer_of, used
from rasm.render_sessions.queues.plans import cameras_of, JobScope, Plan, ranged, scene_of
from rasm.scene_editing.cameras.views import view_cameras

# --- [TYPES] ----------------------------------------------------------------------------

type Temporal = Callable[[Identity, bpy.types.Scene, TemporalFrame, TemporalFrame | None, TemporalFrame | None], Outcome[NDArray[numpy.float32]]]


class FollowUpSettings(bpy.types.PropertyGroup):
    """Scene controls for a second delivery using adjacent native frames."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Enabled", description="Queue temporal denoise after the regular delivery")]


class FollowUp[G: FollowUpSettings](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Plans temporal deliveries and binds the reconstruction to the job scene's settings."""

    key: Identifier
    form: type[G]
    blended: Callable[[G, TemporalFrame, TemporalFrame | None, TemporalFrame | None], Outcome[NDArray[numpy.float32]]]

    @cached_property
    def settings(self) -> Attachment[G]:
        """Scene settings for this follow-up."""
        return Attachment(key=self.key, form=self.form, owner=bpy.types.Scene)

    @cached_property
    def section(self) -> Section:
        """Scene settings and presets."""
        return Section(key=self.key, store=Some(Store(attachment=self.settings, presets=Some(Preset(key=self.key, decoder=msgspec.json.Decoder(Snapshot))))))

    def blended_frame(self, identity: Identity, scene: bpy.types.Scene, center: TemporalFrame, previous: TemporalFrame | None, following: TemporalFrame | None) -> Outcome[NDArray[numpy.float32]]:
        """Reconstructs the current layer and view from the available neighbors."""
        return self.settings.read(identity, scene).bind(lambda settings: self.blended(settings, center, previous, following))

    def planned(self, identity: Identity, plan: Plan) -> Outcome[Plan]:
        """Declares producer and delivery scopes without writing authored scene data."""
        day = plan.moment.astimezone().date()

        def scoped(index: int, scope: JobScope, scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            def enabled(settings: G) -> Outcome[tuple[JobScope, ...]]:
                if not settings.enabled:
                    return Ok((scope,))
                frames = ranged(scene)
                nearby = neighbors(frames, scope.camera)

                def split(_: OutputPath) -> tuple[JobScope, ...]:
                    sources = {held for frame in frames.numbers for held in (frame, *nearby(frame)) if held is not None}
                    return copy.replace(scope, raw_frames=tuple(sorted(sources))), copy.replace(scope, raw_source=index, prerequisites=(index,))

                return (
                    temporal_layers(scene, scope, frames)
                    .bind(lambda layers: simulation_caches(scene, layers, frames))
                    .bind(lambda _: ScenePaths().bound(identity))
                    .bind(lambda pathed: pathed.path(scene, day))
                    .filter_with(lambda path: NumberKey.VERSION in path.name.keys, lambda _: Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))
                    .map(split)
                )

            return self.settings.read(identity, scene).bind(enabled)

        return accumulated(scene_of(scope.scene).bind(partial(scoped, index, scope)) for index, scope in enumerate(plan.scopes)).map(
            lambda groups: copy.replace(plan, scopes=(*(group[0] for group in groups), *chain.from_iterable(group[1:] for group in groups)))
        )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Acquires the scene settings."""
        return (self.settings,)


# --- [OPERATIONS] -----------------------------------------------------------------------


def temporal_layers(scene: bpy.types.Scene, scope: JobScope, frames: Frames, /) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
    """Resolves the layers that can provide temporal vector passes for the requested cameras."""
    names = cameras_of(scope.camera)
    cameras = tuple(camera for name in names if (camera := scene.objects.get(name)) is not None)
    render = scene.render
    spherical = render.use_multiview and render.views_format == "STEREO_3D" and render.use_spherical_stereo
    strips = (strip for editor in option.of_optional(scene.sequence_editor).to_list() for strip in editor.strips if not strip.mute and not isinstance(strip, bpy.types.SoundStrip))

    def supported(camera: bpy.types.Object) -> bool:
        optics = camera.data
        return isinstance(optics, bpy.types.Camera) and (optics.type == "ORTHO" or (optics.type == "PERSP" and not (spherical and optics.stereo.use_spherical_stereo)))

    return (
        view_cameras(scene, cameras)
        .filter_with(
            lambda views: bool(names) and len(names) == len(cameras) and all(map(supported, dict.fromkeys(views.values() if views else cameras))),
            partial(Fault.of, Reason.OUTSIDE, scene, member="temporal perspective or orthographic camera"),
        )
        .filter_with(lambda _: render.engine in {"CYCLES", "BLENDER_EEVEE"}, lambda _: Fault.of(Reason.OUTSIDE, scene, render.engine, member="temporal renderer with a native Vector pass"))
        .filter_with(lambda _: not render.use_motion_blur, lambda _: Fault.of(Reason.UNMET, scene, member="Motion Blur off for the temporal Vector pass"))
        .filter_with(
            lambda _: not render.use_sequencer or not any(strip.left_handle <= frames.end and strip.right_handle > frames.start for strip in strips),
            lambda _: Fault.of(Reason.UNMET, scene, member="temporal render without active video sequencer output"),
        )
        .bind(lambda _: Ok(used(scene)) if scope.layer is None else layer_of(scene, scope.layer).map(lambda layer: (layer,)))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, scene, member="temporal view layer"))
    )


def simulation_caches(scene: bpy.types.Scene, layers: Iterable[bpy.types.ViewLayer], frames: Frames, /) -> Outcome[tuple[bpy.types.PointCache, ...]]:
    """Resolves baked point caches for simulations participating in the temporal render."""

    def baked(owner: bpy.types.ID, cache_item: bpy.types.PointCache) -> Outcome[bpy.types.PointCache]:
        return Ok(cache_item).filter_with(
            lambda cache: cache.is_baked and cache.frame_start <= frames.start <= frames.end <= cache.frame_end,
            lambda _: Fault.of(Reason.UNMET, owner.name, member="temporal simulation cache baked over the scene range"),
        )

    def simulated(owner: bpy.types.Object, modifier: bpy.types.Modifier) -> Iterable[Outcome[bpy.types.PointCache]]:
        match modifier:
            case bpy.types.ClothModifier(point_cache=cache_item) | bpy.types.SoftBodyModifier(point_cache=cache_item):
                return (baked(owner, cache_item),)
            case bpy.types.DynamicPaintModifier(canvas_settings=bpy.types.DynamicPaintCanvasSettings(canvas_surfaces=surfaces)):
                return (baked(owner, surface.point_cache) for surface in surfaces)
            case bpy.types.NodesModifier(node_group=bpy.types.NodeTree() as group) if not any(
                isinstance(node, bpy.types.GeometryNodeSimulationOutput) for tree in nested((group,)) for node in tree.nodes
            ):
                return ()
            case bpy.types.FluidModifier(domain_settings=bpy.types.FluidDomainSettings()) | bpy.types.NodesModifier(node_group=bpy.types.NodeTree()):
                return (Error(Fault.of(Reason.OUTSIDE, owner.name, modifier.name, member="temporal simulation with reproducible random access")),)
            case _:
                return ()

    objects = dict.fromkeys(obj for layer in layers for obj in layer.objects if not obj.hide_render)
    return accumulated(
        chain(
            (baked(scene, world.point_cache) for world in option.of_optional(scene.rigidbody_world).to_list() if world.enabled),
            (baked(obj, particle.point_cache) for obj in objects for particle in obj.particle_systems),
            (outcome for obj in objects for modifier in obj.modifiers if modifier.show_render for outcome in simulated(obj, modifier)),
        )
    )


def neighbors(frames: Frames, camera: JobCamera) -> Callable[[int], tuple[int | None, int | None]]:
    """Binds a job's range and camera cuts to a lookup of its immediate temporal neighbors."""
    starts = frozenset(marker.frame for marker in camera.markers) if isinstance(camera, MarkedCamera) else frozenset()
    cuts = starts - {min(starts, default=frames.start)}

    def nearby(frame: int) -> tuple[int | None, int | None]:
        return frame - 1 if frame > frames.start and frame not in cuts else None, frame + 1 if frame < frames.end and frame + 1 not in cuts else None

    return nearby


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FollowUp", "FollowUpSettings", "Temporal"]
