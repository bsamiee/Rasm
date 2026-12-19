"""Minimum-cost seams on the covered part of a periodic raster."""

import numpy
from numpy.typing import NDArray
from scipy.ndimage import maximum_filter, minimum_filter
from scipy.sparse import csr_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow

# --- [OPERATIONS] -----------------------------------------------------------------------


def cut(fixed: NDArray[numpy.int8], error: NDArray[numpy.float32], periodic: tuple[bool, bool], stride: int) -> NDArray[numpy.bool]:
    """Assigns each free texel to the old or new donor, refining coarse seams in a native-resolution band."""
    if stride == 1:
        return _cut(fixed, error, periodic)
    rows, columns = (numpy.arange(extent) // stride for extent in fixed.shape)
    coarse = _cut(fixed[::stride, ::stride], error[::stride, ::stride], periodic)[rows[:, None], columns]
    modes = tuple("wrap" if wrap else "nearest" for wrap in periodic)
    diameter = 2 * stride + 1
    band = maximum_filter(coarse, diameter, mode=modes) != minimum_filter(coarse, diameter, mode=modes)
    disagreement = ((fixed == 1) & ~coarse) | ((fixed == -1) & coarse)
    band |= maximum_filter(disagreement, diameter, mode=modes)
    return _cut(numpy.where((fixed == 0) & ~band, numpy.where(coarse, 1, -1), fixed).astype(numpy.int8), error, periodic)


def _cut(fixed: NDArray[numpy.int8], error: NDArray[numpy.float32], periodic: tuple[bool, bool]) -> NDArray[numpy.bool]:
    free = fixed == 0
    count = int(numpy.count_nonzero(free))
    accepted: NDArray[numpy.bool] = fixed == 1
    if count == 0:
        return accepted
    index = numpy.where(accepted, count, count + 1).astype(numpy.int32)
    index[free] = numpy.arange(count, dtype=numpy.int32)
    edges = tuple(_edges(index, fixed, error, axis, count, wrap=wrap) for axis, wrap in enumerate(periodic))
    left, right, cost = (numpy.concatenate(part) for part in zip(*edges, strict=True))
    if not len(cost):
        return accepted
    budget = max(0, numpy.iinfo(numpy.int32).max // 2 - len(cost))
    capacity = 1 + numpy.floor(cost * (budget / max(1.0, float(cost.sum(dtype=numpy.float64))))).astype(numpy.int32)
    graph = csr_array((numpy.tile(capacity, 2), (numpy.concatenate((left, right)), numpy.concatenate((right, left)))), shape=(count + 2, count + 2))
    residual = graph - maximum_flow(graph, count, count + 1).flow
    reached = breadth_first_order(residual, count, return_predecessors=False)
    membership = numpy.zeros(count + 2, dtype=numpy.bool)
    membership[reached] = True
    accepted[free] = membership[:count]
    return accepted


def _edges(
    index: NDArray[numpy.int32], fixed: NDArray[numpy.int8], error: NDArray[numpy.float32], axis: int, count: int, *, wrap: bool
) -> tuple[NDArray[numpy.int32], NDArray[numpy.int32], NDArray[numpy.float32]]:
    nodes, labels, costs = (numpy.moveaxis(plane, axis, 0) for plane in (index, fixed, error))
    left, right = (numpy.s_[:], numpy.r_[1 : len(nodes), 0]) if wrap else (numpy.s_[:-1], numpy.s_[1:])
    first, second = nodes[left], nodes[right]
    present = (first != second) & ((first < count) | (second < count)) & (labels[left] != -2) & (labels[right] != -2)
    return first[present], second[present], (costs[left] + costs[right])[present]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["cut"]
