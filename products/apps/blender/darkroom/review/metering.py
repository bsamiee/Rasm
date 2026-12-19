"""Darkroom metering: working-space scene meter written into the earliest Exposure entry, debounced event-driven GPU viewport luminance metering with zero idle timers, and cached POST_PIXEL reticle/EV HUD."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from functools import cache, partial
import math
from operator import delitem
from typing import Annotated, ClassVar, Final

from bl_ui.properties_render import RENDER_PT_color_management
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import gpu
from gpu_extras.batch import batch_for_shader
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.blender.commands.keymaps import Button, Chord
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Placement
from rasm.blender.data.ids.ids import Handle
from rasm.blender.data.lifecycle.events import updated
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Acquisitions, Declaration, DepsgraphHandler, FileHandlerHook, Resource, SceneHandler, Subscription
from rasm.blender.data.lifecycle.scheduler import Scheduler
from rasm.blender.data.rna.conditions import Job, Setting
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.paths import root_in, rooted
from rasm.blender.data.rna.properties import annotated
from rasm.blender.data.rna.snapshots import assigned
from rasm.blender.errors import HostReason
from rasm.blender.render.color.spaces import file_colorspace, viewed
from rasm.blender.render.compositor.effects import captured, Enabled, entered, path_key, value, valued
from rasm.blender.render.compositor.workspace import READ
from rasm.blender.render.outputs.results import INTERMEDIATES
from rasm.blender.render.previews import queue
from rasm.blender.render.previews.fingerprints import hot_fingerprint, HotFingerprint
from rasm.blender.render.previews.queue import Latest, PreviewFeed, Rank
from rasm.blender.render.previews.runtime import PreviewScene, Sampling
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.drawing.canvas import Align, Canvas, configured, draw_batch, FontStyle, programs, Rect
from rasm.blender.ui.drawing.handlers import Drawing, DrawingPart, Overlay, Signal
from rasm.blender.ui.drawing.offscreen import DEFAULT_FALLBACK_SIDE, LUMINANCE_REDUCERS, LuminanceHistogram, OFFSCREEN_PROGRAMS, OFFSCREENS
from rasm.blender.ui.elements.panels import Child, Panel
from rasm.blender.ui.elements.tools import Tool, Tools
from rasm.blender.ui.images.views import FrameBox, FrameQuad, FrameRegion, Picked, picking
from rasm.blender.ui.layout.rows import OperatorButton
from rasm.blender.ui.layout.sections import Section
from rasm.blender.ui.layout.values import Store
from rasm.blender.ui.resources.theme import Color, Metrics
from rasm.blender.ui.screens.areas import AreaQuery, AreaRef, Located
from rasm.blender.ui.screens.projection import CameraProjection, viewport_camera
from rasm.imaging.analysis.metering import Meter, Samples
from rasm.imaging.color.colorimetry import bradford_matrix
from rasm.imaging.color.luts import Lattice, Logarithmic
from rasm.imaging.color.processors import basis, curve_transform, DisplayView, GRAY, luma, processor, WorkingSpace
from rasm.imaging.files.buffers import applied
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Region
from rasm.records import accumulated, combined, Fault, Outcome, Reason, typed

from ..catalog import chain
from ..effects.grade.exposure import exposure, gain, STOPS

# --- [CONSTANTS] ------------------------------------------------------------------------

METER_DEBOUNCE: Final = 0.12
HUD_BG: Final[Color] = (0.06, 0.06, 0.06, 0.72)
HUD_EDGE: Final[Color] = (1.0, 1.0, 1.0, 0.28)
HUD_TEXT: Final[Color] = (1.0, 1.0, 1.0, 0.92)
RETICLE_COLOR: Final[Color] = (1.0, 1.0, 1.0, 0.65)
VIEWPORTS: Final = AreaQuery(
    space=bpy.types.SpaceView3D,
    shows=Some(Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, owner=("shading",), prop=bpy.types.View3DShading.bl_rna.properties["type"]), accepted=("MATERIAL", "RENDERED"))),
)
COMPOSITOR: Final = Descriptor(root=bpy.types.SpaceView3D, owner=("shading",), prop=bpy.types.View3DShading.bl_rna.properties["use_compositor"])
COMPOSITED: Final = Setting(descriptor=COMPOSITOR, accepted=("ALWAYS",)) | (
    Setting(descriptor=COMPOSITOR, accepted=("CAMERA",))
    & Setting(descriptor=Descriptor(root=bpy.types.Context, owner=("region_data",), prop=bpy.types.RegionView3D.bl_rna.properties["view_perspective"]), accepted=("CAMERA",))
)

# --- [MODELS] ---------------------------------------------------------------------------


class Follow(bpy.types.PropertyGroup):
    """Viewport response speed, dead band, and agreement between readings."""

    speed: Annotated[float, bpy.props.FloatProperty(name="Speed", description="Share of remaining step per update", subtype="FACTOR", min=0.02, max=1.0, default=0.5)]
    band: Annotated[float, bpy.props.FloatProperty(name="Dead Band", description="Stops of gain change ignored", min=0.0, max=2.0, soft_max=1.0, step=1, precision=2, default=0.1)]
    tolerance: Annotated[float, bpy.props.FloatProperty(name="Tolerance", description="Stops between agreeing readings", min=0.0, max=2.0, soft_max=1.0, step=1, precision=2, default=0.1)]


class Metering(bpy.types.PropertyGroup):
    """One scene's meter shared by rendered-frame and viewport exposure."""

    low: Annotated[float, bpy.props.FloatProperty(name="Low", description="Percentile trimmed below", subtype="PERCENTAGE", min=0.0, max=100.0)]
    high: Annotated[float, bpy.props.FloatProperty(name="High", description="Percentile trimmed above", subtype="PERCENTAGE", min=0.0, max=100.0, default=100.0)]
    center: Annotated[float, bpy.props.FloatProperty(name="Center", description="Weight taken from samples outside the center", subtype="FACTOR", min=0.0, max=1.0)]
    use_region: Annotated[bool, bpy.props.BoolProperty(name="Region", description="Meter the region alone, the whole frame while off")]
    region: Annotated[
        bpy.types.bpy_prop_array,
        bpy.props.FloatVectorProperty(name="Bounds", description="Metered frame share from bottom left as left, bottom, right, and top", size=4, min=0.0, max=1.0, default=(0.0, 0.0, 1.0, 1.0)),
    ]
    bias: Annotated[float, bpy.props.FloatProperty(name="EV Bias", description="Stops added to each reading", min=-3.0, max=3.0, soft_min=-2.0, soft_max=2.0)]
    use_follow: Annotated[bool, bpy.props.BoolProperty(name="Follow Viewport", description="Step the chain gain toward viewport readings")]
    follow: Annotated[Follow, bpy.props.PointerProperty(type=Follow, name="Viewport Response")]

    @property
    def meter(self) -> Meter:
        """Meter of the trims, center weight, and region, the whole frame while the region is off."""
        return Meter(low=self.low, high=self.high, center_weight=self.center, region=Region.bounding(numpy.asarray(self.region, dtype=numpy.float64).reshape(2, 2)) if self.use_region else Region())


class ViewportDigest(msgspec.Struct, frozen=True, kw_only=True):
    """O(1) dirty digest spanning scene depsgraph fingerprint, viewport camera matrices, shading mode, and meter settings."""

    fingerprint: HotFingerprint
    shading: str
    compositor: str
    perspective: str
    view_matrix: tuple[tuple[float, ...], ...]
    window_matrix: tuple[tuple[float, ...], ...]
    size: tuple[int, int]
    meter_state: tuple[float, float, float, bool, tuple[float, ...], float, bool]


class CachedMeter(msgspec.Struct, frozen=True, kw_only=True):
    """Cached off-draw viewport meter reading drawn by the `POST_PIXEL` HUD with zero readback."""

    stops: float
    used_compute: bool
    working_space: str


class MeterHud(msgspec.Struct, frozen=True, kw_only=True):
    """Cached reticle region and EV readout for `POST_PIXEL` drawing."""

    reading: Option[CachedMeter]
    region: Option[FrameBox]


# --- [STATE] ----------------------------------------------------------------------------

INVERSES: Final = Resource[Latest[int, Sampling, PyOpenColorIO.CPUProcessor]](made=lambda _identity: nullcontext(Latest()))
READINGS: Final = Resource[dict[Handle[bpy.types.Scene], tuple[object, float]]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _readings: {}))
SIGNAL: Final = Resource[Signal](made=lambda _identity: nullcontext(Signal()))
HUD_READINGS: Final = Resource[dict[Handle[bpy.types.Scene], CachedMeter]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))
DIGESTS: Final = Resource[dict[tuple[int, AreaRef], ViewportDigest]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))
PENDING_DIGESTS: Final = Resource[dict[tuple[int, AreaRef], ViewportDigest]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))


# --- [OPERATIONS] -----------------------------------------------------------------------


def active_working_space(config: PyOpenColorIO.Config) -> WorkingSpace | str:
    """Resolves Blender 5.4 `bpy.data.colorspace.working_space` in `config`, falling back to `ROLE_SCENE_LINEAR`."""
    current = file_colorspace().working
    return current if current.resolved(config).is_ok() else PyOpenColorIO.ROLE_SCENE_LINEAR


def matrix_rows(matrix: Matrix) -> tuple[tuple[float, ...], ...]:
    """Snapshots a 4x4 `Matrix` into nested float tuples."""
    return tuple(tuple(float(entry) for entry in row) for row in matrix)


def viewport_digest(scene: bpy.types.Scene, space: bpy.types.SpaceView3D, view: bpy.types.RegionView3D, region: bpy.types.Region, metering: Metering) -> ViewportDigest:
    """Computes the cheap O(1) dirty digest for a followed 3D viewport."""
    return ViewportDigest(
        fingerprint=hot_fingerprint(scene),
        shading=str(space.shading.type),
        compositor=str(space.shading.use_compositor),
        perspective=str(view.view_perspective),
        view_matrix=matrix_rows(view.view_matrix),
        window_matrix=matrix_rows(view.window_matrix),
        size=(int(region.width), int(region.height)),
        meter_state=(
            float(metering.low),
            float(metering.high),
            float(metering.center),
            bool(metering.use_region),
            tuple(map(float, numpy.asarray(metering.region, dtype=numpy.float64))),
            float(metering.bias),
            bool(metering.use_follow),
        ),
    )


def crop_projection(projection: CameraProjection, region: Region) -> CameraProjection:
    """Maps normalized sub-region `[left, right] x [bottom, top]` onto full NDC `[-1, 1]^2` for offscreen capture."""
    if region.left <= 0.0 and region.bottom <= 0.0 and region.right >= 1.0 and region.top >= 1.0:
        return projection
    cx, cy = region.left + region.right - 1.0, region.bottom + region.top - 1.0
    sx, sy = max(region.right - region.left, 1e-4), max(region.top - region.bottom, 1e-4)
    crop = Matrix(((1.0 / sx, 0.0, 0.0, -cx / sx), (0.0, 1.0 / sy, 0.0, -cy / sy), (0.0, 0.0, 1.0, 0.0), (0.0, 0.0, 0.0, 1.0)))
    return msgspec.structs.replace(projection, clip_from_camera=matrix_rows(crop @ projection.matrix))


def viewport_projection(scene: bpy.types.Scene, space: bpy.types.SpaceView3D, view: bpy.types.RegionView3D, depsgraph: bpy.types.Depsgraph, size: tuple[int, int]) -> Outcome[CameraProjection]:
    """Builds `CameraProjection` for the viewport's camera perspective or live `RegionView3D` matrices."""
    if view.view_perspective == "CAMERA":
        match viewport_camera(scene, space):
            case Some(camera):
                render = scene.render
                return CameraProjection.of(camera, depsgraph, size=size, pixel_aspect=(render.pixel_aspect_x, render.pixel_aspect_y))
            case _:
                pass
    return (
        catch(view.view_matrix.inverted, exception=ValueError)()
        .map_error(partial(Fault.of, HostReason.REFUSED, "RegionView3D.view_matrix"))
        .map(
            lambda world_from_camera: CameraProjection(
                world_from_camera=matrix_rows(world_from_camera), clip_from_camera=matrix_rows(view.window_matrix), kind="ORTHO" if view.view_perspective == "ORTHO" else "PERSP"
            )
        )
    )


def working_luma_weights(config: PyOpenColorIO.Config, working: WorkingSpace | str, view: DisplayView, *, apply_white_balance: bool) -> Outcome[tuple[float, float, float]]:
    """Computes working-space luminance weights, folding Bradford chromatic adaptation when `use_white_balance` is active."""

    def adapted(coefficients: NDArray[numpy.float64]) -> Outcome[tuple[float, float, float]]:
        if not apply_white_balance or view.white_balance is None:
            return Ok((float(coefficients[0]), float(coefficients[1]), float(coefficients[2])))
        wb = view.white_balance

        def balanced(space_basis: NDArray[numpy.float64]) -> Outcome[tuple[float, float, float]]:
            target = bradford_matrix(wb.xyz, space_basis.sum(axis=1)) @ space_basis
            return (
                catch(numpy.linalg.solve, exception=numpy.linalg.LinAlgError)(space_basis, target)
                .map_error(partial(Fault.of, Reason.FAILED, view))
                .map(lambda wb_matrix: coefficients @ numpy.asarray(wb_matrix, dtype=numpy.float64))
                .map(lambda weighted: (float(weighted[0]), float(weighted[1]), float(weighted[2])))
            )

        return basis(config, working).bind(balanced)

    return luma(config, working).bind(adapted)


def histogram_stops(histogram: LuminanceHistogram, low_percent: float, high_percent: float, *, bin_luminance: NDArray[numpy.float64] | None = None) -> Option[float]:
    """Computes trimmed mean log2-luminance exposure stops from a 64-bin `LuminanceHistogram`."""
    counts = histogram.counts.astype(numpy.float64)
    total = float(counts.sum())
    if total <= 0.0:
        return NOTHING
    bins = counts.size
    step = (histogram.max_log_luma - histogram.min_log_luma) / bins
    log_centers = numpy.log2(numpy.maximum(bin_luminance, Samples.floor)) if bin_luminance is not None else histogram.min_log_luma + (numpy.arange(bins, dtype=numpy.float64) + 0.5) * step
    lo = min(low_percent, high_percent) / 100.0 * total
    hi = max(low_percent, high_percent) / 100.0 * total
    cum_hi = numpy.cumsum(counts)
    cum_lo = cum_hi - counts
    kept = numpy.maximum(0.0, numpy.minimum(cum_hi, hi) - numpy.maximum(cum_lo, lo))
    if float(kept.sum()) <= 0.0:
        idx = min(int(numpy.searchsorted(cum_hi, lo, side="right")), bins - 1)
        return Some(math.log2(GRAY) - float(log_centers[idx]))
    return Some(math.log2(GRAY) - float(numpy.average(log_centers, weights=kept)))


def mapped_bin_luminance(
    config: PyOpenColorIO.Config, histogram: LuminanceHistogram, *, view: DisplayView, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, luma_weights: tuple[float, float, float]
) -> Outcome[Option[NDArray[numpy.float64]]]:
    """Maps the 64 log2-luminance bin centers through formation inverse or `use_curve_mapping` LUT."""
    bins = histogram.counts.size
    step = (histogram.max_log_luma - histogram.min_log_luma) / bins
    linear_levels = numpy.exp2(histogram.min_log_luma + (numpy.arange(bins, dtype=numpy.float64) + 0.5) * step)
    neutral = numpy.repeat(linear_levels[:, None], 3, axis=1).astype(numpy.float32)
    weights = numpy.asarray(luma_weights, dtype=numpy.float64)
    match inverse:
        case Some(cpu):
            recovered = applied(cpu, neutral).astype(numpy.float64) * compensation
            return Ok(Some(numpy.maximum(recovered @ weights, Samples.floor)))
        case _:
            if view.curve_lut is None:
                return Ok(NOTHING)
            return (
                curve_transform(view.curve_lut)
                .bind(lambda transform: processor(config, transform))
                .map(lambda proc: Some(numpy.maximum(applied(proc.getDefaultCPUProcessor(), neutral).astype(numpy.float64) @ weights, Samples.floor)))
            )


@cache
def reticle_batch() -> gpu.types.GPUBatch:
    """Builds the unit crosshair reticle geometry once per session for cached `POST_PIXEL` drawing."""
    segments = ((-1.0, 0.0), (-0.3, 0.0), (0.3, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, -0.3), (0.0, 0.3), (0.0, 1.0))
    return batch_for_shader(gpu.shader.from_builtin("POLYLINE_UNIFORM_COLOR"), "LINES", {"pos": segments})


METER_PROGRAMS: Final = programs(reticle_batch.cache_clear)


# --- [SERVICES] -------------------------------------------------------------------------


class AutoExposure(msgspec.Struct, frozen=True, kw_only=True):
    """Scene meter of the earliest Exposure entry's input frame and debounced GPU viewport exposure following with cached `POST_PIXEL` HUD."""

    # --- [STATE]

    attachment: ClassVar[Attachment[Metering]] = Attachment(key="auto_exposure", form=Metering, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (
        attachment,
        READINGS,
        SIGNAL,
        HUD_READINGS,
        DIGESTS,
        PENDING_DIGESTS,
        INTERMEDIATES,
        OFFSCREENS,
        LUMINANCE_REDUCERS,
        OFFSCREEN_PROGRAMS,
        METER_PROGRAMS,
    )

    # --- [EXPOSURE]

    @staticmethod
    def consumed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
        """Writes the working-space stops metered from the entry's input plus bias into the entry, naming the undo step on a change."""
        config = PyOpenColorIO.GetCurrentConfig()
        working = active_working_space(config)

        def kept(metering: Metering) -> Outcome[Option[str]]:
            return (
                metering.meter
                .stops(config, file.pixels, working=working)
                .bind(lambda measured: measured.map(lambda stops: entered(identity, entry, {path_key(STOPS): stops + metering.bias})).default_value(Ok(False)))
                .map(lambda changed: Some(bpy.path.display_name(meter_exposure.key)) if changed else NOTHING)
            )

        return AutoExposure.attachment.read(identity, scene).bind(kept)

    @staticmethod
    def stepped(identity: Identity, handle: Handle[bpy.types.Scene], token: object) -> Outcome[Option[str]]:
        """Moves the shown chain gain toward its current agreed target while viewport following remains enabled."""

        def nudged(scene: bpy.types.Scene, step: float) -> Outcome[Option[str]]:
            return (
                option
                .of_optional(next((entry for entry in exposure.entries(identity, scene) if entry.enable_for_preview), None))
                .map(
                    lambda held: (
                        captured(identity, held)
                        .map(valued)
                        .bind(lambda values: value(values, float, STOPS))
                        .bind(lambda stops: entered(identity, held, {path_key(STOPS): stops + step}))
                        .map(lambda _: NOTHING)
                    )
                )
                .default_value(Ok(NOTHING))
            )

        def moved(scene: bpy.types.Scene, target: float, metering: Metering) -> Outcome[Option[str]]:
            follow = metering.follow
            return (
                gain(identity, scene, enabled=Enabled.PREVIEW).bind(lambda current: nudged(scene, follow.speed * (target - current)) if abs(target - current) > follow.band else Ok(NOTHING))
                if metering.use_follow
                else Ok(NOTHING)
            )

        match READINGS[identity].get(handle):
            case (held, target) if held is token:
                return handle.resolve().bind(lambda scene: AutoExposure.attachment.read(identity, scene).bind(partial(moved, scene, target)))
            case _:
                return Ok(NOTHING)

    # --- [FORMATION]

    @staticmethod
    def viewport_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        """Returns preview-enabled pointwise entries other than Exposure, which a lattice samples as the composited viewport's formation."""
        return tuple(
            entry for entry in scene.compositor_effects if entry.enable_for_preview and chain.row(identity, entry).filter(lambda row: row.pointwise).filter(lambda row: row is not exposure).is_some()
        )

    @staticmethod
    def inverted(identity: Identity, request: Sampling, token: object) -> Outcome[None]:
        """Samples the requested formation, publishes its inverse while wanted, and refreshes viewport following."""
        config, lattice = PyOpenColorIO.GetCurrentConfig(), Lattice(shaper=Logarithmic())
        return (
            lattice
            .samples()
            .bind(partial(request.sampled, identity))
            .bind(lambda formed: processor(config, PyOpenColorIO.GroupTransform([lattice.transform(formed)], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
            .bind(lambda built: SIGNAL[identity].fired(changed=INVERSES[identity].published(request.scene.uid, token, built.getDefaultCPUProcessor())))
        )

    @staticmethod
    def followed(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Located, ...]]:
        """Returns rendered viewports of the context's windows following exposure, native query order retained and each scene read once."""
        located = VIEWPORTS.located(window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
        scenes = tuple(dict.fromkeys(at.window.scene for at in located))
        return (
            accumulated(AutoExposure.attachment.read(identity, scene).map(lambda settings: settings.use_follow) for scene in scenes)
            .map(lambda following: frozenset(scene for scene, on in zip(scenes, following, strict=True) if on))
            .map(lambda following: tuple(at for at in located if at.window.scene in following))
        )

    @staticmethod
    def jobs(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[queue.Job, ...]]:
        """Returns lattice sampling per followed window scene whose formation inverse is absent."""
        held, config = INVERSES[identity], PyOpenColorIO.GetCurrentConfig()

        def queued(request: Sampling) -> tuple[queue.Job, ...]:
            _, token, cached = held.wanting(request.scene.uid, request, same=lambda prior, wanted: prior == wanted and wanted.cached)
            return () if cached.is_some() else (queue.Job(place=request.scene.uid, key=token, rank=Rank.SHOWN, run=partial(AutoExposure.inverted, identity, request, token)),)

        def wanted(located: tuple[Located, ...]) -> Outcome[tuple[queue.Job, ...]]:
            def composited(at: Located) -> bool:
                with at.override:
                    return COMPOSITED.holds(bpy.context)

            viewports = (msgspec.structs.replace(viewport, region=Some(region)) for viewport in located for region in viewport.area.regions if region.type == "WINDOW")
            sources = dict.fromkeys(at.window.scene for at in filter(composited, viewports))
            active = tuple((scene, entries) for scene in sources for entries in (AutoExposure.viewport_entries(identity, scene),) if entries)
            following = frozenset(Handle.of(at.window.scene) for at in located)
            readings, huds = READINGS[identity], HUD_READINGS[identity]
            seq.iter(partial(delitem, readings))(readings.keys() - following)
            seq.iter(partial(delitem, huds))(huds.keys() - following)
            sampled = frozenset(Handle.of(scene) for scene, _ in active)
            return (
                SIGNAL[identity]
                .fired(changed=held.cleared(lambda request: request.scene not in sampled))
                .bind(
                    lambda _: accumulated(Sampling.of(config, scene, entries, Some(viewed(scene))).map(queued) for scene, entries in active).map(
                        lambda batches: tuple(job for jobs in batches for job in jobs)
                    )
                )
            )

        return AutoExposure.followed(identity, context).bind(wanted)

    # --- [VIEWPORT_REDUCTION]

    @staticmethod
    def measure_viewport(
        identity: Identity, scene: bpy.types.Scene, located: Located, space: bpy.types.SpaceView3D, region: bpy.types.Region, view_3d: bpy.types.RegionView3D, metering: Metering
    ) -> Outcome[Option[CachedMeter]]:
        """Captures a 3D viewport off-draw into a pooled `GPUOffScreen` and reduces luminance through `LuminanceReducer`."""
        config = PyOpenColorIO.GetCurrentConfig()
        working = active_working_space(config)
        working_label = working.name if isinstance(working, WorkingSpace) else working
        view = viewed(scene)
        with located.override:
            composited = COMPOSITED.holds(bpy.context)
            depsgraph_outcome = typed(bpy.types.Depsgraph, located.window.view_layer, located.window.view_layer.depsgraph)
        entries = AutoExposure.viewport_entries(identity, scene) if composited else ()
        use_color_management = bool(entries)
        inverse_outcome: Outcome[Option[PyOpenColorIO.CPUProcessor]] = (
            Sampling.of(config, scene, entries, Some(view)).map(lambda request: INVERSES[identity].value(scene.session_uid, request)) if entries else Ok(NOTHING)
        )
        compensation_outcome: Outcome[float] = gain(identity, scene, enabled=Enabled.PREVIEW).map(lambda stops: math.exp2(-stops)) if composited else Ok(1.0)
        scale = min(1.0, DEFAULT_FALLBACK_SIDE / max(1, region.width, region.height))
        width, height = max(1, round(region.width * scale)), max(1, round(region.height * scale))

        def reduced(depsgraph: bpy.types.Depsgraph, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, weights: tuple[float, float, float]) -> Outcome[Option[CachedMeter]]:
            if entries and inverse.is_none():
                return Ok(NOTHING)

            def scored(hist: LuminanceHistogram) -> Outcome[Option[CachedMeter]]:
                return mapped_bin_luminance(config, hist, view=view, inverse=inverse, compensation=compensation, luma_weights=weights).map(
                    lambda mapped: histogram_stops(hist, metering.low, metering.high, bin_luminance=mapped.to_optional()).map(
                        lambda stops: CachedMeter(stops=stops + metering.bias, used_compute=hist.used_compute, working_space=working_label)
                    )
                )

            return (
                viewport_projection(scene, space, view_3d, depsgraph, (width, height))
                .map(lambda proj: crop_projection(proj, metering.meter.region))
                .bind(
                    lambda proj: OFFSCREENS[identity].draw_view3d(
                        width, height, located, scene, located.window.view_layer, proj, pixel_format="RGBA16F", do_color_management=use_color_management, draw_overlays=False
                    )
                )
                .bind(lambda texture: LUMINANCE_REDUCERS[identity].reduce(texture, luma_weights=weights))
                .bind(scored)
            )

        return combined(
            lambda depsgraph, inverse, compensation, weights: (depsgraph, inverse, compensation, weights),
            depsgraph_outcome,
            inverse_outcome,
            compensation_outcome,
            working_luma_weights(config, working, view, apply_white_balance=not use_color_management),
        ).bind(lambda parts: reduced(*parts))

    @staticmethod
    def record_reading(
        identity: Identity,
        handle: Handle[bpy.types.Scene],
        metering: Metering,
        measured: Option[CachedMeter],
        step: Callable[[Handle[bpy.types.Scene], object], None],
        confirm: Callable[[Handle[bpy.types.Scene], AreaRef, int], None],
        area_ref: AreaRef,
        *,
        confirm_budget: int,
    ) -> Outcome[None]:
        """Updates cached HUD EV and agreed exposure readings, deferring a step on agreement or one bounded confirmation."""
        readings, huds = READINGS[identity], HUD_READINGS[identity]
        match measured:
            case Some(reading):
                prior_hud = huds.get(handle)
                huds[handle] = reading
                hud_changed = prior_hud is None or abs(prior_hud.stops - reading.stops) > 1e-3 or prior_hud.working_space != reading.working_space
                match readings.get(handle):
                    case (_, prior) if abs(reading.stops - prior) <= metering.follow.tolerance:
                        readings[handle] = (token := object()), reading.stops
                        step(handle, token)
                    case _:
                        readings[handle] = object(), reading.stops
                        if confirm_budget > 0:
                            confirm(handle, area_ref, confirm_budget - 1)
                return SIGNAL[identity].fired(changed=hud_changed)
            case _:
                readings.pop(handle, None)
                removed = huds.pop(handle, None) is not None
                return SIGNAL[identity].fired(changed=removed)

    @staticmethod
    def evaluate_viewport(
        identity: Identity,
        step: Callable[[Handle[bpy.types.Scene], object], None],
        confirm: Callable[[Handle[bpy.types.Scene], AreaRef, int], None],
        handle: Handle[bpy.types.Scene],
        area_ref: AreaRef,
        confirm_budget: int,
    ) -> Outcome[Option[str]]:
        """Runs one debounced off-draw GPU reduction for `area_ref` when its dirty digest changed or confirms an unagreed reading."""

        def evaluated(scene: bpy.types.Scene, metering: Metering) -> Outcome[Option[str]]:
            if not metering.use_follow or scene.session_uid in INTERMEDIATES[identity]:
                return Ok(NOTHING)
            key = (scene.session_uid, area_ref)
            PENDING_DIGESTS[identity].pop(key, None)
            match Located.resolve(area_ref):
                case Some(located) if located.window.scene == scene and VIEWPORTS.matches(located.area):
                    region = next((item for item in located.area.regions if item.type == "WINDOW"), None)
                    space = located.area.spaces.active
                    match space, region, region.data if region is not None else None:
                        case bpy.types.SpaceView3D() as view_space, bpy.types.Region() as win_region, bpy.types.RegionView3D() as view_3d:
                            digest = viewport_digest(scene, view_space, view_3d, win_region, metering)
                            if confirm_budget > 0 and DIGESTS[identity].get(key) == digest:
                                return Ok(NOTHING)
                            targeted = msgspec.structs.replace(located, region=Some(win_region))
                            return (
                                AutoExposure
                                .measure_viewport(identity, scene, targeted, view_space, win_region, view_3d, metering)
                                .bind(
                                    lambda measured: (
                                        DIGESTS[identity].__setitem__(key, digest),
                                        AutoExposure.record_reading(identity, handle, metering, measured, step, confirm, area_ref, confirm_budget=confirm_budget),
                                    )[1]
                                )
                                .map(lambda _: NOTHING)
                            )
                        case _:
                            return Ok(NOTHING)
                case _:
                    return Ok(NOTHING)

        return handle.resolve().bind(lambda scene: AutoExposure.attachment.read(identity, scene).bind(partial(evaluated, scene)))

    @staticmethod
    def evaluate_scene(
        identity: Identity, step: Callable[[Handle[bpy.types.Scene], object], None], confirm: Callable[[Handle[bpy.types.Scene], AreaRef, int], None], handle: Handle[bpy.types.Scene]
    ) -> Outcome[Option[str]]:
        """Evaluates the largest followed 3D viewport showing `handle`'s scene when dirty."""

        def evaluated(scene: bpy.types.Scene, metering: Metering) -> Outcome[Option[str]]:
            if not metering.use_follow or scene.session_uid in INTERMEDIATES[identity]:
                return Ok(NOTHING)
            windows = (window for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows if window.scene == scene)
            match next(iter(VIEWPORTS.located(windows)), None):
                case Located() as at:
                    return at.ref.map(lambda ref: AutoExposure.evaluate_viewport(identity, step, confirm, handle, ref, 1)).default_value(Ok(NOTHING))
                case _:
                    return Ok(NOTHING)

        return handle.resolve().bind(lambda scene: AutoExposure.attachment.read(identity, scene).bind(partial(evaluated, scene)))

    # --- [HUD_OVERLAY]

    @staticmethod
    def hud_read(identity: Identity, schedule_viewport: Callable[[Handle[bpy.types.Scene], AreaRef, int], None], _metrics: Metrics) -> Outcome[Option[MeterHud]]:
        """Reads cached EV/reticle state for `POST_PIXEL` drawing and queues a debounced reduction only when the viewport matrix digest changes."""
        match bpy.context.scene, bpy.context.window, bpy.context.area, bpy.context.region, bpy.context.space_data, bpy.context.region_data:
            case (
                bpy.types.Scene() as scene,
                bpy.types.Window() as window,
                bpy.types.Area() as area,
                bpy.types.Region() as region,
                bpy.types.SpaceView3D() as space,
                bpy.types.RegionView3D() as view_3d,
            ):
                handle = Handle.of(scene)

                def read_hud(metering: Metering) -> Option[MeterHud]:
                    if not metering.use_follow:
                        return NOTHING
                    match AreaRef.of(window, area):
                        case Some(area_ref):
                            key = (scene.session_uid, area_ref)
                            digest = viewport_digest(scene, space, view_3d, region, metering)
                            if DIGESTS[identity].get(key) != digest and PENDING_DIGESTS[identity].get(key) != digest:
                                PENDING_DIGESTS[identity][key] = digest
                                schedule_viewport(handle, area_ref, 1)
                        case _:
                            pass
                    box = Some(FrameBox.bounding(numpy.asarray(metering.region, dtype=numpy.float64).reshape(2, 2))) if metering.use_region else NOTHING
                    return Some(MeterHud(reading=option.of_optional(HUD_READINGS[identity].get(handle)), region=box))

                return AutoExposure.attachment.read(identity, scene).map(read_hud)
            case _:
                return Ok(NOTHING)

    @staticmethod
    def hud_drawn(state: MeterHud, canvas: Canvas) -> None:
        """Draws only the cached center/region reticle and cached EV readout in `POST_PIXEL` with zero readback."""
        extent, metrics = canvas.extent, canvas.metrics
        center_x, center_y = state.region.map(lambda box: (extent.x + 0.5 * (box.left + box.right) * extent.width, extent.y + 0.5 * (box.bottom + box.top) * extent.height)).default_value(
            extent.center
        )
        arm = float(metrics.scaled(10.0))
        lines = canvas.lines(1.25)
        with Canvas.mapped(Rect(x=center_x, y=center_y, width=arm, height=arm)):
            draw_batch(reticle_batch(), configured(lines, partial(lines[0].uniform_float, "color", RETICLE_COLOR)))
        match state.reading:
            case Some(reading):
                text = f"EV {reading.stops:+.2f}"
                font_size = float(metrics.scaled(10.0))
                style = FontStyle(size=font_size, align=Align.START)
                text_w, text_h = canvas.measured(text, style)
                pad_x, pad_y = float(metrics.scaled(6.0)), float(metrics.scaled(4.0))
                inset = float(metrics.margin)
                pill = Rect(x=extent.x + inset, y=extent.y + inset, width=text_w + 2.0 * pad_x, height=text_h + 2.0 * pad_y)
                canvas.frame(pill, HUD_BG, HUD_EDGE, float(metrics.scaled(3.0)))
                canvas.label(text, (pill.x + pad_x, pill.y + pad_y), HUD_TEXT, style)
            case _:
                return

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds event-driven debounced GPU viewport metering (0% idle), cached `POST_PIXEL` HUD, lattice sampling, and meter region handles."""

        def read_region(context: bpy.types.Context) -> Outcome[Option[FrameQuad]]:
            return (
                root_in(bpy.types.Scene, context)
                .map(
                    lambda scene: self.attachment.read(identity, scene).map(
                        lambda metering: Some(FrameBox.bounding(numpy.asarray(metering.region, dtype=numpy.float64).reshape(2, 2))).filter(lambda _: metering.use_region).map(FrameQuad.of_box)
                    )
                )
                .default_value(Ok(NOTHING))
            )

        def write_region(context: bpy.types.Context, quad: FrameQuad) -> Outcome[None]:
            return rooted(bpy.types.Scene, context).bind(lambda scene: write_meter_region(identity, scene, FrameBox.bounding(numpy.asarray(quad.corners, dtype=numpy.float64))))

        def cleared() -> Outcome[None]:
            READINGS[identity].clear()
            HUD_READINGS[identity].clear()
            DIGESTS[identity].clear()
            PENDING_DIGESTS[identity].clear()
            return SIGNAL[identity].fired()

        def framed_pre(scene: bpy.types.Scene) -> Outcome[None]:
            handle = Handle.of(scene)
            READINGS[identity].pop(handle, None)
            seq.iter(partial(delitem, DIGESTS[identity]))(tuple(key for key in DIGESTS[identity] if key[0] == scene.session_uid))
            return Ok(None)

        with (
            identity.scheduler.deferred(partial(self.stepped, identity)) as step,
            Scheduler(identity.telemetry.logged, min_interval=METER_DEBOUNCE) as meter_scheduler,
            Latest.invalidating(identity, INVERSES, lambda request, _scene: not request.cached, SIGNAL[identity].fired) as lifecycle,
        ):
            schedule_viewport_ref: list[Callable[[Handle[bpy.types.Scene], AreaRef, int], None]] = []

            def confirm_viewport(handle: Handle[bpy.types.Scene], area_ref: AreaRef, confirm_budget: int) -> None:
                seq.iter(lambda call: call(handle, area_ref, confirm_budget))(schedule_viewport_ref)

            with (
                meter_scheduler.deferred(partial(self.evaluate_viewport, identity, step, confirm_viewport)) as schedule_viewport,
                meter_scheduler.deferred(partial(self.evaluate_scene, identity, step, confirm_viewport)) as schedule_scene,
            ):
                schedule_viewport_ref.append(schedule_viewport)

                def on_scene(scene: bpy.types.Scene, *_ignored: object) -> Outcome[None]:
                    if scene.session_uid in INTERMEDIATES[identity]:
                        return Ok(None)
                    return self.attachment.read(identity, scene).map(lambda metering: schedule_scene(Handle.of(scene)) if metering.use_follow else None)

                def on_settings_change() -> Outcome[None]:
                    def queued(located: tuple[Located, ...]) -> None:
                        seq.iter(lambda scene: schedule_scene(Handle.of(scene)))(dict.fromkeys(at.window.scene for at in located))

                    return AutoExposure.followed(identity, bpy.context).map(queued)

                yield self.attachment.bound(identity).map(
                    lambda attached: (
                        *lifecycle,
                        meter_exposure,
                        READ,
                        PreviewScene(),
                        PreviewFeed(feed=self.jobs),
                        DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), on_scene)),
                        SceneHandler(handlers=bpy.app.handlers.frame_change_pre, body=framed_pre),
                        SceneHandler(handlers=bpy.app.handlers.frame_change_post, body=on_scene),
                        *(FileHandlerHook(handlers=event, body=lambda _: cleared()) for event in (bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
                        *(Subscription(owner=attached.form, setting=attached.form.bl_rna.properties[name], body=on_settings_change) for name in annotated(Metering)),
                        *(
                            Subscription(owner=bpy.types.ColorManagedViewSettings, setting=bpy.types.ColorManagedViewSettings.bl_rna.properties[name], body=on_settings_change)
                            for name in ("view_transform", "look", "exposure", "gamma", "use_white_balance", "white_balance_temperature", "white_balance_tint", "use_curve_mapping")
                        ),
                        Subscription(owner=bpy.types.ColorManagedDisplaySettings, setting=bpy.types.ColorManagedDisplaySettings.bl_rna.properties["display_device"], body=on_settings_change),
                        *(Subscription(owner=bpy.types.View3DShading, setting=bpy.types.View3DShading.bl_rna.properties[name], body=on_settings_change) for name in ("type", "use_compositor")),
                        Overlay[MeterHud](
                            drawing=Drawing(area=VIEWPORTS, part=DrawingPart(read=partial(self.hud_read, identity, schedule_viewport), drawn=self.hud_drawn), refreshes=(SIGNAL[identity],))
                        ),
                        FrameRegion(key="meter_region", read=read_region, write=write_region, bounds=Some(FrameBox())),
                    )
                )


# --- [OPERATIONS_COMMANDS] --------------------------------------------------------------


@Operator.of(Empty, condition=Some(Job(kind="RENDER")), options=frozenset())
def meter_exposure(call: Call[Empty]) -> Outcome[Answer]:
    """Meter the Exposure entry input and write absolute stops."""
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(
            lambda scene: (
                option
                .of_optional(next(exposure.entries(call.identity, scene), None))
                .to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=exposure.kind))
                .bind(lambda held: READ.entering(call.identity, scene, held, AutoExposure.consumed))
            )
        )
        .map(lambda _: Done(notes=(("INFO", "Metering exposure entry input"),)))
    )


def pick_meter_region(call: Call[Picked], box: FrameBox) -> Outcome[Answer]:
    """Meter the next frame over the picked square."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: write_meter_region(call.identity, scene, box)).map(lambda _: Done(notes=(("INFO", "Metering picked region"),)))


def write_meter_region(identity: Identity, scene: bpy.types.Scene, box: FrameBox) -> Outcome[None]:
    """Writes a normalized box into the scene meter with the region enabled."""
    return AutoExposure.attachment.read(identity, scene).bind(lambda metering: assigned(metering, {("use_region",): True, ("region",): (box.left, box.bottom, box.right, box.top)}))


# --- [COMPOSITION] ----------------------------------------------------------------------

meter_pick: Final = picking("CROSSHAIR", Picked, pick_meter_region)
meter: Final = Section(
    key=AutoExposure.attachment.key,
    title=Some("Exposure Meter"),
    rows=(OperatorButton(target=meter_pick), OperatorButton(target=meter_exposure)),
    store=Some(Store(attachment=AutoExposure.attachment)),
)
rows: Final = (
    AutoExposure(),
    Tools(
        space="IMAGE_EDITOR",
        mode=Some("VIEW"),
        tools=(Tool(key="meter", operator=meter_pick, icon="ops.generic.select_box", bindings=((Chord(type=Button.SELECT), Placement(meter_pick)),)),),
        separator=True,
    ),
    Panel(section=meter, at=Child(parent=RENDER_PT_color_management)),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AutoExposure", "CachedMeter", "Follow", "MeterHud", "Metering", "ViewportDigest", "histogram_stops", "meter", "meter_exposure", "rows"]
