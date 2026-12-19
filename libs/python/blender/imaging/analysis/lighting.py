"""Subject lighting, spatial cues, and distinct linear-light palettes in explicit working space."""

from enum import auto, Enum
import functools
import math
from typing import ClassVar

from expression import NOTHING, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.cluster.vq import kmeans, vq
from scipy.spatial.distance import cdist

from rasm.records.faults import Outcome, paired
from rasm.records.fields import AtLeastOne, Count, NonNegative, Positive, Unit

from ..color.colorimetry import srgb_eotf, WhitePoint, xyz_to_oklab
from ..color.processors import basis, WorkingSpace
from ..files.buffers import fitted, Frozen
from ..geometry.frames import Region
from ..geometry.units import Percent
from .metering import Samples

# --- [TYPES] ----------------------------------------------------------------------------


class LightingMood(Enum):
    """Lighting class from mean luminance, contrast, and split."""

    HIGH_KEY = auto()
    NEUTRAL = auto()
    LOW_KEY = auto()


# --- [MODELS] ---------------------------------------------------------------------------


class PaletteEntry(Frozen, frozen=True, kw_only=True, eq=False):
    """Cluster mean color of shape `(3,)`, bottom-left position, and subject share."""

    color: NDArray[numpy.float64]
    position: tuple[float, float]
    share: float

    @property
    def chroma(self) -> float:
        """Channel spread over peak channel, zero for nonpositive peak."""
        peak = float(self.color.max())
        return (peak - float(self.color.min())) / peak if peak > 0.0 else 0.0


class LightingReading(Frozen, frozen=True, kw_only=True, eq=False):
    """Reference light colors of shape `(3,)`, contrast, spatial cues, and palette."""

    key: NDArray[numpy.float64]
    fill: NDArray[numpy.float64]
    ambient: NDArray[numpy.float64]
    rim: Option[NDArray[numpy.float64]]
    contrast: float
    dynamic_range: float
    metered_exposure: float
    mean_luminance: float
    direction: tuple[float, float]
    split: float
    backlight: Option[float]
    backlit: bool
    hardness: float
    key_white: Option[WhitePoint]
    palette: tuple[PaletteEntry, ...]


class Lighting(msgspec.Struct, frozen=True, kw_only=True):
    """Lighting estimator settings over sorted-luminance bands, spatial cues, palette clusters, backlight ratios, and mood thresholds."""

    key_band: ClassVar[tuple[float, float]] = (0.85, 1.0)
    fill_band: ClassVar[tuple[float, float]] = (0.35, 0.60)
    ambient_band: ClassVar[tuple[float, float]] = (0.0, 0.15)
    shadow_band: ClassVar[tuple[float, float]] = (0.0, 0.22)
    highlight_band: ClassVar[tuple[float, float]] = (0.78, 1.0)
    weighted_band: ClassVar[tuple[float, float]] = (0.55, 1.0)
    range_percentiles: ClassVar[tuple[float, float]] = (5.0, 95.0)
    variation_percentiles: ClassVar[tuple[float, float]] = (10.0, 90.0)
    shadow_gain: ClassVar[float] = 1.25
    cue_weights: ClassVar[tuple[float, float, float, float]] = (0.42, 0.28, 0.18, 0.12)
    grid: Count = 256
    palette_size: Count = 3
    separation: NonNegative = 0.08
    split_range: Positive = math.log2(6.0)
    rim_percentile: Percent = 85.0
    gel_chroma: Unit = 0.18
    subject: Region = Region(left=0.12, bottom=0.12, right=0.88, top=0.88)
    center: Region = Region(left=0.25, bottom=0.25, right=0.75, top=0.75)
    core: Region = Region(left=0.18, bottom=0.18, right=0.82, top=0.82)
    border_ratio: AtLeastOne = 1.35
    center_ratio: AtLeastOne = 1.08
    ring_ratio: AtLeastOne = 1.25
    subject_ratio: AtLeastOne = 1.05
    high_key_luminance: NonNegative = float(srgb_eotf(0.45))
    low_key_luminance: NonNegative = float(srgb_eotf(0.22))
    high_key_contrast: NonNegative = 2.0
    low_key_contrast: NonNegative = 3.0
    low_key_split: Unit = 0.42

    def gels(self, reading: LightingReading) -> Option[tuple[PaletteEntry, PaletteEntry]]:
        """Two largest palette entries of `reading` as key and accent when both are chromatic."""
        match tuple(entry for entry in reading.palette[:2] if entry.chroma >= self.gel_chroma):
            case (first, second):
                return Some((first, second) if numpy.dot(numpy.subtract(first.position, second.position), reading.direction) >= 0.0 else (second, first))
            case _:
                return NOTHING

    def mood(self, reading: LightingReading) -> LightingMood:
        """Mood of `reading` from frame luminance, key-to-fill contrast in stops, and split."""
        return (
            LightingMood.HIGH_KEY
            if reading.mean_luminance > self.high_key_luminance and reading.contrast < self.high_key_contrast
            else LightingMood.LOW_KEY
            if reading.mean_luminance < self.low_key_luminance or reading.contrast > self.low_key_contrast or reading.split > self.low_key_split
            else LightingMood.NEUTRAL
        )

    def read(self, config: PyOpenColorIO.Config, plane: NDArray[numpy.float32], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Option[LightingReading]]:
        """Reads lighting of plane fitted within `grid` pixels in explicit `working` space, or absence without covered samples inside `subject`."""

        def measured(pair: tuple[Samples, NDArray[numpy.float64]]) -> Option[LightingReading]:
            samples, matrix = pair
            covered = samples.finite
            height, width = covered.shape
            subject, central, core = (covered & region.mask(height, width) for region in (self.subject, self.center, self.core))
            match bool(subject.any()):
                case False:
                    return NOTHING
                case True:
                    pass
            levels = numpy.where(covered, numpy.maximum(samples.luminance, Samples.floor), numpy.nan)
            found = levels[subject]
            colors, raw = samples.color[subject].astype(numpy.float64), samples.luminance[subject]
            rows, columns = numpy.nonzero(subject)
            points = numpy.column_stack(((columns + 0.5) / width, 1.0 - (rows + 0.5) / height))
            coordinates = 2.0 * points - 1.0
            ordered = numpy.argsort(found, stable=True)

            def ranks(share: tuple[float, float]) -> tuple[int, int]:
                start = math.floor(found.size * share[0])
                return start, max(math.ceil(found.size * share[1]), start + 1)

            def band(share: tuple[float, float]) -> NDArray[numpy.intp]:
                start, stop = ranks(share)
                return ordered[start:stop]

            asymmetry = tuple(
                float(((positive_mean := positive.mean()) - (negative_mean := negative.mean())) / (positive_mean + negative_mean)) if positive.size and negative.size else 0.0
                for positive, negative in ((found[coordinates[:, axis] > 0.0], found[coordinates[:, axis] < 0.0]) for axis in (0, 1))
            )
            weighted = band(self.weighted_band)
            weights = found[weighted] - found[weighted[0]]
            centroid = numpy.average(coordinates[weighted], axis=0, weights=weights) if weights.sum() > 0.0 else numpy.zeros(2, dtype=numpy.float64)
            gradients = numpy.stack((numpy.gradient(levels, axis=1) if width > 1 else numpy.zeros_like(levels), -numpy.gradient(levels, axis=0) if height > 1 else numpy.zeros_like(levels)), axis=-1)
            slopes = gradients[subject & numpy.isfinite(gradients).all(axis=-1)]
            magnitudes = numpy.linalg.norm(slopes, axis=-1)
            energy = numpy.square(magnitudes).sum(dtype=numpy.float64)
            gradient = (slopes * magnitudes[:, None]).sum(axis=0, dtype=numpy.float64) / energy if energy > 0.0 else numpy.zeros(2, dtype=numpy.float64)
            ranked = found[ordered]
            cuts = numpy.r_[0, numpy.flatnonzero(ranked[1:] != ranked[:-1]) + 1, found.size]
            starts, stops = cuts[:-1], cuts[1:]
            group_means = numpy.add.reduceat(coordinates[ordered], starts, axis=0) / (stops - starts)[:, None]

            def spatial_mean(share: tuple[float, float]) -> NDArray[numpy.float64]:
                start, stop = ranks(share)
                overlap = numpy.maximum(numpy.minimum(stops, stop) - numpy.maximum(starts, start), 0)
                return numpy.asarray(numpy.average(group_means, axis=0, weights=overlap), dtype=numpy.float64)

            shadow_to_highlight = self.shadow_gain * (spatial_mean(self.highlight_band) - spatial_mean(self.shadow_band))
            stacked = numpy.stack((asymmetry, shadow_to_highlight, centroid, gradient), dtype=numpy.float64)
            mixed = stacked / numpy.maximum(1.0, numpy.linalg.norm(stacked, axis=-1, keepdims=True))
            direction = numpy.array(self.cue_weights, dtype=numpy.float64) @ mixed

            count = min(self.palette_size, found.size)
            centers, _ = kmeans(colors, numpy.stack(tuple(colors[band((index / count, (index + 1) / count))].mean(axis=0) for index in range(count))), thresh=0.0, check_finite=False)
            labels, _ = vq(colors, centers, check_finite=False)
            counts = numpy.bincount(labels, minlength=centers.shape[0])
            clusters = numpy.argsort(-counts, stable=True)
            clusters = clusters[counts[clusters] > 0]
            means = numpy.stack(tuple(numpy.bincount(labels, weights=channel, minlength=counts.size)[clusters] for channel in (*colors.T, *points.T)), axis=-1) / counts[clusters, None]
            tristimulus = means[:, :3] @ matrix.T
            lab = xyz_to_oklab(tristimulus / numpy.maximum(tristimulus[:, 1:2], Samples.floor))
            distances = cdist(lab, lab)

            def merged(state: tuple[tuple[int, ...], NDArray[numpy.float64]], index: int) -> tuple[tuple[int, ...], NDArray[numpy.float64]]:
                kept, shares = state
                nearest = kept[int(numpy.argmin(distances[index, list(kept)]))]
                return (kept, numpy.where(numpy.arange(shares.size) == nearest, shares + shares[index], shares)) if distances[index, nearest] < self.separation else ((*kept, index), shares)

            first: tuple[tuple[int, ...], NDArray[numpy.float64]] = ((0,), counts[clusters].astype(numpy.float64) / found.size)
            kept, shares = functools.reduce(merged, range(1, clusters.size), first)

            border = covered & ~central
            frame_mean, subject_mean = float(levels[covered].mean(dtype=numpy.float64)), float(found.mean(dtype=numpy.float64))
            center_mean, border_mean, ring_mean = (
                Some(levels[group]).filter(lambda held: held.size > 0).map(lambda held: float(held.mean(dtype=numpy.float64))) for group in (central, border, subject & ~core)
            )
            rim = (
                Some(levels[border])
                .filter(lambda held: held.size > 0)
                .map(lambda held: samples.color[border & (levels >= numpy.percentile(held, self.rim_percentile, method="inverted_cdf"))].mean(axis=0, dtype=numpy.float64))
            )
            backlit = border_mean.map2(lambda outside, inner: outside > self.border_ratio * inner and inner <= self.center_ratio * frame_mean, center_mean).default_value(value=False) or ring_mean.map(
                lambda ring: ring > self.ring_ratio * subject_mean and subject_mean < self.subject_ratio * frame_mean
            ).default_value(value=False)

            lit, filled = band(self.key_band), band(self.fill_band)
            key, fill, ambient = (colors[held].mean(axis=0, dtype=numpy.float64) for held in (lit, filled, band(self.ambient_band)))
            key_y, fill_y = (raw[held].mean(dtype=numpy.float64) for held in (lit, filled))
            darkest, brightest, lower, upper = numpy.percentile(found, (*self.range_percentiles, *self.variation_percentiles), method="inverted_cdf")
            spread = math.log2(float(brightest / darkest))
            derivative = float(numpy.abs(gradients[subject[..., None] & numpy.isfinite(gradients)]).max(initial=0.0))
            variation = derivative + float(upper - lower)
            return Some(
                LightingReading(
                    key=key,
                    fill=fill,
                    ambient=ambient,
                    rim=rim,
                    contrast=math.log2(max(key_y, Samples.floor) / max(fill_y, Samples.floor)),
                    dynamic_range=spread,
                    metered_exposure=Samples.stops(found),
                    mean_luminance=frame_mean,
                    direction=(float(direction[0]), float(direction[1])),
                    split=float(numpy.linalg.norm(mixed[0])) * min(1.0, spread / self.split_range),
                    backlight=border_mean.map2(lambda outside, inner: math.log2(outside / inner), center_mean),
                    backlit=backlit,
                    hardness=derivative / variation if variation > 0.0 else 0.0,
                    key_white=WhitePoint.of(matrix @ key),
                    palette=tuple(
                        PaletteEntry(color=means[index, :3], position=(float(means[index, 3]), float(means[index, 4])), share=float(shares[index]))
                        for index in sorted(kept, key=lambda index: float(shares[index]), reverse=True)
                    ),
                )
            )

        return fitted(plane, (self.grid, self.grid), filtername="triangle").bind(lambda values: paired(Samples.of(config, values, working=working), basis(config, working))).map(measured)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Lighting", "LightingMood", "LightingReading", "PaletteEntry"]
