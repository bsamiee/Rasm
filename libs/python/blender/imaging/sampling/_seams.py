"""Minimum-cost seams over spatial texel correspondences."""

import math

import numpy
from numpy.typing import NDArray
from scipy.sparse import csr_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow

# --- [OPERATIONS] -----------------------------------------------------------------------


def cut(
    fixed: NDArray[numpy.int8],
    error: NDArray[numpy.float32 | numpy.float64],
    preference: NDArray[numpy.float32 | numpy.float64],
    step: NDArray[numpy.float64],
    *,
    periodic: tuple[bool, bool] = (False, False),
    old_seams: tuple[NDArray[numpy.float32 | numpy.float64], NDArray[numpy.float32 | numpy.float64]] | None = None,
) -> NDArray[numpy.bool]:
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

    def edges(axis: int, length: float) -> tuple[NDArray[numpy.int32], NDArray[numpy.int32], NDArray[numpy.float32 | numpy.float64]]:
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
    graph = csr_array((capacity, (start[present], end[present])), shape=(source + 2, source + 2))
    residual = graph - maximum_flow(graph, source, sink).flow
    residual.eliminate_zeros()
    reached = breadth_first_order(residual, source, return_predecessors=False)
    membership = numpy.zeros(source + 2, dtype=numpy.bool)
    membership[reached] = True
    return membership[index]
