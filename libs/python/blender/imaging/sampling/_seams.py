"""Minimum-cost seams on a metrically sampled overlap."""

from collections.abc import Callable
import math

import numpy
from numpy.typing import NDArray
from scipy.ndimage import maximum_filter, minimum_filter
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
) -> NDArray[numpy.bool]:
    """Refines a coarse cut around its interface and every mixed block of fixed labels."""
    stride = math.ceil(max(fixed.shape) / 128)
    guidance = preference / math.sqrt(fixed.size)
    if stride == 1:
        return _cut(fixed, error, guidance, step, periodic)
    rows, columns = (numpy.arange(0, extent, stride) for extent in fixed.shape)
    area = numpy.diff(numpy.r_[rows, fixed.shape[0]])[:, None] * numpy.diff(numpy.r_[columns, fixed.shape[1]])

    def blocks[T: numpy.int8 | numpy.float32 | numpy.float64](plane: NDArray[T], reduce: Callable[[NDArray[T], NDArray[numpy.intp], int], NDArray[T]]) -> NDArray[T]:
        return reduce(reduce(plane, rows, 0), columns, 1)

    minimum, maximum = blocks(fixed, numpy.minimum.reduceat), blocks(fixed, numpy.maximum.reduceat)
    coarse = _cut(numpy.where(minimum == maximum, minimum, 0).astype(numpy.int8), blocks(error, numpy.add.reduceat) / area, blocks(guidance, numpy.add.reduceat) / numpy.sqrt(area), step, periodic)
    row, column = (numpy.arange(extent) // stride for extent in fixed.shape)
    sample = row[:, None], column
    expanded = coarse[sample]
    size = 2 * stride + 1
    mode = tuple("wrap" if wrapped else "nearest" for wrapped in periodic)
    interface = maximum_filter(expanded, size, mode=mode) != minimum_filter(expanded, size, mode=mode)
    mixed = maximum_filter((minimum != maximum)[sample], size, mode=mode)
    retained = numpy.where((fixed == 0) & ~(interface | mixed), 2 * expanded - 1, fixed).astype(numpy.int8)
    return _cut(retained, error, guidance, step, periodic)


def _cut(
    fixed: NDArray[numpy.int8], error: NDArray[numpy.float32 | numpy.float64], preference: NDArray[numpy.float32 | numpy.float64], step: NDArray[numpy.float64], periodic: tuple[bool, bool]
) -> NDArray[numpy.bool]:
    free = fixed == 0
    source = int(numpy.count_nonzero(free))
    if source == 0:
        return numpy.equal(fixed, 1)
    sink = source + 1
    index = numpy.where(fixed == 1, source, sink).astype(numpy.int32)
    index[free] = numpy.arange(source, dtype=numpy.int32)

    def edges(axis: int, length: float) -> tuple[NDArray[numpy.int32], NDArray[numpy.int32], NDArray[numpy.float32 | numpy.float64]]:
        nodes, labels, costs = (numpy.moveaxis(plane, axis, 0) for plane in (index, fixed, error))
        right_nodes, right_labels, right_costs = (numpy.roll(plane, -1, axis=0) for plane in (nodes, labels, costs))
        span = numpy.s_[:] if periodic[axis] else numpy.s_[:-1]
        left, right = nodes[span], right_nodes[span]
        present = (left != right) & ((left < source) | (right < source)) & (labels[span] != -2) & (right_labels[span] != -2)
        return left[present], right[present], (costs[span] + right_costs[span])[present] * length

    left, right, cost = (numpy.concatenate(parts) for parts in zip(*(edges(axis, float(length)) for axis, length in enumerate(step / math.sqrt(float(numpy.prod(step))))), strict=True))
    guidance = preference[free]
    nodes = index[free][guidance != 0.0]
    toward = guidance[guidance != 0.0]
    start = numpy.concatenate((left, right, numpy.where(toward > 0.0, nodes, source)))
    end = numpy.concatenate((right, left, numpy.where(toward > 0.0, sink, nodes)))
    costs = numpy.concatenate((cost, cost, abs(toward)))
    budget = numpy.iinfo(numpy.int32).max // 2 - len(costs)
    capacity = 1 + numpy.floor(costs * (budget / max(1.0, float(costs.sum(dtype=numpy.float64))))).astype(numpy.int32)
    graph = csr_array((capacity, (start, end)), shape=(source + 2, source + 2), dtype=numpy.int32)
    residual = graph - maximum_flow(graph, source, sink).flow
    residual.eliminate_zeros()
    reached = breadth_first_order(residual, source, return_predecessors=False)
    membership = numpy.zeros(source + 2, dtype=numpy.bool)
    membership[reached] = True
    return membership[index]
