"""Least visible lines along which one patch meets another."""

from functools import cache
import math

import numpy
from numpy.typing import NDArray
from scipy.ndimage import binary_dilation, binary_erosion
from scipy.sparse import coo_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow

# --- [TYPES] ----------------------------------------------------------------------------

type Costs = NDArray[numpy.float32 | numpy.float64]

# --- [OPERATIONS] -----------------------------------------------------------------------


def cut(
    new: NDArray[numpy.bool], old: NDArray[numpy.bool], begins: NDArray[numpy.intp], ends: NDArray[numpy.intp], kept: Costs, entering: Costs, leaving: Costs, lean: Costs, /
) -> NDArray[numpy.bool]:
    """Finds the texels a new patch takes so that everything it costs is least.

    Texels marked `new` are taken and those marked `old` are not. `lean` is what taking a texel adds
    by itself. A pair of neighbors costs `kept` with neither taken, `entering` with the second alone,
    `leaving` with the first alone, and nothing with both.

    Returns:
        Which texels the new patch takes.
    """
    alone = lean.astype(numpy.float64)
    numpy.add.at(alone, begins, leaving - kept)
    numpy.add.at(alone, ends, -leaving)
    linked = numpy.maximum(0.0, entering + leaving - kept).astype(numpy.float64)
    free = ~(new | old)
    beside_old, beside_new, between = old[begins] & free[ends], new[ends] & free[begins], free[begins] & free[ends]
    numpy.add.at(alone, ends[beside_old], linked[beside_old])
    numpy.subtract.at(alone, begins[beside_new], linked[beside_new])
    count, place, alone = int(free.sum()), numpy.cumsum(free) - 1, alone[free]
    dear, cheap, source, sink = (alone > 0.0).nonzero()[0], (alone < 0.0).nonzero()[0], count, count + 1
    tails = numpy.concatenate((place[ends[between]], dear, numpy.full(len(cheap), source)))
    heads = numpy.concatenate((place[begins[between]], numpy.full(len(dear), sink), cheap))
    costs = numpy.concatenate((linked[between], alone[dear], -alone[cheap]))
    flows = numpy.rint(costs * (2.0**29 / max(float(costs.sum()), 1e-9))).astype(numpy.int32)
    graph = coo_array((flows, (tails, heads)), shape=(count + 2, count + 2)).tocsr()
    graph.eliminate_zeros()
    left = graph - maximum_flow(graph, source, sink).flow
    left.eliminate_zeros()
    taken = numpy.zeros(count + 2, numpy.bool)
    taken[breadth_first_order(left, source, return_predecessors=False)] = True
    chosen = new.copy()
    chosen[free] = taken[:count]
    return chosen


def cut_window(shape: tuple[int, int], new: NDArray[numpy.bool], old: NDArray[numpy.bool], kept: Costs, entering: Costs, leaving: Costs, lean: Costs, /) -> NDArray[numpy.bool]:
    """Cuts a window whose pairs are its `neighbors`, a large one at half its size first and then within a few texels of that line."""
    begins, ends = neighbors(shape)
    if math.prod(shape) <= 48 * 48:
        return cut(new, old, begins, ends, kept, entering, leaving, lean)
    half = (shape[0] + 1) // 2, (shape[1] + 1) // 2
    down, across = numpy.divmod(numpy.arange(len(new)), shape[1])
    block, (first, second) = down // 2 * half[1] + across // 2, neighbors(half)
    apart = block[begins] != block[ends]
    pairs = numpy.searchsorted(first * len(new) + second, block[begins[apart]] * len(new) + block[ends[apart]], sorter=(order := numpy.argsort(first * len(new) + second)))
    within = numpy.bincount(block[begins[~apart]], kept[~apart], math.prod(half))
    forced, barred, leaning = (numpy.bincount(block, plane, math.prod(half)) for plane in (new, old, lean))
    rough = cut_window(half, forced > 0.0, (barred > 0.0) & (forced == 0.0), *(numpy.bincount(order[pairs], cost[apart], len(first)) for cost in (kept, entering, leaving)), leaning - within)
    line = rough[block].reshape(shape)
    settled = (~binary_dilation(line, iterations=3) | binary_erosion(line, iterations=3, border_value=1)).ravel() & ~(new | old)
    return cut(new | (settled & rough[block]), old | (settled & ~rough[block]), begins, ends, kept, entering, leaving, lean)


@cache
def neighbors(shape: tuple[int, int], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp]]:
    """Every texel of a window with the one below it, then every texel with the one to its right."""
    index = numpy.arange(math.prod(shape)).reshape(shape)
    return numpy.concatenate((index[:-1].ravel(), index[:, :-1].ravel())), numpy.concatenate((index[1:].ravel(), index[:, 1:].ravel()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
