"""Statistics of a surface patch that tell two patches of one substance from a patch of another, where no pixel of one belongs to a pixel of the other."""

from collections.abc import Callable, Iterable, Mapping, Sequence
from functools import cache
from itertools import combinations, pairwise, product, starmap
import math
from typing import Final, Self

import numpy
from numpy.typing import NDArray
from scipy.ndimage import convolve1d

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.frames import slope
from rasm.records.iterables import grouped
from rasm.records.structs import ArrayRecord, FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_SHARES: Final = (numpy.arange(9) + 0.5) / 9
_VISIBLE_CONTRAST: Final = 0.01
_KERNEL: Final = numpy.array((1.0, 4.0, 6.0, 4.0, 1.0)) / 16.0
_NEAR: Final = 16
_TINY: Final = float(numpy.finfo(numpy.float64).tiny)

# --- [TYPES] ----------------------------------------------------------------------------


class Channel(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Statistics of one scalar map beside the color it lies under: quantiles, then per octave its deviation, sparsity, skewness and correlation with lightness."""

    quantiles: NDArray[numpy.float64]
    contrast: NDArray[numpy.float64]
    sparsity: NDArray[numpy.float64]
    skewness: NDArray[numpy.float64]
    correlation: NDArray[numpy.float64]
    explained: float

    @property
    def independent(self) -> bool:
        """Whether the map was measured and not painted from the color, which then accounts for more than half of it."""
        return not self.explained > 0.5


def _statistic(channel: Callable[["Texture"], Channel | None], read: Callable[[Channel], numpy.float64], /) -> Callable[["Texture"], float]:
    return lambda patch: math.nan if (held := channel(patch)) is None else float(read(held))


class Measure(FieldEnum):
    """One difference between two patches, with the limit 95 of 100 map sets stay below against a second patch of their own at 1024 texels.

    The statistic tells which way a patch lies from another, larger for more of it, NaN where it has no such map.
    """

    PALETTE = "palette", 0.032, lambda patch: patch.chroma_spread
    TONE_RANGE = "tone range", 0.034, lambda patch: patch.tone_range
    CONTRAST = "contrast by scale", 0.067, lambda patch: float(patch.contrast[0].mean())
    EDGES = "edges and grain", 0.60, lambda patch: patch.sharpness
    DIRECTION = "direction", 2.3, lambda patch: float(numpy.abs(patch.direction).mean())
    REPETITION = "repetition", 0.082, lambda patch: float(patch.repetition[1:4].max())
    GLOSS_LEVEL = "gloss level", 0.021, _statistic(lambda patch: patch.gloss, lambda gloss: gloss.quantiles.mean())
    GLOSS_VARIATION = "gloss variation", 0.073, _statistic(lambda patch: patch.gloss, lambda gloss: gloss.contrast.mean())
    GLOSS_FOLLOWS_COLOR = "gloss follows color", 0.070, _statistic(lambda patch: patch.gloss, lambda gloss: numpy.abs(gloss.correlation).mean())
    RELIEF_SCALE = "relief by scale", 0.25, _statistic(lambda patch: patch.relief, lambda relief: relief.contrast[:3].sum() / relief.contrast.sum())
    RELIEF_SHAPE = "shape of relief", 0.86, _statistic(lambda patch: patch.relief, lambda relief: relief.skewness.mean())
    RELIEF_FOLLOWS_COLOR = "relief follows color", 0.14, _statistic(lambda patch: patch.relief, lambda relief: numpy.abs(relief.correlation).mean())

    limit: float
    statistic: Callable[["Texture"], float]


class Texture(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Statistics of one patch in linear Rec.709, with its roughness and height where it has them.

    Per octave of a pyramid with kernel 1 4 6 4 1 it holds the deviation of Oklab `L`, `a` and `b`,
    the sparsity, skewness and persistence of lightness, the second and fourth moment of the
    gradient's angle, and the largest autocorrelation beyond 16 texels. `tone_range` lies between the
    2nd and 98th percentile of lightness, and `chroma_spread` is the deviation of `a` and `b` together.
    A value nothing measured is NaN.
    """

    quantiles: NDArray[numpy.float64]
    contrast: NDArray[numpy.float64]
    sparsity: NDArray[numpy.float64]
    skewness: NDArray[numpy.float64]
    persistence: NDArray[numpy.float64]
    direction: NDArray[numpy.complex128]
    repetition: NDArray[numpy.float64]
    sharpness: float
    tone_range: float
    chroma_spread: float
    gloss: Channel | None = None
    relief: Channel | None = None

    @classmethod
    def of(
        cls, color: NDArray[numpy.float32 | numpy.float64], /, *, roughness: NDArray[numpy.float32 | numpy.float64] | None = None, height: NDArray[numpy.float32 | numpy.float64] | None = None
    ) -> Self:
        """Measures a square patch of at least 64 texels a side, its maps of the patch's shape."""
        lab = xyz_to_oklab(numpy.asarray(color, numpy.float64)[..., :3] @ BT709_RGB_TO_XYZ.T)
        light = bands(lab[..., 0])
        deviation, sparsity, skewness = numpy.transpose([_shape(band) for band in light])
        spread = numpy.linalg.det(numpy.cov(lab[..., 1:].reshape(-1, 2).T))

        @cache
        def colors() -> tuple[NDArray[numpy.intp], NDArray[numpy.intp]]:
            steps = (16, 4, 4)
            level = [numpy.searchsorted(numpy.quantile(lane, numpy.arange(1, count) / count), lane.ravel(), side="right") for lane, count in zip(numpy.moveaxis(lab, -1, 0), steps, strict=True)]
            bins = numpy.ravel_multi_index(level, steps)
            return bins, numpy.bincount(bins)

        def channel(plane: NDArray[numpy.float32 | numpy.float64] | None, /) -> Channel | None:
            if plane is None:
                return None
            values = numpy.asarray(plane, numpy.float64)
            octaves = bands(values)
            contrast, sparse, skew = numpy.transpose([_shape(band) for band in octaves])
            return Channel(
                quantiles=numpy.asarray(numpy.quantile(values, _SHARES), dtype=numpy.float64),
                contrast=contrast,
                sparsity=sparse,
                skewness=skew,
                correlation=numpy.array(list(starmap(_correlation, zip(light, octaves, strict=True)))),
                explained=_explained(values, *colors()),
            )

        return cls(
            quantiles=numpy.quantile(lab.reshape(-1, 3), _SHARES, axis=0).T,
            contrast=numpy.array([deviation, *([_deviation(band) for band in bands(lane)] for lane in numpy.moveaxis(lab[..., 1:], -1, 0))]),
            sparsity=sparsity,
            skewness=skewness,
            persistence=numpy.array([*starmap(_persistence, pairwise(light)), math.nan]),
            direction=numpy.array([_moments(band) for band in light]),
            repetition=numpy.array([_repetition(band) for band in light]),
            sharpness=_sharpness(lab[..., 0]),
            tone_range=float(numpy.subtract(*numpy.percentile(lab[..., 0], (98.0, 2.0)))),
            chroma_spread=float(max(spread, 0.0) ** 0.25),
            gloss=channel(roughness),
            relief=channel(height),
        )

    def difference(self, reference: Self, /) -> Mapping[Measure, float]:
        """Returns each measure both patches hold, this one against a reference of the same texel size.

        Gloss and relief are left out where the reference's map was painted from its color, and a
        measure one side lacks is absent, never 0.
        """
        one, two = self.contrast[0], reference.contrast[0]
        weight = numpy.sqrt((one / (one + _VISIBLE_CONTRAST)) * (two / (two + _VISIBLE_CONTRAST)))
        found = {
            Measure.PALETTE: float(numpy.sqrt(numpy.sum((self.quantiles - reference.quantiles) ** 2) / _SHARES.size)),
            Measure.TONE_RANGE: float(abs(numpy.ptp(self.quantiles[0]) - numpy.ptp(reference.quantiles[0]))),
            Measure.CONTRAST: float(numpy.mean(_octaves_apart(self.contrast, reference.contrast, _VISIBLE_CONTRAST))),
            Measure.EDGES: _weighted(
                numpy.array([20.0 * numpy.abs(self.sparsity - reference.sparsity), 2.0 * numpy.abs(self.skewness - reference.skewness), 10.0 * numpy.abs(self.persistence - reference.persistence)]),
                numpy.broadcast_to(weight, self.contrast.shape),
            ),
            Measure.DIRECTION: _weighted(10.0 * numpy.abs(self.direction - reference.direction).sum(1), weight),
            Measure.REPETITION: _weighted(numpy.abs(self.repetition - reference.repetition)[1:4], numpy.ones(3)),
        }
        gloss, base = self.gloss, reference.gloss
        if gloss is not None and base is not None and base.independent:
            found[Measure.GLOSS_LEVEL] = float(numpy.sqrt(numpy.mean((gloss.quantiles - base.quantiles) ** 2)))
            found[Measure.GLOSS_VARIATION] = float(numpy.mean(_octaves_apart(gloss.contrast, base.contrast, 0.02)))
            found[Measure.GLOSS_FOLLOWS_COLOR] = _weighted(numpy.abs(gloss.correlation - base.correlation), weight)
        height, base = self.relief, reference.relief
        if height is not None and base is not None and base.independent and numpy.isfinite(ratio := numpy.log2(height.contrast / base.contrast)).all():
            found[Measure.RELIEF_SCALE] = float(numpy.mean(numpy.abs(ratio - numpy.median(ratio))))
            found[Measure.RELIEF_SHAPE] = float(numpy.mean([20.0 * numpy.abs(height.sparsity - base.sparsity), 2.0 * numpy.abs(height.skewness - base.skewness)]))
            found[Measure.RELIEF_FOLLOWS_COLOR] = _weighted(numpy.abs(height.correlation - base.correlation), weight)
        return {measure: value for measure, value in found.items() if math.isfinite(value)}


# --- [OPERATIONS] -----------------------------------------------------------------------


def relative_differences(made: Sequence[Texture], reference: Sequence[Texture], /) -> Mapping[Measure, float]:
    """Compares patches of one surface with patches of a reference of the same texel size.

    Returns:
        How far they lie apart in each measure, over what tells the reference's own patches apart and at least its general limit, and below zero where the patches hold less of it than the reference.
    """

    def each(pairs: Iterable[tuple[Texture, Texture]], /) -> Mapping[Measure, tuple[float, ...]]:
        return grouped(entry for one, other in pairs for entry in one.difference(other).items())

    def more(measure: Measure, /) -> float:
        first, second = (numpy.median(list(map(measure.statistic, patches))) for patches in (made, reference))
        return float(first - second)

    own, compared = each(combinations(reference, 2)), each(product(made, reference))
    return {measure: math.copysign(float(numpy.median(apart)) / max((measure.limit, *own.get(measure, ()))), more(measure)) for measure in Measure if (apart := compared.get(measure)) is not None}


def bands(plane: NDArray[numpy.float64], /, *, octaves: int = 6) -> tuple[NDArray[numpy.float64], ...]:
    """Splits a plane into octaves by subtracting a binomial low pass, then decimating that same low pass."""
    if octaves <= 0:
        return ()
    low = convolve1d(convolve1d(plane, _KERNEL, axis=0, mode="mirror"), _KERNEL, axis=1, mode="mirror")
    return plane - low, *bands(low[::2, ::2], octaves=octaves - 1)


def relief(height: NDArray[numpy.float32 | numpy.float64], normal: NDArray[numpy.float32 | numpy.float64], across: float, /) -> tuple[float, float]:
    """Finds what a height map from 0 to 1 stands for beside the normal map, y up, of the same square of `across` meters.

    Returns:
        Meters of its full range that fit the slopes of the normal map best, and the correlation of both slopes, near 0 where the heights were made up.
    """
    side = min(*height.shape[:2], *normal.shape[:2])
    level, facing = numpy.asarray(height[:side, :side], numpy.float64), 2.0 * numpy.asarray(normal[:side, :side, :2], numpy.float64) - 1.0
    slopes, stated = slope(level, (across / side, across / side)) * (1.0, -1.0), -facing / numpy.sqrt(numpy.maximum(1.0 - (facing**2).sum(-1, keepdims=True), 0.04))
    shared, energy = float((slopes * stated).sum()), float((slopes**2).sum())
    return shared / max(energy, _TINY), shared / max(math.sqrt(energy * float((stated**2).sum())), _TINY)


def _deviation(band: NDArray[numpy.float64], /) -> float:
    return float(numpy.sqrt(numpy.mean(band * band))) + _TINY


def _shape(band: NDArray[numpy.float64], /) -> tuple[float, float, float]:
    """Deviation of a band, its mean magnitude over that deviation, and the bounded third moment that tells pits from bumps."""
    deviation = _deviation(band)
    return deviation, float(numpy.mean(numpy.abs(band))) / deviation, math.tanh(float(numpy.mean((band / deviation) ** 3)))


def _correlation(first: NDArray[numpy.float64], second: NDArray[numpy.float64], /) -> float:
    one, two = first - first.mean(), second - second.mean()
    scale = math.sqrt(float(numpy.sum(one * one)) * float(numpy.sum(two * two)))
    return float(numpy.sum(one * two)) / scale if scale > 0.0 else 0.0


def _persistence(fine: NDArray[numpy.float64], coarse: NDArray[numpy.float64], /) -> float:
    """How far the strong places of an octave stay strong in the next, which parts crisp structure from tinted noise."""
    rows, columns = (side // 2 for side in fine.shape)
    pooled = numpy.abs(fine[: 2 * rows, : 2 * columns]).reshape(rows, 2, columns, 2).mean((1, 3))
    return _correlation(pooled, numpy.abs(coarse[:rows, :columns]))


def _moments(band: NDArray[numpy.float64], /) -> tuple[complex, complex]:
    """Second and fourth moment of the gradient's angle, each of length 0 for no direction and 1 for one."""
    rate = (band[:-1, 1:] - band[:-1, :-1] + band[1:, 1:] - band[1:, :-1]) + 1j * (band[1:, :-1] - band[:-1, :-1] + band[1:, 1:] - band[:-1, 1:])
    power = numpy.abs(rate) ** 2
    energy = float(power.sum())
    twice = rate * rate
    return (complex(twice.sum()) / energy, complex((twice * twice / numpy.where(power > 0.0, power, 1.0)).sum()) / energy) if energy > 0.0 else (0j, 0j)


def _repetition(band: NDArray[numpy.float64], /) -> float:
    """Largest autocorrelation beyond 16 texels over that at 0, NaN for a band too small to hold a repeat."""
    side = min(band.shape)
    if side < 4 * _NEAR:
        return math.nan
    square = band[:side, :side]
    repeats = numpy.fft.irfft2(numpy.abs(numpy.fft.rfft2(square)) ** 2, s=square.shape)
    lag = numpy.minimum(numpy.arange(side), side - numpy.arange(side))
    apart = (lag > _NEAR)[:, None] | (lag > _NEAR)[None, :]
    return float(repeats[apart].max() / max(float(repeats[0, 0]), _TINY))


def _sharpness(lightness: NDArray[numpy.float64], /) -> float:
    """Amplitude between a quarter and a half cycle a texel over that of the octave below, near 0.8 for scans and below 0.35 for blur."""
    side = min(lightness.shape)
    square = lightness[:side, :side]
    taper = numpy.hanning(side)
    window = numpy.outer(taper, taper)
    power = numpy.abs(numpy.fft.rfft2((square - square.mean()) * window)) ** 2
    radius = numpy.hypot(numpy.fft.fftfreq(side)[:, None], numpy.fft.rfftfreq(side)[None, :])
    high, low = (float(numpy.sqrt(power[(radius >= least) & (radius < 2.0 * least)].sum())) for least in (0.25, 0.125))
    return high / low if low > 0.0 else math.nan


def _explained(plane: NDArray[numpy.float64], bins: NDArray[numpy.intp], counts: NDArray[numpy.intp], /) -> float:
    """Share of a map's variance its color explains over 256 bins of equal count, NaN for a map that does not vary."""
    apart = plane.ravel() - plane.mean()
    sums = numpy.bincount(bins, weights=apart)
    variance = float(numpy.mean(apart * apart))
    return float(numpy.sum(sums[counts > 0] ** 2 / counts[counts > 0])) / apart.size / variance if variance > 0.0 else math.nan


def _octaves_apart(made: NDArray[numpy.float64], reference: NDArray[numpy.float64], floor: float, /) -> NDArray[numpy.float64]:
    """Doublings between two contrasts, both raised by a floor no eye sees below."""
    return numpy.asarray(numpy.abs(numpy.log2((made + floor) / (reference + floor))), dtype=numpy.float64)


def _weighted(terms: NDArray[numpy.float64], weights: NDArray[numpy.float64], /) -> float:
    """Mean of the terms both sides measured by their weights, NaN where none was."""
    held = numpy.isfinite(terms) & (weights > 0.0)
    return float(numpy.sum(terms[held] * weights[held]) / numpy.sum(weights[held])) if held.any() else math.nan


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Measure", "Texture", "bands", "relative_differences", "relief"]
