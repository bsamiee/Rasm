"""Builds stop histograms, vectorscope traces, and chromaticity plots from pixels."""

from expression import NOTHING, Option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.editors.drawing.charts import Chart, GRID, Label, Layer, ruled, stop_histogram_chart, TRACE, vectorscope_chart
from rasm.editors.drawing.fonts import Align
from rasm.editors.resources.theme import Metrics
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
    corner: Align = Align.START,
) -> Outcome[Chart]:
    """Evaluates working-space `StopHistogram` off-draw and builds a cached `Chart`."""

    def charted(histogram: StopHistogram) -> Chart:
        notes = caption or (
            f"Stop Histogram ({working.name if isinstance(working, WorkingSpace) else working})",
            f"Low {histogram.clipped.low_percent:.1f}%  High {histogram.clipped.high_percent:.1f}%",
        )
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
        centers, weights = density_trace(scope.trace)
        cr, cb = ((centers - numpy.float32(0.5)) / numpy.float32(zoom)).T
        notes = caption or (f"Vectorscope ({working.name if isinstance(working, WorkingSpace) else working})",)
        return vectorscope_chart(metrics, cb, cr, weights=Some(weights), targets=targets, caption=notes, corner=corner)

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

    def loop(samples: NDArray[numpy.float64]) -> NDArray[numpy.float32]:
        return numpy.ascontiguousarray(numpy.vstack((samples, samples[:1])) / extent, dtype=numpy.float32)

    def charted(chrom: Chromaticity) -> Chart:
        centers, weights = density_trace(chrom.trace)
        colors = numpy.column_stack((numpy.broadcast_to(numpy.asarray(TRACE[:3], dtype=numpy.float32), (weights.size, 3)), TRACE[3] * weights))
        ticks_x, ticks_y = (tuple(step / bound for step in steps if step < bound) for bound, steps in zip(map(float, extent_f32), ((0.2, 0.4, 0.6), (0.2, 0.4, 0.6, 0.8)), strict=True))
        layers = (
            Layer.of("LINES", ruled(ticks_x, ticks_y), GRID),
            Layer.of("LINE_STRIP", loop(spectral_locus()), (1.0, 1.0, 1.0, 0.35), width=1.25),
            Layer.of("LINE_STRIP", loop(chrom.working[:3]), (0.35, 0.78, 1.0, 0.85), width=1.5),
            *(Layer.of("LINE_STRIP", loop(disp[:3]), (1.0, 0.72, 0.35, 0.85), width=1.25) for disp in chrom.display.to_list()),
            *((Layer.of("POINTS", centers, colors, blend="ADDITIVE"),) if weights.size else ()),
        )
        notes = caption or (f"CIE xy ({working.name if isinstance(working, WorkingSpace) else working})",)
        return Chart(width=side, height=side, layers=layers, labels=(Label(text="x", x=1.0, y=0.0, align=Align.END), Label(text="y", x=0.0, y=0.92, align=Align.START)), caption=notes, corner=corner)

    return Chromaticity.of(config, plane, view, cells, extent, working=working).map(charted)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["chromaticity_scope", "stop_histogram_scope", "vectorscope_scope"]
