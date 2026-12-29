"""Texture synthesis from exemplars: patches laid, cut and slid until a target of known size is covered with the least visible seams."""

from collections.abc import Generator, Iterable, Mapping, Sequence
from dataclasses import dataclass
from functools import cache, reduce
from itertools import chain, cycle, product, starmap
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

from rasm.rasters.files.buffers import map_row_bands
from rasm.rasters.sampling.noise import rng, Seed
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive, Unit
from rasm.records.hashes import content_hash
from rasm.records.progress import portion
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.synthesis.exemplars import Candidates, compared, distance, Exemplar, Features, Placement, Scan, spacing, stretched, summed
from rasm.textures.synthesis.plans import PatchPlan, read_patches, seams

# --- [VALUES] ---------------------------------------------------------------------------

_BARE: Final = 1e3

# --- [TYPES] ----------------------------------------------------------------------------


class Guide(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Painted planes that steer what becomes of a target, each of any resolution and stretched over it.

    - `direction`: `(rows, columns, 2)` way the grain runs, x to the right and y up, its length from 0 where unpainted to 1
    - `amount`: `(rows, columns)` from 0 for the places of the exemplars with least of their `amount` to 1 for those with most, NaN where unpainted
    - `wanted`: Values asked of a property by its exchange name, `(rows, columns, lanes)`, NaN where unpainted. An identity asks for its own label
    - `strength`: How much a mismatch with these three counts beside a visible seam
    - `kept`: Texels that stay as an earlier plan shows them, none where left out
    - `covered`: Texels to cover, all of them where left out
    """

    direction: Plane | None = None
    amount: Plane | None = None
    wanted: Mapping[str, Plane] = MappingProxyType({})
    strength: NonNegative = 4.0
    kept: NDArray[numpy.bool] | None = None
    covered: NDArray[numpy.bool] | None = None


@dataclass(slots=True, eq=False, kw_only=True)
class _Target:
    """What is being covered, coarse at first and then finer and finer. Its arrays change in place as patches land.

    - `plan`: Patches so far, over the margin of a target that does not repeat as well
    - `settled`: Earlier plans as fine as the target is to be, each with the texels that keep its patches and seams
    - `shown`: Oriented texel each texel shows, -1 where bare, and `raised` what its height is raised by
    - `free`: Texels a patch may take
    - `uses`: Times the target shows each texel of the exemplars
    - `bias`: What it costs to take a patch from each exemplar, and `reuse` to show a place of it again
    - `datum`: Meters for one unit of raised height, 0 where patches keep their own
    """

    sources: tuple[Exemplar, ...]
    features: Features
    candidates: Candidates
    plan: PatchPlan
    settled: tuple[tuple[PatchPlan, NDArray[numpy.bool]], ...]
    shown: NDArray[numpy.intp]
    raised: Plane
    free: NDArray[numpy.bool]
    wanted: Plane
    painted: Plane
    uses: Plane
    bias: tuple[float, ...]
    reuse: float
    datum: float
    generator: numpy.random.Generator

    @property
    def bare(self) -> NDArray[numpy.bool]:
        """Texels still to be covered."""
        return self.free & (self.plan.owners < 0)

    # --- [COVERING]

    def texels(self, origin: tuple[int, int], shape: tuple[int, int], /) -> tuple[NDArray[numpy.intp], ...]:
        """Rows and columns of a window on a target that repeats."""
        return numpy.ix_(*((first + numpy.arange(count)) % size for first, count, size in zip(origin, shape, self.plan.owners.shape, strict=True)))

    def seen(self, shown: NDArray[numpy.intp], raised: "Plane | float", /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features of oriented texels as raised, and which of them a patch may show."""
        values, usable = self.candidates.look(shown)
        values[..., 0] += raised
        return values, usable

    def aside(self, place: tuple[NDArray[numpy.intp], ...], index: NDArray[numpy.intp], /) -> Plane:
        """What it costs that oriented texels are not what a guide asks there, a bare one nothing."""
        difference = self.wanted[place] - self.candidates.guides(index)
        cost = (self.painted[place] * numpy.square(difference)).sum(axis=2)
        return numpy.asarray(self.candidates.strength * cost * (index >= 0), numpy.float32)

    def joints(self, place: tuple[NDArray[numpy.intp], ...], old: Plane, new: Plane, /) -> Plane:
        """Cost between `neighbors` of a window, `(3, pairs)`: as they are, with the second one new, and with the first one new. A bare side costs nothing."""
        shown, raised, laid = self.shown[place], self.raised[place], self.plan.owners[place] >= 0

        def along(first: "tuple[slice[int | None, int | None, None], ...]", second: "tuple[slice[int | None, int | None, None], ...]", step: int, /) -> Plane:
            (beyond, goes), (before, came) = self.seen(shown[first] + step, raised[first]), self.seen(shown[second] - step, raised[second])
            kept = (distance(old[first], before, came) + distance(beyond, old[second], goes)) * (laid[first] & laid[second])
            entering = (distance(old[first], new[first]) + distance(beyond, new[second], goes)) * laid[first]
            leaving = (distance(new[first], before, came) + distance(new[second], old[second])) * laid[second]
            return numpy.stack((kept, entering, leaving)).reshape(3, -1)

        return numpy.concatenate((along(numpy.s_[:-1, :], numpy.s_[1:, :], self.candidates.shape[1]), along(numpy.s_[:, :-1], numpy.s_[:, 1:], 1)), axis=1)

    def flaws(self) -> Plane:
        """What each texel costs: the seams it meets below and to its right, what a guide asks of it in vain, and far more where it is still to be covered."""
        (rows, columns), bare = self.plan.owners.shape, self.bare

        def found(band: "slice[int, int, None]", /) -> Plane:
            shape = band.stop - band.start + 1, columns + 1
            place = self.texels((band.start, 0), shape)
            old, _ = self.seen(self.shown[place], self.raised[place])
            seen = summed(neighbors(shape)[0], self.joints(place, old, old)[0], math.prod(shape)).reshape(shape)
            return (seen + self.aside(place, self.shown[place]) + _BARE * bare[place])[:-1, :-1]

        return numpy.concatenate(map_row_bands(found, rows, 4 * columns * self.candidates.values.shape[1]))

    def fits(self, place: tuple[NDArray[numpy.intp], ...], shape: tuple[int, int], known: Plane, shared: NDArray[numpy.bool], count: int, /) -> list[tuple[int, int, int]]:
        """Finds places near the best for a window, chosen by chance among those almost as good."""
        costs = self.candidates.costs(known, shared[..., None].astype(numpy.float32), self.wanted[place], self.painted[place], self.free[place][..., None].astype(numpy.float32))
        if not costs:
            return []
        near, sizes = (shape[0] // 2, shape[1] // 2), self.candidates.sizes
        shares = numpy.split(self.uses[:-1], numpy.cumsum([math.prod(size) for size in sizes])[:-1])
        crowded = [(self.reuse * uniform_filter(share.reshape(size), near, mode="nearest") + bias).ravel() for share, size, bias in zip(shares, sizes, self.bias, strict=True)]
        dear = numpy.append(numpy.concatenate(crowded), 0.0)

        def told(number: int, cost: Plane, /) -> tuple[Plane, NDArray[numpy.intp]]:
            total = (cost + dear[self.candidates.texels[self.candidates.window(number, *near, (cost.shape[0], cost.shape[1]))]]).ravel()
            good = numpy.argpartition(total, min(4000, total.size - 1))[:4000]
            return total[good], numpy.column_stack((numpy.full(len(good), number), *numpy.divmod(good, cost.shape[1])))

        totals, places = map(numpy.concatenate, zip(*starmap(told, costs.items()), strict=True))
        chosen: list[tuple[int, int, int]] = []
        for number, row, column in chain((places[totals.argmin()].tolist(),), places[self.generator.permutation(numpy.flatnonzero(totals <= totals.min() * 1.15 + 0.02))].tolist()):
            if len(chosen) >= count:
                break
            if all(number != other or abs(row - down) + abs(column - across) > 3 for other, down, across in chosen):
                chosen.append((number, row, column))
        return chosen

    def cover(self, origin: tuple[int, int], shape: tuple[int, int], core: NDArray[numpy.bool], count: int, /) -> bool:
        """Cuts the best of `count` fits into a window where it is seen least, over what is bare and its `core`, where that lowers what the target costs. Answers whether one was laid."""
        place = self.texels(origin, shape)
        shown, free, laid = self.shown[place], self.free[place], self.plan.owners[place] >= 0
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
            costs, lean = self.joints(place, old, new), scale * (self.aside(place, index) - aside)
            barred = ~(usable & free) | (rim & laid)
            taken = cut_window(shape, (renewed & ~barred).ravel(), barred.ravel(), costs, lean.ravel())
            kept, entering, leaving = costs
            after = numpy.where(taken[begins], numpy.where(taken[ends], 0.0, leaving), numpy.where(taken[ends], entering, kept))
            taken = taken.reshape(shape)
            spent = self.uses[self.candidates.texels[index[taken]]].sum() - numpy.maximum(0.0, self.uses[self.candidates.texels[shown[taken & laid]]] - 1.0).sum()
            change = (after - kept).sum(dtype=numpy.float64) + lean[taken].sum() + self.reuse * scale * spent - _BARE * (taken & ~laid).sum()
            return float(change), self.candidates.placed(number, row, column, shape, origin, raised * self.datum), raised, taken, index

        best = min(starmap(tried, self.fits(place, shape, old, laid & ~renewed, count)), key=lambda trial: trial[0], default=None)
        if best is None or best[0] > -1e-3:
            return False
        _, placement, raised, taken, index = best
        self.plan = msgspec.structs.replace(self.plan, placements=(*self.plan.placements, placement))
        self.lay(tuple(numpy.broadcast_to(part, shape)[taken] for part in place), index[taken], len(self.plan.placements) - 1, raised)
        return True

    def lay(self, place: tuple[NDArray[numpy.intp], ...], index: NDArray[numpy.intp], patch: int, raised: float, /) -> None:
        """Puts a patch on texels of the target."""
        before = self.shown[place]
        numpy.subtract.at(self.uses, self.candidates.texels[before[before >= 0]], 1.0)
        numpy.add.at(self.uses, self.candidates.texels[index], 1.0)
        self.plan.owners[place], self.shown[place], self.raised[place] = patch, index, raised

    def fill(self, patch: tuple[int, int], overlap: float, effort: float, /) -> Generator[float]:
        """Covers the target outward from what it already holds, then goes over its worst places in windows of three sizes, yielding the share done."""
        size, step = numpy.asarray(self.plan.owners.shape), numpy.maximum(1.0, numpy.asarray(patch) * (1.0 - overlap))
        counts, bare = numpy.ceil(size / step).astype(int), self.plan.owners < 0
        bare[0, 0] &= not bare.all()
        far = distance_transform_edt(numpy.tile(bare, (3, 3)))[size[0] : 2 * size[0], size[1] : 2 * size[1]]
        cells = (numpy.indices(tuple(counts)).reshape(2, -1) * size[:, None] // counts[:, None] + self.generator.integers(size)[:, None]) % size[:, None]
        places = cells.T[numpy.argsort(far[*cells])].tolist()
        for done, (row, column) in enumerate(places):
            yield 0.4 * done / len(places)
            self.cover((row - patch[0] // 2, column - patch[1] // 2), patch, numpy.zeros(patch, numpy.bool), 3)
        tries, tried, idle = round(effort * float(self.free.sum() / step.prod())), 0, 0
        labels = (numpy.arange(size[0]) * counts[0] // size[0])[:, None] * counts[1] + numpy.arange(size[1]) * counts[1] // size[1]
        for scale in cycle((1.6, 1.0, 0.6)):
            flaws = uniform_filter(self.flaws(), (max(3, patch[0] // 3), max(3, patch[1] // 3)), mode="wrap")
            worst = [place for place in sorted(maximum_position(flaws, labels, numpy.arange(len(places))), key=lambda place: -flaws[place]) if flaws[place] > 0.0]
            left = max(len(worst) if self.bare.any() else 0, tries - tried)
            if idle == 3 or left <= 0 or not worst:
                break
            height, width = numpy.minimum(size, numpy.maximum(16, numpy.rint(numpy.multiply(patch, scale)))).astype(int).tolist()
            down, across = numpy.ogrid[-1 : 1 : height * 1j, -1 : 1 : width * 1j]
            core, better = (abs(down) < 0.4) & (abs(across) < 0.4), False
            for row, column in worst[:left]:
                yield 0.4 + 0.6 * min(1.0, tried / max(tries, 1))
                tried += 1
                better |= self.cover((int(row) - height // 2, int(column) - width // 2), (height, width), core, 4)
            idle = 0 if better else idle + 1

    def start(self, begun: NDArray[numpy.int32], stays: NDArray[numpy.bool], /) -> Outcome[None]:
        """Lays the patches of an earlier plan where they still show usable texels, which one that stays has to."""
        for number in numpy.unique(begun[begun >= 0]).tolist():
            place, placement = (begun == number).nonzero(), self.plan.placements[number]
            index = self.candidates.index(placement, *place, self.plan.period)
            usable = self.candidates.look(index)[1]
            if stays[place][~usable].any():
                return Error(Fault.of(Reason.UNMET, Synthesis, placement, member="usable texels under a patch that stays"))
            self.lay(tuple(part[usable] for part in place), index[usable], number, placement.datum / self.datum if self.datum else 0.0)
        return Ok(None)

    # --- [REFINING]

    def refine(self) -> Generator[float, None, Outcome[None]]:
        """Halves the distance between texels, then slides the patches and moves the seams to where they show least, but for those of an earlier plan that keep their place, yielding the share done."""
        pitch, shape = self.plan.pitch / 2.0, (2 * self.plan.owners.shape[0], 2 * self.plan.owners.shape[1])
        read = Scan.of(self.sources, pitch, [channel.exchange for channel in self.features.channels])
        if isinstance(read, Error):
            return read
        yield 0.0
        stays = _staying(self.settled, pitch, shape)
        owners = numpy.where(stays >= 0, stays, self.plan.owners.repeat(2, axis=0).repeat(2, axis=1))
        self.plan = msgspec.structs.replace(self.plan, owners=owners, pitch=pitch)
        met = seams(self.plan)
        yield from portion(self.slide(read.ok, met, frozenset(numpy.unique(stays).tolist())), start=0.0, share=0.5)
        yield from portion(self.trace(read.ok, met, stays < 0), start=0.5, share=0.5)
        return Ok(None)

    def slide(self, scans: tuple[Scan, ...], met: tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32]], still: frozenset[int], /) -> Generator[float]:
        """Slides each patch by at most one texel to where it agrees best with those it meets, yielding the share done."""
        (rows, columns, patches), pitch, period, count = met, self.plan.pitch, self.plan.period, len(self.plan.placements)
        one, other = (numpy.tile(side, 2) for side in patches)
        steps = sorted(product((-1, 0, 1), repeat=2), key=lambda step: abs(step[0]) + abs(step[1]))
        for patch, before in enumerate(self.plan.placements):
            yield patch / count
            meetings = numpy.flatnonzero((one == patch) | (other == patch))
            if patch in still or not len(meetings):
                continue
            chosen = self.generator.choice(meetings, min(len(meetings), 1500), replace=False)
            place, across = (rows.ravel()[chosen], columns.ravel()[chosen]), numpy.where(one[chosen] == patch, other[chosen], one[chosen])
            theirs, shown = read_patches(self.plan, scans, across, *place, order=1)
            beside, slides = self.features.along(theirs), [msgspec.structs.replace(before, of=(before.of[0] + right * pitch, before.of[1] + down * pitch)) for down, right in steps]
            read = (scans[before.source].read(slide, *place, pitch, period, order=1) for slide in slides)
            apart = [self.features.apart(self.features.along(own), beside, usable & shown).mean() for own, usable in read]
            held = self.plan.placements
            self.plan = msgspec.structs.replace(self.plan, placements=(*held[:patch], slides[int(numpy.argmin(apart))], *held[patch + 1 :]))

    def trace(self, scans: tuple[Scan, ...], met: tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32]], free: NDArray[numpy.bool], /, *, reach: int = 3) -> Generator[float]:
        """Moves each seam by up to `reach` texels to where the two patches it joins differ least, yielding the share done."""
        (rows, columns, patches), (height, width), shown, count = met, self.plan.owners.shape, self.plan.owners.ravel(), len(self.plan.placements)
        disk = numpy.asarray([step for step in product(range(-reach, reach + 1), repeat=2) if math.hypot(*step) <= reach]).T
        low, high = numpy.sort(patches.astype(numpy.int64), axis=0)
        pairs, member = numpy.unique(low * count + high, return_inverse=True)
        for done, (pair, part) in enumerate(zip(pairs.tolist(), numpy.split(numpy.argsort(member, stable=True), numpy.cumsum(numpy.bincount(member))[:-1]), strict=False)):
            yield done / len(pairs)
            first, second = divmod(pair, count)
            near = numpy.unique((rows[0, part, None] + disk[0]) % height * width + (columns[0, part, None] + disk[1]) % width)
            band = near[((shown[near] == first) | (shown[near] == second)) & free.ravel()[near]]
            if not len(band):
                continue
            down, across = numpy.divmod(band, width)
            (one, held), (two, other) = (read_patches(self.plan, scans, numpy.full(len(band), patch, numpy.int32), down, across, order=1) for patch in (first, second))
            cost = self.features.apart(self.features.along(one), self.features.along(two), held & other)
            following = numpy.stack([(down + step) % height * width + (across + side) % width for step, side in ((1, 0), (0, 1), (-1, 0), (0, -1))])
            beside = numpy.minimum(numpy.searchsorted(band, following), len(band) - 1)
            beside[band[beside] != following] = -1
            rim, here, ends = (beside < 0).any(axis=0), shown[band] == second, beside[:2].ravel()
            begins, ends = numpy.tile(numpy.arange(len(band)), 2)[ends >= 0], ends[ends >= 0]
            steps, new = cost[begins] + cost[ends], ((rim & here) | ~held) & other
            shown[band] = numpy.where(cut(new, ((rim & ~here) | ~other) & ~new, begins, ends, numpy.stack((numpy.zeros_like(steps), steps, steps)), numpy.zeros(len(band))), second, first)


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
        self, exemplars: Sequence[Exemplar], /, *, guide: Guide | None = None, earlier: PatchPlan | None = None, changed: NDArray[numpy.bool] | None = None, anew: bool = False
    ) -> Generator[float, None, Outcome[PatchPlan]]:
        """Chooses patches for the target.

        `earlier` is a plan to go on from, finished or stopped, or patches an author placed. Its exemplars come
        first in the same order. What the guide keeps of it stays as it is, to the last bit. Texels further than half
        a patch from those `changed` keep their patches and seams, and none do where it is left out. The others start
        from its patches and change where that brings the guide out or hides a seam, and `anew` lays them again instead.

        Closing the generator stops the work, and once patches are being laid `close` returns the plan so
        far, coarse and bare where nothing lies yet. Given as `earlier`, it is taken up where it stopped.

        Returns:
            Plan that shows any property over the target, or a fault for an exemplar of unknown size, an earlier plan of another extent, or a target its usable texels cannot cover.

        Yields:
            Share done.
        """
        sources, guide = tuple(exemplars), guide or Guide()
        unsized, names = tuple(index for index, item in enumerate(sources) if item.pitch <= 0.0), Features.names(sources, self.weights) if sources else ()
        if unsized or not names:
            return Error(Fault.of(Reason.ABSENT, Exemplar, unsized, member="width or pitch" if unsized else "property that varies"))
        finest = self.pitch or min(item.pitch for item in sources)
        longest = max(max(item.maps.extent) * item.pitch for item in sources) / finest
        halvings = next(level for level in range(32) if longest / 2**level <= 384.0 or (min(self.size) / finest / 2 ** (level + 1) < 96.0 and longest / 2**level <= 1024.0))
        pitch = finest * 2**halvings
        read = Scan.of(sources, pitch, names)
        if isinstance(read, Error):
            return read
        yield 0.0
        scans, features = read.ok, Features.of(read.ok, self.weights)
        values = [features.along(numpy.concatenate([scan.whole(name) for name in names], axis=2)) for scan in scans]
        inner, patch, shape = self._extent(values, scans, pitch, earlier)
        period, wanted = (shape[1] * pitch, shape[0] * pitch), _guided(sources, scans, values, guide, pitch, patch, inner)
        if isinstance(wanted, Error):
            return wanted
        if earlier is not None and not numpy.allclose(earlier.period, period):
            return Error(Fault.of(Reason.OUTSIDE, Synthesis, earlier.period, member=f"an earlier plan of the period {period}"))
        yield 0.0

        # --- [COVERING]

        plan = PatchPlan(placements=(), owners=numpy.full((1, 1), -1, numpy.int32), pitch=pitch, period=period) if earlier is None else earlier
        near = numpy.ones(inner, numpy.bool) if changed is None else stretched(changed, inner)
        far = distance_transform_edt(~near) > min(patch) / 2.0 if near.any() else ~near
        still = [mask for mask in (guide.kept, far) if mask is not None and earlier is not None]
        stays = _staying(((plan, mask) for mask in still), pitch, shape)
        kept = None if earlier is None or guide.kept is None else _exact(earlier, guide.kept, finest)
        unchanged = None if earlier is None else _exact(earlier, far, finest)
        settled = tuple(held for held in (kept, unchanged) if held is not None)
        begun = stays if anew else plan.at(pitch, shape=shape).owners
        laid = [plan.placements[number] for number in numpy.unique(begun[begun >= 0])]
        candidates = Candidates.of(sources, scans, values, wanted.ok[2], laid, pitch, turned=guide.direction is not None, relief=features.relief, strength=guide.strength)
        yield 0.0
        blank = [(0, extent - used) for extent, used in zip(shape, inner, strict=True)]
        active = numpy.pad(numpy.ones(inner, numpy.bool) if guide.covered is None else stretched(guide.covered, inner), blank)
        heaviest = max(1e-9, *(item.weight for item in sources))
        target = _Target(
            sources=sources,
            features=features,
            candidates=candidates,
            plan=msgspec.structs.replace(plan, owners=numpy.full(shape, -1, numpy.int32), pitch=pitch),
            settled=settled,
            shown=numpy.full(shape, -1, numpy.intp),
            raised=numpy.zeros(shape, numpy.float32),
            free=active & (stays < 0),
            wanted=numpy.pad(wanted.ok[0], (*blank, (0, 0))),
            painted=numpy.pad(wanted.ok[1], (*blank, (0, 0))),
            uses=numpy.zeros(len(candidates.values), numpy.float32),
            bias=tuple(-0.2 * math.log(max(item.weight, 1e-9) / heaviest) for item in sources),
            reuse=self.reuse,
            datum=1.0 / float(features.basis[0, 0]) if self.leveled and features.relief and features.basis[0, 0] else 0.0,
            generator=rng(content_hash(Synthesis), self.seed),
        )
        started = target.start(numpy.where(active | (stays >= 0), begun, -1), stays >= 0)
        if isinstance(started, Error):
            return started

        def chosen() -> Outcome[PatchPlan]:
            ends = (extent if wraps else round(length / target.plan.pitch) for extent, wraps, length in zip(target.plan.owners.shape, self.periodic, self.size[::-1], strict=True))
            owners, reach = target.plan.owners[tuple(map(slice, ends))], max(patch) * pitch / 2.0 if self.leveled else 0.0
            return Ok(msgspec.structs.replace(target.plan, owners=owners, reach=reach, feather=self.feather, held=kept))

        try:
            yield from portion(target.fill(patch, self.overlap, self.effort), start=0.0, share=0.7)
            if missing := int(target.bare.sum()):
                return Error(Fault.of(Reason.UNMET, Synthesis, missing, member="usable exemplar texels for the whole target"))
            for level in range(halvings):
                refined = yield from portion(target.refine(), start=0.7 + 0.3 * level / halvings, share=0.3 / halvings)
                if isinstance(refined, Error):
                    return refined
        except GeneratorExit:
            return chosen()
        return chosen()

    def _extent(self, values: list[Plane], scans: tuple[Scan, ...], pitch: float, earlier: PatchPlan | None, /) -> tuple[tuple[int, int], tuple[int, int], tuple[int, int]]:
        """Rows and columns of the target, of a patch, and of the target with the margin that keeps the ends of one that does not repeat apart."""
        alike, repeats = zip(*(spacing(plane, scan.usable) for plane, scan in zip(values, scans, strict=True)), strict=True)
        least = numpy.min([scan.usable.shape for scan in scans], axis=0)
        steps = [next((repeat[axis] for repeat in repeats if repeat[axis] is not None), None) if self.whole and self.periodic[axis] else None for axis in (0, 1)]
        rows, columns = (max(1, round(max(1, round(length / pitch / step)) * step if step is not None else length / pitch)) for length, step in zip(self.size[::-1], steps, strict=True))
        measured = numpy.clip(4.0 * numpy.median(alike, axis=0), numpy.maximum(24, least / 6.0), numpy.maximum(24, least / 2.5)) if self.patch is None else numpy.asarray(self.patch[::-1]) / pitch
        height, width = numpy.minimum(numpy.maximum(3, numpy.rint(measured)), numpy.minimum(least, numpy.maximum(3, numpy.multiply((rows, columns), 0.75)))).astype(int).tolist()
        around = (rows + math.ceil(1.6 * height), columns + math.ceil(1.6 * width)) if earlier is None else (round(earlier.period[1] / pitch), round(earlier.period[0] / pitch))
        return (rows, columns), (height, width), (rows if self.periodic[0] else around[0], columns if self.periodic[1] else around[1])


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CUTS]


def cut(
    new: NDArray[numpy.bool],
    old: NDArray[numpy.bool],
    begins: NDArray[numpy.intp],
    ends: NDArray[numpy.intp],
    costs: NDArray[numpy.float32 | numpy.float64],
    lean: NDArray[numpy.float32 | numpy.float64],
    /,
) -> NDArray[numpy.bool]:
    """Finds the texels a new patch takes so that everything it costs is least.

    Texels marked `new` are taken and those marked `old` are not. `lean` is what taking a texel adds
    by itself. A pair of neighbors costs nothing with both taken, and what a row of `costs` states with
    neither, with the second alone and with the first alone.

    Returns:
        Which texels the new patch takes.
    """
    alone, (kept, entering, leaving) = lean.astype(numpy.float64), costs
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
    limits = numpy.concatenate((linked[between], alone[dear], -alone[cheap]))
    flows = numpy.rint(limits * (2.0**29 / max(float(limits.sum()), 1e-9))).astype(numpy.int32)
    graph = coo_array((flows, (tails, heads)), shape=(count + 2, count + 2)).tocsr()
    graph.eliminate_zeros()
    left = graph - maximum_flow(graph, source, sink).flow
    left.eliminate_zeros()
    taken = numpy.zeros(count + 2, numpy.bool)
    taken[breadth_first_order(left, source, return_predecessors=False)] = True
    chosen = new.copy()
    chosen[free] = taken[:count]
    return chosen


def cut_window(
    shape: tuple[int, int], new: NDArray[numpy.bool], old: NDArray[numpy.bool], costs: NDArray[numpy.float32 | numpy.float64], lean: NDArray[numpy.float32 | numpy.float64], /
) -> NDArray[numpy.bool]:
    """Cuts a window whose pairs are its `neighbors`, a large one at half its size first and then within a few texels of that line."""
    begins, ends = neighbors(shape)
    if math.prod(shape) <= 48 * 48:
        return cut(new, old, begins, ends, costs, lean)
    half = (shape[0] + 1) // 2, (shape[1] + 1) // 2
    down, across = numpy.divmod(numpy.arange(len(new)), shape[1])
    block, (first, second) = down // 2 * half[1] + across // 2, neighbors(half)
    apart = block[begins] != block[ends]
    keys = first * len(new) + second
    order = numpy.argsort(keys)
    pairs = order[numpy.searchsorted(keys, block[begins[apart]] * len(new) + block[ends[apart]], sorter=order)]
    within = summed(block[begins[~apart]], costs[0, ~apart], math.prod(half))
    forced, barred, leaning = (summed(block, plane, math.prod(half)) for plane in (new, old, lean))
    rough = cut_window(half, forced > 0.0, (barred > 0.0) & (forced == 0.0), numpy.stack([summed(pairs, cost[apart], len(first)) for cost in costs]), leaning - within)
    coarse = rough[block]
    line = coarse.reshape(shape)
    settled = (~binary_dilation(line, iterations=3) | binary_erosion(line, iterations=3, border_value=1)).ravel() & ~(new | old)
    return cut(new | (settled & coarse), old | (settled & ~coarse), begins, ends, costs, lean)


@cache
def neighbors(shape: tuple[int, int], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp]]:
    """Every texel of a window with the one below it, then every texel with the one to its right."""
    index = numpy.arange(math.prod(shape)).reshape(shape)
    return numpy.concatenate((index[:-1].ravel(), index[:, :-1].ravel())), numpy.concatenate((index[1:].ravel(), index[:, 1:].ravel()))


# --- [HELD]


def _staying(settled: Iterable[tuple[PatchPlan, NDArray[numpy.bool]]], pitch: float, shape: tuple[int, int], /) -> NDArray[numpy.int32]:
    """Patch at each texel of a raster that some plan settles, -1 at the others."""
    return reduce(numpy.maximum, (plan.at(pitch, shape=shape, mask=mask).owners for plan, mask in settled), numpy.full(shape, -1, numpy.int32))


def _exact(plan: PatchPlan, kept: NDArray[numpy.bool], pitch: float, /) -> tuple[PatchPlan, NDArray[numpy.bool]] | None:
    """Finds the finished plan that shows what stays of another, with those texels, so that one made over many others holds one of them alone."""
    before, mask = plan.held or (None, kept)
    within, finished = kept & stretched(mask, (kept.shape[0], kept.shape[1])), plan.pitch <= pitch * (1.0 + 1e-6)
    if before is not None and not (finished and (kept & ~within).any()):
        return _exact(before, within, pitch)
    return (plan, kept) if finished and kept.any() else None


# --- [GUIDES]


def _guided(
    sources: tuple[Exemplar, ...], scans: tuple[Scan, ...], values: list[Plane], guide: Guide, pitch: float, patch: tuple[int, int], shape: tuple[int, int], /
) -> Outcome[tuple[Plane, Plane, list[Plane]]]:
    """Lays a guide over the coarse target: what it asks, how much, and the same measures of each exemplar, each spread as far as a compared feature is."""
    grain = [_grain(plane, scan.usable, min(patch) / 6.0) for plane, scan in zip(values, scans, strict=True)] if guide.direction is not None or guide.amount is not None else []
    told: list[tuple[NDArray[numpy.float32 | numpy.float64], NDArray[numpy.bool | numpy.float32 | numpy.float64], Sequence[NDArray[numpy.float32 | numpy.float64]]]] = [
        (numpy.zeros((*shape, 0)), numpy.zeros((*shape, 0)), [numpy.zeros((*scan.usable.shape, 0)) for scan in scans])
    ]

    def ask(sought: Plane, shown: Sequence[NDArray[numpy.float32 | numpy.float64]], /) -> None:
        unit = numpy.maximum(numpy.concatenate([plane.reshape(-1, sought.shape[2]) for plane in shown]).std(axis=0), 1e-6)
        told.append((sought / unit, numpy.isfinite(sought), [plane / unit for plane in shown]))

    if guide.direction is not None:
        vectors = stretched(guide.direction, shape)
        angle = 2.0 * numpy.arctan2(-vectors[..., 1], vectors[..., 0])
        told.append((numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=2), numpy.linalg.norm(vectors, axis=2, keepdims=True).repeat(2, axis=2), [moment for moment, _ in grain]))
    if guide.amount is not None:
        amounts = (detail if item.amount is None else stretched(item.amount, detail.shape) for item, (_, detail) in zip(sources, grain, strict=True))
        wide = [gaussian_filter(plane, min(patch) / 4.0, mode="nearest") for plane in amounts]
        ends = numpy.cumsum([plane.size for plane in wide])
        ranks = (rankdata(numpy.concatenate([plane.ravel() for plane in wide])) - 0.5) / ends[-1]
        parts = numpy.split(ranks, ends[:-1])
        ask(stretched(guide.amount, shape)[..., None], [part.reshape(*plane.shape, 1) for part, plane in zip(parts, wide, strict=True)])
    read = Scan.of(sources, pitch, guide.wanted.keys())
    if isinstance(read, Error):
        return read
    for name, plane in guide.wanted.items():
        channel, sought, shown = sources[0].maps.listing.channels[name], stretched(plane, shape), [scan.whole(name) for scan in read.ok]
        if channel.transform is Transform.IDENTITY:
            stated = numpy.all(numpy.isfinite(sought), axis=2)
            labels = numpy.unique(sought[stated], axis=0)
            if missing := [label.tolist() for label in labels if not any(numpy.all(item.maps[name] == label, axis=2).any() for item in sources)]:
                return Error(Fault.of(Reason.ABSENT, Exemplar, missing, member=name))
            borne = [numpy.all(held[..., None, :] == labels, axis=3).astype(numpy.float32) for held in (sought, *shown)]
            sought, shown = numpy.where(stated[..., None], borne[0], numpy.nan), borne[1:]
        elif channel.color:
            sought, *shown = (compared(channel, held) for held in (sought, *shown))
        ask(sought, shown)
    targets, weights, samples = zip(*told, strict=True)
    wanted, painted = (numpy.nan_to_num(numpy.concatenate(planes, axis=2, dtype=numpy.float32), copy=False) for planes in (targets, weights))
    return Ok((wanted, painted, [numpy.concatenate(planes, axis=2, dtype=numpy.float32) for planes in zip(*samples, strict=True)]))


def stroke_directions(painted: NDArray[numpy.bool], /) -> Plane:
    """Way each line of a drawing runs, as `Guide.direction` takes it, for a mask of what a brush covered."""
    moment, _ = _grain(painted[..., None].astype(numpy.float32), numpy.ones_like(painted), max(1.0, 2.0 * float(distance_transform_edt(painted).max())))
    angle = numpy.arctan2(moment[..., 1], moment[..., 0]) / 2.0
    return numpy.where(painted[..., None], numpy.stack((numpy.cos(angle), -numpy.sin(angle)), axis=2), 0.0).astype(numpy.float32)


def _grain(values: Plane, usable: NDArray[numpy.bool], spread: float, /) -> tuple[Plane, Plane]:
    """Way the grain runs around each texel, as a vector at twice its angle from right toward down, and how much detail there is."""
    held = numpy.where(usable[..., None], values, values[usable].mean(axis=0))
    across, down = (sobel(held, axis=axis, mode="nearest") for axis in (1, 0))
    right, below, both = (gaussian_filter((one * other).sum(axis=2), spread, mode="nearest") for one, other in ((across, across), (down, down), (across, down)))
    moment = -numpy.stack((right - below, 2.0 * both), axis=2) / numpy.maximum(right + below, 1e-12)[..., None]
    length = numpy.linalg.norm(moment, axis=2, keepdims=True)
    return moment / numpy.maximum(length, max(float(numpy.quantile(length, 0.9)), 1e-6)), numpy.sqrt(right + below)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Guide", "Synthesis", "stroke_directions"]
