"""Plots of exposure stops and of chroma."""

import math
from typing import Final

import numpy
from numpy.typing import NDArray

from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.plots import GridLines, Plot, PlotLabel
from rasm.editors.theme import Color, Metrics

# --- [VALUES] ---------------------------------------------------------------------------

_MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)
_MINOR: Final[Color] = (1.0, 1.0, 1.0, 0.08)
_RING: Final[Color] = (1.0, 1.0, 1.0, 0.2)

# --- [OPERATIONS] -----------------------------------------------------------------------


def stop_histogram_plot(
    metrics: Metrics,
    counts: NDArray[numpy.integer | numpy.floating],
    stops: tuple[float, float],
    *,
    graded: NDArray[numpy.integer | numpy.floating] | None = None,
    major_stops: tuple[float, ...] = (-6.0, -3.0, 0.0, 3.0),
    color: Color = Plot.trace_color,
    graded_color: Color = (0.35, 0.78, 1.0, 0.85),
    units: int = 10,
    caption: tuple[str, ...] = (),
    anchor: float = 0.0,
) -> Plot:
    """Plots how many pixels fall in each equal part of a range of exposure stops, before and after a grade on one scale."""
    low, high = stops
    width = float(metrics.unit * units)
    shown = tuple(stop for stop in major_stops if low <= stop <= high)
    traces = ((counts, color), *(() if graded is None else ((graded, graded_color),)))
    peak = max(float(held.max(initial=0)) for held, _ in traces) or 1.0

    def trace(held: NDArray[numpy.integer | numpy.floating], ink: Color) -> Geometry:
        return Geometry.of("LINE_STRIP", numpy.column_stack((low + (numpy.arange(held.size) + 0.5) * (high - low) / held.size, held / peak)), ink, width=1.5, blend="ADDITIVE")

    return Plot(
        width=width,
        height=width * 0.5,
        x=stops,
        grids=(
            GridLines(x=tuple(float(stop) for stop in range(math.ceil(low), math.floor(high) + 1) if stop not in major_stops), y=(0.25, 0.5, 0.75), color=_MINOR),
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
    metrics: Metrics,
    chroma: NDArray[numpy.floating],
    weights: NDArray[numpy.floating] | None = None,
    *,
    targets: tuple[tuple[str, float, float], ...] = (),
    skin_angle: float = math.radians(123.0),
    color: Color = Plot.trace_color,
    units: int = 10,
    caption: tuple[str, ...] = (),
    anchor: float = 1.0,
) -> Plot:
    """Plots rows of (Cb, Cr) within half a unit of gray, each point as strong as its weight, over rings, the skin tone line and named targets."""
    side = float(metrics.unit * units)
    turns = numpy.linspace(0.0, math.tau, 97)
    circle = numpy.column_stack((numpy.cos(turns), numpy.sin(turns)))
    half = float(metrics.scaled(3.0)) / max(1.0, side)
    corners = numpy.array(((-half, -half), (half, -half), (half, half), (-half, half)))
    outline = numpy.stack((corners, numpy.roll(corners, -1, axis=0)), axis=1).reshape(-1, 2)
    centers = numpy.array([(cb, cr) for _, cb, cr in targets]).reshape(-1, 1, 2)
    colors = color if weights is None else numpy.column_stack((numpy.broadcast_to(color[:3], (len(chroma), 3)), color[3] * numpy.clip(weights, 0.0, 1.0)))
    return Plot(
        width=side,
        height=side,
        x=(-0.5, 0.5),
        y=(-0.5, 0.5),
        grids=(GridLines(x=(0.0,), y=(0.0,)),),
        geometry=(
            *(Geometry.of("LINE_STRIP", circle * radius, _MAJOR if radius == 0.48 else _RING) for radius in (0.12, 0.24, 0.36, 0.48)),
            Geometry.of("LINES", ((0.0, 0.0), (0.48 * math.cos(skin_angle), 0.48 * math.sin(skin_angle))), (1.0, 0.72, 0.45, 0.6), width=1.25),
            *((Geometry.of("LINES", centers + outline, _MAJOR),) if targets else ()),
            *((Geometry.of("POINTS", chroma, colors, blend="ADDITIVE"),) if len(chroma) else ()),
        ),
        labels=tuple(PlotLabel(text=name, x=cb, y=cr, anchor=0.5) for name, cb, cr in targets),
        caption=caption,
        anchor=anchor,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["stop_histogram_plot", "vectorscope_plot"]
