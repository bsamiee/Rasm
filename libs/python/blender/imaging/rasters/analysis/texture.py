"""Statistics of a surface patch that tell two patches of one substance from a patch of another, where no pixel of one belongs to a pixel of the other."""

from collections.abc import Callable, Iterable, Mapping, Sequence
from itertools import accumulate, combinations, pairwise, product, starmap
import math
from typing import Final, Self

import numpy
from numpy.typing import NDArray
from scipy.ndimage import convolve1d

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.records.structs import ArrayRecord, FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_OCTAVES: Final = 6
_SHARES: Final = (numpy.arange(9) + 0.5) / 9
_VISIBLE_CONTRAST: Final = 0.01
_KERNEL: Final = numpy.array((1.0, 4.0, 6.0, 4.0, 1.0)) / 16.0
_NEAR: Final = 16
_TINY: Final = float(numpy.finfo(numpy.float64).tiny)

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float64]


class Measure(FieldEnum):
    """One difference between two patches, with the value 95 of 100 map sets stay below against a second patch of their own at 1024 texels."""

    PALETTE = "palette", 0.032
    TONE_RANGE = "tone range", 0.034
    CONTRAST = "contrast by scale", 0.067
    EDGES = "edges and grain", 0.60
    DIRECTION = "direction", 2.3
    REPETITION = "repetition", 0.082
    GLOSS_LEVEL = "gloss level", 0.021
    GLOSS_VARIATION = "gloss variation", 0.073
    GLOSS_FOLLOWS_COLOR = "gloss follows color", 0.070
    RELIEF_SCALE = "relief by scale", 0.25
    RELIEF_SHAPE = "shape of relief", 0.86
    RELIEF_FOLLOWS_COLOR = "relief follows color", 0.14

    limit: float


class Channel(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Statistics of one scalar map beside the color it lies under: quantiles, then per octave its deviation, sparsity, skewness and correlation with lightness."""

    quantiles: Plane
    contrast: Plane
    sparsity: Plane
    skewness: Plane
    correlation: Plane
    explained: float

    @classmethod
    def of(cls, plane: Plane, lab: Plane, lightness: tuple[Plane, ...], /) -> Self:
        """Measures a map against the Oklab color and the lightness octaves of its patch, `explained` the share of its variance color accounts for."""
        octaves = bands(plane)
        deviation, sparsity, skewness = numpy.transpose([_shape(band) for band in octaves])
        return cls(
            quantiles=numpy.asarray(numpy.quantile(plane, _SHARES), dtype=numpy.float64),
            contrast=deviation,
            sparsity=sparsity,
            skewness=skewness,
            correlation=numpy.array(list(starmap(_correlation, zip(lightness, octaves, strict=True)))),
            explained=_explained(lab, plane),
        )

    @property
    def independent(self) -> bool:
        """Whether the map was measured and not painted from the color, which then accounts for more than half of it."""
        return not self.explained > 0.5


class Texture(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Statistics of one patch in linear Rec.709, with its roughness and height where it has them.

    Per octave of a pyramid with kernel 1 4 6 4 1 it holds the deviation of Oklab `L`, `a` and `b`,
    the sparsity, skewness and persistence of lightness, the second and fourth moment of the
    gradient's angle, and the largest autocorrelation beyond 16 texels. `tone_range` lies between the
    2nd and 98th percentile of lightness, and `chroma_spread` is the deviation of `a` and `b` together.
    A value nothing measured is NaN.
    """

    quantiles: Plane
    contrast: Plane
    sparsity: Plane
    skewness: Plane
    persistence: Plane
    direction: NDArray[numpy.complex128]
    repetition: Plane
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
        light, green, blue = (bands(lab[..., lane]) for lane in range(3))
        deviation, sparsity, skewness = numpy.transpose([_shape(band) for band in light])
        spread = numpy.linalg.det(numpy.cov(lab[..., 1:].reshape(-1, 2).T))

        def channel(plane: NDArray[numpy.float32 | numpy.float64] | None, /) -> Channel | None:
            return None if plane is None else Channel.of(plane.astype(numpy.float64), lab, light)

        return cls(
            quantiles=numpy.quantile(lab.reshape(-1, 3), _SHARES, axis=0).T,
            contrast=numpy.array([deviation, *([_shape(band)[0] for band in lane] for lane in (green, blue))]),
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

    def value(self, measure: Measure, /) -> float:
        """Returns the one number that tells which way the patch lies from another in a measure, larger for more of it, NaN where it has no such map."""

        def told(channel: Channel | None, statistic: Callable[[Channel], float], /) -> float:
            return math.nan if channel is None else float(statistic(channel))

        match measure:
            case Measure.PALETTE:
                return self.chroma_spread
            case Measure.TONE_RANGE:
                return self.tone_range
            case Measure.CONTRAST:
                return float(self.contrast[0].mean())
            case Measure.EDGES:
                return self.sharpness
            case Measure.DIRECTION:
                return float(numpy.abs(self.direction).mean())
            case Measure.REPETITION:
                return float(self.repetition[1:4].max())
            case Measure.GLOSS_LEVEL:
                return told(self.gloss, lambda gloss: gloss.quantiles.mean())
            case Measure.GLOSS_VARIATION:
                return told(self.gloss, lambda gloss: gloss.contrast.mean())
            case Measure.RELIEF_SCALE:
                return told(self.relief, lambda relief: relief.contrast[:3].sum() / relief.contrast.sum())
            case Measure.RELIEF_SHAPE:
                return told(self.relief, lambda relief: relief.skewness.mean())
            case Measure.GLOSS_FOLLOWS_COLOR | Measure.RELIEF_FOLLOWS_COLOR:
                return told(self.gloss if measure is Measure.GLOSS_FOLLOWS_COLOR else self.relief, lambda held: numpy.abs(held.correlation).mean())

    def difference(self, reference: Self, /) -> Mapping[Measure, float]:
        """Returns each measure both patches hold, this one against a reference of the same texel size.

        Gloss and relief are left out where the reference's map was painted from its color, and a
        measure one side lacks is absent, never 0.
        """
        weight = numpy.sqrt(_visible(self.contrast[0]) * _visible(reference.contrast[0]))
        found = {
            Measure.PALETTE: float(numpy.sqrt(numpy.sum((self.quantiles - reference.quantiles) ** 2) / _SHARES.size)),
            Measure.TONE_RANGE: float(abs(numpy.ptp(self.quantiles[0]) - numpy.ptp(reference.quantiles[0]))),
            Measure.CONTRAST: float(numpy.mean(_octaves_apart(self.contrast, reference.contrast, _VISIBLE_CONTRAST))),
            Measure.EDGES: _weighted(
                numpy.array([20.0 * numpy.abs(self.sparsity - reference.sparsity), 2.0 * numpy.abs(self.skewness - reference.skewness), 10.0 * numpy.abs(self.persistence - reference.persistence)]),
                numpy.broadcast_to(weight, (3, _OCTAVES)),
            ),
            Measure.DIRECTION: _weighted(10.0 * numpy.abs(self.direction - reference.direction).sum(1), weight),
            Measure.REPETITION: _weighted(numpy.abs(self.repetition - reference.repetition)[1:4], numpy.ones(3)),
            **_gloss(self.gloss, reference.gloss, weight),
            **_relief(self.relief, reference.relief, weight),
        }
        return {measure: value for measure, value in found.items() if math.isfinite(value)}


# --- [OPERATIONS] -----------------------------------------------------------------------


def relative_differences(made: Sequence[Texture], reference: Sequence[Texture], /) -> Mapping[Measure, float]:
    """Returns how far patches of one surface lie from patches of a reference of the same texel size, each measure over what tells the reference's own patches apart, at least its general limit."""

    def each(pairs: Iterable[tuple[Texture, Texture]], /) -> Mapping[Measure, tuple[float, ...]]:
        found = tuple(one.difference(other) for one, other in pairs)
        return {measure: tuple(held[measure] for held in found if measure in held) for measure in Measure if any(measure in held for held in found)}

    own = each(combinations(reference, 2))
    return {measure: float(numpy.median(apart)) / max((measure.limit, *own.get(measure, ()))) for measure, apart in each(product(made, reference)).items()}


def bands(plane: Plane, /) -> tuple[Plane, ...]:
    """Splits a plane into octaves, each what one smoothing with kernel 1 4 6 4 1 removes, the next from every second texel of what it leaves."""
    lows = accumulate(range(_OCTAVES - 1), lambda held, _: _smoothed(held)[::2, ::2], initial=plane)
    return tuple(level - _smoothed(level) for level in lows)


def relief(height: NDArray[numpy.float32 | numpy.float64], normal: NDArray[numpy.float32 | numpy.float64], across: float, /) -> tuple[float, float]:
    """Finds what a height map from 0 to 1 stands for beside the normal map, y up, of the same square of `across` meters.

    Returns:
        Meters of its full range that fit the slopes of the normal map best, and the correlation of both slopes, near 0 where the heights were made up.
    """
    side = min(*height.shape[:2], *normal.shape[:2])
    level, facing = numpy.asarray(height[:side, :side], numpy.float64), 2.0 * numpy.asarray(normal[:side, :side, :2], numpy.float64) - 1.0
    down, along = numpy.gradient(level, across / side)
    slopes, stated = numpy.stack((along, -down), -1), -facing / numpy.sqrt(numpy.maximum(1.0 - (facing**2).sum(-1, keepdims=True), 0.04))
    shared, energy = float((slopes * stated).sum()), float((slopes**2).sum())
    return shared / max(energy, _TINY), shared / max(math.sqrt(energy * float((stated**2).sum())), _TINY)


def height_slope(height: NDArray[numpy.float32], covered: NDArray[numpy.bool_], pitch: float, /, *, periodic: tuple[bool, bool] = (False, False)) -> NDArray[numpy.float32]:
    """Finds how far a height in meters rises for each meter to the right and down, from the covered texels beside each one.

    Args:
        height: Rows and columns of heights, the top row first.
        covered: Texels that hold one.
        pitch: Meters between two texels.
        periodic: Whether the rows, and the columns, go on at the opposite side.

    Returns:
        Both slopes of each texel, 0 along a way where no neighbor is covered.
    """

    def risen(axis: int, /) -> NDArray[numpy.float32]:
        size = height.shape[axis]
        places = numpy.arange(size)

        def beside(step: int, /) -> tuple[NDArray[numpy.float32], NDArray[numpy.bool_]]:
            inside = numpy.expand_dims((places + step == (places + step) % size) | periodic[axis], 1 - axis)
            return step * (numpy.take(height, places + step, axis=axis, mode="wrap") - height), numpy.take(covered, places + step, axis=axis, mode="wrap") & inside

        (ahead, reached), (behind, left) = beside(1), beside(-1)
        return (ahead * reached + behind * left) / (pitch * numpy.maximum(1.0, reached.astype(numpy.float32) + left))

    return numpy.stack((risen(1), risen(0)), axis=-1, dtype=numpy.float32)


def _gloss(made: Channel | None, reference: Channel | None, weight: Plane, /) -> Mapping[Measure, float]:
    match made, reference:
        case Channel(), Channel(independent=True):
            return {
                Measure.GLOSS_LEVEL: float(numpy.sqrt(numpy.mean((made.quantiles - reference.quantiles) ** 2))),
                Measure.GLOSS_VARIATION: float(numpy.mean(_octaves_apart(made.contrast, reference.contrast, 0.02))),
                Measure.GLOSS_FOLLOWS_COLOR: _weighted(numpy.abs(made.correlation - reference.correlation), weight),
            }
        case _:
            return {}


def _relief(made: Channel | None, reference: Channel | None, weight: Plane, /) -> Mapping[Measure, float]:
    match made, reference:
        case Channel(), Channel(independent=True) if numpy.isfinite(ratio := numpy.log2(made.contrast / reference.contrast)).all():
            return {
                Measure.RELIEF_SCALE: float(numpy.mean(numpy.abs(ratio - numpy.median(ratio)))),
                Measure.RELIEF_SHAPE: float(numpy.mean([20.0 * numpy.abs(made.sparsity - reference.sparsity), 2.0 * numpy.abs(made.skewness - reference.skewness)])),
                Measure.RELIEF_FOLLOWS_COLOR: _weighted(numpy.abs(made.correlation - reference.correlation), weight),
            }
        case _:
            return {}


def _smoothed(plane: Plane, /) -> Plane:
    return convolve1d(convolve1d(plane, _KERNEL, axis=0, mode="mirror"), _KERNEL, axis=1, mode="mirror")


def _shape(band: Plane, /) -> tuple[float, float, float]:
    """Deviation of a band, its mean magnitude over that deviation, and the bounded third moment that tells pits from bumps."""
    deviation = float(numpy.sqrt(numpy.mean(band * band))) + _TINY
    return deviation, float(numpy.mean(numpy.abs(band))) / deviation, math.tanh(float(numpy.mean((band / deviation) ** 3)))


def _correlation(first: Plane, second: Plane, /) -> float:
    one, two = first - first.mean(), second - second.mean()
    scale = math.sqrt(float(numpy.sum(one * one)) * float(numpy.sum(two * two)))
    return float(numpy.sum(one * two)) / scale if scale > 0.0 else 0.0


def _persistence(fine: Plane, coarse: Plane, /) -> float:
    """How far the strong places of an octave stay strong in the next, which parts crisp structure from tinted noise."""
    rows, columns = (side // 2 for side in fine.shape)
    pooled = numpy.abs(fine[: 2 * rows, : 2 * columns]).reshape(rows, 2, columns, 2).mean((1, 3))
    return _correlation(pooled, numpy.abs(coarse[:rows, :columns]))


def _moments(band: Plane, /) -> tuple[complex, complex]:
    """Second and fourth moment of the gradient's angle, each of length 0 for no direction and 1 for one."""
    rate = (band[:-1, 1:] - band[:-1, :-1] + band[1:, 1:] - band[1:, :-1]) + 1j * (band[1:, :-1] - band[:-1, :-1] + band[1:, 1:] - band[:-1, 1:])
    power = numpy.abs(rate) ** 2
    energy = float(power.sum())
    twice = rate * rate
    return (complex(twice.sum()) / energy, complex((twice * twice / numpy.where(power > 0.0, power, 1.0)).sum()) / energy) if energy > 0.0 else (0j, 0j)


def _repetition(band: Plane, /) -> float:
    """Largest autocorrelation beyond 16 texels over that at 0, NaN for a band too small to hold a repeat."""
    side = min(band.shape)
    square = band[:side, :side]
    repeats = numpy.fft.irfft2(numpy.abs(numpy.fft.rfft2(square)) ** 2, s=square.shape)
    lag = numpy.minimum(numpy.arange(side), side - numpy.arange(side))
    apart = (lag > _NEAR)[:, None] | (lag > _NEAR)[None, :]
    return float(repeats[apart].max() / max(float(repeats[0, 0]), _TINY)) if side >= 4 * _NEAR else math.nan


def _sharpness(lightness: Plane, /) -> float:
    """Amplitude between a quarter and a half cycle a texel over that of the octave below, near 0.8 for scans and below 0.35 for blur."""
    side = min(lightness.shape)
    square = lightness[:side, :side]
    window = numpy.hanning(side)[:, None] * numpy.hanning(side)[None, :]
    power = numpy.abs(numpy.fft.rfft2((square - square.mean()) * window)) ** 2
    radius = numpy.hypot(numpy.fft.fftfreq(side)[:, None], numpy.fft.rfftfreq(side)[None, :])
    high, low = (float(numpy.sqrt(power[(radius >= least) & (radius < 2.0 * least)].sum())) for least in (0.25, 0.125))
    return high / low if low > 0.0 else math.nan


def _explained(lab: Plane, plane: Plane, /) -> float:
    """Share of a map's variance its color explains over 256 bins of equal count, NaN for a map that does not vary."""
    steps = (16, 4, 4)
    level = [numpy.searchsorted(numpy.quantile(lab[..., lane], numpy.arange(1, count) / count), lab[..., lane].ravel(), side="right") for lane, count in enumerate(steps)]
    bins = (level[0] * steps[1] + level[1]) * steps[2] + level[2]
    apart = plane.ravel() - plane.mean()
    counts = numpy.bincount(bins, minlength=math.prod(steps))
    sums = numpy.bincount(bins, weights=apart, minlength=math.prod(steps))
    variance = float(numpy.mean(apart * apart))
    return float(numpy.sum(sums[counts > 0] ** 2 / counts[counts > 0])) / apart.size / variance if variance > 0.0 else math.nan


def _visible(deviation: Plane, /) -> Plane:
    return deviation / (deviation + _VISIBLE_CONTRAST)


def _octaves_apart(made: Plane, reference: Plane, floor: float, /) -> Plane:
    """Doublings between two contrasts, both raised by a floor no eye sees below."""
    return numpy.asarray(numpy.abs(numpy.log2((made + floor) / (reference + floor))), dtype=numpy.float64)


def _weighted(terms: Plane, weights: Plane, /) -> float:
    """Mean of the terms both sides measured by their weights, NaN where none was."""
    held = numpy.isfinite(terms) & (weights > 0.0)
    return float(numpy.sum(terms[held] * weights[held]) / numpy.sum(weights[held])) if held.any() else math.nan


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Channel", "Measure", "Texture", "bands", "height_slope", "relative_differences", "relief"]
