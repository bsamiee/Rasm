"""Covered pixel samples, exposure metering, tile tones, and PQ peak."""

from collections.abc import Callable
from functools import reduce
from itertools import pairwise, product, starmap
import math
from typing import ClassVar, Self

from expression import NOTHING, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf, xyz_to_oklab
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, GRAY, WorkingSpace
from rasm.rasters.files.buffers import applied, map_row_bands, unassociated
from rasm.rasters.frames import Rectangle
from rasm.records.faults import Outcome
from rasm.records.fields import Percent, Unit
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class Extent(msgspec.Struct, frozen=True, kw_only=True):
    """Lowest covered luminance and percentile frame white."""

    percentile: ClassVar[float] = 99.995
    low: float
    white: float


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

        map_row_bands(weigh, plane.shape[0], math.prod(plane.shape[1:]))
        return cls(color=color, luminance=luminance, covered=covered, basis=matrix.copy())

    @classmethod
    def added[C: numpy.intp | numpy.float64](cls, plane: NDArray[numpy.float32], matrix: NDArray[numpy.float64], count: Callable[[Self], NDArray[C]], /) -> NDArray[C]:
        """Adds up what `count` finds in bands of rows, so a frame of any size is counted beside one band of it."""
        return reduce(numpy.add, map_row_bands(lambda rows: count(cls.in_basis(plane[rows], matrix)), plane.shape[0], 2 * math.prod(plane.shape[1:])))

    @classmethod
    def stops(cls, values: NDArray[numpy.float64]) -> float:
        """Returns stops from the mean log2 of luminance `values`, clamped to `floor`, to scene gray."""
        return -float(cls.exposures(values).mean())

    @classmethod
    def exposures(cls, luminance: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Returns the stops from scene gray to luminance values, clamped to `floor`."""
        return numpy.asarray(numpy.log2(numpy.maximum(luminance, cls.floor) / GRAY), dtype=numpy.float64)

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

        map_row_bands(oppose, *colors.shape)
        return chroma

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
        frame = plane[self.region.window(*plane.shape[:2])]
        inside = self.middle.mask(*frame.shape[:2])

        def metered(matrix: NDArray[numpy.float64]) -> Option[float]:
            def lit(rows: "slice[int, int, None]") -> tuple[NDArray[numpy.float64], NDArray[numpy.bool]]:
                samples = Samples.in_basis(frame[rows], matrix)
                return samples.luminance[samples.finite], inside[rows][samples.finite]

            found, central = map(numpy.concatenate, zip(*map_row_bands(lit, frame.shape[0], 2 * math.prod(frame.shape[1:])), strict=True))
            if not found.size:
                return NOTHING
            kept = self._kept(found)

            def weighed(part: "slice[int, int, None]") -> NDArray[numpy.float64]:
                weights = kept(found[part]) * numpy.where(central[part], 1.0, 1.0 - self.center_weight)
                return numpy.array((weights @ Samples.exposures(found[part]), weights.sum()))

            total, weight = reduce(numpy.add, map_row_bands(weighed, found.size, 1))
            return Some(-float(total / weight)) if weight > 0.0 else NOTHING

        return basis(config, working).map(metered)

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

    def _kept(self, values: NDArray[numpy.float64], /) -> Callable[[NDArray[numpy.float64]], NDArray[numpy.float64]]:
        """Finds the share of a value both trims keep, alike for values level with a trim."""
        start, stop = self._ranks(values.size)
        if stop - start == values.size:
            return numpy.ones_like
        least, most = numpy.partition(values, (start, stop - 1))[[start, stop - 1]]

        def share(end: float, /) -> float:
            below, level = numpy.count_nonzero(values < end), numpy.count_nonzero(values == end)
            return (min(below + level, stop) - max(below, start)) / level

        ends = share(least), share(most)
        return lambda part: numpy.select((part == least, part == most, (part > least) & (part < most)), (*ends, 1.0), 0.0)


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
        height, width = plane.shape[:2]
        rows, columns = (pairwise(numpy.linspace(0, extent, count + 1, dtype=numpy.intp).tolist()) for extent, count in zip((height, width), grid, strict=True))

        def tiled(matrix: NDArray[numpy.float64]) -> TileTones:
            def tones(down: tuple[int, int], across: tuple[int, int]) -> tuple[float, ...]:
                samples = Samples.in_basis(plane[slice(*down), slice(*across)], matrix)
                values = samples.luminance[samples.finite]
                return (float(values.mean()), *numpy.percentile(values, (10.0, 50.0, 90.0), method="inverted_cdf").tolist(), values.size / samples.covered.size) if values.size else (0.0,) * 5

            packed = numpy.array(list(starmap(tones, product(rows, columns))), dtype=numpy.float64).reshape(*grid, 5)
            return cls(means=packed[..., 0], lows=packed[..., 1], medians=packed[..., 2], highs=packed[..., 3], coverage=packed[..., 4])

        return basis(config, working).map(tiled)


# --- [OPERATIONS] -----------------------------------------------------------------------


def neutral_levels(levels: NDArray[numpy.float64], cpu: PyOpenColorIO.CPUProcessor, weights: NDArray[numpy.float64], /, *, gain: float = 1.0) -> NDArray[numpy.float64]:
    """Returns the log2 luminance a processor and `gain` give neutrals at log2 luminance `levels`."""
    neutrals = numpy.repeat(numpy.exp2(levels).astype(numpy.float32)[:, None], 3, axis=1)
    return numpy.asarray(numpy.log2(numpy.maximum(numpy.matmul(applied(cpu, neutrals), weights, dtype=numpy.float64) * gain, Samples.floor)), dtype=numpy.float64)


def card_white(codes: NDArray[numpy.uint8], reflectance: float, /) -> tuple[float, float, float] | None:
    """Returns the linear Rec.709 a white surface reads in the light of a card of known reflectance, from its eight-bit sRGB codes, None for one that is clipped or black."""
    red, green, blue = (srgb_eotf(codes.reshape(-1, 3) / 255.0).mean(0) / max(reflectance, 1e-3)).tolist()
    levels = codes.reshape(-1, 3).mean(0)
    return (red, green, blue) if levels.min() > 2.0 and levels.max() < 253.0 else None


def gray_tint(codes: NDArray[numpy.uint8], /, *, limit: float = 0.001) -> tuple[float, float, float] | None:
    """Returns the linear Rec.709 a gray of luminance 1 has in a picture that holds no color, from its eight-bit sRGB codes, None for one that holds some.

    Such a picture is one tint times its light: 95 of 100 pixels lie within `limit` of it in Oklab. Color photographs of a
    substance with a single hue, as copper or white marble, start at 0.002, so an uneven tint counts as color.
    """
    light = srgb_eotf(codes.reshape(-1, 3) / 255.0)
    luminance = light @ BT709_RGB_TO_XYZ[1]
    red, green, blue = ((light.mean(0) + 1e-6) / (luminance.mean() + 1e-6)).round(4).tolist()
    apart = xyz_to_oklab(light @ BT709_RGB_TO_XYZ.T) - xyz_to_oklab(numpy.outer(luminance, (red, green, blue)) @ BT709_RGB_TO_XYZ.T)
    return (red, green, blue) if numpy.percentile(numpy.hypot(apart[:, 1], apart[:, 2]), 95.0) <= limit else None


def pq_peak(color: NDArray[numpy.float32], covered: NDArray[numpy.bool], /) -> Option[float]:
    """Returns the covered percentile of the largest straight PQ channel, in cd/m²."""
    codes = color.max(axis=-1)
    return _sampled(codes[covered & numpy.isfinite(codes)]).map(
        lambda held: float(colour.models.eotf_ST2084(numpy.clip(numpy.percentile(held, Extent.percentile, overwrite_input=True, method="inverted_cdf"), 0.0, 1.0)))
    )


def _sampled[D: (numpy.float32, numpy.float64)](values: NDArray[D], /) -> Option[NDArray[D]]:
    return Some(values) if values.size else NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Extent", "Meter", "Samples", "TileTones", "card_white", "gray_tint", "neutral_levels", "pq_peak"]
