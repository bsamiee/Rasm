"""Image scopes and color distributions: histograms, stop histograms, vectorscopes, chromatic profiles, clipping, view bands, and CIE xy diagrams."""

import math
from typing import ClassVar, Self

from expression import NOTHING, Ok, Option, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.analysis.metering import ClippedCounts, counted, Samples
from rasm.rasters.color.colorimetry import coordinates
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, chromaticities, converted, GRAY, WorkingSpace, xyz
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import combined, Outcome
from rasm.records.structs import ArrayRecord

# --- [TYPES] ----------------------------------------------------------------------------


class Histogram(ArrayRecord, frozen=True, kw_only=True, eq=False):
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

        def built(samples: Samples) -> Histogram:
            color, bins = samples.color[samples.covered], numpy.r_[-numpy.inf, cls.edges(), numpy.inf]
            return cls(
                counts=counted(samples.luminance[samples.covered], bins),
                channels=numpy.stack([counted(channel, bins) for channel in color.T]),
                clipped=clip.map(lambda levels: ClippedCounts.of(color, levels[0], levels[1])),
            )

        return Samples.of(config, plane, working=working).map(built)

    @classmethod
    def edges(cls) -> NDArray[numpy.float64]:
        """Returns inner luminance bin boundaries."""
        return numpy.concatenate((numpy.arange(1, cls.resolution) / cls.resolution, numpy.exp2(numpy.arange(cls.resolution * cls.headroom + 1) / cls.resolution)))

    @classmethod
    def mask(cls, values: NDArray[numpy.float32] | NDArray[numpy.float64], first: int, last: int) -> NDArray[numpy.bool]:
        """Selects non-NaN values in inclusive bin interval."""
        bins = numpy.searchsorted(cls.edges(), values, side="right")
        return (bins >= first) & (bins <= last) & ~numpy.isnan(values).astype(numpy.bool, copy=False)


class StopHistogram(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Signed exposure-stop histogram on `[-8.0, +6.0]` around `GRAY = 0.18` with dual ungraded and optional graded series and union clipping statistics."""

    low_stop: ClassVar[float] = -8.0
    high_stop: ClassVar[float] = 6.0
    edges: NDArray[numpy.float64]
    ungraded: NDArray[numpy.intp]
    graded: Option[NDArray[numpy.intp]]
    channels: NDArray[numpy.intp]
    clipped: ClippedCounts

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
        stop_range: tuple[float, float] | None = None,
    ) -> Outcome["StopHistogram"]:
        """Counts luminance and channel stops, retaining outliers in the outer bins."""
        low, high = (cls.low_stop, cls.high_stop) if stop_range is None else stop_range
        edges = numpy.linspace(low, high, bins + 1, dtype=numpy.float64)

        def counts(values: NDArray[numpy.floating]) -> NDArray[numpy.intp]:
            return counted(values, edges, measured=lambda part: cls.stop_of(part.astype(numpy.float64, copy=False)).clip(low, high))

        def built(matrix: NDArray[numpy.float64]) -> StopHistogram:
            samples = Samples.in_basis(plane, matrix)
            color = samples.color[samples.covered]
            reference = Samples.in_basis(graded, matrix) if graded is not None else None
            return cls(
                edges=edges,
                ungraded=counts(samples.luminance[samples.finite]),
                graded=NOTHING if reference is None else Some(counts(reference.luminance[reference.finite])),
                channels=numpy.stack([counts(channel) for channel in color.T]),
                clipped=ClippedCounts.of(color, *clip),
            )

        return basis(config, working).map(built)


class Vectorscope(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Centered Cb/Cr density, with Cr rows and Cb columns, using working-space luma weights."""

    trace: NDArray[numpy.float64]
    inverse: NDArray[numpy.float64]

    @classmethod
    def of(
        cls, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], cells: tuple[int, int], zoom: float = 1.0, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
    ) -> Outcome["Vectorscope"]:
        """Returns covered Cb/Cr counts with full-range YCbCr-to-RGB matrix derived from explicit `working` luminance weights."""

        def traced(samples: Samples) -> Vectorscope:
            chroma, reach = samples.chroma(samples.covered), 0.5 / zoom

            def counts(rows: "slice[int, int, None]") -> NDArray[numpy.float64]:
                part = chroma[rows]
                cb, cr = part[((part >= -reach) & (part < reach)).all(axis=-1)].T
                return numpy.histogram2d(cr, cb, bins=(cells[1], cells[0]), range=((-reach, reach), (-reach, reach)))[0]

            return cls(trace=sum(by_rows(counts, *chroma.shape), numpy.zeros((cells[1], cells[0]))), inverse=numpy.asarray(colour.models.matrix_YCbCr(samples.basis[1, (0, 2)]), dtype=numpy.float64))

        return Samples.of(config, plane, working=working).map(traced)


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

        def profiled(samples: Samples) -> ChromaticProfile:
            covered = samples.finite
            if not covered.any():
                return cls(hue_edges=hue_edges, hue_counts=numpy.zeros(bins, dtype=numpy.intp), mean_chroma=0.0, peak_chroma=0.0, centroid_xy=numpy.full(2, numpy.nan, dtype=numpy.float64))
            colors, opponents = samples.color[covered], samples.chroma(covered)

            def measured(rows: "slice[int, int, None]") -> tuple[NDArray[numpy.float64], NDArray[numpy.intp], NDArray[numpy.float64]]:
                cb, cr = opponents[rows].T
                xy = coordinates(colors[rows].astype(numpy.float64) @ samples.basis.T)
                valid = xy[numpy.isfinite(xy).all(axis=-1)]
                return numpy.hypot(cb, cr), numpy.histogram(numpy.arctan2(cr, cb), bins=hue_edges)[0], numpy.append(valid.sum(axis=0), len(valid))

            chroma, counts, sums = zip(*by_rows(measured, *colors.shape), strict=True)
            total, spread = numpy.sum(sums, axis=0), numpy.concatenate(chroma)
            return cls(
                hue_edges=hue_edges,
                hue_counts=numpy.sum(counts, axis=0),
                mean_chroma=float(spread.mean()),
                peak_chroma=float(numpy.percentile(spread, 95.0, overwrite_input=True, method="inverted_cdf")),
                centroid_xy=numpy.divide(total[:2], total[2], out=numpy.full(2, numpy.nan), where=total[2] > 0.0),
            )

        return Samples.of(config, plane, working=working).map(profiled)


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
        return 100.0 * numpy.count_nonzero(clipped) / max(1, numpy.count_nonzero(self.covered))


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

        def built(tristimulus: NDArray[numpy.float32], working_xy: NDArray[numpy.float64], display: Option[NDArray[numpy.float64]]) -> Chromaticity:
            def counts(rows: "slice[int, int, None]") -> NDArray[numpy.float64]:
                return numpy.histogramdd(coordinates(tristimulus[rows][..., :3]), bins=cells, range=tuple((0.0, float(bound)) for bound in extent))[0]

            return cls(trace=sum(by_rows(counts, *tristimulus.shape), numpy.zeros(cells)), working=working_xy, display=display)

        shown = view.colorspace(config).filter(lambda space: not space.isData()).map(lambda space: chromaticities(config, space.getName()).map(Some)).default_value(Ok(NOTHING))
        covered = plane[(plane[..., 3:] > 0.0).all(axis=-1)] if plane.shape[-1] > 3 else plane.reshape(-1, plane.shape[-1])
        return combined(xyz(config, working).bind(lambda transform: converted(config, transform, covered)), chromaticities(config, working), shown).map(built)


# --- [OPERATIONS] -----------------------------------------------------------------------


def stop_contours(samples: Samples) -> NDArray[numpy.bool]:
    """Marks covered pixels whose right or lower neighbor lies in another whole stop from middle gray."""
    stops, held = numpy.floor(StopHistogram.stop_of(samples.luminance)), samples.finite
    down = numpy.pad(held[:-1] & held[1:] & (stops[1:] != stops[:-1]), ((0, 1), (0, 0)))
    across = numpy.pad(held[:, :-1] & held[:, 1:] & (stops[:, 1:] != stops[:, :-1]), ((0, 0), (0, 1)))
    return down | across


def density_trace(density: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Returns occupied bin centers in unit coordinates and normalized log-count weights."""
    indices = numpy.nonzero(density > 0.0)
    centers = (numpy.column_stack(indices) + 0.5) / numpy.asarray(density.shape)
    weights = numpy.log1p(density[indices])
    peak = weights.max(initial=0.0)
    return centers.astype(numpy.float32), (weights / (peak or 1.0)).astype(numpy.float32)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bands", "ChromaticProfile", "Chromaticity", "Clipping", "Histogram", "StopHistogram", "Vectorscope", "density_trace", "stop_contours"]
