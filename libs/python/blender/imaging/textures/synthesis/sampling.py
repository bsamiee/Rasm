"""Metric chart coordinate transforms, footprint kernels and pyramidal field sampling."""

from collections.abc import Iterator
from functools import lru_cache
from itertools import pairwise
import math
from typing import Protocol

import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.rasters.geometry.frames import Raster
from rasm.textures.synthesis.exemplars import Captured, Category, FloatPlane, Indices, Observation, Phase, Pixels, Placement, Points

# --- [TYPES] ----------------------------------------------------------------------------


class FieldSampler(Protocol):
    """Evaluates registered exemplar fields and observed coverage over target pixel coordinates."""

    def __call__(self, place: Placement, pixels: Points, required: Phase, pitch: int = 1, *, identify: bool = False) -> Observation:
        """Samples fields, observed area mass and phase labels for `pixels` under `place`."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def unravel_2d(indices: Indices, shape: tuple[int, int]) -> Pixels:
    """Converts flat raster indices into row and column index arrays."""
    rows, columns = numpy.unravel_index(indices, shape)
    return rows, columns


def weighted_mean(total: FloatPlane, mass: FloatPlane, output: FloatPlane | None = None) -> FloatPlane:
    """Divides accumulated weighted sums by positive mass, marking unobserved pixels NaN."""
    result = numpy.empty_like(total) if output is None else output
    numpy.divide(total, mass, out=result, where=mass > 0.0)
    numpy.copyto(result, numpy.nan, where=mass <= 0.0)
    return result


def rotate_tangents(values: FloatPlane, place: Placement) -> FloatPlane:
    """Transforms double-angle tangent moments through the inverse placement Jacobian."""
    inverse = numpy.linalg.inv(place.jacobian).astype(values.dtype)
    x, y = values.T
    angle = numpy.arctan2(y, x) / 2
    across, along = (inverse @ numpy.stack((numpy.cos(angle), numpy.sin(angle)))).reshape(2, -1)
    coherence = numpy.hypot(x, y) / (across**2 + along**2)
    return numpy.column_stack((coherence * (across**2 - along**2), 2 * coherence * across * along))


def pixel_batches(indices: Indices, taps: int, channels: int = 1) -> Iterator[Indices]:
    """Splits flat pixel indices into memory-bounded chunks sized for stencil tap counts."""
    capacity = max(1, 2**18 // (4 * taps * channels))
    return (indices[start : start + capacity] for start in range(0, len(indices), capacity))


def pixel_grid(target: Raster, origin: tuple[int, int], shape: tuple[int, int]) -> Pixels:
    """Builds periodic row and column index grids for a patch window on a target raster."""
    rows = (origin[0] + numpy.arange(shape[0], dtype=numpy.intp)) % target.shape[0]
    columns = (origin[1] + numpy.arange(shape[1], dtype=numpy.intp)) % target.shape[1]
    return numpy.broadcast_to(rows[:, None], shape), numpy.broadcast_to(columns[None, :], shape)


def pixel_coordinates(target: Raster, source: Raster, patch_shape: tuple[int, int], place: Placement, pixels: Points) -> NDArray[numpy.float64]:
    """Maps target raster pixel coordinates into donor raster index coordinates under a placement."""
    period = numpy.asarray(target.shape)
    shape = numpy.asarray(place.shape or patch_shape)
    margin = (period - shape) // 2
    local = (numpy.stack(pixels, axis=-1) - place.origin + margin) % period - margin
    step = target.step * (1.0, -1.0)
    corner = (target.bounds.left, target.bounds.top)
    center = (numpy.asarray(place.origin[::-1]) + shape[::-1] / 2) * step + corner if place.target_center is None else numpy.asarray(place.target_center)
    metric = (local[..., ::-1] + numpy.asarray(place.origin[::-1]) + 0.5) * step + corner
    donor = ((metric - center) @ place.jacobian.T + (numpy.asarray(place.source_center) - (source.bounds.left, source.bounds.top))) / (source.step * (1.0, -1.0)) - 0.5
    snapped = numpy.rint(donor)
    return numpy.where(abs(donor - snapped) <= 8 * numpy.spacing(float(max(source.shape))), snapped, donor)[..., ::-1]


def footprint_kernel(target: Raster, source: Raster, place: Placement, pitch: int, periodic: tuple[bool, bool], *, pyramid: bool = True) -> tuple[tuple[int, int], NDArray[numpy.float64], float]:
    """Computes pyramid downsampling factors, sub-pixel offsets and covered area fraction for a placement."""
    basis = place.jacobian * (target.step * (pitch, -pitch)) / (source.step * (1.0, -1.0))[:, None]
    return _footprint(tuple(map(float, basis.ravel())), source.shape, periodic, pyramid=pyramid)


@lru_cache(maxsize=128)
def _footprint(basis: tuple[float, ...], shape: tuple[int, int], periodic: tuple[bool, bool], *, pyramid: bool) -> tuple[tuple[int, int], NDArray[numpy.float64], float]:
    gradient = numpy.asarray(basis).reshape(2, 2)[::-1, ::-1]
    widths = numpy.reciprocal(numpy.linalg.norm(numpy.linalg.inv(gradient), axis=0))
    sizes = numpy.minimum(widths * (1 + 8 * numpy.finfo(float).eps), shape)
    levels = numpy.floor(numpy.log2(numpy.maximum(1.0, sizes))).astype(numpy.intp) if pyramid else numpy.zeros(2, dtype=numpy.intp)
    factors = tuple(2 ** next(level for level in range(int(count), -1, -1) if not wrapped or size % (2**level) == 0) for count, size, wrapped in zip(levels, shape, periodic, strict=True))
    scale = numpy.asarray(factors)
    covariance = (gradient @ gradient.T - numpy.diag(scale**2 - 1)) / (scale[:, None] * scale)
    eigenvalues, vectors = numpy.linalg.eigh(covariance)
    lengths = numpy.sqrt(numpy.maximum(0.0, eigenvalues))
    limits = lengths if any(periodic) else numpy.minimum(lengths, 2 * (abs(vectors).T @ (numpy.asarray(shape) / scale)))
    area = float(numpy.prod(numpy.divide(limits, lengths, out=numpy.ones_like(lengths), where=lengths > 0.0)))
    lengths = limits
    counts = numpy.maximum(1, numpy.ceil(lengths - 8 * numpy.spacing(1.0))).astype(numpy.intp)
    samples = tuple((numpy.arange(length) + 0.5) / length - 0.5 for length in counts)
    offsets = numpy.stack(numpy.meshgrid(*samples, indexing="ij"), axis=-1).reshape(-1, 2) @ (vectors * lengths).T
    return (factors[0], factors[1]), offsets, area


def bilinear_stencil(point: NDArray[numpy.float64], offsets: NDArray[numpy.float64], shape: tuple[int, int], periodic: tuple[bool, bool]) -> tuple[Pixels, NDArray[numpy.float64]]:
    """Builds wrapped or clamped 2x2 bilinear sample taps and normalized tap weights around footprint offsets."""
    locations = point[:, None, :] + offsets
    base = numpy.floor(locations).astype(numpy.intp)
    fraction = locations - base
    corner = numpy.array(((0, 0), (0, 1), (1, 0), (1, 1)), dtype=numpy.intp)
    positions = base[:, :, None, :] + corner
    outside = (locations < -0.5) | (locations > numpy.asarray(shape) - 0.5)
    loss = (outside & numpy.logical_not(periodic)).any(axis=-1)
    coefficients = numpy.where(corner, fraction[:, :, None, :], 1.0 - fraction[:, :, None, :]).prod(axis=-1)
    coefficients *= (~loss / len(offsets))[..., None]
    y, x = (axis.reshape(len(point), len(offsets) * 4) for axis in numpy.moveaxis(numpy.where(periodic, positions % shape, numpy.clip(positions, 0, numpy.asarray(shape) - 1)), -1, 0))
    return (y, x), coefficients.reshape(len(point), len(offsets) * 4)


def weighted_mode[T: Category](values: NDArray[T], weights: FloatPlane) -> tuple[NDArray[T], FloatPlane]:
    """Returns the highest-weight categorical value and its total weight along axis 1."""
    order = numpy.argsort(values, axis=1, stable=True)
    labels = numpy.take_along_axis(values, order, axis=1)
    mass = numpy.take_along_axis(weights, order, axis=1)
    before = numpy.cumsum(mass, axis=1) - mass
    first = numpy.concatenate((numpy.ones((len(values), 1), dtype=numpy.bool), labels[:, 1:] != labels[:, :-1]), axis=1)
    counts = before + mass - numpy.maximum.accumulate(numpy.where(first, before, 0.0), axis=1)
    best = numpy.argmax(counts, axis=1)
    rows = numpy.arange(len(best))
    return labels[rows, best], counts[rows, best]


def owner_groups(owners: Phase) -> Iterator[tuple[int, Indices]]:
    """Groups flat indices of non-negative owner labels in ascending label order."""
    flat = owners.ravel()
    active = numpy.flatnonzero(flat >= 0)
    order = active[numpy.argsort(flat[active], stable=True)]
    owner = flat[order]
    return ((int(owner[start]), order[start:end]) for start, end in pairwise(numpy.append(numpy.flatnonzero(numpy.diff(owner, prepend=-1)), len(owner))))


def periodic_repeats(target: Raster, donor: Raster, place: Placement, periodic: tuple[bool, bool]) -> tuple[bool, bool]:
    """Reports which target axes wrap seamlessly onto integer donor periods under a placement."""
    periods = (target.step * target.shape[::-1])[None, :]
    displacement = (place.jacobian * periods) / (donor.step * donor.shape[::-1])[:, None]
    wrapping = numpy.asarray(periodic[::-1])[:, None]
    expected = numpy.where(wrapping, numpy.rint(displacement), 0.0)
    tolerance = 32 * numpy.finfo(float).eps
    repeated = numpy.all(numpy.isclose(displacement, expected, rtol=tolerance, atol=tolerance), axis=0)
    return bool(repeated[1]), bool(repeated[0])


def field_sampler(target: Raster, patch_shape: tuple[int, int], captures: tuple[Captured, ...], layers: tuple[tuple[FloatPlane, ...], ...]) -> FieldSampler:
    """Constructs a tiled pyramidal box-filtered field sampler over registered exemplar planes."""
    channels = tuple(tuple(field.reshape((*field.shape[:2], -1)) for field in planes) for planes in layers)

    @lru_cache(maxsize=64)
    def level(source: int, factors: tuple[int, int], label: int | None, tile: tuple[int, int], index: tuple[int, int]) -> FloatPlane:
        captured = captures[source]
        window = tuple(numpy.s_[key * size * factor : (key + 1) * size * factor] for key, size, factor in zip(index, tile, factors, strict=True))
        good = captured.support[window]
        filtered = good if label is None else (good & (captured.phase[window] == label))
        planes = numpy.concatenate(tuple(plane[window] for plane in channels[source]), axis=-1)
        present = filtered[..., None] & numpy.isfinite(planes)
        packed = numpy.concatenate((filtered[..., None], numpy.where(present, planes, 0.0), present), axis=-1)
        rows, columns, fields = packed.shape
        dy, dx = factors
        moments = numpy.pad(packed, ((0, (-rows) % dy), (0, (-columns) % dx), (0, 0)))
        height, width = (rows + dy - 1) // dy, (columns + dx - 1) // dx
        if moments.dtype == numpy.float32:
            roi = OpenImageIO.ROI(0, width, 0, height, 0, 1, 0, fields)
            resized = OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(moments), "box", 1.0, roi, 1)
            match resized.get_pixels(OpenImageIO.FLOAT):
                case None:
                    raise RuntimeError(resized.geterror())
                case values:
                    return numpy.asarray(values, dtype=numpy.float32)
        exact = numpy.mean(moments.reshape(height, dy, width, dx, fields), axis=(1, 3), dtype=numpy.float64, keepdims=True)
        return exact.reshape(height, width, fields)

    def sample(place: Placement, pixels: Points, required: Phase, pitch: int = 1, *, identify: bool = False) -> Observation:
        source = place.source
        captured = captures[source]
        donor = captured.source.raster
        periodic = captured.source.periodic
        factors, offsets, area_fraction = footprint_kernel(target, donor, place, pitch, periodic)
        point = pixel_coordinates(target, donor, patch_shape, place, pixels).reshape(-1, 2)
        valid_center = numpy.all(numpy.asarray(periodic) | ((point >= -0.5) & (point <= numpy.asarray(captured.support.shape) - 0.5)), axis=1)
        if factors == (1, 1):
            taps, weights = bilinear_stencil(point, offsets, captured.support.shape, periodic)
            weights *= valid_center[:, None] & captured.support[taps]
            labels = captured.phase[taps]
            ids = weighted_mode(labels, weights)[0] if identify else required
            selected = numpy.where(required < 0, ids, required)
            weights *= (labels == selected[:, None]) | ((selected[:, None] < 0) & (not identify))
            planes = numpy.concatenate(tuple(plane[taps] for plane in channels[source]), axis=-1)
            finite = numpy.isfinite(planes)
            total = numpy.einsum("nt,ntc->nc", weights, numpy.where(finite, planes, 0.0))
            area = numpy.einsum("nt,ntc->nc", weights, finite)
            mass = weights.sum(axis=1)
        else:
            reduced = ((captured.support.shape[0] + factors[0] - 1) // factors[0], (captured.support.shape[1] + factors[1] - 1) // factors[1])
            taps, weights = bilinear_stencil((point + 0.5) / factors - 0.5, offsets, reduced, periodic)
            weights *= valid_center[:, None]
            tile = (max(1, 256 // factors[0]), max(1, 256 // factors[1]))
            width = math.ceil(reduced[1] / tile[1])
            row, column = taps[0].ravel(), taps[1].ravel()
            groups = tuple(owner_groups((row // tile[0] * width + column // tile[1]).astype(numpy.int32)))
            mass = numpy.zeros(len(point))
            components = sum(plane.shape[2] for plane in channels[source])
            total = numpy.zeros((len(point), components))
            area = numpy.zeros_like(total)
            ids = numpy.full(len(point), -1, dtype=numpy.int32)
            labels = captured.labels if identify else tuple(set(map(int, required)) & (set(captured.labels) - {-1}))
            queries = (*labels, None) if not identify and numpy.any(required < 0) else labels
            for label in queries:
                packed = numpy.empty((len(row), 1 + 2 * components))
                for index, selected in groups:
                    image = level(source, factors, label, tile, divmod(index, width))
                    packed[selected] = image[row[selected] % tile[0], column[selected] % tile[1]]
                filtered = numpy.einsum("nt,ntc->nc", weights, packed.reshape((*weights.shape, -1)))
                coverage = filtered[:, 0]
                matching = required < 0 if label is None else required == label
                if identify:
                    best = (required < 0) & (coverage > mass)
                    ids[best] = -1 if label is None else label
                    matching |= best
                total[matching] = filtered[matching, 1 : components + 1]
                area[matching] = filtered[matching, components + 1 :]
                mass[matching] = coverage[matching]
        result = weighted_mean(total, area).astype(numpy.result_type(*(plane.dtype for plane in channels[source])))
        return result, mass * area_fraction, numpy.where(mass > 0.0, numpy.where(required >= 0, required, ids), -1).astype(numpy.int32)

    return sample


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "FieldSampler",
    "bilinear_stencil",
    "field_sampler",
    "footprint_kernel",
    "owner_groups",
    "periodic_repeats",
    "pixel_batches",
    "pixel_coordinates",
    "pixel_grid",
    "rotate_tangents",
    "unravel_2d",
    "weighted_mean",
    "weighted_mode",
]
