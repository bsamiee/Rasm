"""Temporal reconstruction settings, source frames, and native pass requirements."""

from collections.abc import Callable, Collection, Iterable, Mapping
import copy
from functools import cached_property, lru_cache, partial
from itertools import chain, starmap
from typing import Annotated, Final

import bpy
from expression import Error, Ok, option, snd
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.layout.forms import Form
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.addons.settings.presets import Preset
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.trees.traversal import nested
from rasm.rasters.analysis import temporal
from rasm.rasters.analysis.temporal import TemporalFrame
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.render.cameras.views import view_cameras
from rasm.render.execution.replay import COLOR_PASS, LayerPasses, MOTION_PASS, PassSource, ScenePasses, Tile
from rasm.render.paths.templates import OutputPath, ScenePaths
from rasm.render.queues.plans import JobScope, Plan, ranged, scene_of
from rasm.render.resolution.regions import Framing
from rasm.render.view_layers.selection import layer_of, used
from rasm.render_jobs.outputs import NumberKey
from rasm.render_jobs.queues.inventory import Frames, JobCamera

# --- [TYPES] ----------------------------------------------------------------------------

type Blend = Callable[[bpy.types.Scene, TemporalFrame, TemporalFrame | None, TemporalFrame | None], Outcome[NDArray[numpy.float32]]]
type Temporal = Callable[[Addon, bpy.types.Scene, TemporalFrame, TemporalFrame | None, TemporalFrame | None], Outcome[NDArray[numpy.float32]]]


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
    def panel(self) -> Panel:
        """Scene settings and presets."""
        return Panel(key=self.key, items=(Form(self.settings, presets=Preset(key=self.key, decoder=msgspec.json.Decoder(Snapshot))),), default_closed=True)

    def blended_frame(self, addon: Addon, scene: bpy.types.Scene, center: TemporalFrame, previous: TemporalFrame | None, following: TemporalFrame | None) -> Outcome[NDArray[numpy.float32]]:
        """Reconstructs the current layer and view from the available neighbors."""
        return self.settings.read(addon, scene).bind(lambda settings: self.blended(settings, center, previous, following))

    def planned(self, addon: Addon, plan: Plan) -> Outcome[Plan]:
        """Declares producer and delivery scopes without writing authored scene data."""
        day = plan.moment.astimezone().date()

        def scoped(index: int, scope: JobScope, scene: bpy.types.Scene) -> Outcome[tuple[JobScope, ...]]:
            def enabled(settings: G) -> Outcome[tuple[JobScope, ...]]:
                if not settings.enabled:
                    return Ok((scope,))
                frames = scope.frames or ranged(scene)

                def split(_: OutputPath) -> tuple[JobScope, ...]:
                    sources = {held for frame in frames.numbers for held in (frame, *frames.neighbors(frame, scope.camera)) if held is not None}
                    return copy.replace(scope, raw_frames=tuple(sorted(sources))), copy.replace(scope, raw_source=index, prerequisites=(index,), tile=None)

                return (
                    temporal_layers(scene, scope, frames)
                    .bind(lambda layers: simulation_caches(scene, layers, frames))
                    .bind(lambda _: ScenePaths().bound(addon))
                    .bind(lambda pathed: pathed.path(scene, day))
                    .filter_with(lambda path: NumberKey.VERSION in path.name.keys, lambda _: Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))
                    .map(split)
                )

            return self.settings.read(addon, scene).bind(enabled)

        return accumulated(scene_of(scope.scene).bind(partial(scoped, index, scope)) for index, scope in enumerate(plan.scopes)).map(
            lambda groups: copy.replace(plan, scopes=(*(group[0] for group in groups), *chain.from_iterable(group[1:] for group in groups)))
        )

    def declarations(self, _addon: Addon) -> Declarations:
        """Acquires the scene settings."""
        return (self.settings,)


DEFAULTS: Final = temporal.TemporalDenoise()


class TemporalDenoise(FollowUpSettings):
    """Blender controls for perceptual thresholds and motion agreement."""

    hue: Annotated[float, bpy.props.FloatProperty(name="Hue Threshold", description="Hue distance zeroing neighbor weight", min=0.0, default=DEFAULTS.hue)]
    saturation: Annotated[float, bpy.props.FloatProperty(name="Saturation Threshold", description="Chroma distance zeroing neighbor weight", min=0.0, default=DEFAULTS.saturation)]
    value: Annotated[float, bpy.props.FloatProperty(name="Value Threshold", description="Value distance zeroing neighbor weight", min=0.0, default=DEFAULTS.value)]
    max_weight: Annotated[float, bpy.props.FloatProperty(name="Max Weight", description="Largest share per neighbor frame", min=0.0, max=1 / 3, default=DEFAULTS.max_weight)]
    tolerance: Annotated[float, bpy.props.FloatProperty(name="Motion Tolerance", description="Allowed reverse-motion error in pixels", min=0.0, default=DEFAULTS.tolerance)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def temporal_layers(scene: bpy.types.Scene, scope: JobScope, frames: Frames, /) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
    """Resolves the layers that can provide temporal vector passes for the requested cameras."""
    names = scope.camera.names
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


def reconstructed(passes: PassSource, blend: Blend, /, *, scene: str, frames: Frames, camera: JobCamera) -> PassSource:
    """Returns passes whose picture is blended with the frames beside it, none across a camera cut. Other scenes than the named one keep theirs."""

    @lru_cache(maxsize=3)
    def exposures(source: bpy.types.Scene, frame: int) -> Outcome[tuple[ScenePasses, Mapping[tuple[str, str], TemporalFrame]]]:
        size = Framing.of(source.render).pixels()

        def exposed(layer: str, held: LayerPasses) -> Outcome[tuple[tuple[tuple[str, str], TemporalFrame], ...]]:
            return held.whole({COLOR_PASS.name, MOTION_PASS.name}, size).map(
                lambda views: tuple(((layer, view), TemporalFrame(color=planes[COLOR_PASS], motion=planes[MOTION_PASS])) for view, tile in views.items() for planes in (dict(tile.planes),))
            )

        return passes(source, frame).bind(lambda found: accumulated(starmap(exposed, found.items())).map(lambda rows: (found, dict(chain.from_iterable(rows)))))

    def blended(
        source: bpy.types.Scene,
        center: tuple[ScenePasses, Mapping[tuple[str, str], TemporalFrame]],
        previous: Mapping[tuple[str, str], TemporalFrame],
        following: Mapping[tuple[str, str], TemporalFrame],
    ) -> Outcome[ScenePasses]:
        found, current = center

        def beauty(place: tuple[str, str], exposure: TemporalFrame) -> Outcome[tuple[str, Tile]]:
            return blend(source, exposure, previous.get(place), following.get(place)).map(lambda plane: (place[0], Tile(view=place[1], planes=((COLOR_PASS, plane),))))

        def replaced(pictures: tuple[tuple[str, Tile], ...]) -> ScenePasses:
            def decoded(layer: str, held: LayerPasses, names: Collection[str]) -> Iterable[Outcome[Tile]]:
                return chain((Ok(tile) for owner, tile in pictures if owner == layer and COLOR_PASS.name in names), held.tiles(set(names) - {COLOR_PASS.name}))

            return {layer: msgspec.structs.replace(held, tiles=partial(decoded, layer, held)) for layer, held in found.items()}

        return accumulated(starmap(beauty, current.items())).map(replaced)

    def read(source: bpy.types.Scene, frame: int) -> Outcome[ScenePasses]:
        if source.name != scene:
            return passes(source, frame)
        beside = accumulated(exposures(source, number).map(snd) if number is not None else Ok({}) for number in frames.neighbors(frame, camera))
        return combined(exposures(source, frame), beside).bind(lambda center, near: blended(source, center, near[0], near[1]))

    return read


def denoised(settings: TemporalDenoise, center: temporal.TemporalFrame, previous: temporal.TemporalFrame | None, following: temporal.TemporalFrame | None) -> Outcome[NDArray[numpy.float32]]:
    """Reconstructs the center frame with the selected scene settings."""
    parameters = temporal.TemporalDenoise(**{field: getattr(settings, field) for field in temporal.TemporalDenoise.__struct_fields__})
    return temporal.reconstruct(parameters, center, previous, following)


# --- [COMPOSITION] ----------------------------------------------------------------------

temporal_denoise: Final = FollowUp(key="temporal_denoise", form=TemporalDenoise, blended=denoised)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FollowUp", "FollowUpSettings", "Temporal", "reconstructed", "temporal_denoise"]
