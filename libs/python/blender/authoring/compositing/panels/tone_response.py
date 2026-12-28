"""Tone response of a scene's effects, charted over the Viewer image."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
import math
from typing import Annotated, ClassVar, Final

from bl_ui.space_image import IMAGE_HT_header
import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas, RoundedRect
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.drawing.plots import DrawnPlot, GridLines, Plot, PlotLabel
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.layout.items import Layout
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.menus import Append
from rasm.addons.rectangles import Rect
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.screens.image_editor import image_editors, image_shown
from rasm.addons.settings.attachments import Attachment
from rasm.addons.theme import Metrics
from rasm.compositing.color.baking import ColorChain, ColorState, ColorSteps
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import context_member
from rasm.image_data.color import working_space
from rasm.rasters.color.processors import GRAY, staged
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import applied
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render.previews.feeds import PictureFeed

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULT_TONE_WINDOW: Final[tuple[float, float]] = (-8.0, 6.0)

VIEWER_IMAGE: Final[Condition] = image_shown("COMPOSITING")

# --- [TYPES] ----------------------------------------------------------------------------


class ResponseChart(bpy.types.PropertyGroup):
    """Screen switch charting the tone response over the Viewer image."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Tone Response", description="Chart the tone and formation response over the Viewer image")]


CHARTED: Final = Attachment(key="tone_response", form=ResponseChart, owner=bpy.types.Screen)


class ToneRequest(msgspec.Struct, frozen=True, kw_only=True):
    """Tone response at evenly spaced stops of a window, with the guide codes of the charted levels."""

    state: ColorState
    samples: int
    window: tuple[float, float]
    codes: tuple[float, ...]

    @property
    def stops(self) -> NDArray[numpy.float32]:
        """Exposure stops from middle gray at the center of each equal part of the window."""
        low, high = self.window
        half = 0.5 * (high - low) / self.samples
        return numpy.linspace(low + half, high - half, self.samples, dtype=numpy.float32)


class ToneResponse(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Charts what the effects of a chain do to each exposure over the compositing log window, `units` button heights wide."""

    chain: ColorChain
    encoding: Callable[[Addon, bpy.types.Scene, PyOpenColorIO.Config], Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]] = lambda _addon, scene, config: default_encoding(config, scene)
    editors: AreaQuery = msgspec.field(default_factory=lambda: image_editors(VIEWER_IMAGE))
    units: float = 10.0
    samples: int = 256
    levels: ClassVar[tuple[float, ...]] = (*(GRAY * 2.0**stop for stop in range(-4, 3)), 1.0)
    key: ClassVar[Identifier] = "tone_response"
    attachment: ClassVar[Attachment[ResponseChart]] = CHARTED

    # --- [CHARTS]

    @cached_property
    def charts(self) -> PictureFeed[int, ToneRequest, Plot]:
        """Charts by the scene they are of."""
        return PictureFeed(wanted=self.requests, make=self.plot)

    def chart(self, addon: Addon) -> Outcome[Option[Plot]]:
        """Returns the chart of the scene on screen while its screen shows one."""

        def shown(held: ResponseChart) -> Option[Plot]:
            scene = context_member(bpy.context, bpy.types.Scene).to_option().filter(lambda _: held.shown)
            return scene.bind(lambda found: self.charts.shown(addon, found.session_uid)).bind(lambda made: made.to_option())

        return context_member(bpy.context, bpy.types.Screen).to_option().map(lambda screen: CHARTED.read(addon, screen).map(shown)).default_value(Ok(NOTHING))

    def requests(self, addon: Addon, context: bpy.types.Context) -> Outcome[Mapping[int, ToneRequest]]:
        """Asks for a chart of each scene on a screen that shows one, unless its response leaves an effect out."""
        config = PyOpenColorIO.GetCurrentConfig()
        window = compositing_log_window(config)
        levels = numpy.broadcast_to(numpy.asarray(self.levels, dtype=numpy.float32)[:, None], (len(self.levels), 3))

        def asked(steps: ColorSteps) -> Outcome[tuple[int, ToneRequest]]:
            scene = steps.scene

            def request(state: ColorState, guide: tuple[DisplayView, PyOpenColorIO.Processor]) -> tuple[int, ToneRequest]:
                codes = tuple(map(float, applied(guide[1].getDefaultCPUProcessor(), levels).mean(axis=1)))
                return scene.session_uid, ToneRequest(state=state, samples=self.samples, window=window, codes=codes)

            return combined(steps.state(), self.encoding(addon, scene, config)).map(request)

        def charted(shown: tuple[tuple[bpy.types.Scene, bool], ...]) -> Outcome[Mapping[int, ToneRequest]]:
            chains = tuple(self.chain.steps(addon, scene) for scene in dict.fromkeys(scene for scene, on in shown if on))
            return accumulated(asked(steps) for steps in chains if steps.entries and not steps.left).map(dict[int, ToneRequest])

        def switched(window: bpy.types.Window) -> Outcome[tuple[bpy.types.Scene, bool]]:
            return CHARTED.read(addon, window.screen).map(lambda held: (window.scene, held.shown))

        windows = () if context.window_manager is None else dict.fromkeys(at.window for at in self.editors.areas(context.window_manager.windows))
        return accumulated(map(switched, windows)).bind(charted)

    def plot(self, addon: Addon, _scene: int, request: ToneRequest) -> Outcome[Plot]:
        """Samples the stops through the effects and draws their encoded levels."""
        stops = request.stops
        levels = (GRAY * numpy.exp2(stops)).astype(numpy.float32)

        def plotted(values: NDArray[numpy.float32]) -> Plot:
            return Plot(
                width=self.units,
                height=self.units * 0.5,
                x=request.window,
                grids=(GridLines(y=request.codes),),
                geometry=(Geometry.of("LINE_STRIP", numpy.column_stack((stops, values[0, :, :3].mean(axis=1))), Plot.trace_color, blend="ADDITIVE", width=1.5),),
                labels=tuple(PlotLabel(text=f"{level:.2%}", x=request.window[0], y=code) for level, code in zip(ToneResponse.levels, request.codes, strict=True)),
                caption=(label(ToneResponse.key),),
            )

        gray = numpy.repeat(levels[None, :, None], 3, axis=2)
        return request.state.scene.resolve().bind(lambda scene: self.chain.steps(addon, scene).sampled(addon, gray)).map(plotted)

    @staticmethod
    def _probe(presented: DrawnPlot, canvas: Canvas) -> None:
        """Highlights the closest presented sample and displays its source and encoded levels."""
        (curve,), bounds = presented.plot.geometry, presented.bounds
        unit = canvas.metrics.unit

        match canvas.pointer.bind(lambda at: presented.nearest(curve, at, reach=0.5 * unit)):
            case Some(point):
                stop, level = point.value
                across, up = point.pixel
                size, ink = canvas.metrics.line(4.0), canvas.theme.text_hi
                before = 0.0 if across < bounds.center[0] else 1.0
                left = across + (0.5 - before) * unit

                def drawn() -> None:
                    canvas.boxes(RoundedRect(rect=Rect.centered(point.pixel, size, size), fill=ink, edge=ink, radius=0.5 * size))
                    baseline = min(up + 0.4 * unit, bounds.top - unit)
                    available = left - bounds.x if before else bounds.right - left
                    canvas.text(f"{GRAY * math.exp2(stop):.2%} → {level:.2%}", (left, baseline), color=ink, anchor=(before, 0.0), width=available)

                canvas.clipped(presented.clip, drawn)
            case _:
                pass

    @classmethod
    def header_row(cls) -> Append:
        """Returns the Image Editor header toggle button for `ResponseChart.shown`."""
        return Append(target=IMAGE_HT_header, items=(Layout(Property(DataPath(CHARTED, "shown"), icon_only=True, icon="GRAPH"), visible=VIEWER_IMAGE),))

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> Declarations:
        """The screen switch, the charts, and the preview they are sampled in."""
        return CHARTED, self.chain.preview, self.charts

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Returns the chart over the Viewer image and its readout under the cursor."""
        drawn: dict[tuple[int, int], DrawnPlot] = {}

        def read(_metrics: Metrics) -> Outcome[Option[Option[Plot]]]:
            return self.chart(addon).map(Some)

        def painted(shown: Option[Plot], canvas: Canvas) -> None:
            key = canvas.region.as_pointer(), canvas.space.as_pointer()
            presented = shown.map(lambda chart: chart.drawn(canvas)).to_optional()
            if presented is None:
                drawn.pop(key, None)
            else:
                drawn[key] = presented

        def hover(shown: Option[Plot], canvas: Canvas) -> None:
            match drawn.get((canvas.region.as_pointer(), canvas.space.as_pointer())):
                case DrawnPlot(plot=chart, extent=extent) as presented if shown.filter(lambda current: current is chart).is_some() and extent == canvas.extent:
                    self._probe(presented, canvas)
                case _:
                    pass

        def switched() -> Outcome[None]:
            self.charts.refresh(addon)
            return Ok(None)

        overlay = Overlay(area=self.editors, read=read, draw=painted, triggers=(self.charts.changed(addon), (CHARTED, "shown")))
        probe = msgspec.structs.replace(overlay, draw=hover, triggers=(), cursor="IMAGE_EDITOR")
        return CHARTED.bound(addon).map(lambda attached: (overlay, probe, Subscription(attached.form, ("shown",), switched)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def compositing_log_window(config: PyOpenColorIO.Config, *, fallback: tuple[float, float] = DEFAULT_TONE_WINDOW) -> tuple[float, float]:
    """Reads stop bounds relative to middle gray from `ROLE_COMPOSITING_LOG` `AllocationTransform`, safely falling back to `[-8, +6]` stops on configs lacking one."""
    return (
        option
        .of_optional(config.getColorSpace(PyOpenColorIO.ROLE_COMPOSITING_LOG))
        .bind(lambda space: option.of_optional(space.getTransform(PyOpenColorIO.COLORSPACE_DIR_FROM_REFERENCE)))
        .bind(lambda transform: staged(PyOpenColorIO.AllocationTransform, transform))
        .map(PyOpenColorIO.AllocationTransform.getVars)
        .filter(lambda bounds: len(bounds) >= 2 and all(math.isfinite(bound) for bound in bounds[:2]) and bounds[1] > bounds[0])
        .map(lambda bounds: (float(bounds[0]) - math.log2(GRAY), float(bounds[1]) - math.log2(GRAY)))
        .default_value(fallback)
    )


def default_encoding(config: PyOpenColorIO.Config, scene: bpy.types.Scene) -> Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]:
    """Resolves the display's lookless matrix-only encoding view and processor for `scene`."""
    display = scene.display_settings.display_device
    return DisplayView.for_encoding(config, display, working=working_space()).bind(
        lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, config.getName() or config, member=f"display encoding {display}"))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DEFAULT_TONE_WINDOW", "ResponseChart", "ToneResponse", "compositing_log_window", "default_encoding"]
