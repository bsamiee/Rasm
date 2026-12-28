"""Exposure metered from an effect's input or a live 3D viewport and written into that effect."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass, field
from functools import partial
from itertools import chain
import math
from typing import Annotated, ClassVar, Final, Protocol, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.image_data.color.views import viewed, working_space

from rasm.addons.lifecycle.callbacks import DepsgraphHandler, FileHandlerHook, SceneHandler, Subscription
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.lifecycle.scheduler import Scheduler
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.compositing.effects.entries import Enabled
from rasm.compositing.effects.inputs import entered, entry_value, path_key
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.editors.drawing.canvas import Canvas, Widget
from rasm.editors.drawing.luminance import LUMINANCE_REDUCERS, LuminanceHistogram, LuminanceReducer
from rasm.editors.drawing.offscreen import Offscreen, OFFSCREENS
from rasm.editors.drawing.overlays import Overlay, RedrawSignal
from rasm.editors.image_editor.quads import QuadEdit, QuadHandles
from rasm.editors.rectangles import Rect
from rasm.editors.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.editors.theme import display_color, Metrics, Spacing
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.analysis.metering import Meter, Samples
from rasm.rasters.color.colorimetry import bradford_matrix
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import basis, GRAY, processor, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.images import ImageFile
from rasm.rasters.geometry.frames import Rectangle
from rasm.records.faults import accumulated, combined, converted_value, Outcome, typed
from rasm.render_sessions.capture.results import INTERMEDIATES
from rasm.render_sessions.editors.viewers import READ
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.revisions import REVISIONS
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.previews.sampling import Sampling
from rasm.render_sessions.previews.scheduling import PreviewFeed, PreviewQueue
from rasm.scene_editing.cameras.projection import CameraProjection
from rasm.scene_editing.viewport.capture import capture_projection, viewport_texture

from .loupe import RETICLE

# --- [VALUES] ---------------------------------------------------------------------------

VIEWPORTS: Final = AreaQuery(
    space=bpy.types.SpaceView3D,
    shows=Equals(descriptor=Descriptor(root=bpy.types.SpaceView3D, owner=("shading",), prop=bpy.types.View3DShading.bl_rna.properties["type"]), accepted=("MATERIAL", "RENDERED")),
)
INVERSES: Final = Resource[PreviewCache[int, Sampling, PyOpenColorIO.CPUProcessor]](made=lambda _identity: nullcontext(PreviewCache()))
CHANGED: Final = Resource[RedrawSignal](made=lambda _identity: nullcontext(RedrawSignal()))

# --- [TYPES] ----------------------------------------------------------------------------


class Follow(bpy.types.PropertyGroup):
    """How quickly the exposure follows the viewport and which differences it leaves alone."""

    speed: Annotated[float, bpy.props.FloatProperty(name="Speed", description="Share of the remaining difference taken at each step", subtype="FACTOR", min=0.02, max=1.0, default=0.5)]
    band: Annotated[float, bpy.props.FloatProperty(name="Threshold", description="Difference in stops the exposure ignores", min=0.0, max=2.0, soft_max=1.0, step=1, precision=2, default=0.1)]
    tolerance: Annotated[
        float, bpy.props.FloatProperty(name="Agreement", description="Stops two readings can differ and still count as one", min=0.0, max=2.0, soft_max=1.0, step=1, precision=2, default=0.1)
    ]


class Metering(bpy.types.PropertyGroup):
    """What the scene's exposure meter reads and how it weighs it."""

    low: Annotated[float, bpy.props.FloatProperty(name="Ignore Darkest", description="Percentile below which pixels are left out", subtype="PERCENTAGE", min=0.0, max=100.0)]
    high: Annotated[float, bpy.props.FloatProperty(name="Ignore Brightest", description="Percentile above which pixels are left out", subtype="PERCENTAGE", min=0.0, max=100.0, default=100.0)]
    center: Annotated[float, bpy.props.FloatProperty(name="Center-Weighted", description="Weight taken from pixels outside the middle of the frame", subtype="FACTOR", min=0.0, max=1.0)]
    use_region: Annotated[bool, bpy.props.BoolProperty(name="Region", description="Meter the region alone, the whole frame while off")]
    region: Annotated[
        tuple[float, float, float, float],
        bpy.props.FloatVectorProperty(name="Bounds", description="Metered share of the frame as left, bottom, right and top", size=4, min=0.0, max=1.0, default=(0.0, 0.0, 1.0, 1.0)),
    ]
    bias: Annotated[float, bpy.props.FloatProperty(name="Exposure Compensation", description="Stops added to each reading", min=-3.0, max=3.0, soft_min=-2.0, soft_max=2.0)]
    use_follow: Annotated[bool, bpy.props.BoolProperty(name="Follow Viewport", description="Keep the exposure at what a rendered viewport meters")]
    follow: Annotated[Follow, bpy.props.PointerProperty(type=Follow, name="Viewport Response")]

    @property
    def bounds(self) -> Option[Rect]:
        """Metered region in shares of the frame while it is on."""
        left, bottom, right, top = self.region
        return Some(Rect.bounding(((left, bottom), (right, top)))) if self.use_region else NOTHING

    @property
    def meter(self) -> Meter:
        """Luminance meter over the region, or the whole frame while the region is off."""
        region = self.bounds.map(lambda box: Rectangle(left=box.x, bottom=box.y, right=box.right, top=box.top)).default_value(Rectangle())
        return Meter(low=self.low, high=self.high, center_weight=self.center, region=region)

    def framed(self, box: Rect, /) -> Outcome[None]:
        """Meters the pixels inside a box alone, given in shares of the frame."""
        return assigned(self, {("use_region",): True, ("region",): (box.x, box.y, box.right, box.top)})


class Gain(Protocol):
    """Reads the stops an exposure effect adds to a scene, in its renders or its previews."""

    def __call__(self, identity: Identity, scene: bpy.types.Scene, *, enabled: Enabled) -> Outcome[float]:
        """Returns the total of every enabled entry."""


class Viewport(msgspec.Struct, frozen=True, kw_only=True):
    """Rendered 3D View region with the projection it shows. `target` tells each quadrant of a Quad View apart."""

    at: EditorArea
    target: AreaRef
    space: bpy.types.SpaceView3D
    region: bpy.types.Region
    projection: bpy.types.RegionView3D

    @classmethod
    def of(cls, at: EditorArea) -> Option["Viewport"]:
        """Reads the region and projection of a live viewport."""
        match at.area.spaces.active, at.region:
            case bpy.types.SpaceView3D() as space, Some(bpy.types.Region(type="WINDOW", data=bpy.types.RegionView3D() as view) as region) if VIEWPORTS.matches(at.area):
                return at.region_ref.map(lambda target: cls(at=at, target=target, space=space, region=region, projection=view))
            case _:
                return NOTHING

    @property
    def scene(self) -> bpy.types.Scene:
        """Scene of the viewport's window."""
        return self.at.window.scene

    @property
    def composited(self) -> bool:
        """Whether the viewport shows the compositor."""
        mode = self.space.shading.use_compositor
        return mode == "ALWAYS" or (mode == "CAMERA" and self.projection.view_perspective == "CAMERA")

    @property
    def surface(self) -> Offscreen:
        """Offscreen target at the viewport's aspect within the reducer's sample size."""
        width, height = self.region.width, self.region.height
        scale = min(1.0, LuminanceReducer.sampled_side / max(1, width, height))
        return Offscreen(width=max(1, round(width * scale)), height=max(1, round(height * scale)), format="RGBA16F")

    def observed(self, identity: Identity, metering: Metering) -> "Observation":
        """Returns the measurement that what the viewport shows now asks for."""
        shading, projection = self.space.shading, self.projection
        digest = (
            REVISIONS[identity].fingerprint(self.scene),
            self.at.window.view_layer.as_pointer(),
            shading.type,
            shading.use_compositor,
            projection.view_perspective,
            matrix_rows(projection.view_matrix),
            matrix_rows(projection.window_matrix),
            self.region.width,
            self.region.height,
            metering.meter,
            metering.bias,
        )
        return Observation(IdReference.of(self.scene), self.target, digest)


class Observation(msgspec.Struct, frozen=True, eq=False):
    """One viewport measurement and the state of the scene, view and meter it was asked for."""

    scene: IdReference[bpy.types.Scene]
    target: AreaRef
    digest: tuple[object, ...]
    confirmation: bool = False

    @property
    def key(self) -> tuple[int, AreaRef]:
        """Scene and viewport the measurement belongs to."""
        return self.scene.uid, self.target


class Reading(msgspec.Struct, frozen=True):
    """Stops last measured, with a token while a later reading can still agree with them."""

    stops: float
    token: object | None
    source: AreaRef | None = None


@dataclass(slots=True, eq=False)
class Measurements:
    """Readings per scene, with the state each viewport was last measured in and the measurement it waits for."""

    readings: dict[IdReference[bpy.types.Scene], Reading] = field(default_factory=dict)
    measured: dict[tuple[int, AreaRef], tuple[object, ...]] = field(default_factory=dict)
    pending: dict[tuple[int, AreaRef], Observation] = field(default_factory=dict)

    def needs(self, wanted: Observation, /) -> bool:
        """Whether no finished or waiting measurement covers the state."""
        held = self.pending.get(wanted.key)
        return wanted.digest != self.measured.get(wanted.key) and (held is None or held.digest != wanted.digest)

    def waits(self, wanted: Observation, /) -> bool:
        """Whether this exact measurement is still the one its viewport waits for."""
        return self.pending.get(wanted.key) is wanted

    def dropped(self, request: IdReference[bpy.types.Scene] | Observation, /) -> None:
        """Ends a waiting measurement."""
        if isinstance(request, Observation) and self.waits(request):
            del self.pending[request.key]

    def expired(self, scene: IdReference[bpy.types.Scene] | None = None, /) -> None:
        """Asks for new measurements of one scene or all, keeping the readings on display."""
        for held in (self.measured, self.pending):
            seq.iter(held.__delitem__)(tuple(key for key in held if scene is None or key[0] == scene.uid))
        self.readings.update((key, msgspec.structs.replace(reading, token=None)) for key, reading in self.readings.items() if scene is None or key == scene)

    def retained(self, live: frozenset[tuple[int, AreaRef]], scenes: frozenset[IdReference[bpy.types.Scene]], /) -> None:
        """Forgets viewports and scenes no longer followed."""
        for held in (self.measured, self.pending):
            seq.iter(held.__delitem__)(held.keys() - live)
        seq.iter(self.readings.__delitem__)(self.readings.keys() - scenes)

    def renewed(self) -> Self:
        """Forgets everything when a file opens."""
        self.retained(frozenset(), frozenset())
        return self


MEASUREMENTS: Final = Resource[Measurements](made=lambda _identity: nullcontext(Measurements()), renewed=Some(Measurements.renewed))


class AutoExposure(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Meters the input of the `exposure` effect into its `stops`, or keeps them at what a viewport shows."""

    rows: SceneEffects
    exposure: CompositorEffect
    stops: Socket
    gain: Gain
    title: str = "Meter Exposure"
    attachment: ClassVar[Attachment[Metering]] = Attachment(key="auto_exposure", form=Metering, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (attachment, MEASUREMENTS, CHANGED, INTERMEDIATES, OFFSCREENS, LUMINANCE_REDUCERS, PreviewQueue())

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Registers viewport metering, the exposure readout, and region editing."""

        def read_region(context: bpy.types.Context) -> Outcome[Option[QuadEdit]]:
            def captured(scene: bpy.types.Scene, metering: Metering) -> Option[QuadEdit]:
                def write(corners: tuple[tuple[float, float], ...]) -> Outcome[None]:
                    return handle.resolve().bind(partial(self.attachment.read, identity)).bind(lambda live: live.framed(Rect.bounding(corners)))

                handle = IdReference.of(scene)
                return metering.bounds.map(lambda box: QuadEdit(corners=box.corners, write=write))

            return context_member(context, bpy.types.Scene).to_option().map(lambda scene: self.attachment.read(identity, scene).map(partial(captured, scene))).default_value(Ok(NOTHING))

        def cleared() -> Outcome[None]:
            MEASUREMENTS[identity].renewed()
            return CHANGED[identity].fired()

        def framed_pre(scene: bpy.types.Scene) -> Outcome[None]:
            MEASUREMENTS[identity].expired(IdReference.of(scene))
            return Ok(None)

        def measure(request: IdReference[bpy.types.Scene] | Observation, /) -> Outcome[Option[str]]:
            return self.evaluated(identity, step, schedule, request)

        with (
            identity.scheduler.deferred(partial(self.stepped, identity)) as step,
            Scheduler(identity.telemetry.logged, min_interval=0.12) as meter_scheduler,
            PreviewCache.invalidating(identity, INVERSES, lambda request, _scene: not request.cached, CHANGED[identity].fired) as lifecycle,
            meter_scheduler.deferred(measure, abandon=MEASUREMENTS[identity].dropped) as schedule,
        ):

            def on_scene(scene: bpy.types.Scene, *_ignored: object) -> Outcome[None]:
                return (
                    Ok(None)
                    if scene.session_uid in INTERMEDIATES[identity]
                    else self.attachment.read(identity, scene).map(lambda metering: schedule(IdReference.of(scene)) if metering.use_follow else None)
                )

            def on_settings_change() -> Outcome[None]:
                MEASUREMENTS[identity].expired()
                return self.followed(identity).map(lambda viewports: seq.iter(lambda scene: schedule(IdReference.of(scene)))(dict.fromkeys(view.scene for view in viewports)))

            yield self.attachment.bound(identity).map(
                lambda attached: (
                    *lifecycle,
                    READ,
                    PreviewScene(),
                    PreviewFeed(feed=self.jobs),
                    DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=when_updated((bpy.types.ID,), on_scene)),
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
                    Overlay(area=VIEWPORTS, read=partial(self.shown, identity, schedule), draw=draw_exposure, triggers=(CHANGED[identity],)),
                    QuadHandles(key="meter_region", read=read_region, bounds=Rect(0.0, 0.0, 1.0, 1.0)),
                )
            )

    # --- [EXPOSURE]

    def consumed(self, identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
        """Writes the stops that bring the entry's input to middle gray, plus compensation, and names the undo step of a change."""
        config = PyOpenColorIO.GetCurrentConfig()

        def kept(metering: Metering) -> Outcome[Option[str]]:
            return (
                metering.meter
                .stops(config, file.pixels, working=file.colorspace)
                .bind(lambda measured: measured.map(lambda stops: entered(identity, entry, {path_key(self.stops): stops + metering.bias})).default_value(Ok(False)))
                .map(lambda changed: Some(self.title) if changed else NOTHING)
            )

        return self.attachment.read(identity, scene).bind(kept)

    def stepped(self, identity: Identity, handle: IdReference[bpy.types.Scene], token: object) -> Outcome[Option[str]]:
        """Moves the first shown entry toward the agreed reading while the scene still follows its viewport."""

        def nudge(entry: bpy.types.SceneCompositorEffect, offset: float, /) -> Outcome[Option[str]]:
            return (
                entry_value(identity, entry, self.stops)
                .bind(lambda held: converted_value(held, float, self.stops.key))
                .bind(lambda stops: entered(identity, entry, {path_key(self.stops): stops + offset}).map(lambda _: NOTHING))
            )

        def move(target: float, scene: bpy.types.Scene, metering: Metering) -> Outcome[Option[str]]:
            entry = next((held for held in self.exposure.entries(identity, scene) if held.enable_for_preview), None)
            if entry is None or not metering.use_follow:
                return Ok(NOTHING)
            follow = metering.follow
            return self.gain(identity, scene, enabled=Enabled.PREVIEW).bind(lambda current: nudge(entry, follow.speed * (target - current)) if abs(target - current) > follow.band else Ok(NOTHING))

        match MEASUREMENTS[identity].readings.get(handle):
            case Reading(stops=target, token=held) if held is token:
                return handle.resolve().bind(lambda scene: self.attachment.read(identity, scene).bind(partial(move, target, scene)))
            case _:
                return Ok(NOTHING)

    # --- [FORMATION]

    def viewport_entries(self, identity: Identity, scene: bpy.types.Scene) -> tuple[bpy.types.SceneCompositorEffect, ...]:
        """Returns the shown entries that color each pixel alone, which one lattice can undo."""
        return tuple(
            entry for entry in scene.compositor_effects if entry.enable_for_preview and self.rows.row(identity, entry).filter(lambda row: row is not self.exposure and row.pointwise).is_some()
        )

    @staticmethod
    def inverted(identity: Identity, request: Sampling, token: object) -> Outcome[None]:
        """Samples what the compositor does to color and keeps the way back while it is wanted."""
        lattice = Lattice(shaper=Logarithmic())

        def publish(built: PyOpenColorIO.Processor) -> Outcome[None]:
            changed = INVERSES[identity].published(request.scene.uid, token, built.getDefaultCPUProcessor())
            if changed:
                MEASUREMENTS[identity].expired(request.scene)
            return CHANGED[identity].fired(changed=changed)

        return (
            lattice
            .samples()
            .bind(partial(request.sampled, identity))
            .bind(lambda formed: processor(request.config, PyOpenColorIO.GroupTransform([lattice.transform(formed)], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
            .bind(publish)
        )

    def followed(self, identity: Identity) -> Outcome[tuple[Viewport, ...]]:
        """Returns the rendered viewports whose scenes follow them, reading each scene once."""
        areas = VIEWPORTS.areas()
        scenes = tuple(dict.fromkeys(at.window.scene for at in areas))
        return accumulated(self.attachment.read(identity, scene).map(lambda settings: settings.use_follow) for scene in scenes).map(
            lambda follows: tuple(
                viewport
                for following in (frozenset(scene for scene, on in zip(scenes, follows, strict=True) if on),)
                for at in areas
                if at.window.scene in following
                for region in at.area.regions
                if region.type == "WINDOW"
                for viewport in Viewport.of(msgspec.structs.replace(at, region=Some(region))).to_list()
            )
        )

    def jobs(self, identity: Identity, _context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Queues the way back from the compositor's color for each followed scene that lacks it."""
        inverses, config = INVERSES[identity], PyOpenColorIO.GetCurrentConfig()

        def queued(request: Sampling) -> tuple[PreviewJob, ...]:
            _, token, cached = inverses.wanting(request.scene.uid, request, same=lambda prior, wanted: prior == wanted and wanted.cached)
            return () if cached.is_some() else (PreviewJob(place=request.scene.uid, key=token, rank=PreviewPriority.SHOWN, run=partial(self.inverted, identity, request, token)),)

        def wanted(viewports: tuple[Viewport, ...]) -> Outcome[tuple[PreviewJob, ...]]:
            MEASUREMENTS[identity].retained(frozenset((view.scene.session_uid, view.target) for view in viewports), frozenset(IdReference.of(view.scene) for view in viewports))
            sources = dict.fromkeys(view.scene for view in viewports if view.composited)
            active = {scene: entries for scene in sources if (entries := self.viewport_entries(identity, scene))}
            sampled = frozenset(IdReference.of(scene) for scene in active)
            return (
                CHANGED[identity]
                .fired(changed=inverses.cleared(lambda request: request.scene not in sampled))
                .bind(lambda _: accumulated(Sampling.of(config, scene, entries, Some(viewed(scene))).map(queued) for scene, entries in active.items()))
                .map(lambda batches: tuple(chain.from_iterable(batches)))
            )

        return self.followed(identity).bind(wanted)

    # --- [MEASUREMENT]

    def measured(self, identity: Identity, viewport: Viewport, meter: Meter) -> Outcome[Option[Option[float]]]:
        """Meters what a viewport shows before its exposure effect, absent while the compositor's color cannot be undone yet."""
        at, scene, surface, view = viewport.at, viewport.scene, viewport.surface, viewed(viewport.scene)
        config = PyOpenColorIO.GetCurrentConfig()
        entries = self.viewport_entries(identity, scene) if viewport.composited else ()
        managed = bool(entries)
        with at.override:
            graph = typed(bpy.types.Depsgraph, at.window.view_layer, at.window.view_layer.depsgraph)

        def captured(depsgraph: bpy.types.Depsgraph, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, weights: tuple[float, float, float]) -> Outcome[Option[Option[float]]]:
            if managed and inverse.is_none():
                return Ok(NOTHING)
            reduce = partial(LUMINANCE_REDUCERS[identity].reduce, weights=weights, selection=meter.middle.window if meter.center_weight else None)

            def reduced(projection: CameraProjection) -> Outcome[LuminanceHistogram]:
                return viewport_texture(OFFSCREENS[identity], surface, at, projection, reduce, do_color_management=managed)

            def scored(histogram: LuminanceHistogram) -> Outcome[Option[Option[float]]]:
                return log_luminance(histogram, view=view, inverse=inverse, compensation=compensation, weights=weights).map(lambda levels: Some(histogram_stops(histogram, meter, levels)))

            return capture_projection(scene, viewport.space, viewport.projection, depsgraph, (surface.width, surface.height), region=meter.region).bind(reduced).bind(scored)

        inverse = Sampling.of(config, scene, entries, Some(view)).map(lambda request: INVERSES[identity].value(scene.session_uid, request)) if managed else Ok(NOTHING)
        compensation = self.gain(identity, scene, enabled=Enabled.PREVIEW).map(lambda stops: math.exp2(-stops)) if viewport.composited else Ok(1.0)
        return combined(graph, inverse, compensation, working_luma_weights(config, working_space(), view, apply_white_balance=not managed)).bind(captured)

    @staticmethod
    def record_reading(
        identity: Identity,
        handle: IdReference[bpy.types.Scene],
        metering: Metering,
        measured: Option[float],
        step: Callable[[object], None],
        confirm: Callable[[], None] | None,
        *,
        source: AreaRef | None = None,
    ) -> Outcome[None]:
        """Shows a reading, then steps the exposure when it agrees with the one before it or asks once more when it does not."""
        readings = MEASUREMENTS[identity].readings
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
                return CHANGED[identity].fired(changed=previous is None or abs(previous.stops - stops) > 1e-3)
            case _ if previous is not None and previous.source == source:
                readings.pop(handle, None)
                return CHANGED[identity].fired()
            case _:
                return Ok(None)

    def evaluated(
        self, identity: Identity, step: Callable[[IdReference[bpy.types.Scene], object], None], schedule: Callable[[Observation], None], request: IdReference[bpy.types.Scene] | Observation
    ) -> Outcome[Option[str]]:
        """Measures a changed viewport, or repeats one measurement to confirm it."""
        held = MEASUREMENTS[identity]
        handle = request.scene if isinstance(request, Observation) else request
        if isinstance(request, Observation) and not held.waits(request):
            return Ok(NOTHING)

        def target(scene: bpy.types.Scene) -> Option[Viewport]:
            if isinstance(request, Observation):
                return request.target.resolve().bind(Viewport.of).filter(lambda view: (view.target, view.scene) == (request.target, scene))
            return VIEWPORTS.largest(where=lambda at: at.window.scene == scene).bind(EditorArea.within).to_option().bind(Viewport.of)

        def sampled(metering: Metering, viewport: Viewport) -> Outcome[None]:
            wanted = viewport.observed(identity, metering)
            if not (held.pending.get(wanted.key) is request if isinstance(request, Observation) else held.needs(wanted)):
                return Ok(None)
            held.pending[wanted.key] = wanted

            def kept(found: Option[float]) -> Outcome[None]:
                if not held.waits(wanted):
                    return Ok(None)
                held.measured[wanted.key] = wanted.digest
                repeated = isinstance(request, Observation) and request.confirmation and request.digest == wanted.digest
                again = None if repeated else partial(scheduled, identity, schedule, msgspec.structs.replace(wanted, confirmation=True))
                return self.record_reading(identity, handle, metering, found.map(lambda stops: stops + metering.bias), partial(step, handle), again, source=wanted.target)

            try:
                return self.measured(identity, viewport, metering.meter).bind(lambda answer: answer.map(kept).default_value(Ok(None)))
            finally:
                held.dropped(wanted)

        def evaluate(scene: bpy.types.Scene, metering: Metering) -> Outcome[None]:
            return target(scene).map(partial(sampled, metering)).default_value(Ok(None)) if metering.use_follow and handle.uid not in INTERMEDIATES[identity] else Ok(None)

        try:
            return handle.resolve().bind(lambda scene: self.attachment.read(identity, scene).bind(partial(evaluate, scene))).map(lambda _: NOTHING)
        finally:
            held.dropped(request)

    # --- [READOUT]

    def shown(self, identity: Identity, schedule: Callable[[Observation], None], _metrics: Metrics) -> Outcome[Option[tuple[Option[float], Option[Rect]]]]:
        """Asks for a measurement when the drawn viewport changed and returns the reading and region on display."""

        def read(viewport: Viewport, metering: Metering) -> Option[tuple[Option[float], Option[Rect]]]:
            if not metering.use_follow:
                return NOTHING
            held, wanted = MEASUREMENTS[identity], viewport.observed(identity, metering)
            if held.needs(wanted):
                scheduled(identity, schedule, wanted)
            return Some((option.of_optional(held.readings.get(wanted.scene)).map(lambda reading: reading.stops), metering.bounds))

        found = EditorArea.current(bpy.context).to_option().bind(Viewport.of)
        return found.map(lambda viewport: self.attachment.read(identity, viewport.scene).map(partial(read, viewport))).default_value(Ok(NOTHING))

    def readout(self, identity: Identity, context: bpy.types.Context) -> tuple[str, ...]:
        """States the last viewport reading while the scene follows it."""
        return tuple(
            f"Viewport exposure {reading.stops:+.2f}"
            for scene in context_member(context, bpy.types.Scene).to_option().to_list()
            for settings in self.attachment.read(identity, scene).to_option().to_list()
            if settings.use_follow
            for reading in option.of_optional(MEASUREMENTS[identity].readings.get(IdReference.of(scene))).to_list()
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def scheduled(identity: Identity, schedule: Callable[[Observation], None], wanted: Observation, /) -> None:
    """Makes a measurement the one its viewport waits for."""
    MEASUREMENTS[identity].pending[wanted.key] = wanted
    schedule(wanted)


# --- [LUMINANCE]


def working_luma_weights(config: PyOpenColorIO.Config, working: WorkingSpace | str, view: DisplayView, *, apply_white_balance: bool) -> Outcome[tuple[float, float, float]]:
    """Returns the luminance weights of a working space, seen under the view's white balance when it applies."""
    white = view.white_balance if apply_white_balance else None

    def weights(matrix: NDArray[numpy.float64]) -> tuple[float, float, float]:
        y = matrix[1] if white is None else bradford_matrix(white.xyz, matrix.sum(axis=1))[1] @ matrix
        return float(y[0]), float(y[1]), float(y[2])

    return basis(config, working).map(weights)


def histogram_stops(histogram: LuminanceHistogram, meter: Meter, log_luminance: NDArray[numpy.float64], /) -> Option[float]:
    """Returns the stops to middle gray of a log-luminance histogram under a meter's trims and center weight."""
    counts = histogram.counts
    cumulative = numpy.cumsum(counts, dtype=numpy.float64)
    total = float(cumulative[-1])
    if not total:
        return NOTHING
    low, high = sorted((meter.low * total / 100.0, meter.high * total / 100.0))
    start = min(math.floor(low), int(total) - 1)
    stop = max(math.ceil(high), start + 1)
    kept = numpy.clip(numpy.minimum(cumulative, stop) - numpy.maximum(cumulative - counts, start), 0.0, None)
    middle = histogram.selected
    center_share = 1.0 if middle is None else numpy.divide(middle, counts, out=numpy.zeros_like(kept), where=counts > 0)
    weights = kept * (1.0 - meter.center_weight * (1.0 - center_share))
    return Some(weights).filter(lambda found: bool(found.any())).map(lambda found: math.log2(GRAY) - float(numpy.average(log_luminance, weights=found)))


def log_luminance(
    histogram: LuminanceHistogram, *, view: DisplayView, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, weights: tuple[float, float, float]
) -> Outcome[NDArray[numpy.float64]]:
    """Returns the scene log luminance of each histogram bin, before the compositor's color and exposure."""
    (low, high), bins = histogram.log_range, histogram.counts.size
    centers = low + (numpy.arange(bins, dtype=numpy.float64) + 0.5) * (high - low) / bins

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


# --- [DRAWING]


def draw_exposure(state: tuple[Option[float], Option[Rect]], canvas: Canvas) -> None:
    """Draws the center of the metered region and the last reading."""
    extent, metrics = canvas.extent, canvas.metrics
    ui = metrics.theme.user_interface
    reading, region = state
    x, y = region.map(lambda box: extent.at(*box.center)).default_value(extent.center)
    arm = float(metrics.scaled(10.0))
    canvas.draw(RETICLE, within=Rect(x, y, arm, arm), color=display_color(ui.gizmo_primary))
    for text in reading.map(lambda stops: f"{stops:+.2f} stops").to_list():
        width, height = canvas.text_size(text)
        inset, pad = metrics.margin, metrics.spaced(Spacing.BUTTON_X)
        pill = Rect(extent.x + inset, extent.y + inset, width + 2 * pad, max(metrics.unit, height + 2 * metrics.spaced(Spacing.BUTTON_Y)))
        canvas.boxes(Widget(rect=pill, text=text, role=ui.wcol_tooltip))
