"""Exposure metered from an effect's input or a live 3D viewport and written into that effect."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass, field
from functools import cached_property, partial
import math
from typing import Annotated, ClassVar, Final, Protocol, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import gpu
import msgspec
import numpy
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, Widget
from rasm.addons.drawing.offscreen import Offscreen, OFFSCREENS, render_viewport
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.keymaps import Chord, MouseButton
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.forms import Form
from rasm.addons.layout.items import Label
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.screens.areas import AreaQuery, EditorArea
from rasm.addons.screens.quads import PickPoint, QuadEdit, QuadHandles, rectangle_picker
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import display_color, Spacing
from rasm.addons.tools import Tool, Toolbar
from rasm.compositing.color.baking import ColorChain, ColorState, ColorSteps
from rasm.compositing.effects.catalog import EffectCatalog
from rasm.compositing.effects.declaration import CompositorEffect
from rasm.compositing.effects.entries import placed_effects, PlacedEffect
from rasm.compositing.panels.viewers import READ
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
from rasm.render.compositor_effects import Enabled
from rasm.render.previews.feeds import PictureFeed
from rasm.render.previews.fingerprints import REVISIONS
from rasm.review.luminance import LUMINANCE_REDUCERS, LuminanceHistogram
from rasm.review.readings import RETICLE
from rasm.review.viewport import CameraProjection

# --- [VALUES] ---------------------------------------------------------------------------

VIEWPORTS: Final = AreaQuery(
    space=bpy.types.SpaceView3D,
    shows=Equals(descriptor=Descriptor(root=bpy.types.SpaceView3D, owner="shading", prop=bpy.types.View3DShading.bl_rna.properties["type"]), accepted=("MATERIAL", "RENDERED")),
)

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
    """Rendered 3D View region with the projection it shows."""

    at: EditorArea
    space: bpy.types.SpaceView3D
    region: bpy.types.Region
    projection: bpy.types.RegionView3D

    @classmethod
    def of(cls, at: EditorArea) -> Option["Viewport"]:
        """Reads the region and projection of a live viewport."""
        match at.area.spaces.active, at.region:
            case bpy.types.SpaceView3D() as space, Some(bpy.types.Region(type="WINDOW", data=bpy.types.RegionView3D() as view) as region) if VIEWPORTS.matches(at.area):
                return Some(cls(at=at, space=space, region=region, projection=view))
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

    def surface(self, side: int, /) -> Offscreen:
        """Returns an offscreen target at the viewport's aspect with at most `side` pixels a side."""
        width, height = self.region.width, self.region.height
        scale = min(1.0, side / max(1, width, height))
        return Offscreen(width=max(1, round(width * scale)), height=max(1, round(height * scale)), format="RGBA16F")


class Reading(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Stops a viewport was metered at, `None` where it showed nothing to meter.

    `setup` is how it was metered, and readings of one setup can agree. `state` is what the viewport showed. A `settled` reading stands until that changes.
    """

    stops: float | None
    setup: tuple[object, ...]
    state: tuple[object, ...]
    settled: bool = False


@dataclass(slots=True, eq=False)
class Readings:
    """Last reading of each scene that follows a viewport."""

    held: dict[IdReference[bpy.types.Scene], Reading] = field(default_factory=dict)
    changed: RedrawSignal = field(default_factory=RedrawSignal)

    def renewed(self) -> Self:
        """Forgets the scenes of the file that was open."""
        self.held.clear()
        return self


READINGS: Final = Resource[Readings](made=lambda _addon: nullcontext(Readings()), renewed=Readings.renewed)


class AutoExposure(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Meters the input of the `exposure` effect into its `stops`, once by a command or for as long as a viewport shows it, over the whole frame or pixels picked in an Image Editor.

    A scene that follows takes the largest of its rendered viewports, looked at every `interval` seconds and drawn again at `side` pixels to count its light.
    """

    catalog: EffectCatalog
    exposure: CompositorEffect
    stops: Identifier
    gain: Gain
    title: str = "Meter Exposure"
    interval: float = 0.12
    side: int = 256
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
            return self.attachment.read(call.addon, call.context).bind(lambda held: held.framed(box)).map(lambda _: Finished(reports=(("INFO", "Metering the picked region"),)))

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
        return self.attachment, READINGS, REVISIONS, OFFSCREENS, LUMINANCE_REDUCERS, self.chain.preview, self.inverses, READ

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Declarations]:
        """Registers the commands, the tool that picks a region, viewport metering, the exposure readout, and region editing."""

        def step() -> Outcome[float | None]:
            following = addon.log.to_option(self.followed(addon)).default_value({})
            seq.iter(lambda row: addon.log.faults(self.follow(addon, *row)))((view, metering) for metering, view in following.values() if view is not None)
            return Ok(self.interval if following else None)

        def started() -> Outcome[None]:
            addon.scheduler.repeat(step)
            return Ok(None)

        def region(context: bpy.types.Context) -> Outcome[Option[QuadEdit]]:
            def edit(scene: bpy.types.Scene, metering: Metering) -> Option[QuadEdit]:
                handle = IdReference.of(scene)

                def framed(corners: tuple[tuple[float, float], ...]) -> Outcome[None]:
                    return handle.resolve().bind(partial(self.attachment.read, addon)).bind(lambda live: live.framed(Rect.bounding(corners)))

                return metering.bounds.map(lambda box: QuadEdit(corners=box.corners, write=framed))

            return combined(context_member(context, bpy.types.Scene), self.attachment.read(addon, context)).map(edit)

        tool = Tool(key="meter", operator=self.picking, icon="ops.generic.select_box", bindings=((Chord(type=MouseButton.SELECT), self.picking),))
        with REVISIONS[addon].changed.followed(started):
            yield (
                self.metering,
                Toolbar(space="IMAGE_EDITOR", mode="VIEW", tools=(tool,), separator=True),
                Subscription(self.attachment, ("use_follow",), started),
                Overlay(area=VIEWPORTS, read=self.shown, draw=draw_exposure, triggers=(READINGS[addon].changed, (self.attachment, "use_follow"))),
                QuadHandles(key="meter_region", read=region, bounds=Rect(0.0, 0.0, 1.0, 1.0)),
            )

    # --- [EXPOSURE]

    def consumed(self, addon: Addon, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, file: ImageFile) -> Outcome[Option[str]]:
        """Writes the stops that bring the entry's input to middle gray, plus compensation, and names the undo step of a change."""

        def entered(metering: Metering, measured: Option[float]) -> Outcome[bool]:
            placed = PlacedEffect(effect=self.exposure, scene=scene, owner=entry, namespace=addon.manifest.id)
            return measured.map(lambda stops: placed.enter({self.stops: stops + metering.bias})).default_value(Ok(False))

        def metered(metering: Metering) -> Outcome[bool]:
            return metering.meter.stops(PyOpenColorIO.GetCurrentConfig(), file.pixels, working=file.colorspace).bind(partial(entered, metering))

        return self.attachment.read(addon, scene).bind(metered).map(lambda changed: Some(self.title) if changed else NOTHING)

    def nudged(self, addon: Addon, scene: bpy.types.Scene, metering: Metering, target: float, /) -> Outcome[None]:
        """Moves the first shown exposure effect a step toward the stops a viewport was metered at."""
        placed = placed_effects(scene, self.exposure, addon.manifest.id)
        entry = next((held for held in placed if Enabled.PREVIEW in (held.enabled().default_value(None) or ())), None)

        def moved(current: float) -> Outcome[None]:
            if entry is None or abs(target - current) <= metering.follow.band:
                return Ok(None)
            stops = entry.values().bind(lambda values: converted_value(float, self.stops, values.get(self.stops)))
            return stops.bind(lambda now: entry.enter({self.stops: now + metering.follow.speed * (target - current)})).map(lambda _: None)

        return self.gain(addon, scene, enabled=Enabled.PREVIEW).bind(moved)

    # --- [VIEWPORTS]

    def followed(self, addon: Addon) -> Outcome[Mapping[bpy.types.Scene, tuple[Metering, Viewport | None]]]:
        """Returns the settings of each scene in a window that follows its viewport, with the largest rendered one it has, and forgets the readings of the others."""
        manager = bpy.context.window_manager
        scenes = tuple(dict.fromkeys(window.scene for window in (() if manager is None else manager.windows)))
        largest = {at.window.scene: at for at in reversed(VIEWPORTS.areas())}

        def kept(settings: tuple[Metering, ...]) -> Mapping[bpy.types.Scene, tuple[Metering, Viewport | None]]:
            views = {scene: at.within().to_option().bind(Viewport.of).to_optional() for scene, at in largest.items()}
            held = {scene: (metering, views.get(scene)) for scene, metering in zip(scenes, settings, strict=True) if metering.use_follow}
            readings = READINGS[addon].held
            seq.iter(readings.__delitem__)(readings.keys() - set(map(IdReference.of, held)))
            return held

        return accumulated(self.attachment.read(addon, scene) for scene in scenes).map(kept)

    def follow(self, addon: Addon, viewport: Viewport, metering: Metering, /) -> Outcome[None]:
        """Meters a viewport that shows something new, and once more to confirm what it read."""
        scene, shading, projection = viewport.scene, viewport.space.shading, viewport.projection
        inverse = self.inverses.shown(addon, scene.session_uid).bind(lambda made: made.to_option()) if viewport.composited else NOTHING
        setup = scene.frame_current_final, display_view(scene), working_space(), metering.meter, metering.bias, shading.type, shading.use_compositor
        matrices = projection.view_matrix.copy().freeze(), projection.window_matrix.copy().freeze(), projection.view_perspective
        state = *setup, REVISIONS[addon].fingerprint(scene), viewport.at.window.view_layer.as_pointer(), *matrices, viewport.region.width, viewport.region.height, inverse
        readings, handle, reading = READINGS[addon].held, IdReference.of(scene), Reading(stops=None, setup=setup, state=state)
        if (prior := readings.get(handle)) is not None and prior.settled and prior.state == state:
            return Ok(None)
        match self.measured(addon, viewport, metering.meter, inverse):
            case Ok(Some(found)):
                stops = found.map(lambda held: held + metering.bias).to_optional()
                return self.recorded(addon, scene, metering, msgspec.structs.replace(reading, stops=stops))
            case Ok(_):
                if self.inverses.asked(addon, scene.session_uid).is_none():
                    self.inverses.refresh(addon)
                return Ok(None)
            case Error(faults):
                readings[handle] = msgspec.structs.replace(reading, settled=True)
                return Error(faults)

    def recorded(self, addon: Addon, scene: bpy.types.Scene, metering: Metering, reading: Reading, /) -> Outcome[None]:
        """Keeps a reading, and steps the exposure toward it when it agrees with the one before. One that repeats a state settles it either way."""
        readings, handle = READINGS[addon], IdReference.of(scene)
        prior, stops = readings.held.get(handle), reading.stops
        before = None if prior is None or prior.setup != reading.setup else prior.stops
        agrees = stops is not None and before is not None and abs(stops - before) <= metering.follow.tolerance
        readings.held[handle] = msgspec.structs.replace(reading, settled=agrees or (prior is not None and prior.state == reading.state))
        stepped = self.nudged(addon, scene, metering, stops) if agrees and stops is not None else Ok(None)
        return combined(readings.changed.fired(changed=prior is None or prior.stops != stops), stepped).map(lambda *_: None)

    # --- [MEASUREMENT]

    @cached_property
    def chain(self) -> ColorChain:
        """The effects a viewport shows besides the exposure."""
        return ColorChain(catalog=self.catalog, kinds=frozenset(self.catalog.keyed) - {self.exposure.kind}, enabled=Enabled.PREVIEW)

    @cached_property
    def inverses(self) -> PictureFeed[int, ColorState, PyOpenColorIO.CPUProcessor]:
        """Ways back from the color the compositor gives each followed scene a viewport shows through it."""

        def wanted(addon: Addon, _context: bpy.types.Context) -> Outcome[Mapping[int, ColorState]]:
            def asked(steps: ColorSteps) -> Outcome[tuple[int, ColorState]]:
                return steps.state().map(lambda state: (steps.scene.session_uid, state))

            chains = self.followed(addon).map(lambda held: tuple(self.chain.steps(addon, scene) for scene, (_, view) in held.items() if view is not None and view.composited))
            return chains.bind(lambda held: accumulated(asked(steps) for steps in held if steps.entries)).map(dict[int, ColorState])

        def inverted(addon: Addon, _scene: int, state: ColorState) -> Outcome[PyOpenColorIO.CPUProcessor]:
            table = state.scene.resolve().bind(lambda scene: self.chain.steps(addon, scene).transform(addon, Lattice(shaper=Logarithmic())))
            return table.bind(lambda held: processor(PyOpenColorIO.GetCurrentConfig(), PyOpenColorIO.GroupTransform([held], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE))).map(
                PyOpenColorIO.Processor.getDefaultCPUProcessor
            )

        return PictureFeed(wanted=wanted, make=inverted)

    def measured(self, addon: Addon, viewport: Viewport, meter: Meter, inverse: Option[PyOpenColorIO.CPUProcessor], /) -> Outcome[Option[Option[float]]]:
        """Meters what a viewport shows before its exposure effect, absent while the compositor's color cannot be undone yet."""
        at, scene, surface, view = viewport.at, viewport.scene, viewport.surface(self.side), display_view(viewport.scene)
        managed = viewport.composited and bool(self.chain.steps(addon, scene).entries)
        if managed and inverse.is_none():
            return Ok(NOTHING)
        with at.override:
            graph = typed(bpy.types.Depsgraph, at.window.view_layer, at.window.view_layer.depsgraph)

        def counted(weights: tuple[float, float, float], projection: CameraProjection) -> Outcome[LuminanceHistogram]:
            def drawn(target: gpu.types.GPUOffScreen, _data: gpu.types.Buffer | None) -> Outcome[LuminanceHistogram]:
                rendered = projection.view.bind(lambda pose: render_viewport(target, at, view=pose, projection=projection.matrix, do_color_management=managed))
                middle = meter.middle if meter.center_weight else None
                return rendered.bind(lambda _: LUMINANCE_REDUCERS[addon].reduce(target.texture_color, weights=weights, selection=middle))

            return OFFSCREENS[addon].using(surface, drawn)

        def scored(weights: tuple[float, float, float], gained: float, undone: Option[PyOpenColorIO.CPUProcessor], histogram: LuminanceHistogram) -> Option[Option[float]]:
            (low, high), bins, compensation = histogram.log_range, histogram.counts.size, math.exp2(-gained)
            shown = low + (numpy.arange(bins, dtype=numpy.float64) + 0.5) * (high - low) / bins
            levels = undone.map(lambda cpu: neutral_levels(shown, cpu, numpy.array(weights), gain=compensation)).default_with(lambda: shown + math.log2(compensation))
            return Some(meter.counted_stops(histogram.counts, levels, middle=histogram.selected))

        def metered(weights: tuple[float, float, float], gained: float, undone: Option[PyOpenColorIO.CPUProcessor], projection: CameraProjection) -> Outcome[Option[Option[float]]]:
            return counted(weights, projection).map(partial(scored, weights, gained, undone))

        curve = Ok(NOTHING) if view.curve_lut is None else view.curve_processor().map(lambda built: Some(built.getDefaultCPUProcessor()))
        return combined(
            (luma if managed else view.luma)(PyOpenColorIO.GetCurrentConfig(), working_space()).map(lambda row: (float(row[0]), float(row[1]), float(row[2]))),
            self.gain(addon, scene, enabled=Enabled.PREVIEW) if viewport.composited else Ok(0.0),
            Ok(inverse) if managed else curve,
            graph.bind(lambda held: CameraProjection.for_viewport(viewport.space, viewport.projection, held, (surface.width, surface.height), region=meter.region)),
        ).bind(metered)

    # --- [READOUT]

    def shown(self, addon: Addon, context: bpy.types.Context) -> Outcome[Option[tuple[float | None, Option[Rect]]]]:
        """Returns the last reading and the metered region while the scene follows its viewport."""

        def read(scene: bpy.types.Scene, metering: Metering) -> Option[tuple[float | None, Option[Rect]]]:
            reading = READINGS[addon].held.get(IdReference.of(scene))
            return Some((None if reading is None else reading.stops, metering.bounds)) if metering.use_follow else NOTHING

        return combined(context_member(context, bpy.types.Scene), self.attachment.read(addon, context)).map(read)

    def readout(self, addon: Addon, context: bpy.types.Context) -> tuple[str, ...]:
        """States the last viewport reading while the scene follows it."""
        found = self.shown(addon, context).to_option().bind(lambda held: held)
        return tuple(f"Viewport exposure {stops:+.2f}" for stops, _ in found.to_list() if stops is not None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def draw_exposure(state: tuple[float | None, Option[Rect]], canvas: Canvas) -> None:
    """Draws the center of the metered region and the last reading."""
    extent, metrics = canvas.extent, canvas.metrics
    ui = metrics.theme.user_interface
    stops, region = state
    x, y = region.map(lambda box: extent.at(*box.center)).default_value(extent.center)
    arm = float(metrics.scaled(10.0))
    canvas.draw(RETICLE, within=Rect(x, y, arm, arm), color=display_color(ui.gizmo_primary))
    if stops is not None:
        text = f"{stops:+.2f} stops"
        width, height = canvas.text_size(text)
        inset, pad = metrics.margin, metrics.spaced(Spacing.BUTTON_X)
        pill = Rect(extent.x + inset, extent.y + inset, width + 2 * pad, max(metrics.unit, height + 2 * metrics.spaced(Spacing.BUTTON_Y)))
        canvas.boxes(Widget(rect=pill, text=text, role=ui.wcol_tooltip))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AutoExposure", "Follow", "Metering", "Reading"]
