"""Texture synthesis from exemplars: patches laid, cut and slid until a target of known size is covered with the least visible seams."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import suppress
from functools import cached_property, lru_cache
from itertools import accumulate, chain, cycle, product, starmap
import math
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft2, next_fast_len, rfft2
from scipy.ndimage import gaussian_filter, maximum_position, sobel, uniform_filter
from scipy.signal import find_peaks
from scipy.stats import rankdata

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.files.buffers import by_rows
from rasm.rasters.sampling.noise import rng, Seed
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.fields import NonNegative, Positive, Unit
from rasm.records.hashes import content_hash
from rasm.records.progress import portion
from rasm.textures.materials.listing import Channel, Plane, Transform
from rasm.textures.synthesis.cuts import cut, cut_window
from rasm.textures.synthesis.exemplars import Exemplar, Patchwork, Placement, Scan, stretched
from rasm.textures.synthesis.plans import around, PatchPlan, seams

# --- [VALUES] ---------------------------------------------------------------------------

_SHRUNK: Final = 4
_SEARCHED: Final = 4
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


class _Features(msgspec.Struct, frozen=True, eq=False):
    """Axes patches are compared along, in deviations over all exemplars.

    Height comes first where `relief` holds, compared up to a shift. The others are the directions in
    which color and the remaining properties vary most, color counting twice as much as those together.
    """

    channels: tuple[Channel, ...]
    relief: bool
    mean: Plane
    basis: Plane

    @classmethod
    def of(cls, scans: tuple[Scan, ...], weights: Mapping[str, float], /) -> Self:
        """Measures what the scans hold, each property by its weight."""
        channels = tuple(scans[0].channels.values())
        relief, colors = bool(channels) and channels[0].transform is Transform.HEIGHT, sum(channel.color for channel in channels)
        parts = [numpy.concatenate([_told(channel, scan.whole(channel.exchange)[scan.usable]) for scan in scans]) for channel in channels]

        def scale(index: int, channel: Channel, /) -> float:
            share = 0.7 if relief and not index else 1.0 / math.sqrt(colors) if channel.color else 0.5 / math.sqrt(len(channels) - colors - relief)
            wide = float(numpy.linalg.norm(parts[index].std(axis=0, dtype=numpy.float64)))
            return weights.get(channel.exchange, 1.0) * share / wide if wide > 1e-6 else 0.0

        rows = numpy.concatenate(parts, axis=1)
        scales = numpy.concatenate([numpy.full(part.shape[1], scale(index, channel)) for index, (channel, part) in enumerate(zip(channels, parts, strict=True))])
        mean = rows.mean(axis=0, dtype=numpy.float64)
        _, strength, axes = numpy.linalg.svd((rows[:: max(1, len(rows) // 2**15), relief:] - mean[relief:]) * scales[relief:], full_matrices=False)
        kept = min(6, 1 + int((numpy.cumsum(strength**2) < 0.995 * (strength**2).sum()).sum()))
        basis = numpy.zeros((len(scales), relief + kept))
        basis[:relief, :relief], basis[relief:, relief:] = scales[:relief], scales[relief:, None] * axes[:kept].T
        return cls(channels, relief, mean.astype(numpy.float32), basis.astype(numpy.float32))

    def along(self, properties: Plane, /) -> Plane:
        """Properties side by side as a scan holds them, along the compared axes."""
        parts = numpy.split(properties, numpy.cumsum([channel.lanes for channel in self.channels])[:-1], axis=-1)
        return (numpy.concatenate(list(starmap(_told, zip(self.channels, parts, strict=True))), axis=-1, dtype=numpy.float32) - self.mean) @ self.basis

    def apart(self, one: Plane, other: Plane, both: NDArray[numpy.bool], /) -> Plane:
        """Distance of two patches at texels both cover, heights up to one shift, and more than any mismatch at the others."""
        difference = one - other
        difference[:, : self.relief] -= numpy.median(difference[both, : self.relief], axis=0) if both.any() else 0.0
        return numpy.where(both, numpy.linalg.norm(difference, axis=1), _UNSEEN)


class _Candidates(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Every exemplar in every orientation a patch may take, each over a raster of `shape` texels with a blank rim.

    A texel of any raster is one number, so its neighbors are 1 and one row away, and -1 is blank.

    - `ways`: How each lies on its raster, middle on middle, the `searched` ones first
    - `extents`: Rows and columns each takes of its raster
    - `texels`: Texel of the exemplars, counted through all of them, under each texel of a raster
    - `values`, `guided`: Features of each texel of the exemplars, and what a guide reads of it, the last one blank
    - `moments`: What each way does to a moment in the first two guided lanes, where a guide paints a direction
    """

    ways: tuple[Placement, ...]
    searched: int
    extents: tuple[tuple[int, int], ...]
    shape: tuple[int, int]
    texels: NDArray[numpy.int32]
    values: Plane
    guided: Plane
    moments: Plane | None
    relief: bool
    guidance: float
    pitch: float

    @classmethod
    def of(cls, scans: tuple[Scan, ...], values: list[Plane], guided: list[Plane], ways: tuple[Placement, ...], searched: int, pitch: float, /, *, turned: bool, relief: bool, guidance: float) -> Self:
        """Turns each scan every way."""
        starts = tuple(accumulate((scan.usable.size for scan in scans), initial=0))

        def lying(way: Placement, /) -> tuple[Placement, NDArray[numpy.int32]]:
            scan = scans[way.source]
            size, usable = numpy.asarray(scan.size), scan.usable
            columns, rows = numpy.ceil(abs(numpy.linalg.inv(way.jacobian)) @ size[::-1] / pitch - 0.01).astype(int).tolist()
            middle = msgspec.structs.replace(way, of=(scan.size[1] / 2.0, scan.size[0] / 2.0), at=(columns * pitch / 2.0, rows * pitch / 2.0))
            under = middle.located(*numpy.indices((rows, columns)).reshape(2, -1), pitch, (4.0 * columns * pitch, 4.0 * rows * pitch))[::-1]
            texel = numpy.floor(under / size[:, None] * numpy.asarray(usable.shape)[:, None]).astype(numpy.intp)
            down, across = numpy.where(numpy.asarray(scan.periodic)[:, None], texel % numpy.asarray(usable.shape)[:, None], texel)
            inside = (down >= 0) & (down < usable.shape[0]) & (across >= 0) & (across < usable.shape[1])
            inside[inside] = usable[down[inside], across[inside]]
            return middle, numpy.where(inside, starts[way.source] + down * usable.shape[1] + across, starts[-1]).reshape(rows, columns).astype(numpy.int32)

        laid, rasters = zip(*map(lying, ways), strict=True)
        shape = next_fast_len(1 + max(raster.shape[0] for raster in rasters), real=True), next_fast_len(1 + max(raster.shape[1] for raster in rasters), real=True)
        texels = numpy.full((len(ways), *shape), starts[-1], numpy.int32)
        for number, raster in enumerate(rasters):
            texels[number, : raster.shape[0], : raster.shape[1]] = raster
        flat, shown = (
            numpy.concatenate([*(plane.reshape(math.prod(plane.shape[:2]), plane.shape[2]) for plane in planes), numpy.zeros((1, planes[0].shape[2]))]).astype(numpy.float32)
            for planes in (values, guided)
        )
        moments = numpy.stack([way.carried(Transform.MOMENT, numpy.eye(2)) for way in laid]).astype(numpy.float32) if turned else None
        return cls(laid, searched, tuple(raster.shape for raster in rasters), shape, texels, flat, shown, moments, relief, guidance, pitch)

    def look(self, index: NDArray[numpy.intp], /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features of oriented texels, and which of them are none of an exemplar's or none a patch may show."""
        texel = self.texels.ravel()[index]
        return self.values[texel], texel < len(self.values) - 1

    def guides(self, index: NDArray[numpy.intp], /) -> Plane:
        """What a guide reads of oriented texels, a direction turned with them."""
        lanes = self.guided[self.texels.ravel()[index]]
        if self.moments is not None:
            lanes[..., :2] = (lanes[..., None, :2] @ self.moments[index // math.prod(self.shape)])[..., 0, :]
        return lanes

    def window(self, number: int, row: int, column: int, shape: tuple[int, int], /) -> NDArray[numpy.intp]:
        """Oriented texels of a window whose top left one lies at a row and column."""
        return (number * self.shape[0] + row + numpy.arange(shape[0])[:, None]) * self.shape[1] + column + numpy.arange(shape[1])

    def index(self, placement: Placement, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], period: tuple[float, float], /) -> NDArray[numpy.intp]:
        """Oriented texels a placed patch shows at texels of the target, -1 past its exemplar."""
        number = next(number for number, way in enumerate(self.ways) if (way.source, way.derivative) == (placement.source, placement.derivative))
        way, extent = self.ways[number], self.extents[number]
        under = placement.located(rows, columns, self.pitch, period) - numpy.asarray(way.of)[:, None]
        across, down = numpy.rint((numpy.linalg.solve(way.jacobian, under) + numpy.asarray(way.at)[:, None]) / self.pitch - 0.5).astype(numpy.intp)
        return numpy.where((down >= 0) & (down < extent[0]) & (across >= 0) & (across < extent[1]), (number * self.shape[0] + down) * self.shape[1] + across, -1)

    @cached_property
    def spectra(self) -> Callable[[int, int], NDArray[numpy.complex64]]:
        """Transforms of what a window is compared with, of one orientation at a fraction of its size, those used last kept."""

        @lru_cache(self.searched + 4 * _SEARCHED)
        def formed(number: int, times: int, /) -> NDArray[numpy.complex64]:
            index = self.window(number, 0, 0, self.shape)
            features, held = self.look(index)
            features, guides, held = _shrunk(features, times), _shrunk(self.guides(index), times), _shrunk(held[..., None], times) == 1.0
            lanes = numpy.concatenate((features, numpy.square(features).sum(axis=2, keepdims=True), ~held, guides, numpy.square(guides)), axis=2, dtype=numpy.float32)
            return numpy.asarray(rfft2(numpy.moveaxis(lanes, -1, 0), workers=-1), numpy.complex64)

        return formed

    def costs(self, known: Plane, shared: Plane, wanted: Plane, painted: Plane, needed: Plane, /) -> dict[int, Plane]:
        """Compares a window with every place of the likeliest orientations, which a copy at a fraction of the size tells where there are many.

        A window holds features `known` as far as they are `shared`, those a guide `wanted` by how much it
        `painted` them, and the texels it `needed`.

        Returns:
            Mean squared distance by the top left texel, heights up to one shift, for each orientation the window fits in. A place that leaves needed texels bare costs far more than any mismatch.
        """

        def compared(numbers: Iterable[int], times: int, /) -> dict[int, Plane]:
            shares, paints, bare = (_shrunk(plane, times) for plane in (shared, painted, needed))
            held, asked = _shrunk(known * shared, times) / numpy.maximum(shares, 1e-6), _shrunk(wanted * painted, times) / numpy.maximum(paints, 1e-6)
            share, pull = shares / max(float(shares.sum()), 1e-6), self.guidance * paints / shares.size
            size, first = (self.shape[0] // times, self.shape[1] // times), held.shape[2]
            layers = numpy.concatenate((-2.0 * share * held, share, 100.0 * bare / bare.size, -2.0 * pull * asked, pull), axis=2, dtype=numpy.float32)
            seen = numpy.conj(rfft2(numpy.moveaxis(layers, -1, 0), s=size, workers=-1))
            own, level = float((share * numpy.square(held)).sum() + (pull * numpy.square(asked)).sum()), float((share[..., 0] * held[..., 0]).sum())

            def cost(number: int, rows: int, columns: int, /) -> Plane:
                spectrum = self.spectra(number, times)
                apart, height = irfft2(numpy.stack(((seen * spectrum).sum(axis=0), seen[first] * spectrum[0])), s=size, workers=-1)[:, :rows, :columns]
                return numpy.maximum(0.0, apart + own - self.relief * numpy.square(height - level))

            places = {number: tuple(extent // times - edge + 1 for extent, edge in zip(self.extents[number], shares.shape, strict=False)) for number in numbers}
            return {number: cost(number, rows, columns) for number, (rows, columns) in places.items() if min(rows, columns) > 0}

        numbers = range(self.searched)
        if self.searched <= 2 * _SEARCHED or min(*shared.shape[:2], min(self.shape) // 8) < 4 * _SHRUNK:
            return compared(numbers, 1)
        rough = compared(numbers, _SHRUNK)
        return compared(sorted(rough, key=lambda number: float(rough[number].min()))[:_SEARCHED], 1)


class _Canvas(msgspec.Struct, frozen=True, eq=False):
    """Coarse target being covered. Its arrays and its patches change in place as patches land.

    - `owners`: Patch of each texel, -1 where bare
    - `shown`: Oriented texel it shows, and `raised` what its height is raised by
    - `free`: Texels a patch may take
    - `datum`: Meters for one unit of raised height, 0 where patches keep their own
    - `uses`: Times the target shows each texel of the exemplars
    - `bias`: What it costs to take a patch from each texel of the exemplars
    """

    candidates: _Candidates
    placements: list[Placement]
    owners: NDArray[numpy.int32]
    shown: NDArray[numpy.intp]
    raised: Plane
    datum: float
    free: NDArray[numpy.bool]
    wanted: Plane
    painted: Plane
    uses: Plane
    sources: tuple[tuple[int, int], ...]
    bias: tuple[float, ...]
    reuse: float
    generator: numpy.random.Generator

    def texels(self, origin: tuple[int, int], shape: tuple[int, int], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp]]:
        """Rows and columns of a window on a target that repeats."""
        rows, columns = numpy.ix_(*((first + numpy.arange(count)) % size for first, count, size in zip(origin, shape, self.owners.shape, strict=True)))
        return rows, columns

    def seen(self, shown: NDArray[numpy.intp], raised: Plane, /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features of oriented texels as raised, and which of them a patch may show."""
        values, usable = self.candidates.look(shown)
        values[..., 0] += raised
        return values, usable

    def joints(self, place: tuple[NDArray[numpy.intp], NDArray[numpy.intp]], axis: int, old: Plane, new: Plane, /) -> tuple[Plane, Plane, Plane]:
        """Cost between each texel of a window and the next along an axis: as they are, with the second one new, and with the first one new. A bare side costs nothing."""
        first, second = ((numpy.s_[:-1], numpy.s_[1:]), (numpy.s_[:, :-1], numpy.s_[:, 1:]))[axis]
        shown, raised, laid, step = self.shown[place], self.raised[place], self.owners[place] >= 0, (self.candidates.shape[1], 1)[axis]
        (beyond, goes), (before, came) = self.seen(shown[first] + step, raised[first]), self.seen(shown[second] - step, raised[second])
        return (
            (_distance(old[first], before, came) + _distance(beyond, old[second], goes)) * (laid[first] & laid[second]),
            (_distance(old[first], new[first]) + _distance(beyond, new[second], goes)) * laid[first],
            (_distance(new[first], before, came) + _distance(new[second], old[second])) * laid[second],
        )

    def visible(self) -> Plane:
        """Cost of every seam at the texel above it or to its left, and of what a guide asks in vain."""
        rows, columns = self.owners.shape

        def seams(band: "slice[int, int, None]", /) -> Plane:
            place = self.texels((band.start, 0), (band.stop - band.start + 1, columns + 1))
            old, _ = self.seen(self.shown[place], self.raised[place])
            inner = place[0][:-1], place[1][:, :-1]
            return self.joints(place, 0, old, old)[0][:, :-1] + self.joints(place, 1, old, old)[0][:-1] + self.candidates.guidance * self.aside(inner, self.shown[inner])

        return numpy.concatenate(by_rows(seams, rows, 4 * columns * self.candidates.values.shape[1]))

    def aside(self, place: tuple[NDArray[numpy.intp], NDArray[numpy.intp]], index: NDArray[numpy.intp], /) -> Plane:
        """How far oriented texels are from what a guide asks there, a bare one not at all."""
        return (self.painted[place] * numpy.square(self.wanted[place] - self.candidates.guides(index))).sum(axis=2) * (index >= 0)

    def fits(self, place: tuple[NDArray[numpy.intp], NDArray[numpy.intp]], shape: tuple[int, int], shared: NDArray[numpy.bool], count: int, /) -> list[tuple[int, int, int]]:
        """Finds places near the best for a window, chosen by chance among those almost as good."""
        known, _ = self.seen(self.shown[place], self.raised[place])
        costs = self.candidates.costs(known, shared[..., None].astype(numpy.float32), self.wanted[place], self.painted[place], self.free[place][..., None].astype(numpy.float32))
        near = shape[0] // 2, shape[1] // 2
        ends = tuple(accumulate((math.prod(size) for size in self.sources), initial=0))
        crowded = numpy.concatenate(
            [uniform_filter(self.uses[first : first + math.prod(size)].reshape(size), near, mode="nearest").ravel() for first, size in zip(ends, self.sources)] + [numpy.zeros(1)]
        )

        def told(number: int, cost: Plane, /) -> tuple[Plane, NDArray[numpy.intp]]:
            middles = self.candidates.texels[number, near[0] : near[0] + cost.shape[0], near[1] : near[1] + cost.shape[1]]
            total = (cost + self.reuse * crowded[middles]).ravel() + self.bias[self.candidates.ways[number].source]
            good = numpy.argpartition(total, min(4000, total.size - 1))[:4000]
            return total[good], numpy.column_stack((numpy.full(len(good), number), *numpy.divmod(good, cost.shape[1])))

        if not costs:
            return []
        totals, places = (numpy.concatenate(parts) for parts in zip(*starmap(told, costs.items()), strict=True))
        chosen: list[tuple[int, int, int]] = []
        for number, row, column in chain((places[totals.argmin()].tolist(),), places[self.generator.permutation(numpy.flatnonzero(totals <= totals.min() * 1.15 + 0.02))].tolist()):
            if len(chosen) < count and all(number != other or abs(row - down) + abs(column - across) > 3 for other, down, across in chosen):
                chosen.append((number, row, column))
        return chosen

    def cover(self, origin: tuple[int, int], shape: tuple[int, int], core: NDArray[numpy.bool] | None = None, /) -> bool:
        """Cuts the best of several fits into a window where it is seen least, over what is bare, or in place of its `core` where that lowers what the target costs. Answers whether one was laid."""
        place = self.texels(origin, shape)
        owners, shown, free = self.owners[place], self.shown[place], self.free[place]
        laid = owners >= 0
        renewed = free & (~laid if core is None else core)
        if not renewed.any():
            return False
        old, _ = self.seen(shown, self.raised[place])
        scale = 4.0 / math.sqrt(math.prod(shape))
        aside = self.aside(place, shown)
        rim = numpy.ones(shape, numpy.bool)
        rim[1:-1, 1:-1] = False

        def tried(number: int, row: int, column: int, /) -> tuple[float, tuple[int, int, int], float, NDArray[numpy.bool], NDArray[numpy.intp]]:
            """What a fit takes, and how much the whole target would then cost more."""
            index = self.candidates.window(number, row, column, shape)
            new, usable = self.candidates.look(index)
            both = laid & usable
            raised = float(numpy.median((old[..., 0] - new[..., 0])[both])) if self.candidates.relief and both.any() else 0.0
            new[..., 0] += raised
            kept, entering, leaving = (numpy.concatenate([part.ravel() for part in parts]) for parts in zip(*(self.joints(place, axis, old, new) for axis in (0, 1)), strict=True))
            lean = self.candidates.guidance * scale * (self.aside(place, index) - aside)
            barred = ~(usable & free) | (rim & laid)
            taken = cut_window(shape, (~barred & (renewed | ~laid)).ravel(), barred.ravel(), kept, entering, leaving, lean.ravel()).reshape(shape)
            one, two = (numpy.concatenate((taken[down].ravel(), taken[across].ravel())) for down, across in ((numpy.s_[:-1], numpy.s_[:, :-1]), (numpy.s_[1:], numpy.s_[:, 1:])))
            after = numpy.where(one, numpy.where(two, 0.0, leaving), numpy.where(two, entering, kept))
            spent = self.uses[self.candidates.texels.ravel()[index[taken]]].sum() - numpy.maximum(0.0, self.uses[self.candidates.texels.ravel()[shown[taken & laid]]] - 1.0).sum()
            change = float((after - kept).sum(dtype=numpy.float64)) + float(lean[taken].sum()) + self.reuse * scale * float(spent)
            return change if taken.any() else math.inf, (number, row, column), raised, taken, index

        trials = list(starmap(tried, self.fits(place, shape, laid & ~renewed, 3 if core is None else 4)))
        change, (number, row, column), raised, taken, index = min(trials, key=lambda trial: trial[0], default=(math.inf, (0, 0, 0), 0.0, renewed, shown))
        if change == math.inf or (core is not None and change > -1e-3):
            return False
        way, half = self.candidates.ways[number], numpy.asarray(shape[::-1]) / 2.0
        under = numpy.asarray(way.of) + way.jacobian @ ((numpy.asarray((column, row)) + half) * self.candidates.pitch - numpy.asarray(way.at))
        right, below = ((numpy.asarray(origin[::-1]) + half) * self.candidates.pitch).tolist()
        self.placements.append(msgspec.structs.replace(way, of=(float(under[0]), float(under[1])), at=(right, below), datum=raised * self.datum))
        rows, columns = (numpy.broadcast_to(part, shape)[taken] for part in place)
        self.lay(rows, columns, index[taken], len(self.placements) - 1, raised)
        return True

    def lay(self, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], index: NDArray[numpy.intp], patch: int, raised: float, /) -> None:
        """Puts a patch on texels of the target."""
        texels, before = self.candidates.texels.ravel(), self.shown[rows, columns]
        numpy.subtract.at(self.uses, texels[before[before >= 0]], 1.0)
        numpy.add.at(self.uses, texels[index], 1.0)
        self.owners[rows, columns], self.shown[rows, columns], self.raised[rows, columns] = patch, index, raised

    def fill(self, patch: tuple[int, int], overlap: float, effort: float, /) -> Generator[float]:
        """Covers the target outward from what it already holds, then goes over its worst places in windows of three sizes, yielding the share done."""
        size, step = numpy.asarray(self.owners.shape), numpy.maximum(1.0, numpy.asarray(patch) * (1.0 - overlap))
        counts = numpy.ceil(size / step).astype(int)
        cells = (numpy.indices(tuple(counts)).reshape(2, -1).T * size // counts + self.generator.integers(size)) % size
        held = numpy.argwhere(self.owners >= 0)
        seeds = held[:: max(1, len(held) // 512)] if len(held) else cells[:1]
        apart = abs((cells + numpy.asarray(patch) // 2)[:, None] - seeds[None]) % size
        for done, cell in enumerate(cells[numpy.argsort(numpy.square(numpy.minimum(apart, size - apart)).sum(axis=2).min(axis=1))].tolist()):
            yield 0.4 * done / len(cells)
            self.cover((cell[0], cell[1]), patch)
        for _ in range(4 * len(cells)):
            bare = numpy.argwhere(self.free & (self.owners < 0))
            if not len(bare) or not self.cover((int(bare[0, 0]) - patch[0] // 2, int(bare[0, 1]) - patch[1] // 2), patch):
                break
        tries, tried, idle = round(effort * self.free.sum() / math.prod(step)), 0, 0
        labels = (numpy.arange(size[0]) * counts[0] // size[0])[:, None] * counts[1] + numpy.arange(size[1]) * counts[1] // size[1]
        for scale in cycle((1.6, 1.0, 0.6)):
            if tried >= tries or idle == 3:
                break
            height, width = numpy.minimum(size, numpy.maximum(16, numpy.rint(numpy.multiply(patch, scale)))).astype(int).tolist()
            core = numpy.zeros((height, width), numpy.bool)
            core[round(0.3 * height) : round(0.7 * height), round(0.3 * width) : round(0.7 * width)] = True
            seen = uniform_filter(self.visible(), (max(3, patch[0] // 3), max(3, patch[1] // 3)), mode="wrap")
            worst = sorted(maximum_position(seen, labels, numpy.arange(math.prod(counts))), key=lambda place: -float(seen[place]))
            better = False
            for row, column in worst[: tries - tried]:
                yield 0.4 + 0.6 * tried / tries
                tried += 1
                better |= seen[row, column] > 0.0 and self.cover((int(row) - height // 2, int(column) - width // 2), (height, width), core)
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
        coarse, names = pitch * 2**halvings, _compared(sources, self.weights)
        read = completed(Scan.of(item, coarse, names) for item in sources)
        if isinstance(read, Error):
            return read
        scans, features = read.ok, _Features.of(read.ok, self.weights)
        values = [features.along(numpy.concatenate([scan.whole(name) for name in names], axis=2)) for scan in scans]
        yield 0.0

        # --- [EXTENT]

        alike, repeats = zip(*(_spacing(plane, scan.usable) for plane, scan in zip(values, scans, strict=True)), strict=True)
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
        candidates = _Candidates.of(scans, values, shown, tuple(every.values()), len(ways), coarse, turned=guide.direction is not None, relief=features.relief, guidance=guide.strength)
        yield 0.0
        blank = [(0, extent - used) for extent, used in zip(shape, inner, strict=True)]
        active = numpy.pad(numpy.ones(inner, numpy.bool) if covered is None else stretched(covered, (inner[0], inner[1])), blank)
        heaviest, unit = max(1e-9, *(item.weight for item in sources)), float(features.basis[0, 0]) if features.relief else 0.0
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
            uses=numpy.zeros(len(candidates.values), numpy.float32),
            sources=tuple(plane.shape[:2] for plane in values),
            bias=tuple(-0.2 * math.log(max(item.weight, 1e-9) / heaviest) for item in sources),
            reuse=self.reuse,
            generator=rng(content_hash(Synthesis), self.seed),
        )
        for patch, placement in kept.items():
            texels = (begun == patch).nonzero()
            index = candidates.index(placement, *texels, period)
            if not candidates.look(index)[1].all():
                return Error(Fault.of(Reason.UNMET, Synthesis, placement, member="usable texels under a held patch"))
            canvas.lay(*texels, index, patch, placement.datum * unit)
        owners, work = canvas.owners, Patchwork(scans, placements, coarse, period)

        with suppress(GeneratorExit):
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
                work = yield from portion(_aligned(work, features, *met, frozenset(numpy.unique(stays).tolist()), canvas.generator), start=start, share=share)
                yield from portion(_trace(work, features, owners, *met, stays < 0), start=start + share, share=share)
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

# --- [FEATURES]


def _compared(sources: tuple[Exemplar, ...], weights: Mapping[str, float], /) -> tuple[str, ...]:
    """Properties patches are compared by: those that vary and all exemplars hold, height first. The way a surface faces counts where no height tells its relief."""
    channels = sources[0].maps.listing.channels
    held = tuple(name for name, plane in sources[0].maps.values.items() if weights.get(name, 1.0) > 0.0 and all(item.maps.sampled(name) is not None for item in sources))
    varying = {channels[name].transform: name for name in reversed(held) if any(item.maps[name].shape[:2] != (1, 1) for item in sources)}
    facing = next((varying[case] for case in (Transform.HEIGHT, Transform.DIRECTION_UP, Transform.GRADIENT) if case in varying), None)
    toned = (name for name in held if channels[name].transform is Transform.NONE and any(item.maps[name].shape[:2] != (1, 1) for item in sources))
    return (*(() if facing is None else (facing,)), *toned)


def _told(channel: Channel, values: Plane, /) -> Plane:
    """A property as patches are compared by it, colors in Oklab, normals by how upright they are and slopes by how steep."""
    if channel.color:
        return numpy.concatenate((xyz_to_oklab(values[..., :3] @ BT709_RGB_TO_XYZ.T), values[..., 3:]), axis=-1, dtype=numpy.float32)
    match channel.transform:
        case Transform.DIRECTION_UP:
            return values[..., 2:]
        case Transform.GRADIENT:
            return numpy.linalg.norm(values, axis=-1, keepdims=True)
        case _:
            return values


def _distance(one: Plane, other: Plane, both: "NDArray[numpy.bool] | bool" = True, /) -> Plane:  # ruff: ignore[boolean-positional-parameter-default]
    return numpy.where(both, numpy.linalg.norm(one - other, axis=-1), _UNSEEN)


def _shrunk(plane: Plane | NDArray[numpy.bool], times: int, /) -> Plane:
    rows, columns, lanes = plane.shape[0] // times, plane.shape[1] // times, plane.shape[2]
    return plane if times == 1 else plane[: rows * times, : columns * times].reshape(rows, times, columns, times, lanes).mean(axis=(1, 3), dtype=numpy.float32)


def _spacing(values: Plane, usable: NDArray[numpy.bool], /) -> tuple[tuple[float, float], tuple[float | None, float | None]]:
    """Reads an exemplar against itself shifted along its rows and its columns.

    Returns:
        Texels down and across over which it stays alike, and those after which it repeats, absent for an axis without a repeat.
    """
    size = tuple(next_fast_len(2 * extent, real=True) for extent in usable.shape)
    centered = numpy.where(usable[..., None], values - values[usable].mean(axis=0), 0.0)
    spectra, shown = rfft2(numpy.moveaxis(centered, -1, 0), s=size, workers=-1), rfft2(usable.astype(numpy.float64), s=size)
    alike = irfft2(numpy.square(abs(spectra)).sum(axis=0), s=size) / numpy.maximum(irfft2(numpy.square(abs(shown)), s=size), 1.0)

    def read(line: Plane, /) -> tuple[float, float | None]:
        half = line[: max(4, 2 * len(line) // 3)] / max(float(line[0]), 1e-12)
        near = float(next(iter(numpy.flatnonzero(half < 1.0 / math.e)), len(half) // 4))
        peaks, _ = find_peaks(half, height=0.3, prominence=0.25)
        if not len(peaks):
            return near, None
        first = float(peaks[half[peaks] >= 0.85 * half[peaks].max()][0])
        for turn in range(2, int(len(half) / first)):
            beside = numpy.arange(round(turn * first) - 2, min(len(half), round(turn * first) + 3))
            first = float(beside[half[beside].argmax()]) / turn if half[beside].max() > 0.3 else first
        return near, first

    (tall, rising), (wide, running) = read(alike[: usable.shape[0], 0]), read(alike[0, : usable.shape[1]])
    return (tall, wide), (rising, running)


# --- [REFINING]


def _staying(held: tuple[PatchPlan, NDArray[numpy.bool]] | None, shape: tuple[int, int], pitch: float, /) -> NDArray[numpy.int32]:
    """Patch of an earlier plan at each texel of a target that stays, -1 at the others."""
    if held is None:
        return numpy.full(shape, -1, numpy.int32)
    plan, mask = held
    at = [((numpy.arange(count) + 0.5) * pitch / plan.pitch).astype(numpy.intp) for count in shape]
    under = numpy.ix_(*(numpy.minimum(texels, size - 1) * kept // size for texels, size, kept in zip(at, plan.owners.shape, mask.shape, strict=True)))
    return numpy.where(mask[under], around(plan.owners, plan.extent, *at), -1)


def _aligned(
    work: Patchwork, features: _Features, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], patches: NDArray[numpy.int32], still: frozenset[int], generator: numpy.random.Generator, /
) -> Generator[float, None, Patchwork]:
    """Slides each patch by at most one texel to where it agrees best with those it meets, yielding the share done."""
    one, other = (numpy.tile(side, 2) for side in patches)
    steps = sorted(product((-1, 0, 1), repeat=2), key=lambda step: abs(step[0]) + abs(step[1]))
    held = list(work.placements)
    for patch, before in enumerate(held):
        yield patch / len(held)
        meetings = numpy.flatnonzero((one == patch) | (other == patch))
        if patch in still or not len(meetings):
            continue
        chosen = generator.choice(meetings, min(len(meetings), 1500), replace=False)
        down, across = rows.ravel()[chosen], columns.ravel()[chosen]
        beside, shown = msgspec.structs.replace(work, placements=held).read(numpy.where(one[chosen] == patch, other[chosen], one[chosen]), down, across, order=1)
        theirs = features.along(beside)

        def slid(step: tuple[int, int], before: Placement = before) -> Placement:
            return msgspec.structs.replace(before, of=(before.of[0] + step[1] * work.pitch, before.of[1] + step[0] * work.pitch))

        def mismatch(step: tuple[int, int]) -> float:
            own, usable = work.scans[before.source].read(slid(step), down, across, work.pitch, work.period, order=1)
            return float(features.apart(features.along(own), theirs, usable & shown).mean())

        held[patch] = slid(min(steps, key=mismatch))
    return msgspec.structs.replace(work, placements=held)


def _trace(
    work: Patchwork,
    features: _Features,
    owners: NDArray[numpy.int32],
    rows: NDArray[numpy.intp],
    columns: NDArray[numpy.intp],
    patches: NDArray[numpy.int32],
    free: NDArray[numpy.bool],
    /,
    *,
    reach: int = 3,
) -> Generator[float]:
    """Moves each seam by up to `reach` texels to where the two patches it joins differ least, yielding the share done."""
    size, count = owners.shape, len(work.placements)
    disk = numpy.asarray([step for step in product(range(-reach, reach + 1), repeat=2) if math.hypot(*step) <= reach]).T
    low, high = numpy.sort(patches.astype(numpy.int64), axis=0)
    pairs, member = numpy.unique(low * count + high, return_inverse=True)
    parts = numpy.split(numpy.argsort(member, stable=True), numpy.cumsum(numpy.bincount(member))[:-1])
    for done, (pair, part) in enumerate(zip(pairs.tolist(), parts, strict=False)):
        yield done / len(pairs)
        near = numpy.unique((rows[0, part, None] + disk[0]) % size[0] * size[1] + (columns[0, part, None] + disk[1]) % size[1])
        shown = owners.ravel()[near]
        band = near[((shown == pair // count) | (shown == pair % count)) & free.ravel()[near]]
        if not len(band):
            continue
        place = numpy.divmod(band, size[1])
        (one, first), (two, second) = (work.read(numpy.full(len(band), patch, numpy.int32), *place, order=1) for patch in divmod(pair, count))
        cost = features.apart(features.along(one), features.along(two), first & second)

        following = numpy.stack([(place[0] + down) % size[0] * size[1] + (place[1] + across) % size[1] for down, across in ((1, 0), (0, 1), (-1, 0), (0, -1))])
        beside = numpy.minimum(numpy.searchsorted(band, following), len(band) - 1)
        beside[band[beside] != following] = -1
        rim, here, ends = (beside < 0).any(axis=0), owners.ravel()[band] == pair % count, beside[:2].ravel()
        begins = numpy.tile(numpy.arange(len(band)), 2)[ends >= 0]
        steps = cost[begins] + cost[ends[ends >= 0]]
        new = ((rim & here) | ~first) & second
        taken = cut(new, ((rim & ~here) | ~second) & ~new, begins, ends[ends >= 0], numpy.zeros_like(steps), steps, steps, numpy.zeros(len(band)))
        owners.ravel()[band] = numpy.where(taken, pair % count, pair // count)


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
