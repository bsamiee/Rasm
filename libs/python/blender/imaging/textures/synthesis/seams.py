"""Minimum-cost seam cuts, cross-seam datum leveling and feathered correspondences."""

from collections.abc import Iterator
from itertools import pairwise
import math

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt
from scipy.sparse import coo_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow
from scipy.sparse.linalg import lsmr

from rasm.textures.synthesis.exemplars import Captured, FloatPlane, Indices, Mask, Phase, Placement, SeamContribution
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.sampling import FieldSampler, footprint_kernel, owner_groups, periodic_repeats, pixel_batches, pixel_grid, unravel_2d

# --- [OPERATIONS] -----------------------------------------------------------------------


def cut(
    fixed: NDArray[numpy.int8],
    error: FloatPlane,
    preference: FloatPlane,
    step: NDArray[numpy.float64],
    *,
    periodic: tuple[bool, bool] = (False, False),
    old_seams: tuple[FloatPlane, FloatPlane] | None = None,
) -> Mask:
    """Cuts measured transitions with the cost of retaining previously cut edges."""
    free = fixed == 0
    source = int(numpy.count_nonzero(free))
    if source == 0:
        return numpy.equal(fixed, 1)
    sink = source + 1
    index = numpy.where(fixed == 1, source, sink).astype(numpy.int32)
    index[free] = numpy.arange(source, dtype=numpy.int32)
    unary = numpy.zeros(source + 2)
    unary[:source] = preference[free] / math.sqrt(fixed.size)

    def edges(axis: int, length: float) -> tuple[NDArray[numpy.int32], NDArray[numpy.int32], FloatPlane]:
        nodes, labels, costs = (numpy.moveaxis(plane, axis, 0) for plane in (index, fixed, error))
        right_nodes, right_labels, right_costs = (numpy.roll(plane, -1, axis=0) for plane in (nodes, labels, costs))
        span = numpy.s_[:] if periodic[axis] else numpy.s_[:-1]
        left, right = nodes[span], right_nodes[span]
        present = (left != right) & ((left < source) | (right < source)) & (labels[span] != -2) & (right_labels[span] != -2)
        left, right = left[present], right[present]
        mixed = (costs[span] + right_costs[span])[present] * length
        retained = 0.0 if old_seams is None else numpy.minimum(mixed, numpy.moveaxis(old_seams[axis], axis, 0)[span][present] * (length / 2))
        numpy.add.at(unary, left, -retained)
        numpy.add.at(unary, right, -retained)
        return left, right, mixed - retained

    spacing = step / math.sqrt(float(numpy.prod(step)))
    left, right, cost = (numpy.concatenate(parts) for parts in zip(edges(0, float(spacing[0])), edges(1, float(spacing[1])), strict=True))
    guidance = unary[:source]
    nodes = numpy.flatnonzero(guidance)
    toward = guidance[nodes]
    start = numpy.concatenate((left, right, numpy.where(toward > 0.0, nodes, source)))
    end = numpy.concatenate((right, left, numpy.where(toward > 0.0, sink, nodes)))
    costs = numpy.concatenate((cost, cost, abs(toward)))
    present = costs > 0.0
    costs = costs[present]
    budget = numpy.iinfo(numpy.int32).max // 2 - len(costs)
    capacity = numpy.maximum(1, numpy.rint(costs / costs.sum() * budget)).astype(numpy.int32)
    graph = coo_array((capacity, (start[present], end[present])), shape=(source + 2, source + 2), dtype=numpy.int32).tocsr()
    residual = graph - maximum_flow(graph, source, sink).flow
    residual.eliminate_zeros()
    reached = breadth_first_order(residual, source, return_predecessors=False)
    membership = numpy.zeros(source + 2, dtype=numpy.bool)
    membership[reached] = True
    return membership[index]


def level_heights(plan: PatchPlan, sample: FieldSampler, fixed: set[int]) -> tuple[Placement, ...]:
    """Solves least-squares donor datum shifts to minimize relief steps across patch seams."""
    owner, identities, places = plan.ownership, plan.phase, plan.placements
    shape = plan.target.shape

    def edges(axis: int) -> Indices:
        neighbors = numpy.roll(owner, -1, axis=axis)
        seam = (owner >= 0) & (neighbors >= 0) & (owner != neighbors) & (identities == numpy.roll(identities, -1, axis=axis))
        row, column = seam.nonzero()
        left = numpy.ravel_multi_index((row, column), shape)
        right = numpy.ravel_multi_index(((row + (axis == 0)) % shape[0], (column + (axis == 1)) % shape[1]), shape)
        pair = numpy.sort(numpy.column_stack((owner[seam], neighbors[seam])), axis=1)
        return numpy.column_stack((pair, left, right))

    boundaries = numpy.concatenate((edges(0), edges(1)))
    a, b, first, second = boundaries[numpy.lexsort((boundaries[:, 1], boundaries[:, 0]))].T
    splits = numpy.flatnonzero((numpy.diff(a, prepend=-1) != 0) | (numpy.diff(b, prepend=-1) != 0))

    def equations() -> Iterator[tuple[int, int, float, float]]:
        for start, end in pairwise(numpy.append(splits, len(a))):
            left, right = int(a[start]), int(b[start])
            pixels = unravel_2d(numpy.concatenate((first[start:end], second[start:end])), shape)
            requested = identities[pixels]
            left_place, right_place = places[left], places[right]
            first_height = sample(left_place, pixels, requested)[0][:, 0]
            second_height = sample(right_place, pixels, requested)[0][:, 0]
            difference = (first_height - second_height) + (left_place.datum - right_place.datum)
            observed = difference[numpy.isfinite(difference)]
            if len(observed):
                yield left, right, float(numpy.median(observed)), math.sqrt(len(observed))

    pairs = tuple(equations())
    free = numpy.ones(len(places), dtype=numpy.bool)
    free[list(fixed)] = False
    if not pairs or not free.any():
        return places
    start, end, offset, weight = zip(*pairs, strict=True)
    rows = numpy.arange(len(pairs), dtype=numpy.intp)
    weights = numpy.asarray(weight, dtype=numpy.float64)
    matrix = coo_array(
        (numpy.concatenate((-weights, weights)), (numpy.tile(rows, 2), numpy.concatenate((numpy.asarray(start, dtype=numpy.intp), numpy.asarray(end, dtype=numpy.intp))))),
        shape=(len(pairs), len(places)),
        dtype=numpy.float64,
    ).tocsr()
    correction = numpy.zeros(len(places), dtype=numpy.float64)
    correction[free] = lsmr(matrix[:, free], numpy.asarray(offset, dtype=numpy.float64) * weights, atol=1e-10, btol=1e-10)[0]
    return tuple(msgspec.structs.replace(place, datum=place.datum + float(delta)) for place, delta in zip(places, correction, strict=True))


def feathered_plan(plan: PatchPlan, captures: tuple[Captured, ...], sample: FieldSampler, requested: Phase, pinned: Mask, feather: float) -> PatchPlan:
    """Builds normalized primary and feathered seam contributions and freezes ownership maps."""
    target, ownership, phases = plan.target, plan.ownership, plan.phase
    indexed = tuple(owner_groups(ownership))
    mass = numpy.ones(ownership.size, dtype=numpy.float32)

    def feathered(index: int, primary: Indices) -> SeamContribution:
        place = plan.placements[index]
        period = numpy.asarray(target.shape)
        rim = numpy.minimum(period, numpy.ceil(feather / target.step[::-1])).astype(numpy.intp)
        start = numpy.asarray(place.origin) - (period - (place.shape or plan.patch_shape)) // 2
        local = (numpy.column_stack(unravel_2d(primary, target.shape)) - start) % period
        lower, upper = local.min(axis=0) - rim, local.max(axis=0) + rim + 1
        periodic = captures[place.source].source.periodic
        repeats = periodic_repeats(target, plan.sources[place.source], place, periodic)
        lower = numpy.where(repeats, lower, numpy.maximum(0, lower))
        upper = numpy.where(repeats, upper, numpy.minimum(period, upper))
        origin = (int(start[0] + lower[0]), int(start[1] + lower[1]))
        span = (int(upper[0] - lower[0]), int(upper[1] - lower[1]))
        region = pixel_grid(target, origin, span)
        owners = ownership[region]
        distance = distance_transform_edt(owners != index, sampling=target.step[::-1])
        ramp = numpy.clip(1 - (distance - float(target.step.min()) / 2) / feather, 0.0, 1.0)
        candidate = (ramp > 0.0) & (owners >= 0) & (owners != index) & ~pinned[region]
        selected = region[0][candidate], region[1][candidate]
        indices, inverse = numpy.unique(numpy.ravel_multi_index(selected, target.shape), return_inverse=True)
        weight = numpy.zeros(len(indices), dtype=numpy.float32)
        numpy.maximum.at(weight, inverse, ramp[candidate])
        weight = weight**2 * (3 - 2 * weight)
        pixels = unravel_2d(indices, target.shape)
        keep = numpy.zeros(len(indices), dtype=numpy.bool)
        taps = len(footprint_kernel(target, plan.sources[place.source], place, 1, periodic)[1])
        for part in pixel_batches(numpy.arange(len(indices)), taps):
            current = pixels[0][part], pixels[1][part]
            _, cover, identity = sample(place, current, requested[current], identify=True)
            keep[part] = (cover > 0.0) & (identity == phases[current])
        indices, weight = indices[keep], weight[keep]
        mass[indices] += weight
        return index, numpy.concatenate((primary, indices)), numpy.concatenate((numpy.ones(len(primary), dtype=numpy.float32), weight))

    contributions = tuple(feathered(index, primary) if feather > 0 else (index, primary, numpy.ones(len(primary), dtype=numpy.float32)) for index, primary in indexed)
    ownership.setflags(write=False)
    phases.setflags(write=False)
    return msgspec.structs.replace(plan, _contributions=tuple((index, indices, weight / mass[indices]) for index, indices, weight in contributions))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["cut", "feathered_plan", "level_heights"]
