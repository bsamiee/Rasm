"""Least visible lines along which one patch meets another."""

from collections.abc import Generator, Sequence
import math
from typing import Self

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import binary_dilation, binary_erosion
from scipy.sparse import coo_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow

from rasm.textures.materials.listing import Plane
from rasm.textures.synthesis.exemplars import Grid, Placement

# --- [TYPES] ----------------------------------------------------------------------------

type Costs = NDArray[numpy.float32 | numpy.float64]


class Seams(msgspec.Struct, frozen=True, eq=False):
    """Neighboring texels two patches meet between, the first above or to the left of the second."""

    rows: NDArray[numpy.intp]
    columns: NDArray[numpy.intp]
    patches: NDArray[numpy.int32]

    @classmethod
    def of(cls, owners: NDArray[numpy.int32], /) -> Self:
        """Finds every meeting of two patches on a target that repeats. `rows`, `columns` and `patches` hold both sides as columns."""

        def across(axis: int, /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32]]:
            following = numpy.roll(owners, -1, axis=axis)
            rows, columns = ((owners != following) & (owners >= 0) & (following >= 0)).nonzero()
            others = (rows + (axis == 0)) % owners.shape[0], (columns + (axis == 1)) % owners.shape[1]
            return numpy.stack((rows, others[0]), axis=1), numpy.stack((columns, others[1]), axis=1), numpy.stack((owners[rows, columns], following[rows, columns]), axis=1)

        below, right = across(0), across(1)
        return cls(numpy.concatenate((below[0], right[0])), numpy.concatenate((below[1], right[1])), numpy.concatenate((below[2], right[2])))

    def grouped(self) -> list[tuple[tuple[int, int], NDArray[numpy.intp]]]:
        """Meetings of each two patches together, the lower patch named first."""
        low, high = self.patches.min(axis=1), self.patches.max(axis=1)
        order = numpy.lexsort((high, low))
        breaks = numpy.flatnonzero((numpy.diff(low[order]) != 0) | (numpy.diff(high[order]) != 0)) + 1
        return [((int(low[part[0]]), int(high[part[0]])), part) for part in numpy.split(order, breaks) if len(part)]


class Patchwork(msgspec.Struct, frozen=True, eq=False):
    """Exemplars at one pitch with the patches laid from them on a target of one period."""

    grids: tuple[Grid, ...]
    placements: tuple[Placement, ...]
    pitch: float
    period: tuple[float, float]

    def under(self, patch: int, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], shift: Sequence[int] = (0, 0), /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features one patch holds at texels of the target, and which of them it may show."""
        placement = self.placements[patch]
        return self.grids[placement.source].under(placement.located(rows, columns, self.pitch, self.period) + numpy.asarray(shift)[:, None])

    def aligned(self, owners: NDArray[numpy.int32], fixed: frozenset[int], generator: numpy.random.Generator, /, *, relief: bool) -> Generator[float, None, Self]:
        """Slides each patch by at most one texel to where it agrees best with those it meets, yielding the share done."""
        seams = Seams.of(owners)
        rows, columns = seams.rows.T.ravel(), seams.columns.T.ravel()
        sides = numpy.concatenate((seams.patches, seams.patches))
        order = numpy.argsort(numpy.concatenate((sides[:, 0], sides[:, 1])), stable=True)
        starts = numpy.searchsorted(numpy.concatenate((sides[:, 0], sides[:, 1]))[order], numpy.arange(len(self.placements) + 1))
        steps = sorted(((down, across) for down in (-1, 0, 1) for across in (-1, 0, 1)), key=lambda step: abs(step[0]) + abs(step[1]))

        def slid(held: Self, patch: int, /) -> Self:
            around = order[starts[patch] : starts[patch + 1]]
            if patch in fixed or not len(around):
                return held
            chosen = generator.choice(around, 1500, replace=False) if len(around) > 1500 else around
            texel, second = chosen % len(rows), chosen >= len(rows)
            other = numpy.where(second, sides[texel, 0], sides[texel, 1])
            theirs, shown = numpy.zeros((len(texel), held.grids[0].values.shape[2]), numpy.float32), numpy.zeros(len(texel), numpy.bool)
            for neighbor in numpy.unique(other).tolist():
                here = other == neighbor
                theirs[here], shown[here] = held.under(neighbor, rows[texel[here]], columns[texel[here]])

            def apart(step: tuple[int, int], /) -> float:
                own, usable = held.under(patch, rows[texel], columns[texel], step)
                both = usable & shown
                difference = (own - theirs)[both]
                leveled = difference - numpy.median(difference, axis=0) * (numpy.arange(difference.shape[1]) < relief) if both.any() else difference
                return (float(numpy.linalg.norm(leveled, axis=1).sum()) + 4.0 * float((~both).sum())) / len(both)

            down, across = min(steps, key=apart)
            before = held.placements[patch]
            after = msgspec.structs.replace(before, of=(before.of[0] + across * self.pitch, before.of[1] + down * self.pitch))
            return msgspec.structs.replace(held, placements=(*held.placements[:patch], after, *held.placements[patch + 1 :]))

        held = self
        for patch in range(len(self.placements)):
            held = slid(held, patch)
            yield (patch + 1) / len(self.placements)
        return held

    def raised(self, owners: NDArray[numpy.int32], fixed: frozenset[int], /) -> NDArray[numpy.float64]:
        """Finds what to add to the first feature of each patch so that neighbors meet at one level."""
        seams = Seams.of(owners)

        def step(first: int, second: int, part: NDArray[numpy.intp], /) -> tuple[float, float]:
            sides = [self.under(patch, seams.rows[part].ravel(), seams.columns[part].ravel()) for patch in (first, second)]
            both = sides[0][1] & sides[1][1]
            return (float(numpy.median((sides[0][0] - sides[1][0])[both, 0])), math.sqrt(both.sum())) if both.any() else (0.0, 0.0)

        pairs = seams.grouped()
        steps = [step(first, second, part) for (first, second), part in pairs]
        count = len(self.placements)
        system = numpy.zeros((len(pairs) + count, count))
        across = numpy.arange(len(pairs))
        weights = numpy.asarray([weight for _, weight in steps])
        system[across, [first for (first, _), _ in pairs]], system[across, [second for (_, second), _ in pairs]] = -weights, weights
        system[len(pairs) + numpy.arange(count), numpy.arange(count)] = numpy.where(numpy.isin(numpy.arange(count), sorted(fixed)), 1e6, 1e-3)
        aims = numpy.concatenate(([offset * weight for offset, weight in steps], numpy.zeros(count)))
        return numpy.asarray(numpy.linalg.lstsq(system, aims)[0], numpy.float64)

    def traced(self, owners: NDArray[numpy.int32], fixed: NDArray[numpy.bool], /, *, relief: bool, reach: int = 3) -> Generator[float, None, NDArray[numpy.int32]]:
        """Moves each seam by up to `reach` texels to where the two patches it joins differ least, yielding the share done."""
        shape = owners.shape
        seams = Seams.of(owners)
        disk = numpy.asarray([(down, across) for down in range(-reach, reach + 1) for across in range(-reach, reach + 1) if down**2 + across**2 <= reach**2])
        found = owners.copy()
        pairs = seams.grouped()
        for index, ((first, second), part) in enumerate(pairs):
            yield index / len(pairs)
            down = (seams.rows[part, :1] + disk[:, 0]) % shape[0]
            across = (seams.columns[part, :1] + disk[:, 1]) % shape[1]
            band = numpy.unique(down * shape[1] + across)
            rows, columns = numpy.divmod(band, shape[1])
            inside = ((owners[rows, columns] == first) | (owners[rows, columns] == second)) & ~fixed[rows, columns]
            band, rows, columns = band[inside], rows[inside], columns[inside]
            if not len(band):
                continue
            here = found[rows, columns] == second
            (one, one_held), (two, two_held) = self.under(first, rows, columns), self.under(second, rows, columns)
            both = one_held & two_held
            difference = one - two
            difference[:, :relief] -= numpy.median(difference[both, :relief], axis=0) if both.any() else 0.0
            cost = numpy.where(both, numpy.linalg.norm(difference, axis=1), 4.0)

            def beside(down: int, across: int, /) -> NDArray[numpy.intp]:
                following = (rows + down) % shape[0] * shape[1] + (columns + across) % shape[1]
                place = numpy.minimum(numpy.searchsorted(band, following), len(band) - 1)
                return numpy.where(band[place] == following, place, -1)

            below, right, above, left = beside(1, 0), beside(0, 1), beside(-1, 0), beside(0, -1)
            rim = (numpy.stack((below, right, above, left)) < 0).any(axis=0)
            ends = numpy.concatenate((below, right))
            begins = numpy.tile(numpy.arange(len(band)), 2)[ends >= 0]
            ends = ends[ends >= 0]
            steps = cost[begins] + cost[ends]
            new, old = (rim & here) | ~one_held, (rim & ~here) | ~two_held
            taken = cut(new & two_held, old & ~new, begins, ends, numpy.zeros_like(steps), steps, steps, numpy.zeros(len(band)))
            found[rows, columns] = numpy.where(taken, second, first)
        return found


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
    beside_old, beside_new = old[begins] & free[ends], new[ends] & free[begins]
    numpy.add.at(alone, ends[beside_old], linked[beside_old])
    numpy.subtract.at(alone, begins[beside_new], linked[beside_new])
    between = free[begins] & free[ends]
    count = int(free.sum())
    place = numpy.cumsum(free) - 1
    alone = alone[free]
    dear, cheap = (alone > 0.0).nonzero()[0], (alone < 0.0).nonzero()[0]
    source, sink = count, count + 1
    tails = numpy.concatenate((place[ends[between]], dear, numpy.full(len(cheap), source)))
    heads = numpy.concatenate((place[begins[between]], numpy.full(len(dear), sink), cheap))
    costs = numpy.concatenate((linked[between], alone[dear], -alone[cheap]))
    flows = numpy.rint(costs * (2.0**29 / max(float(costs.sum()), 1e-9))).astype(numpy.int32)
    flowing = flows > 0
    graph = coo_array((flows[flowing], (tails[flowing], heads[flowing])), shape=(count + 2, count + 2)).tocsr()
    left = graph - maximum_flow(graph, source, sink).flow
    left.eliminate_zeros()
    taken = numpy.zeros(count + 2, numpy.bool)
    taken[breadth_first_order(left, source, return_predecessors=False)] = True
    chosen = new.copy()
    chosen[free] = taken[:count]
    return chosen


def cut_window(
    shape: tuple[int, int], new: NDArray[numpy.bool], old: NDArray[numpy.bool], begins: NDArray[numpy.intp], ends: NDArray[numpy.intp], kept: Costs, entering: Costs, leaving: Costs, lean: Costs, /
) -> NDArray[numpy.bool]:
    """Cuts a whole window by rows and columns, a large one at half its size first and then within a few texels of that line."""
    rows, columns = shape
    if rows * columns <= 48 * 48:
        return cut(new, old, begins, ends, kept, entering, leaving, lean)
    half = ((rows + 1) // 2, (columns + 1) // 2)
    down, across = numpy.divmod(numpy.arange(rows * columns), columns)
    block = down // 2 * half[1] + across // 2
    count = half[0] * half[1]
    forced, barred = (numpy.bincount(block, marked, count) > 0.0 for marked in (new, old))
    outward = block[begins] != block[ends]
    pairs, member = numpy.unique(block[begins[outward]] * count + block[ends[outward]], return_inverse=True)
    apart, entered, left = (numpy.bincount(member, cost[outward], len(pairs)).astype(numpy.float64) for cost in (kept, entering, leaving))
    leaning = (numpy.bincount(block, lean, count) - numpy.bincount(block[begins[~outward]], kept[~outward], count)).astype(numpy.float64)
    rough = cut_window(half, forced, barred & ~forced, pairs // count, pairs % count, apart, entered, left, leaning)[block].reshape(shape)
    near = binary_dilation(rough, iterations=3) & ~binary_erosion(rough, iterations=3, border_value=1)
    settled = ~near.ravel() & ~(new | old)
    return cut(new | (settled & rough.ravel()), old | (settled & ~rough.ravel()), begins, ends, kept, entering, leaving, lean)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
