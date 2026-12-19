"""Plot geometry, lazy GPU marks, and View2D-compatible chart placement."""

from collections.abc import Iterable
from functools import cached_property
from itertools import chain
import math
from typing import Final, Literal, Self

from expression import NOTHING, Option, option
from expression.collections import seq
import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import NDArray

from ..resources.theme import Color, Metrics, Spacing
from .canvas import Align, Blend, Canvas, draw_batch, FontStyle, Rect

# --- [TYPES] ----------------------------------------------------------------------------

type Mark = Literal["LINES", "LINE_STRIP", "POINTS", "TRIS"]
type NumericArray = NDArray[numpy.float32] | NDArray[numpy.float64] | NDArray[numpy.uint32] | NDArray[numpy.int64]

# --- [CONSTANTS] ------------------------------------------------------------------------

GRID: Final[Color] = (1.0, 1.0, 1.0, 0.2)
MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)
TRACE: Final[Color] = (1.0, 1.0, 1.0, 0.75)
UNITS: Final = 10

# --- [MODELS] ---------------------------------------------------------------------------


class Layer(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Immutable plot-fraction geometry uploaded on its first draw."""

    primitive: Mark
    positions: NDArray[numpy.float32]
    colors: NDArray[numpy.float32]
    indices: Option[NDArray[numpy.uint32]]
    blend: Blend
    width: float

    @classmethod
    def of(
        cls, primitive: Mark, positions: NDArray[numpy.float32], color: Color | NDArray[numpy.float32], *, indices: Option[NDArray[numpy.uint32]] = NOTHING, blend: Blend = "ALPHA", width: float = 1.0
    ) -> Self:
        """Retains chart geometry and vertex colors without requiring an active GPU context."""
        points = numpy.array(positions, dtype=numpy.float32, order="C")
        colors = numpy.broadcast_to(numpy.asarray(color, dtype=numpy.float32), (len(points), 4)).copy()
        elements = indices.map(lambda held: numpy.array(held, dtype=numpy.uint32, order="C"))
        return cls(primitive=primitive, positions=points, colors=colors, indices=elements, blend=blend, width=width)

    @cached_property
    def _geometry(self) -> gpu.types.GPUBatch | gpu.types.GPUStorageBuf | None:
        if not self.positions.size or self.indices.map(lambda held: held.size == 0).default_value(value=False):
            return None
        primitive, points, colors, indices = self.primitive, self.positions, self.colors, self.indices
        if primitive in {"POINTS", "LINE_STRIP"}:
            points, colors = indices.map(lambda held: (points[held.ravel()], colors[held.ravel()])).default_value((points, colors))
            indices = NOTHING
        match primitive:
            case "POINTS":
                records = numpy.concatenate((points, numpy.zeros_like(points), colors), axis=1)
                return gpu.types.GPUStorageBuf(gpu.types.Buffer("FLOAT", records.shape, memoryview(records)))
            case "TRIS":
                shader = gpu.shader.from_builtin("FLAT_COLOR")
            case _:
                shader = gpu.shader.from_builtin("POLYLINE_FLAT_COLOR")
        return batch_for_shader(
            shader,
            primitive,
            {"pos": gpu.types.Buffer("FLOAT", points.shape, memoryview(points)), "color": gpu.types.Buffer("FLOAT", colors.shape, memoryview(colors))},
            indices=indices.map(memoryview).to_optional(),
        )

    def drawn(self, canvas: Canvas) -> None:
        """Draws cached geometry under its blend."""
        with Canvas.blended(self.blend):
            match self._geometry:
                case gpu.types.GPUStorageBuf() as data:
                    canvas.points(data, self.indices.map(lambda held: int(held.size)).default_value(len(self.positions)), size=self.width)
                case gpu.types.GPUBatch() as batch:
                    draw_batch(batch, canvas.shader("FLAT_COLOR") if self.primitive == "TRIS" else canvas.lines(self.width, shader="POLYLINE_FLAT_COLOR"))
                case None:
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

    def bounds(self, canvas: Canvas) -> Rect:
        """Fits the plot to the visible editor, preserving its aspect and chosen horizontal anchor."""
        extent, margin = canvas.extent, canvas.metrics.margin
        scale = max(0.0, min(1.0, (extent.width - 2.0 * margin) / max(1.0, self.width), (extent.height - 2.0 * margin) / max(1.0, self.height)))
        width, height = self.width * scale, self.height * scale
        return Rect(x=extent.x + margin + (extent.width - 2.0 * margin - width) * self.corner.value, y=extent.y + margin, width=width, height=height)

    def nearest(self, canvas: Canvas, layer: Layer, /, *, reach: float, plot: Rect | None = None) -> Option[tuple[float, float]]:
        """Returns the closest visible sample in plot fractions within a device-pixel reach of the cursor."""
        bounds = self.bounds(canvas) if plot is None else plot
        clip = bounds.intersection(canvas.extent)

        def nearest(xy: tuple[int, int]) -> Option[tuple[float, float]]:
            points = layer.indices.map(lambda elements: layer.positions[elements.ravel()]).default_value(layer.positions)
            pixels = points * (bounds.width, bounds.height) + (bounds.x, bounds.y)
            visible = (pixels >= (clip.x, clip.y)).all(axis=1) & (pixels <= (clip.right, clip.top)).all(axis=1)
            distances = numpy.sum(numpy.square(pixels[visible] - xy), axis=1)
            index = int(distances.argmin()) if distances.size else None
            samples = points[visible]
            return option.of_optional(index).filter(lambda held: distances[held] <= reach * reach).map(lambda held: (float(samples[held, 0]), float(samples[held, 1])))

        return canvas.pointer.filter(lambda xy: clip.contains(*xy)).bind(nearest)

    def drawn(self, canvas: Canvas, *, plot: Rect | None = None) -> None:
        """Draws a chart in the supplied pixel rectangle or the fitted editor corner."""
        bounds = self.bounds(canvas) if plot is None else plot
        metrics, theme = canvas.metrics, canvas.theme
        style = FontStyle(size=metrics.styles.widget)
        size = metrics.font(metrics.styles.widget)
        pitch = size + metrics.spaced(Spacing.BUTTON_Y)

        def plotted() -> None:
            radius = float(metrics.scaled(3.0))
            canvas.frame(bounds, theme.back, (*theme.text[:3], GRID[3]), radius)
            with Canvas.mapped(bounds):
                seq.iter(lambda layer: layer.drawn(canvas))(self.layers)
            labels = ((label.text, (bounds.x + label.x * bounds.width + size / 2 * (1 - 2 * label.align.value), bounds.y + label.y * bounds.height + size / 2), label.align) for label in self.labels)
            caption_x = bounds.x + size / 2 + (bounds.width - size) * self.corner.value
            captions = ((line, (caption_x, bounds.top - index * pitch), self.corner) for index, line in enumerate(self.caption, 1))
            seq.iter(lambda row: canvas.label(row[0], row[1], theme.text, msgspec.structs.replace(style, align=row[2])))(chain(labels, captions))

        canvas.clipped(bounds, plotted)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MARKS]


def ruled(verticals: Iterable[float], horizontals: Iterable[float] = (), reach: float = 1.0) -> NDArray[numpy.float32]:
    """Returns plot-fraction `LINES` segments rising from the floor to `reach` at each vertical and spanning the plot at each horizontal."""
    segments = [*(segment for x in verticals for segment in (x, 0.0, x, reach)), *(segment for y in horizontals for segment in (0.0, y, 1.0, y))]
    return numpy.asarray(segments, dtype=numpy.float32).reshape(-1, 2)


def circle_strip(radius: float, segments: int = 96) -> NDArray[numpy.float32]:
    """Returns a closed `LINE_STRIP` circle centered at `(0.5, 0.5)` with normalized radius in `[0, 0.5]`."""
    angles = numpy.linspace(0.0, math.tau, segments + 1, dtype=numpy.float32)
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
    graded_color: Color = (0.35, 0.78, 1.0, 0.85),
    major_stops: tuple[float, ...] = (-6.0, -3.0, 0.0, 3.0),
) -> Chart:
    """Charts precomputed EV stop-histogram bin counts (zero color/imaging imports) with cached `GPUBatch` layers."""
    width = float(metrics.unit * UNITS)
    low, high = stop_range
    span = max(1e-6, high - low)
    traces = tuple((numpy.ravel(numpy.asarray(counts, dtype=numpy.float32)), color) for counts, color in ((ungraded, ungraded_color), *((held, graded_color) for held in graded.to_list())))
    peak = max(float(counts.max(initial=0.0)) for counts, _ in traces)

    def trace_layer(counts: NDArray[numpy.float32], color: Color) -> Layer:
        bins = counts.size
        xs = (numpy.arange(bins, dtype=numpy.float32) + numpy.float32(0.5)) / numpy.float32(bins)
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
        *(trace_layer(counts, color) for counts, color in traces if counts.size > 1),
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
    weight_array = weights.map(lambda held: numpy.asarray(held, dtype=numpy.float32).ravel())
    count = min(cb_arr.size, cr_arr.size, *(held.size for held in weight_array.to_list()))
    points = numpy.column_stack((cb_arr[:count], cr_arr[:count])) + numpy.float32(0.5)

    def point_layer() -> Layer:
        alpha_weights = weight_array.map(lambda held: numpy.clip(held[:count], 0.0, 1.0))
        colors: Color | NDArray[numpy.float32] = alpha_weights.map(
            lambda scale: numpy.column_stack((numpy.broadcast_to(numpy.asarray(trace_color[:3], dtype=numpy.float32), (count, 3)), trace_color[3] * scale)).astype(numpy.float32)
        ).default_value(trace_color)
        return Layer.of("POINTS", points, colors, blend="ADDITIVE")

    angle = math.radians(skin_line_angle_deg)
    skin_segment = numpy.asarray(((0.5, 0.5), (0.5 + 0.48 * math.cos(angle), 0.5 + 0.48 * math.sin(angle))), dtype=numpy.float32)
    box_half = float(metrics.scaled(3.0)) / max(1.0, side)
    centers = numpy.asarray(tuple((tx, ty) for _, tx, ty in targets), dtype=numpy.float32).reshape(-1, 2) + numpy.float32(0.5)
    corners = numpy.asarray(((-1, -1), (1, -1), (1, 1), (-1, 1)), dtype=numpy.float32) * numpy.float32(box_half)
    edges = numpy.stack((corners, numpy.roll(corners, -1, axis=0)), axis=1).reshape(-1, 2)
    target_segments = (centers[:, None] + edges).reshape(-1, 2)
    layers = (
        Layer.of("LINES", ruled((0.5,), (0.5,)), GRID),
        *(Layer.of("LINE_STRIP", circle_strip(radius), MAJOR if radius == 0.48 else GRID) for radius in (0.12, 0.24, 0.36, 0.48)),
        Layer.of("LINES", skin_segment, (1.0, 0.72, 0.45, 0.6), width=1.25),
        *((Layer.of("LINES", target_segments, MAJOR),) if targets else ()),
        *((point_layer(),) if count else ()),
    )
    labels = tuple(Label(text=name, x=tx + 0.5, y=ty + 0.5, align=Align.CENTER) for name, tx, ty in targets)
    return Chart(width=side, height=side, layers=layers, labels=labels, caption=caption, corner=corner)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GRID", "TRACE", "Chart", "Label", "Layer", "ruled", "stop_histogram_chart", "vectorscope_chart"]
