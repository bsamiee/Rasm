"""Registered example-based patch synthesis solver on metric periodic charts."""

from collections import defaultdict
from collections.abc import Iterator, Mapping, Sequence
from functools import cache
from heapq import nsmallest
from itertools import starmap
import math

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.geometry.frames import Raster
from rasm.rasters.sampling.tiles import rng, Seed
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, NonNegative, Positive, Unit
from rasm.records.stores import content_hash
from rasm.textures.synthesis.exemplars import capture, Captured, Exemplar, exemplar_extent, exemplar_scale, FloatPlane, Indices, Mask, Observation, Phase, Pixels, Placement, Points
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.sampling import field_sampler, footprint_kernel, periodic_repeats, pixel_batches, pixel_coordinates, pixel_grid, rotate_tangents, weighted_mean, weighted_mode
from rasm.textures.synthesis.seams import cut, feathered_plan, level_heights

# --- [TYPES] ----------------------------------------------------------------------------

type _Match = tuple[tuple[bool, int, float], Placement, Mask, FloatPlane, FloatPlane, Phase, FloatPlane]

# --- [MODELS] ---------------------------------------------------------------------------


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
        guide: FloatPlane | None = None,
        axes: FloatPlane | None = None,
        phase: Phase | None = None,
        mask: Mask | None = None,
        anchors: Sequence[tuple[Placement, Mask]] = (),
        locks: Mapping[int, Placement] | None = None,
        protected: Mask | None = None,
    ) -> Outcome[PatchPlan]:
        """Pins authored correspondences and fills remaining observed support using descriptors and tangent flow."""
        if not exemplars:
            return Error(Fault.of(Reason.ABSENT, Synthesis, member="registered exemplar"))
        captures = tuple(map(capture, exemplars))
        extent = numpy.median(tuple(map(exemplar_extent, captures)), axis=0) if self.patch is None else numpy.asarray(self.patch)
        maximum = numpy.maximum(1, numpy.asarray(target.shape) - 1)
        clipped = numpy.clip(numpy.rint((extent / target.step)[::-1]), 1, maximum)
        shape = (int(clipped[0]), int(clipped[1]))
        ownership = numpy.full(target.shape, -1, dtype=numpy.int32)
        identities = numpy.full_like(ownership, -1)
        requested = numpy.broadcast_to(numpy.int32(-1), target.shape) if phase is None else phase.copy()
        requested.setflags(write=False)
        grid = PatchPlan(
            target=target, sources=tuple(item.source.raster for item in captures), patch_shape=shape, placements=(), ownership=ownership, phase=identities, _captures=captures, _required=requested
        )
        active = numpy.ones(target.shape, dtype=numpy.bool) if mask is None else mask
        pinned = numpy.zeros(target.shape, dtype=numpy.bool)
        retained = numpy.zeros_like(pinned) if protected is None else protected
        channels = captures[0].fields[0].shape[-1]
        stock = numpy.full((*target.shape, channels + 3), numpy.nan, dtype=numpy.result_type(*(field.dtype for item in captures for field in item.fields)))
        descriptors = numpy.broadcast_to(numpy.float32(numpy.nan), (*target.shape, channels)) if guide is None else guide.reshape((*target.shape, channels))
        flow = numpy.broadcast_to(numpy.float32(0.0), (*target.shape, 2)) if axes is None else numpy.where(numpy.isfinite(axes), axes, 0.0)
        stream = content_hash(Synthesis)
        placements: list[Placement] = []
        usage: defaultdict[tuple[int, int, int], float] = defaultdict(float)
        sample = field_sampler(target, shape, captures, tuple(item.fields for item in captures))
        scale = exemplar_scale(captures)

        def observe(place: Placement, pixels: Points, wanted: Phase, pitch: int = 1, *, identify: bool = False) -> Observation:
            source = exemplars[place.source]
            capacity = len(footprint_kernel(target, source.raster, place, pitch, source.periodic)[1])
            chunks = tuple(sample(place, (pixels[0][part], pixels[1][part]), wanted[part], pitch, identify=identify) for part in pixel_batches(numpy.arange(len(wanted)), capacity, channels + 3))
            values = numpy.concatenate(tuple(chunk[0] for chunk in chunks))
            covered = numpy.concatenate(tuple(chunk[1] for chunk in chunks))
            labels = numpy.concatenate(tuple(chunk[2] for chunk in chunks))
            values[:, -3] += place.datum
            values[:, -2:] = rotate_tangents(values[:, -2:], place)
            if source.feature_transform is not None:
                values[:, :-3] = source.feature_transform(values[:, :-3], place)
            return values, covered, labels

        def reuse(place: Placement) -> tuple[int, int, int]:
            source = exemplars[place.source]
            raster = source.raster
            xy = numpy.asarray(place.source_center) - (raster.bounds.left, raster.bounds.bottom)
            period = raster.step * raster.shape[::-1]
            position = numpy.where(source.periodic[::-1], xy % period, xy)
            x, y = numpy.floor(position / (numpy.asarray(shape[::-1]) * target.step / 2))
            return place.source, int(x), int(y)

        def write(place: Placement, pixels: Pixels, label: Phase, values: FloatPlane) -> None:
            stock[pixels] = values
            ownership[pixels] = len(placements)
            identities[pixels] = label
            placements.append(place)
            usage[reuse(place)] += len(label) / math.prod(shape)

        def pin(place: Placement, region: Mask) -> bool:
            visible = region & active & ~pinned
            rows, columns = visible.nonzero()
            if not len(rows):
                return True
            pixels: Pixels = (rows, columns)
            fields, mass, labels = observe(place, pixels, requested[pixels], identify=True)
            if (mass <= 0.0).any():
                return False
            identities[pixels] = labels
            source = exemplars[place.source]
            for axis, can_repeat in enumerate(periodic_repeats(target, source.raster, place, source.periodic)):
                period = target.shape[axis]
                start = place.origin[axis] - (period - (place.shape or shape)[axis]) // 2
                previous, following = (numpy.moveaxis(numpy.take(plane, (start - 1, start), axis=axis, mode="wrap"), axis, 0) for plane in (visible, identities))
                compatible = (following[0] == following[1]) | (following[0] < 0) | (following[1] < 0)
                if period > 1 and not can_repeat and (previous[0] & previous[1] & compatible).any():
                    return False
            write(place, pixels, labels, fields)
            pinned[pixels] = True
            return True

        def rectangle(place: Placement) -> Mask:
            region = numpy.zeros_like(pinned)
            region[pixel_grid(target, place.origin, place.shape or shape)] = True
            return region

        authored = (*anchors, *((place, rectangle(place)) for _, place in sorted((locks or {}).items())))
        if not all(starmap(pin, authored)):
            return Error(Fault.of(Reason.UNMET, Synthesis, member="observed periodic donor support for authored placement"))
        fixed = set(range(len(placements)))

        @cache
        def sites(label: int) -> tuple[tuple[int, float, Indices, float], ...]:
            def entries(index: int, item: Captured) -> Iterator[tuple[int, float, Indices, float]]:
                source = item.source
                measured = item.support if label < 0 else (item.support & (item.phase == label))
                points = numpy.flatnonzero(measured)
                angles = tuple(dict.fromkeys(source.orientations))
                for angle in angles:
                    if len(points) and source.weight > 0.0:
                        yield index, angle, points, len(points) * float(numpy.prod(source.raster.step)) * source.weight / len(angles)

            return tuple(entry for index, item in enumerate(captures) for entry in entries(index, item))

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
            sample_at = pixel_coordinates(target, source, shape, place, (pixel[:, 0], pixel[:, 1]))[0, ::-1]
            x, y = (sample_at + 0.5) * source.step * (1.0, -1.0) + (source.bounds.left, source.bounds.top)
            return msgspec.structs.replace(place, origin=origin, shape=None, target_center=None, source_center=(float(x), float(y)))

        def commit(origin: tuple[int, int], choices: tuple[Placement, ...], focus: tuple[int, int] | None) -> None:
            pixels = pixel_grid(target, origin, shape)
            owners = ownership[pixels]
            held = owners >= 0
            live = active[pixels] & ~pinned[pixels]
            old = stock[pixels]
            labels = identities[pixels]
            required = numpy.where(requested[pixels] >= 0, requested[pixels], labels)
            target_fields = numpy.concatenate((descriptors[pixels], flow[pixels]), axis=-1)

            def shortlist(candidates: tuple[Placement, ...], pitch: int, limit: int) -> list[_Match]:
                occupied, eligible = (_block_tiles(plane, pitch).any(axis=1) for plane in (held, live))
                tiled_labels = _block_tiles(required, pitch)
                at: Points
                if pitch == 1:
                    at = (pixels[0].ravel(), pixels[1].ravel())
                    compare, goal = old.reshape((-1, channels + 3)), target_fields.reshape((-1, channels + 2))
                    wanted = requested[pixels].ravel()
                    expected = tiled_labels[:, 0]
                else:
                    local_rows = numpy.arange(0, shape[0], pitch)
                    local_columns = numpy.arange(0, shape[1], pitch)
                    rows = (origin[0] + (local_rows + numpy.minimum(local_rows + pitch - 1, shape[0] - 1)) / 2) % target.shape[0]
                    columns = (origin[1] + (local_columns + numpy.minimum(local_columns + pitch - 1, shape[1] - 1)) / 2) % target.shape[1]
                    coarse_shape = (len(rows), len(columns))
                    at = (numpy.broadcast_to(rows[:, None], coarse_shape).ravel(), numpy.broadcast_to(columns[None, :], coarse_shape).ravel())
                    wanted = weighted_mode(tiled_labels, _block_tiles(live | held, pitch).astype(numpy.float64))[0]
                    fields = _block_tiles(numpy.concatenate((old, target_fields), axis=-1), pitch)
                    compatible = ((wanted[:, None] < 0) | (tiled_labels == wanted[:, None])) & _block_tiles(live | held, pitch)
                    measured = numpy.isfinite(fields) & compatible[..., None]
                    means = weighted_mean(numpy.where(measured, fields, 0.0).sum(axis=1), measured.sum(axis=1))
                    compare, goal = means[:, : channels + 3], means[:, channels + 3 :]
                    expected = wanted
                focal = numpy.zeros(len(at[0]), dtype=numpy.bool) if focus is None else ((at[0] == focus[0]) & (at[1] == focus[1]))

                def similarity(left: FloatPlane, right: FloatPlane) -> FloatPlane:
                    flow_error = numpy.nan_to_num(left[:, -2:] - right[:, -2:], nan=0.0)
                    mismatch = _feature_difference(left[:, :channels], right[:, :channels], scale[:channels])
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
            _, place, valid, seam, preference, observed_labels, values = shortlist(finalists, 1, 1)[0]
            valid_map = valid.reshape(shape)
            keep = held & (retained[pixels] | ~valid_map)

            def interior(length: int) -> Mask:
                axis = numpy.arange(length)
                return numpy.asarray(numpy.minimum(axis, length - 1 - axis) >= min((length - 1) // 2, math.ceil(length * self.overlap / 2)), dtype=numpy.bool)

            core_rows, core_columns = interior(shape[0]), interior(shape[1])
            forced = valid_map & (~held | ((preference.reshape(shape) <= 0.0) & core_rows[:, None] & core_columns))
            halo = ((int(shape[0] + 2 <= target.shape[0]), int(shape[0] < target.shape[0])), (int(shape[1] + 2 <= target.shape[1]), int(shape[1] < target.shape[1])))
            crop = (slice(halo[0][0], -halo[0][1] or None), slice(halo[1][0], -halo[1][1] or None))
            reach = (shape[0] + halo[0][0] + halo[0][1], shape[1] + halo[1][0] + halo[1][1])
            padded = pixel_grid(target, (origin[0] - halo[0][0], origin[1] - halo[1][0]), reach)
            previous = ownership[padded]
            fixed_labels = numpy.where(previous >= 0, -1, -2).astype(numpy.int8)
            fixed_labels[crop] = numpy.select((keep, forced, valid_map), (-1, 1, 0), default=-2)
            evidence = stock[padded]
            phase_ids = identities[padded]

            def edge(axis: int) -> FloatPlane:
                adjacent = numpy.roll(evidence, -1, axis=axis)
                mismatch = _feature_difference(evidence[..., :channels], adjacent[..., :channels], scale[:channels])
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
                write(place, (pixels[0][accepted], pixels[1][accepted]), observed_labels[chosen], values[chosen])

        def fill(origin: tuple[int, int], pixel: tuple[int, int] | None = None) -> None:
            pixels = pixel_grid(target, origin, shape)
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

        for origin in _patch_origins(target, shape, self.overlap, rng(stream, self.seed)):
            fill(origin)
        missing_rows, missing_columns = (active & (ownership < 0)).nonzero()
        for row, column in zip(missing_rows, missing_columns, strict=True):
            if ownership[row, column] < 0:
                pixel = (int(row), int(column))
                fill(((pixel[0] - shape[0] // 2) % target.shape[0], (pixel[1] - shape[1] // 2) % target.shape[1]), pixel)
        missing = int(numpy.count_nonzero(active & (ownership < 0)))
        if missing:
            return Error(Fault.of(Reason.UNMET, Synthesis, missing, member="observed donors for target support and phases"))
        result = msgspec.structs.replace(grid, placements=tuple(placements))
        relief = field_sampler(target, shape, captures, tuple((item.fields[1],) for item in captures))
        if self.align_heights and any(source.height is not None for source in exemplars):
            result = msgspec.structs.replace(result, placements=level_heights(result, relief, fixed))
        return Ok(feathered_plan(result, captures, relief, requested, pinned | retained, self.feather))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _patch_origins(target: Raster, patch_shape: tuple[int, int], overlap: float, generator: numpy.random.Generator) -> Iterator[tuple[int, int]]:
    shape, patch = numpy.asarray(target.shape), numpy.asarray(patch_shape)
    counts = numpy.ceil(shape / numpy.maximum(1.0, patch * (1.0 - overlap))).astype(numpy.intp)
    cells = numpy.indices(tuple(counts), dtype=numpy.intp).reshape(2, -1).T
    start = cells * shape // counts
    excess = patch - ((cells + 1) * shape // counts - start)
    margin = excess // 3
    origins = (start - margin - generator.integers(excess - 2 * margin + 1) + generator.integers(shape)) % shape
    return iter(dict.fromkeys((int(row), int(column)) for row, column in generator.permutation(origins)))


def _feature_difference(left: FloatPlane, right: FloatPlane, scale: FloatPlane) -> FloatPlane:
    residual = numpy.nan_to_num((left - right) / scale, nan=0.0)
    return numpy.sqrt(numpy.mean(numpy.square(residual), axis=-1, dtype=numpy.float64))


def _block_tiles[T: numpy.float32 | numpy.float64 | numpy.int32 | numpy.bool](plane: NDArray[T], size: int) -> NDArray[T]:
    rows, columns, *channels = plane.shape
    padded = numpy.pad(plane, ((0, (-rows) % size), (0, (-columns) % size), *((0, 0),) * len(channels)))
    return padded.reshape(padded.shape[0] // size, size, padded.shape[1] // size, size, *channels).swapaxes(1, 2).reshape(-1, size**2, *channels)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Synthesis"]
