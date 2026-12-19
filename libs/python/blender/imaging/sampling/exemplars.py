"""Registered example-based synthesis on a metric periodic chart."""

from collections import defaultdict
from collections.abc import Callable, Iterator, Mapping, Sequence
from functools import cache
from heapq import nsmallest
from itertools import pairwise
import math

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft, next_fast_len, rfft
from scipy.ndimage import distance_transform_edt
from scipy.sparse import coo_array
from scipy.sparse.csgraph import connected_components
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
type _Coordinates = tuple[NDArray[numpy.float64], NDArray[numpy.float64]]
type _Transfer = Callable[[_Plane, Placement], _Plane]
type _Seam = tuple[int, _Indices, NDArray[numpy.float32]]
type _Match = tuple[Placement, _Mask, _Plane, _Plane, _Phase, tuple[int, float]]

# --- [MODELS] ---------------------------------------------------------------------------


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Metric capture with comparable descriptors, signed meter relief, phase IDs and double-angle tangent axes.

    Validity describes common registered support. Negative phases and zero-length axes carry no classification.
    """

    raster: Raster
    features: _Plane
    height: _Plane | None = None
    phase: _Phase | None = None
    axes: _Plane | None = None
    valid: _Mask | None = None
    excluded: _Mask | None = None
    orientations: tuple[float, ...] = (0.0,)
    weight: NonNegative = 1.0


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Rigid correspondence centered on a metric donor point and a top-first target rectangle."""

    source: int
    source_center: tuple[float, float]
    origin: tuple[int, int]
    orientation: float = 0.0
    datum: float = 0.0
    shape: tuple[Count, Count] | None = None

    @property
    def jacobian(self) -> NDArray[numpy.float64]:
        """Destination-to-source derivative in metric XY axes."""
        cosine, sine = math.cos(self.orientation), math.sin(self.orientation)
        return numpy.array(((cosine, sine), (-sine, cosine)))


class PatchPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Periodic correspondence with one owner and any number of compatible feather contributors per texel."""

    target: Raster
    sources: tuple[Raster, ...]
    patch_shape: tuple[int, int]
    placements: tuple[Placement, ...]
    ownership: _Phase
    _primary: tuple[_Indices, ...] = ()
    _seams: tuple[_Seam, ...] = ()
    _normalization: NDArray[numpy.float32] | None = None

    def apply(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders registered continuous maps such as linear reflectance or lobe widths."""
        return self._render(planes, lambda values, _: values, out)

    def heights(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders signed metric height with the jointly aligned donor datums."""
        return self._render(planes, lambda values, placement: values + placement.datum, out)

    def slopes(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders signed XY covectors such as residual slope in the target metric basis."""
        return self._render(planes, _covectors, out)

    def normals(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders independent XYZ normals in the target chart basis as unit directions."""
        return self._render(planes, lambda values, place: numpy.concatenate((_covectors(values[..., :2], place), values[..., 2:]), axis=-1), out, unit_axis=2)

    def axes(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders unit double-angle XY tangent axes; unresolved axes retain zero length."""
        return self._render(planes, _rotate_axes, out, unit_axis=0)

    def tensors(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders symmetric metric XY tensors packed as XX, XY, YY."""

        def transport(values: _Plane, placement: Placement) -> _Plane:
            rotation = placement.jacobian.astype(values.dtype)
            moved = rotation.T @ values[..., ((0, 1), (1, 2))] @ rotation
            return moved[..., (0, 0, 1), (0, 1, 1)]

        return self._render(planes, transport, out)

    def ids[T: _Category](self, planes: tuple[NDArray[T], ...], *, out: NDArray[T] | None = None) -> NDArray[T]:
        """Renders dominant footprint categories from the owning donor, retaining the ID dtype."""
        output = numpy.zeros((*self.target.shape, *planes[0].shape[2:]), dtype=planes[0].dtype) if out is None else out
        for placement, indices in zip(self.placements, self._primary, strict=True):
            offsets = _offsets(self, placement)
            plane = planes[placement.source]
            for pixels in _chunks(indices, self.target.shape, len(offsets)):
                output[pixels] = _dominant(plane, _coordinates(self, placement, pixels), offsets)
        return output

    def _render(self, planes: tuple[_Plane, ...], transfer: _Transfer, out: _Plane | None, *, unit_axis: int | None = None) -> _Plane:
        dtype = numpy.result_type(*(plane.dtype for plane in planes))
        output = numpy.full((*self.target.shape, *planes[0].shape[2:]), numpy.nan, dtype=dtype) if out is None else out
        output[self.ownership < 0] = numpy.nan
        dimensions = output.ndim - 2
        normalization = self._normalization

        def contributions(placement: Placement, indices: _Indices) -> Iterator[tuple[_Pixels, _Plane]]:
            offsets = _offsets(self, placement)
            for pixels in _chunks(indices, self.target.shape, len(offsets)):
                yield pixels, transfer(_filtered(planes[placement.source], _coordinates(self, placement, pixels), offsets), placement)

        for placement, indices in zip(self.placements, self._primary, strict=True):
            for pixels, values in contributions(placement, indices):
                output[pixels] = values if normalization is None else values * _extend(normalization[pixels], dimensions)
        for index, indices, weights in self._seams:
            placement = self.placements[index]
            start = 0
            for pixels, values in contributions(placement, indices):
                end = start + len(values)
                output[pixels] += values * _extend(weights[start:end], dimensions)
                start = end
        if unit_axis is not None:
            length = numpy.linalg.norm(output, axis=-1, keepdims=True)
            numpy.divide(output, length, out=output, where=length > numpy.finfo(output.dtype).eps)
            if unit_axis == 2:
                numpy.copyto(output, numpy.array((0.0, 0.0, 1.0), dtype=output.dtype), where=length <= numpy.finfo(output.dtype).eps)
        return output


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
        """Places authored anchors before filling, respecting target support, phases, descriptors and tangent flow."""
        return _solve(self, target, exemplars, guide, axes, phase, mask, anchors, locks or {}, protected)


class _Capture(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    source: Exemplar
    features: _Plane
    support: _Mask
    missing: NDArray[numpy.int32] | None


# --- [SAMPLING] -------------------------------------------------------------------------


def _extend[T: numpy.intp | numpy.float32 | numpy.float64](values: NDArray[T], dimensions: int) -> NDArray[T]:
    return values.reshape((*values.shape, *((1,) * dimensions)))


def _covectors(values: _Plane, placement: Placement) -> _Plane:
    return values @ placement.jacobian.astype(values.dtype)


def _rotate_axes(values: _Plane, placement: Placement) -> _Plane:
    rotation = placement.jacobian.astype(values.dtype)
    return values @ (rotation @ rotation)


def _chunks(indices: _Indices, shape: tuple[int, int], taps: int) -> Iterator[_Pixels]:
    capacity = max(1, 2**17 // taps)
    for start in range(0, len(indices), capacity):
        row, column = numpy.unravel_index(indices[start : start + capacity], shape)
        yield row, column


def _coordinates(grid: PatchPlan, placement: Placement, pixels: _Pixels) -> _Coordinates:
    bounds = grid.sources[placement.source]
    shape = numpy.asarray(grid.target.shape)
    half = (numpy.asarray(placement.shape or grid.patch_shape) - 1) / 2
    local = (numpy.stack(pixels, axis=-1) - placement.origin - half + shape / 2) % shape - shape / 2
    metric = local[..., ::-1] * grid.target.step * (1.0, -1.0)
    center = numpy.asarray(placement.source_center) - (bounds.bounds.left, bounds.bounds.top)
    donor = (metric @ placement.jacobian.T + center) / (bounds.step * (1.0, -1.0)) - 0.5
    integer = numpy.rint(donor)
    donor = numpy.where(abs(donor - integer) <= 8 * numpy.spacing(float(max(bounds.shape))), integer, donor)
    return donor[..., 1], donor[..., 0]


def _offsets(grid: PatchPlan, placement: Placement) -> NDArray[numpy.float64]:
    source = grid.sources[placement.source]
    basis = placement.jacobian * (grid.target.step * (1.0, -1.0))
    footprint = (basis / (source.step * (1.0, -1.0))[:, None])[::-1, ::-1]
    count = numpy.maximum(1, numpy.ceil(numpy.linalg.norm(footprint, axis=0) - 8 * numpy.spacing(1.0)).astype(numpy.intp))
    coverage = tuple((numpy.arange(length) + 0.5) / length - 0.5 for length in count)
    return numpy.stack(numpy.meshgrid(*coverage, indexing="ij"), axis=-1).reshape(-1, 2) @ footprint.T


def _nearest(row: NDArray[numpy.float64], column: NDArray[numpy.float64]) -> _Pixels:
    return numpy.floor(row + 0.5).astype(numpy.intp), numpy.floor(column + 0.5).astype(numpy.intp)


def _taps(coordinates: _Coordinates, offsets: NDArray[numpy.float64], shape: tuple[int, ...]) -> _Coordinates:
    row, column = coordinates
    y = numpy.clip(row + _extend(offsets[:, 0], row.ndim), 0, shape[0] - 1)
    x = numpy.clip(column + _extend(offsets[:, 1], column.ndim), 0, shape[1] - 1)
    return y, x


def _dominant[T: _Category](plane: NDArray[T], coordinates: _Coordinates, offsets: NDArray[numpy.float64]) -> NDArray[T]:
    row, column = coordinates
    center = plane[_nearest(numpy.clip(row, 0, plane.shape[0] - 1), numpy.clip(column, 0, plane.shape[1] - 1))]
    if len(offsets) == 1:
        return center
    values = plane[_nearest(*_taps(coordinates, offsets, plane.shape))]
    values.sort(axis=0)
    ordinal = _extend(numpy.arange(len(values)), values.ndim - 1)
    changes = numpy.concatenate((numpy.ones_like(values[:1], dtype=numpy.bool), values[1:] != values[:-1]))
    counts = ordinal - numpy.maximum.accumulate(numpy.where(changes, ordinal, 0), axis=0) + 1
    mode = numpy.argmax(counts, axis=0, keepdims=True)
    preferred = numpy.max(numpy.where(values == center, counts, 0), axis=0) == numpy.max(counts, axis=0)
    return numpy.where(preferred, center, numpy.take_along_axis(values, mode, axis=0)[0])


def _filtered(plane: _Plane, coordinates: _Coordinates, offsets: NDArray[numpy.float64]) -> _Plane:
    row, column = coordinates

    def translated(top: NDArray[numpy.float64], left: NDArray[numpy.float64]) -> _Plane:
        a, b = numpy.floor(top).astype(numpy.intp), numpy.floor(left).astype(numpy.intp)
        c, d = numpy.ceil(top).astype(numpy.intp), numpy.ceil(left).astype(numpy.intp)
        u, v = (_extend((position - base).astype(plane.dtype), plane.ndim - 2) for position, base in ((left, b), (top, a)))
        return ((1 - u) * plane[a, b] + u * plane[a, d]) * (1 - v) + ((1 - u) * plane[c, b] + u * plane[c, d]) * v

    if len(offsets) == 1:
        return translated(numpy.clip(row, 0, plane.shape[0] - 1), numpy.clip(column, 0, plane.shape[1] - 1))
    capacity = max(1, 2**17 // max(1, row.size))
    total = numpy.zeros((*row.shape, *plane.shape[2:]), dtype=plane.dtype)
    for start in range(0, len(offsets), capacity):
        total += translated(*_taps(coordinates, offsets[start : start + capacity], plane.shape)).sum(axis=0)
    return numpy.divide(total, len(offsets), out=total)


def _capture(source: Exemplar) -> _Capture:
    features = source.features.reshape((*source.raster.shape, -1))
    valid = numpy.isfinite(features).all(axis=-1) & (source.valid if source.valid is not None else True) & (~source.excluded if source.excluded is not None else True)
    missing = None if valid.all() else numpy.pad(~valid, ((1, 0), (1, 0))).cumsum(axis=0, dtype=numpy.int32).cumsum(axis=1, dtype=numpy.int32)
    return _Capture(source=source, features=features, support=valid, missing=missing)


def _support(capture: _Capture, positions: _Coordinates, offsets: NDArray[numpy.float64]) -> _Mask:
    lower, upper = offsets.min(axis=0), offsets.max(axis=0)
    height, width = capture.source.raster.shape
    tolerance = 8 * numpy.spacing(float(max(height, width)))
    row, column = positions
    a, b = row + lower[0], column + lower[1]
    c, d = row + upper[0], column + upper[1]
    inside = numpy.asarray((a >= -tolerance) & (b >= -tolerance) & (c <= height - 1 + tolerance) & (d <= width - 1 + tolerance), dtype=numpy.bool)
    if (area := capture.missing) is None:
        return inside
    top = numpy.floor(numpy.clip(a + tolerance, 0, height - 1)).astype(numpy.intp)
    left = numpy.floor(numpy.clip(b + tolerance, 0, width - 1)).astype(numpy.intp)
    bottom = numpy.ceil(numpy.clip(c - tolerance, 0, height - 1)).astype(numpy.intp) + 1
    right = numpy.ceil(numpy.clip(d - tolerance, 0, width - 1)).astype(numpy.intp) + 1
    inside &= area[bottom, right] + area[top, left] == area[bottom, left] + area[top, right]
    return inside


def _observe(grid: PatchPlan, captures: tuple[_Capture, ...], placement: Placement, pixels: _Pixels) -> tuple[_Plane, _Plane, _Plane, _Phase, _Mask]:
    capture = captures[placement.source]
    source = capture.source
    point = _coordinates(grid, placement, pixels)
    offsets = _offsets(grid, placement)
    valid = _support(capture, point, offsets)
    phases = numpy.full(valid.shape, -1, dtype=numpy.int32) if source.phase is None else _dominant(source.phase, point, offsets)
    return (
        _filtered(capture.features, point, offsets),
        _filtered(source.height, point, offsets) + placement.datum if source.height is not None else numpy.full(valid.shape, numpy.nan, dtype=numpy.float32),
        _rotate_axes(_filtered(source.axes, point, offsets), placement) if source.axes is not None else numpy.zeros((*valid.shape, 2), dtype=numpy.float32),
        phases,
        valid,
    )


def _groups(owners: _Phase) -> Iterator[tuple[int, _Indices]]:
    flat = owners.ravel()
    active = numpy.flatnonzero(flat >= 0)
    order = active[numpy.argsort(flat[active], stable=True)]
    owner = flat[order]
    return ((int(owner[start]), order[start:end]) for start, end in pairwise(numpy.append(numpy.flatnonzero(numpy.diff(owner, prepend=-1)), len(owner))))


# --- [PLACEMENT] ------------------------------------------------------------------------


def _extent(capture: _Capture) -> NDArray[numpy.float64]:
    raster = capture.source.raster
    step = numpy.maximum(1, numpy.asarray(raster.shape) // 128)
    sampled = numpy.s_[:: step[0], :: step[1]]
    valid = capture.support[sampled]
    values = capture.features[sampled]
    if capture.source.height is not None:
        relief = capture.source.height[sampled][..., None]
        values = numpy.concatenate((values, relief), axis=-1)
    finite = valid[..., None] & numpy.isfinite(values)
    measured = numpy.where(finite, values, 0.0)
    size = numpy.maximum(1, finite.sum(axis=(0, 1)))
    centered = numpy.where(finite, measured - measured.sum(axis=(0, 1)) / size, 0.0)
    normalized = centered / numpy.maximum(numpy.sqrt((centered**2).sum(axis=(0, 1)) / size), numpy.finfo(numpy.float32).eps)

    def length(axis: int) -> float:
        count = valid.shape[axis]
        supported = numpy.flatnonzero(numpy.any(valid, axis=1 - axis))
        extent = int(numpy.ptp(supported)) + 1 if len(supported) else 1
        transform = next_fast_len(2 * count - 1, real=True)
        pairs = irfft(numpy.sum(abs(rfft(finite, n=transform, axis=axis)) ** 2, axis=(1 - axis, 2)), n=transform)[:count]
        energy = irfft(numpy.sum(abs(rfft(normalized, n=transform, axis=axis)) ** 2, axis=(1 - axis, 2)), n=transform)[:count]
        crossing = numpy.flatnonzero((energy[1:] * pairs[0] <= energy[0] * pairs[1:] / math.e) & (pairs[1:] >= pairs[0] / 4))
        lag = next(iter(crossing), extent // 4) + 1
        return float(numpy.clip(4 * lag, max(1, extent // 8), max(1, extent // 2)))

    return numpy.asarray(raster.step * step[::-1] * (length(1), length(0)), dtype=numpy.float64)


def _positions(grid: PatchPlan, overlap: float, generator: numpy.random.Generator) -> Iterator[tuple[int, int]]:
    shape, patch = numpy.asarray(grid.target.shape), numpy.asarray(grid.patch_shape)
    counts = numpy.ceil(shape / numpy.maximum(1.0, patch * (1.0 - overlap))).astype(numpy.intp)
    cells = numpy.indices(tuple(counts), dtype=numpy.intp).reshape(2, -1).T
    start = cells * shape // counts
    excess = patch - ((cells + 1) * shape // counts - start)
    margin = excess // 3
    origins = (start - margin - generator.integers(excess - 2 * margin + 1) + generator.integers(shape)) % shape
    return iter(dict.fromkeys((int(row), int(column)) for row, column in generator.permutation(origins)))


def _donors(grid: PatchPlan, captures: tuple[_Capture, ...]) -> tuple[tuple[Placement, _Indices, tuple[float, float], float], ...]:
    box = (numpy.asarray(grid.patch_shape[::-1]) - 1) * grid.target.step / 2

    def region(index: int, angle: float, capture: _Capture) -> tuple[Placement, _Indices, tuple[float, float], float]:
        raster = capture.source.raster
        place = Placement(source=index, origin=(0, 0), source_center=(0.0, 0.0), orientation=angle)
        signed_step = raster.step * (1.0, -1.0)
        phase = -(place.jacobian @ (box * (-1.0, 1.0))) / signed_step
        phase -= numpy.rint(phase)
        radius = (abs(place.jacobian) @ box / raster.step)[::-1] + abs(_offsets(grid, place)).max(axis=0)
        stride = numpy.maximum(1, numpy.asarray(raster.shape) // 256)
        rows, columns = numpy.nonzero(capture.support[:: stride[0], :: stride[1]])
        center = rows * stride[0], columns * stride[1]
        candidates = numpy.ravel_multi_index(center, raster.shape)
        coordinates = center[0] + phase[1], center[1] + phase[0]
        complete = candidates[_support(capture, coordinates, numpy.stack((-radius, radius)))]
        eligible = complete if len(complete) else candidates
        weight = len(eligible) * float(numpy.prod(raster.step * stride[::-1])) * capture.source.weight / len(set(capture.source.orientations))
        return place, eligible, (float(phase[0]), float(phase[1])), weight

    return tuple(value for index, capture in enumerate(captures) for angle in dict.fromkeys(capture.source.orientations) if (value := region(index, angle, capture))[-1] > 0)


def _pixels(grid: PatchPlan, origin: tuple[int, int], shape: tuple[int, int], stride: int = 1, halo: tuple[int, int] = (0, 0)) -> _Pixels:
    rows, columns = (numpy.mod(numpy.arange(start - rim, start + length + rim, stride), extent) for start, length, extent, rim in zip(origin, shape, grid.target.shape, halo, strict=True))
    return numpy.broadcast_arrays(rows[:, None], columns)


def _continue(grid: PatchPlan, placement: Placement, origin: tuple[int, int]) -> Placement:
    shape = numpy.asarray(grid.target.shape)
    displacement = numpy.asarray(origin) - placement.origin + (numpy.asarray(grid.patch_shape) - (placement.shape or grid.patch_shape)) / 2
    detail = ((displacement + shape / 2) % shape - shape / 2)[::-1] * (1.0, -1.0) * grid.target.step
    x, y = numpy.asarray(placement.source_center) + placement.jacobian @ detail
    return msgspec.structs.replace(placement, origin=origin, source_center=(float(x), float(y)), shape=None)


def _reuse(grid: PatchPlan, placement: Placement) -> tuple[int, int, int]:
    x, y = numpy.floor(numpy.asarray(placement.source_center) / (numpy.asarray(grid.patch_shape[::-1]) * grid.target.step / 2))
    return placement.source, int(x), int(y)


def _angle(left: _Plane, right: _Plane) -> _Plane:
    clean_left, clean_right = (numpy.where(numpy.isfinite(values), values, 0.0) for values in (left, right))
    a, b = (numpy.linalg.norm(values, axis=-1, keepdims=True) for values in (clean_left, clean_right))
    weight = numpy.maximum(numpy.maximum(a, b), numpy.finfo(numpy.float32).eps)
    mismatch = numpy.asarray(numpy.linalg.vector_norm(clean_left * (b / weight) - clean_right * (a / weight), axis=-1), dtype=numpy.float64)
    uncovered = numpy.not_equal(numpy.equal(a[..., 0], 0.0), numpy.equal(b[..., 0], 0.0))
    mismatch += numpy.where(uncovered, 0.5 * weight[..., 0], 0.0)
    return mismatch


def _rank(
    settings: Synthesis,
    grid: PatchPlan,
    captures: tuple[_Capture, ...],
    placements: Sequence[Placement],
    candidates: tuple[Placement, ...],
    scale: _Plane,
    usage: Mapping[tuple[int, int, int], float],
    guide: _Plane,
    flow: _Plane,
    phase: _Phase,
    active: _Mask,
    stride: int,
    *,
    locked: bool = False,
) -> _Match:
    def shortlist(choices: tuple[Placement, ...], pitch: int, count: int) -> list[_Match]:
        pixels = _pixels(grid, choices[0].origin, choices[0].shape or grid.patch_shape, pitch)
        owners = grid.ownership[pixels]
        held = owners >= 0
        feature = numpy.zeros((*owners.shape, len(scale) - 1), dtype=numpy.float32)
        height = numpy.full(owners.shape, numpy.nan)
        axes = numpy.zeros((*owners.shape, 2), dtype=numpy.float32)
        phases = numpy.full(owners.shape, -1, dtype=numpy.int32)
        for index, indices in _groups(owners):
            rows, columns = numpy.unravel_index(indices, owners.shape)
            selected = rows, columns
            feature[selected], height[selected], axes[selected], phases[selected], _ = _observe(grid, captures, placements[index], (pixels[0][selected], pixels[1][selected]))
        want, direction, required, requested = guide[pixels], flow[pixels], phase[pixels], active[pixels]
        measured = numpy.isfinite(want)
        samples = numpy.sqrt(numpy.maximum(1, measured.sum(axis=-1)))
        old = numpy.linalg.norm(numpy.where(measured & held[..., None], (feature - want) / scale[:-1], 0.0), axis=-1) / samples
        old += _angle(axes, direction) * numpy.any(direction, axis=-1)

        def proposed(place: Placement) -> _Match:
            observed, relief, orientation, identities, support = _observe(grid, captures, place, pixels)
            compatible = (required < 0) | (required == identities)
            same = (phases == identities) | (phases < 0) | (identities < 0)
            valid = requested & support & compatible & same
            shared = held & valid
            known = shared & numpy.isfinite(height) & numpy.isfinite(relief)
            difference = height - relief
            adjustment = float(numpy.median(difference[known])) if settings.align_heights and not locked and known.any() else 0.0
            descriptor = numpy.where(shared[..., None], (observed - feature) / scale[:-1], 0.0)
            delta = numpy.where(known, (difference - adjustment) / scale[-1], 0.0)
            error = numpy.linalg.norm(descriptor, axis=-1) / math.sqrt(len(scale) - 1) + abs(delta)
            error += numpy.where(shared, _angle(axes, orientation) + 0.25 * (phases != identities), 0.0)
            for axis, spacing in enumerate(grid.target.step[::-1]):
                covered, leveled = (numpy.moveaxis(mask, axis, 0) for mask in (shared, known))
                texture = numpy.linalg.norm(numpy.diff(numpy.moveaxis(descriptor, axis, 0), axis=0), axis=-1) / math.sqrt(len(scale) - 1)
                relief_slope = abs(numpy.diff(numpy.moveaxis(delta, axis, 0), axis=0)) * (leveled[:-1] & leveled[1:])
                edge = (texture + relief_slope) * (covered[:-1] & covered[1:]) * min(grid.target.step) / (2 * pitch * spacing)
                before, after = (numpy.moveaxis(error, axis, 0)[section] for section in (numpy.s_[:-1], numpy.s_[1:]))
                before += edge
                after += edge
            new = numpy.linalg.norm(numpy.where(measured & valid[..., None], (observed - want) / scale[:-1], 0.0), axis=-1) / samples
            new += _angle(orientation, direction) * numpy.any(direction, axis=-1) * valid
            preference = (new - old) * settings.guide_weight
            repeated = settings.reuse * math.log1p(usage.get(_reuse(grid, place), 0.0))
            loss = float(error.sum()) / max(1, int(shared.sum())) + settings.guide_weight * float(new.sum()) / max(1, int(valid.sum())) + repeated
            gaps = int(numpy.count_nonzero(requested & ~held & ~valid))
            return msgspec.structs.replace(place, datum=place.datum + adjustment), valid, error, preference, identities, (gaps, loss)

        return nsmallest(count, map(proposed, choices), key=lambda entry: entry[-1])

    choices = tuple(entry[0] for entry in shortlist(candidates, stride, 4)) if stride > 1 and len(candidates) > 4 else candidates
    return shortlist(choices, 1, 1)[0]


# --- [SYNTHESIS] ------------------------------------------------------------------------


def _correspondence(grid: PatchPlan, captures: tuple[_Capture, ...], placements: list[Placement], identities: _Phase, pinned: _Mask, feather: float) -> PatchPlan:
    grid.ownership.setflags(write=False)
    indexed = dict(_groups(grid.ownership))
    empty = numpy.empty(0, dtype=numpy.intp)
    primary = tuple(indexed.get(index, empty) for index in range(len(placements)))
    if feather == 0.0:
        return msgspec.structs.replace(grid, placements=tuple(placements), _primary=primary)

    def contributors() -> Iterator[_Seam]:
        halo = tuple(map(int, numpy.ceil(feather / grid.target.step[::-1]) + 1))
        for index, place in enumerate(placements):
            if not len(primary[index]):
                continue
            shape = place.shape or grid.patch_shape
            pixels = _pixels(grid, place.origin, shape, halo=halo)
            nearest = grid.ownership[pixels]
            distance = distance_transform_edt(nearest != index, sampling=grid.target.step[::-1])
            ramp = numpy.clip(1 - (distance - min(grid.target.step) / 2) / feather, 0.0, 1.0)
            candidate = (ramp > 0.0) & (nearest >= 0) & (nearest != index) & ~pinned[pixels]
            selected = pixels[0][candidate], pixels[1][candidate]
            capture = captures[place.source]
            mapped = _coordinates(grid, place, selected)
            offsets = _offsets(grid, place)
            valid = _support(capture, mapped, offsets)
            donor = capture.source.phase
            wanted = identities[selected]
            compatible = wanted < 0 if donor is None else wanted == _dominant(donor, mapped, offsets)
            selected = selected[0][valid & compatible], selected[1][valid & compatible]
            at = numpy.ravel_multi_index(selected, grid.target.shape)
            weight = ramp[candidate][valid & compatible].astype(numpy.float32)
            weight = weight**2 * (3 - 2 * weight)
            if any(length > extent for length, extent in zip(nearest.shape, grid.target.shape, strict=True)):
                at, inverse = numpy.unique(at, return_inverse=True)
                merged = numpy.zeros(len(at), dtype=numpy.float32)
                numpy.maximum.at(merged, inverse, weight)
                weight = merged
            if len(at):
                yield index, at, weight

    seams = tuple(contributors())
    mass = numpy.ones(grid.ownership.size, dtype=numpy.float32)
    for _, indices, weights in seams:
        mass[indices] += weights
    return msgspec.structs.replace(
        grid,
        placements=tuple(placements),
        _primary=primary,
        _seams=tuple((index, indices, weights / mass[indices]) for index, indices, weights in seams),
        _normalization=numpy.reciprocal(mass).reshape(grid.target.shape),
    )


def _level(grid: PatchPlan, captures: tuple[_Capture, ...], placements: list[Placement], identities: _Phase, fixed: set[int]) -> list[Placement]:
    owner = grid.ownership

    def boundaries(axis: int) -> tuple[_Phase, _Phase, _Indices, _Indices]:
        neighbor = numpy.roll(owner, -1, axis=axis)
        compatible = identities == numpy.roll(identities, -1, axis=axis)
        crossed = (owner >= 0) & (neighbor >= 0) & (owner != neighbor) & compatible
        row, column = crossed.nonzero()
        other = (row + (axis == 0)) % owner.shape[0], (column + (axis == 1)) % owner.shape[1]
        positions = (row, column)
        return owner[positions], neighbor[positions], numpy.ravel_multi_index(positions, owner.shape), numpy.ravel_multi_index(other, owner.shape)

    left, right, first, second = (numpy.concatenate(parts) for parts in zip(*(boundaries(axis) for axis in (0, 1)), strict=True))
    a, b = numpy.minimum(left, right), numpy.maximum(left, right)
    order = numpy.lexsort((b, a))
    a, b, first, second = (values[order] for values in (a, b, first, second))
    splits = numpy.flatnonzero((numpy.diff(a, prepend=-1) != 0) | (numpy.diff(b, prepend=-1) != 0))

    def equations() -> Iterator[tuple[int, int, float, float]]:
        for start, end in pairwise(numpy.append(splits, len(a))):
            pair = int(a[start]), int(b[start])
            pixels = numpy.unravel_index(numpy.concatenate((first[start:end], second[start:end])), owner.shape)
            places = tuple(placements[index] for index in pair)
            if any(captures[place.source].source.height is None for place in places):
                continue
            observed = tuple(_observe(grid, captures, place, pixels) for place in places)
            left, right = observed
            known = left[-1] & right[-1] & (left[3] == right[3]) & numpy.isfinite(left[1]) & numpy.isfinite(right[1])
            delta = (left[1] - right[1])[known]
            if len(delta):
                yield *pair, float(numpy.median(delta)), math.sqrt(len(delta))

    pairs = tuple(equations())
    if not pairs:
        return placements
    start, end, offset, weight = zip(*pairs, strict=True)
    count = len(placements)
    graph = coo_array((numpy.ones(len(pairs)), (start, end)), shape=(count, count)).tocsr()
    components, labels = connected_components(graph, directed=False)
    roots = numpy.full(components, count, dtype=numpy.intp)
    numpy.minimum.at(roots, labels, numpy.arange(count))
    rooted = numpy.isin(labels[roots], labels[list(fixed)])
    anchored = numpy.ones(count, dtype=numpy.bool)
    anchored[roots[~rooted]] = False
    anchored[list(fixed)] = False
    constraints = numpy.arange(len(pairs), dtype=numpy.intp)
    matrix = coo_array((numpy.r_[-numpy.asarray(weight), weight], (numpy.tile(constraints, 2), numpy.r_[start, end])), shape=(len(pairs), count)).tocsr()
    correction = numpy.zeros(count)
    correction[anchored] = lsmr(matrix[:, anchored], numpy.asarray(offset) * weight, atol=1e-10, btol=1e-10)[0]
    return [msgspec.structs.replace(place, datum=place.datum + float(delta)) for place, delta in zip(placements, correction, strict=True)]


def _solve(
    settings: Synthesis,
    target: Raster,
    exemplars: tuple[Exemplar, ...],
    guide: _Plane | None,
    axes: _Plane | None,
    phase: _Phase | None,
    mask: _Mask | None,
    anchors: Sequence[tuple[Placement, _Mask]],
    locks: Mapping[int, Placement],
    protected: _Mask | None,
) -> Outcome[PatchPlan]:
    if not exemplars:
        return Error(Fault.of(Reason.ABSENT, Synthesis, member="registered exemplar"))
    captures = tuple(map(_capture, exemplars))
    extent = numpy.median(tuple(map(_extent, captures)), axis=0) if settings.patch is None else numpy.asarray(settings.patch)
    shape = tuple(map(int, numpy.clip(numpy.rint((extent / target.step)[::-1]), 1, numpy.asarray(target.shape))))
    height, width = shape
    ownership = numpy.full(target.shape, -1, dtype=numpy.int32)
    grid = PatchPlan(target=target, sources=tuple(source.raster for source in exemplars), patch_shape=(height, width), placements=(), ownership=ownership)
    active = numpy.broadcast_to(array=True, shape=target.shape) if mask is None else mask
    requested = numpy.broadcast_to(-1, target.shape) if phase is None else phase
    pinned = numpy.zeros(target.shape, dtype=numpy.bool)
    protected = numpy.broadcast_to(array=False, shape=target.shape) if protected is None else protected
    identities = numpy.full_like(ownership, -1)
    channels = captures[0].features.shape[-1]
    descriptors = numpy.broadcast_to(numpy.float32(numpy.nan), (*target.shape, channels)) if guide is None else guide.reshape((*target.shape, channels))
    directions = numpy.broadcast_to(numpy.float32(0), (*target.shape, 2)) if axes is None else numpy.where(numpy.isfinite(axes), axes, 0.0)
    stride = max(1, min(height, width) // 20)
    donor_regions = _donors(grid, captures)
    probabilities = numpy.asarray(tuple(region[-1] for region in donor_regions))
    probabilities /= max(probabilities.sum(), numpy.finfo(numpy.float64).tiny)
    stream = content_hash(Synthesis)
    placements: list[Placement] = []
    fixed_datums: set[int] = set()
    usage: defaultdict[tuple[int, int, int], float] = defaultdict(float)

    def statistics(capture: _Capture) -> tuple[_Plane, float]:
        rows, columns = numpy.maximum(1, numpy.asarray(capture.support.shape) // 128)
        window = numpy.s_[::rows, ::columns]
        valid = capture.support[window]
        height = capture.source.height
        measured = numpy.empty(0) if height is None else height[window][valid & numpy.isfinite(height[window])]
        spread = numpy.percentile(measured, [16, 84]) if len(measured) else (0.0, 0.0)
        return capture.features[window][valid], float(spread[1] - spread[0]) / 2

    features, heights = zip(*map(statistics, captures), strict=True)
    samples = numpy.concatenate(features, axis=0)
    spread = numpy.ptp(numpy.percentile(samples, [16, 84], axis=0), axis=0) / 2 if len(samples) else numpy.ones(channels)
    epsilon = numpy.finfo(numpy.float32).eps
    deviation = numpy.std(samples, axis=0) if len(samples) else numpy.ones(channels)
    scale = numpy.append(numpy.where(spread > epsilon, spread, numpy.where(deviation > epsilon, deviation, 1.0)), max(numpy.median(tuple(filter(None, heights)) or (0.0,)), epsilon))

    for anchor, region in anchors:
        pixels = (region & active & ~pinned).nonzero()
        if not len(pixels[0]):
            continue
        amount = tuple(int(numpy.max((axis - start) % extent)) + 1 for axis, start, extent in zip(pixels, anchor.origin, target.shape, strict=True))
        place = msgspec.structs.replace(anchor, shape=anchor.shape or amount)
        _, _, _, labels, valid = _observe(grid, captures, place, pixels)
        wanted = requested[pixels]
        if not (valid & ((wanted < 0) | (wanted == labels))).all():
            return Error(Fault.of(Reason.UNMET, Synthesis, member="observed donor support for authored anchor"))
        pinned[pixels] = True
        identities[pixels] = labels
        ownership[pixels] = len(placements)
        fixed_datums.add(len(placements))
        placements.append(place)

    def sampled(region: tuple[Placement, _Indices, tuple[float, float], float], origin: tuple[int, int], generator: numpy.random.Generator) -> Placement:
        place, eligible, fractional, _ = region
        source = captures[place.source].source.raster
        row, column = numpy.unravel_index(generator.choice(eligible), source.shape)
        x, y = (numpy.asarray((column, row)) + fractional + 0.5) * source.step * (1.0, -1.0)
        return msgspec.structs.replace(place, origin=origin, source_center=(float(x) + source.bounds.left, float(y) + source.bounds.top))

    @cache
    def sites(label: int) -> tuple[tuple[Placement, _Indices, tuple[float, float], float], ...]:
        def eligible(index: int, capture: _Capture) -> Iterator[tuple[Placement, _Indices, tuple[float, float], float]]:
            source = capture.source
            measured = capture.support if label < 0 else capture.support & (source.phase == label)
            sample = numpy.flatnonzero(measured)
            angles = tuple(dict.fromkeys(source.orientations))
            for angle in angles:
                place = Placement(source=index, origin=(0, 0), source_center=(0.0, 0.0), orientation=angle)
                offsets = _offsets(grid, place)
                kept = []
                for pixels in _chunks(sample, source.raster.shape, len(offsets)):
                    coordinates = pixels[0].astype(numpy.float64), pixels[1].astype(numpy.float64)
                    usable = _support(capture, coordinates, offsets)
                    if len(offsets) > 1 and source.phase is not None and label >= 0:
                        usable &= _dominant(source.phase, coordinates, offsets) == label
                    kept.append(numpy.ravel_multi_index((pixels[0][usable], pixels[1][usable]), source.raster.shape))
                available = numpy.concatenate(kept) if kept else sample
                weight = len(available) * float(numpy.prod(source.raster.step)) * source.weight / len(angles)
                if weight > 0.0:
                    yield place, available, (0.0, 0.0), weight

        return tuple(site for index, capture in enumerate(captures) if capture.source.weight > 0 for site in eligible(index, capture))

    def focused(origin: tuple[int, int], pixel: tuple[int, int], generator: numpy.random.Generator) -> tuple[Placement, ...]:
        available = sites(int(requested[pixel]))
        if not available:
            return ()
        probabilities = numpy.asarray(tuple(region[-1] for region in available))
        place = sampled(available[generator.choice(len(available), p=probabilities / probabilities.sum())], origin, generator)
        local = (numpy.asarray(pixel) - origin) % target.shape - (numpy.asarray(grid.patch_shape) - 1) / 2
        x, y = numpy.asarray(place.source_center) - place.jacobian @ (local[::-1] * target.step * (1.0, -1.0))
        return (msgspec.structs.replace(place, source_center=(float(x), float(y))),)

    def commit(match: _Match, *, locked: bool = False) -> None:
        place, valid, error, preference, labels, _ = match
        shape = place.shape or grid.patch_shape
        halo = tuple(int(length < maximum) for length, maximum in zip(shape, target.shape, strict=True))
        crop = tuple(numpy.s_[rim : -rim or None] for rim in halo)
        pad = tuple((rim, rim) for rim in halo)
        pixels = _pixels(grid, place.origin, shape)
        holder = ownership[_pixels(grid, place.origin, shape, halo=halo)]
        old = holder[crop] >= 0
        core = tuple(numpy.minimum(axis, len(axis) - 1 - axis) >= min((len(axis) - 1) // 2, math.ceil(len(axis) * settings.overlap / 2)) for length in shape for axis in (numpy.arange(length),))
        keep = old & (pinned[pixels] | protected[pixels] | ~valid)
        force = valid & (~old | ((preference <= 0.0) & core[0][:, None] & core[1]))
        fixed = numpy.where(holder >= 0, -1, -2).astype(numpy.int8)
        fixed[crop] = numpy.select((keep, force, valid), (-1, 1, 0), default=-2)
        accepted = cut(fixed, numpy.pad(error, pad, mode="edge"), numpy.pad(preference, pad), target.step, periodic=(halo[0] == 0, halo[1] == 0))[crop]
        if not accepted.any():
            return
        index = len(placements)
        selected = pixels[0][accepted], pixels[1][accepted]
        ownership[selected] = index
        identities[selected] = labels[accepted]
        if locked:
            fixed_datums.add(index)
            pinned[selected] = True
        placements.append(place)
        usage[_reuse(grid, place)] += 1

    for ordinal, origin in enumerate(_positions(grid, settings.overlap, rng(stream, settings.seed))):
        lock = locks.get(ordinal)
        if lock is None:
            pixels = _pixels(grid, origin, grid.patch_shape)
            if not donor_regions or not (active[pixels] & ~pinned[pixels]).any():
                continue
            generator = rng(stream, settings.seed, *origin)
            draws = generator.choice(len(donor_regions), size=settings.proposals, p=probabilities)
            held = ownership[pixels]
            needs = (held < 0) & active[pixels] & (requested[pixels] >= 0)
            needed = numpy.flatnonzero(needs)
            extra = ()
            if len(needed):
                focus = int(generator.choice(needed))
                extra = focused(origin, (int(pixels[0].flat[focus]), int(pixels[1].flat[focus])), generator)
            known = numpy.unique(held[::stride, ::stride])
            candidates = tuple(
                dict.fromkeys((*extra, *(_continue(grid, placements[index], origin) for index in known if index >= 0), *(sampled(donor_regions[index], origin, generator) for index in draws)))
            )
        else:
            candidates = (lock,)
        commit(_rank(settings, grid, captures, placements, candidates, scale, usage, descriptors, directions, requested, active, stride, locked=lock is not None), locked=lock is not None)

    gaps = numpy.flatnonzero(active & (ownership < 0))
    labels = requested.flat[gaps]
    repairable = [label for label in numpy.unique(labels) if sites(int(label))]
    for flat in gaps[numpy.isin(labels, repairable)]:
        pixel = tuple(map(int, numpy.unravel_index(flat, target.shape)))
        if ownership[pixel] >= 0:
            continue
        origin = tuple((point - size // 2) % extent for point, size, extent in zip(pixel, grid.patch_shape, target.shape, strict=True))
        candidates = focused(origin, pixel, rng(stream, settings.seed, *pixel))
        if candidates:
            commit(_rank(settings, grid, captures, placements, candidates, scale, usage, descriptors, directions, requested, active, stride))
    missing = int(numpy.count_nonzero(active & (ownership < 0)))
    if missing:
        return Error(Fault.of(Reason.UNMET, Synthesis, missing, member="observed donors for target support and phases"))
    resolved = _level(grid, captures, placements, identities, fixed_datums) if settings.align_heights and any(exemplar.height is not None for exemplar in exemplars) else placements
    return Ok(_correspondence(grid, captures, resolved, identities, pinned | protected, settings.feather))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "PatchPlan", "Placement", "Synthesis"]
