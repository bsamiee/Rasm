"""Off-draw stop histograms, vectorscopes, chromaticity plots, and tone responses."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain
import math
from operator import eq
from typing import Annotated, ClassVar, Final

from bl_ui.space_image import IMAGE_HT_header
import bpy
from expression import NOTHING, Ok, Option, option, snd, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.analysis.metering import Chromaticity, StopHistogram, Vectorscope
from rasm.imaging.color.colorimetry import diagram_extent, spectral_locus
from rasm.imaging.color.processors import DisplayView, GRAY, staged, WorkingSpace
from rasm.imaging.files.buffers import applied
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import label

from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Resource, Subscription
from ...data.rna.conditions import Condition, Setting
from ...data.rna.paths import root_in
from ...settings.attachments import Attachment
from ...ui.drawing.canvas import Align, Canvas, FontStyle, Rect
from ...ui.drawing.charts import Chart, GRID, Label, Layer, PresentedChart, ruled, stop_histogram_chart, TRACE, vectorscope_chart
from ...ui.drawing.handlers import Signal
from ...ui.elements.menus import Append
from ...ui.images.views import image_type, overlaid, RESULT
from ...ui.layout.members import Member
from ...ui.layout.rows import Layout, Property
from ...ui.resources.theme import Metrics
from ...ui.screens.areas import AreaQuery, AreaRef, Located
from ..color.spaces import viewed, working_space
from ..outputs.results import active_render_slot
from ..previews.fingerprints import HotFingerprint, REVISIONS
from ..previews.queue import Job, Latest, PreviewFeed, PreviewQueue, Rank
from ..previews.runtime import PreviewScene, Sampling

# --- [TYPES] ----------------------------------------------------------------------------


class ScopeKind(Enum):
    """Cached off-draw scope family."""

    STOP_HISTOGRAM = auto()
    VECTORSCOPE = auto()
    CHROMATICITY = auto()


type ScopeSample = tuple[NDArray[numpy.float32], Option[NDArray[numpy.float32]], str]

# --- [CONSTANTS] ------------------------------------------------------------------------

DEFAULT_TONE_WINDOW: Final[tuple[float, float]] = (-8.0, 6.0)
VIEWER_IMAGE: Final[Setting] = image_type(("COMPOSITING",))

# --- [MODELS] ---------------------------------------------------------------------------


class ResponseChart(bpy.types.PropertyGroup):
    """Screen switch charting the tone response over the Viewer image."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Tone Response", description="Chart the tone and formation response over the Viewer image")]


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


class ScopeRequest(msgspec.Struct, frozen=True, kw_only=True):
    """Off-draw scope request keyed on L1 scene `HotFingerprint` and display width."""

    fingerprint: HotFingerprint
    view: tuple[int, str | None, str, str, int | None]
    width: int


# --- [STATE] ----------------------------------------------------------------------------

CHARTED: Final = Attachment(key="tone_response", form=ResponseChart, owner=bpy.types.Screen)
TONE_LATEST: Final = Resource[Latest[int, ToneRequest, Chart]](made=lambda _identity: nullcontext(Latest()))

# --- [OPERATIONS] -----------------------------------------------------------------------


def visible_editors(context: bpy.types.Context, editors: AreaQuery, enabled: Callable[[bpy.types.Screen], Outcome[bool]], /) -> Outcome[tuple[Located, ...]]:
    """Locates matching editors on screens with the scope enabled."""
    windows = (window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
    located = editors.located(windows)
    screens = tuple(dict.fromkeys(at.window.screen for at in located))

    def selected(shown: tuple[bool, ...]) -> tuple[Located, ...]:
        active = dict(zip(screens, shown, strict=True))
        return tuple(at for at in located if active[at.window.screen])

    return accumulated(map(enabled, screens)).map(selected)


def scheduled[K: int | AreaRef, R](
    latest: Latest[K, R, Chart], signal: Signal, slot: K, request: R, run: Callable[[object], Outcome[None]], *, same: Callable[[R, R], bool] = eq
) -> Outcome[tuple[Job, ...]]:
    """Requests one chart and schedules the generation only while its plot is missing."""
    changed, token, value = latest.wanting(slot, request, same=same)
    return signal.fired(changed=changed).map(lambda _: () if value.is_some() else (Job(place=slot, key=token, rank=Rank.SHOWN, run=partial(run, token)),))


def displayed(scene: bpy.types.Scene, editor: bpy.types.SpaceImageEditor) -> tuple[bpy.types.Scene, int | None, tuple[int, str | None, str, str, int | None]]:
    """Reads the native scene, slot, and display selection made in an editor."""
    effective = (editor.render_scene or scene) if editor.is_render_viewer else scene
    slot, name = active_render_slot(effective, editor).default_value((None, None))
    image = editor.image
    return effective, slot, (effective.session_uid, name, editor.render_stage, editor.render_display_compositor, image.session_uid if image is not None else None)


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


def stop_histogram_scope(
    config: PyOpenColorIO.Config,
    metrics: Metrics,
    ungraded: NDArray[numpy.float32],
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    graded: Option[NDArray[numpy.float32]] = NOTHING,
    bins: int = 112,
    caption: tuple[str, ...] = (),
    corner: Align = Align.START,
) -> Outcome[Chart]:
    """Evaluates working-space `StopHistogram` off-draw and builds a cached `Chart`."""

    def charted(histogram: StopHistogram) -> Chart:
        notes = caption or (
            f"Stop Histogram ({working.name if isinstance(working, WorkingSpace) else working})",
            f"Low {histogram.clipped.low_percent:.1f}%  High {histogram.clipped.high_percent:.1f}%",
        )
        return stop_histogram_chart(metrics, histogram.ungraded, graded=histogram.graded, stop_range=(histogram.low_stop, histogram.high_stop), caption=notes, corner=corner)

    return StopHistogram.of(config, ungraded, working=working, graded=graded.to_optional(), bins=bins).map(charted)


def trace(density: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Returns occupied bin centers in unit coordinates and normalized log-count weights."""
    indices = numpy.nonzero(density > 0.0)
    centers = (numpy.column_stack(indices) + 0.5) / numpy.asarray(density.shape)
    weights = numpy.log1p(density[indices])
    peak = weights.max(initial=0.0)
    return centers.astype(numpy.float32), (weights / (peak or 1.0)).astype(numpy.float32)


def vectorscope_scope(
    config: PyOpenColorIO.Config,
    metrics: Metrics,
    plane: NDArray[numpy.float32],
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    cells: tuple[int, int] = (96, 96),
    zoom: float = 1.0,
    targets: tuple[tuple[str, float, float], ...] = (),
    caption: tuple[str, ...] = (),
    corner: Align = Align.END,
) -> Outcome[Chart]:
    """Evaluates working-space `Vectorscope` off-draw and builds a cached `Chart` from populated `(Cb, Cr)` bins."""

    def charted(scope: Vectorscope) -> Chart:
        centers, weights = trace(scope.trace)
        cr, cb = ((centers - numpy.float32(0.5)) / numpy.float32(zoom)).T
        notes = caption or (f"Vectorscope ({working.name if isinstance(working, WorkingSpace) else working})",)
        return vectorscope_chart(metrics, cb, cr, weights=Some(weights), targets=targets, caption=notes, corner=corner)

    return Vectorscope.of(config, plane, cells, zoom=zoom, working=working).map(charted)


def chromaticity_scope(
    config: PyOpenColorIO.Config,
    metrics: Metrics,
    plane: NDArray[numpy.float32],
    view: DisplayView,
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    cells: tuple[int, int] = (96, 96),
    caption: tuple[str, ...] = (),
    corner: Align = Align.END,
) -> Outcome[Chart]:
    """Evaluates working-space CIE 1931 `Chromaticity` off-draw and builds a cached `Chart` with spectral locus and gamut triangles."""
    extent = diagram_extent()
    extent_f32 = extent.astype(numpy.float32)
    side = float(metrics.unit * 10)

    def loop(samples: NDArray[numpy.float64]) -> NDArray[numpy.float32]:
        return numpy.ascontiguousarray(numpy.vstack((samples, samples[:1])) / extent, dtype=numpy.float32)

    def charted(chrom: Chromaticity) -> Chart:
        centers, weights = trace(chrom.trace)
        colors = numpy.column_stack((numpy.broadcast_to(numpy.asarray(TRACE[:3], dtype=numpy.float32), (weights.size, 3)), TRACE[3] * weights))
        ticks_x, ticks_y = (tuple(step / bound for step in steps if step < bound) for bound, steps in zip(map(float, extent_f32), ((0.2, 0.4, 0.6), (0.2, 0.4, 0.6, 0.8)), strict=True))
        layers = (
            Layer.of("LINES", ruled(ticks_x, ticks_y), GRID),
            Layer.of("LINE_STRIP", loop(spectral_locus()), (1.0, 1.0, 1.0, 0.35), width=1.25),
            Layer.of("LINE_STRIP", loop(chrom.working[:3]), (0.35, 0.78, 1.0, 0.85), width=1.5),
            *(Layer.of("LINE_STRIP", loop(disp[:3]), (1.0, 0.72, 0.35, 0.85), width=1.25) for disp in chrom.display.to_list()),
            *((Layer.of("POINTS", centers, colors, blend="ADDITIVE"),) if weights.size else ()),
        )
        notes = caption or (f"CIE xy ({working.name if isinstance(working, WorkingSpace) else working})",)
        return Chart(width=side, height=side, layers=layers, labels=(Label(text="x", x=1.0, y=0.0, align=Align.END), Label(text="y", x=0.0, y=0.92, align=Align.START)), caption=notes, corner=corner)

    return Chromaticity.of(config, plane, view, cells, extent, working=working).map(charted)


# --- [SERVICES] -------------------------------------------------------------------------


class ToneResponse(msgspec.Struct, frozen=True, kw_only=True):
    """Generic event-driven tone-response chart sampled through compositor entries across the compositing log window (with safe `[-8, +6]` stops fallback)."""

    # --- [STATE]

    select: Callable[[Identity, bpy.types.Scene], tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]]
    closing: Callable[[Identity, bpy.types.Scene, tuple[bpy.types.SceneCompositorEffect, ...]], Option[DisplayView]] = lambda _identity, _scene, _entries: NOTHING
    encoding: Callable[[Identity, bpy.types.Scene, PyOpenColorIO.Config], Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]] = lambda _identity, scene, config: default_encoding(config, scene)
    units: int = 10
    levels: ClassVar[tuple[float, ...]] = (*(GRAY * 2.0**stop for stop in range(-4, 3)), 1.0)
    key: ClassVar[Key] = "tone_response"
    attachment: ClassVar[Attachment[ResponseChart]] = CHARTED

    # --- [READOUT]

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Chart]]:
        """Reads the already-computed `Chart` from `TONE_LATEST` for drawing without pixel reads, NumPy, or OCIO inside `POST_PIXEL`."""
        return self._charted(identity, metrics).map(lambda shown: shown.map(snd))

    def _charted(self, identity: Identity, metrics: Metrics) -> Outcome[Option[tuple[ToneRequest, Chart]]]:
        columns = self.units * metrics.unit

        def shown(held: ResponseChart) -> Option[tuple[ToneRequest, Chart]]:
            return root_in(bpy.types.Scene, bpy.context).filter(lambda _: held.shown).bind(lambda scene: TONE_LATEST[identity].shown(scene.session_uid)).filter(lambda pair: pair[0].columns == columns)

        return root_in(bpy.types.Screen, bpy.context).map(lambda screen: CHARTED.read(identity, screen).map(shown)).default_value(Ok(NOTHING))

    # --- [DEMAND]

    def fed(self, signal: Signal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Schedules off-draw sampling per visible scene whose screen enables the chart, using `compositing_log_window` with `[-8, +6]` fallback."""
        latest, config, columns = TONE_LATEST[identity], PyOpenColorIO.GetCurrentConfig(), self.units * Metrics.read().unit

        window = compositing_log_window(config)
        levels = numpy.broadcast_to(numpy.asarray(self.levels, dtype=numpy.float32)[:, None], (len(self.levels), 3))

        def queued(codes: tuple[float, ...], sampling: Sampling) -> Outcome[tuple[Job, ...]]:
            request = ToneRequest(sampling=sampling, columns=columns, window=window, codes=codes)
            return scheduled(latest, signal, sampling.scene.uid, request, partial(self.rendered, signal, identity, request), same=lambda prior, wanted: prior == wanted and wanted.sampling.cached)

        def requested(scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], guide: tuple[DisplayView, PyOpenColorIO.Processor]) -> Outcome[tuple[Job, ...]]:
            codes = tuple(map(float, applied(guide[1].getDefaultCPUProcessor(), levels).mean(axis=1)))
            return Sampling.of(config, scene, entries, self.closing(identity, scene, entries)).bind(partial(queued, codes))

        def prepared(scenes: tuple[bpy.types.Scene, ...]) -> Outcome[tuple[Job, ...]]:
            active = tuple((scene, entries) for scene in scenes for entries, left in (self.select(identity, scene),) if entries and not left)
            wanted = frozenset(Handle.of(scene) for scene, _ in active)
            return signal.fired(changed=latest.cleared(lambda request: request.sampling.scene not in wanted)).bind(
                lambda _: accumulated(self.encoding(identity, scene, config).bind(partial(requested, scene, entries)) for scene, entries in active).map(
                    lambda batches: tuple(chain.from_iterable(batches))
                )
            )

        return visible_editors(context, editors, lambda screen: CHARTED.read(identity, screen).map(lambda held: held.shown)).bind(
            lambda shown: prepared(tuple(dict.fromkeys(at.window.scene for at in shown)))
        )

    @staticmethod
    def rendered(signal: Signal, identity: Identity, request: ToneRequest, token: object) -> Outcome[None]:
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
    def probe(request: ToneRequest, presented: PresentedChart, canvas: Canvas) -> None:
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
                    self.probe(request, presented, canvas)
                case _:
                    pass

        overlay = overlaid(read, painted, VIEWER_IMAGE, (signal, (CHARTED, "shown")))
        probe = msgspec.structs.replace(overlay, drawn=hover, refreshes=(), cursor=Some("IMAGE_EDITOR"))
        with Latest.invalidating(identity, TONE_LATEST, lambda request, _scene: not request.sampling.cached, signal.fired) as lifecycle:
            yield Ok((*lifecycle, PreviewScene(), PreviewFeed(feed=partial(self.fed, signal, overlay.area)), overlay, probe))


class ScopeOverlay(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Event-driven off-draw scope overlay (`StopHistogram`, `Vectorscope`, `Chromaticity`) recomputed on L1 dirty signal and drawn purely from cache."""

    kind: ScopeKind
    source: Callable[[Identity, bpy.types.Scene], Outcome[Option[ScopeSample]]]
    enabled: Callable[[Identity, bpy.types.Screen], Outcome[bool]] = lambda _identity, _screen: Ok(True)
    shown: Condition = msgspec.field(default_factory=lambda: RESULT)
    units: int = 10
    corner: Align = Align.START

    @cached_property
    def charts(self) -> Resource[Latest[AreaRef, ScopeRequest, Chart]]:
        """Holds published charts for the visible editors of this scope."""
        return Resource(made=lambda _identity: nullcontext(Latest()))

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Chart]]:
        """Reads the chart for the slot and source selected in the drawing editor."""
        context = bpy.context
        match context.window, context.area, context.scene, context.space_data:
            case bpy.types.Window() as window, bpy.types.Area() as area, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as editor:
                effective, _, view = displayed(scene, editor)
                revision, width = REVISIONS[identity].revision(effective), self.units * metrics.unit
                return self.enabled(identity, window.screen).map(
                    lambda on: (
                        AreaRef
                        .of(window, area)
                        .filter(lambda _: on)
                        .bind(self.charts[identity].shown)
                        .filter(lambda row: (row[0].fingerprint.revision, row[0].width, row[0].view) == (revision, width, view))
                        .map(snd)
                    )
                )
            case _:
                return Ok(NOTHING)

    def fed(self, signal: Signal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Queues missing charts for each visible editor and exact native source."""
        latest, metrics = self.charts[identity], Metrics.read()
        width = self.units * metrics.unit

        def queued(ref: AreaRef, scene: bpy.types.Scene, editor: bpy.types.SpaceImageEditor) -> Outcome[tuple[Job, ...]]:
            effective, slot, view = displayed(scene, editor)
            request = ScopeRequest(fingerprint=REVISIONS[identity].fingerprint(effective, slot=slot), view=view, width=width)
            return scheduled(latest, signal, ref, request, partial(self.evaluated, signal, identity, ref, metrics, request))

        def prepared(visible: tuple[Located, ...]) -> Outcome[tuple[Job, ...]]:
            wanted = {ref: (at.window.scene, space) for at in visible for space in (at.area.spaces.active,) if isinstance(space, bpy.types.SpaceImageEditor) for ref in at.ref.to_list()}
            seq.iter(latest.held.__delitem__)(latest.held.keys() - wanted.keys())
            return accumulated(queued(ref, *source) for ref, source in wanted.items()).map(lambda batches: tuple(chain.from_iterable(batches)))

        return visible_editors(context, editors, partial(self.enabled, identity)).bind(prepared)

    def evaluated(self, signal: Signal, identity: Identity, ref: AreaRef, metrics: Metrics, request: ScopeRequest, token: object) -> Outcome[None]:
        """Samples inside the editor that requested the chart."""

        def built(scene: bpy.types.Scene, sample: ScopeSample) -> Outcome[Chart]:
            ungraded, graded, working = sample
            config = PyOpenColorIO.GetCurrentConfig()
            pixels = graded.default_value(ungraded)
            match self.kind:
                case ScopeKind.STOP_HISTOGRAM:
                    return stop_histogram_scope(config, metrics, ungraded, working=working, graded=graded, corner=self.corner)
                case ScopeKind.VECTORSCOPE:
                    return vectorscope_scope(config, metrics, pixels, working=working, corner=self.corner)
                case ScopeKind.CHROMATICITY:
                    return chromaticity_scope(config, metrics, pixels, viewed(scene), working=working, corner=self.corner)

        def in_region(scene: bpy.types.Scene, at: Located) -> Outcome[None]:
            def publish(sample: ScopeSample) -> Outcome[None]:
                return built(scene, sample).bind(lambda chart: signal.fired(changed=self.charts[identity].published(ref, token, chart)))

            with at.override:
                return self.source(identity, scene).bind(lambda found: found.map(publish).default_value(Ok(None)))

        match Located.resolve(ref):
            case Some(Located(area=bpy.types.Area(spaces=spaces)) as at) if isinstance(editor := spaces.active, bpy.types.SpaceImageEditor):
                scene, _, view = displayed(at.window.scene, editor)
                return at.within().bind(partial(in_region, scene)) if view == request.view else Ok(None)
            case _:
                return Ok(None)

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds scope cache, event-driven feed, and cached `POST_PIXEL` chart overlay."""
        signal = Signal()
        overlay = overlaid(partial(self.chart, identity), Chart.drawn, self.shown, (signal,))
        feed = partial(self.fed, signal, overlay.area)

        def changed() -> Outcome[None]:
            PreviewQueue.invalidate(identity, feed=feed)
            return signal.fired()

        with Latest.invalidating(identity, self.charts, lambda req, scene: req.fingerprint.scene_uid == scene.session_uid, signal.fired) as lifecycle:
            editor = bpy.types.SpaceImageEditor
            yield Ok((*lifecycle, PreviewFeed(feed=feed), overlay, *Subscription.on(editor, "image", "render_slot", "render_stage", "render_display_compositor", body=changed)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DEFAULT_TONE_WINDOW",
    "ScopeKind",
    "ScopeOverlay",
    "ScopeSample",
    "ToneResponse",
    "chromaticity_scope",
    "compositing_log_window",
    "default_encoding",
    "stop_histogram_scope",
    "vectorscope_scope",
]
