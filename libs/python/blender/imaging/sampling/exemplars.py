"""Registered example-based synthesis on a metric periodic chart."""

from collections import defaultdict
from collections.abc import Callable, Iterator, Mapping, Sequence
from heapq import nsmallest
from itertools import pairwise, product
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
type _Coordinates = tuple[NDArray[numpy.float64], NDArray[numpy.float64]]
type _Transfer = Callable[[_Plane, Placement], _Plane]
type _Proposal = Callable[[numpy.random.Generator, tuple[int, int]], Placement]
type _Bands = tuple[_Plane, _Plane | None, _Plane | None]

# --- [MODELS] ---------------------------------------------------------------------------


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Metric capture with registered descriptors, signed meter relief, phase IDs and double-angle grain axes.

    Feature channels and phase IDs share meaning across captures. Negative phases and zero-length axes are unmeasured.
    """

    raster: Raster
    features: _Plane
    height: _Plane | None = None
    phase: NDArray[numpy.int32] | None = None
    axes: _Plane | None = None
    valid: NDArray[numpy.bool] | None = None
    excluded: NDArray[numpy.bool] | None = None
    orientations: tuple[float, ...] = (0.0,)


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """Donor index, metric XY center, source-to-target rotation in radians, and top-first target origin."""

    source: int
    source_center: tuple[float, float]
    origin: tuple[int, int]
    orientation: float = 0.0
    datum: float = 0.0

    @property
    def jacobian(self) -> NDArray[numpy.float64]:
        """Destination-to-source derivative in metric XY axes."""
        cosine, sine = math.cos(self.orientation), math.sin(self.orientation)
        return numpy.array(((cosine, sine), (-sine, cosine)))


class PatchPlan(Frozen, frozen=True, kw_only=True, eq=False):
    """Periodic donor ownership with shared seam weights for continuous maps."""

    target: Raster
    sources: tuple[Raster, ...]
    patch_shape: tuple[int, int]
    placements: tuple[Placement, ...]
    ownership: NDArray[numpy.int32]
    previous: NDArray[numpy.int32] | None = None
    weights: NDArray[numpy.float32] | None = None

    def apply(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders registered continuous maps such as scene-linear reflectance or roughness."""
        return self._render(planes, lambda values, _: values, out)

    def heights(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders signed metric height with each donor's additive datum offset."""
        return self._render(planes, lambda values, placement: values + placement.datum, out)

    def normals(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders signed XYZ normals in the target chart basis and normalizes the blended directions."""
        return self._render(planes, lambda values, place: numpy.concatenate((values[..., :2] @ place.jacobian.astype(values.dtype), values[..., 2:]), axis=-1), out, unit=True)

    def axes(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders unit double-angle XY tangent axes in the target chart basis."""
        return self._render(planes, _rotate_axes, out, unit=True)

    def tensors(self, planes: tuple[_Plane, ...], *, out: _Plane | None = None) -> _Plane:
        """Renders symmetric metric XY tensors packed as XX, XY, YY."""

        def transport(values: _Plane, placement: Placement) -> _Plane:
            rotation = placement.jacobian.astype(values.dtype)
            tensor = values[..., ((0, 1), (1, 2))]
            moved = rotation.T @ tensor @ rotation
            return moved[..., (0, 0, 1), (0, 1, 1)]

        return self._render(planes, transport, out)

    def ids[T: _Category](self, planes: tuple[NDArray[T], ...], *, out: NDArray[T] | None = None) -> NDArray[T]:
        """Renders categories from the winning donor's closest texel, preserving the supplied ID dtype."""
        return self._map(planes, lambda plane, coordinates, _: plane[_nearest(coordinates)], out)

    def _map[T: _Real | _Category](
        self,
        planes: tuple[NDArray[T], ...],
        sample: Callable[[NDArray[T], _Coordinates, Placement], NDArray[T]],
        out: NDArray[T] | None,
        finish: Callable[[NDArray[T], "slice[int, int, None]", _Pixels], None] | None = None,
        *,
        dtype: numpy.dtype[T] | None = None,
    ) -> NDArray[T]:
        output = numpy.empty((*self.target.shape, *planes[0].shape[2:]), dtype=dtype or planes[0].dtype) if out is None else out
        rows, columns = self.target.shape
        height = max(1, 2**17 // columns)
        for start in range(0, rows, height):
            section = numpy.s_[start : min(start + height, rows)]
            owner = self.ownership[section]
            row, column = numpy.indices(owner.shape, dtype=numpy.intp)
            pixels = row + start, column
            block = output[section]
            for selected, placement, coordinates in _groups(self, self.placements, owner, pixels):
                block[selected] = sample(planes[placement.source], coordinates, placement)
            if finish is not None:
                finish(block, section, pixels)
        return output

    def _render(self, planes: tuple[_Plane, ...], transfer: _Transfer, out: _Plane | None, *, unit: bool = False) -> _Plane:
        def sample(plane: _Plane, coordinates: _Coordinates, placement: Placement) -> _Plane:
            return transfer(_interpolate(plane, coordinates), placement)

        def finish(block: _Plane, section: "slice[int, int, None]", pixels: _Pixels) -> None:
            if self.previous is not None and self.weights is not None:
                weights = self.weights[section]
                for selected, placement, coordinates in _groups(self, self.placements, numpy.where(weights > 0.0, self.previous[section], -1), pixels):
                    weight = _extend(weights[selected], block.ndim - 2)
                    primary = block[selected]
                    blended = primary + weight * (sample(planes[placement.source], coordinates, placement) - primary)
                    block[selected] = numpy.where(numpy.linalg.norm(blended, axis=-1, keepdims=True) > numpy.spacing(block.dtype.type(1.0)), blended, primary) if unit else blended
            if unit:
                length = numpy.linalg.norm(block, axis=-1, keepdims=True)
                fallback = numpy.eye(block.shape[-1], dtype=block.dtype)[int(block.shape[-1] == 3) * 2]
                numpy.divide(block, length, out=block, where=length > 0.0)
                numpy.copyto(block, fallback, where=length == 0.0)

        return self._map(planes, sample, out, finish, dtype=numpy.result_type(*(plane.dtype for plane in planes)))


class Synthesis(msgspec.Struct, frozen=True, kw_only=True):
    """Metric patch extents, deterministic donor proposals and feather width in meters."""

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
        """Solves periodic ownership with optional guide channels, locked donor transforms and protected target pixels."""
        return _solve(self, target, exemplars, guide, locks or {}, protected)


class _Capture(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    source: Exemplar
    valid: NDArray[numpy.bool]


type _Match = tuple[Placement, NDArray[numpy.bool], NDArray[numpy.float32], NDArray[numpy.float32], NDArray[numpy.bool], tuple[int, float]]

# --- [SAMPLING] -------------------------------------------------------------------------


def _extend(values: _Plane, dimensions: int) -> _Plane:
    return values.reshape((*values.shape, *((1,) * dimensions)))


def _coordinates(grid: PatchPlan, placement: Placement, pixels: _Pixels) -> _Coordinates:
    rows, columns = grid.target.shape
    height, width = grid.patch_shape
    row, column = pixels
    y, x = placement.origin
    offset = numpy.stack((numpy.mod(column - x, columns) - (width - 1) / 2, (height - 1) / 2 - numpy.mod(row - y, rows)), axis=-1) * grid.target.step
    source = grid.sources[placement.source]
    step = source.step * (1.0, -1.0)
    center = (numpy.asarray(placement.source_center) - (source.bounds.left, source.bounds.top)) / step - 0.5
    donor = offset @ placement.jacobian.T / step + center
    integer = numpy.rint(donor)
    donor = numpy.where(abs(donor - integer) <= 8 * numpy.spacing(float(max(source.shape))), integer, donor)
    return donor[..., 1], donor[..., 0]


def _nearest(coordinates: _Coordinates) -> _Pixels:
    row, column = coordinates
    return numpy.floor(row + 0.5).astype(numpy.intp), numpy.floor(column + 0.5).astype(numpy.intp)


def _corners(coordinates: _Coordinates) -> tuple[_Pixels, _Pixels]:
    row, column = coordinates
    return (numpy.floor(row).astype(numpy.intp), numpy.floor(column).astype(numpy.intp)), (numpy.ceil(row).astype(numpy.intp), numpy.ceil(column).astype(numpy.intp))


def _interpolate(plane: _Plane, coordinates: _Coordinates) -> _Plane:
    row, column = coordinates
    (top, left), (bottom, right) = _corners(coordinates)
    if numpy.array_equal(left, right) and numpy.array_equal(top, bottom):
        return plane[top, left]
    u, v = (_extend((position - start).astype(plane.dtype), plane.ndim - 2) for position, start in ((column, left), (row, top)))
    along_top = (1.0 - u) * plane[top, left] + u * plane[top, right]
    along_bottom = (1.0 - u) * plane[bottom, left] + u * plane[bottom, right]
    return (1.0 - v) * along_top + v * along_bottom


def _groups(grid: PatchPlan, placements: Sequence[Placement], owners: NDArray[numpy.int32], pixels: _Pixels) -> Iterator[tuple[tuple[NDArray[numpy.intp], ...], Placement, _Coordinates]]:
    flat = owners.ravel()
    active = numpy.flatnonzero(flat >= 0)
    order = active[numpy.argsort(flat[active], stable=True)]
    owner = flat[order]
    for start, end in pairwise(numpy.append(numpy.flatnonzero(numpy.diff(owner, prepend=-1)), len(owner))):
        placement = placements[owner[start]]
        selected = numpy.unravel_index(order[start:end], owners.shape)
        yield selected, placement, _coordinates(grid, placement, (pixels[0][selected], pixels[1][selected]))


def _rotate_axes(values: _Plane, placement: Placement) -> _Plane:
    rotation = placement.jacobian.astype(values.dtype)
    return values @ (rotation @ rotation)


def _bands(source: Exemplar) -> _Bands:
    features = source.features[..., None] if source.features.ndim == 2 else source.features
    return features, source.height, source.axes


def _capture(source: Exemplar) -> _Capture:
    features, height, _ = _bands(source)
    support = numpy.isfinite(features).all(axis=-1) & (numpy.isfinite(height) if height is not None else True)
    valid = support & (source.valid if source.valid is not None else True) & (~source.excluded if source.excluded is not None else True)
    return _Capture(source=source, valid=numpy.asarray(valid, dtype=numpy.bool))


def _reduced(capture: _Capture, pitch: _Plane, stride: int) -> tuple[_Bands, NDArray[numpy.intp]]:
    features, height, axes = _bands(capture.source)
    increments = numpy.maximum(1, numpy.floor(stride * (pitch / capture.source.raster.step)[::-1]).astype(numpy.intp))
    rows, columns = increments
    window = numpy.s_[::rows, ::columns]
    sigma = tuple(increments * (increments > 1) / 2.0)

    def reduced(plane: _Plane | None) -> _Plane | None:
        if plane is None or rows == columns == 1:
            return plane
        measured = numpy.isfinite(plane) & capture.valid.reshape((*capture.valid.shape, *((1,) * (plane.ndim - 2))))
        values = gaussian_filter(numpy.where(measured, plane, 0.0), sigma, axes=(0, 1), mode="nearest")[window]
        weight = gaussian_filter(measured, sigma, axes=(0, 1), mode="nearest", output=numpy.float32)[window]
        return numpy.divide(values, weight, out=numpy.full_like(values, numpy.nan), where=weight > 0.0)

    coarse_features = reduced(features)
    return (features if coarse_features is None else coarse_features, reduced(height), reduced(axes)), increments


def _read(capture: _Capture, placement: Placement, coordinates: _Coordinates, reduced: tuple[_Bands, NDArray[numpy.intp]] | None) -> tuple[_Plane, _Plane, _Plane, NDArray[numpy.int32], NDArray[numpy.bool]]:
    row, column = coordinates
    height, width = capture.valid.shape
    safe = numpy.clip(row, 0.0, height - 1), numpy.clip(column, 0.0, width - 1)
    (top, left), (bottom, right) = _corners(safe)
    valid = (row == safe[0]) & (column == safe[1]) & capture.valid[top, left] & capture.valid[top, right] & capture.valid[bottom, left] & capture.valid[bottom, right]
    (features, relief, axes), increments = reduced or (_bands(capture.source), (1, 1))
    point = numpy.minimum(safe[0] / increments[0], features.shape[0] - 1), numpy.minimum(safe[1] / increments[1], features.shape[1] - 1)
    phase = capture.source.phase
    return (
        _interpolate(features, point),
        _interpolate(relief, point) + placement.datum if relief is not None else numpy.full(row.shape, numpy.nan, dtype=numpy.float32),
        _rotate_axes(_interpolate(axes, point), placement) if axes is not None else numpy.zeros((*row.shape, 2), dtype=numpy.float32),
        phase[_nearest(safe)] if phase is not None else numpy.full(row.shape, -1, dtype=numpy.int32),
        valid,
    )


# --- [PLACEMENT] ------------------------------------------------------------------------


def _extent(capture: _Capture) -> NDArray[numpy.float64]:
    source = capture.source
    stride = numpy.asarray([max(1, extent // 128) for extent in source.raster.shape], dtype=numpy.intp)
    window = numpy.s_[:: stride[0], :: stride[1]]
    support = capture.valid[window]
    cropped = support.nonzero()
    if not cropped[0].size:
        return source.raster.step
    crop = tuple(numpy.s_[int(axis.min()) : int(axis.max()) + 1] for axis in cropped)
    valid = support[crop]
    features, height, _ = _bands(source)
    bands = (features[window][crop],) if height is None else (features[window][crop], height[window][crop][..., None])
    values = numpy.concatenate(bands, axis=-1)
    center = numpy.mean(values[valid], axis=0, dtype=numpy.float64)
    scaled = numpy.where(valid[..., None], (values - center) / numpy.maximum(numpy.std(values[valid], axis=0), numpy.finfo(numpy.float32).eps), 0.0)

    def length(axis: int) -> float:
        size = scaled.shape[axis]
        transform = next_fast_len(2 * size - 1, real=True)
        pairs = irfft(numpy.sum(abs(rfft(valid, n=transform, axis=axis)) ** 2, axis=1 - axis), n=transform)[:size]
        energy = irfft(numpy.sum(abs(rfft(scaled, n=transform, axis=axis)) ** 2, axis=(1 - axis, 2)), n=transform)[:size]
        crossings = numpy.flatnonzero((energy[1:] * pairs[0] <= energy[0] * pairs[1:] / math.e) & (pairs[1:] >= pairs[0] / 4.0))
        lag = next(iter(crossings), size // 4) + 1
        return float(numpy.clip(4 * lag, max(1, size // 8), max(1, size // 2)))

    return source.raster.step * stride[::-1] * (length(1), length(0))


def _positions(grid: PatchPlan, overlap: float, generator: numpy.random.Generator) -> Iterator[tuple[int, int]]:
    shape, patch = numpy.asarray(grid.target.shape), numpy.asarray(grid.patch_shape)
    counts = numpy.ceil(shape / numpy.maximum(1.0, patch * (1.0 - overlap))).astype(numpy.intp)
    cells = numpy.indices(tuple(counts), dtype=numpy.intp).reshape(2, -1).T
    start = cells * shape // counts
    excess = patch - ((cells + 1) * shape // counts - start)
    margin = excess // 3
    origins = (start - margin - generator.integers(excess - 2 * margin + 1) + generator.integers(shape)) % shape
    return iter(dict.fromkeys((int(row), int(column)) for row, column in generator.permutation(origins)))


def _donors(grid: PatchPlan, captures: tuple[_Capture, ...]) -> tuple[_Proposal, ...]:
    half = (numpy.asarray(grid.patch_shape[::-1]) - 1) * grid.target.step / 2.0

    def region(index: int, angle: float, capture: _Capture) -> _Proposal | None:
        source = capture.source.raster
        initial = Placement(source=index, orientation=angle, origin=(0, 0), source_center=(0.0, 0.0))
        step = source.step * (1.0, -1.0)
        margin = abs(initial.jacobian) @ half / source.step
        phase = (initial.jacobian @ (half * (-1.0, 1.0)) / step) % 1.0
        phase = numpy.where(numpy.isclose(phase, 1.0, rtol=0.0, atol=8 * numpy.spacing(float(max(source.shape)))), 0.0, phase)
        first = numpy.ceil(margin + phase - 8 * numpy.spacing(float(max(source.shape)))).astype(numpy.intp)
        last = numpy.floor(numpy.asarray(source.shape[::-1]) - 1 + phase - margin + 8 * numpy.spacing(float(max(source.shape)))).astype(numpy.intp)
        left, top = first - (phase > 0.5)
        right, bottom = last - (phase > 0.5) + 1
        eligible = capture.valid[max(0, top) : max(0, bottom), max(0, left) : max(0, right)]
        cumulative = numpy.append(0, numpy.cumsum(numpy.count_nonzero(eligible, axis=1)))

        def sampled(generator: numpy.random.Generator, origin: tuple[int, int]) -> Placement:
            ordinal = generator.integers(cumulative[-1])
            row = numpy.searchsorted(cumulative, ordinal, side="right") - 1
            column = numpy.flatnonzero(eligible[row])[ordinal - cumulative[row]]
            x, y = (numpy.asarray((column, row), dtype=numpy.float64) + first - phase + 0.5) * step
            return msgspec.structs.replace(initial, origin=origin, source_center=(float(x) + source.bounds.left, float(y) + source.bounds.top))

        return sampled if cumulative[-1] else None

    return tuple(donor for index, capture in enumerate(captures) for angle in capture.source.orientations if (donor := region(index, angle, capture)) is not None)


def _pixels(grid: PatchPlan, origin: tuple[int, int], stride: int = 1, halo: tuple[int, int] = (0, 0)) -> _Pixels:
    rows, columns = (numpy.mod(numpy.arange(start - rim, start + length + rim, stride), extent) for start, length, extent, rim in zip(origin, grid.patch_shape, grid.target.shape, halo, strict=True))
    shape = (len(rows), len(columns))
    return numpy.broadcast_to(rows[:, None], shape), numpy.broadcast_to(columns, shape)


def _proposals(
    grid: PatchPlan, origin: tuple[int, int], owners: NDArray[numpy.int32], placements: Sequence[Placement], donors: tuple[_Proposal, ...], generator: numpy.random.Generator, count: int
) -> tuple[Placement, ...]:
    def continued(placement: Placement) -> Placement:
        shape = numpy.asarray(grid.target.shape)
        delta = ((numpy.asarray(origin) - placement.origin + shape // 2) % shape - shape // 2)[::-1] * (1.0, -1.0) * grid.target.step
        x, y = numpy.asarray(placement.source_center) + placement.jacobian @ delta
        return msgspec.structs.replace(placement, origin=origin, source_center=(float(x), float(y)))

    lottery = numpy.concatenate((generator.permutation(len(donors))[:count], generator.integers(len(donors), size=max(0, count - len(donors)))))
    random = (donors[index](generator, origin) for index in lottery)
    coherent = (continued(placements[index]) for index in numpy.unique(owners) if index >= 0)
    return tuple(dict.fromkeys((*random, *coherent)))


def _reuse(grid: PatchPlan, placement: Placement) -> Iterator[tuple[tuple[int, int, int], float]]:
    x, y = numpy.asarray(placement.source_center) / (numpy.asarray(grid.patch_shape[::-1]) * grid.target.step / 2.0)
    i, j = math.floor(x), math.floor(y)
    return (((placement.source, i + a, j + b), float(u * v)) for (a, u), (b, v) in product(enumerate((1 - (x - i), x - i)), enumerate((1 - (y - j), y - j))))


# --- [SYNTHESIS] ------------------------------------------------------------------------


def _rank(
    settings: Synthesis,
    grid: PatchPlan,
    captures: tuple[_Capture, ...],
    reduced: tuple[tuple[_Bands, NDArray[numpy.intp]] | None, ...],
    placements: Sequence[Placement],
    candidates: tuple[Placement, ...],
    scale: _Plane,
    usage: Mapping[tuple[int, int, int], float],
    guide: _Plane | None,
    stride: int,
    *,
    locked: bool,
) -> _Match:
    spacing = grid.target.step[::-1]
    channel_count = len(scale) - 1
    normalization = math.sqrt(channel_count)

    def shortlist(choices: tuple[Placement, ...], stride: int, count: int) -> list[_Match]:
        pixels = _pixels(grid, choices[0].origin, stride)
        owners = grid.ownership[pixels]
        feature = numpy.full((*owners.shape, channel_count), numpy.nan, dtype=numpy.float64)
        height = numpy.full(owners.shape, numpy.nan, dtype=numpy.float64)
        axes = numpy.zeros((*owners.shape, 2), dtype=numpy.float64)
        phase = numpy.full(owners.shape, -1, dtype=numpy.int32)
        for selected, placement, coordinates in _groups(grid, placements, owners, pixels):
            source = placement.source
            feature[selected], height[selected], axes[selected], phase[selected], _ = _read(captures[source], placement, coordinates, reduced[source] if stride > 1 else None)
        held = owners >= 0
        desired = None if guide is None else (guide[..., None] if guide.ndim == 2 else guide)[pixels]

        def proposed(placement: Placement) -> _Match:
            source = placement.source
            observed, relief, orientation, identities, valid = _read(captures[source], placement, _coordinates(grid, placement, pixels), reduced[source] if stride > 1 else None)
            overlap = held & valid
            measured = overlap & numpy.isfinite(height) & numpy.isfinite(relief)
            difference = height - relief
            datum = placement.datum + (float(numpy.median(difference[measured])) if settings.align_heights and not locked and measured.any() else 0.0)
            descriptor = numpy.where(overlap[..., None], (observed - feature) / scale[:-1], 0.0)
            delta = numpy.where(measured, (difference - datum + placement.datum) / scale[-1], 0.0)
            axis = numpy.where(numpy.isfinite(orientation).all(axis=-1, keepdims=True), orientation, 0.0)
            reference_axis = numpy.where(numpy.isfinite(axes).all(axis=-1, keepdims=True), axes, 0.0)
            length = numpy.linalg.norm(axis, axis=-1, keepdims=True)
            confidence = numpy.linalg.norm(reference_axis, axis=-1, keepdims=True)
            angular = (axis * confidence - reference_axis * length) / numpy.maximum(numpy.maximum(length, confidence), numpy.finfo(numpy.float32).eps)
            directional = numpy.linalg.norm(angular, axis=-1)
            compatible = (phase < 0) | (identities < 0) | (phase == identities)

            def gradient_error(axis: int) -> _Plane:
                covered, known = (numpy.moveaxis(mask, axis, 0) for mask in (overlap, measured))
                gradient = numpy.linalg.norm(numpy.diff(numpy.moveaxis(descriptor, axis, 0), axis=0), axis=-1) / normalization
                slope = abs(numpy.diff(numpy.moveaxis(delta, axis, 0), axis=0)) * (known[:-1] & known[1:])
                edge = (gradient + slope) * (covered[:-1] & covered[1:]) * min(spacing) / (2.0 * stride * spacing[axis])
                return numpy.moveaxis(numpy.pad(edge, ((1, 0), (0, 0))) + numpy.pad(edge, ((0, 1), (0, 0))), 0, axis)

            error = numpy.linalg.norm(descriptor, axis=-1) / normalization + abs(delta) + numpy.where(overlap, directional + ~compatible, 0.0) + gradient_error(0) + gradient_error(1)
            preference = numpy.zeros_like(error)
            target_loss = 0.0
            if desired is not None:
                available = numpy.isfinite(desired)
                denominator = numpy.sqrt(numpy.maximum(1, available.sum(axis=-1)))
                new = numpy.linalg.norm(numpy.where(available & valid[..., None], (observed - desired) / scale[:-1], 0.0), axis=-1) / denominator
                old = numpy.linalg.norm(numpy.where(available & held[..., None], (feature - desired) / scale[:-1], 0.0), axis=-1) / denominator
                preference = (new - old) * settings.guide_weight
                target_loss = float(new.sum()) * settings.guide_weight / max(1, int(numpy.count_nonzero(valid)))
            repetitions = sum(usage.get(cell, 0.0) * weight for cell, weight in _reuse(grid, placement))
            loss = float(error.sum()) / max(1, int(numpy.count_nonzero(overlap))) + target_loss + settings.reuse * math.log1p(repetitions) + 1.0 - float(valid.mean())
            rank = int(numpy.count_nonzero(~held & ~valid)), loss
            return msgspec.structs.replace(placement, datum=datum), valid, error.astype(numpy.float32), preference.astype(numpy.float32), compatible, rank

        return nsmallest(count, map(proposed, choices), key=lambda entry: entry[-1])

    choices = tuple(entry[0] for entry in shortlist(candidates, stride, 4)) if stride > 1 and not locked else candidates
    return shortlist(choices, 1, 1)[0]


def _solve(settings: Synthesis, target: Raster, exemplars: tuple[Exemplar, ...], guide: _Plane | None, locks: Mapping[int, Placement], protected: NDArray[numpy.bool] | None) -> Outcome[PatchPlan]:
    if not exemplars:
        return Error(Fault.of(Reason.ABSENT, Synthesis, member="registered exemplar"))
    captures = tuple(map(_capture, exemplars))
    extent = numpy.median(tuple(map(_extent, captures)), axis=0) if settings.patch is None else numpy.asarray(settings.patch)
    height, width = map(int, numpy.clip(numpy.rint((extent / target.step)[::-1]), 1, numpy.maximum(1, numpy.asarray(target.shape) - 1)))
    ownership = numpy.full(target.shape, -1, dtype=numpy.int32)
    grid = PatchPlan(target=target, sources=tuple(source.raster for source in exemplars), patch_shape=(height, width), placements=(), ownership=ownership)
    stride = max(1, min(height, width) // 16)
    donors = _donors(grid, captures)
    if not donors:
        return Error(Fault.of(Reason.UNMET, Synthesis, member="exemplar coverage for the metric patch"))
    reduced = tuple(_reduced(capture, target.step, stride) if stride > 1 else None for capture in captures)

    def statistics(capture: _Capture) -> tuple[_Plane, float]:
        rows, columns = numpy.maximum(1, numpy.asarray(capture.valid.shape) // 256)
        window = numpy.s_[::rows, ::columns]
        valid = capture.valid[window]
        feature, relief, _ = _bands(capture.source)
        sample = feature[window][valid]
        noise = float(numpy.std(relief[window][valid], dtype=numpy.float64)) if relief is not None and valid.any() else 0.0
        return sample, noise

    features, heights = zip(*map(statistics, captures), strict=True)
    samples = numpy.concatenate(features, axis=0)
    spread = numpy.std(samples, axis=0, dtype=numpy.float64) if len(samples) else numpy.ones(samples.shape[-1], dtype=numpy.float64)
    epsilon = float(numpy.finfo(numpy.float32).eps)
    scale = numpy.append(numpy.where(spread > epsilon, spread, 1.0), max(numpy.median(tuple(filter(None, heights)) or (0.0,)), epsilon))
    previous = numpy.full_like(ownership, -1) if settings.feather > 0.0 else None
    weights = numpy.zeros(target.shape, dtype=numpy.float32) if settings.feather > 0.0 else None
    stream = content_hash(Synthesis)
    usage: defaultdict[tuple[int, int, int], float] = defaultdict(float)
    placements: list[Placement] = []
    halo = int(target.shape[0] > 1), int(target.shape[1] > 1)
    crop = tuple(numpy.s_[rim : -rim or None] for rim in halo)
    pad = tuple((rim, rim) for rim in halo)
    row, column = (numpy.arange(length) for length in grid.patch_shape)
    center = tuple(numpy.minimum(axis, len(axis) - 1 - axis) >= min((len(axis) - 1) // 2, math.ceil(len(axis) * settings.overlap / 2)) for axis in (row, column))
    core = center[0][:, None] & center[1]

    for index, origin in enumerate(_positions(grid, settings.overlap, rng(stream, settings.seed))):
        lock = locks.get(index)
        offers = (lock,) if lock is not None else _proposals(grid, origin, ownership[_pixels(grid, origin, stride)], placements, donors, rng(stream, settings.seed, index), settings.proposals)
        placement, valid, error, preference, compatible, _ = _rank(settings, grid, captures, reduced, placements, offers, scale, usage, guide, stride, locked=lock is not None)
        pixels = _pixels(grid, placement.origin)
        holder = ownership[_pixels(grid, placement.origin, halo=halo)]
        held = holder[crop]
        old = held >= 0
        pinned = protected[pixels] & old if protected is not None else numpy.zeros_like(old)
        keep = old & (pinned | ~valid)
        fixed = numpy.where(holder >= 0, -1, -2).astype(numpy.int8)
        fixed[crop] = numpy.select((keep, valid & (core | ~old), valid), (-1, 1, 0), default=-2)
        chosen = cut(fixed, numpy.pad(error, pad, mode="edge"), numpy.pad(preference, pad), target.step)
        accepted = chosen[crop]
        selected = pixels[0][accepted], pixels[1][accepted]
        if previous is not None and weights is not None:
            previous[selected] = held[accepted]
            weights[selected] = 0.0
            retained = ~chosen & (holder >= 0)
            blendable = old & valid & compatible & ~pinned
            if retained.any() and accepted.any() and blendable.any():
                distance = numpy.where(chosen, distance_transform_edt(~retained, sampling=target.step[::-1]), distance_transform_edt(~chosen, sampling=target.step[::-1]))[crop]
                ramp = numpy.clip(1.0 - (distance - min(target.step) / 2.0) / settings.feather, 0.0, 1.0)
                weight = 0.5 * ramp**2 * (3.0 - 2.0 * ramp)
                blend = blendable & (weight > weights[pixels])
                seam = pixels[0][blend], pixels[1][blend]
                previous[seam] = numpy.where(accepted[blend], held[blend], index)
                weights[seam] = weight[blend]
        ownership[selected] = index
        placements.append(placement)
        if accepted.any():
            for cell, weight in _reuse(grid, placement):
                usage[cell] += weight
    gaps = int(numpy.count_nonzero(ownership < 0))
    if gaps:
        return Error(Fault.of(Reason.UNMET, Synthesis, gaps, member="observed donors for all target texels"))
    return Ok(msgspec.structs.replace(grid, placements=tuple(placements), previous=previous, weights=weights))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "PatchPlan", "Placement", "Synthesis"]
