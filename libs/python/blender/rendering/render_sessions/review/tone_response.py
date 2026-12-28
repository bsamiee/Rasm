"""Samples the compositor and displays its tone response in the Viewer."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from functools import partial
from itertools import chain
import math
from typing import Annotated, ClassVar, Final

from bl_ui.space_image import IMAGE_HT_header
import bpy
from expression import NOTHING, Ok, Option, option, snd, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.editors.drawing.charts import Chart, GRID, Label, Layer, PresentedChart, ruled, TRACE
from rasm.editors.drawing.fonts import Align, FontStyle
from rasm.editors.drawing.handlers import Signal
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.images.views import image_type, overlaid
from rasm.editors.resources.theme import Metrics
from rasm.image_data.color.views import working_space

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.structs import context_member
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.elements.menus import Append
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout
from rasm.editors.screens.areas import AreaQuery
from rasm.rasters.color.processors import GRAY, staged
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import applied
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label
from rasm.render_sessions.previews.cache import PreviewCache
from rasm.render_sessions.previews.pending import PreviewJob
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.previews.sampling import Sampling
from rasm.render_sessions.previews.scheduling import PreviewFeed
from rasm.render_sessions.scopes.jobs import scheduled, visible_editors

# --- [VALUES] ---------------------------------------------------------------------------

DEFAULT_TONE_WINDOW: Final[tuple[float, float]] = (-8.0, 6.0)

VIEWER_IMAGE: Final[Equals] = image_type(("COMPOSITING",))

# --- [TYPES] ----------------------------------------------------------------------------


class ResponseChart(bpy.types.PropertyGroup):
    """Screen switch charting the tone response over the Viewer image."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Tone Response", description="Chart the tone and formation response over the Viewer image")]


CHARTED: Final = Attachment(key="tone_response", form=ResponseChart, owner=bpy.types.Screen)


class ToneRequest(msgspec.Struct, frozen=True, kw_only=True):
    """Tone response sampling over plot columns, with the compositing log window its levels span and the guide codes of the charted levels."""

    sampling: Sampling
    columns: int
    window: tuple[float, float]
    codes: tuple[float, ...]

    @property
    def centers(self) -> NDArray[numpy.float32]:
        """Plot fractions at the center of each column."""
        return numpy.linspace(0.5 / self.columns, 1.0 - 0.5 / self.columns, self.columns, dtype=numpy.float32)


TONE_LATEST: Final = Resource[PreviewCache[int, ToneRequest, Chart]](made=lambda _identity: nullcontext(PreviewCache()))


class ToneResponse(msgspec.Struct, frozen=True, kw_only=True):
    """Charts a compositor effect chain across the configured compositing log window."""

    select: Callable[[Identity, bpy.types.Scene], tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]]
    closing: Callable[[Identity, bpy.types.Scene, tuple[bpy.types.SceneCompositorEffect, ...]], Option[DisplayView]] = lambda _identity, _scene, _entries: NOTHING
    encoding: Callable[[Identity, bpy.types.Scene, PyOpenColorIO.Config], Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]] = lambda _identity, scene, config: default_encoding(config, scene)
    units: int = 10
    levels: ClassVar[tuple[float, ...]] = (*(GRAY * 2.0**stop for stop in range(-4, 3)), 1.0)
    key: ClassVar[Identifier] = "tone_response"
    attachment: ClassVar[Attachment[ResponseChart]] = CHARTED

    # --- [READOUT]

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Chart]]:
        """Returns the cached chart for the active scene and plot width."""
        return self._charted(identity, metrics).map(lambda shown: shown.map(snd))

    def _charted(self, identity: Identity, metrics: Metrics) -> Outcome[Option[tuple[ToneRequest, Chart]]]:
        columns = self.units * metrics.unit

        def shown(held: ResponseChart) -> Option[tuple[ToneRequest, Chart]]:
            return (
                context_member(bpy.context, bpy.types.Scene)
                .to_option()
                .filter(lambda _: held.shown)
                .bind(lambda scene: TONE_LATEST[identity].shown(scene.session_uid))
                .filter(lambda pair: pair[0].columns == columns)
            )

        return context_member(bpy.context, bpy.types.Screen).to_option().map(lambda screen: CHARTED.read(identity, screen).map(shown)).default_value(Ok(NOTHING))

    # --- [DEMAND]

    def fed(self, signal: Signal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Schedules off-draw sampling per visible scene whose screen enables the chart, using `compositing_log_window` with `[-8, +6]` fallback."""
        latest, config, columns = TONE_LATEST[identity], PyOpenColorIO.GetCurrentConfig(), self.units * Metrics.read().unit

        window = compositing_log_window(config)
        levels = numpy.broadcast_to(numpy.asarray(self.levels, dtype=numpy.float32)[:, None], (len(self.levels), 3))

        def queued(codes: tuple[float, ...], sampling: Sampling) -> Outcome[tuple[PreviewJob, ...]]:
            request = ToneRequest(sampling=sampling, columns=columns, window=window, codes=codes)
            return scheduled(latest, signal, sampling.scene.uid, request, partial(self._rendered, signal, identity, request), same=lambda prior, wanted: prior == wanted and wanted.sampling.cached)

        def requested(scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], guide: tuple[DisplayView, PyOpenColorIO.Processor]) -> Outcome[tuple[PreviewJob, ...]]:
            codes = tuple(map(float, applied(guide[1].getDefaultCPUProcessor(), levels).mean(axis=1)))
            return Sampling.of(config, scene, entries, self.closing(identity, scene, entries)).bind(partial(queued, codes))

        def prepared(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[tuple[PreviewJob, ...]]:
            active = tuple((scene, entries) for scene in scenes for entries, left in (self.select(identity, scene),) if entries and not left)
            wanted = frozenset(IdReference.of(scene) for scene, _ in active)
            return signal.fired(changed=latest.cleared(lambda request: request.sampling.scene not in wanted)).bind(
                lambda _: accumulated(self.encoding(identity, scene, config).bind(partial(requested, scene, entries)) for scene, entries in active).map(
                    lambda batches: tuple(chain.from_iterable(batches))
                )
            )

        return visible_editors(context, editors, lambda screen: CHARTED.read(identity, screen).map(lambda held: held.shown)).bind(
            lambda shown: prepared(tuple(dict.fromkeys(at.window.scene for at in shown)))
        )

    @staticmethod
    def _rendered(signal: Signal, identity: Identity, request: ToneRequest, token: object) -> Outcome[None]:
        """Samples levels off-draw through compositor entries and publishes the compiled `Chart` while wanted."""
        low, high = request.window
        centers = request.centers
        levels = (GRAY * numpy.exp2(low + (high - low) * centers)).astype(numpy.float32)

        def plotted(values: NDArray[numpy.float32]) -> Chart:
            return Chart(
                width=float(request.columns),
                height=request.columns * 0.5,
                layers=(Layer.of("LINES", ruled((), request.codes), GRID), Layer.of("LINE_STRIP", numpy.column_stack((centers, values[0, :, :3].mean(axis=1))), TRACE, blend="ADDITIVE", width=1.5)),
                labels=tuple(Label(text=f"{level:.2%}", x=0.0, y=code) for level, code in zip(ToneResponse.levels, request.codes, strict=True)),
                caption=(label(ToneResponse.key),),
            )

        return (
            request.sampling
            .sampled(identity, numpy.repeat(levels[None, :, None], 3, axis=2))
            .map(plotted)
            .bind(lambda chart: signal.fired(changed=TONE_LATEST[identity].published(request.sampling.scene.uid, token, chart)))
        )

    @staticmethod
    def _probe(request: ToneRequest, presented: PresentedChart, canvas: Canvas) -> None:
        """Highlights the closest presented sample and displays its source and encoded levels."""
        _, curve = presented.chart.layers
        plot = presented.bounds
        unit = canvas.metrics.unit

        match canvas.pointer.bind(lambda at: presented.nearest(curve, at, reach=0.5 * unit)):
            case Some(sample):
                x, y = sample.fraction
                px, py = sample.pixel
                size, ink = canvas.metrics.line(4.0), canvas.theme.text_hi
                style = FontStyle(size=canvas.metrics.styles.widget, align=Align.START if x < 0.5 else Align.END)
                low, high = request.window
                source = GRAY * math.exp2(low + (high - low) * x)

                def drawn() -> None:
                    canvas.frame(Rect(x=px - 0.5 * size, y=py - 0.5 * size, width=size, height=size), ink, ink, 0.5 * size)
                    baseline = min(py + 0.4 * unit, plot.top - unit)
                    anchor = px + (0.5 - style.align.value) * unit
                    available = plot.right - anchor if style.align is Align.START else anchor - plot.x
                    canvas.label(f"{source:.2%} → {y:.2%}", (anchor, baseline), ink, style, width=available)

                canvas.clipped(presented.clip, drawn)
            case _:
                pass

    @classmethod
    def header_row(cls) -> Append:
        """Returns the Image Editor header toggle button for `ResponseChart.shown`."""
        return Append(
            target=IMAGE_HT_header, rows=(Layout(rows=(Property(target=Member(root=CHARTED, path=("shown",)), keywords={"icon_only": True}, icon=Some("GRAPH")),), visible=Some(VIEWER_IMAGE)),)
        )

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds request cache, screen switch, event-driven preview feed, and cached `POST_PIXEL` chart overlay."""
        signal = Signal()
        frames: dict[tuple[int, int], tuple[ToneRequest, PresentedChart]] = {}

        def read(metrics: Metrics) -> Outcome[Option[Option[tuple[ToneRequest, Chart]]]]:
            return self._charted(identity, metrics).map(Some)

        def painted(shown: Option[tuple[ToneRequest, Chart]], canvas: Canvas) -> None:
            key = canvas.region.as_pointer(), canvas.space.as_pointer()
            match shown:
                case Some((request, chart)):
                    if (presented := chart.drawn(canvas)) is not None:
                        frames[key] = request, presented
                case _:
                    frames.pop(key, None)

        def hover(shown: Option[tuple[ToneRequest, Chart]], canvas: Canvas) -> None:
            match shown, frames.get((canvas.region.as_pointer(), canvas.space.as_pointer())):
                case Some((current, _)), (request, presented) if request.sampling.scene == current.sampling.scene and presented.extent == canvas.extent:
                    self._probe(request, presented, canvas)
                case _:
                    pass

        overlay = overlaid(read, painted, VIEWER_IMAGE, (signal, (CHARTED, "shown")))
        probe = msgspec.structs.replace(overlay, drawn=hover, refreshes=(), cursor=Some("IMAGE_EDITOR"))
        with PreviewCache.invalidating(identity, TONE_LATEST, lambda request, _scene: not request.sampling.cached, signal.fired) as lifecycle:
            yield Ok((*lifecycle, PreviewScene(), PreviewFeed(feed=partial(self.fed, signal, overlay.area)), overlay, probe))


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
