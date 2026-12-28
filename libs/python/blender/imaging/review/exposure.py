"""Exposure metered from an effect's input or a live 3D viewport and written into that effect."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass, field
from functools import cached_property, partial
import math
from typing import Annotated, ClassVar, Final, Protocol, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, Widget
from rasm.addons.drawing.offscreen import Offscreen, OFFSCREENS
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.keymaps import Chord, MouseButton
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Label
from rasm.addons.lifecycle.callbacks import Handler, Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lifecycle.scheduler import Scheduler
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.addons.screens.quads import PickPoint, QuadEdit, QuadHandles, rectangle_picker
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import display_color, Metrics, Spacing
from rasm.addons.tools import Tool, Toolbar
from rasm.compositing.color.baking import ColorChain, ColorState, ColorSteps
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect
from rasm.compositing.effects.entries import placed_effects, PlacedEffect
from rasm.compositing.panels.viewers import READ
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Equals, JobRunning
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import write
from rasm.image_data.color import display_view, working_space
from rasm.rasters.analysis.metering import Meter, neutral_levels
from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import luma, processor
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.render.capture.results import RENDERS
from rasm.render.compositor_effects import Enabled
from rasm.render.execution.render import private_scenes
from rasm.render.previews.feeds import PictureFeed
from rasm.render.previews.fingerprints import REVISIONS
from rasm.review.luminance import LUMINANCE_REDUCERS, LuminanceHistogram, LuminanceReducer
from rasm.review.readings import RETICLE
from rasm.review.viewport import CameraProjection, capture_projection, viewport_texture

# --- [VALUES] ---------------------------------------------------------------------------

VIEWPORTS: Final = AreaQuery(
    space=bpy.types.SpaceView3D,
    shows=Equals(descriptor=Descriptor(root=bpy.types.SpaceView3D, owner="shading", prop=bpy.types.View3DShading.bl_rna.properties["type"]), accepted=("MATERIAL", "RENDERED")),
)
CHANGED: Final = Resource[RedrawSignal](made=lambda _addon: nullcontext(RedrawSignal()))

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
        return write(self, {"use_region": True, "region": (box.x, box.y, box.right, box.top)}).map(lambda _: None)


class Gain(Protocol):
    """Reads the stops an exposure effect adds to a scene, in its renders or its previews."""

    def __call__(self, addon: Addon, scene: bpy.types.Scene, *, enabled: Enabled) -> Outcome[float]:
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

    def observed(self, addon: Addon, metering: Metering, inverse: Option[PyOpenColorIO.CPUProcessor]) -> "Observation":
        """Returns the measurement that what the viewport shows now asks for, `inverse` undoing the compositor's color."""
        shading, projection = self.space.shading, self.projection
        digest = (
            REVISIONS[addon].fingerprint(self.scene),
            self.at.window.view_layer.as_pointer(),
            shading.type,
            shading.use_compositor,
            projection.view_perspective,
            projection.view_matrix.copy().freeze(),
            projection.window_matrix.copy().freeze(),
            self.region.width,
            self.region.height,
            metering.meter,
            metering.bias,
            inverse,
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


MEASUREMENTS: Final = Resource[Measurements](made=lambda _addon: nullcontext(Measurements()), renewed=Measurements.renewed)


class AutoExposure(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Meters the input of the `exposure` effect into its `stops`, once by a command or for as long as a viewport shows it, over the whole frame or pixels picked in an Image Editor."""

    catalog: EffectCatalog
    exposure: CompositorEffect
    stops: Identifier
    gain: Gain
    title: str = "Meter Exposure"
    attachment: ClassVar[Attachment[Metering]] = Attachment(key="auto_exposure", form=Metering, owner=bpy.types.Scene)

    # --- [COMMANDS]

    @cached_property
    def metering(self) -> Operator:
        """Command that meters the picture before the first exposure effect of the scene."""

        def meter_exposure(call: Call) -> Outcome[OperatorResult]:
            """Set the exposure so the metered picture averages middle gray."""

            def metered(scene: bpy.types.Scene) -> Outcome[None]:
                placed = option.of_optional(next(iter(placed_effects(scene, self.exposure, call.addon.manifest.id)), None))
                missing = partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=self.exposure.title)
                return placed.to_result_with(missing).bind(lambda held: READ.entering(call.addon, scene, held.owner.name, self.consumed))

            return context_member(call.context, bpy.types.Scene).bind(metered).map(lambda _: Finished(reports=(("INFO", "Metering the picture before its exposure"),)))

        return Operator.of(condition=~JobRunning(kind="RENDER"), options=frozenset())(meter_exposure)

    @cached_property
    def picking(self) -> Operator[PickPoint]:
        """Command that takes the metered region from a click on the picture."""

        def pick_meter_region(call: Call[PickPoint], box: Rect) -> Outcome[OperatorResult]:
            """Meter the pixels you click on."""
            settings = context_member(call.context, bpy.types.Scene).bind(partial(self.attachment.read, call.addon))
            return settings.bind(lambda held: held.framed(box)).map(lambda _: Finished(reports=(("INFO", "Metering the picked region"),)))

        return rectangle_picker("CROSSHAIR", PickPoint, pick_meter_region)

    @property
    def panel(self) -> Panel:
        """The commands, what a followed viewport reads, and the settings of the meter."""
        items = (Button(self.metering, text=self.title), Button(self.picking, text="Pick Region", icon="EYEDROPPER"), Label(self.readout), Form(self.attachment))
        return Panel(key=self.attachment.key, title="Exposure Meter", items=items, default_closed=True)

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """The meter's settings, its readings, and what they are measured with."""
        return self.attachment, MEASUREMENTS, CHANGED, RENDERS, OFFSCREENS, LUMINANCE_REDUCERS, self.chain.preview, self.inverses

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Registers the commands, the tool that picks a region, viewport metering, the exposure readout, and region editing."""

        def read_region(context: bpy.types.Context) -> Outcome[Option[QuadEdit]]:
            def captured(scene: bpy.types.Scene, metering: Metering) -> Option[QuadEdit]:
                def write(corners: tuple[tuple[float, float], ...]) -> Outcome[None]:
                    return handle.resolve().bind(partial(self.attachment.read, addon)).bind(lambda live: live.framed(Rect.bounding(corners)))

                handle = IdReference.of(scene)
                return metering.bounds.map(lambda box: QuadEdit(corners=box.corners, write=write))

            return context_member(context, bpy.types.Scene).to_option().map(lambda scene: self.attachment.read(addon, scene).map(partial(captured, scene))).default_value(Ok(NOTHING))

        def cleared() -> Outcome[None]:
            MEASUREMENTS[addon].renewed()
            return CHANGED[addon].fired()

        def framed_pre(scene: bpy.types.Scene) -> Outcome[None]:
            MEASUREMENTS[addon].expired(IdReference.of(scene))
            return Ok(None)

        def measure(request: IdReference[bpy.types.Scene] | Observation, /) -> Outcome[Option[str]]:
            return self.evaluated(addon, step, schedule, request)

        with (
            addon.scheduler.deferred(partial(self.stepped, addon)) as step,
            Scheduler(addon.log.record, min_interval=0.12) as meter_scheduler,
            meter_scheduler.deferred(measure, abandon=MEASUREMENTS[addon].dropped) as schedule,
        ):

            def on_scene(scene: bpy.types.Scene, *_ignored: object) -> Outcome[None]:
                return Ok(None) if scene.session_uid in private_scenes() else self.attachment.read(addon, scene).map(lambda metering: schedule(IdReference.of(scene)) if metering.use_follow else None)

            def on_settings_change() -> Outcome[None]:
                MEASUREMENTS[addon].expired()
                return self.followed(addon).map(lambda viewports: seq.iter(lambda scene: schedule(IdReference.of(scene)))(dict.fromkeys(view.scene for view in viewports)))

            tool = Tool(key="meter", operator=self.picking, icon="ops.generic.select_box", bindings=((Chord(type=MouseButton.SELECT), self.picking),))
            yield self.attachment.bound(addon).map(
                lambda attached: (
                    READ,
                    self.metering,
                    Toolbar(space="IMAGE_EDITOR", mode="VIEW", tools=(tool,), separator=True),
                    Handler(bpy.app.handlers.depsgraph_update_post, when_updated((bpy.types.ID,), on_scene)),
                    Handler(bpy.app.handlers.frame_change_pre, framed_pre),
                    Handler(bpy.app.handlers.frame_change_post, on_scene),
                    *(Handler(event, lambda _: cleared()) for event in (bpy.app.handlers.undo_post, bpy.app.handlers.redo_post)),
                    Subscription(attached.form, None, on_settings_change),
                    Subscription(
                        bpy.types.ColorManagedViewSettings,
                        ("view_transform", "look", "exposure", "gamma", "use_white_balance", "white_balance_temperature", "white_balance_tint", "use_curve_mapping"),
                        on_settings_change,
                    ),
                    Subscription(bpy.types.ColorManagedDisplaySettings, ("display_device",), on_settings_change),
                    Subscription(bpy.types.View3DShading, ("type", "use_compositor"), on_settings_change),
                    Overlay(area=VIEWPORTS, read=partial(self.shown, addon, schedule), draw=draw_exposure, triggers=(CHANGED[addon], self.inverses.changed(addon))),
                    QuadHandles(key="meter_region", read=read_region, bounds=Rect(0.0, 0.0, 1.0, 1.0)),
                )
            )

    # --- [EXPOSURE]

    def consumed(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
        """Writes the stops that bring the entry's input to middle gray, plus compensation, and names the undo step of a change."""
        config = PyOpenColorIO.GetCurrentConfig()

        def kept(metering: Metering) -> Outcome[Option[str]]:
            return (
                metering.meter
                .stops(config, file.pixels, working=file.colorspace)
                .bind(
                    lambda measured: measured.map(
                        lambda stops: PlacedEffect(effect=self.exposure, scene=scene, owner=entry, namespace=addon.manifest.id).enter({self.stops: stops + metering.bias})
                    ).default_value(Ok(False))
                )
                .map(lambda changed: Some(self.title) if changed else NOTHING)
            )

        return self.attachment.read(addon, scene).bind(kept)

    def stepped(self, addon: Addon, handle: IdReference[bpy.types.Scene], token: object) -> Outcome[Option[str]]:
        """Moves the first shown entry toward the agreed reading while the scene still follows its viewport."""

        def nudge(held: PlacedEffect, offset: float, /) -> Outcome[Option[str]]:
            stops = held.values().bind(lambda values: converted_value(float, self.stops, values.get(self.stops)))
            return stops.bind(lambda now: held.enter({self.stops: now + offset})).map(lambda _: NOTHING)

        def move(target: float, scene: bpy.types.Scene, metering: Metering) -> Outcome[Option[str]]:
            placed = placed_effects(scene, self.exposure, addon.manifest.id)
            entry = next((held for held in placed if Enabled.PREVIEW in (held.enabled().default_value(None) or ())), None)
            if entry is None or not metering.use_follow:
                return Ok(NOTHING)
            follow = metering.follow
            return self.gain(addon, scene, enabled=Enabled.PREVIEW).bind(lambda current: nudge(entry, follow.speed * (target - current)) if abs(target - current) > follow.band else Ok(NOTHING))

        match MEASUREMENTS[addon].readings.get(handle):
            case Reading(stops=target, token=held) if held is token:
                return handle.resolve().bind(lambda scene: self.attachment.read(addon, scene).bind(partial(move, target, scene)))
            case _:
                return Ok(NOTHING)

    # --- [FORMATION]

    @cached_property
    def chain(self) -> ColorChain:
        """The effects a viewport shows besides the exposure."""
        return ColorChain(catalog=self.catalog, kinds=frozenset(self.catalog.keyed) - {self.exposure.kind}, enabled=Enabled.PREVIEW)

    @cached_property
    def inverses(self) -> PictureFeed[int, ColorState, PyOpenColorIO.CPUProcessor]:
        """Ways back from the color the compositor gives each followed scene."""
        return PictureFeed(wanted=self.composited, make=self.inverted)

    def composited(self, addon: Addon, _context: bpy.types.Context) -> Outcome[Mapping[int, ColorState]]:
        """Asks for the way back in each followed scene whose compositor a viewport shows, and forgets viewports nobody follows."""

        def asked(steps: ColorSteps) -> Outcome[tuple[int, ColorState]]:
            return steps.state().map(lambda state: (steps.scene.session_uid, state))

        def wanted(viewports: tuple[Viewport, ...]) -> Outcome[Mapping[int, ColorState]]:
            MEASUREMENTS[addon].retained(frozenset((view.scene.session_uid, view.target) for view in viewports), frozenset(IdReference.of(view.scene) for view in viewports))
            chains = tuple(self.chain.steps(addon, scene) for scene in dict.fromkeys(view.scene for view in viewports if view.composited))
            return accumulated(asked(steps) for steps in chains if steps.entries).map(dict[int, ColorState])

        return self.followed(addon).bind(wanted)

    def inverted(self, addon: Addon, _scene: int, state: ColorState) -> Outcome[PyOpenColorIO.CPUProcessor]:
        """Samples what the compositor does to color and turns it around."""
        return (
            state.scene
            .resolve()
            .bind(lambda scene: self.chain.steps(addon, scene).transform(addon, Lattice(shaper=Logarithmic())))
            .bind(lambda table: processor(PyOpenColorIO.GetCurrentConfig(), PyOpenColorIO.GroupTransform([table], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
            .map(PyOpenColorIO.Processor.getDefaultCPUProcessor)
        )

    def inverse(self, addon: Addon, viewport: Viewport) -> Option[PyOpenColorIO.CPUProcessor]:
        """Returns the way back from the color a viewport shows, absent until it is ready and without a compositor."""
        return self.inverses.shown(addon, viewport.scene.session_uid).bind(lambda made: made.to_option()) if viewport.composited else NOTHING

    def followed(self, addon: Addon) -> Outcome[tuple[Viewport, ...]]:
        """Returns the rendered viewports whose scenes follow them, reading each scene once."""
        areas = VIEWPORTS.areas()
        scenes = tuple(dict.fromkeys(at.window.scene for at in areas))
        return accumulated(self.attachment.read(addon, scene).map(lambda settings: settings.use_follow) for scene in scenes).map(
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

    # --- [MEASUREMENT]

    def measured(self, addon: Addon, viewport: Viewport, meter: Meter) -> Outcome[Option[Option[float]]]:
        """Meters what a viewport shows before its exposure effect, absent while the compositor's color cannot be undone yet."""
        at, scene, surface, view = viewport.at, viewport.scene, viewport.surface, display_view(viewport.scene)
        config = PyOpenColorIO.GetCurrentConfig()
        managed = viewport.composited and bool(self.chain.steps(addon, scene).entries)
        with at.override:
            graph = typed(bpy.types.Depsgraph, at.window.view_layer, at.window.view_layer.depsgraph)

        def captured(depsgraph: bpy.types.Depsgraph, inverse: Option[PyOpenColorIO.CPUProcessor], compensation: float, weights: tuple[float, float, float]) -> Outcome[Option[Option[float]]]:
            if managed and inverse.is_none():
                return Ok(NOTHING)
            reduce = partial(LUMINANCE_REDUCERS[addon].reduce, weights=weights, selection=meter.middle.window if meter.center_weight else None)

            curve = view.curve_processor().map(lambda built: Some(built.getDefaultCPUProcessor())) if view.curve_lut is not None else Ok(NOTHING)
            undoing = Ok(inverse) if inverse.is_some() else curve

            def reduced(projection: CameraProjection) -> Outcome[LuminanceHistogram]:
                return viewport_texture(OFFSCREENS[addon], surface, at, projection, reduce, do_color_management=managed)

            def scored(histogram: LuminanceHistogram, undone: Option[PyOpenColorIO.CPUProcessor]) -> Option[Option[float]]:
                (low, high), bins = histogram.log_range, histogram.counts.size
                shown = low + (numpy.arange(bins, dtype=numpy.float64) + 0.5) * (high - low) / bins
                levels = undone.map(lambda cpu: neutral_levels(shown, cpu, numpy.array(weights), gain=compensation)).default_with(lambda: shown + math.log2(compensation))
                return Some(meter.counted_stops(histogram.counts, levels, middle=histogram.selected))

            return (
                capture_projection(scene, viewport.space, viewport.projection, depsgraph, (surface.width, surface.height), region=meter.region)
                .bind(reduced)
                .bind(lambda histogram: undoing.map(partial(scored, histogram)))
            )

        compensation = self.gain(addon, scene, enabled=Enabled.PREVIEW).map(lambda stops: math.exp2(-stops)) if viewport.composited else Ok(1.0)
        return combined(
            graph,
            Ok(self.inverse(addon, viewport) if managed else NOTHING),
            compensation,
            (luma if managed else view.luma)(config, working_space()).map(lambda row: (float(row[0]), float(row[1]), float(row[2]))),
        ).bind(captured)

    @staticmethod
    def record_reading(
        addon: Addon,
        handle: IdReference[bpy.types.Scene],
        metering: Metering,
        measured: Option[float],
        step: Callable[[object], None],
        confirm: Callable[[], None] | None,
        *,
        source: AreaRef | None = None,
    ) -> Outcome[None]:
        """Shows a reading, then steps the exposure when it agrees with the one before it or asks once more when it does not."""
        readings = MEASUREMENTS[addon].readings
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
                return CHANGED[addon].fired(changed=previous is None or abs(previous.stops - stops) > 1e-3)
            case _ if previous is not None and previous.source == source:
                readings.pop(handle, None)
                return CHANGED[addon].fired()
            case _:
                return Ok(None)

    def evaluated(
        self, addon: Addon, step: Callable[[IdReference[bpy.types.Scene], object], None], schedule: Callable[[Observation], None], request: IdReference[bpy.types.Scene] | Observation
    ) -> Outcome[Option[str]]:
        """Measures a changed viewport, or repeats one measurement to confirm it."""
        held = MEASUREMENTS[addon]
        handle = request.scene if isinstance(request, Observation) else request
        if isinstance(request, Observation) and not held.waits(request):
            return Ok(NOTHING)

        def target(scene: bpy.types.Scene) -> Option[Viewport]:
            if isinstance(request, Observation):
                return request.target.resolve().bind(Viewport.of).filter(lambda view: (view.target, view.scene) == (request.target, scene))
            return VIEWPORTS.largest(where=lambda at: at.window.scene == scene).bind(EditorArea.within).to_option().bind(Viewport.of)

        def sampled(metering: Metering, viewport: Viewport) -> Outcome[None]:
            wanted = viewport.observed(addon, metering, self.inverse(addon, viewport))
            if not (held.pending.get(wanted.key) is request if isinstance(request, Observation) else held.needs(wanted)):
                return Ok(None)
            held.pending[wanted.key] = wanted

            def kept(found: Option[float]) -> Outcome[None]:
                if not held.waits(wanted):
                    return Ok(None)
                held.measured[wanted.key] = wanted.digest
                repeated = isinstance(request, Observation) and request.confirmation and request.digest == wanted.digest
                again = None if repeated else partial(scheduled, addon, schedule, msgspec.structs.replace(wanted, confirmation=True))
                return self.record_reading(addon, handle, metering, found.map(lambda stops: stops + metering.bias), partial(step, handle), again, source=wanted.target)

            try:
                return self.measured(addon, viewport, metering.meter).bind(lambda answer: answer.map(kept).default_value(Ok(None)))
            finally:
                held.dropped(wanted)

        def evaluate(scene: bpy.types.Scene, metering: Metering) -> Outcome[None]:
            return target(scene).map(partial(sampled, metering)).default_value(Ok(None)) if metering.use_follow and handle.uid not in private_scenes() else Ok(None)

        try:
            return handle.resolve().bind(lambda scene: self.attachment.read(addon, scene).bind(partial(evaluate, scene))).map(lambda _: NOTHING)
        finally:
            held.dropped(request)

    # --- [READOUT]

    def shown(self, addon: Addon, schedule: Callable[[Observation], None], _metrics: Metrics) -> Outcome[Option[tuple[Option[float], Option[Rect]]]]:
        """Asks for a measurement when the drawn viewport changed and returns the reading and region on display."""

        def read(viewport: Viewport, metering: Metering) -> Option[tuple[Option[float], Option[Rect]]]:
            if not metering.use_follow:
                return NOTHING
            held, wanted = MEASUREMENTS[addon], viewport.observed(addon, metering, self.inverse(addon, viewport))
            if held.needs(wanted):
                scheduled(addon, schedule, wanted)
            return Some((option.of_optional(held.readings.get(wanted.scene)).map(lambda reading: reading.stops), metering.bounds))

        found = EditorArea.current(bpy.context).to_option().bind(Viewport.of)
        return found.map(lambda viewport: self.attachment.read(addon, viewport.scene).map(partial(read, viewport))).default_value(Ok(NOTHING))

    def readout(self, addon: Addon, context: bpy.types.Context) -> tuple[str, ...]:
        """States the last viewport reading while the scene follows it."""
        return tuple(
            f"Viewport exposure {reading.stops:+.2f}"
            for scene in context_member(context, bpy.types.Scene).to_option().to_list()
            for settings in self.attachment.read(addon, scene).to_option().to_list()
            if settings.use_follow
            for reading in option.of_optional(MEASUREMENTS[addon].readings.get(IdReference.of(scene))).to_list()
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def scheduled(addon: Addon, schedule: Callable[[Observation], None], wanted: Observation, /) -> None:
    """Makes a measurement the one its viewport waits for."""
    MEASUREMENTS[addon].pending[wanted.key] = wanted
    schedule(wanted)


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AutoExposure", "Follow", "Metering"]
