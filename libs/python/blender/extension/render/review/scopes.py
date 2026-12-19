"""Reference chart placements, off-draw cached OCIO scopes (stop histogram, vectorscope, chromaticity), and working-space tone response curves."""

from collections import OrderedDict
from collections.abc import Callable, Generator
from contextlib import contextmanager, nullcontext
from enum import auto, Enum, StrEnum
from functools import partial
import math
from typing import Annotated, ClassVar, Final, Self

from bl_ui.space_image import IMAGE_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, option, snd, Some, try_downcast
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.analysis.metering import Chromaticity, StopHistogram, Vectorscope
from rasm.imaging.color.calibration import ChartPlacement, Colors, converted_colors, PublishedChart
from rasm.imaging.color.colorimetry import diagram_extent, spectral_locus
from rasm.imaging.color.processors import converted_image, DisplayView, GRAY, staged, WorkingSpace
from rasm.imaging.files.buffers import applied, rgba
from rasm.imaging.files.images import ImageFile
from rasm.imaging.geometry.frames import Homography, Quad
from rasm.imaging.geometry.panoramas import PanoramaView
from rasm.records import accumulated, Fault, joined, label, Outcome, Reason

from ...data.ids.ids import Handle
from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource
from ...data.rna.conditions import Condition, Setting
from ...data.rna.paths import root_in
from ...data.rna.properties import enum_choices
from ...settings.attachments import Attached, Attachment, Stored
from ...ui.drawing.canvas import Align, Canvas, DrawType
from ...ui.drawing.charts import Chart, GRID, Label, Layer, ruled, stop_histogram_chart, TRACE, vectorscope_chart
from ...ui.drawing.handlers import DrawingPart, HandlerRefresh, Signal
from ...ui.elements.menus import Append
from ...ui.images.views import framed, image_type, overlaid, RESULT
from ...ui.layout.members import Member
from ...ui.layout.rows import Layout, Property
from ...ui.resources.theme import Color, Metrics
from ...ui.screens.areas import AreaQuery, render_viewer_image
from ..color.buffers import editor_view, normalized, viewing_processor
from ..color.spaces import file_colorspace, viewed
from ..previews.fingerprints import depsgraph_revision, hot_fingerprint, HotFingerprint
from ..previews.queue import Job, Latest, PreviewFeed, Rank
from ..previews.runtime import PreviewScene, Sampling
from .history import RenderHistory

# --- [TYPES] ----------------------------------------------------------------------------


class Need(StrEnum):
    """Chart requirement, each value the report template of its fault over the subject lacking it."""

    PLACED = "Requires {subject} chart corners bounding a convex quad in view"
    SAMPLED = "Requires every {subject} patch sampled"
    CHOSEN = "Requires {subject} image with sampled chart"
    MATCHED = "Requires target on source chart {subject}"
    LIT = "Requires lit neutral patch in {subject} and target"


class ScopeKind(Enum):
    """Cached off-draw scope family."""

    STOP_HISTOGRAM = auto()
    VECTORSCOPE = auto()
    CHROMATICITY = auto()
    TONE_RESPONSE = auto()


type EntrySelector = Callable[[Identity, bpy.types.Scene], tuple[tuple[bpy.types.SceneCompositorEffect, ...], bool]]
type ClosingView = Callable[[Identity, bpy.types.Scene, tuple[bpy.types.SceneCompositorEffect, ...]], Option[DisplayView]]
type GuideEncoding = Callable[[Identity, bpy.types.Scene, PyOpenColorIO.Config], Outcome[tuple[DisplayView, PyOpenColorIO.Processor]]]
type ScopeSample = tuple[NDArray[numpy.float32], Option[NDArray[numpy.float32]], str]

# --- [CONSTANTS] ------------------------------------------------------------------------

DEFAULT_TONE_WINDOW: Final[tuple[float, float]] = (-8.0, 6.0)
VIEWER_IMAGE: Final[Setting] = image_type(("COMPOSITING",))
SPECTRUM_COLOR: Final[Color] = (1.0, 1.0, 1.0, 0.35)
WORKING_GAMUT_COLOR: Final[Color] = (0.35, 0.78, 1.0, 0.85)
DISPLAY_GAMUT_COLOR: Final[Color] = (1.0, 0.72, 0.35, 0.85)
DEFAULT_SCOPE_CACHE_CAPACITY: Final = 32
MAX_PATCH_CACHE: Final = 64

# --- [MODELS] ---------------------------------------------------------------------------


class PlacedChart(msgspec.Struct, frozen=True, kw_only=True):
    """Chart placement on an image and optional color-managed patch means."""

    placement: ChartPlacement = ChartPlacement()
    samples: Colors = ()
    colorspace: str = PyOpenColorIO.ROLE_SCENE_LINEAR

    def sampled(self, config: PyOpenColorIO.Config) -> Outcome[Option[Colors]]:
        """Returns sampled patch means in the current scene-linear space, absent before sampling."""
        return converted_colors(config, self.colorspace, PyOpenColorIO.ROLE_SCENE_LINEAR, self.samples).map(Some) if self.samples else Ok(NOTHING)

    def positioned(self, placement: ChartPlacement) -> Self:
        """Returns a changed placement without measurements from its prior patch footprints."""
        return self if placement == self.placement else msgspec.structs.replace(self, placement=placement, samples=())


class ChartImage(bpy.types.PropertyGroup):
    """Chart over an image: whether it draws, the chart a placement positions, and its patch fill opacity, its placement and samples stored on the group."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Show Chart", description="Draw chart and handles over image", default=True)]
    chart: Annotated[str, bpy.props.EnumProperty(name="Chart", description="Chart a placement positions", items=enum_choices(PublishedChart))]
    opacity: Annotated[float, bpy.props.FloatProperty(name="Opacity", description="Patch fill opacity", subtype="FACTOR", min=0.0, max=1.0, default=0.5)]


class ResponseChart(bpy.types.PropertyGroup):
    """Screen switch charting the tone response over the Viewer image."""

    shown: Annotated[bool, bpy.props.BoolProperty(name="Tone Response", description="Chart the tone and formation response over the Viewer image")]


class ScopeKey(msgspec.Struct, frozen=True, kw_only=True):
    """Cache key for an off-draw evaluated scope `Chart` keyed on full L1 `HotFingerprint` (scene, frame, slot, revision, effects) and viewing state."""

    fingerprint: HotFingerprint
    kind: ScopeKind
    width: int
    working_space: str
    view_key: tuple[str, str, str | None, float, float]


class ScopeCache(msgspec.Struct, kw_only=True):
    """Bounded LRU cache storing compiled off-draw scope `Chart` objects without pixel reads on redraw."""

    capacity: int = DEFAULT_SCOPE_CACHE_CAPACITY
    entries: OrderedDict[ScopeKey, Chart] = msgspec.field(default_factory=OrderedDict)

    def get(self, key: ScopeKey) -> Option[Chart]:
        """Returns cached chart for `key` and refreshes its recency."""
        found = self.entries.get(key)
        if found is None:
            return NOTHING
        self.entries.move_to_end(key)
        return Some(found)

    def put(self, key: ScopeKey, chart: Chart) -> Chart:
        """Stores `chart` under `key` and evicts least-recently-used entries beyond capacity."""
        self.entries[key] = chart
        self.entries.move_to_end(key)
        overflow = len(self.entries) - self.capacity
        if overflow > 0:

            def evict(_: int) -> None:
                self.entries.popitem(last=False)

            seq.iter(evict)(range(overflow))
        return chart

    def clear(self) -> None:
        """Evicts all cached scope charts."""
        self.entries.clear()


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
    kind: ScopeKind
    width: int


# --- [STATE] ----------------------------------------------------------------------------

CHARTED: Final = Attachment(key="tone_response", form=ResponseChart, owner=bpy.types.Screen)
TONE_LATEST: Final = Resource[Latest[int, ToneRequest, Chart]](made=lambda _identity: nullcontext(Latest()))
SCOPE_LATEST: Final = Resource[Latest[tuple[int, ScopeKind], ScopeRequest, Chart]](made=lambda _identity: nullcontext(Latest()))
SCOPE_CACHE: Final = Resource[ScopeCache](made=lambda _identity: nullcontext(ScopeCache()), renewed=Some(lambda _held: ScopeCache()))
PATCH_CACHE: Final = Resource[OrderedDict[tuple[int, str, float, str, int], tuple[Layer, Layer]]](made=lambda _identity: nullcontext(OrderedDict()), renewed=Some(lambda _held: OrderedDict()))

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
    view = viewed(scene)
    return DisplayView.for_encoding(config, view.display, working=file_colorspace().working).bind(
        lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, config.getName() or config, member=f"display encoding {view.display}"))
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
        notes = caption or (f"Stop Histogram ({working.name if isinstance(working, WorkingSpace) else working})", f"Low {histogram.low_percent:.1f}%  High {histogram.high_percent:.1f}%")
        return stop_histogram_chart(metrics, histogram.ungraded, graded=histogram.graded, stop_range=(histogram.low_stop, histogram.high_stop), caption=notes, corner=corner)

    return StopHistogram.of(config, ungraded, working=working, graded=graded.to_optional(), bins=bins).map(charted)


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
        density = scope.trace
        rows, cols = density.shape
        nonzero_r, nonzero_c = numpy.nonzero(density > 0.0)
        reach = 0.5 / zoom
        if nonzero_r.size > 0:
            cb_coords = -reach + (nonzero_c.astype(numpy.float32) + numpy.float32(0.5)) * (2.0 * reach / cols)
            cr_coords = -reach + (nonzero_r.astype(numpy.float32) + numpy.float32(0.5)) * (2.0 * reach / rows)
            counts = density[nonzero_r, nonzero_c]
            log_counts = numpy.log1p(counts)
            peak = float(log_counts.max())
            weights: Option[NDArray[numpy.float32]] = Some((log_counts / peak).astype(numpy.float32) if peak > 0.0 else numpy.ones_like(cb_coords))
        else:
            cb_coords = numpy.empty(0, dtype=numpy.float32)
            cr_coords = numpy.empty(0, dtype=numpy.float32)
            weights = NOTHING
        notes = caption or (f"Vectorscope ({working.name if isinstance(working, WorkingSpace) else working})",)
        return vectorscope_chart(metrics, cb_coords, cr_coords, weights=weights, targets=targets, caption=notes, corner=corner)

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

    def triangle(primaries: NDArray[numpy.float64]) -> NDArray[numpy.float32]:
        loop = numpy.vstack((primaries[:3], primaries[:1]))
        return numpy.ascontiguousarray(loop / extent, dtype=numpy.float32)

    def charted(chrom: Chromaticity) -> Chart:
        locus = spectral_locus()
        closed_locus = numpy.vstack((locus, locus[:1]))
        locus_norm = numpy.ascontiguousarray(closed_locus / extent, dtype=numpy.float32)
        density = chrom.trace
        nx, ny = density.shape
        idx_x, idx_y = numpy.nonzero(density > 0.0)
        point_layers: tuple[Layer, ...]
        if idx_x.size > 0:
            px = (idx_x.astype(numpy.float32) + numpy.float32(0.5)) / numpy.float32(nx)
            py = (idx_y.astype(numpy.float32) + numpy.float32(0.5)) / numpy.float32(ny)
            counts = density[idx_x, idx_y]
            log_counts = numpy.log1p(counts)
            peak = float(log_counts.max())
            alpha = (log_counts / peak).astype(numpy.float32) if peak > 0.0 else numpy.ones(idx_x.size, dtype=numpy.float32)
            colors = numpy.column_stack((numpy.full((idx_x.size, 3), TRACE[:3], dtype=numpy.float32), TRACE[3] * alpha)).astype(numpy.float32)
            point_layers = (Layer.of("POINTS", numpy.column_stack((px, py)).astype(numpy.float32), colors, blend="ADDITIVE"),)
        else:
            point_layers = ()
        ticks_x = tuple(step / float(extent_f32[0]) for step in (0.2, 0.4, 0.6) if step < float(extent_f32[0]))
        ticks_y = tuple(step / float(extent_f32[1]) for step in (0.2, 0.4, 0.6, 0.8) if step < float(extent_f32[1]))
        layers = (
            Layer.of("LINES", ruled(ticks_x, ticks_y), GRID),
            Layer.of("LINE_STRIP", locus_norm, SPECTRUM_COLOR, width=1.25),
            Layer.of("LINE_STRIP", triangle(chrom.working), WORKING_GAMUT_COLOR, width=1.5),
            *(Layer.of("LINE_STRIP", triangle(disp), DISPLAY_GAMUT_COLOR, width=1.25) for disp in chrom.display.to_list()),
            *point_layers,
        )
        notes = caption or (f"CIE xy ({working.name if isinstance(working, WorkingSpace) else working})",)
        return Chart(width=side, height=side, layers=layers, labels=(Label(text="x", x=1.0, y=0.0, align=Align.END), Label(text="y", x=0.0, y=0.92, align=Align.START)), caption=notes, corner=corner)

    return Chromaticity.of(config, plane, view, cells, extent, working=working).map(charted)


# --- [SERVICES] -------------------------------------------------------------------------


class Charting(msgspec.Struct, frozen=True, kw_only=True):
    """Reference charts read from and drawn over images using cached OCIO CPU processors."""

    # --- [STATE]

    charts: ClassVar[Attachment[ChartImage]] = Attachment(key="chart", form=ChartImage, owner=bpy.types.Image)
    placed: ClassVar[Stored[PlacedChart]] = Stored(name="placed", decoder=msgspec.msgpack.Decoder(PlacedChart))
    views: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="chart_view", saved=Saved.USED)
    imaged: ClassVar[Condition] = RESULT | image_type(("IMAGE",))

    # --- [READS]

    def shown(self, identity: Identity, context: bpy.types.Context) -> Option[tuple[bpy.types.Image, bpy.types.Image]]:
        """Returns the chart's image owner and actual shown image, resolving Blender 5.4 Render Viewer images cleanly."""

        def editor_image(space: bpy.types.SpaceImageEditor) -> Option[bpy.types.Image]:
            return root_in(bpy.types.Scene, context).bind(lambda scene: render_viewer_image(scene, space)).or_else_with(lambda: option.of_optional(space.image))

        return (
            root_in(bpy.types.SpaceImageEditor, context)
            .bind(editor_image)
            .map(lambda image: (self.views.marked(identity, image).bind(lambda mark: mark.of).bind(lambda block: option.of_optional(try_downcast(bpy.types.Image, block))).default_value(image), image))
        )

    def charted(self, identity: Identity, context: bpy.types.Context) -> Outcome[Option[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]]]:
        """Returns the shown image's drawn chart, its panorama's chart for a chart view image, `Nothing` while the editor shows no charted image."""

        def held(chart: Attached[ChartImage], image: bpy.types.Image, shown: bpy.types.Image) -> Outcome[Option[tuple[bpy.types.Image, PlacedChart, Attached[ChartImage], bpy.types.Image]]]:
            return self.kept(chart, image).map(
                lambda found: found.filter(lambda kept: chart.struct(image).shown and (kept.placement.panorama is not None) == (image != shown)).map(lambda kept: (image, kept, chart, shown))
            )

        return self.charts.bound(identity).bind(lambda chart: self.shown(identity, context).starmap(lambda image, shown: held(chart, image, shown)).default_value(Ok(NOTHING)))

    def kept(self, chart: Attached[ChartImage], image: bpy.types.Image) -> Outcome[Option[PlacedChart]]:
        """Returns an image's stored chart, `Nothing` for an image no write left a chart on, its attachment group left uncreated."""
        return self.placed.read(chart.struct(image)) if chart.stored(image) else Ok(NOTHING)

    def record(self, identity: Identity, image: bpy.types.Image) -> Outcome[PlacedChart]:
        """Returns an image's chart, sampled fault naming an image holding none."""
        return self.charts.bound(identity).bind(lambda chart: self.kept(chart, image)).bind(lambda found: found.to_result_with(lambda: Fault.of(Need.SAMPLED, image.name)))

    def sampled(self, identity: Identity, _owner: object, image: bpy.types.Image) -> bool:
        """Returns whether an image holds a chart with every patch sampled, the poll of an image pointer choosing sampled charts."""
        return self.record(identity, image).map(lambda record: bool(record.samples)).default_value(value=False)

    @staticmethod
    def centered(chart: PublishedChart, ratio: float, panorama: PanoramaView | None = None) -> ChartPlacement:
        """Returns a chart centered on the image across half its width, its cells square at the image's aspect ratio."""
        columns, rows = chart.shape
        return ChartPlacement(chart=chart, panorama=panorama).realigned(Quad.of((Quad().samples[:, :2] - 0.5) * (0.5, 0.5 * ratio * rows / columns) + 0.5))

    @staticmethod
    def read(identity: Identity, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[ImageFile]:
        """Returns normalized associated RGBA from an ordinary image (via zero-temp-scene `render.color.buffers.normalized`) or an explicit completed frame's raw source."""
        return (
            RenderHistory
            .opened(identity, image, config)
            .bind(
                lambda held: held.map(
                    lambda frame: joined(lambda source, encoding: converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, source, source=encoding), frame.source(), frame.source_encoding)
                ).default_with(
                    lambda: (
                        Error(Fault.of(Reason.UNMET, image, member="explicit captured file and pass source"))
                        if image.type in {"RENDER_RESULT", "COMPOSITING", "MULTILAYER"}
                        else normalized(image, config)
                    )
                )
            )
            .map(lambda found: msgspec.structs.replace(found, pixels=rgba(found.pixels)))
        )

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Chart attachment, patch cache, and recorded render sources."""
        return (self.charts, PATCH_CACHE, RenderHistory())

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns chart views and the cached patch overlay."""
        return (
            self.views,
            overlaid(
                Patches(charting=self, identity=identity),
                self.imaged,
                (RenderHistory.signal[identity], HandlerRefresh(handlers=bpy.app.handlers.depsgraph_update_post, ids=(bpy.types.Scene, bpy.types.Image))),
            ),
        )


class Patches(msgspec.Struct, frozen=True, kw_only=True):
    """Part caching the current editor's chart patch fills and reference edges via cached OCIO CPU processors."""

    draw_type: ClassVar[DrawType] = "POST_PIXEL"
    charting: Charting
    identity: Identity

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[Layer, Layer]]]:
        """Returns cached patch layers, recomputing via cached OCIO CPU processor only when scene revision, chart placement, opacity, or view changes."""
        charting, identity, context, config = self.charting, self.identity, bpy.context, PyOpenColorIO.GetCurrentConfig()
        cache = PATCH_CACHE[identity]
        revision = root_in(bpy.types.Scene, context).map(depsgraph_revision).default_value(0)

        def layered(image: bpy.types.Image, record: PlacedChart, chart: Attached[ChartImage], shown: bpy.types.Image) -> Outcome[Option[tuple[Layer, Layer]]]:
            opacity = float(chart.struct(image).opacity)

            def batched(homography: Homography, samples: Colors, references: NDArray[numpy.float32]) -> tuple[Layer, Layer]:
                corners = homography.to_image(record.placement.footprints)[..., :2].astype(numpy.float32)
                count = len(corners)
                starts, positions = (numpy.arange(count, dtype=numpy.uint32) * 4)[:, numpy.newaxis, numpy.newaxis], corners.reshape(-1, 2)
                alphas = numpy.concatenate((numpy.full((count, 1), opacity, numpy.float32), numpy.ones((count, 1), numpy.float32)))
                colors = numpy.concatenate((numpy.asarray(samples, numpy.float32), references))
                tinted = numpy.repeat(numpy.concatenate((colors, alphas), axis=-1), 4, axis=0)
                return (
                    Layer.of("TRIS", positions, tinted[: 4 * count], indices=Some((starts + numpy.array(((0, 1, 2), (0, 2, 3)), numpy.uint32)).reshape(-1, 3))),
                    Layer.of("LINES", positions, tinted[4 * count :], indices=Some((starts + numpy.array(((0, 1), (1, 2), (2, 3), (3, 0)), numpy.uint32)).reshape(-1, 2))),
                )

            def colored(view: DisplayView, shown_file: ImageFile, reference: Colors, placement: ChartPlacement) -> Outcome[Option[tuple[Layer, Layer]]]:
                return joined(
                    lambda form_cpu, ref_cpu: placement.means(applied(form_cpu, rgba(shown_file.pixels))).map(
                        lambda measured: measured.map(lambda sample: batched(*sample, applied(ref_cpu, numpy.asarray(reference, numpy.float32))))
                    ),
                    viewing_processor(config, view, working=shown_file.colorspace),
                    viewing_processor(config, view, working=PyOpenColorIO.ROLE_SCENE_LINEAR),
                )

            def computed(quad: Quad, view: DisplayView) -> Outcome[Option[tuple[Layer, Layer]]]:
                cache_key = (revision, shown.name, opacity, config.getCacheID(), hash((quad.corners, view)))
                hit = cache.get(cache_key)
                if hit is not None:
                    cache.move_to_end(cache_key)
                    return Ok(Some(hit))

                def store(built: Option[tuple[Layer, Layer]]) -> Option[tuple[Layer, Layer]]:
                    def inserted(pair: tuple[Layer, Layer]) -> None:
                        cache[cache_key] = pair
                        cache.move_to_end(cache_key)
                        overflow = len(cache) - MAX_PATCH_CACHE
                        if overflow > 0:

                            def evict(_: int) -> None:
                                cache.popitem(last=False)

                            seq.iter(evict)(range(overflow))

                    seq.iter(inserted)(built.to_list())
                    return built

                return joined(
                    lambda opened, reference: colored(view, opened, reference, msgspec.structs.replace(record.placement, quad=quad, panorama=None)),
                    RenderHistory.opened(identity, shown, config).bind(
                        lambda held: held.map(
                            lambda frame: joined(lambda frame_img, source: converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, frame_img, source=source), frame.read(), frame.encoding)
                        ).default_with(lambda: normalized(shown, config))
                    ),
                    record.placement.chart.values(config),
                ).map(store)

            return record.placement.viewed.map(lambda quad: editor_view(context, shown, config).bind(lambda view: computed(quad, view))).default_value(Ok(NOTHING))

        return charting.charted(identity, context).bind(lambda found: found.map(lambda held: layered(*held)).default_value(Ok(NOTHING)))

    @staticmethod
    def drawn(state: tuple[Layer, Layer], canvas: Canvas, /) -> None:
        """Draws the cached chart fills then edges through the frame."""
        with Canvas.mapped(framed(canvas.region)):
            fill, edge = state
            fill.drawn(canvas)
            edge.drawn(canvas)


class ToneResponse(msgspec.Struct, frozen=True, kw_only=True):
    """Generic event-driven tone-response chart sampled through compositor entries across the compositing log window (with safe `[-8, +6]` stops fallback)."""

    # --- [STATE]

    select: EntrySelector
    closing: ClosingView = lambda _identity, _scene, _entries: NOTHING
    encoding: GuideEncoding = lambda _identity, scene, config: default_encoding(config, scene)
    units: int = 10
    levels: ClassVar[tuple[float, ...]] = (*(GRAY * 2.0**stop for stop in range(-4, 3)), 1.0)
    key: ClassVar[Key] = "tone_response"
    attachment: ClassVar[Attachment[ResponseChart]] = CHARTED

    # --- [READOUT]

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Chart]]:
        """Reads the already-computed `Chart` from `TONE_LATEST` for drawing without pixel reads, NumPy, or OCIO inside `POST_PIXEL`."""
        columns = self.units * metrics.unit

        def shown(held: ResponseChart) -> Option[Chart]:
            return (
                root_in(bpy.types.Scene, bpy.context).bind(lambda scene: TONE_LATEST[identity].shown(scene.session_uid)).filter(lambda pair: pair[0].columns == columns).map(snd)
                if held.shown
                else NOTHING
            )

        return root_in(bpy.types.Screen, bpy.context).map(lambda screen: CHARTED.read(identity, screen).map(shown)).default_value(Ok(NOTHING))

    # --- [DEMAND]

    def fed(self, signal: Signal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Schedules off-draw sampling per visible scene whose screen enables the chart, using `compositing_log_window` with `[-8, +6]` fallback."""
        latest, config, columns = TONE_LATEST[identity], PyOpenColorIO.GetCurrentConfig(), self.units * Metrics.read().unit
        windows = (window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
        visible = tuple(dict.fromkeys(at.window for at in editors.located(windows)))

        def queued(request: ToneRequest) -> Outcome[tuple[Job, ...]]:
            slot = request.sampling.scene.uid
            changed, token, value = latest.wanting(slot, request, same=lambda prior, wanted: prior == wanted and wanted.sampling.cached)
            return signal.fired(changed=changed).map(lambda _: () if value.is_some() else (Job(place=slot, key=token, rank=Rank.SHOWN, run=partial(self.rendered, signal, identity, request, token)),))

        def requested(scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], window: tuple[float, float], guide: PyOpenColorIO.Processor) -> Outcome[tuple[Job, ...]]:
            codes = tuple(map(float, applied(guide.getDefaultCPUProcessor(), numpy.repeat(numpy.asarray(self.levels, dtype=numpy.float32)[:, None], 3, axis=1)).mean(axis=1)))
            return Sampling.of(config, scene, entries, self.closing(identity, scene, entries)).bind(
                lambda sampling: queued(ToneRequest(sampling=sampling, columns=columns, window=window, codes=codes))
            )

        def prepared(active_windows: tuple[bpy.types.Window, ...]) -> Outcome[tuple[Job, ...]]:
            active = tuple((scene, entries) for scene in dict.fromkeys(window.scene for window in active_windows) for entries, left in (self.select(identity, scene),) if entries and not left)
            wanted = frozenset(Handle.of(scene) for scene, _ in active)
            window = compositing_log_window(config)
            return signal.fired(changed=latest.cleared(lambda request: request.sampling.scene not in wanted)).bind(
                lambda _: (
                    accumulated(self.encoding(identity, scene, config).map(snd) for scene, _ in active).bind(
                        lambda guides: accumulated(requested(scene, entries, window, guide) for (scene, entries), guide in zip(active, guides, strict=True)).map(
                            lambda batches: tuple(job for jobs in batches for job in jobs)
                        )
                    )
                    if active
                    else Ok(())
                )
            )

        return accumulated(CHARTED.read(identity, window.screen).map(lambda held: held.shown) for window in visible).bind(
            lambda shown: prepared(tuple(window for window, on in zip(visible, shown, strict=True) if on))
        )

    @staticmethod
    def rendered(signal: Signal, identity: Identity, request: ToneRequest, token: object) -> Outcome[None]:
        """Samples levels off-draw through compositor entries and publishes the compiled `Chart` while wanted."""
        low, high = request.window
        levels = (GRAY * numpy.exp2(low + (high - low) * request.centers)).astype(numpy.float32)

        def plotted(values: NDArray[numpy.float32]) -> Chart:
            return Chart(
                width=float(request.columns),
                height=request.columns * 0.5,
                layers=(
                    Layer.of("LINES", ruled((), request.codes), GRID),
                    Layer.of("LINE_STRIP", numpy.column_stack((request.centers, values[0, :, :3].mean(axis=1))), TRACE, blend="ADDITIVE", width=1.5),
                ),
                labels=tuple(Label(text=f"{level:.2%}", x=0.0, y=code) for level, code in zip(ToneResponse.levels, request.codes, strict=True)),
                caption=(label(ToneResponse.key),),
            )

        return (
            request.sampling
            .sampled(identity, numpy.repeat(levels[None, :, None], 3, axis=2))
            .map(plotted)
            .bind(lambda chart: signal.fired(changed=TONE_LATEST[identity].published(request.sampling.scene.uid, token, chart)))
        )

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
        overlay = overlaid(DrawingPart(read=partial(self.chart, identity), drawn=Chart.drawn), VIEWER_IMAGE, (signal, (CHARTED, "shown")))
        with Latest.invalidating(identity, TONE_LATEST, lambda request, _scene: not request.sampling.cached, signal.fired) as lifecycle:
            yield Ok((*lifecycle, PreviewScene(), PreviewFeed(feed=partial(self.fed, signal, overlay.drawing.area)), overlay))


class ScopeOverlay(msgspec.Struct, frozen=True, kw_only=True):
    """Event-driven off-draw scope overlay (`StopHistogram`, `Vectorscope`, `Chromaticity`) recomputed on L1 dirty signal and drawn purely from cache."""

    kind: ScopeKind
    source: Callable[[Identity, bpy.types.Scene], Outcome[Option[ScopeSample]]]
    enabled: Callable[[Identity, bpy.types.Screen], Outcome[bool]] = lambda _identity, _screen: Ok(True)
    shown: Condition = msgspec.field(default_factory=lambda: RESULT)
    units: int = 10
    corner: Align = Align.START

    def chart(self, identity: Identity, metrics: Metrics) -> Outcome[Option[Chart]]:
        """Reads cached `Chart` from `SCOPE_LATEST` during `POST_PIXEL` draw with zero pixel reads, NumPy, or OCIO."""
        width = self.units * metrics.unit
        return (
            root_in(bpy.types.Screen, bpy.context)
            .map(
                lambda screen: self.enabled(identity, screen).map(
                    lambda on: (
                        root_in(bpy.types.Scene, bpy.context).bind(lambda scene: SCOPE_LATEST[identity].shown((scene.session_uid, self.kind))).filter(lambda pair: pair[0].width == width).map(snd)
                        if on
                        else NOTHING
                    )
                )
            )
            .default_value(Ok(NOTHING))
        )

    def fed(self, signal: Signal, editors: AreaQuery, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Enqueues off-draw scope recomputation only when a visible scene's L1 `HotFingerprint` changes."""
        latest, metrics = SCOPE_LATEST[identity], Metrics.read()
        width = self.units * metrics.unit
        windows = (window for manager in root_in(bpy.types.WindowManager, context).to_list() for window in manager.windows)
        visible = tuple(dict.fromkeys(at.window for at in editors.located(windows)))

        def queued(scene: bpy.types.Scene) -> Outcome[tuple[Job, ...]]:
            slot = (scene.session_uid, self.kind)
            request = ScopeRequest(fingerprint=hot_fingerprint(scene), kind=self.kind, width=width)
            changed, token, value = latest.wanting(slot, request)
            return signal.fired(changed=changed).map(
                lambda _: () if value.is_some() else (Job(place=slot, key=token, rank=Rank.SHOWN, run=partial(self.evaluated, signal, identity, Handle.of(scene), metrics, token)),)
            )

        def prepared(active_windows: tuple[bpy.types.Window, ...]) -> Outcome[tuple[Job, ...]]:
            scenes = tuple(dict.fromkeys(window.scene for window in active_windows))
            wanted = frozenset(scene.session_uid for scene in scenes)
            return signal.fired(changed=latest.cleared(lambda req: req.kind is self.kind and req.fingerprint.scene_uid not in wanted)).bind(
                lambda _: accumulated(queued(scene) for scene in scenes).map(lambda batches: tuple(job for jobs in batches for job in jobs))
            )

        return accumulated(self.enabled(identity, window.screen) for window in visible).bind(lambda flags: prepared(tuple(window for window, on in zip(visible, flags, strict=True) if on)))

    def evaluated(self, signal: Signal, identity: Identity, scene_handle: Handle[bpy.types.Scene], metrics: Metrics, token: object) -> Outcome[None]:
        """Evaluates scope off-draw using `rasm.imaging.analysis.metering` and publishes the cached `Chart`."""
        config = PyOpenColorIO.GetCurrentConfig()

        def built(scene: bpy.types.Scene, sample: ScopeSample) -> Outcome[Chart]:
            ungraded, graded, working = sample
            view = viewed(scene)
            scope_key = ScopeKey(
                fingerprint=hot_fingerprint(scene),
                kind=self.kind,
                width=self.units * metrics.unit,
                working_space=working,
                view_key=(view.display, view.view, view.looks_override, view.exposure, view.gamma),
            )
            cache = SCOPE_CACHE[identity]
            match cache.get(scope_key):
                case Some(cached_chart):
                    return Ok(cached_chart)
                case _:
                    pass

            def computed() -> Outcome[Chart]:
                match self.kind:
                    case ScopeKind.STOP_HISTOGRAM:
                        return stop_histogram_scope(config, metrics, ungraded, working=working, graded=graded, corner=self.corner)
                    case ScopeKind.VECTORSCOPE:
                        return vectorscope_scope(config, metrics, graded.default_value(ungraded), working=working, corner=self.corner)
                    case ScopeKind.CHROMATICITY:
                        return chromaticity_scope(config, metrics, graded.default_value(ungraded), view, working=working, corner=self.corner)
                    case ScopeKind.TONE_RESPONSE:
                        return Error(Fault.of(Reason.OUTSIDE, self.kind, member="STOP_HISTOGRAM, VECTORSCOPE, or CHROMATICITY"))

            return computed().map(lambda chart: cache.put(scope_key, chart))

        return scene_handle.resolve().bind(
            lambda scene: self.source(identity, scene).bind(
                lambda found: found.map(
                    lambda sample: built(scene, sample).bind(lambda chart: signal.fired(changed=SCOPE_LATEST[identity].published((scene.session_uid, self.kind), token, chart)))
                ).default_value(Ok(None))
            )
        )

    @contextmanager
    def acquisitions(self, identity: Identity) -> Generator[Outcome[Acquisitions]]:
        """Holds scope cache, event-driven feed, and cached `POST_PIXEL` chart overlay."""
        signal = Signal()
        overlay = overlaid(DrawingPart(read=partial(self.chart, identity), drawn=Chart.drawn), self.shown, (signal,))
        with Latest.invalidating(identity, SCOPE_LATEST, lambda req, scene: req.kind is self.kind and req.fingerprint.scene_uid == scene.session_uid, signal.fired) as lifecycle:
            yield Ok((*lifecycle, SCOPE_CACHE, PreviewFeed(feed=partial(self.fed, signal, overlay.drawing.area)), overlay))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "DEFAULT_TONE_WINDOW",
    "ChartImage",
    "Charting",
    "ClosingView",
    "EntrySelector",
    "GuideEncoding",
    "Need",
    "PlacedChart",
    "ResponseChart",
    "ScopeCache",
    "ScopeKey",
    "ScopeKind",
    "ScopeOverlay",
    "ScopeRequest",
    "ScopeSample",
    "ToneResponse",
    "chromaticity_scope",
    "compositing_log_window",
    "default_encoding",
    "stop_histogram_scope",
    "vectorscope_scope",
]
