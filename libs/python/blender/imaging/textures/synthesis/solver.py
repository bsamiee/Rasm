"""Texture synthesis from exemplars: patches laid, cut and slid until a target of known size is covered with the least visible seams."""

from collections.abc import Callable, Mapping, Sequence
from functools import cache
from itertools import chain, starmap
import math
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import gaussian_filter, sobel, uniform_filter
from scipy.stats import rankdata

from rasm.rasters.sampling.noise import rng, Seed
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive, Unit
from rasm.records.hashes import content_hash, ContentHash
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.synthesis.exemplars import Exemplar, Features
from rasm.textures.synthesis.matching import Candidates, Fit, spacing, Surroundings
from rasm.textures.synthesis.placements import Grid, Placement
from rasm.textures.synthesis.plans import PatchPlan
from rasm.textures.synthesis.seams import cut_window, Patchwork, Seams

# --- [VALUES] ---------------------------------------------------------------------------

_UNSEEN: Final = 4.0

# --- [TYPES] ----------------------------------------------------------------------------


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


class _Patch(msgspec.Struct, frozen=True, eq=False):
    """A window of the target with the fit laid in it and the height added to it."""

    fit: Fit
    origin: tuple[int, int]
    shape: tuple[int, int]
    datum: float


class _Trial(msgspec.Struct, frozen=True, eq=False):
    """What a fit would take of a window, and how much the whole target would then cost more."""

    patch: _Patch
    taken: NDArray[numpy.bool]
    values: Plane
    aside: Plane
    change: float


class _Canvas(msgspec.Struct, frozen=True, eq=False):
    """Coarse target being covered. Every array is changed in place as patches land."""

    candidates: Candidates
    owners: NDArray[numpy.int32]
    values: Plane
    aside: Plane
    active: NDArray[numpy.bool]
    held: NDArray[numpy.bool]
    wanted: Plane
    painted: Plane
    uses: NDArray[numpy.float32]
    sources: tuple[tuple[int, int], ...]
    patches: list[_Patch]
    pinned: list[int]
    bias: tuple[float, ...]
    generator: numpy.random.Generator
    reuse: float
    guidance: float

    def texels(self, origin: tuple[int, int], shape: tuple[int, int], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp]]:
        """Rows and columns of a window on a target that repeats."""
        rows, columns = self.owners.shape
        down, across = numpy.meshgrid((origin[0] + numpy.arange(shape[0])) % rows, (origin[1] + numpy.arange(shape[1])) % columns, indexing="ij")
        return down, across

    def index(self, patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.bool]]:
        """Oriented texel each patch holds at a texel of the target, and whether it reaches there."""
        size = numpy.asarray(self.owners.shape)
        laid = [self.patches[patch] for patch in range(len(self.patches))]
        ways = [self.candidates.orientations[patch.fit.orientation] for patch in laid]
        table = numpy.asarray([(*patch.origin, patch.fit.row, patch.fit.column, *patch.shape, *way.shape, way.start) for patch, way in zip(laid, ways, strict=True)], dtype=numpy.intp).reshape(-1, 9)[
            patches
        ]
        lead = (size - table[:, 4:6]) // 2
        inside = (numpy.stack((rows, columns), axis=1) - table[:, 0:2] + lead) % size - lead + table[:, 2:4]
        within = ((inside >= 0) & (inside < table[:, 6:8])).all(axis=1)
        down, across = numpy.clip(inside, 0, table[:, 6:8] - 1).T
        found = table[:, 8] + down * table[:, 7] + across
        return found, within & self.candidates.usable[found]

    def under(self, patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features each patch holds at a texel of the target, and whether it may show them."""
        found, held = self.index(patches, rows, columns)
        values = self.candidates.values[found]
        values[:, 0] += numpy.asarray([patch.datum for patch in self.patches], numpy.float32)[patches]
        return values, held

    def meeting(self, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], one: NDArray[numpy.int32], other: NDArray[numpy.int32], /) -> Plane:
        """Cost of two patches meeting between neighboring texels, given as columns of both sides. A side no patch holds costs nothing."""
        both = (one >= 0) & (other >= 0)
        total = numpy.zeros(len(one), numpy.float32)
        for side in (0, 1):
            (first, first_held), (second, second_held) = (self.under(patch[both], rows[both, side], columns[both, side]) for patch in (one, other))
            total[both] += numpy.where(first_held & second_held, numpy.linalg.norm(first - second, axis=1), _UNSEEN)
        return total

    def visible(self) -> Plane:
        """Cost of every seam, at the texel above it or to its left."""
        seams = Seams.of(self.owners)
        total = numpy.zeros(self.owners.shape, numpy.float32)
        numpy.add.at(total, (seams.rows[:, 0], seams.columns[:, 0]), self.meeting(seams.rows, seams.columns, seams.patches[:, 0], seams.patches[:, 1]))
        return total

    def fits(self, origin: tuple[int, int], shape: tuple[int, int], shared: NDArray[numpy.bool], count: int, /) -> list[Fit]:
        """Finds places near the best for a window, chosen by chance among those almost as good."""
        rows, columns = self.texels(origin, shape)
        window = Surroundings(self.values[rows, columns], shared.astype(numpy.float32), self.wanted[rows, columns], self.painted[rows, columns], self.active[rows, columns] & ~self.held[rows, columns])
        starts = numpy.cumsum((0, *(height * width for height, width in self.sources)))
        near = (shape[0] // 2, shape[1] // 2)
        crowded = numpy.concatenate([uniform_filter(self.uses[start : start + size[0] * size[1]].reshape(size), near, mode="nearest").ravel() for start, size in zip(starts, self.sources)])

        def told(number: int, cost: Plane | None, /) -> tuple[Plane, NDArray[numpy.intp]]:
            if cost is None:
                return numpy.zeros(0, numpy.float32), numpy.zeros((0, 3), numpy.intp)
            way = self.candidates.orientations[number]
            middle = self.candidates.under(Fit(number, *near), (cost.shape[0], cost.shape[1]))
            total = cost + self.reuse * crowded[self.candidates.texels[middle]] + self.bias[way.source]
            good = numpy.argpartition(total.ravel(), min(4000, total.size - 1))[:4000]
            return total.ravel()[good], numpy.column_stack((numpy.full(len(good), number), *numpy.divmod(good, cost.shape[1])))

        costs, places = (numpy.concatenate(parts) for parts in zip(*starmap(told, enumerate(self.candidates.mismatches(window, self.guidance))), strict=True))
        if not len(costs):
            return []
        good = numpy.flatnonzero(costs <= costs.min() * 1.15 + 0.02)
        chosen: list[Fit] = []
        for place in chain((int(costs.argmin()),), self.generator.permutation(good)):
            fit = Fit(*places[place].tolist())
            if all(fit.orientation != other.orientation or abs(fit.row - other.row) + abs(fit.column - other.column) > 3 for other in chosen):
                chosen.append(fit)
            if len(chosen) == count:
                break
        return chosen

    def tried(self, origin: tuple[int, int], shape: tuple[int, int], fit: Fit, replaced: NDArray[numpy.bool] | None, /) -> _Trial:
        """Cuts a fit into a window where it is seen least."""
        rows, columns = self.texels(origin, shape)
        owners = self.owners[rows, columns]
        old, laid, free = self.values[rows, columns], owners >= 0, self.active[rows, columns] & ~self.held[rows, columns]
        index = self.candidates.under(fit, shape)
        usable = self.candidates.usable[index] & free
        values = self.candidates.values[index]
        both = laid & usable
        datum = float(numpy.median((old[..., 0] - values[..., 0])[both])) if self.candidates.relief and both.any() else 0.0
        values[..., 0] += datum
        begins, ends = _neighbors(shape)
        flat_owners, flat_rows, flat_columns, flat_old, flat_new = owners.ravel(), rows.ravel(), columns.ravel(), old.reshape(-1, old.shape[2]), values.reshape(-1, values.shape[2])
        apart = numpy.linalg.norm(flat_old - flat_new, axis=1)
        kept = numpy.zeros(len(begins), numpy.float32)
        entering = apart[begins] + apart[ends]
        leaving = entering.copy()
        crossed = numpy.flatnonzero(flat_owners[begins] != flat_owners[ends])
        first, second = begins[crossed], ends[crossed]
        above, below = flat_owners[first], flat_owners[second]
        kept[crossed] = self.meeting(numpy.stack((flat_rows[first], flat_rows[second]), axis=1), numpy.stack((flat_columns[first], flat_columns[second]), axis=1), above, below)

        def beside(patches: NDArray[numpy.int32], near: NDArray[numpy.intp], far: NDArray[numpy.intp], /) -> Plane:
            total = numpy.zeros(len(near), numpy.float32)
            there = patches >= 0
            reached, held = self.under(patches[there], flat_rows[far[there]], flat_columns[far[there]])
            total[there] = apart[near[there]] + numpy.where(held, numpy.linalg.norm(reached - flat_new[far[there]], axis=1), _UNSEEN)
            return total

        entering[crossed], leaving[crossed] = beside(above, first, second), beside(below, second, first)
        aside = (self.painted[rows, columns] * numpy.square(self.wanted[rows, columns] - self.candidates.guided[index])).sum(axis=2)
        scale = 4.0 / math.sqrt(math.prod(shape))
        lean = self.guidance * scale * (aside - numpy.where(laid, self.aside[rows, columns], 0.0)).ravel()
        rim = numpy.ones(shape, numpy.bool)
        rim[1:-1, 1:-1] = False
        barred = ~usable | (rim & laid)
        new = ~barred & (~laid if replaced is None else ~laid | replaced)
        live = ~(barred.ravel()[begins] & barred.ravel()[ends])
        taken = cut_window(shape, new.ravel(), barred.ravel(), begins[live], ends[live], kept[live], entering[live], leaving[live], lean)
        one, two = taken[begins], taken[ends]
        after = numpy.where(one, numpy.where(two, 0.0, leaving), numpy.where(two, entering, kept))
        added = self.uses[self.candidates.texels[index.ravel()[taken]]]
        given = taken & (flat_owners >= 0)
        lost = numpy.maximum(0.0, self.uses[self.candidates.texels[self.index(flat_owners[given], flat_rows[given], flat_columns[given])[0]]] - 1.0)
        change = float(after.sum(dtype=numpy.float64) - kept.sum(dtype=numpy.float64)) + float(lean[taken].sum()) + self.reuse * scale * (float(added.sum()) - float(lost.sum()))
        return _Trial(_Patch(fit, origin, shape, datum), taken.reshape(shape), values, aside, change)

    def hold(self, orientation: int, placement: Placement, mask: NDArray[numpy.bool], pitch: float, period: tuple[float, float], rise: float, /) -> bool:
        """Lays a given patch over a mask and keeps it. Answers whether its exemplar covers the mask."""
        way = self.candidates.orientations[orientation]
        whole = numpy.zeros(self.owners.shape, numpy.bool)
        whole[: mask.shape[0], : mask.shape[1]] = mask
        whole &= self.active & ~self.held
        rows, columns = whole.nonzero()
        (top, height), (left, width) = _arc(rows, len(whole)), _arc(columns, whole.shape[1])
        origin, shape = (top, left), (height, width)
        size = numpy.asarray(self.sources[way.source][::-1]) / 2.0
        corner = placement.located(numpy.asarray([origin[0]]), numpy.asarray([origin[1]]), pitch, period)[::-1, 0] + 0.5
        column, row = numpy.rint(numpy.linalg.inv(placement.jacobian) @ (corner - size) + numpy.asarray(way.shape[::-1]) / 2.0 - 0.5).astype(int).tolist()
        self.patches.append(_Patch(Fit(orientation, row, column), origin, shape, placement.datum * rise))
        self.pinned.append(orientation)
        patch = numpy.full(len(rows), len(self.patches) - 1, numpy.int32)
        values, usable = self.under(patch, rows, columns)
        self.owners[rows, columns], self.values[rows, columns], self.held[rows, columns] = patch, values, True
        numpy.add.at(self.uses, self.candidates.texels[self.index(patch, rows, columns)[0]], 1.0)
        return bool(usable.all())

    def placed(self, patch: int, pitch: float, /) -> Placement:
        """Where a patch lies in meters, by the middle of its window."""
        laid = self.patches[patch]
        fit, origin, shape = laid.fit, laid.origin, laid.shape
        way = self.candidates.orientations[fit.orientation]
        half = numpy.asarray(shape[::-1]) / 2.0
        inside = numpy.asarray(way.derivative) @ (numpy.asarray((fit.column, fit.row)) + half - numpy.asarray(way.shape[::-1]) / 2.0) + numpy.asarray(self.sources[way.source][::-1]) / 2.0
        across, down = ((numpy.asarray(origin[::-1]) + half) * pitch).tolist()
        right, below = (inside * pitch).tolist()
        return Placement(source=way.source, of=(right, below), at=(across, down), derivative=way.derivative)

    def laid(self, trial: _Trial, /) -> None:
        """Puts what a trial takes on the target."""
        rows, columns = (part[trial.taken] for part in self.texels(trial.patch.origin, trial.patch.shape))
        before = self.owners[rows, columns]
        given = before >= 0
        numpy.subtract.at(self.uses, self.candidates.texels[self.index(before[given], rows[given], columns[given])[0]], 1.0)
        numpy.add.at(self.uses, self.candidates.texels[self.candidates.under(trial.patch.fit, trial.patch.shape)[trial.taken]], 1.0)
        self.owners[rows, columns] = len(self.patches)
        self.values[rows, columns], self.aside[rows, columns] = trial.values[trial.taken], trial.aside[trial.taken]
        self.patches.append(trial.patch)

    def covered(self, origin: tuple[int, int], shape: tuple[int, int], replaced: NDArray[numpy.bool] | None = None, /) -> bool:
        """Lays the best of several fits over a window, or where nothing is bare the one that lowers what the target costs. Answers whether one was laid."""
        rows, columns = self.texels(origin, shape)
        laid = self.owners[rows, columns] >= 0
        if replaced is None and not (self.active[rows, columns] & ~laid).any():
            return False
        trials = [self.tried(origin, shape, fit, replaced) for fit in self.fits(origin, shape, laid if replaced is None else laid & ~replaced, 3 if replaced is None else 4)]
        best = min((trial for trial in trials if trial.taken.any()), key=lambda trial: trial.change, default=None)
        if best is None or (replaced is not None and best.change > -1e-3):
            return False
        self.laid(best)
        return True

    def fill(self, shape: tuple[int, int], overlap: float, going: Callable[[float], bool], /) -> bool:
        """Covers the target outward from what it already holds. Answers whether it was let finish."""
        size = numpy.asarray(self.owners.shape)
        counts = numpy.ceil(size / numpy.maximum(1.0, numpy.asarray(shape) * (1.0 - overlap))).astype(int)
        cells = (numpy.indices(tuple(counts)).reshape(2, -1).T * size // counts + self.generator.integers(size)) % size
        seeds = numpy.argwhere(self.owners >= 0)[:: max(1, int((self.owners >= 0).sum()) // 512)] if (self.owners >= 0).any() else cells[:1]
        apart = abs((cells + numpy.asarray(shape) // 2)[:, None] - seeds[None]) % size
        order = numpy.argsort(numpy.square(numpy.minimum(apart, size - apart)).sum(axis=2).min(axis=1))
        for step, cell in enumerate(cells[order].tolist()):
            self.covered((cell[0], cell[1]), shape)
            if not going((step + 1) / len(cells)):
                return False
        for _ in range(4 * len(cells)):
            bare = numpy.argwhere(self.active & (self.owners < 0))
            if not len(bare) or not self.covered((int(bare[0, 0]) - shape[0] // 2, int(bare[0, 1]) - shape[1] // 2), shape):
                break
        return True

    def improve(self, shape: tuple[int, int], moves: int, going: Callable[[float], bool], /) -> bool:
        """Replaces what lies around the most visible seams, in windows of three sizes, wherever that lowers the total. Answers whether it was let finish."""
        rows, columns = self.owners.shape
        patience = numpy.ones((rows, columns), numpy.float32)
        near = (max(3, shape[0] // 3), max(3, shape[1] // 3))
        seen = self.visible()
        idle = 0
        for move in range(moves):
            around = uniform_filter(seen, near, mode="wrap") * patience
            row, column = numpy.unravel_index(int(around.argmax()), around.shape)
            if around[row, column] <= 0.0 or idle > 40:
                break
            height, width = (min(limit, max(16, round(extent * (1.6, 1.0, 0.6)[move % 3]))) for extent, limit in zip(shape, (rows, columns), strict=True))
            origin = (int(row) - height // 2, int(column) - width // 2)
            down, across = numpy.ogrid[:height, :width]
            core = (abs(down - (height - 1) / 2) < 0.2 * height) & (abs(across - (width - 1) / 2) < 0.2 * width)
            free = self.active[self.texels(origin, (height, width))] & ~self.held[self.texels(origin, (height, width))]
            better = self.covered(origin, (height, width), core & free)
            seen, idle = (self.visible(), 0) if better else (seen, idle + 1)
            patience[self.texels((int(row) - near[0] // 2, int(column) - near[1] // 2), near)] *= 0.5
            if not going((move + 1) / moves):
                return False
        return True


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
        self,
        exemplars: Sequence[Exemplar],
        /,
        *,
        guide: Guide | None = None,
        held: Sequence[tuple[Placement, NDArray[numpy.bool]]] = (),
        covered: NDArray[numpy.bool] | None = None,
        progress: Callable[[float], bool] = lambda _: True,
    ) -> Outcome[PatchPlan]:
        """Chooses patches for the whole target, or for the part of it in `covered`.

        `held` patches stay where they are laid, each over its own mask. `progress` is told the share
        done and answers whether to go on. Masks and painted planes stretch over the target.

        Returns:
            Plan that carries any property over the target, or a fault for an exemplar of unknown size, a target its usable texels cannot cover, or a stop.
        """
        sources = tuple(exemplars)
        if not sources:
            return Error(Fault.of(Reason.ABSENT, Synthesis, member="exemplar"))
        unsized = tuple(index for index, item in enumerate(sources) if item.pitch <= 0.0)
        if unsized:
            return Error(Fault.of(Reason.ABSENT, Exemplar, unsized, member="width or pitch"))
        pitch = self.pitch or min(item.pitch for item in sources)
        longest = max(max(item.maps.extent) * item.pitch for item in sources) / pitch
        halvings = next(level for level in range(32) if longest / 2**level <= 384.0 or (min(self.size) / pitch / 2 ** (level + 1) < 96.0 and longest / 2**level <= 1024.0))
        coarse = pitch * 2**halvings

        def solved(features: Features, grids: tuple[Grid, ...], /) -> Outcome[PatchPlan]:
            alike, repeats = zip(*map(spacing, grids), strict=True)
            least = numpy.min([grid.usable.shape for grid in grids], axis=0)
            asked = numpy.asarray(self.size[::-1]) / coarse
            steps = [next((repeat[axis] for repeat in repeats if repeat[axis] is not None), None) if self.whole and self.periodic[axis] else None for axis in (0, 1)]
            inner = numpy.asarray([max(1, round(max(1, round(length / step)) * step if step is not None else length)) for length, step in zip(asked.tolist(), steps, strict=True)])
            measured = numpy.clip(4.0 * numpy.median(alike, axis=0), numpy.maximum(24, least / 6.0), numpy.maximum(24, least / 2.5)) if self.patch is None else numpy.asarray(self.patch[::-1]) / coarse
            rows, columns = numpy.minimum(numpy.maximum(3, numpy.rint(measured)), numpy.minimum(least, numpy.maximum(3, inner * 0.75))).astype(int).tolist()
            size = tuple(int(extent if wraps else extent + math.ceil(1.6 * edge)) for extent, wraps, edge in zip(inner, self.periodic, (rows, columns), strict=True))
            period = (size[1] * coarse, size[0] * coarse)
            target = numpy.s_[0 : int(inner[0]), 0 : int(inner[1])]
            stream = content_hash(Synthesis)
            active = numpy.zeros(size, numpy.bool)
            active[target] = True if covered is None else _stretched(covered, active[target].shape)
            return _guided(sources, grids, guide, coarse, (rows, columns), active[target].shape).bind(
                lambda guides: self._covered(sources, features, grids, guides, tuple(held), active, target, (rows, columns), pitch, halvings, period, stream, progress)
            )

        return Features.of(sources, coarse, self.weights).bind(lambda features: completed(features.grid(item, coarse) for item in sources).bind(lambda grids: solved(features, grids)))

    def _covered(
        self,
        sources: tuple[Exemplar, ...],
        features: Features,
        grids: tuple[Grid, ...],
        guides: "_Guides",
        held: tuple[tuple[Placement, NDArray[numpy.bool]], ...],
        active: NDArray[numpy.bool],
        target: "tuple[slice[int, int, None], slice[int, int, None]]",
        patch: tuple[int, int],
        pitch: float,
        halvings: int,
        period: tuple[float, float],
        stream: ContentHash,
        progress: Callable[[float], bool],
        /,
    ) -> Outcome[PatchPlan]:
        size = active.shape
        coarse = pitch * 2**halvings
        every = tuple(math.tau * step / 24 for step in range(24)) if guides.turned else (0.0,)
        turns = [
            tuple(
                Placement.turned(index, of=(0.0, 0.0), at=(0.0, 0.0), turn=turn, mirrored=mirrored)
                for mirrored in ((False, True) if item.mirrored else (False,))
                for turn in (every if item.turns is None else item.turns)
            )
            for index, item in enumerate(sources)
        ]
        candidates = Candidates.of(grids, guides.shown, turns, [placement for placement, _ in held], axes=2 if guides.turned else 0, relief=features.relief)
        heaviest = max(item.weight for item in sources)
        canvas = _Canvas(
            candidates=candidates,
            owners=numpy.full(size, -1, numpy.int32),
            values=numpy.zeros((*size, candidates.values.shape[1]), numpy.float32),
            aside=numpy.zeros(size, numpy.float32),
            active=active,
            held=numpy.zeros(size, numpy.bool),
            wanted=_padded(guides.wanted, size),
            painted=_padded(guides.painted, size),
            uses=numpy.zeros(sum(grid.usable.size for grid in grids), numpy.float32),
            sources=tuple((grid.usable.shape[0], grid.usable.shape[1]) for grid in grids),
            patches=[],
            pinned=[],
            bias=tuple(-0.2 * math.log(max(item.weight, 1e-9) / heaviest) if heaviest > 0.0 else 0.0 for item in sources),
            generator=rng(stream, self.seed),
            reuse=self.reuse,
            guidance=guides.strength,
        )
        masks = [_stretched(mask, active[target].shape) for _, mask in held]
        for number, ((placement, _), mask) in enumerate(zip(held, masks, strict=True)):
            if mask.any() and not canvas.hold(candidates.searched + number, placement, mask, coarse, period, float(features.basis[0, 0]) if features.relief else 0.0):
                return Error(Fault.of(Reason.UNMET, Synthesis, placement, member="usable texels under a held patch"))
        moves = round(self.effort * active.sum() / math.prod(patch) / (1.0 - self.overlap) ** 2)
        going = canvas.fill(patch, self.overlap, lambda share: progress(0.3 * share)) and canvas.improve(patch, moves, lambda share: progress(0.3 + 0.4 * share))
        if not going:
            return Error(Fault.of(Reason.FAILED, Synthesis, "Its caller stopped it"))
        if bare := int((active & (canvas.owners < 0)).sum()):
            return Error(Fault.of(Reason.UNMET, Synthesis, bare, member="usable exemplar texels for the whole target"))

        kept, owners = numpy.unique(canvas.owners, return_inverse=True)
        kept, owners = kept[kept >= 0], owners.astype(numpy.int32) - int((kept < 0).any())
        placements = tuple(held[patch][0] if patch < len(canvas.pinned) else canvas.placed(patch, coarse) for patch in kept.tolist())
        fixed = frozenset(range(sum(patch < len(canvas.pinned) for patch in kept.tolist())))
        work = Patchwork(grids, placements, coarse, period)

        def refined(state: tuple[Patchwork, NDArray[numpy.int32]], level: int, /) -> Outcome[tuple[Patchwork, NDArray[numpy.int32]]]:
            before, coarser = state
            finer = pitch * 2**level
            owners = coarser.repeat(2, axis=0).repeat(2, axis=1)
            still = numpy.zeros(owners.shape, numpy.bool)
            for _, mask in held:
                still[: target[0].stop * 2 ** (halvings - level), : target[1].stop * 2 ** (halvings - level)] |= _stretched(
                    mask, (target[0].stop * 2 ** (halvings - level), target[1].stop * 2 ** (halvings - level))
                )

            def slid(grids: tuple[Grid, ...], /) -> tuple[Patchwork, NDArray[numpy.int32]]:
                work = Patchwork(grids, before.placements, finer, period).aligned(owners, fixed, canvas.generator, relief=features.relief)
                return work, work.traced(owners, still, relief=features.relief)

            return completed(features.grid(item, finer) for item in sources).map(slid)

        found: Outcome[tuple[Patchwork, NDArray[numpy.int32]]] = Ok((work, owners))
        for step, level in enumerate(range(halvings - 1, -1, -1)):
            found = found.bind(lambda state, level=level: refined(state, level))
            if not progress(0.7 + 0.3 * (step + 1) / halvings):
                return Error(Fault.of(Reason.FAILED, Synthesis, "Its caller stopped it"))

        def planned(work: Patchwork, owners: NDArray[numpy.int32], /) -> PatchPlan:
            raised = work.raised(owners, fixed) / float(features.basis[0, 0]) if features.relief and self.leveled else numpy.zeros(len(placements))
            laid = tuple(msgspec.structs.replace(placement, datum=placement.datum + float(rise)) for placement, rise in zip(work.placements, raised, strict=True))
            across, down = (
                extent * 2**halvings if wraps else min(extent * 2**halvings, round(length / pitch))
                for extent, wraps, length in zip((target[1].stop, target[0].stop), self.periodic[::-1], self.size, strict=True)
            )
            return PatchPlan(
                exemplars=sources, placements=laid, owners=owners[:down, :across], pitch=pitch, period=period, reach=max(patch) * coarse / 2.0 if self.leveled else 0.0, feather=self.feather
            )

        return found.map(lambda state: planned(*state))


class _Guides(msgspec.Struct, frozen=True, eq=False):
    """What a guide asks for on the coarse target, and what the exemplars hold of it, lane by lane."""

    wanted: Plane
    painted: Plane
    shown: tuple[Plane, ...]
    turned: bool
    strength: float


# --- [OPERATIONS] -----------------------------------------------------------------------


def _guided(sources: tuple[Exemplar, ...], grids: tuple[Grid, ...], guide: Guide | None, pitch: float, patch: tuple[int, int], shape: tuple[int, int], /) -> Outcome[_Guides]:
    """Lays a guide over the coarse target beside the same measures of each exemplar."""
    blank = numpy.zeros((*shape, 0), numpy.float32)
    empty = _Guides(blank, blank, tuple(numpy.zeros((*grid.usable.shape, 0), numpy.float32) for grid in grids), turned=False, strength=0.0)
    if guide is None:
        return Ok(empty)
    tensors = [_grain(grid, min(patch) / 6.0) for grid in grids]
    told: list[tuple[Plane, Plane, tuple[Plane, ...]]] = []
    if guide.direction is not None:
        vectors = _stretched(guide.direction, shape)
        length = numpy.hypot(vectors[..., 0], vectors[..., 1])
        angle = 2.0 * numpy.arctan2(-vectors[..., 1], vectors[..., 0])
        told.append((numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=2), numpy.stack((length, length), axis=2), tuple(moment for moment, _ in tensors)))
    if guide.amount is not None:
        amounts = completed(
            Ok(energy[..., None]) if item.amount is None else item.grid(item.amount[..., None], pitch).map(lambda grid: grid.values) for item, (_, energy) in zip(sources, tensors, strict=True)
        )
        match amounts:
            case Error():
                return amounts
            case Ok(planes):
                wide = [gaussian_filter(plane[..., 0], min(patch) / 4.0, mode="nearest") for plane in planes]
                ranks = (rankdata(numpy.concatenate([plane.ravel() for plane in wide])) - 0.5) / sum(plane.size for plane in wide)
                parts = numpy.split(ranks, numpy.cumsum([plane.size for plane in wide])[:-1])
                share = _stretched(guide.amount, shape)[..., None]
                told.append((share, numpy.isfinite(share).astype(numpy.float32), tuple(part.reshape(*plane.shape, 1) for part, plane in zip(parts, wide, strict=True))))
    for name, plane in guide.wanted.items():
        held = tuple(item.plane(name) for item in sources)
        sought = _stretched(plane, shape)
        painted = numpy.isfinite(sought).all(axis=2, keepdims=True)
        if sources[0].maps.listing.channels[name].transform is Transform.IDENTITY:
            labels = numpy.unique(sought[painted[..., 0]], axis=0)
            if missing := [label.tolist() for label in labels if not any((item == label).all(axis=2).any() for item in held)]:
                return Error(Fault.of(Reason.ABSENT, Exemplar, missing, member=name))
            aims = numpy.stack([(sought == label).all(axis=2) for label in labels], axis=2)
            shown = completed(
                item.grid(numpy.stack([(values == label).all(axis=2) for label in labels], axis=2).astype(numpy.float32), pitch).map(lambda grid: grid.values)
                for item, values in zip(sources, held, strict=True)
            )
        else:
            spread = max(float(numpy.std(numpy.concatenate([values[::8, ::8].reshape(-1, values.shape[2]) for values in held]))), 1e-6)
            aims, painted = sought / spread, numpy.repeat(painted, sought.shape[2], axis=2)
            shown = completed(item.grid(values, pitch).map(lambda grid: grid.values / spread) for item, values in zip(sources, held, strict=True))
        match shown:
            case Error():
                return shown
            case Ok(planes):
                told.append((aims, numpy.broadcast_to(painted, aims.shape), planes))
    if not told:
        return Ok(empty)
    wanted, painted, shown = zip(*told, strict=True)
    return Ok(
        _Guides(
            numpy.nan_to_num(numpy.concatenate(wanted, axis=2)).astype(numpy.float32),
            numpy.concatenate(painted, axis=2).astype(numpy.float32),
            tuple(numpy.concatenate(planes, axis=2).astype(numpy.float32) for planes in zip(*shown, strict=True)),
            turned=guide.direction is not None,
            strength=guide.strength,
        )
    )


def _grain(grid: Grid, spread: float, /) -> tuple[Plane, Plane]:
    """Way the grain runs around each texel, as a vector at twice its angle from right toward down, and how much detail there is."""
    values = numpy.where(grid.usable[..., None], grid.values, grid.values[grid.usable].mean(axis=0))
    across, down = (sobel(values, axis=axis, mode="nearest") for axis in (1, 0))
    around = (gaussian_filter((one * other).sum(axis=2), spread, mode="nearest") for one, other in ((across, across), (down, down), (across, down)))
    right, below, both = around
    energy = right + below
    moment = -numpy.stack((right - below, 2.0 * both), axis=2) / numpy.maximum(energy, 1e-12)[..., None]
    length = numpy.linalg.norm(moment, axis=2, keepdims=True)
    return moment / numpy.maximum(length, max(float(numpy.quantile(length, 0.9)), 1e-6)), numpy.sqrt(energy)


def _stretched[V: (numpy.bool, numpy.float32)](plane: NDArray[V], shape: tuple[int, int], /) -> NDArray[V]:
    down, across = (((numpy.arange(count) + 0.5) * size / count).astype(numpy.intp) for count, size in zip(shape, plane.shape[:2], strict=True))
    return plane[down[:, None], across]


def _padded(plane: Plane, size: tuple[int, int], /) -> Plane:
    return numpy.pad(plane, ((0, size[0] - plane.shape[0]), (0, size[1] - plane.shape[1]), (0, 0)))


def _arc(taken: NDArray[numpy.intp], extent: int, /) -> tuple[int, int]:
    """First place and length of the shortest stretch of a ring that holds every place taken."""
    places = numpy.unique(taken)
    gaps = numpy.diff(places, append=places[0] + extent)
    widest = int(gaps.argmax())
    return int(places[(widest + 1) % len(places)]), extent - int(gaps[widest]) + 1


@cache
def _neighbors(shape: tuple[int, int], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp]]:
    """Every texel of a window with the one below it, then every texel with the one to its right."""
    index = numpy.arange(math.prod(shape)).reshape(shape)
    return numpy.concatenate((index[:-1].ravel(), index[:, :-1].ravel())), numpy.concatenate((index[1:].ravel(), index[:, 1:].ravel()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Guide", "Synthesis"]
