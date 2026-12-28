"""Builds stop histograms, vectorscope traces, and chromaticity plots from pixels."""

import math
from typing import Final

from expression import NOTHING, Option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.plots import GridLines, Plot, PlotLabel
from rasm.editors.theme import Color, Metrics
from rasm.rasters.analysis.scopes import Chromaticity, density_trace, StopHistogram, Vectorscope
from rasm.rasters.color.colorimetry import diagram_extent, spectral_locus
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

_MAJOR: Final[Color] = (1.0, 1.0, 1.0, 0.5)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PIXELS]


def stop_histogram_scope(
    config: PyOpenColorIO.Config,
    metrics: Metrics,
    ungraded: NDArray[numpy.float32],
    *,
    working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    graded: Option[NDArray[numpy.float32]] = NOTHING,
    bins: int = 112,
    caption: tuple[str, ...] = (),
    anchor: float = 0.0,
) -> Outcome[Plot]:
    """Evaluates working-space `StopHistogram` off-draw and builds a cached `Plot`."""

    def charted(histogram: StopHistogram) -> Plot:
        notes = caption or (
            f"Stop Histogram ({working.name if isinstance(working, WorkingSpace) else working})",
            f"Low {histogram.clipped.low_percent:.1f}%  High {histogram.clipped.high_percent:.1f}%",
        )
        return stop_histogram_plot(metrics, histogram.ungraded, (histogram.low_stop, histogram.high_stop), graded=histogram.graded.to_optional(), caption=notes, anchor=anchor)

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
    anchor: float = 1.0,
) -> Outcome[Plot]:
    """Evaluates working-space `Vectorscope` off-draw and builds a cached `Plot` from populated `(Cb, Cr)` bins."""

    def charted(scope: Vectorscope) -> Plot:
        centers, weights = density_trace(scope.trace)
        notes = caption or (f"Vectorscope ({working.name if isinstance(working, WorkingSpace) else working})",)
        return vectorscope_plot(metrics, ((centers - 0.5) / zoom)[:, ::-1], weights, targets=targets, caption=notes, anchor=anchor)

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
    anchor: float = 1.0,
) -> Outcome[Plot]:
    """Evaluates working-space CIE 1931 `Chromaticity` off-draw and builds a cached `Plot` with spectral locus and gamut triangles."""
    extent = diagram_extent()
    right, top = map(float, extent)
    side = float(metrics.unit * 10)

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
            width=side,
            height=side,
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
    metrics: Metrics,
    counts: NDArray[numpy.intp],
    stops: tuple[float, float],
    *,
    graded: NDArray[numpy.intp] | None = None,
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

    def trace(held: NDArray[numpy.intp], ink: Color) -> Geometry:
        return Geometry.of("LINE_STRIP", numpy.column_stack((low + (numpy.arange(held.size) + 0.5) * (high - low) / held.size, held / peak)), ink, width=1.5, blend="ADDITIVE")

    return Plot(
        width=width,
        height=width * 0.5,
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
    metrics: Metrics,
    chroma: NDArray[numpy.float32],
    weights: NDArray[numpy.float32] | None = None,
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

__all__ = ["chromaticity_scope", "stop_histogram_plot", "stop_histogram_scope", "vectorscope_plot", "vectorscope_scope"]
