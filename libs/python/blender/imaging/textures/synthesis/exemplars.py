"""Registered texture synthesis exemplars, placements and metric statistics."""

from collections.abc import Callable
import math
from typing import SupportsIndex

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft, next_fast_len, rfft

from rasm.rasters.geometry.frames import Raster
from rasm.records.fields import Count, NonNegative

# --- [TYPES] ----------------------------------------------------------------------------

type FloatPlane = NDArray[numpy.float32 | numpy.float64]
type Category = numpy.bool | numpy.int8 | numpy.int16 | numpy.int32 | numpy.int64 | numpy.uint8 | numpy.uint16 | numpy.uint32 | numpy.uint64 | numpy.str_ | numpy.bytes_
type Indices = NDArray[numpy.intp]
type Mask = NDArray[numpy.bool]
type Phase = NDArray[numpy.int32]
type Pixels = tuple[Indices, Indices]
type Points = tuple[NDArray[numpy.intp | numpy.float64], NDArray[numpy.intp | numpy.float64]]
type Transfer = Callable[[FloatPlane, Placement], FloatPlane]
type SeamContribution = tuple[int, Indices, NDArray[numpy.float32]]
type Observation = tuple[FloatPlane, FloatPlane, Phase]
type Window = slice[SupportsIndex | None, SupportsIndex | None, SupportsIndex | None]

# --- [MODELS] ---------------------------------------------------------------------------


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Metric registered measurements with independent relief, phase, tangent orientation and support."""

    raster: Raster
    features: FloatPlane
    height: FloatPlane | None = None
    phase: Phase | None = None
    axes: FloatPlane | None = None
    valid: Mask | None = None
    excluded: Mask | None = None
    orientations: tuple[float, ...] = (0.0,)
    weight: NonNegative = 1.0
    periodic: tuple[bool, bool] = (False, False)
    feature_transform: Transfer | None = None


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Maps a target metric XY reference to a donor metric XY reference within a bounded chart lift."""

    source: int
    source_center: tuple[float, float]
    origin: tuple[int, int] = (0, 0)
    orientation: float = 0.0
    datum: float = 0.0
    shape: tuple[Count, Count] | None = None
    target_center: tuple[float, float] | None = None
    derivative: tuple[tuple[float, float], tuple[float, float]] | None = None

    @property
    def jacobian(self) -> NDArray[numpy.float64]:
        """Destination-to-source derivative in metric XY axes."""
        cosine, sine = math.cos(self.orientation), math.sin(self.orientation)
        return numpy.asarray(self.derivative or ((cosine, sine), (-sine, cosine)))


class Captured(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Normalized exemplar planes, combined support mask, phase labels and observed label set."""

    source: Exemplar
    fields: tuple[FloatPlane, ...]
    support: Mask
    phase: Phase
    labels: tuple[int, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def capture(source: Exemplar) -> Captured:
    """Normalizes an exemplar into registered planes, combined support mask and phase labels."""
    shape = source.raster.shape
    features = source.features.reshape((*shape, -1))
    valid = numpy.asarray(numpy.isfinite(features).all(axis=-1), dtype=numpy.bool)
    supported = valid if source.valid is None else (valid & source.valid)
    unexcluded = supported if source.excluded is None else (supported & ~source.excluded)
    support = unexcluded if source.height is None else (unexcluded & numpy.isfinite(source.height))
    labels = numpy.broadcast_to(numpy.int32(-1), shape) if source.phase is None else numpy.maximum(source.phase, numpy.int32(-1))
    height = numpy.broadcast_to(numpy.float32(numpy.nan), shape) if source.height is None else source.height
    axes = numpy.broadcast_to(numpy.float32(0), (*shape, 2)) if source.axes is None else numpy.where(numpy.isfinite(source.axes), source.axes, 0.0)
    return Captured(source=source, fields=(features, height, axes), support=support, phase=labels, labels=tuple(map(int, numpy.unique(labels[support]))))


def exemplar_extent(captured: Captured) -> NDArray[numpy.float64]:
    """Estimates characteristic metric patch dimensions from feature and relief autocorrelation."""
    step = numpy.maximum(1, numpy.asarray(captured.support.shape) // 128)
    window = numpy.s_[:: step[0], :: step[1]]
    valid = captured.support[window][..., None]
    features, relief, _ = captured.fields
    values = numpy.concatenate((features[window], relief[window][..., None]), axis=-1)
    finite = valid & numpy.isfinite(values)
    count = numpy.maximum(1, finite.sum(axis=(0, 1)))
    measured = numpy.where(finite, values, 0.0)
    centered = numpy.where(finite, measured - measured.sum(axis=(0, 1)) / count, 0.0)
    normalized = centered / numpy.maximum(numpy.sqrt((centered**2).sum(axis=(0, 1)) / count), numpy.finfo(numpy.float32).eps)

    def length(axis: int) -> int:
        size = valid.shape[axis]
        transform = next_fast_len(2 * size - 1, real=True)

        def autocorrelation(plane: FloatPlane | Mask) -> FloatPlane:
            return irfft(numpy.sum(abs(rfft(plane, n=transform, axis=axis)) ** 2, axis=(1 - axis, 2)), n=transform)[:size]

        pairs, energy = autocorrelation(finite), autocorrelation(normalized)
        crossing = numpy.flatnonzero((energy[1:] * pairs[0] <= energy[0] * pairs[1:] / math.e) & (pairs[1:] >= pairs[0] / 4))
        lag = next(iter(crossing), size // 4) + 1
        return int(numpy.clip(4 * lag, max(1, size // 8), max(1, size // 2)))

    return numpy.asarray(captured.source.raster.step * (step[::-1] * (length(1), length(0))), dtype=numpy.float64)


def exemplar_scale(captures: tuple[Captured, ...]) -> NDArray[numpy.float64]:
    """Computes per-channel robust scale factors across exemplar features and relief."""

    def observations(captured: Captured) -> FloatPlane:
        rows, columns = numpy.maximum(1, numpy.asarray(captured.support.shape) // 128)
        window = numpy.s_[::rows, ::columns]
        features, height, _ = captured.fields
        return numpy.column_stack((features[window][captured.support[window]], height[window][captured.support[window]]))

    def spread(values: FloatPlane) -> float:
        finite = values[numpy.isfinite(values)]
        return (float(numpy.ptp(numpy.percentile(finite, (16, 84)))) / 2 or float(finite.std()) or 1.0) if len(finite) else 1.0

    observed = numpy.concatenate(tuple(map(observations, captures)))
    scales = numpy.asarray(tuple(map(spread, observed.T)), dtype=numpy.float64)
    return numpy.maximum(scales, numpy.finfo(numpy.float32).eps)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Captured",
    "Category",
    "Exemplar",
    "FloatPlane",
    "Indices",
    "Mask",
    "Observation",
    "Phase",
    "Pixels",
    "Placement",
    "Points",
    "SeamContribution",
    "Transfer",
    "Window",
    "capture",
    "exemplar_extent",
    "exemplar_scale",
]
