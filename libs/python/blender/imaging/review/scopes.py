"""Scopes of the picture an editor shows: histogram, vectorscope and chromaticity, counted off-draw and cached."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from enum import auto, Enum
from functools import cached_property, partial
from itertools import chain
import math
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, snd, Some
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.geometry import Geometry
from rasm.addons.drawing.overlays import Overlay, RedrawSignal
from rasm.addons.drawing.plots import GridLines, Plot, PlotLabel
from rasm.addons.image_editor.viewers import image_editors, image_shown
from rasm.addons.lifecycle.callbacks import Subscription
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declarations
from rasm.addons.screens.areas import AreaQuery, AreaRef, EditorArea
from rasm.addons.theme import Color
from rasm.datablocks.rna.conditions import Condition
from rasm.image_data.color.management import display_view
from rasm.rasters.analysis.scopes import Chromaticity, density_trace, StopHistogram, Vectorscope
from rasm.rasters.color.colorimetry import diagram_extent, spectral_locus
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import accumulated, Outcome
from rasm.render.capture.slots import shown_slot, slots_of
from rasm.render.previews.cache import PreviewCache
from rasm.render.previews.editors import scheduled, visible_editors
from rasm.render.previews.pending import PreviewJob
from rasm.render.previews.queue import PreviewFeed, PreviewQueue
from rasm.render.previews.revisions import PreviewState, REVISIONS

# --- [TYPES] ----------------------------------------------------------------------------

type ScopeSample = tuple[NDArray[numpy.float32], Option[NDArray[numpy.float32]], str]


class ScopeKind(Enum):
    """Cached off-draw scope family."""

    STOP_HISTOGRAM = auto()
    VECTORSCOPE = auto()
    CHROMATICITY = auto()


class ScopeRequest(msgspec.Struct, frozen=True, kw_only=True):
    """What a scope charts: the state of the scene and what its editor shows."""

    fingerprint: PreviewState
    view: tuple[int, str | None, str, str, int | None]


class ScopeOverlay(msgspec.Struct, frozen=True, kw_only=True, dict=True, eq=False):
    """Displays a cached scope for the currently selected native image source, `units` button heights wide."""

    kind: ScopeKind
    source: Callable[[Addon, bpy.types.Scene], Outcome[Option[ScopeSample]]]
    enabled: Callable[[Addon, bpy.types.Screen], Outcome[bool]] = lambda _addon, _screen: Ok(True)
    shown: Condition = msgspec.field(default_factory=lambda: image_shown("RENDER_RESULT"))
    units: float = 10.0
    anchor: float = 0.0

    @cached_property
    def _charts(self) -> Resource[PreviewCache[AreaRef, ScopeRequest, Plot]]:
        """Holds published charts for the visible editors of this scope."""
        return Resource(made=lambda _addon: nullcontext(PreviewCache()))

    def chart(self, addon: Addon) -> Outcome[Option[Plot]]:
        """Reads the chart for the slot and source selected in the drawing editor."""
        context = bpy.context
        match context.window, context.area, context.scene, context.space_data:
            case bpy.types.Window() as window, bpy.types.Area() as area, bpy.types.Scene() as scene, bpy.types.SpaceImageEditor() as editor:
                effective, _, view = displayed(scene, editor)
                revision = REVISIONS[addon].revision(effective)
                return self.enabled(addon, window.screen).map(
                    lambda on: AreaRef.of(window, area).filter(lambda _: on).bind(self._charts[addon].shown).filter(lambda row: (row[0].fingerprint.revision, row[0].view) == (revision, view)).map(snd)
                )
            case _:
                return Ok(NOTHING)

    def fed(self, signal: RedrawSignal, editors: AreaQuery, addon: Addon, context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
        """Queues missing charts for each visible editor and exact native source."""
        latest = self._charts[addon]

        def queued(ref: AreaRef, scene: bpy.types.Scene, editor: bpy.types.SpaceImageEditor) -> Outcome[tuple[PreviewJob, ...]]:
            effective, slot, view = displayed(scene, editor)
            request = ScopeRequest(fingerprint=REVISIONS[addon].fingerprint(effective, slot=slot), view=view)
            return scheduled(latest, signal, ref, request, partial(self._evaluated, signal, addon, ref, request))

        def prepared(visible: tuple[EditorArea, ...]) -> Outcome[tuple[PreviewJob, ...]]:
            wanted = {ref: (at.window.scene, space) for at in visible for space in (at.area.spaces.active,) if isinstance(space, bpy.types.SpaceImageEditor) for ref in at.ref.to_list()}
            seq.iter(latest.held.__delitem__)(latest.held.keys() - wanted.keys())
            return accumulated(queued(ref, *source) for ref, source in wanted.items()).map(lambda batches: tuple(chain.from_iterable(batches)))

        return visible_editors(context, editors, partial(self.enabled, addon)).bind(prepared)

    def _evaluated(self, signal: RedrawSignal, addon: Addon, ref: AreaRef, request: ScopeRequest, token: object) -> Outcome[None]:
        """Samples inside the editor that requested the chart."""

        def built(scene: bpy.types.Scene, sample: ScopeSample) -> Outcome[Plot]:
            ungraded, graded, working = sample
            config = PyOpenColorIO.GetCurrentConfig()
            pixels = graded.default_value(ungraded)
            match self.kind:
                case ScopeKind.STOP_HISTOGRAM:
                    return stop_histogram_scope(config, ungraded, working=working, graded=graded, units=self.units, anchor=self.anchor)
                case ScopeKind.VECTORSCOPE:
                    return vectorscope_scope(config, pixels, working=working, units=self.units, anchor=self.anchor)
                case ScopeKind.CHROMATICITY:
                    return chromaticity_scope(config, pixels, display_view(scene), working=working, units=self.units, anchor=self.anchor)

        def in_region(scene: bpy.types.Scene, at: EditorArea) -> Outcome[None]:
            def publish(sample: ScopeSample) -> Outcome[None]:
                return built(scene, sample).bind(lambda chart: signal.fired(changed=self._charts[addon].published(ref, token, chart)))

            with at.override:
                return self.source(addon, scene).bind(lambda found: found.map(publish).default_value(Ok(None)))

        match ref.resolve():
            case Some(EditorArea(area=bpy.types.Area(spaces=spaces)) as at) if isinstance(editor := spaces.active, bpy.types.SpaceImageEditor):
                scene, _, view = displayed(at.window.scene, editor)
                return at.within().bind(partial(in_region, scene)) if view == request.view else Ok(None)
            case _:
                return Ok(None)

    @contextmanager
    def declarations(self, addon: Addon) -> Generator[Outcome[Declarations]]:
        """Holds scope cache, event-driven feed, and cached `POST_PIXEL` chart overlay."""
        signal = RedrawSignal()
        overlay = Overlay(area=image_editors(self.shown), read=lambda _metrics: self.chart(addon), draw=Plot.drawn, triggers=(signal,))
        feed = partial(self.fed, signal, overlay.area)

        def changed() -> Outcome[None]:
            PreviewQueue.invalidate(addon, feed=feed)
            return signal.fired()

        with PreviewCache.invalidating(addon, self._charts, lambda req, scene: req.fingerprint.scene_uid == scene.session_uid, signal.fired) as lifecycle:
            editor = bpy.types.SpaceImageEditor
            yield Ok((*lifecycle, PreviewFeed(feed=feed), overlay, Subscription(editor, ("image", "render_slot", "render_stage", "render_display_compositor"), changed)))


# --- [VALUES] ---------------------------------------------------------------------------

_MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)

# --- [OPERATIONS] -----------------------------------------------------------------------


def displayed(scene: bpy.types.Scene, editor: bpy.types.SpaceImageEditor) -> tuple[bpy.types.Scene, int | None, tuple[int, str | None, str, str, int | None]]:
    """Reads the native scene, slot, and display selection made in an editor."""
    effective = (editor.render_scene or scene) if editor.is_render_viewer else scene
    slot = shown_slot(effective, editor).map(lambda shown: shown[1]).to_optional()
    index = None if slot is None else slots_of(effective).index(slot)
    image = editor.image
    return effective, index, (effective.session_uid, None if slot is None else slot.name, editor.render_stage, editor.render_display_compositor, image.session_uid if image is not None else None)


# --- [PIXELS]


def stop_histogram_scope(
    config: PyOpenColorIO.Config,
    ungraded: NDArray[numpy.float32],
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    graded: Option[NDArray[numpy.float32]] = NOTHING,
    bins: int = 112,
    units: float = 10.0,
    caption: tuple[str, ...] = (),
    anchor: float = 0.0,
) -> Outcome[Plot]:
    """Evaluates working-space `StopHistogram` off-draw and builds a cached `Plot`."""

    def charted(histogram: StopHistogram) -> Plot:
        notes = caption or (
            f"Stop Histogram ({working.name if isinstance(working, WorkingSpace) else working})",
            f"Low {histogram.clipped.low_percent:.1f}%  High {histogram.clipped.high_percent:.1f}%",
        )
        return stop_histogram_plot(histogram.ungraded, (histogram.low_stop, histogram.high_stop), graded=histogram.graded.to_optional(), units=units, caption=notes, anchor=anchor)

    return StopHistogram.of(config, ungraded, working=working, graded=graded.to_optional(), bins=bins).map(charted)


def vectorscope_scope(
    config: PyOpenColorIO.Config,
    plane: NDArray[numpy.float32],
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    cells: tuple[int, int] = (96, 96),
    units: float = 10.0,
    zoom: float = 1.0,
    targets: tuple[tuple[str, float, float], ...] = (),
    caption: tuple[str, ...] = (),
    anchor: float = 1.0,
) -> Outcome[Plot]:
    """Evaluates working-space `Vectorscope` off-draw and builds a cached `Plot` from populated `(Cb, Cr)` bins."""

    def charted(scope: Vectorscope) -> Plot:
        centers, weights = density_trace(scope.trace)
        notes = caption or (f"Vectorscope ({working.name if isinstance(working, WorkingSpace) else working})",)
        return vectorscope_plot(((centers - 0.5) / zoom)[:, ::-1], weights, targets=targets, units=units, caption=notes, anchor=anchor)

    return Vectorscope.of(config, plane, cells, zoom=zoom, working=working).map(charted)


def chromaticity_scope(
    config: PyOpenColorIO.Config,
    plane: NDArray[numpy.float32],
    view: DisplayView,
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    cells: tuple[int, int] = (96, 96),
    units: float = 10.0,
    caption: tuple[str, ...] = (),
    anchor: float = 1.0,
) -> Outcome[Plot]:
    """Evaluates working-space CIE 1931 `Chromaticity` off-draw and builds a cached `Plot` with spectral locus and gamut triangles."""
    extent = diagram_extent()
    right, top = map(float, extent)

    def loop(samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return numpy.vstack((samples, samples[:1]))

    def charted(chrom: Chromaticity) -> Plot:
        centers, weights = density_trace(chrom.trace)
        colors = numpy.column_stack((numpy.broadcast_to(Plot.trace_color[:3], (weights.size, 3)), Plot.trace_color[3] * weights))
        ticks_x, ticks_y = (tuple(step for step in steps if step < bound) for bound, steps in ((right, (0.2, 0.4, 0.6)), (top, (0.2, 0.4, 0.6, 0.8))))
        traces = (
            Geometry.of("LINE_STRIP", loop(spectral_locus()), (1.0, 1.0, 1.0, 0.35), width=1.25),
            Geometry.of("LINE_STRIP", loop(chrom.working[:3]), (0.35, 0.78, 1.0, 0.85), width=1.5),
            *(Geometry.of("LINE_STRIP", loop(disp[:3]), (1.0, 0.72, 0.35, 0.85), width=1.25) for disp in chrom.display.to_list()),
            *((Geometry.of("POINTS", centers * extent, colors, blend="ADDITIVE"),) if weights.size else ()),
        )
        notes = caption or (f"CIE xy ({working.name if isinstance(working, WorkingSpace) else working})",)
        return Plot(
            width=units,
            height=units,
            x=(0.0, right),
            y=(0.0, top),
            grids=(GridLines(x=ticks_x, y=ticks_y),),
            geometry=traces,
            labels=(PlotLabel(text="x", x=right, y=0.0, anchor=1.0), PlotLabel(text="y", x=0.0, y=0.92 * top)),
            caption=notes,
            anchor=anchor,
        )

    return Chromaticity.of(config, plane, view, cells, extent, working=working).map(charted)


# --- [MEASUREMENTS]


def stop_histogram_plot(
    counts: NDArray[numpy.intp],
    stops: tuple[float, float],
    *,
    graded: NDArray[numpy.intp] | None = None,
    major_stops: tuple[float, ...] = (-6.0, -3.0, 0.0, 3.0),
    color: Color = Plot.trace_color,
    graded_color: Color = (0.35, 0.78, 1.0, 0.85),
    units: float = 10.0,
    caption: tuple[str, ...] = (),
    anchor: float = 0.0,
) -> Plot:
    """Plots how many pixels fall in each equal part of a range of exposure stops, before and after a grade on one scale."""
    low, high = stops
    shown = tuple(stop for stop in major_stops if low <= stop <= high)
    traces = ((counts, color), *(() if graded is None else ((graded, graded_color),)))
    peak = max(float(held.max(initial=0)) for held, _ in traces) or 1.0

    def trace(held: NDArray[numpy.intp], ink: Color) -> Geometry:
        return Geometry.of("LINE_STRIP", numpy.column_stack((low + (numpy.arange(held.size) + 0.5) * (high - low) / held.size, held / peak)), ink, width=1.5, blend="ADDITIVE")

    return Plot(
        width=units,
        height=units * 0.5,
        x=stops,
        grids=(
            GridLines(x=tuple(float(stop) for stop in range(math.ceil(low), math.floor(high) + 1) if stop not in major_stops), y=(0.25, 0.5, 0.75), color=(1.0, 1.0, 1.0, 0.08)),
            GridLines(x=shown, y=(1.0,), color=_MAJOR),
        ),
        geometry=tuple(trace(held.ravel(), ink) for held, ink in traces if held.size > 1),
        labels=(
            PlotLabel(text=f"{low:g}", x=low, y=0.0),
            *(PlotLabel(text=f"{stop:+g}" if stop > 0.0 else f"{stop:g}", x=stop, y=0.0, anchor=0.5) for stop in shown if low < stop < high),
            PlotLabel(text=f"{high:+g}" if high > 0.0 else f"{high:g}", x=high, y=0.0, anchor=1.0),
        ),
        caption=caption,
        anchor=anchor,
    )


def vectorscope_plot(
    chroma: NDArray[numpy.float32],
    weights: NDArray[numpy.float32] | None = None,
    *,
    targets: tuple[tuple[str, float, float], ...] = (),
    skin_angle: float = math.radians(123.0),
    color: Color = Plot.trace_color,
    units: float = 10.0,
    caption: tuple[str, ...] = (),
    anchor: float = 1.0,
) -> Plot:
    """Plots rows of (Cb, Cr) within half a unit of gray, each point as strong as its weight, over rings, the skin tone line and named targets."""
    turns = numpy.linspace(0.0, math.tau, 97)
    circle = numpy.column_stack((numpy.cos(turns), numpy.sin(turns)))
    half = 0.15 / units
    corners = numpy.array(((-half, -half), (half, -half), (half, half), (-half, half)))
    outline = numpy.stack((corners, numpy.roll(corners, -1, axis=0)), axis=1).reshape(-1, 2)
    centers = numpy.array([(cb, cr) for _, cb, cr in targets]).reshape(-1, 1, 2)
    colors = color if weights is None else numpy.column_stack((numpy.broadcast_to(color[:3], (len(chroma), 3)), color[3] * numpy.clip(weights, 0.0, 1.0)))
    return Plot(
        width=units,
        height=units,
        x=(-0.5, 0.5),
        y=(-0.5, 0.5),
        grids=(GridLines(x=(0.0,), y=(0.0,)),),
        geometry=(
            *(Geometry.of("LINE_STRIP", circle * radius, _MAJOR if radius == 0.48 else (1.0, 1.0, 1.0, 0.2)) for radius in (0.12, 0.24, 0.36, 0.48)),
            Geometry.of("LINES", ((0.0, 0.0), (0.48 * math.cos(skin_angle), 0.48 * math.sin(skin_angle))), (1.0, 0.72, 0.45, 0.6), width=1.25),
            *((Geometry.of("LINES", centers + outline, _MAJOR),) if targets else ()),
            *((Geometry.of("POINTS", chroma, colors, blend="ADDITIVE"),) if len(chroma) else ()),
        ),
        labels=tuple(PlotLabel(text=name, x=cb, y=cr, anchor=0.5) for name, cb, cr in targets),
        caption=caption,
        anchor=anchor,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ScopeKind", "ScopeOverlay", "ScopeSample", "chromaticity_scope", "stop_histogram_plot", "stop_histogram_scope", "vectorscope_plot", "vectorscope_scope"]
