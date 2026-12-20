"""Meter exposure from a render input or a live 3D viewport."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from functools import cache, partial
from itertools import chain
import math
from typing import Annotated, ClassVar, Final

from bl_ui.properties_render import RENDER_PT_color_management
import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done
from rasm.addons.input.keymaps import Button, Chord
from rasm.addons.lifecycle.callbacks import DepsgraphHandler, FileHandlerHook, SceneHandler, Subscription
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.lifecycle.scheduler import Scheduler
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.inputs import entered, entry_value, path_key
from rasm.compositing.effects.installation import CompositorEffect
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.datablocks.evaluation.updates import updated
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.rna.conditions import Job, Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import root_in, rooted
from rasm.datablocks.rna.values import converted_value
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.controls import Control
from rasm.editors.drawing.fonts import FontStyle
from rasm.editors.drawing.handlers import Overlay, Signal
from rasm.editors.drawing.luminance import DEFAULT_FALLBACK_SIDE, LUMINANCE_REDUCERS, LuminanceHistogram
from rasm.editors.drawing.offscreen import Offscreen, OFFSCREENS
from rasm.editors.drawing.programs import programs
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.drawing.state import draw_batch
from rasm.editors.elements.panels import Child, Panel
from rasm.editors.elements.tools import Tool, Tools
from rasm.editors.images.regions import FrameRegion, Picked, picking, QuadEdit
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.editors.layout.text import Label
from rasm.editors.resources.theme import display_color, Metrics, Spacing
from rasm.editors.screens.areas import AreaQuery, AreaRef, Located
from rasm.image_data.color.views import viewed, working_space
from rasm.rasters.analysis.metering import Meter, Samples
from rasm.rasters.color.colorimetry import bradford_matrix
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import basis, GRAY, processor, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.images import ImageFile
from rasm.rasters.geometry.frames import Quad, Region
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason, typed
from rasm.render_sessions.capture.results import INTERMEDIATES
from rasm.render_sessions.editors.viewers import READ
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.revisions import PreviewState, REVISIONS
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.previews.sampling import Sampling
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue
from rasm.scene_editing.cameras.projection import CameraProjection
from rasm.scene_editing.viewport.capture import capture_projection, viewport_texture

from ..catalog import effect_chain
from ..effects.grade.exposure import exposure, gain, STOPS

# --- [CONSTANTS] ------------------------------------------------------------------------

VIEWPORTS: Final = AreaQuery(
    space=bpy.types.SpaceView3D,
    shows=Some(Setting(descriptor=Descriptor(root=bpy.types.SpaceView3D, owner=("shading",), prop=bpy.types.View3DShading.bl_rna.properties["type"]), accepted=("MATERIAL", "RENDERED"))),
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
    def bounds(self) -> Option[Region]:
        """Normalizes the stored corners when the region is enabled."""
        return Some(Region.bounding(numpy.asarray(self.region, dtype=numpy.float64).reshape(2, 2))) if self.use_region else NOTHING

    @property
    def meter(self) -> Meter:
        """Luminance meter covering the whole frame while the region is off."""
        return Meter(low=self.low, high=self.high, center_weight=self.center, region=self.bounds.default_value(Region()))


class ViewportDigest(msgspec.Struct, frozen=True, kw_only=True):
    """Scene revision, camera matrices, shading mode, and meter settings."""

    fingerprint: PreviewState
    layer: int
    shading: str
    compositor: str
    perspective: str
    view_matrix: tuple[tuple[float, ...], ...]
    window_matrix: tuple[tuple[float, ...], ...]
    size: tuple[int, int]
    meter_state: tuple[Meter, float]


class Viewport(msgspec.Struct, frozen=True, kw_only=True):
    """Native viewport and the exact window region providing its projection."""

    at: Located
    ref: AreaRef
    space: bpy.types.SpaceView3D
    region: bpy.types.Region
    projection: bpy.types.RegionView3D

    @classmethod
    def of(cls, at: Located) -> Option["Viewport"]:
        """Reads the region and projection from a live viewport."""
        match at.area.spaces.active, at.region:
            case bpy.types.SpaceView3D() as space, Some(bpy.types.Region(type="WINDOW", data=bpy.types.RegionView3D() as view) as region) if VIEWPORTS.matches(at.area):
                return at.ref.map(lambda ref: cls(at=at, ref=ref, space=space, region=region, projection=view))
            case _:
                return NOTHING

    @property
    def target(self) -> tuple[AreaRef, int]:
        """Addresses this viewport's exact region, including in Quad View."""
        return self.ref, self.region.as_pointer()

    @property
    def composited(self) -> bool:
        """Whether native shading enables the compositor for this region."""
        mode = self.space.shading.use_compositor
        return mode == "ALWAYS" or (mode == "CAMERA" and self.projection.view_perspective == "CAMERA")

    @property
    def surface(self) -> Offscreen:
        """Preserves viewport aspect ratio within the luminance sample size."""
        width, height = self.region.width, self.region.height
        scale = min(1.0, DEFAULT_FALLBACK_SIDE / max(1, width, height))
        return Offscreen(width=max(1, round(width * scale)), height=max(1, round(height * scale)), format="RGBA16F")

    def digest(self, identity: Identity, meter: Meter, bias: float) -> ViewportDigest:
        """Captures the scene revision, native projection and meter settings."""
        return ViewportDigest(
            fingerprint=REVISIONS[identity].fingerprint(self.at.window.scene),
            layer=self.at.window.view_layer.as_pointer(),
            shading=self.space.shading.type,
            compositor=self.space.shading.use_compositor,
            perspective=self.projection.view_perspective,
            view_matrix=matrix_rows(self.projection.view_matrix),
            window_matrix=matrix_rows(self.projection.window_matrix),
            size=(self.region.width, self.region.height),
            meter_state=(meter, bias),
        )


class Reading(msgspec.Struct, frozen=True):
    """PreviewCache visible measurement and generation eligible for agreement."""

    stops: float
    token: object | None
    source: tuple[AreaRef, int] | None = None


class Observation(msgspec.Struct, frozen=True, eq=False):
    """One viewport sample request, identified by its generation."""

    scene: Handle[bpy.types.Scene]
    target: tuple[AreaRef, int]
    digest: ViewportDigest
    confirmation: bool = False

    @property
    def key(self) -> tuple[int, tuple[AreaRef, int]]:
        return self.scene.uid, self.target

    def needed(self, identity: Identity) -> bool:
        key = self.key
        held = PENDING[identity].get(key)
        return self.digest != DIGESTS[identity].get(key) and (held is None or held.digest != self.digest)


# --- [STATE] ----------------------------------------------------------------------------

INVERSES: Final = Resource[PreviewCache[int, Sampling, PyOpenColorIO.CPUProcessor]](made=lambda _identity: nullcontext(PreviewCache()))
READINGS: Final = Resource[dict[Handle[bpy.types.Scene], Reading]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _readings: {}))
SIGNAL: Final = Resource[Signal](made=lambda _identity: nullcontext(Signal()))
DIGESTS: Final = Resource[dict[tuple[int, tuple[AreaRef, int]], ViewportDigest]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))
PENDING: Final = Resource[dict[tuple[int, tuple[AreaRef, int]], Observation]](made=lambda _identity: nullcontext({}), renewed=Some(lambda _held: {}))


# --- [OPERATIONS] -----------------------------------------------------------------------


def working_luma_weights(config: PyOpenColorIO.Config, working: WorkingSpace | str, view: DisplayView, *, apply_white_balance: bool) -> Outcome[tuple[float, float, float]]:
    """Computes working-space luminance weights, folding Bradford chromatic adaptation when `use_white_balance` is active."""
    white = view.white_balance if apply_white_balance else None

    def weights(matrix: NDArray[numpy.float64]) -> tuple[float, float, float]:
        y = matrix[1] if white is None else bradford_matrix(white.xyz, matrix.sum(axis=1))[1] @ matrix
        return float(y[0]), float(y[1]), float(y[2])

    return basis(config, working).map(weights)


def histogram_stops(histogram: LuminanceHistogram, meter: Meter, log_luminance: NDArray[numpy.float64], /) -> Option[float]:
    """Applies percentile trims and center weighting to a log-luminance histogram."""
    counts = histogram.counts
    cumulative = numpy.cumsum(counts, dtype=numpy.float64)
    total = float(cumulative[-1])
    if not total:
        return NOTHING

    lo, hi = sorted((meter.low * total / 100.0, meter.high * total / 100.0))
    start = min(math.floor(lo), int(total) - 1)
    stop = max(math.ceil(hi), start + 1)
    kept = numpy.clip(numpy.minimum(cumulative, stop) - numpy.maximum(cumulative - counts, start), 0.0, None)
    middle = histogram.center_counts
    center_share = 1.0 if middle is None else numpy.divide(middle, counts, out=numpy.zeros_like(kept), where=counts > 0)
    weights = kept * (1.0 - meter.center_weight * (1.0 - center_share))
    return Some(weights).filter(lambda found: bool(found.any())).map(lambda found: math.log2(GRAY) - float(numpy.average(log_luminance, weights=found)))


def log_luminance(
    histogram: LuminanceHistogram, *, view: DisplayView, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, weights: tuple[float, float, float]
) -> Outcome[NDArray[numpy.float64]]:
    """Converts viewport histogram bins to luminance stops before the compositor's exposure adjustment."""
    step = (histogram.max_log_luma - histogram.min_log_luma) / histogram.counts.size
    centers = histogram.min_log_luma + (numpy.arange(histogram.counts.size, dtype=numpy.float64) + 0.5) * step

    def mapped(cpu: PyOpenColorIO.CPUProcessor) -> NDArray[numpy.float64]:
        neutral = numpy.broadcast_to(numpy.exp2(centers)[:, None], (centers.size, len(weights))).astype(numpy.float32)
        luminance = numpy.matmul(applied(cpu, neutral), weights, dtype=numpy.float64) * compensation
        return numpy.asarray(numpy.log2(numpy.maximum(luminance, Samples.floor)), dtype=numpy.float64)

    match inverse, view.curve_lut:
        case Some(cpu), _:
            return Ok(mapped(cpu))
        case _, numpy.ndarray():
            return view.curve_processor().map(lambda proc: mapped(proc.getDefaultCPUProcessor()))
        case _:
            return Ok(centers + math.log2(compensation))


@cache
def reticle_batch() -> gpu.types.GPUBatch:
    """Builds the crosshair marking the center of the measured region."""
    segments = ((-1.0, 0.0), (-0.3, 0.0), (0.3, 0.0), (1.0, 0.0), (0.0, -1.0), (0.0, -0.3), (0.0, 0.3), (0.0, 1.0))
    return batch_for_shader(gpu.shader.from_builtin("POLYLINE_UNIFORM_COLOR"), "LINES", {"pos": segments})


def schedule_observation(identity: Identity, schedule: Callable[[Observation], None], observation: Observation, /) -> None:
    PENDING[identity][observation.key] = observation
    schedule(observation)


def discard_meter_demand(identity: Identity, request: Handle[bpy.types.Scene] | Observation, /) -> None:
    if isinstance(request, Observation) and (pending := PENDING[identity]).get(request.key) is request:
        del pending[request.key]


def forget_measurements(identity: Identity, scene: Handle[bpy.types.Scene] | None = None) -> None:
    """Expires samples and pending agreement while keeping their visible readings."""
    readings = READINGS[identity]
    for samples in (DIGESTS[identity], PENDING[identity]):
        seq.iter(samples.__delitem__)(tuple(key for key in samples if scene is None or key[0] == scene.uid))
    readings.update((key, msgspec.structs.replace(reading, token=None)) for key, reading in readings.items() if scene is None or key == scene)


# --- [SERVICES] -------------------------------------------------------------------------


class AutoExposure(msgspec.Struct, frozen=True, kw_only=True):
    """Meter an Exposure entry's input or follow viewport exposure for its scene."""

    # --- [STATE]

    attachment: ClassVar[Attachment[Metering]] = Attachment(key="auto_exposure", form=Metering, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (
        attachment,
        READINGS,
        SIGNAL,
        DIGESTS,
        PENDING,
        INTERMEDIATES,
        OFFSCREENS,
        LUMINANCE_REDUCERS,
        PreviewQueue(),
        programs(reticle_batch.cache_clear),
    )

    # --- [EXPOSURE]

    @staticmethod
    def consumed(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
        """Writes the working-space stops metered from the entry's input plus bias into the entry, naming the undo step on a change."""
        config = PyOpenColorIO.GetCurrentConfig()

        def kept(metering: Metering) -> Outcome[Option[str]]:
            return (
                metering.meter
                .stops(config, file.pixels, working=file.colorspace)
                .bind(lambda measured: measured.map(lambda stops: entered(identity, entry, {path_key(STOPS): stops + metering.bias})).default_value(Ok(False)))
                .map(lambda changed: Some(bpy.path.display_name(meter_exposure.key)) if changed else NOTHING)
            )

        return AutoExposure.attachment.read(identity, scene).bind(kept)

    @staticmethod
    def stepped(identity: Identity, handle: Handle[bpy.types.Scene], token: object) -> Outcome[Option[str]]:
        """Moves the shown chain gain toward its current agreed target while viewport following remains enabled."""

        def nudge(entry: bpy.types.SceneCompositorEffect, offset: float, /) -> Outcome[Option[str]]:
            return (
                entry_value(identity, entry, STOPS)
                .bind(lambda held: converted_value(held, float, STOPS.key))
                .bind(lambda stops: entered(identity, entry, {path_key(STOPS): stops + offset}).map(lambda _: NOTHING))
            )

        def move(scene: bpy.types.Scene, metering: Metering) -> Outcome[Option[str]]:
            entry = next((held for held in exposure.entries(identity, scene) if held.enable_for_preview), None)
            match metering.use_follow, entry:
                case True, bpy.types.SceneCompositorEffect():
                    follow = metering.follow
                    return gain(identity, scene, enabled=Enabled.PREVIEW).bind(lambda current: nudge(entry, follow.speed * (target - current)) if abs(target - current) > follow.band else Ok(NOTHING))
                case _:
                    return Ok(NOTHING)

        match READINGS[identity].get(handle):
            case Reading(stops=target, token=held) if held is token:
                return handle.resolve().bind(lambda scene: AutoExposure.attachment.read(identity, scene).bind(partial(move, scene)))
            case _:
                return Ok(NOTHING)

    # --- [FORMATION]

    @staticmethod
    def viewport_entries(identity: Identity, scene: bpy.types.Scene) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        """Returns preview-enabled pointwise entries other than Exposure, which a lattice samples as the composited viewport's formation."""

        def supported(row: CompositorEffect, /) -> bool:
            return row is not exposure and row.pointwise

        return tuple(entry for entry in scene.compositor_effects if entry.enable_for_preview and effect_chain.rows.row(identity, entry).filter(supported).is_some())

    @staticmethod
    def inverted(identity: Identity, request: Sampling, token: object) -> Outcome[None]:
        """Samples the requested formation, publishes its inverse while wanted, and refreshes viewport following."""
        lattice = Lattice(shaper=Logarithmic())

        def publish(built: PyOpenColorIO.Processor) -> Outcome[None]:
            changed = INVERSES[identity].published(request.scene.uid, token, built.getDefaultCPUProcessor())
            if changed:
                forget_measurements(identity, request.scene)
            return SIGNAL[identity].fired(changed=changed)

        return (
            lattice
            .samples()
            .bind(partial(request.sampled, identity))
            .bind(lambda formed: processor(request.config, PyOpenColorIO.GroupTransform([lattice.transform(formed)], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
            .bind(publish)
        )

    @staticmethod
    def followed(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Viewport, ...]]:
        """Returns rendered viewports of the context's windows following exposure, native query order retained and each scene read once."""
        located = VIEWPORTS.located(window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
        scenes = tuple(dict.fromkeys(at.window.scene for at in located))
        return (
            accumulated(AutoExposure.attachment.read(identity, scene).map(lambda settings: settings.use_follow) for scene in scenes)
            .map(lambda following: frozenset(scene for scene, on in zip(scenes, following, strict=True) if on))
            .map(
                lambda following: tuple(
                    viewport
                    for at in located
                    if at.window.scene in following
                    for region in at.area.regions
                    if region.type == "WINDOW"
                    for viewport in Viewport.of(msgspec.structs.replace(at, region=Some(region))).to_list()
                )
            )
        )

    @staticmethod
    def jobs(identity: Identity, context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Returns lattice sampling per followed window scene whose formation inverse is absent."""
        inverses, config = INVERSES[identity], PyOpenColorIO.GetCurrentConfig()

        def queued(request: Sampling) -> tuple[PreviewJob, ...]:
            _, token, cached = inverses.wanting(request.scene.uid, request, same=lambda prior, wanted: prior == wanted and wanted.cached)
            return () if cached.is_some() else (PreviewJob(place=request.scene.uid, key=token, rank=PreviewPriority.SHOWN, run=partial(AutoExposure.inverted, identity, request, token)),)

        def wanted(viewports: tuple[Viewport, ...]) -> Outcome[tuple[PreviewJob, ...]]:
            live = {(view.at.window.scene.session_uid, view.target) for view in viewports}
            for samples in (DIGESTS[identity], PENDING[identity]):
                seq.iter(samples.__delitem__)(samples.keys() - live)
            readings = READINGS[identity]
            seq.iter(readings.__delitem__)(readings.keys() - {Handle.of(view.at.window.scene) for view in viewports})

            sources = dict.fromkeys(view.at.window.scene for view in viewports if view.composited)
            active = {scene: entries for scene in sources if (entries := AutoExposure.viewport_entries(identity, scene))}
            sampled = {Handle.of(scene) for scene in active}

            def planned(_: None) -> Outcome[tuple[PreviewJob, ...]]:
                requests = (Sampling.of(config, scene, entries, Some(viewed(scene))).map(queued) for scene, entries in active.items())
                return accumulated(requests).map(lambda batches: tuple(chain.from_iterable(batches)))

            return SIGNAL[identity].fired(changed=inverses.cleared(lambda request: request.scene not in sampled)).bind(planned)

        return AutoExposure.followed(identity, context).bind(wanted)

    # --- [VIEWPORT_REDUCTION]

    @staticmethod
    def measure_viewport(identity: Identity, viewport: Viewport, meter: Meter) -> Outcome[Option[float] | None]:
        """Lends the offscreen viewport to the luminance reducer before reading exposure."""
        at, scene = viewport.at, viewport.at.window.scene
        config = PyOpenColorIO.GetCurrentConfig()
        view, surface = viewed(scene), viewport.surface
        composited = viewport.composited
        entries = AutoExposure.viewport_entries(identity, scene) if composited else ()
        managed = bool(entries)
        with at.override:
            graph = typed(bpy.types.Depsgraph, at.window.view_layer, at.window.view_layer.depsgraph)

        def capture(depsgraph: bpy.types.Depsgraph, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, weights: tuple[float, float, float]) -> Outcome[Option[float] | None]:
            if managed and inverse.is_none():
                return Ok(None)

            middle = meter.middle.window if meter.center_weight else None
            reducer = LUMINANCE_REDUCERS[identity]

            reduce = partial(reducer.reduce, luma_weights=weights, middle=middle)

            def captured(projection: CameraProjection) -> Outcome[LuminanceHistogram]:
                return viewport_texture(OFFSCREENS[identity], surface, at, projection, reduce, do_color_management=managed)

            def score(histogram: LuminanceHistogram) -> Outcome[Option[float]]:
                return log_luminance(histogram, view=view, inverse=inverse, compensation=compensation, weights=weights).map(partial(histogram_stops, histogram, meter))

            return capture_projection(scene, viewport.space, viewport.projection, depsgraph, (surface.width, surface.height), region=meter.region).bind(captured).bind(score)

        inverse = Sampling.of(config, scene, entries, Some(view)).map(lambda request: INVERSES[identity].value(scene.session_uid, request)) if managed else Ok(NOTHING)
        compensation = gain(identity, scene, enabled=Enabled.PREVIEW).map(lambda stops: math.exp2(-stops)) if composited else Ok(1.0)
        return joined(capture, graph, inverse, compensation, working_luma_weights(config, working_space(), view, apply_white_balance=not managed))

    @staticmethod
    def record_reading(
        identity: Identity,
        handle: Handle[bpy.types.Scene],
        metering: Metering,
        measured: Option[float],
        step: Callable[[object], None],
        confirm: Callable[[], None] | None,
        *,
        source: tuple[AreaRef, int] | None = None,
    ) -> Outcome[None]:
        """Updates cached HUD EV and agreed exposure readings, deferring a step on agreement or one bounded confirmation."""
        readings = READINGS[identity]
        previous = readings.get(handle)
        match measured:
            case Some(stops):
                token = object()
                readings[handle] = Reading(stops, token, source)
                match previous:
                    case Reading(stops=prior, token=held, source=region) if held is not None and region == source and abs(stops - prior) <= metering.follow.tolerance:
                        step(token)
                    case _ if confirm is not None:
                        confirm()
                    case _:
                        pass
                return SIGNAL[identity].fired(changed=previous is None or abs(previous.stops - stops) > 1e-3)
            case _ if previous is not None and previous.source == source:
                readings.pop(handle, None)
                return SIGNAL[identity].fired()
            case _:
                return Ok(None)

    @staticmethod
    def evaluate_viewport(
        identity: Identity, step: Callable[[Handle[bpy.types.Scene], object], None], schedule: Callable[[Observation], None], request: Handle[bpy.types.Scene] | Observation
    ) -> Outcome[Option[str]]:
        """Measures a changed viewport or confirms an unagreed reading once."""
        handle = request.scene if isinstance(request, Observation) else request

        def target(scene: bpy.types.Scene) -> Option[Viewport]:
            if isinstance(request, Observation):
                ref, address = request.target
                return Located.resolve(ref, region_address=address).bind(Viewport.of).filter(lambda view: (view.target, view.at.window.scene) == (request.target, scene))
            windows = (window for manager in bpy.data.window_managers for window in manager.windows if window.scene == scene)
            return VIEWPORTS.first(windows).bind(Located.within).to_option().bind(Viewport.of)

        def sampled(metering: Metering, viewport: Viewport) -> Outcome[None]:
            meter, bias = metering.meter, metering.bias
            observation = Observation(handle, viewport.target, viewport.digest(identity, meter, bias))
            key, digest = observation.key, observation.digest
            pending = PENDING[identity]
            match request:
                case Observation():
                    needed = pending.get(key) is request
                case Handle():
                    needed = observation.needed(identity)
            if not needed:
                return Ok(None)
            pending[key] = observation

            try:
                match AutoExposure.measure_viewport(identity, viewport, meter):
                    case Ok(measured) if measured is not None and PENDING[identity].get(key) is observation:
                        DIGESTS[identity][key] = digest
                        repeat = (
                            None
                            if isinstance(request, Observation) and request.confirmation and request.digest == digest
                            else partial(schedule_observation, identity, schedule, msgspec.structs.replace(observation, confirmation=True))
                        )
                        return AutoExposure.record_reading(identity, handle, metering, measured.map(lambda stops: stops + bias), partial(step, handle), repeat, source=observation.target)
                    case answer:
                        return answer.map(lambda _: None)
            finally:
                discard_meter_demand(identity, observation)

        def evaluate(scene: bpy.types.Scene, metering: Metering) -> Outcome[None]:
            return target(scene).map(partial(sampled, metering)).default_value(Ok(None)) if metering.use_follow and handle.uid not in INTERMEDIATES[identity] else Ok(None)

        if isinstance(request, Observation) and PENDING[identity].get(request.key) is not request:
            return Ok(NOTHING)

        try:
            return handle.resolve().bind(lambda scene: AutoExposure.attachment.read(identity, scene).bind(partial(evaluate, scene))).map(lambda _: NOTHING)
        finally:
            discard_meter_demand(identity, request)

    # --- [HUD_OVERLAY]

    @staticmethod
    def hud_read(identity: Identity, schedule_viewport: Callable[[Observation], None], _metrics: Metrics) -> Outcome[Option[tuple[Option[float], Option[Region]]]]:
        """Schedules changed projections and exposes the cached EV and bounds to the draw handler."""

        def read(viewport: Viewport, metering: Metering) -> Option[tuple[Option[float], Option[Region]]]:
            if not metering.use_follow:
                return NOTHING

            handle = Handle.of(viewport.at.window.scene)
            observation = Observation(handle, viewport.target, viewport.digest(identity, metering.meter, metering.bias))
            if observation.needed(identity):
                schedule_observation(identity, schedule_viewport, observation)

            reading = option.of_optional(READINGS[identity].get(handle)).map(lambda held: held.stops)
            return Some((reading, metering.bounds))

        return (
            Located
            .current(bpy.context)
            .to_option()
            .bind(Viewport.of)
            .map(lambda viewport: AutoExposure.attachment.read(identity, viewport.at.window.scene).map(partial(read, viewport)))
            .default_value(Ok(NOTHING))
        )

    @staticmethod
    def hud_drawn(state: tuple[Option[float], Option[Region]], canvas: Canvas) -> None:
        """Draws the sampled region's center and latest exposure reading."""
        extent, metrics = canvas.extent, canvas.metrics
        ui = metrics.theme.user_interface
        sampled, region = state
        center_x, center_y = region.map(lambda box: extent.at(0.5 * (box.left + box.right), 0.5 * (box.bottom + box.top))).default_value(extent.center)
        arm = float(metrics.scaled(10.0))
        draw_batch(reticle_batch(), canvas.lines(1.25), rect=Rect(x=center_x, y=center_y, width=arm, height=arm), color=display_color(ui.gizmo_primary))
        match sampled:
            case Some(reading):
                text = f"EV {reading:+.2f}"
                text_width, text_height = canvas.measured(text, FontStyle(size=metrics.styles.widget))
                pad, inset = metrics.spaced(Spacing.BUTTON_X), metrics.margin
                pill = Rect(x=extent.x + inset, y=extent.y + inset, width=text_width + 2 * pad, height=max(metrics.unit, text_height + 2 * metrics.spaced(Spacing.BUTTON_Y)))
                canvas.frames((Control(rect=pill, text=text, role=ui.wcol_tooltip),))
            case _:
                return

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Registers viewport metering, the exposure readout, and region editing."""

        def read_region(context: bpy.types.Context) -> Outcome[Option[QuadEdit]]:
            def captured(scene: bpy.types.Scene, metering: Metering) -> Option[QuadEdit]:
                def write(quad: Quad) -> Outcome[None]:
                    return handle.resolve().bind(lambda owner: self.attachment.read(identity, owner)).bind(lambda live: write_meter_region(live, Region.bounding(quad.samples)))

                handle = Handle.of(scene)
                return metering.bounds.map(lambda box: QuadEdit(quad=Quad.of_region(box), write=write))

            return root_in(bpy.types.Scene, context).map(lambda scene: self.attachment.read(identity, scene).map(partial(captured, scene))).default_value(Ok(NOTHING))

        def cleared() -> Outcome[None]:
            READINGS[identity].clear()
            DIGESTS[identity].clear()
            PENDING[identity].clear()
            return SIGNAL[identity].fired()

        def framed_pre(scene: bpy.types.Scene) -> Outcome[None]:
            forget_measurements(identity, Handle.of(scene))
            return Ok(None)

        def measure(request: Handle[bpy.types.Scene] | Observation, /) -> Outcome[Option[str]]:
            return self.evaluate_viewport(identity, step, schedule_viewport, request)

        with (
            identity.scheduler.deferred(partial(self.stepped, identity)) as step,
            Scheduler(identity.telemetry.logged, min_interval=0.12) as meter_scheduler,
            PreviewCache.invalidating(identity, INVERSES, lambda request, _scene: not request.cached, SIGNAL[identity].fired) as lifecycle,
            meter_scheduler.deferred(measure, abandon=partial(discard_meter_demand, identity)) as schedule_viewport,
        ):

            def on_scene(scene: bpy.types.Scene, *_ignored: object) -> Outcome[None]:
                return (
                    Ok(None)
                    if scene.session_uid in INTERMEDIATES[identity]
                    else self.attachment.read(identity, scene).map(lambda metering: schedule_viewport(Handle.of(scene)) if metering.use_follow else None)
                )

            def on_settings_change() -> Outcome[None]:
                forget_measurements(identity)
                return AutoExposure.followed(identity, bpy.context).map(
                    lambda viewports: seq.iter(lambda scene: schedule_viewport(Handle.of(scene)))(dict.fromkeys(view.at.window.scene for view in viewports))
                )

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
                    *Subscription.group(attached.form, on_settings_change),
                    *Subscription.on(
                        bpy.types.ColorManagedViewSettings,
                        "view_transform",
                        "look",
                        "exposure",
                        "gamma",
                        "use_white_balance",
                        "white_balance_temperature",
                        "white_balance_tint",
                        "use_curve_mapping",
                        body=on_settings_change,
                    ),
                    *Subscription.on(bpy.types.ColorManagedDisplaySettings, "display_device", body=on_settings_change),
                    *Subscription.on(bpy.types.View3DShading, "type", "use_compositor", body=on_settings_change),
                    Overlay(area=VIEWPORTS, read=partial(self.hud_read, identity, schedule_viewport), drawn=self.hud_drawn, refreshes=(SIGNAL[identity],)),
                    FrameRegion(key="meter_region", read=read_region, bounds=Some(Region())),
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


def pick_meter_region(call: Call[Picked], box: Region) -> Outcome[Answer]:
    """Meter the next frame over the picked square."""
    return (
        rooted(bpy.types.Scene, call.context)
        .bind(lambda scene: AutoExposure.attachment.read(call.identity, scene))
        .bind(lambda metering: write_meter_region(metering, box))
        .map(lambda _: Done(notes=(("INFO", "Metering picked region"),)))
    )


def write_meter_region(metering: Metering, box: Region) -> Outcome[None]:
    """Writes a normalized box with region metering enabled."""
    return assigned(metering, {("use_region",): True, ("region",): (box.left, box.bottom, box.right, box.top)})


def viewport_readout(identity: Identity, context: bpy.types.Context) -> tuple[str, ...]:
    """Provides the cached viewport EV beside the meter's native settings."""
    return tuple(
        f"Viewport EV {reading.stops:+.2f}"
        for scene in root_in(bpy.types.Scene, context).to_list()
        for settings in AutoExposure.attachment.read(identity, scene).to_option().to_list()
        if settings.use_follow
        for reading in option.of_optional(READINGS[identity].get(Handle.of(scene))).to_list()
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

meter_pick: Final = picking("CROSSHAIR", Picked, pick_meter_region)
meter: Final = Section(
    key=AutoExposure.attachment.key,
    title=Some("Exposure Meter"),
    rows=(OperatorButton(target=meter_pick), OperatorButton(target=meter_exposure), Layout(builder=Some(lambda identity: Ok((Label(text=partial(viewport_readout, identity)),))))),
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

__all__ = ["AutoExposure", "meter", "meter_exposure", "rows"]
