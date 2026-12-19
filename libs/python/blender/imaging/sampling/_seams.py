"""Minimum-cost seams on a metrically sampled overlap."""

import math

import numpy
from numpy.typing import NDArray
from scipy.ndimage import maximum_filter, minimum_filter
from scipy.sparse import csr_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow

# --- [OPERATIONS] -----------------------------------------------------------------------


def cut(fixed: NDArray[numpy.int8], error: NDArray[numpy.float32], preference: NDArray[numpy.float32], step: NDArray[numpy.float64]) -> NDArray[numpy.bool]:
    """Refines the coarse minimum-cost seam at full resolution within its surrounding band."""
    stride = math.ceil(max(fixed.shape) / 128)
    if stride == 1:
        return _cut(fixed, error, preference, step)
    axes = tuple(numpy.unique(numpy.r_[0:extent:stride, extent - 1]) for extent in fixed.shape)
    sample = numpy.ix_(*axes)
    row, column = (numpy.searchsorted(axis, numpy.arange(extent), side="right") - 1 for axis, extent in zip(axes, fixed.shape, strict=True))
    coarse = _cut(fixed[sample], error[sample], preference[sample] * stride, step)[row[:, None], column]
    size = 2 * stride + 1
    interface = maximum_filter(coarse, size) != minimum_filter(coarse, size)
    disagreement = ((fixed == 1) & ~coarse) | ((fixed == -1) & coarse)
    retained = numpy.where((fixed == 0) & ~(interface | maximum_filter(disagreement, size)), 2 * coarse - 1, fixed).astype(numpy.int8)
    return _cut(retained, error, preference, step)


def _cut(fixed: NDArray[numpy.int8], error: NDArray[numpy.float32], preference: NDArray[numpy.float32], step: NDArray[numpy.float64]) -> NDArray[numpy.bool]:
    free = fixed == 0
    source = int(numpy.count_nonzero(free))
    if source == 0:
        return numpy.equal(fixed, 1)
    sink = source + 1
    index = numpy.where(fixed == 1, source, sink).astype(numpy.int32)
    index[free] = numpy.arange(source, dtype=numpy.int32)

    def edges(axis: int, length: float) -> tuple[NDArray[numpy.int32], NDArray[numpy.int32], NDArray[numpy.float32]]:
        nodes, labels, costs = (numpy.moveaxis(plane, axis, 0) for plane in (index, fixed, error))
        left, right = nodes[:-1], nodes[1:]
        present = (left != right) & ((left < source) | (right < source)) & (labels[:-1] != -2) & (labels[1:] != -2)
        return left[present], right[present], (costs[:-1] + costs[1:])[present] * length

    left, right, cost = (numpy.concatenate(parts) for parts in zip(*(edges(axis, float(length)) for axis, length in enumerate(step / min(step))), strict=True))
    guidance = preference[free]
    nodes = index[free][guidance != 0.0]
    toward = guidance[guidance != 0.0]
    start = numpy.concatenate((left, right, numpy.where(toward > 0.0, nodes, source)))
    end = numpy.concatenate((right, left, numpy.where(toward > 0.0, sink, nodes)))
    costs = numpy.concatenate((cost, cost, abs(toward)))
    budget = max(0, numpy.iinfo(numpy.int32).max // 2 - len(costs))
    capacity = 1 + numpy.floor(costs * (budget / max(1.0, float(costs.sum(dtype=numpy.float64))))).astype(numpy.int32)
    graph = csr_array((capacity, (start, end)), shape=(source + 2, source + 2), dtype=numpy.int32)
    residual = graph - maximum_flow(graph, source, sink).flow
    residual.eliminate_zeros()
    reached = breadth_first_order(residual, source, return_predecessors=False)
    membership = numpy.zeros(source + 2, dtype=numpy.bool)
    membership[reached] = True
    return membership[index]
