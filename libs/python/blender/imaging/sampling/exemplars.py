"""Registered example-based synthesis and graph-cut ownership on a metric periodic chart."""

from collections.abc import Callable, Iterator, Mapping, Sequence
from heapq import nsmallest
from itertools import pairwise, starmap
import math
from typing import Annotated

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft, next_fast_len, rfft
from scipy.ndimage import distance_transform_edt, gaussian_filter

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Frozen, NonNegative, Positive
from rasm.records.stores import content_hash

from ..geometry.frames import Raster
from ._seams import cut
from .tiles import rng, Seed

# --- [TYPES] ----------------------------------------------------------------------------

type _Real = numpy.float32 | numpy.float64
type _Plane = NDArray[_Real]
type _Category = numpy.bool | numpy.int8 | numpy.int16 | numpy.int32 | numpy.int64 | numpy.uint8 | numpy.uint16 | numpy.uint32 | numpy.uint64 | numpy.str_ | numpy.bytes_
type _Pixels = tuple[NDArray[numpy.intp], NDArray[numpy.intp]]
type _Transfer = Callable[[_Plane, Placement], _Plane]
type _Window = tuple[slice[int | None, int | None, int | None], slice[int | None, int | None, int | None]]

# --- [MODELS] ---------------------------------------------------------------------------


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Registered metric capture with comparable scalar descriptor channels, signed height in meters, and independent pixel masks."""

    raster: Raster
    features: _Plane
    height: _Plane | None = None
    valid: NDArray[numpy.bool] | None = None
    excluded: NDArray[numpy.bool] | None = None
    orientations: tuple[float, ...] = (0.0,)


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Donor index and XY center in its metric chart, source-to-target rotation about +Z, and top-first target patch origin."""

    source: int
    source_center: tuple[float, float]
    origin: tuple[int, int]
    orientation: float = 0.0
    datum: float = 0.0

    @property
    def jacobian(self) -> NDArray[numpy.float64]:
        """Destination-to-source derivative in metric XY axes."""
        return _rotation(self.orientation)


class PatchPlan(Frozen, frozen=True, kw_only=True, eq=False):
    """One periodic donor assignment for all registered planes, with optional shared continuous seam weights."""

    target: Raster
    sources: tuple[Raster, ...]
    patch_shape: tuple[int, int]
    placements: tuple[Placement, ...]
    ownership: NDArray[numpy.int32]
    previous: NDArray[numpy.int32] | None = None
    weights: NDArray[numpy.float32] | None = None

    def apply(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders a registered continuous plane per donor, such as scene-linear reflectance or roughness."""
        return self._render(planes, _unchanged, out)

    def heights(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders signed metric height with the additive datum offset of each donor."""
        return self._render(planes, _height, out)

    def normals(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders signed chart-space XYZ normals, transported and normalized after blending."""
        return _normalized(self._render(planes, _normal, out), 2)

    def axes(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders unit double-angle XY tangent axes using the donor rotation."""
        return _normalized(self._render(planes, _axis, out), 0)

    def tensors(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders symmetric metric XY tensors packed as XX, XY, YY."""
        return self._render(planes, _tensor, out)

    def ids[T: _Category](self, planes: tuple[NDArray[T], ...], *, out: NDArray[T] | None = None) -> NDArray[T]:
        """Renders categories using the winning donor and closest texel, preserving the supplied ID dtype."""
        output = numpy.empty((*self.target.shape, *planes[0].shape[2:]), dtype=planes[0].dtype) if out is None else out
        for section in _sections(self.target.shape):
            indices = numpy.indices(self.ownership[section].shape, dtype=numpy.intp)
            pixels = indices[0] + section.start, indices[1]
            _gather(output[section], self, self.placements, self.ownership[section], pixels, lambda source, coordinates, _: planes[source][_nearest(coordinates)])
        return output

    def _render(self, planes: tuple[_Plane, ...], transfer: _Transfer, out: _Plane | None) -> _Plane:
        dtype = numpy.result_type(*tuple(plane.dtype for plane in planes))
        output = numpy.empty((*self.target.shape, *planes[0].shape[2:]), dtype=dtype) if out is None else out

        def sample(source: int, coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]], placement: Placement) -> _Plane:
            return transfer(_interpolate(planes[source], coordinates), placement)

        for section in _sections(self.target.shape):
            result = output[section]
            indices = numpy.indices(self.ownership[section].shape, dtype=numpy.intp)
            pixels = indices[0] + section.start, indices[1]
            _gather(result, self, self.placements, self.ownership[section], pixels, sample)
            if self.previous is not None and self.weights is not None:
                blend = self.weights[section] > 0
                weight = self.weights[section][blend].reshape((-1, *([1] * (result.ndim - 2))))
                previous = numpy.empty_like(result[blend])
                _gather(previous, self, self.placements, self.previous[section][blend], (pixels[0][blend], pixels[1][blend]), sample)
                result[blend] = (1.0 - weight) * result[blend] + weight * previous
        return output


class Synthesis(msgspec.Struct, frozen=True, kw_only=True):
    """Texture quilting with metric patch extents, editable donor placements, and periodic min-cut seams."""

    patch: tuple[Positive, Positive] | None = None
    overlap: Annotated[float, msgspec.Meta(gt=0.0, lt=1.0)] = 0.4
    proposals: Count = 32
    reuse: NonNegative = 0.15
    guide_weight: NonNegative = 1.0
    feather: NonNegative = 0.0
    align_heights: bool = True
    seed: Seed = 0

    def solve(
        self, target: Raster, exemplars: tuple[Exemplar, ...], *, guide: _Plane | None = None, locks: Mapping[int, Placement] | None = None, protected: NDArray[numpy.bool] | None = None
    ) -> Outcome[PatchPlan]:
        """Solves periodic ownership from comparable descriptor maps and optional target guides, ignoring nonfinite guide components."""
        return _solve(self, target, exemplars, guide, locks or {}, protected)


class _Capture(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    exemplar: Exemplar
    valid: NDArray[numpy.bool]
    coarse: _Plane
    stride: NDArray[numpy.intp]


class _Donor(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    source: int
    orientation: float
    phase: NDArray[numpy.float64]
    first: NDArray[numpy.intp]
    eligible: NDArray[numpy.bool]
    cumulative: NDArray[numpy.intp]


class _Grid(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    target: Raster
    sources: tuple[Raster, ...]
    patch_shape: tuple[int, int]


class _Observation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    features: _Plane
    height: _Plane
    valid: NDArray[numpy.bool]


class _Match(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    placement: Placement
    usable: NDArray[numpy.bool]
    error: NDArray[numpy.float32]
    rank: tuple[int, float]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _sections(shape: tuple[int, int]) -> Iterator["slice[int, int, None]"]:
    rows, columns = shape
    height = max(1, 2**17 // columns)
    return (numpy.s_[start : min(start + height, rows)] for start in range(0, rows, height))


def _rotation(radians: float) -> NDArray[numpy.float64]:
    cosine, sine = math.cos(radians), math.sin(radians)
    return numpy.array(((cosine, sine), (-sine, cosine)))


def _coordinates(grid: PatchPlan | _Grid, placement: Placement, pixels: _Pixels) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
    row, column = pixels
    start_row, start_column = placement.origin
    rows, columns = grid.target.shape
    height, width = grid.patch_shape
    dx, dy = grid.target.step
    offset = numpy.stack(((numpy.mod(column - start_column, columns) - (width - 1) / 2) * dx, ((height - 1) / 2 - numpy.mod(row - start_row, rows)) * dy), axis=-1)
    source = grid.sources[placement.source]
    bounds = source.bounds
    center = (numpy.asarray(placement.source_center) - (bounds.left, bounds.top)) / (source.step * (1.0, -1.0)) - 0.5
    donor = offset @ placement.jacobian.T / (source.step * (1.0, -1.0)) + center
    integer = numpy.rint(donor)
    donor = numpy.where(abs(donor - integer) <= 8 * numpy.spacing(float(max(source.shape))), integer, donor)
    return donor[..., 1], donor[..., 0]


def _nearest(coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]) -> _Pixels:
    row, column = coordinates
    return numpy.floor(row + 0.5).astype(numpy.intp), numpy.floor(column + 0.5).astype(numpy.intp)


def _interpolate(plane: _Plane, coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]) -> _Plane:
    row, column = coordinates
    (below, left), (above, right) = _corners(coordinates)
    if numpy.array_equal(left, right) and numpy.array_equal(below, above):
        return plane[below, left]
    shape = (*row.shape, *([1] * (plane.ndim - 2)))
    rightward = (column - left).astype(plane.dtype).reshape(shape)
    downward = (row - below).astype(plane.dtype).reshape(shape)
    low = (1.0 - rightward) * plane[below, left] + rightward * plane[below, right]
    high = (1.0 - rightward) * plane[above, left] + rightward * plane[above, right]
    return (1.0 - downward) * low + downward * high


def _corners(coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]) -> tuple[_Pixels, _Pixels]:
    row, column = coordinates
    return (numpy.floor(row).astype(numpy.intp), numpy.floor(column).astype(numpy.intp)), (numpy.ceil(row).astype(numpy.intp), numpy.ceil(column).astype(numpy.intp))


def _gather[T: _Real | _Category](
    output: NDArray[T],
    grid: PatchPlan | _Grid,
    placements: Sequence[Placement],
    ownership: NDArray[numpy.int32],
    pixels: _Pixels,
    sample: Callable[[int, tuple[NDArray[numpy.float64], NDArray[numpy.float64]], Placement], NDArray[T]],
) -> None:
    flat = ownership.ravel()
    assigned = numpy.flatnonzero(flat >= 0)
    ordered = assigned[numpy.argsort(flat[assigned], stable=True)]
    owners = flat[ordered]
    for start, end in pairwise(numpy.append(numpy.flatnonzero(numpy.diff(owners, prepend=-1)), len(owners))):
        placement = placements[owners[start]]
        selected = numpy.unravel_index(ordered[start:end], ownership.shape)
        coordinates = _coordinates(grid, placement, (pixels[0][selected], pixels[1][selected]))
        output[selected] = sample(placement.source, coordinates, placement)


def _unchanged(values: _Plane, _: Placement) -> _Plane:
    return values


def _height(values: _Plane, placement: Placement) -> _Plane:
    return values + placement.datum


def _normal(values: _Plane, placement: Placement) -> _Plane:
    xy = values[..., :2] @ placement.jacobian.astype(values.dtype)
    return numpy.concatenate((xy, values[..., 2:]), axis=-1)


def _axis(values: _Plane, placement: Placement) -> _Plane:
    rotation = placement.jacobian
    return values @ numpy.asarray(rotation @ rotation, dtype=values.dtype)


def _tensor(values: _Plane, placement: Placement) -> _Plane:
    xx, xy, yy = values.T
    rotation = placement.jacobian.astype(values.dtype)
    tensor = numpy.stack((xx, xy, xy, yy), axis=-1).reshape(-1, 2, 2)
    transported = rotation.T @ tensor @ rotation
    return numpy.stack((transported[:, 0, 0], transported[:, 0, 1], transported[:, 1, 1]), axis=-1, dtype=values.dtype)


def _normalized(values: _Plane, fallback: int) -> _Plane:
    for row in values:
        length = numpy.linalg.norm(row, axis=-1, keepdims=True)
        numpy.divide(row, length, out=row, where=length > 0.0)
        row[length[:, 0] == 0.0, fallback] = 1.0
    return values


def _channels(plane: _Plane) -> _Plane:
    return plane[..., None] if plane.ndim == 2 else plane


def _support(exemplar: Exemplar, shape: tuple[int, int], window: _Window) -> NDArray[numpy.bool]:
    valid = numpy.ones(shape, dtype=numpy.bool)
    if exemplar.valid is not None:
        valid &= exemplar.valid[window]
    if exemplar.excluded is not None:
        valid &= ~exemplar.excluded[window]
    for feature in numpy.moveaxis(_channels(exemplar.features)[window], -1, 0):
        valid &= numpy.isfinite(feature)
    if exemplar.height is not None:
        valid &= numpy.isfinite(exemplar.height[window])
    return valid


def _feature_length(samples: _Plane, support: NDArray[numpy.bool], axis: int) -> float:
    extent = samples.shape[axis]
    size = next_fast_len(2 * extent - 1)
    count = max(1, numpy.count_nonzero(support))
    centered = numpy.where(support, samples - numpy.sum(samples, where=support) / count, 0.0)

    def autocorrelation(values: _Plane | NDArray[numpy.bool]) -> _Plane:
        coefficients = rfft(values, n=size, axis=axis)
        return irfft(numpy.sum(abs(coefficients) ** 2, axis=1 - axis), n=size)[:extent]

    pairs = autocorrelation(support)
    energy = autocorrelation(centered)
    lag = next(iter(numpy.flatnonzero(energy[1:] * pairs[0] <= energy[0] * pairs[1:] / math.e)), extent // 4) + 1
    return float(numpy.clip(4 * lag, max(1, extent // 8), max(1, extent // 2)))


def _patch_size(exemplar: Exemplar) -> tuple[float, float]:
    rows, columns = (max(1, size // 128) for size in exemplar.raster.shape)
    window = numpy.s_[::rows, ::columns]
    samples = _channels(exemplar.features)[window][..., 0]
    support = _support(exemplar, samples.shape, window)
    if support.any():
        observed_rows, observed_columns = (numpy.flatnonzero(numpy.any(support, axis=axis)) for axis in (1, 0))
        observed = numpy.s_[observed_rows[0] : observed_rows[-1] + 1, observed_columns[0] : observed_columns[-1] + 1]
        samples, support = samples[observed], support[observed]
    step = exemplar.raster.step
    return _feature_length(samples, support, 1) * columns * float(step[0]), _feature_length(samples, support, 0) * rows * float(step[1])


def _capture(target: Raster, exemplar: Exemplar, stride: int) -> _Capture:
    rows, columns = numpy.maximum(1, numpy.floor((stride * target.step / exemplar.raster.step)[::-1]).astype(numpy.intp))
    window = numpy.s_[::rows, ::columns]
    support = _support(exemplar, exemplar.raster.shape, numpy.s_[:, :])
    channels = _channels(exemplar.features)
    increments = numpy.array((rows, columns), dtype=numpy.intp)
    if rows == columns == 1:
        return _Capture(exemplar=exemplar, valid=support, coarse=channels, stride=increments)
    sigma = (rows * (rows > 1) / 2, columns * (columns > 1) / 2)
    coverage = gaussian_filter(support, sigma, output=numpy.float32, mode="nearest")[window].copy()
    coverage[coverage == 0.0] = 1.0
    features = numpy.stack(
        tuple(gaussian_filter(numpy.where(support, plane, 0.0), sigma, mode="nearest")[window] / coverage for plane in numpy.moveaxis(channels, -1, 0)), axis=-1, dtype=numpy.float32
    )
    return _Capture(exemplar=exemplar, valid=support, coarse=features, stride=increments)


def _normalizers(captures: tuple[_Capture, ...]) -> tuple[NDArray[numpy.float64], float]:
    def variance(population: Iterator[_Plane]) -> NDArray[numpy.float64]:
        moments = tuple((len(block), numpy.mean(block, axis=0, dtype=numpy.float64), numpy.var(block, axis=0, dtype=numpy.float64)) for block in population if len(block))
        if not moments:
            return numpy.array(0.0, dtype=numpy.float64)
        counts, means, variances = map(numpy.asarray, zip(*moments, strict=True))
        center = numpy.average(means, axis=0, weights=counts)
        return numpy.asarray(numpy.average(variances + (means - center) ** 2, axis=0, weights=counts), dtype=numpy.float64)

    scale = numpy.sqrt(variance(block for capture in captures for block in _observations(capture, capture.coarse)))
    height = numpy.asarray(tuple(variance(_observations(capture, field[:: capture.stride[0], :: capture.stride[1]])) for capture in captures if (field := capture.exemplar.height) is not None))
    epsilon = float(numpy.finfo(numpy.float32).eps)
    channels = numpy.ones(captures[0].coarse.shape[-1], dtype=numpy.float64)
    numpy.copyto(channels, scale, where=scale > epsilon)
    relief = float(numpy.sqrt(numpy.median(height))) if height.size else 0.0
    return channels, max(relief, epsilon)


def _observations(capture: _Capture, plane: _Plane) -> Iterator[_Plane]:
    rows, columns = capture.stride
    return (plane[section][capture.valid[::rows, ::columns][section]] for section in _sections(capture.coarse.shape[:2]))


def _positions(grid: _Grid, overlap: float, generator: numpy.random.Generator) -> Iterator[tuple[int, int]]:
    def axis(extent: int, size: int) -> NDArray[numpy.intp]:
        spacing = max(1.0, size * (1.0 - overlap))
        count = math.ceil(extent / spacing)
        jitter = max(0, (size - math.ceil(extent / count)) // 2)
        origins: NDArray[numpy.intp] = numpy.arange(count) * extent // count + generator.integers(extent) + generator.integers(-jitter, jitter + 1, size=count)
        return numpy.remainder(origins, extent, out=origins)

    rows, columns = starmap(axis, zip(grid.target.shape, grid.patch_shape, strict=True))
    return ((int(rows[index // len(columns)]), int(columns[index % len(columns)])) for index in generator.permutation(len(rows) * len(columns)))


def _donors(grid: _Grid, captures: tuple[_Capture, ...]) -> tuple[_Donor, ...]:
    half = (numpy.asarray(grid.patch_shape[::-1]) - 1) * grid.target.step / 2

    def region(index: int, radians: float, capture: _Capture) -> _Donor:
        source = capture.exemplar.raster
        jacobian = _rotation(radians)
        step = source.step * (1.0, -1.0)
        margin = abs(jacobian) @ half / abs(step)
        phase = (jacobian @ (half * (-1.0, 1.0)) / step) % 1.0
        low = numpy.ceil(margin + phase - 1e-8).astype(numpy.intp)
        end = numpy.floor(numpy.asarray(source.shape[::-1]) - 1 + phase - margin + 1e-8).astype(numpy.intp) + 1
        left, top = numpy.maximum(0, low - (phase > 0.5))
        right, bottom = numpy.maximum(0, end - (phase > 0.5))
        eligible = capture.valid[top:bottom, left:right]
        cumulative = numpy.append(0, numpy.cumsum(numpy.count_nonzero(eligible, axis=1)))
        return _Donor(source=index, orientation=radians, phase=phase, first=low, eligible=eligible, cumulative=cumulative)

    return tuple(donor for index, capture in enumerate(captures) for radians in capture.exemplar.orientations if (donor := region(index, radians, capture)).cumulative[-1] > 0)


def _proposals(grid: _Grid, donors: tuple[_Donor, ...], origin: tuple[int, int], generator: numpy.random.Generator, count: int) -> tuple[Placement, ...]:
    def proposed(donor: _Donor) -> Placement:
        ordinal = generator.integers(donor.cumulative[-1])
        row = numpy.searchsorted(donor.cumulative, ordinal, side="right") - 1
        column = numpy.flatnonzero(donor.eligible[row])[ordinal - donor.cumulative[row]]
        source = grid.sources[donor.source]
        center = numpy.asarray((column, row), dtype=numpy.float64) + donor.first - donor.phase + 0.5
        x, y = center * source.step * (1.0, -1.0)
        return Placement(source=donor.source, orientation=donor.orientation, origin=origin, source_center=(float(x) + source.bounds.left, float(y) + source.bounds.top))

    chosen = numpy.concatenate((generator.permutation(len(donors))[:count], generator.integers(len(donors), size=max(0, count - len(donors)))))
    return tuple(dict.fromkeys(proposed(donors[index]) for index in chosen))


def _pixels(grid: _Grid, origin: tuple[int, int], stride: int = 1, margin: int = 0) -> _Pixels:
    rows, columns = (numpy.mod(numpy.arange(start - margin, start + length + margin, stride), extent) for start, length, extent in zip(origin, grid.patch_shape, grid.target.shape, strict=True))
    shape = (len(rows), len(columns))
    return numpy.broadcast_to(rows[:, None], shape), numpy.broadcast_to(columns, shape)


def _observed(capture: _Capture, coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]], *, coarse: bool) -> _Observation:
    row, column = coordinates
    height, width = capture.exemplar.raster.shape
    inside = (row >= 0.0) & (column >= 0.0) & (row <= height - 1) & (column <= width - 1)
    safe = numpy.clip(row, 0.0, height - 1), numpy.clip(column, 0.0, width - 1)
    (below, left), (above, right) = _corners(safe)
    valid = inside & capture.valid[below, left] & capture.valid[below, right] & capture.valid[above, left] & capture.valid[above, right]
    measured = capture.exemplar.height
    values = _interpolate(measured, safe) if measured is not None else numpy.full(row.shape, numpy.nan, dtype=numpy.float32)
    return _Observation(features=_features(capture, safe, coarse=coarse), height=values, valid=valid)


def _features(capture: _Capture, coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]], *, coarse: bool) -> _Plane:
    if coarse:
        row, column = (numpy.clip(axis / stride, 0.0, size - 1) for axis, stride, size in zip(coordinates, capture.stride, capture.coarse.shape[:2], strict=True))
        return _interpolate(capture.coarse, (row, column))
    return _interpolate(_channels(capture.exemplar.features), coordinates)


def _held(grid: _Grid, placements: Sequence[Placement], captures: tuple[_Capture, ...], owner: NDArray[numpy.int32], pixels: _Pixels, *, coarse: bool) -> _Observation:
    features = numpy.zeros((*owner.shape, captures[0].coarse.shape[-1]), dtype=numpy.float32)
    height = numpy.full(owner.shape, numpy.nan, dtype=numpy.float64)
    _gather(features, grid, placements, owner, pixels, lambda source, coordinates, _: _features(captures[source], coordinates, coarse=coarse))

    def metric(source: int, coordinates: tuple[NDArray[numpy.float64], NDArray[numpy.float64]], placement: Placement) -> _Plane:
        measured = captures[source].exemplar.height
        return numpy.full(coordinates[0].shape, numpy.nan, dtype=numpy.float64) if measured is None else _interpolate(measured, coordinates) + placement.datum

    _gather(height, grid, placements, owner, pixels, metric)
    return _Observation(features=features, height=height, valid=owner >= 0)


def _difference(delta: _Plane, support: NDArray[numpy.bool]) -> _Plane:
    def difference(axis: int) -> _Plane:
        values = numpy.moveaxis(delta, axis, 0)
        valid = numpy.moveaxis(support, axis, 0)
        error = numpy.where(valid[1:] & valid[:-1], abs(numpy.diff(values, axis=0)), 0.0)
        return numpy.moveaxis(numpy.concatenate((numpy.zeros_like(values[:1]), error), axis=0), 0, axis)

    return difference(0) + difference(1)


def _mismatch(
    settings: Synthesis, reference: _Observation, candidate: _Observation, guide: _Plane | None, scale: tuple[NDArray[numpy.float64], float], datum: float | None
) -> tuple[float, NDArray[numpy.float32]]:
    channels, height_scale = scale
    shared = reference.valid & candidate.valid
    difference = numpy.where(shared[..., None], (candidate.features - reference.features) / channels, 0.0)
    descriptor = numpy.linalg.norm(difference, axis=-1) / math.sqrt(len(channels))
    measured = shared & numpy.isfinite(reference.height) & numpy.isfinite(candidate.height)
    relief = reference.height - candidate.height
    offset = float(numpy.median(relief[measured])) if datum is None and settings.align_heights and measured.any() else (datum or 0.0)
    signed = numpy.where(measured, (relief - offset) / height_scale, 0.0)
    error = descriptor + _difference(descriptor, shared) + abs(signed) + _difference(signed, measured)
    if guide is not None:
        applicable = candidate.valid[..., None] & numpy.isfinite(guide)
        discrepancy = numpy.where(applicable, (candidate.features - guide) / channels, 0.0)
        error += settings.guide_weight * numpy.linalg.norm(discrepancy, axis=-1) / numpy.sqrt(numpy.maximum(1, applicable.sum(axis=-1)))
    return offset, numpy.asarray(error, dtype=numpy.float32)


def _search(
    settings: Synthesis,
    grid: _Grid,
    placements: Sequence[Placement],
    captures: tuple[_Capture, ...],
    scale: tuple[NDArray[numpy.float64], float],
    ownership: NDArray[numpy.int32],
    guide: _Plane | None,
    candidates: tuple[Placement, ...],
    stride: int,
    used: Mapping[tuple[int, int, int], int],
    *,
    locked: bool,
) -> _Match:
    def rank(choices: tuple[Placement, ...], stride: int, count: int, *, coarse: bool) -> list[_Match]:
        pixels = _pixels(grid, choices[0].origin, stride)
        reference = _held(grid, placements, captures, ownership[pixels], pixels, coarse=coarse)
        desired = _channels(guide)[pixels] if guide is not None else None

        def matched(placement: Placement) -> _Match:
            candidate = _observed(captures[placement.source], _coordinates(grid, placement, pixels), coarse=coarse)
            datum, error = _mismatch(settings, reference, candidate, desired, scale, placement.datum if locked else None)
            gaps = int(numpy.count_nonzero(~reference.valid & ~candidate.valid))
            supported = int(numpy.count_nonzero(candidate.valid))
            loss = float(error.sum(dtype=numpy.float64)) / max(1, supported)
            repetition = settings.reuse * math.log1p(used.get(_reuse_cell(grid, placement), 0))
            missing = 1.0 - supported / candidate.valid.size
            return _Match(placement=msgspec.structs.replace(placement, datum=datum), usable=candidate.valid, error=error, rank=(gaps, loss + repetition + missing))

        return nsmallest(count, map(matched, choices), key=lambda match: match.rank)

    shortlist = tuple(match.placement for match in rank(candidates, stride, min(4, len(candidates)), coarse=True)) if stride > 1 and not locked else candidates
    return rank(shortlist, 1, 1, coarse=False)[0]


def _reuse_cell(grid: _Grid, placement: Placement) -> tuple[int, int, int]:
    source = grid.sources[placement.source]
    width, height = numpy.asarray(grid.patch_shape[::-1]) * grid.target.step / 2
    x, y = placement.source_center
    return placement.source, math.floor((x - source.bounds.left) / width), math.floor((y - source.bounds.bottom) / height)


def _selection(
    settings: Synthesis, match: _Match, held: NDArray[numpy.int32], protected: NDArray[numpy.bool] | None, step: NDArray[numpy.float64], periodic: tuple[bool, bool]
) -> tuple[NDArray[numpy.bool], NDArray[numpy.float32] | None]:
    crop = tuple(numpy.s_[:] if wrap else numpy.s_[1:-1] for wrap in periodic)
    pad = tuple((0, 0) if wrap else (1, 1) for wrap in periodic)
    old = held >= 0
    overlap = old[crop]
    axes = tuple(numpy.arange(extent) for extent in match.usable.shape)
    interior = tuple(numpy.minimum(axis, len(axis) - 1 - axis) >= min((len(axis) - 1) // 2, math.ceil(len(axis) * settings.overlap / 2)) for axis in axes)
    core = interior[0][:, None] & interior[1]
    keep = overlap & ((protected if protected is not None else False) | ~match.usable)
    required = match.usable & ~keep & (~overlap | core)
    fixed = numpy.where(old, -1, -2).astype(numpy.int8)
    fixed[crop] = numpy.select((required, keep, match.usable), (1, -1, 0), default=-2)
    mismatch = numpy.pad(match.error, pad, mode="edge")
    chosen = cut(fixed, mismatch, periodic, max(1, math.ceil(max(match.usable.shape) / 128)))
    kept = ~chosen & old
    if settings.feather == 0.0 or not kept.any():
        return chosen[crop], None
    distance = distance_transform_edt(~kept, sampling=step[::-1])[crop]
    weight = numpy.clip(0.5 * (1.0 - (distance - min(step) / 2) / settings.feather), 0.0, 0.5).astype(numpy.float32)
    return chosen[crop], numpy.where(overlap, weight, 0.0)


def _solve(settings: Synthesis, target: Raster, exemplars: tuple[Exemplar, ...], guide: _Plane | None, locks: Mapping[int, Placement], protected: NDArray[numpy.bool] | None) -> Outcome[PatchPlan]:
    if not exemplars:
        return Error(Fault.of(Reason.ABSENT, Synthesis, member="registered exemplar"))
    extent = numpy.median(tuple(map(_patch_size, exemplars)), axis=0) if settings.patch is None else numpy.asarray(settings.patch)
    height, width = map(int, numpy.clip(numpy.rint((extent / target.step)[::-1]), 1, numpy.maximum(1, numpy.asarray(target.shape) - 1)))
    grid = _Grid(target=target, sources=tuple(exemplar.raster for exemplar in exemplars), patch_shape=(height, width))
    stride = max(1, min(height, width) // 16)
    captures = tuple(_capture(target, exemplar, stride) for exemplar in exemplars)
    scale = _normalizers(captures)
    donors = _donors(grid, captures)
    if not donors:
        return Error(Fault.of(Reason.UNMET, Synthesis, member="exemplar coverage for the metric patch"))

    ownership = numpy.full(target.shape, -1, dtype=numpy.int32)
    previous = numpy.full_like(ownership, -1) if settings.feather > 0.0 else None
    weights = numpy.zeros(target.shape, dtype=numpy.float32) if settings.feather > 0.0 else None
    stream = content_hash(Synthesis)
    generator = rng(stream, settings.seed)
    used: dict[tuple[int, int, int], int] = {}
    placements: list[Placement] = []
    periodic = height == target.shape[0], width == target.shape[1]
    halo = tuple(numpy.s_[1:-1] if wrap else numpy.s_[:] for wrap in periodic)

    for index, origin in enumerate(_positions(grid, settings.overlap, generator)):
        locked = locks.get(index)
        candidates = (locked,) if locked is not None else _proposals(grid, donors, origin, rng(stream, settings.seed, index), settings.proposals)
        match = _search(settings, grid, placements, captures, scale, ownership, guide, candidates, stride, used, locked=locked is not None)
        position = match.placement.origin
        pixels = _pixels(grid, position)
        held = ownership[_pixels(grid, position, margin=1)][halo]
        selection, blend = _selection(settings, match, held, protected[pixels] if protected is not None else None, target.step, periodic)
        selected = pixels[0][selection], pixels[1][selection]
        if previous is not None and weights is not None:
            previous[selected] = ownership[selected]
            weights[selected] = 0.0 if blend is None else blend[selection]
        ownership[selected] = index
        placements.append(match.placement)
        cell = _reuse_cell(grid, match.placement)
        used[cell] = used.get(cell, 0) + int(selection.any())

    if (ownership < 0).any():
        return Error(Fault.of(Reason.UNMET, Synthesis, int(numpy.count_nonzero(ownership < 0)), member="observed donors for all target texels"))
    return Ok(PatchPlan(target=target, sources=grid.sources, patch_shape=grid.patch_shape, placements=tuple(placements), ownership=ownership, previous=previous, weights=weights))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "PatchPlan", "Placement", "Synthesis"]
