"""Covered samples and working-space readings: exposure metering, stop histograms, vectorscopes, waveforms, clipping, reach, tile tones, chromatic profiles, view bands, and chromaticity."""

import math
from typing import ClassVar, Self

from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.records import combined, Fault, Outcome, Unit

from ..color.colorimetry import coordinates, rgb_to_ycbcr, st2084_eotf, ycbcr_to_rgb_matrix
from ..color.processors import chromaticities, converted, DisplayView, GRAY, luma, WorkingSpace, xyz
from ..errors import ImagingReason
from ..files.buffers import Frozen, unassociated
from ..geometry.frames import Region
from ..geometry.units import Percent

# --- [MODELS] ---------------------------------------------------------------------------


class Extent(msgspec.Struct, frozen=True, kw_only=True):
    """Lowest covered luminance and percentile frame white."""

    percentile: ClassVar[float] = 99.995
    low: float
    white: float


class ClippedCounts(Frozen, frozen=True, kw_only=True, eq=False):
    """Per-channel and union clipped pixel counts and percentages over covered samples."""

    channels: NDArray[numpy.intp]
    covered_count: int
    low_union_count: int
    high_union_count: int
    low_percent: float
    high_percent: float

    @classmethod
    def of(cls, color: NDArray[numpy.float32], low: float, high: float) -> Self:
        """Counts per-channel and union pixels outside `[low, high)` (shape `(2, 3)` in `channels`)."""
        covered = int(color.shape[0])
        low_mask = color < low
        high_mask = color >= high
        per_channel = numpy.stack((low_mask.sum(axis=0, dtype=numpy.intp), high_mask.sum(axis=0, dtype=numpy.intp)))
        low_union = int(low_mask.any(axis=-1).sum())
        high_union = int(high_mask.any(axis=-1).sum())
        scale = 100.0 / covered if covered > 0 else 0.0
        return cls(channels=per_channel, covered_count=covered, low_union_count=low_union, high_union_count=high_union, low_percent=low_union * scale, high_percent=high_union * scale)


class Samples(Frozen, frozen=True, kw_only=True, eq=False):
    """Straight RGB, float64 working luminance, and pixel coverage."""

    floor: ClassVar[float] = 1e-5
    color: NDArray[numpy.float32]
    luminance: NDArray[numpy.float64]
    covered: NDArray[numpy.bool]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Self]:
        """Reads associated RGB or RGBA as straight samples with luminance derived from explicit `working` space."""
        straight, covered = unassociated(plane)[..., :3], numpy.asarray((plane[..., 3:] > 0.0).all(axis=-1), dtype=numpy.bool)
        return luma(config, working).map(lambda coefficients: cls(color=straight, luminance=numpy.where(covered, numpy.matmul(straight, coefficients, dtype=numpy.float64), 0.0), covered=covered))

    @classmethod
    def stops(cls, values: NDArray[numpy.float64], weights: NDArray[numpy.float64] | None = None) -> float:
        """Returns stops from the weighted mean log2 of luminance `values`, clamped to `floor`, to scene gray."""
        return math.log2(GRAY) - float(numpy.average(numpy.log2(numpy.maximum(values, cls.floor)), weights=weights))

    @property
    def finite(self) -> NDArray[numpy.bool]:
        """Covered pixels with finite luminance."""
        return numpy.asarray(self.covered & numpy.isfinite(self.luminance), dtype=numpy.bool)

    def peak(self) -> Option[float]:
        """Returns covered percentile PQ peak in cd/m² through the SMPTE ST 2084 EOTF, absent without covered samples."""
        found = (greatest := self.color.max(axis=-1))[self.covered & numpy.isfinite(greatest)]
        return (
            Some(found)
            .filter(lambda held: held.size > 0)
            .map(lambda held: float(st2084_eotf(numpy.clip(numpy.percentile(held, Extent.percentile, overwrite_input=True, method="inverted_cdf"), 0.0, 1.0))))
        )

    def percentile(self, rank: float) -> Option[float]:
        """Returns covered luminance at `rank` percentile."""
        return Some(self.luminance[self.finite]).filter(lambda found: found.size > 0).map(lambda found: float(numpy.percentile(found, rank, overwrite_input=True, method="inverted_cdf")))

    def mean(self) -> Option[NDArray[numpy.float64]]:
        """Returns mean RGB of covered pixels with finite luminance, absent without samples."""
        return Some(self.color[self.finite]).filter(lambda found: found.shape[0] > 0).map(lambda found: found.mean(axis=0, dtype=numpy.float64))

    def extent(self) -> Option[Extent]:
        """Returns covered luminance extent."""
        return (
            Some(self.luminance[self.finite])
            .filter(lambda found: found.size > 0)
            .map(lambda found: Extent(low=float(found.min()), white=float(numpy.percentile(found, Extent.percentile, overwrite_input=True, method="inverted_cdf"))))
        )

    def log_statistics(self) -> Option[tuple[float, float, float]]:
        """Returns mean, maximum, and minimum covered log luminance."""
        return (
            Some(numpy.log2(numpy.maximum(self.luminance[self.finite], self.floor)))
            .filter(lambda found: found.size > 0)
            .map(lambda found: (float(found.mean(dtype=numpy.float64)), float(found.max()), float(found.min())))
        )

    def waveform(self, cells: tuple[int, int]) -> NDArray[numpy.float64]:
        """Returns covered R, G, B, and luminance density planes over `cells` column groups and value rows."""
        height, width = self.covered.shape
        rows = cells[1]
        columns = numpy.broadcast_to(numpy.arange(width), (height, width))[self.covered]
        bins = (numpy.r_[-numpy.inf, numpy.arange(1, rows) / rows, numpy.inf], numpy.linspace(0.0, width, min(cells[0], width) + 1))
        return numpy.stack(tuple(numpy.histogram2d(channel, columns, bins=bins)[0] for channel in numpy.column_stack((self.color[self.covered], self.luminance[self.covered])).T))


class Meter(msgspec.Struct, frozen=True, kw_only=True):
    """Exposure percentile trims, weight taken from samples outside the middle region, and metered region, the whole frame by default."""

    low: Percent = 0.0
    high: Percent = 100.0
    center_weight: Unit = 0.0
    middle: Region = Region(left=0.25, bottom=0.25, right=0.75, top=0.75)
    region: Region = Region()

    def stops(self, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Option[float]]:
        """Returns stops to scene gray in explicit `working` space, or absence without weighted samples."""

        def metered(samples: Samples) -> Option[float]:
            covered = samples.finite
            found, weights = samples.luminance[covered], numpy.where(self.middle.mask(*samples.covered.shape), 1.0, 1.0 - self.center_weight)[covered]
            start = min(math.floor(found.size * min(self.low, self.high) / 100.0), found.size - 1)
            kept = numpy.argsort(found, stable=True)[start : max(math.ceil(found.size * max(self.low, self.high) / 100.0), start + 1)]
            return Some(weights[kept]).filter(lambda selected: bool(selected.sum(dtype=numpy.float64) > 0.0)).map(lambda selected: Samples.stops(found[kept], selected))

        return Samples.of(config, plane[self.region.window(*plane.shape[:2])], working=working).map(metered)


class Histogram(Frozen, frozen=True, kw_only=True, eq=False):
    """Covered luminance and channel counts, linear to one, then four log stops, with union and per-channel clipping summaries."""

    resolution: ClassVar[int] = 256
    headroom: ClassVar[int] = 4
    counts: NDArray[numpy.intp]
    channels: NDArray[numpy.intp]
    clipped: Option[ClippedCounts]

    @classmethod
    def of(
        cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], clip: Option[tuple[float, float]] = NOTHING, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
    ) -> Outcome["Histogram"]:
        """Counts covered RGB and working-space luminance, `clip` computing union and per-channel clipping outside `[low, high)`."""

        def counted(samples: Samples) -> Histogram:
            color, bins = samples.color[samples.covered], numpy.r_[-numpy.inf, cls.edges(), numpy.inf]
            return cls(
                counts=numpy.histogram(samples.luminance[samples.covered], bins=bins)[0],
                channels=numpy.stack(tuple(numpy.histogram(channel, bins=bins)[0] for channel in color.T)),
                clipped=clip.map(lambda levels: ClippedCounts.of(color, levels[0], levels[1])),
            )

        return Samples.of(config, plane, working=working).map(counted)

    @classmethod
    def edges(cls) -> NDArray[numpy.float64]:
        """Returns inner luminance bin boundaries."""
        return numpy.concatenate((numpy.arange(1, cls.resolution) / cls.resolution, numpy.exp2(numpy.arange(cls.resolution * cls.headroom + 1) / cls.resolution)))

    @classmethod
    def mask(cls, values: NDArray[numpy.float32] | NDArray[numpy.float64], first: int, last: int) -> NDArray[numpy.bool]:
        """Selects non-NaN values in inclusive bin interval."""
        bins = numpy.searchsorted(cls.edges(), values, side="right")
        return (bins >= first) & (bins <= last) & ~numpy.isnan(values).astype(numpy.bool, copy=False)


class StopHistogram(Frozen, frozen=True, kw_only=True, eq=False):
    """Signed exposure-stop histogram on `[-8.0, +6.0]` around `GRAY = 0.18` with dual ungraded and optional graded series and union clipping statistics."""

    low_stop: ClassVar[float] = -8.0
    high_stop: ClassVar[float] = 6.0
    edges: NDArray[numpy.float64]
    ungraded: NDArray[numpy.intp]
    graded: Option[NDArray[numpy.intp]]
    channels: NDArray[numpy.intp]
    covered_count: int
    low_union_count: int
    high_union_count: int
    low_percent: float
    high_percent: float
    clipped_channels: NDArray[numpy.intp]

    @classmethod
    def stop_of(cls, luminance: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Maps working luminance to signed stops relative to `GRAY = 0.18` (`0.18 -> 0.0`)."""
        return numpy.asarray(numpy.log2(numpy.maximum(luminance, Samples.floor) / GRAY), dtype=numpy.float64)

    @classmethod
    def of(
        cls,
        config: PyOpenColorIO.Config,
        plane: NDArray[numpy.float32],
        *,
        working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
        graded: NDArray[numpy.float32] | None = None,
        bins: int = 112,
        clip: tuple[float, float] = (0.0, 1.0),
    ) -> Outcome[Self]:
        """Computes signed-stop histograms on `[-8.0, +6.0]` around `GRAY = 0.18` with union and per-channel clipping over covered samples."""
        edges = numpy.linspace(cls.low_stop, cls.high_stop, bins + 1, dtype=numpy.float64)

        def bin_stops(samples: Samples) -> NDArray[numpy.intp]:
            stops = numpy.clip(cls.stop_of(samples.luminance[samples.finite]), cls.low_stop, cls.high_stop)
            return numpy.histogram(stops, bins=edges)[0]

        def built(ungraded_samples: Samples, graded_samples: Option[Samples]) -> Self:
            color = ungraded_samples.color[ungraded_samples.covered]
            channel_hists = numpy.stack(tuple(numpy.histogram(numpy.clip(cls.stop_of(channel.astype(numpy.float64)), cls.low_stop, cls.high_stop), bins=edges)[0] for channel in color.T))
            stats = ClippedCounts.of(color, clip[0], clip[1])
            return cls(
                edges=edges,
                ungraded=bin_stops(ungraded_samples),
                graded=graded_samples.map(bin_stops),
                channels=channel_hists,
                covered_count=stats.covered_count,
                low_union_count=stats.low_union_count,
                high_union_count=stats.high_union_count,
                low_percent=stats.low_percent,
                high_percent=stats.high_percent,
                clipped_channels=stats.channels,
            )

        primary = Samples.of(config, plane, working=working)
        secondary: Outcome[Option[Samples]] = Samples.of(config, graded, working=working).map(Some) if graded is not None else Ok(NOTHING)
        return combined(built, primary, secondary)


class Vectorscope(Frozen, frozen=True, kw_only=True, eq=False):
    """Centered Cb/Cr density, with Cr rows and Cb columns, using working-space luma weights."""

    trace: NDArray[numpy.float64]
    inverse: NDArray[numpy.float64]

    @classmethod
    def of(
        cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], cells: tuple[int, int], zoom: float = 1.0, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
    ) -> Outcome["Vectorscope"]:
        """Returns covered Cb/Cr counts with full-range YCbCr-to-RGB matrix derived from explicit `working` luminance weights."""

        def traced(samples: Samples, coefficients: NDArray[numpy.float64]) -> Vectorscope:
            weights = (float(coefficients[0]), float(coefficients[2]))
            values = rgb_to_ycbcr(samples.color[samples.covered].astype(numpy.float64), weights=weights)
            reach = 0.5 / zoom
            held = ((values[:, 1:] >= -reach) & (values[:, 1:] < reach)).all(axis=-1)
            return cls(trace=numpy.histogram2d(values[held, 2], values[held, 1], bins=(cells[1], cells[0]), range=((-reach, reach), (-reach, reach)))[0], inverse=ycbcr_to_rgb_matrix(weights=weights))

        return combined(traced, Samples.of(config, plane, working=working), luma(config, working))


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
            return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, cls, after.shape, member=f"matching nonempty RGB/RGBA shape {before.shape}"))
        if not 0.0 < quantile <= 1.0:
            return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, cls, quantile, member="quantile in (0, 1]"))
        delta = numpy.abs(after[..., :3].astype(numpy.float64) - before[..., :3].astype(numpy.float64))
        covered = (before[..., 3:] > 0.0).all(axis=-1) & (after[..., 3:] > 0.0).all(axis=-1)
        finite = covered & numpy.isfinite(delta).all(axis=-1)
        channel_peak = numpy.where(finite, delta.max(axis=-1), 0.0)
        values = channel_peak[finite]
        if values.size == 0:
            return Ok(cls(quantile=quantile, magnitude=0.0, gain=1.0, peak=0.0, hotspot=(0.5, 0.5)))
        magnitude = float(numpy.quantile(values, quantile))
        peak_val = float(values.max())
        peak_index = int(numpy.argmax(channel_peak))
        row, col = divmod(peak_index, before.shape[1])
        height, width = before.shape[:2]
        hotspot = ((col + 0.5) / width, 1.0 - (row + 0.5) / height)
        gain = min(ceiling, 0.5 / magnitude) if magnitude > 0.0 else 1.0
        return Ok(cls(quantile=quantile, magnitude=magnitude, gain=gain, peak=peak_val, hotspot=hotspot))


class TileTones(Frozen, frozen=True, kw_only=True, eq=False):
    """Per-tile luminance quantiles (10th, 50th, 90th percentile), mean luminance, and coverage share over a grid."""

    rows: int
    columns: int
    means: NDArray[numpy.float64]
    lows: NDArray[numpy.float64]
    medians: NDArray[numpy.float64]
    highs: NDArray[numpy.float64]
    coverage: NDArray[numpy.float64]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], grid: tuple[int, int] = (4, 4), *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Self]:
        """Divides `plane` into `grid` `(rows, columns)` tiles and computes working-space tonal statistics per tile."""
        tile_rows, tile_cols = grid

        def tiled(samples: Samples) -> Self:
            height, width = samples.covered.shape
            row_edges = numpy.linspace(0, height, tile_rows + 1, dtype=numpy.intp)
            col_edges = numpy.linspace(0, width, tile_cols + 1, dtype=numpy.intp)
            finite = samples.finite

            def cell_stats(r0: int, r1: int, c0: int, c1: int) -> tuple[float, float, float, float, float]:
                mask = finite[r0:r1, c0:c1]
                share = float(mask.sum()) / max(1, (r1 - r0) * (c1 - c0))
                if not mask.any():
                    return (0.0, 0.0, 0.0, 0.0, share)
                vals = samples.luminance[r0:r1, c0:c1][mask]
                q10, q50, q90 = numpy.percentile(vals, (10.0, 50.0, 90.0), method="inverted_cdf")
                return (float(vals.mean(dtype=numpy.float64)), float(q10), float(q50), float(q90), share)

            packed = numpy.array(
                [cell_stats(int(row_edges[r]), int(row_edges[r + 1]), int(col_edges[c]), int(col_edges[c + 1])) for r in range(tile_rows) for c in range(tile_cols)], dtype=numpy.float64
            ).reshape(tile_rows, tile_cols, 5)
            return cls(rows=tile_rows, columns=tile_cols, means=packed[..., 0], lows=packed[..., 1], medians=packed[..., 2], highs=packed[..., 3], coverage=packed[..., 4])

        return Samples.of(config, plane, working=working).map(tiled)


class ChromaticProfile(Frozen, frozen=True, kw_only=True, eq=False):
    """Covered hue-angle distribution, mean chroma, 95th-percentile chroma, and CIE xy chromaticity centroid in explicit working space."""

    hue_edges: NDArray[numpy.float64]
    hue_counts: NDArray[numpy.intp]
    mean_chroma: float
    peak_chroma: float
    centroid_xy: NDArray[numpy.float64]

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR, bins: int = 36) -> Outcome[Self]:
        """Measures hue histogram, chroma spread, and CIE xy centroid of covered pixels in explicit `working` space."""
        hue_edges = numpy.linspace(-math.pi, math.pi, bins + 1, dtype=numpy.float64)

        def profiled(samples: Samples, coefficients: NDArray[numpy.float64], tristimulus: NDArray[numpy.float32]) -> Self:
            covered = samples.finite
            if not covered.any():
                return cls(hue_edges=hue_edges, hue_counts=numpy.zeros(bins, dtype=numpy.intp), mean_chroma=0.0, peak_chroma=0.0, centroid_xy=numpy.full(2, numpy.nan, dtype=numpy.float64))
            weights = (float(coefficients[0]), float(coefficients[2]))
            ycbcr = rgb_to_ycbcr(samples.color[covered].astype(numpy.float64), weights=weights)
            cb, cr = ycbcr[:, 1], ycbcr[:, 2]
            chroma = numpy.hypot(cb, cr)
            angles = numpy.arctan2(cr, cb)
            counts = numpy.histogram(angles, bins=hue_edges)[0]
            xy = coordinates(tristimulus[..., :3][covered])
            valid_xy = xy[numpy.isfinite(xy).all(axis=-1)]
            centroid = valid_xy.mean(axis=0, dtype=numpy.float64) if valid_xy.size else numpy.full(2, numpy.nan, dtype=numpy.float64)
            return cls(
                hue_edges=hue_edges,
                hue_counts=counts,
                mean_chroma=float(chroma.mean(dtype=numpy.float64)),
                peak_chroma=float(numpy.percentile(chroma, 95.0, method="inverted_cdf")),
                centroid_xy=numpy.asarray(centroid, dtype=numpy.float64),
            )

        return combined(profiled, Samples.of(config, plane, working=working), luma(config, working), xyz(config, working).bind(lambda tx: converted(config, tx, plane)))


class Clipping(Frozen, frozen=True, kw_only=True, eq=False):
    """Covered pixels with a color channel at either written-code endpoint."""

    low_channels: NDArray[numpy.bool]
    high_channels: NDArray[numpy.bool]

    @classmethod
    def of(cls, codes: NDArray[numpy.uint8 | numpy.uint16]) -> Self:
        """Returns channel masks at code endpoints of array dtype."""
        color, covered = codes[..., :3], numpy.asarray((codes[..., 3:] > 0).all(axis=-1), dtype=numpy.bool)
        return cls(low_channels=(color == 0) & covered[..., None], high_channels=(color == numpy.iinfo(codes.dtype).max) & covered[..., None])


class Bands(Frozen, frozen=True, kw_only=True, eq=False):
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


class Chromaticity(Frozen, frozen=True, kw_only=True, eq=False):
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

        def built(tristimulus: NDArray[numpy.float32], working_xy: NDArray[numpy.float64], display: Option[NDArray[numpy.float64]]) -> Chromaticity:
            points = coordinates(tristimulus[..., :3][(plane[..., 3:] > 0.0).all(axis=-1)])
            return cls(trace=numpy.histogram2d(points[:, 0], points[:, 1], bins=cells, range=numpy.stack((numpy.zeros(2), extent), axis=-1))[0], working=working_xy, display=display)

        shown = view.colorspace(config).filter(lambda space: not space.isData()).map(lambda space: chromaticities(config, space.getName()).map(Some)).default_value(Ok(NOTHING))
        return combined(built, xyz(config, working).bind(lambda transform: converted(config, transform, plane)), chromaticities(config, working), shown)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bands", "ChromaticProfile", "Chromaticity", "ClippedCounts", "Clipping", "Extent", "Histogram", "Meter", "Reach", "Samples", "StopHistogram", "TileTones", "Vectorscope"]
