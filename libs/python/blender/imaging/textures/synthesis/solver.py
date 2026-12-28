"""Texture synthesis from exemplars: patches laid, cut and slid until a target of known size is covered with the least visible seams."""

from collections.abc import Generator, Mapping, Sequence
from functools import cache
from itertools import accumulate, chain, cycle, pairwise, product, starmap
import math
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import binary_dilation, binary_erosion, distance_transform_edt, gaussian_filter, maximum_position, sobel, uniform_filter
from scipy.sparse import coo_array
from scipy.sparse.csgraph import breadth_first_order, maximum_flow
from scipy.stats import rankdata

from rasm.rasters.files.buffers import by_rows
from rasm.rasters.sampling.noise import rng, Seed
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive, Unit
from rasm.records.hashes import content_hash
from rasm.records.progress import portion
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.synthesis.exemplars import Exemplar, Patchwork, Placement, Scan, stretched
from rasm.textures.synthesis.matching import Candidates, distance, Features, spacing
from rasm.textures.synthesis.plans import around, PatchPlan, seams

# --- [VALUES] ---------------------------------------------------------------------------

_BARE: Final = 1e3
_SIDES: Final = ((numpy.s_[:-1, :], numpy.s_[1:, :]), (numpy.s_[:, :-1], numpy.s_[:, 1:]))

# --- [TYPES] ----------------------------------------------------------------------------

type Costs = NDArray[numpy.float32 | numpy.float64]
type Place = tuple[NDArray[numpy.intp], NDArray[numpy.intp]]


class Guide(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Painted planes that steer which patches go where, each of any resolution and stretched over the target.

    - `direction`: `(rows, columns, 2)` way the grain runs, x to the right and y up, its length from 0 where unpainted to 1
    - `amount`: `(rows, columns)` from 0 for the places of the exemplars with least of their `amount` to 1 for those with most, NaN where unpainted
    - `wanted`: Values asked of a property by its exchange name, `(rows, columns, lanes)`, NaN where unpainted. An identity asks for its own label
    - `strength`: How much a mismatch with the guide counts beside a visible seam
    """

    direction: Plane | None = None
    amount: Plane | None = None
    wanted: Mapping[str, Plane] = MappingProxyType({})
    strength: NonNegative = 1.0


class _Canvas(msgspec.Struct, frozen=True, eq=False):
    """Coarse target being covered. Its arrays and its patches change in place as patches land.

    - `owners`: Patch of each texel, -1 where bare
    - `shown`: Oriented texel it shows, and `raised` what its height is raised by
    - `free`: Texels a patch may take
    - `uses`: Times the target shows each texel of the exemplars, `shares` the same by exemplar over its rows and columns
    - `bias`: What it costs to take a patch from each exemplar, and `reuse` to show a place of it again
    - `datum`: Meters for one unit of raised height, 0 where patches keep their own
    """

    candidates: Candidates
    placements: list[Placement]
    owners: NDArray[numpy.int32]
    shown: NDArray[numpy.intp]
    raised: Plane
    free: NDArray[numpy.bool]
    wanted: Plane
    painted: Plane
    uses: Plane
    shares: tuple[Plane, ...]
    bias: tuple[float, ...]
    reuse: float
    datum: float
    generator: numpy.random.Generator

    def texels(self, origin: tuple[int, int], shape: tuple[int, int], /) -> Place:
        """Rows and columns of a window on a target that repeats."""
        rows, columns = numpy.ix_(*((first + numpy.arange(count)) % size for first, count, size in zip(origin, shape, self.owners.shape, strict=True)))
        return rows, columns

    def seen(self, shown: NDArray[numpy.intp], raised: "Plane | float", /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features of oriented texels as raised, and which of them a patch may show."""
        values, usable = self.candidates.look(shown)
        values[..., 0] += raised
        return values, usable

    def aside(self, place: Place, index: NDArray[numpy.intp], /) -> Plane:
        """What it costs that oriented texels are not what a guide asks there, a bare one nothing."""
        return self.candidates.strength * (self.painted[place] * numpy.square(self.wanted[place] - self.candidates.guides(index))).sum(axis=2) * (index >= 0)

    def joints(self, place: Place, old: Plane, new: Plane, /) -> tuple[Costs, Costs, Costs]:
        """Cost between neighbors of a window: as they are, with the second one new, and with the first one new. A bare side costs nothing."""
        shown, raised, laid = self.shown[place], self.raised[place], self.owners[place] >= 0

        def along(first: tuple[slice, ...], second: tuple[slice, ...], step: int, /) -> tuple[Costs, Costs, Costs]:
            (beyond, goes), (before, came) = self.seen(shown[first] + step, raised[first]), self.seen(shown[second] - step, raised[second])
            kept = (distance(old[first], before, came) + distance(beyond, old[second], goes)) * (laid[first] & laid[second])
            entering = (distance(old[first], new[first]) + distance(beyond, new[second], goes)) * laid[first]
            leaving = (distance(new[first], before, came) + distance(new[second], old[second])) * laid[second]
            return kept.ravel(), entering.ravel(), leaving.ravel()

        kept, entering, leaving = map(numpy.concatenate, zip(*(along(*sides, step) for sides, step in zip(_SIDES, (self.candidates.shape[1], 1), strict=True)), strict=True))
        return kept, entering, leaving

    def flaws(self) -> Plane:
        """What each texel costs: the seams it meets below and to its right, what a guide asks of it in vain, and far more where it is still to be covered."""
        rows, columns = self.owners.shape

        def found(band: "slice[int, int, None]", /) -> Plane:
            shape = band.stop - band.start + 1, columns + 1
            place = self.texels((band.start, 0), shape)
            old, _ = self.seen(self.shown[place], self.raised[place])
            seen = numpy.bincount(neighbors(shape)[0], self.joints(place, old, old)[0], math.prod(shape)).reshape(shape)
            return (seen + self.aside(place, self.shown[place]) + _BARE * (self.free[place] & (self.owners[place] < 0)))[:-1, :-1]

        return numpy.concatenate(by_rows(found, rows, 4 * columns * self.candidates.values.shape[1]))

    def fits(self, place: Place, shape: tuple[int, int], known: Plane, shared: NDArray[numpy.bool], count: int, /) -> list[tuple[int, int, int]]:
        """Finds places near the best for a window, chosen by chance among those almost as good."""
        costs = self.candidates.costs(known, shared[..., None].astype(numpy.float32), self.wanted[place], self.painted[place], self.free[place][..., None].astype(numpy.float32))
        if not costs:
            return []
        near = shape[0] // 2, shape[1] // 2
        crowded = numpy.concatenate([*((self.reuse * uniform_filter(share, near, mode="nearest") + bias).ravel() for share, bias in zip(self.shares, self.bias, strict=True)), (0.0,)])

        def told(number: int, cost: Plane, /) -> tuple[Plane, NDArray[numpy.intp]]:
            total = (cost + crowded[self.candidates.texels[self.candidates.window(number, *near, (cost.shape[0], cost.shape[1]))]]).ravel()
            good = numpy.argpartition(total, min(4000, total.size - 1))[:4000]
            return total[good], numpy.column_stack((numpy.full(len(good), number), *numpy.divmod(good, cost.shape[1])))

        totals, places = map(numpy.concatenate, zip(*starmap(told, costs.items()), strict=True))
        chosen: list[tuple[int, int, int]] = []
        for number, row, column in chain((places[totals.argmin()].tolist(),), places[self.generator.permutation(numpy.flatnonzero(totals <= totals.min() * 1.15 + 0.02))].tolist()):
            if len(chosen) < count and all(number != other or abs(row - down) + abs(column - across) > 3 for other, down, across in chosen):
                chosen.append((number, row, column))
        return chosen

    def cover(self, origin: tuple[int, int], shape: tuple[int, int], core: NDArray[numpy.bool], count: int, /) -> bool:
        """Cuts the best of `count` fits into a window where it is seen least, over what is bare and its `core`, where that lowers what the target costs. Answers whether one was laid."""
        place = self.texels(origin, shape)
        shown, free, laid = self.shown[place], self.free[place], self.owners[place] >= 0
        renewed = free & (core | ~laid)
        if not renewed.any():
            return False
        old, _ = self.seen(shown, self.raised[place])
        scale, aside = 4.0 / math.sqrt(math.prod(shape)), self.aside(place, shown)
        rim, (begins, ends) = numpy.pad(numpy.zeros((shape[0] - 2, shape[1] - 2), numpy.bool), 1, constant_values=True), neighbors(shape)

        def tried(number: int, row: int, column: int, /) -> tuple[float, Placement, float, NDArray[numpy.bool], NDArray[numpy.intp]]:
            """What a fit takes, and how much more the whole target would then cost."""
            index = self.candidates.window(number, row, column, shape)
            new, usable = self.candidates.look(index)
            both = laid & usable
            raised = float(numpy.median((old[..., 0] - new[..., 0])[both])) if self.candidates.relief and both.any() else 0.0
            new[..., 0] += raised
            (kept, entering, leaving), lean = self.joints(place, old, new), scale * (self.aside(place, index) - aside)
            barred = ~(usable & free) | (rim & laid)
            taken = cut_window(shape, (renewed & ~barred).ravel(), barred.ravel(), kept, entering, leaving, lean.ravel())
            after = numpy.choose(2 * taken[begins] + taken[ends], (kept, entering, leaving, 0.0))
            taken = taken.reshape(shape)
            spent = self.uses[self.candidates.texels[index[taken]]].sum() - numpy.maximum(0.0, self.uses[self.candidates.texels[shown[taken & laid]]] - 1.0).sum()
            change = (after - kept).sum(dtype=numpy.float64) + lean[taken].sum() + self.reuse * scale * spent - _BARE * (taken & ~laid).sum()
            return float(change), self.candidates.placed(number, row, column, shape, origin, raised * self.datum), raised, taken, index

        trials = sorted(starmap(tried, self.fits(place, shape, old, laid & ~renewed, count)), key=lambda trial: trial[0])
        if not trials or trials[0][0] > -1e-3:
            return False
        _, placement, raised, taken, index = trials[0]
        self.placements.append(placement)
        self.lay(tuple(numpy.broadcast_to(part, shape)[taken] for part in place), index[taken], len(self.placements) - 1, raised)
        return True

    def lay(self, place: Place, index: NDArray[numpy.intp], patch: int, raised: float, /) -> None:
        """Puts a patch on texels of the target."""
        before = self.shown[place]
        numpy.subtract.at(self.uses, self.candidates.texels[before[before >= 0]], 1.0)
        numpy.add.at(self.uses, self.candidates.texels[index], 1.0)
        self.owners[place], self.shown[place], self.raised[place] = patch, index, raised

    def fill(self, patch: tuple[int, int], overlap: float, effort: float, /) -> Generator[float]:
        """Covers the target outward from what it already holds, then goes over its worst places in windows of three sizes, yielding the share done."""
        size, step = numpy.asarray(self.owners.shape), numpy.maximum(1.0, numpy.asarray(patch) * (1.0 - overlap))
        counts, bare = numpy.ceil(size / step).astype(int), self.owners < 0
        bare[0, 0] &= not bare.all()
        far = distance_transform_edt(numpy.tile(bare, (3, 3)))[size[0] : 2 * size[0], size[1] : 2 * size[1]]
        cells = (numpy.indices(tuple(counts)).reshape(2, -1) * size[:, None] // counts[:, None] + self.generator.integers(size)[:, None]) % size[:, None]
        for done, (row, column) in enumerate(cells.T[numpy.argsort(far[*cells])].tolist()):
            yield 0.4 * done / cells.shape[1]
            self.cover((row - patch[0] // 2, column - patch[1] // 2), patch, numpy.zeros(patch, numpy.bool), 3)
        tries, tried, idle = round(effort * self.free.sum() / math.prod(step)), 0, 0
        labels = (numpy.arange(size[0]) * counts[0] // size[0])[:, None] * counts[1] + numpy.arange(size[1]) * counts[1] // size[1]
        for scale in cycle((1.6, 1.0, 0.6)):
            flaws = uniform_filter(self.flaws(), (max(3, patch[0] // 3), max(3, patch[1] // 3)), mode="wrap")
            worst = [place for place in sorted(maximum_position(flaws, labels, numpy.arange(cells.shape[1])), key=lambda place: -flaws[place]) if flaws[place] > 0.0]
            bare = int((self.free & (self.owners < 0)).any()) and len(worst)
            if idle == 3 or max(bare, tries - tried) <= 0 or not worst:
                break
            height, width = numpy.minimum(size, numpy.maximum(16, numpy.rint(numpy.multiply(patch, scale)))).astype(int).tolist()
            down, across = numpy.ogrid[-1 : 1 : height * 1j, -1 : 1 : width * 1j]
            core, better = (abs(down) < 0.4) & (abs(across) < 0.4), False
            for row, column in worst[: max(bare, tries - tried)]:
                yield 0.4 + 0.6 * min(1.0, tried / max(tries, 1))
                tried += 1
                better |= self.cover((int(row) - height // 2, int(column) - width // 2), (height, width), core, 4)
            idle = 0 if better else idle + 1


class Synthesis(msgspec.Struct, frozen=True, kw_only=True):
    """How a target is made from exemplars.

    - `size`: Meters across and down
    - `whole`: Whether an axis that repeats takes the nearest whole number of the exemplars' own repeats in place of its exact size, as courses of brick need
    - `pitch`: Meters between texels, those of the finest exemplar where left out
    - `periodic`: Whether the rows and the columns of the target repeat
    - `patch`: Meters across and down of a patch, measured from the exemplars where left out
    - `overlap`: Share of a patch laid over the ones before it
    - `reuse`: What it costs to show a place of an exemplar again, beside a visible seam
    - `effort`: Replacements tried for each patch once the target is covered
    - `weights`: How much a mismatch counts in a property by its exchange name, 1 where left out
    - `leveled`: Whether patches shift in tone and height until they meet
    - `feather`: Meters over which two patches mix across their seam
    """

    size: tuple[Positive, Positive]
    whole: bool = True
    pitch: Positive | None = None
    periodic: tuple[bool, bool] = (True, True)
    patch: tuple[Positive, Positive] | None = None
    overlap: Unit = 0.45
    reuse: NonNegative = 0.15
    effort: NonNegative = 3.0
    weights: Mapping[str, NonNegative] = MappingProxyType({})
    leveled: bool = True
    feather: NonNegative = 0.0
    seed: Seed = 0

    def solve(
        self, exemplars: Sequence[Exemplar], /, *, guide: Guide | None = None, held: tuple[PatchPlan, NDArray[numpy.bool]] | None = None, covered: NDArray[numpy.bool] | None = None
    ) -> Generator[float, None, Outcome[PatchPlan]]:
        """Chooses patches for the whole target, or for the part of it in `covered`.

        `held` is an earlier plan, or patches an author placed, with a mask of what stays. Its exemplars
        come first in the same order. Masks and painted planes stretch over the target.

        Closing the generator stops the work, and once patches are being laid `close` returns the plan so
        far, coarse and bare where nothing lies yet. Held, it is taken up where it stopped, under any guide:
        its patches start the target, those in the mask stay, and every seam is traced at the finer texels.

        Returns:
            Plan that shows any property over the target, or a fault for an exemplar of unknown size, an earlier plan of another extent, or a target its usable texels cannot cover.

        Yields:
            Share done.
        """
        sources, guide = tuple(exemplars), guide or Guide()
        unsized = tuple(index for index, item in enumerate(sources) if item.pitch <= 0.0)
        if unsized or not sources:
            return Error(Fault.of(Reason.ABSENT, Exemplar, unsized, member="width or pitch") if unsized else Fault.of(Reason.ABSENT, Synthesis, member="exemplar"))
        pitch = self.pitch or min(item.pitch for item in sources)
        longest = max(max(item.maps.extent) * item.pitch for item in sources) / pitch
        halvings = next(level for level in range(32) if longest / 2**level <= 384.0 or (min(self.size) / pitch / 2 ** (level + 1) < 96.0 and longest / 2**level <= 1024.0))
        coarse, names = pitch * 2**halvings, Features.names(sources, self.weights)
        read = completed(Scan.of(item, coarse, names) for item in sources) if names else Error(Fault.of(Reason.ABSENT, Exemplar, member="property that varies"))
        if isinstance(read, Error):
            return read
        scans, features = read.ok, Features.of(read.ok, self.weights)
        values = [features.along(numpy.concatenate([scan.whole(name) for name in names], axis=2)) for scan in scans]
        yield 0.0

        # --- [EXTENT]

        alike, repeats = zip(*(spacing(plane, scan.usable) for plane, scan in zip(values, scans, strict=True)), strict=True)
        least = numpy.min([scan.usable.shape for scan in scans], axis=0)
        steps = [next((repeat[axis] for repeat in repeats if repeat[axis] is not None), None) if self.whole and self.periodic[axis] else None for axis in (0, 1)]
        inner = [max(1, round(max(1, round(length / coarse / step)) * step if step is not None else length / coarse)) for length, step in zip(self.size[::-1], steps, strict=True)]
        measured = numpy.clip(4.0 * numpy.median(alike, axis=0), numpy.maximum(24, least / 6.0), numpy.maximum(24, least / 2.5)) if self.patch is None else numpy.asarray(self.patch[::-1]) / coarse
        height, width = numpy.minimum(numpy.maximum(3, numpy.rint(measured)), numpy.minimum(least, numpy.maximum(3, numpy.multiply(inner, 0.75)))).astype(int).tolist()
        rows, columns = shape = tuple(extent if wraps else extent + math.ceil(1.6 * edge) for extent, wraps, edge in zip(inner, self.periodic, (height, width), strict=True))
        period = (columns * coarse, rows * coarse)
        if held is not None and not numpy.allclose(held[0].period, period):
            return Error(Fault.of(Reason.OUTSIDE, Synthesis, held[0].period, member=f"an earlier plan of the period {period}"))
        stopped = held is not None and held[0].pitch > pitch * (1.0 + 1e-6)
        exact = held[0].held if held is not None and stopped else held

        # --- [COVERING]

        match _guided(sources, scans, values, guide, coarse, (height, width), (inner[0], inner[1])):
            case Error() as refused:
                return refused
            case Ok((wanted, painted, shown)):
                pass
        yield 0.0
        circle = tuple(math.tau * step / 24 for step in range(24)) if guide.direction is not None else (0.0,)
        ways = [
            Placement.turned(index, of=(0.0, 0.0), at=(0.0, 0.0), turn=turn, mirrored=mirrored)
            for index, item in enumerate(sources)
            for mirrored in ((False, True) if item.mirrored else (False,))
            for turn in (circle if item.turns is None else item.turns)
        ]
        stays, placements = numpy.maximum(_staying(held, shape, coarse), _staying(exact, shape, coarse)), [] if held is None else list(held[0].placements)
        begun = _staying((held[0], numpy.ones((1, 1), numpy.bool)), shape, coarse) if held is not None and stopped else stays
        kept = {patch: placements[patch] for patch in numpy.unique(begun[begun >= 0]).tolist()}
        every = {(way.source, way.derivative): way for way in (*ways, *kept.values())}
        candidates = Candidates.of(scans, values, shown, tuple(every.values()), len(ways), coarse, turned=guide.direction is not None, relief=features.relief, strength=guide.strength)
        yield 0.0
        blank = [(0, extent - used) for extent, used in zip(shape, inner, strict=True)]
        active = numpy.pad(numpy.ones(inner, numpy.bool) if covered is None else stretched(covered, (inner[0], inner[1])), blank)
        heaviest, unit = max(1e-9, *(item.weight for item in sources)), float(features.basis[0, 0]) if features.relief else 0.0
        uses = numpy.zeros(len(candidates.values), numpy.float32)
        canvas = _Canvas(
            candidates=candidates,
            placements=placements,
            owners=numpy.full(shape, -1, numpy.int32),
            shown=numpy.full(shape, -1, numpy.intp),
            raised=numpy.zeros(shape, numpy.float32),
            datum=1.0 / unit if self.leveled and unit else 0.0,
            free=active & (stays < 0),
            wanted=numpy.pad(wanted, (*blank, (0, 0))),
            painted=numpy.pad(painted, (*blank, (0, 0))),
            uses=uses,
            shares=tuple(uses[first:last].reshape(scan.usable.shape) for (first, last), scan in zip(pairwise(accumulate((scan.usable.size for scan in scans), initial=0)), scans, strict=True)),
            bias=tuple(-0.2 * math.log(max(item.weight, 1e-9) / heaviest) for item in sources),
            reuse=self.reuse,
            generator=rng(content_hash(Synthesis), self.seed),
        )
        for patch, placement in kept.items():
            texels = (begun == patch).nonzero()
            index = candidates.index(placement, *texels, period)
            if not candidates.look(index)[1].all():
                return Error(Fault.of(Reason.UNMET, Synthesis, placement, member="usable texels under a held patch"))
            canvas.lay(texels, index, patch, placement.datum * unit)
        owners, work = canvas.owners, Patchwork(scans, placements, coarse, period)

        try:
            yield from portion(canvas.fill((height, width), self.overlap, self.effort), start=0.0, share=0.7)
            if missing := int((active & (owners < 0)).sum()):
                return Error(Fault.of(Reason.UNMET, Synthesis, missing, member="usable exemplar texels for the whole target"))

            # --- [REFINING]

            for level in range(halvings - 1, -1, -1):
                finer, start, share = pitch * 2**level, 0.7 + 0.3 * (halvings - 1 - level) / halvings, 0.15 / halvings
                read = completed(Scan.of(item, finer, names) for item in sources)
                if isinstance(read, Error):
                    return read
                yield start
                stays, owners = _staying(exact, (2 * owners.shape[0], 2 * owners.shape[1]), finer), owners.repeat(2, axis=0).repeat(2, axis=1)
                numpy.copyto(owners, stays, where=stays >= 0)
                work, met = Patchwork(read.ok, work.placements, finer, period), seams(owners, owners.shape)
                work = yield from portion(_aligned(work, features, met, frozenset(numpy.unique(stays).tolist()), canvas.generator), start=start, share=share)
                yield from portion(_trace(work, features, owners, met, stays < 0), start=start + share, share=share)
        except GeneratorExit:
            pass
        limits = (extent if wraps else round(length / work.pitch) for extent, wraps, length in zip(owners.shape, self.periodic, self.size[::-1], strict=True))
        return Ok(
            PatchPlan(
                exemplars=sources,
                placements=tuple(work.placements),
                owners=owners[tuple(slice(limit) for limit in limits)],
                pitch=work.pitch,
                period=period,
                reach=max(height, width) * coarse / 2.0 if self.leveled else 0.0,
                feather=self.feather,
                held=exact,
            )
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CUTS]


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


# --- [REFINING]


def _staying(held: tuple[PatchPlan, NDArray[numpy.bool]] | None, shape: tuple[int, int], pitch: float, /) -> NDArray[numpy.int32]:
    """Patch of an earlier plan at each texel of a target that stays, -1 at the others."""
    if held is None:
        return numpy.full(shape, -1, numpy.int32)
    plan, mask = held
    at = [((numpy.arange(count) + 0.5) * pitch / plan.pitch).astype(numpy.intp) for count in shape]
    under = numpy.ix_(*(numpy.minimum(texels, size - 1) * kept // size for texels, size, kept in zip(at, plan.owners.shape, mask.shape, strict=True)))
    return numpy.where(mask[under], around(plan.owners, plan.extent, *at), -1)


def _aligned(work: Patchwork, features: Features, met: tuple[NDArray[numpy.intp], ...], still: frozenset[int], generator: numpy.random.Generator, /) -> Generator[float, None, Patchwork]:
    """Slides each patch by at most one texel to where it agrees best with those it meets, yielding the share done."""
    rows, columns, patches = met
    one, other = (numpy.tile(side, 2) for side in patches)
    steps = sorted(product((-1, 0, 1), repeat=2), key=lambda step: abs(step[0]) + abs(step[1]))
    held = list(work.placements)
    for patch, before in enumerate(held):
        yield patch / len(held)
        meetings = numpy.flatnonzero((one == patch) | (other == patch))
        if patch in still or not len(meetings):
            continue
        chosen = generator.choice(meetings, min(len(meetings), 1500), replace=False)
        place, across = (rows.ravel()[chosen], columns.ravel()[chosen]), numpy.where(one[chosen] == patch, other[chosen], one[chosen])
        theirs, shown = msgspec.structs.replace(work, placements=held).read(across, *place, order=1)
        beside, slides = features.along(theirs), [msgspec.structs.replace(before, of=(before.of[0] + right * work.pitch, before.of[1] + down * work.pitch)) for down, right in steps]
        read = (work.scans[before.source].read(slide, *place, work.pitch, work.period, order=1) for slide in slides)
        held[patch] = slides[int(numpy.argmin([features.apart(features.along(own), beside, usable & shown).mean() for own, usable in read]))]
    return msgspec.structs.replace(work, placements=held)


def _trace(work: Patchwork, features: Features, owners: NDArray[numpy.int32], met: tuple[NDArray[numpy.intp], ...], free: NDArray[numpy.bool], /, *, reach: int = 3) -> Generator[float]:
    """Moves each seam by up to `reach` texels to where the two patches it joins differ least, yielding the share done."""
    (rows, columns, patches), (height, width), shown = met, owners.shape, owners.ravel()
    disk = numpy.asarray([step for step in product(range(-reach, reach + 1), repeat=2) if math.hypot(*step) <= reach]).T
    low, high = numpy.sort(patches.astype(numpy.int64), axis=0)
    pairs, member = numpy.unique(low * len(work.placements) + high, return_inverse=True)
    for done, (pair, part) in enumerate(zip(pairs.tolist(), numpy.split(numpy.argsort(member, stable=True), numpy.cumsum(numpy.bincount(member))[:-1]), strict=False)):
        yield done / len(pairs)
        first, second = divmod(pair, len(work.placements))
        near = numpy.unique((rows[0, part, None] + disk[0]) % height * width + (columns[0, part, None] + disk[1]) % width)
        band = near[((shown[near] == first) | (shown[near] == second)) & free.ravel()[near]]
        if not len(band):
            continue
        down, across = numpy.divmod(band, width)
        (one, held), (two, other) = (work.read(numpy.full(len(band), patch, numpy.int32), down, across, order=1) for patch in (first, second))
        cost = features.apart(features.along(one), features.along(two), held & other)
        following = numpy.stack([(down + step) % height * width + (across + side) % width for step, side in ((1, 0), (0, 1), (-1, 0), (0, -1))])
        beside = numpy.minimum(numpy.searchsorted(band, following), len(band) - 1)
        beside[band[beside] != following] = -1
        rim, here, ends = (beside < 0).any(axis=0), shown[band] == second, beside[:2].ravel()
        begins, ends = numpy.tile(numpy.arange(len(band)), 2)[ends >= 0], ends[ends >= 0]
        steps, new = cost[begins] + cost[ends], ((rim & here) | ~held) & other
        shown[band] = numpy.where(cut(new, ((rim & ~here) | ~other) & ~new, begins, ends, numpy.zeros_like(steps), steps, steps, numpy.zeros(len(band))), second, first)


# --- [GUIDES]


def _guided(
    sources: tuple[Exemplar, ...], scans: tuple[Scan, ...], values: list[Plane], guide: Guide, pitch: float, patch: tuple[int, int], shape: tuple[int, int], /
) -> Outcome[tuple[Plane, Plane, list[Plane]]]:
    """Lays a guide over the coarse target: what it asks, how much, and the same measures of each exemplar, each spread as far as a compared feature is."""
    grain = [_grain(plane, scan.usable, min(patch) / 6.0) for plane, scan in zip(values, scans, strict=True)]
    told = [(numpy.zeros((*shape, 0)), numpy.zeros((*shape, 0)), [numpy.zeros((*scan.usable.shape, 0)) for scan in scans])]

    def ask(sought: Plane, shown: list[Plane], /) -> None:
        unit = numpy.maximum(numpy.concatenate([plane.reshape(-1, sought.shape[2]) for plane in shown]).std(axis=0), 1e-6)
        told.append((sought / unit, numpy.isfinite(sought), [plane / unit for plane in shown]))

    if guide.direction is not None:
        vectors = stretched(guide.direction, shape)
        angle = 2.0 * numpy.arctan2(-vectors[..., 1], vectors[..., 0])
        told.append((numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=2), numpy.linalg.norm(vectors, axis=2, keepdims=True).repeat(2, axis=2), [moment for moment, _ in grain]))
    if guide.amount is not None:
        amounts = (detail if item.amount is None else stretched(item.amount, detail.shape) for item, (_, detail) in zip(sources, grain, strict=True))
        wide = [gaussian_filter(plane, min(patch) / 4.0, mode="nearest") for plane in amounts]
        ranks = (rankdata(numpy.concatenate([plane.ravel() for plane in wide])) - 0.5) / sum(plane.size for plane in wide)
        parts = numpy.split(ranks, numpy.cumsum([plane.size for plane in wide])[:-1])
        ask(stretched(guide.amount, shape)[..., None], [part.reshape(*plane.shape, 1) for part, plane in zip(parts, wide, strict=True)])
    read = completed(Scan.of(item, pitch, guide.wanted) for item in sources)
    if isinstance(read, Error):
        return read
    for name, plane in guide.wanted.items():
        sought, shown = stretched(plane, shape), [scan.whole(name) for scan in read.ok]
        if sources[0].maps.listing.channels[name].transform is Transform.IDENTITY:
            painted = numpy.isfinite(sought).all(axis=2)
            labels = numpy.unique(sought[painted], axis=0)
            if missing := [label.tolist() for label in labels if not any((item.maps[name] == label).all(axis=2).any() for item in sources)]:
                return Error(Fault.of(Reason.ABSENT, Exemplar, missing, member=name))
            borne = [(held[..., None, :] == labels).all(axis=3).astype(numpy.float32) for held in (sought, *shown)]
            sought, shown = numpy.where(painted[..., None], borne[0], numpy.nan), borne[1:]
        ask(sought, shown)
    wanted, painted = (numpy.nan_to_num(numpy.concatenate(planes, axis=2)).astype(numpy.float32) for planes in ([row[side] for row in told] for side in (0, 1)))
    return Ok((wanted, painted, [numpy.concatenate(planes, axis=2).astype(numpy.float32) for planes in zip(*(shown for _, _, shown in told), strict=True)]))


def _grain(values: Plane, usable: NDArray[numpy.bool], spread: float, /) -> tuple[Plane, Plane]:
    """Way the grain runs around each texel, as a vector at twice its angle from right toward down, and how much detail there is."""
    held = numpy.where(usable[..., None], values, values[usable].mean(axis=0))
    across, down = (sobel(held, axis=axis, mode="nearest") for axis in (1, 0))
    right, below, both = (gaussian_filter((one * other).sum(axis=2), spread, mode="nearest") for one, other in ((across, across), (down, down), (across, down)))
    moment = -numpy.stack((right - below, 2.0 * both), axis=2) / numpy.maximum(right + below, 1e-12)[..., None]
    length = numpy.linalg.norm(moment, axis=2, keepdims=True)
    return moment / numpy.maximum(length, max(float(numpy.quantile(length, 0.9)), 1e-6)), numpy.sqrt(right + below)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Guide", "Synthesis"]
