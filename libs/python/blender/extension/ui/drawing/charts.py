"""Pure geometry charts with content-digest cached GPU batches for stop histograms and vectorscopes."""

from collections import OrderedDict
from collections.abc import Callable, Iterable
from functools import partial
from hashlib import blake2b
from itertools import chain
import math
from typing import Final, Literal, Self

from expression import NOTHING, Option, Some
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray

from ..resources.theme import CLEAR, Color, Metrics, Spacing
from .canvas import Align, Blend, Canvas, draw_batch, FontStyle, Program, programs, Rect

# --- [TYPES] ----------------------------------------------------------------------------

type Mark = Literal["LINES", "LINE_STRIP", "POINTS", "TRIS"]
type NumericArray = NDArray[numpy.float32] | NDArray[numpy.float64] | NDArray[numpy.uint32] | NDArray[numpy.int64]

# --- [CONSTANTS] ------------------------------------------------------------------------

GRID: Final[Color] = (1.0, 1.0, 1.0, 0.2)
MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)
TRACE: Final[Color] = (1.0, 1.0, 1.0, 0.75)
GRADED_TRACE: Final[Color] = (0.35, 0.78, 1.0, 0.85)
SKIN_LINE: Final[Color] = (1.0, 0.72, 0.45, 0.6)
RADIUS: Final = 3.0
UNITS: Final = 10
MAX_BATCHES: Final = 256
CIRCLE_SEGMENTS: Final = 96

# --- [STATE] ----------------------------------------------------------------------------

BATCH_CACHE: Final[OrderedDict[bytes, gpu.types.GPUBatch]] = OrderedDict()

# --- [MODELS] ---------------------------------------------------------------------------


class Layer(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Chart marks cached by content digest in plot fractions under the flat-color shader their primitive binds."""

    batch: Option[gpu.types.GPUBatch]
    bind: Callable[[Canvas], Program]
    blend: Blend
    digest: bytes = b""

    @classmethod
    def of(
        cls, primitive: Mark, positions: NDArray[numpy.float32], color: Color | NDArray[numpy.float32], *, indices: Option[NDArray[numpy.uint32]] = NOTHING, blend: Blend = "ALPHA", width: float = 1.0
    ) -> Self:
        """Batches `(N, 2)` plot-fraction positions with content-digest `GPUBatch` caching, no-op on empty input and rejecting indexed `LINE_STRIP`."""
        if primitive == "LINE_STRIP" and indices.is_some():
            raise ValueError("GPUIndexBuf does not support indexed LINE_STRIP primitives; supply unindexed vertices or use LINES")
        match primitive:
            case "POINTS":
                shader_name, bind = "POINT_FLAT_COLOR", Canvas.points
            case "TRIS":
                shader_name, bind = "FLAT_COLOR", partial(Canvas.shader, name="FLAT_COLOR")
            case _:
                shader_name, bind = "POLYLINE_FLAT_COLOR", partial(Canvas.lines, width=width, shader="POLYLINE_FLAT_COLOR")
        points = numpy.ascontiguousarray(positions, dtype=numpy.float32)
        index_array = indices.map(lambda held: numpy.ascontiguousarray(held, dtype=numpy.uint32))
        empty_indices = index_array.map(lambda held: held.size == 0).default_value(value=False)
        if points.size == 0 or points.shape[0] == 0 or empty_indices:
            return cls(batch=NOTHING, bind=bind, blend=blend, digest=b"")
        colors = numpy.ascontiguousarray(numpy.broadcast_to(numpy.asarray(color, dtype=numpy.float32), (len(points), 4)))
        digest = batch_digest(shader_name, primitive, points, colors, index_array)
        batch = cached_batch(digest, shader_name, primitive, points, colors, index_array)
        return cls(batch=Some(batch), bind=bind, blend=blend, digest=digest)

    def drawn(self, canvas: Canvas) -> None:
        """Draws the cached batch under its blend, no-op for empty layers."""
        match self.batch:
            case Some(batch):
                with Canvas.blended(self.blend):
                    draw_batch(batch, self.bind(canvas))
            case _:
                return


class Label(msgspec.Struct, frozen=True, kw_only=True):
    """Text anchored at a plot fraction, offset half a line into the plot."""

    text: str
    x: float
    y: float
    align: Align = Align.START


class Chart(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Plot of a size in device pixels in the well, rim, and text colors of Blender's scopes."""

    width: float
    height: float
    layers: tuple[Layer, ...] = ()
    labels: tuple[Label, ...] = ()
    caption: tuple[str, ...] = ()
    corner: Align = Align.START

    def drawn(self, canvas: Canvas) -> None:
        """Draws the chart at its lower corner of the canvas extent, inset by Blender's panel margin."""
        metrics, extent = canvas.metrics, canvas.extent
        size, inset = float(metrics.scaled(8.0)), metrics.margin
        x = extent.x + inset + (extent.width - 2.0 * inset - self.width - 2.0) * self.corner.value
        y = extent.y + inset
        pitch = size + metrics.spaced(Spacing.BUTTON_Y)

        def plotted() -> None:
            with Canvas.mapped(Rect(x=1.0, y=1.0, width=self.width, height=self.height)):
                seq.iter(lambda layer: layer.drawn(canvas))(self.layers)

        with Canvas.mapped(Rect(x=x, y=y, width=1.0, height=1.0)):
            canvas.frame(Rect(x=0.0, y=0.0, width=self.width + 2.0, height=self.height + 2.0), (0.0, 0.0, 0.0, 1.0), CLEAR, RADIUS)
            canvas.clipped(Rect(x=x + 1.0, y=y + 1.0, width=self.width, height=self.height), plotted)
            labels = (
                (label.text, (1.0 + label.x * self.width + size / 2 * (1 - 2 * label.align.value), 1.0 + label.y * self.height + size / 2), FontStyle(size=size, align=label.align))
                for label in self.labels
            )
            caption_x = 1.0 + size / 2 + (self.width - size) * self.corner.value
            caption_style = FontStyle(size=size, align=self.corner)
            captions = ((line, (caption_x, 1.0 + self.height - size / 2 - index * pitch), caption_style) for index, line in enumerate(self.caption, 1))
            seq.iter(lambda row: canvas.label(row[0], row[1], (1.0, 1.0, 1.0, 0.2), row[2]))(chain(labels, captions))
            canvas.frame(Rect(x=0.0, y=1.0, width=self.width + 2.0, height=self.height + 1.0), CLEAR, (0.0, 0.0, 0.0, 0.5), RADIUS)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MARKS]


def ruled(verticals: Iterable[float], horizontals: Iterable[float] = (), reach: float = 1.0) -> NDArray[numpy.float32]:
    """Returns plot-fraction `LINES` segments rising from the floor to `reach` at each vertical and spanning the plot at each horizontal."""
    segments = [*(segment for x in verticals for segment in (x, 0.0, x, reach)), *(segment for y in horizontals for segment in (0.0, y, 1.0, y))]
    return numpy.asarray(segments, dtype=numpy.float32).reshape(-1, 2)


def circle_strip(radius: float, segments: int = CIRCLE_SEGMENTS) -> NDArray[numpy.float32]:
    """Returns a closed `LINE_STRIP` circle centered at `(0.5, 0.5)` with normalized radius in `[0, 0.5]`."""
    angles = numpy.linspace(0.0, 2.0 * math.pi, segments + 1, dtype=numpy.float32)
    return numpy.column_stack((0.5 + radius * numpy.cos(angles), 0.5 + radius * numpy.sin(angles))).astype(numpy.float32)


# --- [PLOTS]


def stop_histogram_chart(
    metrics: Metrics,
    ungraded: NumericArray,
    *,
    graded: Option[NumericArray] = NOTHING,
    stop_range: tuple[float, float] = (-10.0, 6.0),
    caption: tuple[str, ...] = (),
    corner: Align = Align.START,
    ungraded_color: Color = TRACE,
    graded_color: Color = GRADED_TRACE,
    major_stops: tuple[float, ...] = (-6.0, -3.0, 0.0, 3.0),
) -> Chart:
    """Charts precomputed EV stop-histogram bin counts (zero color/imaging imports) with cached `GPUBatch` layers."""
    width = float(metrics.unit * UNITS)
    low, high = stop_range
    span = max(1e-6, high - low)
    base = numpy.asarray(ungraded, dtype=numpy.float32).ravel()
    graded_array = graded.map(lambda held: numpy.asarray(held, dtype=numpy.float32).ravel())
    peak = max(float(base.max()) if base.size else 0.0, graded_array.map(lambda arr: float(arr.max()) if arr.size else 0.0).default_value(0.0))

    def trace_layer(counts: NDArray[numpy.float32], color: Color) -> Layer:
        bins = counts.size
        xs = (numpy.arange(bins, dtype=numpy.float32) + numpy.float32(0.5)) / numpy.float32(max(1, bins))
        ys = counts / numpy.float32(peak) if peak > 0.0 else numpy.zeros(bins, dtype=numpy.float32)
        return Layer.of("LINE_STRIP", numpy.column_stack((xs, ys)).astype(numpy.float32), color, blend="ADDITIVE", width=1.5)

    minor_ticks = tuple((stop - low) / span for stop in range(math.ceil(low), math.floor(high) + 1) if float(stop) not in major_stops)
    major_ticks = tuple((stop - low) / span for stop in major_stops if low <= stop <= high)
    labels = (
        Label(text=f"{low:g}", x=0.0, y=0.0, align=Align.START),
        *(Label(text=f"{stop:+g}" if stop > 0.0 else f"{stop:g}", x=(stop - low) / span, y=0.0, align=Align.CENTER) for stop in major_stops if low < stop < high),
        Label(text=f"{high:+g}" if high > 0.0 else f"{high:g}", x=1.0, y=0.0, align=Align.END),
    )
    layers = (
        Layer.of("LINES", ruled(minor_ticks, (0.25, 0.5, 0.75)), (1.0, 1.0, 1.0, 0.08)),
        Layer.of("LINES", ruled(major_ticks, (1.0,)), MAJOR),
        *(trace_layer(base, ungraded_color) for _ in (1,) if base.size > 1),
        *(trace_layer(arr, graded_color) for arr in graded_array.to_list() if arr.size > 1),
    )
    return Chart(width=width, height=width * 0.5, layers=layers, labels=labels, caption=caption, corner=corner)


def vectorscope_chart(
    metrics: Metrics,
    cb: NumericArray,
    cr: NumericArray,
    *,
    weights: Option[NumericArray] = NOTHING,
    targets: tuple[tuple[str, float, float], ...] = (),
    skin_line_angle_deg: float = 123.0,
    caption: tuple[str, ...] = (),
    corner: Align = Align.END,
    trace_color: Color = TRACE,
) -> Chart:
    """Charts precomputed `(Cb, Cr)` chroma coordinates in `[-0.5, 0.5]` with graticule, skin-tone I-line, and optional targets."""
    side = float(metrics.unit * UNITS)
    cb_arr = numpy.asarray(cb, dtype=numpy.float32).ravel()
    cr_arr = numpy.asarray(cr, dtype=numpy.float32).ravel()
    count = min(cb_arr.size, cr_arr.size)
    points = numpy.column_stack((cb_arr[:count] + numpy.float32(0.5), cr_arr[:count] + numpy.float32(0.5))).astype(numpy.float32) if count > 0 else numpy.empty((0, 2), dtype=numpy.float32)

    def point_layer() -> tuple[Layer, ...]:
        if count == 0:
            return ()
        alpha_weights = weights.map(lambda held: numpy.clip(numpy.asarray(held, dtype=numpy.float32).ravel()[:count], 0.0, 1.0))
        colors: Color | NDArray[numpy.float32] = alpha_weights.map(
            lambda scale: numpy.column_stack((numpy.broadcast_to(numpy.asarray(trace_color[:3], dtype=numpy.float32), (count, 3)), trace_color[3] * scale)).astype(numpy.float32)
        ).default_value(trace_color)
        return (Layer.of("POINTS", points, colors, blend="ADDITIVE"),)

    angle = math.radians(skin_line_angle_deg)
    skin_segment = numpy.asarray(((0.5, 0.5), (0.5 + 0.48 * math.cos(angle), 0.5 + 0.48 * math.sin(angle))), dtype=numpy.float32)
    box_half = float(metrics.scaled(3.0)) / max(1.0, side)
    target_segments = (
        numpy.asarray(
            [
                segment
                for _, tx, ty in targets
                for cx, cy in ((tx + 0.5, ty + 0.5),)
                for segment in (
                    (cx - box_half, cy - box_half),
                    (cx + box_half, cy - box_half),
                    (cx + box_half, cy - box_half),
                    (cx + box_half, cy + box_half),
                    (cx + box_half, cy + box_half),
                    (cx - box_half, cy + box_half),
                    (cx - box_half, cy + box_half),
                    (cx - box_half, cy - box_half),
                )
            ],
            dtype=numpy.float32,
        )
        if targets
        else numpy.empty((0, 2), dtype=numpy.float32)
    )
    layers = (
        Layer.of("LINES", ruled((0.5,), (0.5,)), GRID),
        *(Layer.of("LINE_STRIP", circle_strip(radius), MAJOR if radius == 0.48 else GRID) for radius in (0.12, 0.24, 0.36, 0.48)),
        Layer.of("LINES", skin_segment, SKIN_LINE, width=1.25),
        *(Layer.of("LINES", target_segments, MAJOR, width=1.0) for _ in (1,) if target_segments.size > 0),
        *point_layer(),
    )
    labels = tuple(Label(text=name, x=tx + 0.5, y=ty + 0.5, align=Align.CENTER) for name, tx, ty in targets)
    return Chart(width=side, height=side, layers=layers, labels=labels, caption=caption, corner=corner)


# --- [CACHE]


def batch_digest(shader_name: str, primitive: Mark, points: NDArray[numpy.float32], colors: NDArray[numpy.float32], indices: Option[NDArray[numpy.uint32]]) -> bytes:
    """Computes a compact blake2b content digest for a chart layer's geometry and vertex colors."""
    hasher = blake2b(digest_size=16)
    hasher.update(shader_name.encode("ascii"))
    hasher.update(b"|")
    hasher.update(primitive.encode("ascii"))
    hasher.update(f"|{points.shape}|{colors.shape}|".encode("ascii"))
    hasher.update(memoryview(points).cast("B"))
    hasher.update(memoryview(colors).cast("B"))
    seq.iter(lambda arr: hasher.update(memoryview(arr).cast("B")))(indices.to_list())
    return hasher.digest()


def cached_batch(digest: bytes, shader_name: str, primitive: Mark, points: NDArray[numpy.float32], colors: NDArray[numpy.float32], indices: Option[NDArray[numpy.uint32]]) -> gpu.types.GPUBatch:
    """Returns a cached `GPUBatch` for `digest`, building and inserting on cache miss with bounded LRU eviction."""
    existing = BATCH_CACHE.get(digest)
    if existing is not None:
        BATCH_CACHE.move_to_end(digest)
        return existing
    batch = batch_for_shader(
        gpu.shader.from_builtin(shader_name),
        primitive,
        {"pos": gpu.types.Buffer("FLOAT", points.shape, memoryview(points)), "color": gpu.types.Buffer("FLOAT", colors.shape, memoryview(colors))},
        indices=indices.map(memoryview).to_optional(),
    )
    BATCH_CACHE[digest] = batch
    BATCH_CACHE.move_to_end(digest)
    if len(BATCH_CACHE) > MAX_BATCHES:
        BATCH_CACHE.popitem(last=False)
    return batch


# --- [COMPOSITION] ----------------------------------------------------------------------

CHART_PROGRAMS: Final = programs(BATCH_CACHE.clear)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CHART_PROGRAMS", "GRID", "TRACE", "Chart", "Label", "Layer", "ruled", "stop_histogram_chart", "vectorscope_chart"]
