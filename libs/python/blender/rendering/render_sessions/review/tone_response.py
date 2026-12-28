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
from rasm.image_data.color.views import working_space

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.addons.registration.resources import Resource
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import context_member
from rasm.editors.drawing.canvas import Canvas, RoundedRect
from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.overlays import Overlay, RedrawSignal
from rasm.editors.drawing.plots import DrawnPlot, GridLines, Plot, PlotLabel
from rasm.editors.elements.menus import Append
from rasm.editors.image_editor.viewers import image_editors, image_shown
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout
from rasm.editors.rectangles import Rect
from rasm.editors.screens.areas import AreaQuery
from rasm.editors.theme import Metrics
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

VIEWER_IMAGE: Final[Condition] = image_shown("COMPOSITING")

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
    def stops(self) -> NDArray[numpy.float32]:
        """Exposure stops from middle gray at the center of each column."""
        low, high = self.window
        half = 0.5 * (high - low) / self.columns
        return numpy.linspace(low + half, high - half, self.columns, dtype=numpy.float32)


TONE_LATEST: Final = Resource[PreviewCache[int, ToneRequest, Plot]](made=lambda _identity: nullcontext(PreviewCache()))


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

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Plot]]:
        """Returns the cached chart for the active scene and plot width."""
        return self._charted(identity, metrics).map(lambda shown: shown.map(snd))

    def _charted(self, identity: Identity, metrics: Metrics) -> Outcome[Option[tuple[ToneRequest, Plot]]]:
        columns = self.units * metrics.unit

        def shown(held: ResponseChart) -> Option[tuple[ToneRequest, Plot]]:
            return (
                context_member(bpy.context, bpy.types.Scene)
                .to_option()
                .filter(lambda _: held.shown)
                .bind(lambda scene: TONE_LATEST[identity].shown(scene.session_uid))
                .filter(lambda pair: pair[0].columns == columns)
            )

        return context_member(bpy.context, bpy.types.Screen).to_option().map(lambda screen: CHARTED.read(identity, screen).map(shown)).default_value(Ok(NOTHING))

    # --- [DEMAND]

    def fed(self, signal: RedrawSignal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[PreviewJob, ...]]:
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
    def _rendered(signal: RedrawSignal, identity: Identity, request: ToneRequest, token: object) -> Outcome[None]:
        """Samples levels off-draw through compositor entries and publishes the compiled `Chart` while wanted."""
        stops = request.stops
        levels = (GRAY * numpy.exp2(stops)).astype(numpy.float32)

        def plotted(values: NDArray[numpy.float32]) -> Plot:
            return Plot(
                width=float(request.columns),
                height=request.columns * 0.5,
                x=request.window,
                grids=(GridLines(y=request.codes),),
                geometry=(Geometry.of("LINE_STRIP", numpy.column_stack((stops, values[0, :, :3].mean(axis=1))), Plot.trace_color, blend="ADDITIVE", width=1.5),),
                labels=tuple(PlotLabel(text=f"{level:.2%}", x=request.window[0], y=code) for level, code in zip(ToneResponse.levels, request.codes, strict=True)),
                caption=(label(ToneResponse.key),),
            )

        return (
            request.sampling
            .sampled(identity, numpy.repeat(levels[None, :, None], 3, axis=2))
            .map(plotted)
            .bind(lambda chart: signal.fired(changed=TONE_LATEST[identity].published(request.sampling.scene.uid, token, chart)))
        )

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
        return Append(
            target=IMAGE_HT_header, rows=(Layout(rows=(Property(target=Member(root=CHARTED, path=("shown",)), keywords={"icon_only": True}, icon=Some("GRAPH")),), visible=Some(VIEWER_IMAGE)),)
        )

    # --- [REGISTRATION]

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds request cache, screen switch, event-driven preview feed, and cached `POST_PIXEL` chart overlay."""
        signal = RedrawSignal()
        frames: dict[tuple[int, int], tuple[ToneRequest, DrawnPlot]] = {}

        def read(metrics: Metrics) -> Outcome[Option[Option[tuple[ToneRequest, Plot]]]]:
            return self._charted(identity, metrics).map(Some)

        def painted(shown: Option[tuple[ToneRequest, Plot]], canvas: Canvas) -> None:
            key = canvas.region.as_pointer(), canvas.space.as_pointer()
            match shown:
                case Some((request, chart)):
                    if (presented := chart.drawn(canvas)) is not None:
                        frames[key] = request, presented
                case _:
                    frames.pop(key, None)

        def hover(shown: Option[tuple[ToneRequest, Plot]], canvas: Canvas) -> None:
            match shown, frames.get((canvas.region.as_pointer(), canvas.space.as_pointer())):
                case Some((current, _)), (request, presented) if request.sampling.scene == current.sampling.scene and presented.extent == canvas.extent:
                    self._probe(presented, canvas)
                case _:
                    pass

        overlay = Overlay(area=image_editors(VIEWER_IMAGE), read=read, draw=painted, triggers=(signal, (CHARTED, "shown")))
        probe = msgspec.structs.replace(overlay, draw=hover, triggers=(), cursor="IMAGE_EDITOR")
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
