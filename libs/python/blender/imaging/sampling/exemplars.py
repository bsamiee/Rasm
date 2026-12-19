"""Registered example-based synthesis on metric periodic charts."""

from collections import defaultdict
from collections.abc import Callable, Iterator, Mapping, Sequence
from functools import cache, lru_cache
from heapq import nsmallest
from itertools import pairwise, starmap
import math
from typing import Protocol, SupportsIndex

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from scipy.fft import irfft, next_fast_len, rfft
from scipy.ndimage import distance_transform_edt
from scipy.sparse import coo_array
from scipy.sparse.linalg import lsmr

from rasm.imaging.geometry.frames import Raster
from rasm.imaging.sampling.tiles import rng, Seed
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, NonNegative, Positive, Unit
from rasm.records.stores import content_hash

from ._seams import cut

# --- [TYPES] ----------------------------------------------------------------------------

type _Plane = NDArray[numpy.float32 | numpy.float64]
type _Category = numpy.bool | numpy.int8 | numpy.int16 | numpy.int32 | numpy.int64 | numpy.uint8 | numpy.uint16 | numpy.uint32 | numpy.uint64 | numpy.str_ | numpy.bytes_
type _Indices = NDArray[numpy.intp]
type _Mask = NDArray[numpy.bool]
type _Phase = NDArray[numpy.int32]
type _Pixels = tuple[_Indices, _Indices]
type _Points = tuple[NDArray[numpy.intp | numpy.float64], NDArray[numpy.intp | numpy.float64]]
type _Transfer = Callable[[_Plane, Placement], _Plane]
type _Seam = tuple[int, _Indices, NDArray[numpy.float32]]
type _Match = tuple[tuple[bool, int, float], Placement, _Mask, _Plane, _Plane, _Phase, _Plane]
type _Observation = tuple[_Plane, _Plane, _Phase]
type _Window = slice[SupportsIndex | None, SupportsIndex | None, SupportsIndex | None]

# --- [MODELS] ---------------------------------------------------------------------------


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Metric registered measurements with independent relief, phase, tangent orientation and support."""

    raster: Raster
    features: _Plane
    height: _Plane | None = None
    phase: _Phase | None = None
    axes: _Plane | None = None
    valid: _Mask | None = None
    excluded: _Mask | None = None
    orientations: tuple[float, ...] = (0.0,)
    weight: NonNegative = 1.0
    periodic: tuple[bool, bool] = (False, False)
    feature_transform: _Transfer | None = None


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


class _Capture(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    source: Exemplar
    fields: tuple[_Plane, ...]
    support: _Mask
    phase: _Phase
    labels: tuple[int, ...]


class _Sample(Protocol):
    def __call__(self, place: Placement, pixels: _Points, required: _Phase, pitch: int = 1, *, identify: bool = False) -> _Observation: ...


class PatchPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One periodic ownership map and a shared regional correspondence for registered fields."""

    target: Raster
    sources: tuple[Raster, ...]
    patch_shape: tuple[int, int]
    placements: tuple[Placement, ...]
    ownership: _Phase
    phase: _Phase
    _captures: tuple[_Capture, ...] = ()
    _required: _Phase | None = None
    _contributions: tuple[_Seam, ...] = ()

    def project(
        self, planes: tuple[_Plane, ...], *, phase: int | None = None, region: tuple[_Window, _Window] | None = None, transform: _Transfer | None = None, out: _Plane | None = None
    ) -> tuple[_Plane, NDArray[numpy.float32]]:
        """Returns conditional field means and observed area from a shared footprint over a target window."""
        shape = self.target.shape
        axes = tuple(numpy.arange(size)[window] for size, window in zip(shape, region or (slice(None), slice(None)), strict=True))
        rows, columns = axes
        area = (len(rows), len(columns))
        dtype = numpy.result_type(*(plane.dtype for plane in planes))
        dimensions = planes[0].shape[2:]
        total = numpy.zeros((*area, *dimensions), dtype=dtype)
        mass = numpy.zeros(area, dtype=numpy.float32)
        observed = numpy.zeros_like(total)
        sample = _sampler(self, self._captures, tuple((plane,) for plane in planes))
        required = self._required if self._required is not None else numpy.broadcast_to(-1, shape)
        row_map, column_map = (numpy.full(size, -1, dtype=numpy.intp) for size in shape)
        row_map[rows], column_map[columns] = numpy.arange(len(rows)), numpy.arange(len(columns))
        for index, indices, weights in self._contributions:
            place = self.placements[index]
            pixels = numpy.unravel_index(indices, shape)
            target = row_map[pixels[0]], column_map[pixels[1]]
            want = required[pixels]
            selected = (target[0] >= 0) & (target[1] >= 0)
            if phase is not None:
                selected &= (want < 0) | (want == phase)
            offsets = _kernel(self, place, 1, self._captures[place.source].source.periodic)[1]
            for part in _batches(numpy.flatnonzero(selected), len(offsets), max(1, math.prod(dimensions))):
                dest = target[0][part], target[1][part]
                requested = want[part] if phase is None else numpy.broadcast_to(phase, part.shape)
                values, covered, _ = sample(place, (pixels[0][part], pixels[1][part]), requested)
                values = values.reshape((len(part), *dimensions))
                values = values if transform is None else transform(values, place)
                weight = covered * weights[part]
                present = numpy.isfinite(values)
                weighted = weight.reshape((-1, *((1,) * len(dimensions))))
                total[dest] += numpy.where(present, values, 0) * weighted
                observed[dest] += present * weighted
                mass[dest] += weight
        output = numpy.empty_like(total) if out is None else out
        return _divide(total, observed, output), mass

    def apply(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Projects registered continuous fields."""
        return self.project(planes, out=out)[0]

    def heights(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Projects signed meter relief with its aligned donor datums."""
        return self.project(planes, transform=lambda values, place: values + place.datum, out=out)[0]

    def slopes(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Projects signed XY covectors in the target metric basis."""
        return self.project(planes, transform=lambda values, place: values @ place.jacobian.astype(values.dtype), out=out)[0]

    def normals(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Projects independent unit normals through the chart derivative."""

        def transfer(values: _Plane, place: Placement) -> _Plane:
            return numpy.column_stack((values[:, :2] @ place.jacobian.astype(values.dtype), values[:, 2]))

        values = self.project(planes, transform=transfer, out=out)[0]
        length = numpy.linalg.norm(values, axis=-1, keepdims=True)
        numpy.divide(values, length, out=values, where=length > 0.0)
        numpy.copyto(values, (0.0, 0.0, 1.0), where=length == 0.0)
        return values

    def axes(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Projects double-angle tangent moments with their coherence."""
        return self.project(planes, transform=_tangents, out=out)[0]

    def tensors(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Projects symmetric gradient second moments packed as XX, XY, YY."""

        def transfer(values: _Plane, place: Placement) -> _Plane:
            derivative = place.jacobian.astype(values.dtype)
            matrix = derivative.T @ values[..., ((0, 1), (1, 2))] @ derivative
            return matrix[..., (0, 0, 1), (0, 1, 1)]

        return self.project(planes, transform=transfer, out=out)[0]

    def ids[T: _Category](self, planes: tuple[NDArray[T], ...], *, out: NDArray[T] | None = None) -> NDArray[T]:
        """Returns weighted footprint modes from the owning donor, retaining categorical dtype."""
        shape = self.target.shape
        output = numpy.zeros((*shape, *planes[0].shape[2:]), dtype=planes[0].dtype) if out is None else out
        required = self._required if self._required is not None else numpy.broadcast_to(-1, shape)
        for index, indices in _groups(self.ownership):
            place = self.placements[index]
            capture = self._captures[place.source]
            _, offsets, _ = _kernel(self, place, 1, capture.source.periodic, pyramid=False)
            for part in _batches(indices, len(offsets), math.prod(planes[0].shape[2:])):
                pixels = numpy.unravel_index(part, shape)
                sample, weights = _stencil(_coordinates(self, place, pixels), offsets, capture.support.shape, capture.source.periodic)
                labels, want = capture.phase[sample], required[pixels][:, None]
                weights *= capture.support[sample] & ((want < 0) | (labels == want))
                values = planes[place.source][sample]
                flat = values.reshape((*weights.shape, -1))
                modes = numpy.stack(tuple(_mode(field, weights)[0] for field in numpy.moveaxis(flat, -1, 0)), axis=-1)
                output[pixels] = modes.reshape((len(part), *planes[0].shape[2:]))
        return output


# --- [SAMPLING] -------------------------------------------------------------------------


def _divide(total: _Plane, mass: _Plane, output: _Plane | None = None) -> _Plane:
    result = numpy.empty_like(total) if output is None else output
    numpy.divide(total, mass, out=result, where=mass > 0.0)
    numpy.copyto(result, numpy.nan, where=mass <= 0.0)
    return result


def _tangents(values: _Plane, place: Placement) -> _Plane:
    inverse = numpy.linalg.inv(place.jacobian).astype(values.dtype)
    x, y = values.T
    angle = numpy.arctan2(y, x) / 2
    across, along = (inverse @ numpy.stack((numpy.cos(angle), numpy.sin(angle)))).reshape(2, -1)
    coherence = numpy.hypot(x, y) / (across**2 + along**2)
    return numpy.column_stack((coherence * (across**2 - along**2), 2 * coherence * across * along))


def _batches(indices: _Indices, taps: int, channels: int = 1) -> Iterator[_Indices]:
    capacity = max(1, 2**18 // (4 * taps * channels))
    return (indices[start : start + capacity] for start in range(0, len(indices), capacity))


def _coordinates(grid: PatchPlan, place: Placement, pixels: _Points) -> NDArray[numpy.float64]:
    target, source = grid.target, grid.sources[place.source]
    period = numpy.asarray(target.shape)
    shape = numpy.asarray(place.shape or grid.patch_shape)
    margin = (period - shape) // 2
    local = (numpy.stack(pixels, axis=-1) - place.origin + margin) % period - margin
    step = target.step * (1.0, -1.0)
    corner = (target.bounds.left, target.bounds.top)
    center = (numpy.asarray(place.origin[::-1]) + shape[::-1] / 2) * step + corner if place.target_center is None else numpy.asarray(place.target_center)
    metric = (local[..., ::-1] + numpy.asarray(place.origin[::-1]) + 0.5) * step + corner
    donor = ((metric - center) @ place.jacobian.T + (numpy.asarray(place.source_center) - (source.bounds.left, source.bounds.top))) / (source.step * (1.0, -1.0)) - 0.5
    snapped = numpy.rint(donor)
    return numpy.where(abs(donor - snapped) <= 8 * numpy.spacing(float(max(source.shape))), snapped, donor)[..., ::-1]


def _kernel(grid: PatchPlan, place: Placement, pitch: int, periodic: tuple[bool, bool], *, pyramid: bool = True) -> tuple[tuple[int, int], NDArray[numpy.float64], float]:
    source = grid.sources[place.source]
    basis = place.jacobian * (grid.target.step * (pitch, -pitch)) / (source.step * (1.0, -1.0))[:, None]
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


def _stencil(point: NDArray[numpy.float64], offsets: NDArray[numpy.float64], shape: tuple[int, int], periodic: tuple[bool, bool]) -> tuple[_Pixels, NDArray[numpy.float64]]:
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


def _mode[T: _Category](values: NDArray[T], weights: _Plane) -> tuple[NDArray[T], _Plane]:
    order = numpy.argsort(values, axis=1, stable=True)
    labels = numpy.take_along_axis(values, order, axis=1)
    mass = numpy.take_along_axis(weights, order, axis=1)
    before = numpy.cumsum(mass, axis=1) - mass
    first = numpy.concatenate((numpy.ones((len(values), 1), dtype=numpy.bool), labels[:, 1:] != labels[:, :-1]), axis=1)
    counts = before + mass - numpy.maximum.accumulate(numpy.where(first, before, 0.0), axis=1)
    best = numpy.argmax(counts, axis=1)
    rows = numpy.arange(len(best))
    return labels[rows, best], counts[rows, best]


def _capture(source: Exemplar) -> _Capture:
    shape = source.raster.shape
    features = source.features.reshape((*shape, -1))
    support = numpy.isfinite(features).all(axis=-1)
    support &= True if source.valid is None else source.valid
    support &= True if source.excluded is None else ~source.excluded
    support &= True if source.height is None else numpy.isfinite(source.height)
    labels = numpy.broadcast_to(numpy.int32(-1), shape) if source.phase is None else numpy.maximum(source.phase, -1)
    height = numpy.broadcast_to(numpy.float32(numpy.nan), shape) if source.height is None else source.height
    axes = numpy.broadcast_to(numpy.float32(0), (*shape, 2)) if source.axes is None else numpy.where(numpy.isfinite(source.axes), source.axes, 0.0)
    return _Capture(source=source, fields=(features, height, axes), support=support, phase=labels, labels=tuple(map(int, numpy.unique(labels[support]))))


def _sampler(grid: PatchPlan, captures: tuple[_Capture, ...], layers: tuple[tuple[_Plane, ...], ...]) -> _Sample:
    channels = tuple(tuple(field.reshape((*field.shape[:2], -1)) for field in planes) for planes in layers)

    @lru_cache(maxsize=64)
    def level(source: int, factors: tuple[int, int], label: int | None, tile: tuple[int, int], index: tuple[int, int]) -> _Plane:
        capture = captures[source]
        window = tuple(numpy.s_[key * size * factor : (key + 1) * size * factor] for key, size, factor in zip(index, tile, factors, strict=True))
        good = capture.support[window]
        if label is not None:
            good = good & (capture.phase[window] == label)
        planes = numpy.concatenate(tuple(plane[window] for plane in channels[source]), axis=-1)
        present = good[..., None] & numpy.isfinite(planes)
        packed = numpy.concatenate((good[..., None], numpy.where(present, planes, 0.0), present), axis=-1)
        rows, columns, fields = packed.shape
        dy, dx = factors
        moments = numpy.pad(packed, ((0, (-rows) % dy), (0, (-columns) % dx), (0, 0)))
        height, width = (rows + dy - 1) // dy, (columns + dx - 1) // dx
        if moments.dtype == numpy.float32:
            roi = OpenImageIO.ROI(0, width, 0, height, 0, 1, 0, fields)
            return OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(moments), "box", 1.0, roi, 1).get_pixels(OpenImageIO.FLOAT)
        exact = numpy.mean(moments.reshape(height, dy, width, dx, fields), axis=(1, 3), dtype=numpy.float64, keepdims=True)
        return exact.reshape(height, width, fields)

    def sample(place: Placement, pixels: _Points, required: _Phase, pitch: int = 1, *, identify: bool = False) -> _Observation:
        source = place.source
        capture = captures[source]
        periodic = capture.source.periodic
        factors, offsets, area_fraction = _kernel(grid, place, pitch, periodic)
        point = _coordinates(grid, place, pixels).reshape(-1, 2)
        valid_center = numpy.all(numpy.asarray(capture.source.periodic) | ((point >= -0.5) & (point <= numpy.asarray(capture.support.shape) - 0.5)), axis=1)
        if factors == (1, 1):
            taps, weights = _stencil(point, offsets, capture.support.shape, periodic)
            weights *= valid_center[:, None] & capture.support[taps]
            labels = capture.phase[taps]
            ids = _mode(labels, weights)[0] if identify else required
            selected = numpy.where(required < 0, ids, required)
            weights *= (labels == selected[:, None]) | ((selected[:, None] < 0) & (not identify))
            planes = numpy.concatenate(tuple(plane[taps] for plane in channels[source]), axis=-1)
            finite = numpy.isfinite(planes)
            total = numpy.einsum("nt,ntc->nc", weights, numpy.where(finite, planes, 0.0))
            area = numpy.einsum("nt,ntc->nc", weights, finite)
            mass = weights.sum(axis=1)
        else:
            reduced = tuple((size + step - 1) // step for size, step in zip(capture.support.shape, factors, strict=True))
            taps, weights = _stencil((point + 0.5) / factors - 0.5, offsets, (reduced[0], reduced[1]), periodic)
            weights *= valid_center[:, None]
            tile = (max(1, 256 // factors[0]), max(1, 256 // factors[1]))
            width = math.ceil(reduced[1] / tile[1])
            row, column = (axis.ravel() for axis in taps)
            groups = tuple(_groups((row // tile[0] * width + column // tile[1]).astype(numpy.int32)))
            mass = numpy.zeros(len(point))
            components = sum(plane.shape[2] for plane in channels[source])
            total = numpy.zeros((len(point), components))
            area = numpy.zeros_like(total)
            ids = numpy.full(len(point), -1, dtype=numpy.int32)
            labels = capture.labels if identify else tuple(set(map(int, required)) & (set(capture.labels) - {-1}))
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
        result = _divide(total, area).astype(numpy.result_type(*(plane.dtype for plane in channels[source])))
        return result, mass * area_fraction, numpy.where(mass > 0.0, numpy.where(required >= 0, required, ids), -1).astype(numpy.int32)

    return sample


def _groups(owners: _Phase) -> Iterator[tuple[int, _Indices]]:
    flat = owners.ravel()
    active = numpy.flatnonzero(flat >= 0)
    order = active[numpy.argsort(flat[active], stable=True)]
    owner = flat[order]
    return ((int(owner[start]), order[start:end]) for start, end in pairwise(numpy.append(numpy.flatnonzero(numpy.diff(owner, prepend=-1)), len(owner))))


# --- [PLACEMENT] ------------------------------------------------------------------------


def _extent(capture: _Capture) -> NDArray[numpy.float64]:
    step = numpy.maximum(1, numpy.asarray(capture.support.shape) // 128)
    window = numpy.s_[:: step[0], :: step[1]]
    valid = capture.support[window][..., None]
    features, relief, _ = capture.fields
    values = numpy.concatenate((features[window], relief[window][..., None]), axis=-1)
    finite = valid & numpy.isfinite(values)
    count = numpy.maximum(1, finite.sum(axis=(0, 1)))
    measured = numpy.where(finite, values, 0.0)
    centered = numpy.where(finite, measured - measured.sum(axis=(0, 1)) / count, 0.0)
    normalized = centered / numpy.maximum(numpy.sqrt((centered**2).sum(axis=(0, 1)) / count), numpy.finfo(numpy.float32).eps)

    def length(axis: int) -> int:
        size = valid.shape[axis]
        transform = next_fast_len(2 * size - 1, real=True)

        def autocorrelation(plane: _Plane | _Mask) -> _Plane:
            return irfft(numpy.sum(abs(rfft(plane, n=transform, axis=axis)) ** 2, axis=(1 - axis, 2)), n=transform)[:size]

        pairs, energy = autocorrelation(finite), autocorrelation(normalized)
        crossing = numpy.flatnonzero((energy[1:] * pairs[0] <= energy[0] * pairs[1:] / math.e) & (pairs[1:] >= pairs[0] / 4))
        lag = next(iter(crossing), size // 4) + 1
        return int(numpy.clip(4 * lag, max(1, size // 8), max(1, size // 2)))

    extent = capture.source.raster.step
    numpy.multiply(extent, step[::-1] * (length(1), length(0)), out=extent)
    return extent


def _positions(grid: PatchPlan, overlap: float, generator: numpy.random.Generator) -> Iterator[tuple[int, int]]:
    shape, patch = numpy.asarray(grid.target.shape), numpy.asarray(grid.patch_shape)
    counts = numpy.ceil(shape / numpy.maximum(1.0, patch * (1.0 - overlap))).astype(numpy.intp)
    cells = numpy.indices(tuple(counts), dtype=numpy.intp).reshape(2, -1).T
    start = cells * shape // counts
    excess = patch - ((cells + 1) * shape // counts - start)
    margin = excess // 3
    origins = (start - margin - generator.integers(excess - 2 * margin + 1) + generator.integers(shape)) % shape
    return iter(dict.fromkeys((int(row), int(column)) for row, column in generator.permutation(origins)))


def _pixels(target: Raster, origin: tuple[int, int], shape: tuple[int, int]) -> _Pixels:
    rows, columns = ((start + numpy.arange(length)) % period for start, length, period in zip(origin, shape, target.shape, strict=True))
    return numpy.broadcast_arrays(rows[:, None], columns)


def _repeats(grid: PatchPlan, place: Placement, periodic: tuple[bool, bool]) -> tuple[bool, bool]:
    donor = grid.sources[place.source]
    target = grid.target
    periods = (target.step * target.shape[::-1])[None, :]
    displacement = (place.jacobian * periods) / (donor.step * donor.shape[::-1])[:, None]
    wrapping = numpy.asarray(periodic[::-1])[:, None]
    expected = numpy.where(wrapping, numpy.rint(displacement), 0.0)
    tolerance = 32 * numpy.finfo(float).eps
    repeated = numpy.all(numpy.isclose(displacement, expected, rtol=tolerance, atol=tolerance), axis=0)
    return bool(repeated[1]), bool(repeated[0])


def _difference(left: _Plane, right: _Plane, scale: _Plane) -> _Plane:
    residual = numpy.nan_to_num((left - right) / scale, nan=0.0)
    return numpy.sqrt(numpy.mean(numpy.square(residual), axis=-1, dtype=numpy.float64))


def _blocks[T: numpy.float32 | numpy.float64 | numpy.int32 | numpy.bool](plane: NDArray[T], size: int) -> NDArray[T]:
    rows, columns, *channels = plane.shape
    padded = numpy.pad(plane, ((0, (-rows) % size), (0, (-columns) % size), *((0, 0),) * len(channels)))
    return padded.reshape(padded.shape[0] // size, size, padded.shape[1] // size, size, *channels).swapaxes(1, 2).reshape(-1, size**2, *channels)


def _correspondence(grid: PatchPlan, captures: tuple[_Capture, ...], sample: _Sample, requested: _Phase, pinned: _Mask, feather: float) -> PatchPlan:
    target, ownership, phases = grid.target, grid.ownership, grid.phase
    indexed = tuple(_groups(ownership))
    mass = numpy.ones(ownership.size, dtype=numpy.float32)

    def feathered(index: int, primary: _Indices) -> _Seam:
        place = grid.placements[index]
        period = numpy.asarray(target.shape)
        rim = numpy.minimum(period, numpy.ceil(feather / target.step[::-1])).astype(numpy.intp)
        start = numpy.asarray(place.origin) - (period - (place.shape or grid.patch_shape)) // 2
        local = (numpy.column_stack(numpy.unravel_index(primary, target.shape)) - start) % period
        lower, upper = local.min(axis=0) - rim, local.max(axis=0) + rim + 1
        periodic = captures[place.source].source.periodic
        repeats = _repeats(grid, place, periodic)
        lower = numpy.where(repeats, lower, numpy.maximum(0, lower))
        upper = numpy.where(repeats, upper, numpy.minimum(period, upper))
        region = _pixels(target, tuple(map(int, start + lower)), tuple(map(int, upper - lower)))
        owners = ownership[region]
        distance = distance_transform_edt(owners != index, sampling=target.step[::-1])
        ramp = numpy.clip(1 - (distance - min(target.step) / 2) / feather, 0.0, 1.0)
        candidate = (ramp > 0.0) & (owners >= 0) & (owners != index) & ~pinned[region]
        selected = region[0][candidate], region[1][candidate]
        indices, inverse = numpy.unique(numpy.ravel_multi_index(selected, target.shape), return_inverse=True)
        weight = numpy.zeros(len(indices), dtype=numpy.float32)
        numpy.maximum.at(weight, inverse, ramp[candidate])
        weight = weight**2 * (3 - 2 * weight)
        pixels = numpy.unravel_index(indices, target.shape)
        keep = numpy.zeros(len(indices), dtype=numpy.bool)
        for part in _batches(numpy.arange(len(indices)), len(_kernel(grid, place, 1, periodic)[1])):
            current = pixels[0][part], pixels[1][part]
            _, cover, identity = sample(place, current, requested[current], identify=True)
            keep[part] = (cover > 0.0) & (identity == phases[current])
        indices, weight = indices[keep], weight[keep]
        mass[indices] += weight
        return index, numpy.concatenate((primary, indices)), numpy.concatenate((numpy.ones(len(primary), dtype=numpy.float32), weight))

    contributions = tuple(feathered(index, primary) if feather > 0 else (index, primary, numpy.ones(len(primary), dtype=numpy.float32)) for index, primary in indexed)
    ownership.setflags(write=False)
    phases.setflags(write=False)
    return msgspec.structs.replace(grid, _contributions=tuple((index, indices, weight / mass[indices]) for index, indices, weight in contributions))


def _level(grid: PatchPlan, sample: _Sample, fixed: set[int]) -> tuple[Placement, ...]:
    owner, identities, places = grid.ownership, grid.phase, grid.placements

    def edges(axis: int) -> _Indices:
        neighbors = numpy.roll(owner, -1, axis=axis)
        seam = (owner >= 0) & (neighbors >= 0) & (owner != neighbors) & (identities == numpy.roll(identities, -1, axis=axis))
        row, column = seam.nonzero()
        left = numpy.ravel_multi_index((row, column), owner.shape)
        right = numpy.ravel_multi_index(((row + (axis == 0)) % owner.shape[0], (column + (axis == 1)) % owner.shape[1]), owner.shape)
        pair = numpy.sort(numpy.column_stack((owner[seam], neighbors[seam])), axis=1)
        return numpy.column_stack((pair, left, right))

    boundaries = numpy.concatenate((edges(0), edges(1)))
    a, b, first, second = boundaries[numpy.lexsort((boundaries[:, 1], boundaries[:, 0]))].T
    splits = numpy.flatnonzero((numpy.diff(a, prepend=-1) != 0) | (numpy.diff(b, prepend=-1) != 0))

    def equations() -> Iterator[tuple[int, int, float, float]]:
        for start, end in pairwise(numpy.append(splits, len(a))):
            left, right = int(a[start]), int(b[start])
            pixels = numpy.unravel_index(numpy.concatenate((first[start:end], second[start:end])), owner.shape)
            requested = identities[pixels]
            left_place, right_place = places[left], places[right]
            first_height = sample(left_place, pixels, requested)[0][:, 0]
            second_height = sample(right_place, pixels, requested)[0][:, 0]
            difference = (first_height - second_height) + (left_place.datum - right_place.datum)
            observed = difference[numpy.isfinite(difference)]
            if len(observed):
                yield left, right, float(numpy.median(observed)), math.sqrt(len(observed))

    pairs = tuple(equations())
    if not pairs:
        return places
    start, end, offset, weight = zip(*pairs, strict=True)
    free = numpy.ones(len(places), dtype=numpy.bool)
    free[list(fixed)] = False
    rows = numpy.arange(len(pairs), dtype=numpy.intp)
    matrix = coo_array((numpy.r_[-numpy.asarray(weight), weight], (numpy.tile(rows, 2), numpy.r_[start, end])), shape=(len(pairs), len(places))).tocsr()
    correction = numpy.zeros(len(places))
    correction[free] = lsmr(matrix[:, free], numpy.asarray(offset) * weight, atol=1e-10, btol=1e-10)[0]
    return tuple(msgspec.structs.replace(place, datum=place.datum + float(delta)) for place, delta in zip(places, correction, strict=True))


# --- [SYNTHESIS] ------------------------------------------------------------------------


class Synthesis(msgspec.Struct, frozen=True, kw_only=True):
    """Metric patch extents, deterministic donor proposals and feather width in meters."""

    patch: tuple[Positive, Positive] | None = None
    overlap: Unit = 0.4
    proposals: Count = 32
    reuse: NonNegative = 0.15
    guide_weight: NonNegative = 1.0
    feather: NonNegative = 0.0
    align_heights: bool = True
    seed: Seed = 0

    def solve(
        self,
        target: Raster,
        exemplars: tuple[Exemplar, ...],
        *,
        guide: _Plane | None = None,
        axes: _Plane | None = None,
        phase: _Phase | None = None,
        mask: _Mask | None = None,
        anchors: Sequence[tuple[Placement, _Mask]] = (),
        locks: Mapping[int, Placement] | None = None,
        protected: _Mask | None = None,
    ) -> Outcome[PatchPlan]:
        """Pins authored correspondences and fills remaining observed support using descriptors and tangent flow."""
        if not exemplars:
            return Error(Fault.of(Reason.ABSENT, Synthesis, member="registered exemplar"))
        captures = tuple(map(_capture, exemplars))
        extent = numpy.median(tuple(map(_extent, captures)), axis=0) if self.patch is None else numpy.asarray(self.patch)
        maximum = numpy.maximum(1, numpy.asarray(target.shape) - 1)
        shape = tuple(map(int, numpy.clip(numpy.rint((extent / target.step)[::-1]), 1, maximum)))
        ownership = numpy.full(target.shape, -1, dtype=numpy.int32)
        identities = numpy.full_like(ownership, -1)
        requested = numpy.broadcast_to(numpy.int32(-1), target.shape) if phase is None else phase.copy()
        requested.setflags(write=False)
        grid = PatchPlan(
            target=target,
            sources=tuple(capture.source.raster for capture in captures),
            patch_shape=(shape[0], shape[1]),
            placements=(),
            ownership=ownership,
            phase=identities,
            _captures=captures,
            _required=requested,
        )
        active = numpy.ones(target.shape, dtype=numpy.bool) if mask is None else mask
        pinned = numpy.zeros(target.shape, dtype=numpy.bool)
        retained = numpy.zeros_like(pinned) if protected is None else protected
        channels = captures[0].fields[0].shape[-1]
        stock = numpy.full((*target.shape, channels + 3), numpy.nan, dtype=numpy.result_type(*(field.dtype for capture in captures for field in capture.fields)))
        descriptors = numpy.broadcast_to(numpy.float32(numpy.nan), (*target.shape, channels)) if guide is None else guide.reshape((*target.shape, channels))
        flow = numpy.broadcast_to(numpy.float32(0.0), (*target.shape, 2)) if axes is None else numpy.where(numpy.isfinite(axes), axes, 0.0)
        stream = content_hash(Synthesis)
        placements: list[Placement] = []
        usage: defaultdict[tuple[int, int, int], float] = defaultdict(float)
        sample = _sampler(grid, captures, tuple(capture.fields for capture in captures))

        def observe(place: Placement, pixels: _Points, wanted: _Phase, pitch: int = 1, *, identify: bool = False) -> _Observation:
            source = exemplars[place.source]
            capacity = len(_kernel(grid, place, pitch, source.periodic)[1])
            parts = (sample(place, (pixels[0][part], pixels[1][part]), wanted[part], pitch, identify=identify) for part in _batches(numpy.arange(len(wanted)), capacity, channels + 3))
            values, covered, labels = (numpy.concatenate(series) for series in zip(*parts, strict=True))
            values[:, -3] += place.datum
            values[:, -2:] = _tangents(values[:, -2:], place)
            if source.feature_transform is not None:
                values[:, :-3] = source.feature_transform(values[:, :-3], place)
            return values, covered, labels

        def observations(capture: _Capture) -> _Plane:
            rows, columns = numpy.maximum(1, numpy.asarray(capture.support.shape) // 128)
            window = numpy.s_[::rows, ::columns]
            features, height, _ = capture.fields
            return numpy.column_stack((features[window][capture.support[window]], height[window][capture.support[window]]))

        observed = numpy.concatenate(tuple(map(observations, captures)))
        spread = numpy.ones(channels + 1)
        for channel, values in enumerate(observed.T):
            finite = values[numpy.isfinite(values)]
            if len(finite):
                width = float(numpy.ptp(numpy.percentile(finite, (16, 84)))) / 2
                spread[channel] = width or float(finite.std()) or 1.0
        scale = numpy.maximum(spread, numpy.finfo(numpy.float32).eps)

        def reuse(place: Placement) -> tuple[int, int, int]:
            source = exemplars[place.source]
            raster = source.raster
            xy = numpy.asarray(place.source_center) - (raster.bounds.left, raster.bounds.bottom)
            period = raster.step * raster.shape[::-1]
            position = numpy.where(source.periodic[::-1], xy % period, xy)
            x, y = numpy.floor(position / (numpy.asarray(shape[::-1]) * target.step / 2))
            return place.source, int(x), int(y)

        def write(place: Placement, pixels: _Pixels, label: _Phase, values: _Plane) -> None:
            stock[pixels] = values
            ownership[pixels] = len(placements)
            identities[pixels] = label
            placements.append(place)
            usage[reuse(place)] += len(label) / math.prod(shape)

        def pin(place: Placement, region: _Mask) -> bool:
            visible = region & active & ~pinned
            pixels = visible.nonzero()
            if not len(pixels[0]):
                return True
            fields, mass, labels = observe(place, pixels, requested[pixels], identify=True)
            if (mass <= 0.0).any():
                return False
            identities[pixels] = labels
            for axis, can_repeat in enumerate(_repeats(grid, place, exemplars[place.source].periodic)):
                period = target.shape[axis]
                start = place.origin[axis] - (period - (place.shape or grid.patch_shape)[axis]) // 2
                previous, following = (numpy.moveaxis(numpy.take(plane, (start - 1, start), axis=axis, mode="wrap"), axis, 0) for plane in (visible, identities))
                compatible = (following[0] == following[1]) | (following[0] < 0) | (following[1] < 0)
                if period > 1 and not can_repeat and (previous[0] & previous[1] & compatible).any():
                    return False
            write(place, pixels, labels, fields)
            pinned[pixels] = True
            return True

        def rectangle(place: Placement) -> _Mask:
            region = numpy.zeros_like(pinned)
            region[_pixels(target, place.origin, place.shape or grid.patch_shape)] = True
            return region

        authored = (*anchors, *((place, rectangle(place)) for _, place in sorted((locks or {}).items())))
        if not all(starmap(pin, authored)):
            return Error(Fault.of(Reason.UNMET, Synthesis, member="observed periodic donor support for authored placement"))
        fixed = set(range(len(placements)))

        @cache
        def sites(label: int) -> tuple[tuple[int, float, _Indices, float], ...]:
            def entries(index: int, capture: _Capture) -> Iterator[tuple[int, float, _Indices, float]]:
                source = capture.source
                measured = capture.support if label < 0 else capture.support & (capture.phase == label)
                points = numpy.flatnonzero(measured)
                angles = tuple(dict.fromkeys(source.orientations))
                for angle in angles:
                    if len(points) and source.weight > 0.0:
                        yield index, angle, points, len(points) * float(numpy.prod(source.raster.step)) * source.weight / len(angles)

            return tuple(entry for index, capture in enumerate(captures) for entry in entries(index, capture))

        def proposals(origin: tuple[int, int], generator: numpy.random.Generator, focus: tuple[int, int] | None = None, count: int = 1) -> Iterator[Placement]:
            label = -1 if focus is None else int(requested[focus])
            catalog = sites(label)
            weights = numpy.asarray(tuple(entry[-1] for entry in catalog))
            if not len(weights):
                return
            for draw in generator.choice(len(catalog), size=count, p=weights / weights.sum()):
                index, angle, points, _ = catalog[draw]
                source = exemplars[index].raster
                row, col = numpy.unravel_index(generator.choice(points), source.shape)
                center = (numpy.asarray((col, row)) + 0.5) * source.step * (1.0, -1.0) + (source.bounds.left, source.bounds.top)
                place = Placement(source=index, orientation=angle, origin=origin, source_center=(float(center[0]), float(center[1])))
                if focus is not None:
                    offset = ((numpy.asarray(focus) - origin) % target.shape - (numpy.asarray(shape) - 1) / 2)[::-1] * target.step * (1.0, -1.0)
                    center -= place.jacobian @ offset
                else:
                    offset = (1 - numpy.asarray(shape[::-1])) * target.step * (0.5, -0.5)
                    texel = (place.jacobian @ offset) / (source.step * (1.0, -1.0))
                    center += (numpy.rint(texel) - texel) * source.step * (1.0, -1.0)
                yield msgspec.structs.replace(place, source_center=(float(center[0]), float(center[1])))

        def continued(index: int, origin: tuple[int, int]) -> Placement:
            place = placements[index]
            source = exemplars[place.source].raster
            pixel = ((numpy.asarray(origin) + (numpy.asarray(shape) - 1) / 2) % target.shape)[None, :]
            sample_at = _coordinates(grid, place, (pixel[:, 0], pixel[:, 1]))[0, ::-1]
            x, y = (sample_at + 0.5) * source.step * (1.0, -1.0) + (source.bounds.left, source.bounds.top)
            return msgspec.structs.replace(place, origin=origin, shape=None, target_center=None, source_center=(float(x), float(y)))

        def commit(origin: tuple[int, int], choices: tuple[Placement, ...], focus: tuple[int, int] | None) -> None:
            pixels = _pixels(target, origin, grid.patch_shape)
            owners = ownership[pixels]
            held = owners >= 0
            live = active[pixels] & ~pinned[pixels]
            old = stock[pixels]
            labels = identities[pixels]
            required = numpy.where(requested[pixels] >= 0, requested[pixels], labels)
            target_fields = numpy.concatenate((descriptors[pixels], flow[pixels]), axis=-1)

            def shortlist(candidates: tuple[Placement, ...], pitch: int, limit: int) -> list[_Match]:
                occupied, eligible = (_blocks(plane, pitch).any(axis=1) for plane in (held, live))
                labels = _blocks(required, pitch)
                if pitch == 1:
                    at = pixels[0].ravel(), pixels[1].ravel()
                    compare, goal = old.reshape((-1, channels + 3)), target_fields.reshape((-1, channels + 2))
                    wanted = requested[pixels].ravel()
                    expected = labels[:, 0]
                else:
                    rows, columns = (
                        (start + (local + numpy.minimum(local + pitch - 1, size - 1)) / 2) % period
                        for size, start, period in zip(shape, origin, target.shape, strict=True)
                        for local in (numpy.arange(0, size, pitch),)
                    )
                    at = tuple(axis.ravel() for axis in numpy.broadcast_arrays(rows[:, None], columns))
                    wanted = _mode(labels, _blocks(live | held, pitch).astype(numpy.float64))[0]
                    fields = _blocks(numpy.concatenate((old, target_fields), axis=-1), pitch)
                    compatible = ((wanted[:, None] < 0) | (labels == wanted[:, None])) & _blocks(live | held, pitch)
                    measured = numpy.isfinite(fields) & compatible[..., None]
                    means = _divide(numpy.where(measured, fields, 0.0).sum(axis=1), measured.sum(axis=1))
                    compare, goal = means[:, : channels + 3], means[:, channels + 3 :]
                    expected = wanted
                focal = numpy.zeros(len(at[0]), dtype=numpy.bool) if focus is None else (at[0] == focus[0]) & (at[1] == focus[1])

                def similarity(left: _Plane, right: _Plane) -> _Plane:
                    flow_error = numpy.nan_to_num(left[:, -2:] - right[:, -2:], nan=0.0)
                    mismatch = _difference(left[:, :channels], right[:, :channels], scale[:channels])
                    numpy.add(mismatch, numpy.hypot(flow_error[:, 0], flow_error[:, 1]), out=mismatch)
                    return mismatch

                goal = numpy.where(numpy.isfinite(goal), goal, numpy.nan)
                goal[numpy.all(goal[:, -2:] == 0.0, axis=1), -2:] = numpy.nan
                baseline = similarity(compare, goal)

                def evaluate(place: Placement) -> _Match:
                    values, mass, observed_phase = observe(place, at, wanted, pitch, identify=pitch == 1)
                    usable = eligible & (mass > 0.0) & ((expected < 0) | (expected == observed_phase))
                    shared = occupied & usable
                    difference = compare[:, -3] - values[:, -3]
                    paired = shared & numpy.isfinite(difference)
                    shift = float(numpy.median(difference[paired])) if self.align_heights and paired.any() else 0.0
                    seam = similarity(compare, values) + numpy.where(paired, abs(difference - shift) / scale[-1], 0.0)
                    preference = self.guide_weight * (similarity(values, goal) - baseline) + numpy.where(usable, 1.0 - mass, 0.0)
                    repetition = self.reuse * math.log1p(usage.get(reuse(place), 0.0))
                    coverage = numpy.count_nonzero(eligible & ~usable) / max(1, int(eligible.sum()))
                    cost = float(seam[shared].sum()) / max(1, int(shared.sum())) + float(preference[usable].sum()) / max(1, int(usable.sum())) + repetition + coverage
                    gaps = int(numpy.count_nonzero(eligible & ~occupied & ~usable))
                    values[:, -3] += shift
                    return (bool(numpy.any(focal & ~usable)), gaps, cost), msgspec.structs.replace(place, datum=place.datum + shift), usable, seam, preference, observed_phase, values

                return nsmallest(limit, map(evaluate, candidates), key=lambda item: item[0])

            pitch = max(1, min(shape) // 20)
            finalists = tuple(dict.fromkeys((*choices[:1], *(item[1] for item in shortlist(choices, pitch, 4))))) if pitch > 1 and len(choices) > 4 else choices
            _, place, valid, seam, preference, labels, values = shortlist(finalists, 1, 1)[0]
            keep = held & (retained[pixels] | ~valid.reshape(shape))
            valid = valid.reshape(shape)
            core = tuple(numpy.minimum(axis, length - 1 - axis) >= min((length - 1) // 2, math.ceil(length * self.overlap / 2)) for length in shape for axis in (numpy.arange(length),))
            forced = valid & (~held | ((preference.reshape(shape) <= 0.0) & core[0][:, None] & core[1]))
            halo = tuple((int(length + 2 <= period), int(length < period)) for length, period in zip(shape, target.shape, strict=True))
            crop = tuple(numpy.s_[before : -after or None] for before, after in halo)
            reach = tuple(length + before + after for length, (before, after) in zip(shape, halo, strict=True))
            padded = _pixels(target, tuple(start - before for start, (before, _) in zip(origin, halo, strict=True)), (reach[0], reach[1]))
            previous = ownership[padded]
            fixed_labels = numpy.where(previous >= 0, -1, -2).astype(numpy.int8)
            fixed_labels[crop] = numpy.select((keep, forced, valid), (-1, 1, 0), default=-2)
            evidence = stock[padded]
            phase_ids = identities[padded]

            def edge(axis: int) -> _Plane:
                adjacent = numpy.roll(evidence, -1, axis=axis)
                mismatch = _difference(evidence[..., :channels], adjacent[..., :channels], scale[:channels])
                mismatch += abs(numpy.nan_to_num(evidence[..., -3] - adjacent[..., -3], nan=0.0)) / scale[-1]
                neighbor = numpy.roll(previous, -1, axis=axis)
                crossed = (previous != neighbor) & (previous >= 0) & (neighbor >= 0) & (phase_ids == numpy.roll(phase_ids, -1, axis=axis))
                return numpy.where(crossed, mismatch, 0.0)

            accepted = cut(
                fixed_labels,
                numpy.pad(seam.reshape(shape), halo, mode="edge"),
                numpy.pad(preference.reshape(shape), halo),
                target.step,
                periodic=(reach[0] == target.shape[0], reach[1] == target.shape[1]),
                old_seams=(edge(0), edge(1)),
            )[crop]
            if accepted.any():
                chosen = accepted.ravel()
                write(place, (pixels[0][accepted], pixels[1][accepted]), labels[chosen], values[chosen])

        def fill(origin: tuple[int, int], pixel: tuple[int, int] | None = None) -> None:
            pixels = _pixels(target, origin, grid.patch_shape)
            live = active[pixels] & ~pinned[pixels]
            if not live.any():
                return
            owners = ownership[pixels]
            generator = rng(stream, self.seed, *origin)
            need = numpy.flatnonzero(live & (owners < 0) & (requested[pixels] >= 0))
            selected = None if not len(need) else int(generator.choice(need))
            favored = pixel if selected is None or pixel is not None else (int(pixels[0].flat[selected]), int(pixels[1].flat[selected]))
            known = numpy.unique(owners[live & (owners >= 0)])
            candidates = tuple(dict.fromkeys((*proposals(origin, generator, favored), *(continued(int(index), origin) for index in known), *proposals(origin, generator, count=self.proposals))))
            if candidates:
                commit(origin, candidates, pixel)

        for origin in _positions(grid, self.overlap, rng(stream, self.seed)):
            fill(origin)
        for row, column in zip(*(active & (ownership < 0)).nonzero(), strict=True):
            if ownership[row, column] < 0:
                pixel = int(row), int(column)
                origin = tuple((part - length // 2) % period for part, length, period in zip(pixel, shape, target.shape, strict=True))
                fill((origin[0], origin[1]), pixel)
        missing = int(numpy.count_nonzero(active & (ownership < 0)))
        if missing:
            return Error(Fault.of(Reason.UNMET, Synthesis, missing, member="observed donors for target support and phases"))
        result = msgspec.structs.replace(grid, placements=tuple(placements))
        relief = _sampler(result, captures, tuple((capture.fields[1],) for capture in captures))
        if self.align_heights and any(source.height is not None for source in exemplars):
            result = msgspec.structs.replace(result, placements=_level(result, relief, fixed))
        return Ok(_correspondence(result, captures, relief, requested, pinned | retained, self.feather))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "PatchPlan", "Placement", "Synthesis"]
