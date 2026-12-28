"""Image scopes and color distributions: histograms, waveforms, vectorscopes, chromatic profiles, clipping, view bands, and CIE xy diagrams, each counted in bands of rows."""

from functools import partial, reduce
import math
from typing import ClassVar, Self

from expression import NOTHING, Ok, Option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import coordinates
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, chromaticities, GRAY, processor, WorkingSpace, xyz
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import applied, map_row_bands
from rasm.records.faults import combined, Outcome
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class Histogram(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Covered pixels by their luminance and channels between ascending `edges`, and those clipped at two levels.

    `clipped` counts below the low level and from the high one on, in any channel and then in red, green and blue.
    """

    edges: NDArray[numpy.float64]
    counts: NDArray[numpy.intp]
    channels: NDArray[numpy.intp]
    clipped: NDArray[numpy.intp]
    covered: int

    @classmethod
    def of(
        cls,
        config: PyOpenColorIO.Config,
        plane: NDArray[numpy.float32],
        edges: NDArray[numpy.float64],
        /,
        *,
        clip: tuple[float, float] = (0.0, 1.0),
        working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    ) -> Outcome[Self]:
        """Counts a frame between edges of `stops`, `linear` or any others, values past both ends in the outer bins."""
        bins = numpy.concatenate(([-numpy.inf], edges[1:-1], [numpy.inf]))

        def counted(samples: Samples) -> NDArray[numpy.intp]:
            color = samples.color[samples.covered]
            past = numpy.stack((color < clip[0], color >= clip[1]), axis=-1)
            clipped = numpy.vstack((past.any(axis=1).sum(axis=0), past.sum(axis=0)))
            lanes = numpy.stack([numpy.histogram(lane, bins)[0] for lane in (samples.luminance[samples.finite], *color.T)])
            return numpy.column_stack((lanes, clipped, numpy.full(4, len(color)))).astype(numpy.intp)

        def built(found: NDArray[numpy.intp]) -> Self:
            return cls(edges=edges, counts=found[0, :-3], channels=found[1:, :-3], clipped=found[:, -3:-1], covered=int(found[0, -1]))

        return basis(config, working).map(lambda matrix: built(Samples.added(plane, matrix, counted)))

    @staticmethod
    def stops(low: float = -8.0, high: float = 6.0, bins: int = 112) -> NDArray[numpy.float64]:
        """Returns edges at even exposure stops from scene gray."""
        return GRAY * numpy.logspace(low, high, bins + 1, base=2.0)

    @staticmethod
    def linear(headroom: int = 4, resolution: int = 256) -> NDArray[numpy.float64]:
        """Returns edges even in light up to one, then even in each of `headroom` stops above it."""
        return numpy.concatenate((numpy.arange(resolution) / resolution, numpy.exp2(numpy.arange(resolution * headroom + 1) / resolution)))

    @property
    def percent(self) -> tuple[float, float]:
        """Shares of the covered pixels with a channel past the low and the high level, in percent."""
        low, high = (100.0 * self.clipped[0] / max(self.covered, 1)).tolist()
        return low, high

    def mask(self, values: NDArray[numpy.float32 | numpy.float64], first: int, last: int, /) -> NDArray[numpy.bool]:
        """Marks the values the bins from `first` through `last` count."""
        bins: NDArray[numpy.intp] = numpy.searchsorted(self.edges[1:-1], values, side="right")
        return numpy.asarray((bins >= first) & (bins <= last) & ~numpy.isnan(values), dtype=numpy.bool)


class Waveform(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Covered pixels by image column and value, one plane for red, green, blue and luminance with values up its rows."""

    trace: NDArray[numpy.float64]

    @classmethod
    def of(
        cls,
        config: PyOpenColorIO.Config,
        plane: NDArray[numpy.float32],
        cells: tuple[int, int],
        *,
        value_range: tuple[float, float] = (0.0, 1.0),
        working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    ) -> Outcome[Self]:
        """Counts over `cells` columns and rows, outliers in the outer rows."""
        width = plane.shape[1]
        values = numpy.concatenate(([-numpy.inf], numpy.linspace(*value_range, cells[1] + 1)[1:-1], [numpy.inf]))
        columns = numpy.linspace(0.0, width, min(cells[0], width) + 1)

        def counted(samples: Samples) -> NDArray[numpy.float64]:
            across = numpy.nonzero(samples.covered)[1]
            lanes = *samples.color[samples.covered].T, samples.luminance[samples.covered]
            return numpy.stack([numpy.histogram2d(lane, across, bins=(values, columns))[0] for lane in lanes])

        return basis(config, working).map(lambda matrix: cls(trace=Samples.added(plane, matrix, counted)))


class Vectorscope(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Centered Cb/Cr density, with Cr rows and Cb columns, using working-space luma weights."""

    trace: NDArray[numpy.float64]
    inverse: NDArray[numpy.float64]

    @classmethod
    def of(
        cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], cells: tuple[int, int], zoom: float = 1.0, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
    ) -> Outcome["Vectorscope"]:
        """Returns covered Cb/Cr counts with full-range YCbCr-to-RGB matrix derived from explicit `working` luminance weights."""
        reach = 0.5 / zoom

        def counted(samples: Samples) -> NDArray[numpy.float64]:
            chroma = samples.chroma(samples.covered)
            cb, cr = chroma[((chroma >= -reach) & (chroma < reach)).all(axis=-1)].T
            return numpy.histogram2d(cr, cb, bins=(cells[1], cells[0]), range=((-reach, reach), (-reach, reach)))[0]

        def traced(matrix: NDArray[numpy.float64]) -> Vectorscope:
            return cls(trace=Samples.added(plane, matrix, counted), inverse=numpy.asarray(colour.models.matrix_YCbCr(matrix[1, (0, 2)]), dtype=numpy.float64))

        return basis(config, working).map(traced)


class ChromaticProfile(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Covered hue-angle distribution, mean chroma, 95th-percentile chroma, and CIE xy chromaticity centroid in explicit working space."""

    hue_edges: NDArray[numpy.float64]
    hue_counts: NDArray[numpy.intp]
    mean_chroma: float
    peak_chroma: float
    centroid_xy: NDArray[numpy.float64]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR, bins: int = 36) -> Outcome["ChromaticProfile"]:
        """Measures hue histogram, chroma spread, and CIE xy centroid of covered pixels in explicit `working` space."""
        hue_edges = numpy.linspace(-math.pi, math.pi, bins + 1, dtype=numpy.float64)

        def profiled(matrix: NDArray[numpy.float64]) -> ChromaticProfile:
            def measured(rows: "slice[int, int, None]") -> tuple[NDArray[numpy.float64], NDArray[numpy.intp], NDArray[numpy.float64]]:
                samples = Samples.in_basis(plane[rows], matrix)
                cb, cr = samples.chroma(samples.finite).T
                xy = coordinates(samples.color[samples.finite].astype(numpy.float64) @ matrix.T)
                valid = xy[numpy.isfinite(xy).all(axis=-1)]
                return numpy.hypot(cb, cr), numpy.histogram(numpy.arctan2(cr, cb), bins=hue_edges)[0], numpy.append(valid.sum(axis=0), len(valid))

            chroma, counts, sums = zip(*map_row_bands(measured, plane.shape[0], 2 * math.prod(plane.shape[1:])), strict=True)
            total, spread = numpy.sum(sums, axis=0), numpy.concatenate(chroma)
            return cls(
                hue_edges=hue_edges,
                hue_counts=numpy.sum(counts, axis=0),
                mean_chroma=float(spread.mean()) if spread.size else 0.0,
                peak_chroma=float(numpy.percentile(spread, 95.0, overwrite_input=True, method="inverted_cdf")) if spread.size else 0.0,
                centroid_xy=numpy.divide(total[:2], total[2], out=numpy.full(2, numpy.nan), where=total[2] > 0.0),
            )

        return basis(config, working).map(profiled)


class Clipping(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Covered pixels with a color channel at either written-code endpoint."""

    low_channels: NDArray[numpy.bool]
    high_channels: NDArray[numpy.bool]
    covered: NDArray[numpy.bool]

    @classmethod
    def of(cls, codes: NDArray[numpy.uint8 | numpy.uint16]) -> Self:
        """Returns channel masks at code endpoints of array dtype."""
        color, covered = codes[..., :3], numpy.asarray((codes[..., 3:] > 0).all(axis=-1), dtype=numpy.bool)
        return cls(low_channels=(color == 0) & covered[..., None], high_channels=(color == numpy.iinfo(codes.dtype).max) & covered[..., None], covered=covered)

    @property
    def low(self) -> NDArray[numpy.bool]:
        """Pixels with a channel at the lowest code."""
        return numpy.asarray(self.low_channels.any(axis=-1), dtype=numpy.bool)

    @property
    def high(self) -> NDArray[numpy.bool]:
        """Pixels with a channel at the highest code."""
        return numpy.asarray(self.high_channels.any(axis=-1), dtype=numpy.bool)

    def percent(self, clipped: NDArray[numpy.bool]) -> float:
        """Share of covered pixels a mask holds, in percent."""
        return 100.0 * int(numpy.count_nonzero(clipped)) / max(1, int(numpy.count_nonzero(self.covered)))


class Bands(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Constant view colors and their scene-linear boundaries in ramp order, the ramp spanning a caller's exposure stop range."""

    resolution: ClassVar[int] = 256
    colors: NDArray[numpy.float32]
    edges: NDArray[numpy.float64]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, view: DisplayView, stops: tuple[float, float], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Option[Self]]:
        """Reads a stepped view's constant levels across `stops`, the lowest and highest exposure, absent unless each level the range holds whole outlasts every step between levels."""
        least, most = stops
        exposures = numpy.arange(math.ceil(least * cls.resolution), math.floor(most * cls.resolution) + 1) / cls.resolution

        def banded(formed: NDArray[numpy.float32]) -> Option[Self]:
            colors = formed[0]
            steps = numpy.diff(numpy.pad((colors[1:] == colors[:-1]).all(axis=-1), 1).astype(numpy.int8))
            starts, ends = numpy.flatnonzero(steps == 1), numpy.flatnonzero(steps == -1)
            stepped = starts.size > 2 and (ends - starts)[1:-1].min() > (starts[1:] - ends[:-1]).max()
            return Some(cls(colors=colors[starts], edges=numpy.exp2((exposures[ends[:-1]] + exposures[starts[1:]]) / 2.0))) if stepped else NOTHING

        return view.form(config, numpy.repeat(numpy.exp2(exposures).astype(numpy.float32)[None, :, None], 3, axis=-1), working).map(banded)


class Chromaticity(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """CIE xy density over the diagram frame with working and display chromaticities."""

    trace: NDArray[numpy.float64]
    working: NDArray[numpy.float64]
    display: Option[NDArray[numpy.float64]]

    @classmethod
    def of(
        cls,
        config: PyOpenColorIO.Config,
        plane: NDArray[numpy.float32],
        view: DisplayView,
        cells: tuple[int, int],
        extent: NDArray[numpy.float64],
        *,
        working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    ) -> Outcome["Chromaticity"]:
        """Returns xy counts over `cells` spanning the diagram frame from the origin to the `extent` corner, or every fault."""
        frame = tuple((0.0, float(bound)) for bound in extent)

        def built(built_xyz: PyOpenColorIO.Processor, working_xy: NDArray[numpy.float64], display: Option[NDArray[numpy.float64]]) -> Chromaticity:
            cpu = built_xyz.getDefaultCPUProcessor()

            def counts(rows: "slice[int, int, None]") -> NDArray[numpy.float64]:
                shown = plane[rows][(plane[rows][..., 3:] > 0.0).all(axis=-1)]
                return numpy.histogramdd(coordinates(applied(cpu, shown)[..., :3]), bins=cells, range=frame)[0]

            return cls(trace=reduce(numpy.add, map_row_bands(counts, plane.shape[0], 2 * math.prod(plane.shape[1:]))), working=working_xy, display=display)

        shown = view.colorspace(config).filter(lambda space: not space.isData()).map(lambda space: chromaticities(config, space.getName()).map(Some)).default_value(Ok(NOTHING))
        return combined(xyz(config, working).bind(partial(processor, config)), chromaticities(config, working), shown).map(built)


# --- [OPERATIONS] -----------------------------------------------------------------------


def stop_contours(samples: Samples) -> NDArray[numpy.bool]:
    """Marks covered pixels whose right or lower neighbor lies in another whole stop from middle gray."""
    stops, held = numpy.floor(Samples.exposures(samples.luminance)), samples.finite
    down: NDArray[numpy.bool] = numpy.pad(held[:-1] & held[1:] & (stops[1:] != stops[:-1]), ((0, 1), (0, 0)))
    across: NDArray[numpy.bool] = numpy.pad(held[:, :-1] & held[:, 1:] & (stops[:, 1:] != stops[:, :-1]), ((0, 0), (0, 1)))
    return down | across


def density_trace(density: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Returns occupied bin centers in unit coordinates and normalized log-count weights."""
    indices = numpy.nonzero(density > 0.0)
    centers = (numpy.column_stack(indices) + 0.5) / numpy.asarray(density.shape)
    weights = numpy.log1p(density[indices])
    peak = weights.max(initial=0.0)
    return centers.astype(numpy.float32), (weights / (peak or 1.0)).astype(numpy.float32)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bands", "ChromaticProfile", "Chromaticity", "Clipping", "Histogram", "Vectorscope", "Waveform", "density_trace", "stop_contours"]
