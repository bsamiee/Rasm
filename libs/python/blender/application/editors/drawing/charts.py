"""Plot geometry, lazy GPU marks, and View2D-compatible chart placement."""

from collections.abc import Callable, Iterable
from functools import cache, cached_property, partial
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

from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.fonts import Align, FontStyle
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.drawing.state import Blend, blended, draw_batch, limited_fill, mapped, Polyline
from rasm.editors.resources.theme import Color, display_color, Metrics, Spacing

# --- [VALUES] ---------------------------------------------------------------------------

GRID: Final[Color] = (1.0, 1.0, 1.0, 0.2)
MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)
TRACE: Final[Color] = (1.0, 1.0, 1.0, 0.75)
UNITS: Final = 10

# --- [TYPES] ----------------------------------------------------------------------------

type Primitive = Literal["LINES", "LINE_STRIP", "POINTS", "TRIS"]
type NumericArray = NDArray[numpy.float32] | NDArray[numpy.float64] | NDArray[numpy.uint32] | NDArray[numpy.int64]


class Layer(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Immutable plot-fraction geometry uploaded on its first draw."""

    primitive: Primitive
    _positions: bytes
    _colors: bytes
    _elements: Option[tuple[bytes, tuple[int, ...]]]
    blend: Blend
    width: float

    @classmethod
    def of(
        cls,
        primitive: Primitive,
        positions: NDArray[numpy.float32],
        color: Color | NDArray[numpy.float32],
        *,
        indices: Option[NDArray[numpy.uint32]] = NOTHING,
        blend: Blend = "ALPHA",
        width: float = 1.0,
    ) -> Self:
        """Retains chart geometry and vertex colors without requiring an active GPU context."""
        points = numpy.asarray(positions, dtype=numpy.float32).reshape(-1, 2)
        colors = numpy.asarray(color, dtype=numpy.float32)
        colors = colors.reshape(1, 4) if colors.shape in {(4,), (1, 4)} else numpy.broadcast_to(colors, (len(points), 4))
        elements = indices.map(lambda held: (numpy.asarray(held, dtype=numpy.uint32).tobytes(), held.shape))
        return cls(primitive=primitive, _positions=points.tobytes(), _colors=colors.tobytes(), _elements=elements, blend=blend, width=width)

    @property
    def positions(self) -> NDArray[numpy.float32]:
        """Read-only vertex positions in source order."""
        return numpy.frombuffer(self._positions, dtype=numpy.float32).reshape(-1, 2)

    @property
    def colors(self) -> NDArray[numpy.float32]:
        """Read-only vertex colors in source order."""
        return numpy.broadcast_to(numpy.frombuffer(self._colors, dtype=numpy.float32).reshape(-1, 4), (len(self.positions), 4))

    @property
    def indices(self) -> Option[NDArray[numpy.uint32]]:
        """Read-only indices with their original topology."""
        return self._elements.map(lambda held: numpy.frombuffer(held[0], dtype=numpy.uint32).reshape(held[1]))

    @cached_property
    def _paint(self) -> Callable[[Canvas], None] | None:
        primitive, points, indices = self.primitive, self.positions, self.indices.to_optional()
        if not points.size or (indices is not None and not indices.size):
            return None
        colors = numpy.frombuffer(self._colors, dtype=numpy.float32).reshape(-1, 4)
        uniform = len(colors) == 1
        if indices is not None and primitive in {"POINTS", "LINE_STRIP"}:
            order = indices.ravel()
            points, indices = points[order], None
            if not uniform:
                colors = colors[order]
        if primitive == "POINTS":
            records = numpy.concatenate((points, numpy.zeros_like(points), numpy.broadcast_to(colors, (len(points), 4))), axis=1)
            data = gpu.types.GPUStorageBuf(gpu.types.Buffer("FLOAT", records.shape, memoryview(records)))
            return partial(Canvas.points, data=data, count=len(points), size=self.width)
        if primitive == "TRIS":
            name = "UNIFORM_COLOR" if uniform else "FLAT_COLOR"
            program = partial(Canvas.shader, name=name)
        else:
            polyline: Polyline = "POLYLINE_UNIFORM_COLOR" if uniform else "POLYLINE_FLAT_COLOR"
            name, program = polyline, partial(Canvas.lines, width=self.width, shader=polyline)
        corners = points if indices is None else points[indices.ravel()]
        edges = numpy.diff(corners.reshape(-1, 3, 2), axis=1) if primitive == "TRIS" else numpy.diff(corners, axis=0)[:: 1 if primitive == "LINE_STRIP" else 2]
        attributes = (("pos", points),) if uniform else (("pos", points), ("color", colors))
        batch = batch_for_shader(
            gpu.shader.from_builtin(name),
            primitive,
            {attribute: gpu.types.Buffer("FLOAT", values.shape, memoryview(values)) for attribute, values in attributes},
            indices=None if indices is None else memoryview(indices),
        )
        paint = partial(draw_batch, batch, color=tuple(map(float, colors[0]))) if uniform else partial(draw_batch, batch)

        def painted(canvas: Canvas, /) -> None:
            drawn = edges @ (numpy.asarray(gpu.matrix.get_projection_matrix() @ gpu.matrix.get_model_view_matrix())[:2, :2].T * numpy.divide(gpu.state.viewport_get()[2:], 2.0))
            limited_fill(abs(numpy.linalg.det(drawn)) / 2.0 if primitive == "TRIS" else numpy.linalg.norm(drawn, axis=-1) * canvas.metrics.line(self.width))
            paint(program(canvas))

        return painted

    def drawn(self, canvas: Canvas) -> None:
        """Draws cached geometry under its blend."""
        if (paint := self._paint) is not None:
            with blended(self.blend):
                paint(canvas)


class Label(msgspec.Struct, frozen=True, kw_only=True):
    """Text anchored at a plot fraction, offset half a line into the plot."""

    text: str
    x: float
    y: float
    align: Align = Align.START


class Chart(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Plot of a size in device pixels with an editor-colored backdrop and native panel outline."""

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

    def drawn(self, canvas: Canvas, *, plot: Rect | None = None) -> "PresentedChart | None":
        """Draws a chart in the supplied pixel rectangle or the fitted editor corner."""
        bounds = self.bounds(canvas) if plot is None else plot
        metrics, theme = canvas.metrics, canvas.theme
        ui, font = metrics.theme.user_interface, metrics.styles.widget
        style = FontStyle(size=font)
        size = metrics.font(font)
        pitch = size + metrics.spaced(Spacing.BUTTON_Y)
        ink = theme.text

        def plotted() -> PresentedChart:
            canvas.frame(bounds, theme.back, display_color(ui.panel_outline), ui.panel_roundness * metrics.unit * 0.5)
            with mapped(bounds):
                seq.iter(lambda layer: layer.drawn(canvas))(self.layers)
            labels = ((label.text, (x + size * (0.5 - label.align.value), y + size * 0.5), label.align) for label in self.labels for x, y in (bounds.at(label.x, label.y),))
            caption_x = bounds.x + size / 2 + (bounds.width - size) * self.corner.value
            captions = ((line, (caption_x, bounds.top - index * pitch), self.corner) for index, line in enumerate(self.caption, 1))
            seq.iter(lambda row: canvas.label(row[0], row[1], ink, msgspec.structs.replace(style, align=row[2])))(chain(labels, captions))
            return PresentedChart(chart=self, bounds=bounds, extent=canvas.extent)

        return canvas.clipped(bounds, plotted)


class Sample(msgspec.Struct, frozen=True, kw_only=True):
    """A displayed sample's source vertex, plot fractions, and region pixel position."""

    index: int
    fraction: tuple[float, float]
    pixel: tuple[float, float]


class PresentedChart(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A chart's last painted placement and lazily projected samples in one region."""

    chart: Chart
    bounds: Rect
    extent: Rect

    @cached_property
    def clip(self) -> Rect:
        """Visible plot coverage independent of Blender's current redraw scissor."""
        return self.bounds.intersection(self.extent)

    @cached_property
    def _visible(self) -> Callable[[Layer], tuple[NDArray[numpy.uint32], NDArray[numpy.float64]]]:
        @cache
        def projected(layer: Layer) -> tuple[NDArray[numpy.uint32], NDArray[numpy.float64]]:
            bounds, clip, source = self.bounds, self.clip, layer.positions
            indices = layer.indices.map(lambda elements: elements.ravel()).default_with(lambda: numpy.arange(len(source), dtype=numpy.uint32))
            pixels = numpy.asarray(source[indices] * (bounds.width, bounds.height) + (bounds.x, bounds.y), dtype=numpy.float64)
            visible = ((pixels >= (clip.x, clip.y)) & (pixels <= (clip.right, clip.top))).all(axis=1)
            return indices[visible], pixels[visible]

        return projected

    def nearest(self, layer: Layer, pointer: tuple[float, float], /, *, reach: float) -> Option[Sample]:
        """Finds the closest drawn vertex within a device-pixel reach, breaking ties in draw order."""
        if not self.clip.contains(*pointer):
            return NOTHING
        indices, pixels = self._visible(layer)
        distances = numpy.sum(numpy.square(pixels - pointer), axis=1)
        if distances.size and distances[nearest := int(distances.argmin())] <= reach * reach:
            index = int(indices[nearest])
            x, y = layer.positions[index]
            px, py = pixels[nearest]
            return Some(Sample(index=index, fraction=(float(x), float(y)), pixel=(float(px), float(py))))
        return NOTHING


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MARKS]


def ruled(verticals: Iterable[float], horizontals: Iterable[float] = (), reach: float = 1.0) -> NDArray[numpy.float32]:
    """Returns plot-fraction `LINES` segments rising from the floor to `reach` at each vertical and spanning the plot at each horizontal."""
    segments = chain(((x, 0.0, x, reach) for x in verticals), ((0.0, y, 1.0, y) for y in horizontals))
    return numpy.fromiter(chain.from_iterable(segments), dtype=numpy.float32).reshape(-1, 2)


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
    """Plots histogram counts by exposure stop with a shared vertical scale."""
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

__all__ = ["GRID", "TRACE", "Chart", "Label", "Layer", "PresentedChart", "Primitive", "Sample", "ruled", "stop_histogram_chart", "vectorscope_chart"]
