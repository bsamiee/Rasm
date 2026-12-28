"""Builds stop histograms, vectorscope traces, and chromaticity plots from pixels."""

from expression import NOTHING, Option
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.editors.drawing.geometry import Geometry
from rasm.editors.drawing.plots import GridLines, Plot, PlotLabel
from rasm.editors.drawing.scopes import stop_histogram_plot, vectorscope_plot
from rasm.editors.theme import Metrics
from rasm.rasters.analysis.scopes import Chromaticity, density_trace, StopHistogram, Vectorscope
from rasm.rasters.color.colorimetry import diagram_extent, spectral_locus
from rasm.rasters.color.processors import WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["chromaticity_scope", "stop_histogram_scope", "vectorscope_scope"]
