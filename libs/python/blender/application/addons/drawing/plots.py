"""Plots of data over an editor, with grid lines, labels and the point nearest the pointer."""

from collections.abc import Iterator
from functools import cached_property
from itertools import chain
from typing import ClassVar

from expression import NOTHING, Option, Some
import msgspec
import numpy

from rasm.addons.drawing.canvas import Canvas, RoundedRect
from rasm.addons.drawing.framebuffer import mapped
from rasm.addons.drawing.shaders import Geometry
from rasm.addons.rectangles import Rect
from rasm.addons.theme import Color, display_color, Spacing

# --- [TYPES] ----------------------------------------------------------------------------


class GridLines(msgspec.Struct, frozen=True, kw_only=True):
    """Lines across the plot at values of either axis."""

    x: tuple[float, ...] = ()
    y: tuple[float, ...] = ()
    color: Color = (1.0, 1.0, 1.0, 0.2)


class PlotLabel(msgspec.Struct, frozen=True, kw_only=True):
    """Text half a line above a point of the plot, `anchor` being the share of its width left of that point."""

    text: str
    x: float
    y: float
    anchor: float = 0.0


class PlotPoint(msgspec.Struct, frozen=True, kw_only=True):
    """A drawn vertex with its index in the geometry, its value on both axes and its region pixel."""

    index: int
    value: tuple[float, float]
    pixel: tuple[float, float]


class Plot(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Geometry drawn in the units of two axis ranges, over a panel in the editor's colors, its size counted in button heights so one plot fits every display and interface scale.

    `anchor` is the share of the editor's free width left of the plot, so 0 keeps it at the left edge and 1 at the right.
    """

    trace_color: ClassVar[Color] = (1.0, 1.0, 1.0, 0.75)
    width: float
    height: float
    x: tuple[float, float] = (0.0, 1.0)
    y: tuple[float, float] = (0.0, 1.0)
    grids: tuple[GridLines, ...] = ()
    geometry: tuple[Geometry, ...] = ()
    labels: tuple[PlotLabel, ...] = ()
    caption: tuple[str, ...] = ()
    anchor: float = 0.0

    @cached_property
    def _rules(self) -> tuple[Geometry, ...]:
        (left, right), (low, high) = self.x, self.y

        def segments(grid: GridLines) -> Iterator[tuple[float, float]]:
            yield from chain.from_iterable(((x, low), (x, high)) for x in grid.x)
            yield from chain.from_iterable(((left, y), (right, y)) for y in grid.y)

        return tuple(Geometry.of("LINES", tuple(segments(grid)), grid.color) for grid in self.grids)

    def bounds(self, canvas: Canvas) -> Rect:
        """Returns where the plot goes in an editor, shrunk in proportion to fit the visible part."""
        extent, margin = canvas.extent, canvas.metrics.margin
        free = extent.width - 2.0 * margin
        scale = max(0.0, min(canvas.metrics.unit, free / self.width, (extent.height - 2.0 * margin) / self.height))
        width, height = self.width * scale, self.height * scale
        return Rect(extent.x + margin + (free - width) * self.anchor, extent.y + margin, width, height)

    def drawn(self, canvas: Canvas, *, bounds: Rect | None = None) -> "DrawnPlot | None":
        """Draws the plot at the bottom of the editor or in a rectangle, and returns where its data went, or nothing when out of sight."""
        plot = self.bounds(canvas) if bounds is None else bounds
        placed = DrawnPlot(plot=self, bounds=plot, extent=canvas.extent)
        metrics = canvas.metrics
        ui, size = metrics.theme.user_interface, metrics.font(metrics.styles.widget)
        pitch = size + metrics.spaced(Spacing.BUTTON_Y)

        def painted() -> DrawnPlot:
            canvas.boxes(RoundedRect(rect=plot, fill=canvas.theme.back, edge=display_color(ui.panel_outline), radius=ui.panel_roundness * metrics.unit * 0.5))
            with mapped(plot, self.x, self.y):
                for geometry in (*self._rules, *self.geometry):
                    canvas.draw(geometry)
            for label in self.labels:
                x, y = placed.pixel(label.x, label.y)
                canvas.text(label.text, (x + size * (0.5 - label.anchor), y + size * 0.5), anchor=(label.anchor, 0.0))
            for row, line in enumerate(self.caption, 1):
                canvas.text(line, (plot.x + size / 2 + (plot.width - size) * self.anchor, plot.top - row * pitch), anchor=(self.anchor, 0.0))
            return placed

        return canvas.clipped(plot, painted)


class DrawnPlot(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Where a plot was last drawn in one region."""

    plot: Plot
    bounds: Rect
    extent: Rect

    @property
    def clip(self) -> Rect:
        """The part of the plot the editor shows."""
        return self.bounds.intersection(self.extent)

    def pixel(self, x: float, y: float, /) -> tuple[float, float]:
        """Maps values on both axes to a region pixel."""
        (left, right), (low, high) = self.plot.x, self.plot.y
        return self.bounds.at((x - left) / (right - left), (y - low) / (high - low))

    def nearest(self, geometry: Geometry, pointer: tuple[float, float], /, *, reach: float) -> Option[PlotPoint]:
        """Returns the visible vertex closest to a region pixel within a distance in device pixels, the first drawn of equals."""
        clip = self.clip
        if not clip.contains(*pointer):
            return NOTHING
        (left, right), (low, high), bounds = self.plot.x, self.plot.y, self.bounds
        order = geometry.vertices
        values = geometry.positions[order, :2].astype(numpy.float64)
        pixels = (values - (left, low)) * (bounds.width / (right - left), bounds.height / (high - low)) + (bounds.x, bounds.y)
        shown = numpy.flatnonzero(((pixels >= (clip.x, clip.y)) & (pixels <= (clip.right, clip.top))).all(axis=1))
        distances = numpy.square(pixels[shown] - pointer).sum(axis=1)
        if not distances.size or distances[closest := int(distances.argmin())] > reach * reach:
            return NOTHING
        found = shown[closest]
        (x, y), (across, up) = values[found], pixels[found]
        return Some(PlotPoint(index=int(order[found]), value=(float(x), float(y)), pixel=(float(across), float(up))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DrawnPlot", "GridLines", "Plot", "PlotLabel", "PlotPoint"]
