"""Covered pixel samples, exposure metering, clipping counts, difference reach, tile tones, and PQ peak."""

from collections.abc import Callable
from itertools import pairwise, product, starmap
import math
from typing import ClassVar, Self

from expression import Error, identity, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, GRAY, WorkingSpace
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.buffers import applied, by_rows, unassociated
from rasm.rasters.frames import Rectangle
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Percent, Unit
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class Extent(msgspec.Struct, frozen=True, kw_only=True):
    """Lowest covered luminance and percentile frame white."""

    percentile: ClassVar[float] = 99.995
    low: float
    white: float


class ClippedCounts(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Per-channel and union clipped pixel counts and percentages over covered samples."""

    channels: NDArray[numpy.intp]
    covered_count: int
    low_union_count: int
    high_union_count: int

    @classmethod
    def of(cls, color: NDArray[numpy.float32], low: float, high: float) -> Self:
        """Counts per-channel and union pixels outside `[low, high)` (shape `(2, 3)` in `channels`)."""

        def clipped(rows: "slice[int, int, None]") -> NDArray[numpy.intp]:
            masks = numpy.stack((color[rows] < low, color[rows] >= high))
            return numpy.concatenate((masks, masks.any(axis=-1, keepdims=True)), axis=-1).sum(axis=1, dtype=numpy.intp)

        counts = sum(by_rows(clipped, *color.shape), numpy.zeros((2, color.shape[1] + 1), numpy.intp))
        return cls(channels=counts[:, :-1], covered_count=color.shape[0], low_union_count=int(counts[0, -1]), high_union_count=int(counts[1, -1]))

    @property
    def low_percent(self) -> float:
        """Share of covered pixels clipped below the low bound, in percent."""
        return 100.0 * self.low_union_count / self.covered_count if self.covered_count else 0.0

    @property
    def high_percent(self) -> float:
        """Share of covered pixels clipped at or above the high bound, in percent."""
        return 100.0 * self.high_union_count / self.covered_count if self.covered_count else 0.0


class Samples(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Straight RGB, float64 working luminance, and pixel coverage."""

    floor: ClassVar[float] = 1e-5
    color: NDArray[numpy.float32]
    luminance: NDArray[numpy.float64]
    covered: NDArray[numpy.bool]
    basis: NDArray[numpy.float64]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Self]:
        """Reads associated RGB or RGBA as straight samples with luminance derived from explicit `working` space."""
        return basis(config, working).map(lambda matrix: cls.in_basis(plane, matrix))

    @classmethod
    def in_basis(cls, plane: NDArray[numpy.float32], matrix: NDArray[numpy.float64]) -> Self:
        """Measures associated pixels using an already resolved RGB-to-XYZ basis."""
        covered = numpy.asarray((plane[..., 3:4] > 0.0).all(axis=-1))
        color, luminance = unassociated(plane)[..., :3], numpy.empty(covered.shape)

        def weigh(rows: "slice[int, int, None]") -> None:
            numpy.matmul(color[rows].astype(numpy.float64), matrix[1], out=luminance[rows])
            luminance[rows][~covered[rows]] = 0.0

        by_rows(weigh, plane.shape[0], math.prod(plane.shape[1:]))
        return cls(color=color, luminance=luminance, covered=covered, basis=matrix.copy())

    @classmethod
    def stops(cls, values: NDArray[numpy.float64], weights: NDArray[numpy.float64] | None = None) -> float:
        """Returns stops from the weighted mean log2 of luminance `values`, clamped to `floor`, to scene gray."""
        return math.log2(GRAY) - float(numpy.average(numpy.log2(numpy.maximum(values, cls.floor)), weights=weights))

    @property
    def finite(self) -> NDArray[numpy.bool]:
        """Covered pixels with finite luminance."""
        return numpy.asarray(self.covered & numpy.isfinite(self.luminance), dtype=numpy.bool)

    def chroma(self, held: NDArray[numpy.bool]) -> NDArray[numpy.float64]:
        """Returns full-range Cb and Cr rows of the `held` pixels under the working luminance weights, exactly zero for a neutral."""
        colors, weights = self.color[held], self.basis[1, [0, 2]]
        chroma = numpy.empty((len(colors), 2))

        def oppose(rows: "slice[int, int, None]") -> None:
            opponents = colors[rows][:, [0, 2]].astype(numpy.float64) - colors[rows][:, 1:2]
            chroma[rows] = ((opponents - (opponents @ weights)[:, None]) / (2.0 * (1.0 - weights)))[:, ::-1]

        by_rows(oppose, *colors.shape)
        return chroma

    def peak(self) -> Option[float]:
        """Returns covered percentile PQ peak in cd/m² through the SMPTE ST 2084 EOTF, absent without covered samples."""
        return pq_peak(self.color, self.covered)

    def percentile(self, rank: float) -> Option[float]:
        """Returns covered luminance at `rank` percentile."""
        return _sampled(self.luminance[self.finite]).map(lambda found: float(numpy.percentile(found, rank, overwrite_input=True, method="inverted_cdf")))

    def mean(self) -> Option[NDArray[numpy.float64]]:
        """Returns mean RGB of covered pixels with finite luminance, absent without samples."""
        return _sampled(self.color[self.finite]).map(lambda found: found.mean(axis=0, dtype=numpy.float64))

    def extent(self) -> Option[Extent]:
        """Returns covered luminance extent."""
        return _sampled(self.luminance[self.finite]).map(
            lambda found: Extent(low=float(found.min()), white=float(numpy.percentile(found, Extent.percentile, overwrite_input=True, method="inverted_cdf")))
        )

    def log_statistics(self) -> Option[tuple[float, float, float]]:
        """Returns mean, maximum, and minimum covered log luminance."""
        return _sampled(numpy.log2(numpy.maximum(self.luminance[self.finite], self.floor))).map(lambda found: (float(found.mean(dtype=numpy.float64)), float(found.max()), float(found.min())))

    def waveform(self, cells: tuple[int, int], *, value_range: tuple[float, float] = (0.0, 1.0)) -> NDArray[numpy.float64]:
        """Counts RGB and luminance by image column and value, collecting outliers in the outer rows."""
        height, width = self.covered.shape
        edges = numpy.linspace(*value_range, cells[1] + 1)[1:-1]
        values, columns = numpy.r_[-numpy.inf, edges, numpy.inf], numpy.linspace(0.0, width, min(cells[0], width) + 1)

        def traced(rows: "slice[int, int, None]") -> NDArray[numpy.float64]:
            held = self.covered[rows]
            across = numpy.nonzero(held)[1]
            return numpy.stack([numpy.histogram2d(channel, across, bins=(values, columns))[0] for channel in (*self.color[rows][held].T, self.luminance[rows][held])])

        return sum(by_rows(traced, height, 4 * width), numpy.zeros((4, values.size - 1, columns.size - 1)))


class Meter(msgspec.Struct, frozen=True, kw_only=True):
    """Exposure percentile trims, weight taken from samples outside the middle region, and metered region, the whole frame by default."""

    low: Percent = 0.0
    high: Percent = 100.0
    center_weight: Unit = 0.0
    middle: Rectangle = Rectangle(left=0.25, bottom=0.25, right=0.75, top=0.75)
    region: Rectangle = Rectangle()

    def stops(self, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Option[float]]:
        """Returns stops to scene gray in explicit `working` space, or absence without weighted samples.

        Samples level with a trim share alike what it keeps of them.
        """

        def metered(samples: Samples) -> Option[float]:
            covered = samples.finite
            found, weights = samples.luminance[covered], numpy.where(self.middle.mask(*samples.covered.shape), 1.0, 1.0 - self.center_weight)[covered]
            start, stop = self._ranks(found.size)
            kept = weights * _ranked(found, start, stop) if stop - start < found.size else weights
            return Some(Samples.stops(found, kept)) if kept.any() else NOTHING

        return Samples.of(config, plane[self.region.window(*plane.shape[:2])], working=working).map(metered)

    def counted_stops(self, counts: NDArray[numpy.integer], levels: NDArray[numpy.float64], /, *, middle: NDArray[numpy.integer] | None = None) -> Option[float]:
        """Returns stops to scene gray from pixel counts at ascending log2 luminance `levels`, `middle` the counts inside the middle region, or absence without weighted samples."""
        upper = numpy.cumsum(counts, dtype=numpy.float64)
        total = int(upper[-1])
        if not total:
            return NOTHING
        start, stop = self._ranks(total)
        kept = numpy.maximum(numpy.minimum(upper, stop) - numpy.maximum(upper - counts, start), 0.0)
        inside = 1.0 if middle is None else numpy.divide(middle, counts, out=numpy.zeros_like(kept), where=counts > 0)
        weights = kept * (1.0 - self.center_weight * (1.0 - inside))
        return Some(math.log2(GRAY) - float(numpy.average(levels, weights=weights))) if weights.any() else NOTHING

    def _ranks(self, total: int) -> tuple[int, int]:
        """First rank and end of the samples both trims keep, at least one."""
        start = min(math.floor(total * min(self.low, self.high) / 100.0), total - 1)
        return start, max(math.ceil(total * max(self.low, self.high) / 100.0), start + 1)


class Reach(msgspec.Struct, frozen=True, kw_only=True):
    """Quantile reach, automatic proof gain, peak absolute difference, and normalized hotspot coordinates between two planes."""

    quantile: float
    magnitude: float
    gain: float
    peak: float
    hotspot: tuple[float, float]

    @classmethod
    def of(cls, before: NDArray[numpy.float32], after: NDArray[numpy.float32], *, quantile: float = 0.96, ceiling: float = 64.0) -> Outcome[Self]:
        """Measures signed-difference quantile reach and hotspot location for proof auto-gain."""
        if before.shape != after.shape or before.ndim != 3 or before.shape[0] == 0 or before.shape[1] == 0 or before.shape[2] not in {3, 4}:
            return Error(Fault.of(RasterReason.SHAPE_MISMATCH, cls, after.shape, member=f"matching nonempty RGB/RGBA shape {before.shape}"))
        if not 0.0 < quantile <= 1.0:
            return Error(Fault.of(Reason.OUTSIDE, cls, quantile, member="a quantile above 0 and up to 1"))
        height, width, channels = before.shape
        difference, finite = numpy.empty((height, width)), numpy.empty((height, width), numpy.bool)

        def measure(rows: "slice[int, int, None]") -> None:
            first, second = before[rows], after[rows]
            largest = numpy.abs(second[..., :3].astype(numpy.float64) - first[..., :3]).max(axis=-1)
            finite[rows] = (first[..., 3:] > 0.0).all(axis=-1) & (second[..., 3:] > 0.0).all(axis=-1) & numpy.isfinite(largest)
            difference[rows] = numpy.where(finite[rows], largest, 0.0)

        by_rows(measure, height, 2 * width * channels)
        values = difference[finite]
        if values.size == 0:
            return Ok(cls(quantile=quantile, magnitude=0.0, gain=1.0, peak=0.0, hotspot=(0.5, 0.5)))
        magnitude = float(numpy.quantile(values, quantile, overwrite_input=True))
        row, column = divmod(int(numpy.argmax(difference)), width)
        gain = min(ceiling, 0.5 / magnitude) if magnitude > 0.0 else 1.0
        return Ok(cls(quantile=quantile, magnitude=magnitude, gain=gain, peak=float(difference[row, column]), hotspot=((column + 0.5) / width, 1.0 - (row + 0.5) / height)))


class TileTones(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Per-tile luminance quantiles (10th, 50th, 90th percentile), mean luminance, and coverage share over a grid."""

    means: NDArray[numpy.float64]
    lows: NDArray[numpy.float64]
    medians: NDArray[numpy.float64]
    highs: NDArray[numpy.float64]
    coverage: NDArray[numpy.float64]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], grid: tuple[int, int] = (4, 4), *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome["TileTones"]:
        """Divides `plane` into `grid` `(rows, columns)` tiles and computes working-space tonal statistics per tile."""
        tile_rows, tile_cols = grid

        def tiled(samples: Samples) -> TileTones:
            height, width = samples.covered.shape
            row_edges = numpy.linspace(0, height, tile_rows + 1, dtype=numpy.intp)
            col_edges = numpy.linspace(0, width, tile_cols + 1, dtype=numpy.intp)
            finite = samples.finite

            def cell_stats(rows: tuple[numpy.intp, numpy.intp], columns: tuple[numpy.intp, numpy.intp]) -> tuple[float, float, float, float, float]:
                window = slice(*rows), slice(*columns)
                mask = finite[window]
                values = samples.luminance[window][mask]
                match values.size:
                    case 0:
                        return 0.0, 0.0, 0.0, 0.0, 0.0
                    case _:
                        low, median, high = numpy.percentile(values, (10.0, 50.0, 90.0), method="inverted_cdf")
                        return float(values.mean()), float(low), float(median), float(high), values.size / mask.size

            packed = numpy.array(list(starmap(cell_stats, product(pairwise(row_edges), pairwise(col_edges)))), dtype=numpy.float64).reshape(*grid, 5)
            return cls(means=packed[..., 0], lows=packed[..., 1], medians=packed[..., 2], highs=packed[..., 3], coverage=packed[..., 4])

        return Samples.of(config, plane, working=working).map(tiled)


# --- [OPERATIONS] -----------------------------------------------------------------------


def neutral_levels(levels: NDArray[numpy.float64], cpu: PyOpenColorIO.CPUProcessor, weights: NDArray[numpy.float64], /, *, gain: float = 1.0) -> NDArray[numpy.float64]:
    """Returns the log2 luminance a processor and `gain` give neutrals at log2 luminance `levels`."""
    neutrals = numpy.repeat(numpy.exp2(levels).astype(numpy.float32)[:, None], 3, axis=1)
    return numpy.asarray(numpy.log2(numpy.maximum(numpy.matmul(applied(cpu, neutrals), weights, dtype=numpy.float64) * gain, Samples.floor)), dtype=numpy.float64)


def pq_peak(color: NDArray[numpy.float32], covered: NDArray[numpy.bool], /) -> Option[float]:
    """Returns the covered percentile of the largest straight PQ channel, in cd/m²."""
    codes = color.max(axis=-1)
    return _sampled(codes[covered & numpy.isfinite(codes)]).map(
        lambda held: float(colour.models.eotf_ST2084(numpy.clip(numpy.percentile(held, Extent.percentile, overwrite_input=True, method="inverted_cdf"), 0.0, 1.0)))
    )


def counted(values: NDArray[numpy.floating], bins: NDArray[numpy.float64], /, *, measured: Callable[[NDArray[numpy.floating]], NDArray[numpy.floating]] = identity) -> NDArray[numpy.intp]:
    """Counts what `measured` gives of a row of values between ascending bin edges."""
    return sum(by_rows(lambda rows: numpy.histogram(measured(values[rows]), bins=bins)[0], values.size, 1), numpy.zeros(bins.size - 1, numpy.intp))


def _ranked(values: NDArray[numpy.float64], start: int, stop: int, /) -> NDArray[numpy.float64]:
    """Share of each value the ranks from `start` up to `stop` keep, alike for values level with an end."""
    least, most = numpy.partition(values, (start, stop - 1))[[start, stop - 1]]

    def share(end: float, /) -> float:
        below, level = numpy.count_nonzero(values < end), numpy.count_nonzero(values == end)
        return (min(below + level, stop) - max(below, start)) / level

    return numpy.select((values == least, values == most, (values > least) & (values < most)), (share(least), share(most), 1.0), 0.0)


def _sampled[D: (numpy.float32, numpy.float64)](values: NDArray[D], /) -> Option[NDArray[D]]:
    return Some(values) if values.size else NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ClippedCounts", "Extent", "Meter", "Reach", "Samples", "TileTones", "neutral_levels", "pq_peak"]
