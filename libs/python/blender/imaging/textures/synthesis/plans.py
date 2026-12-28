"""One choice of patches carried through every property of the exemplars."""

from collections.abc import Callable, Generator, Mapping, Sequence
from functools import cached_property
import math
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft2, rfft2
from scipy.ndimage import distance_transform_edt

from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import Outcome
from rasm.records.progress import portion
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.synthesis.exemplars import Exemplar, Grid, Placement
from rasm.textures.synthesis.seams import Seams

# --- [VALUES] ---------------------------------------------------------------------------

_DARKEST: Final = 1e-3
_RELIEF: Final[Mapping[str, str]] = MappingProxyType({"slope": "height", "geometry_normal": "height", "coat_slope": "coat_height", "geometry_coat_normal": "coat_height"})

# --- [TYPES] ----------------------------------------------------------------------------

type _Reader = Callable[[int, NDArray[numpy.intp], NDArray[numpy.intp]], tuple[Plane, NDArray[numpy.bool]]]


class PatchPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Patches chosen for a target, each texel naming the one it shows.

    - `owners`: `(rows, columns)` index into `placements`, -1 where the target is left bare
    - `pitch`: Meters between texels
    - `period`: Meters right and down after which the patches come round again. A target that does not repeat ends before it
    - `reach`: Meters from a seam over which a difference in tone or height between its patches fades out, 0 to leave it
    - `feather`: Meters over which two patches mix across their seam
    - `held`: An earlier plan of the same extent, and the texels that show what it showed
    """

    exemplars: tuple[Exemplar, ...]
    placements: tuple[Placement, ...]
    owners: NDArray[numpy.int32]
    pitch: float
    period: tuple[float, float]
    reach: float = 0.0
    feather: float = 0.0
    held: tuple["PatchPlan", NDArray[numpy.bool]] | None = None

    def maps(self, exemplars: Sequence[Exemplar] = (), /) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Carries every property all exemplars hold over the target. Other exemplars of the same sizes take the places of those the plan was made from.

        Returns:
            Maps of the target at its pitch.

        Yields:
            Share done. Closing the generator stops the work.
        """
        sources = tuple(exemplars) or self.exemplars
        listing = sources[0].maps.listing
        shared = [name for name in sources[0].maps.values if all(item.maps.sampled(name) is not None for item in sources)]
        earlier, begun = None, 0.0
        if self.held is not None:
            shown = yield from portion(self.held[0].maps(sources), start=0.0, share=0.5)
            if isinstance(shown, Error):
                return shown
            earlier, begun = shown.ok, 0.5
        made: dict[str, Plane] = {}
        rises: dict[str, Plane] = {}
        for index, name in enumerate(sorted(shared, key=lambda name: listing.channels[name].transform is not Transform.HEIGHT)):
            planes = [item.maps[name] for item in sources]
            if all(plane.shape[:2] == (1, 1) and numpy.array_equal(plane, planes[0]) for plane in planes):
                made[name] = planes[0]
                continue
            share = (1.0 - begun) / len(shared)
            plane = yield from portion(self._projected(sources, name, rises, None if earlier is None else earlier[name]), start=begun + index * share, share=share)
            if isinstance(plane, Error):
                return plane
            made[name] = plane.ok
        return Ok(MaterialMaps.of(listing, made.items(), metadata=sources[0].maps.metadata, pitch=self.pitch))

    @property
    def periodic(self) -> tuple[bool, bool]:
        """Whether the rows and the columns repeat."""
        rows, columns = (round(length / self.pitch) for length in reversed(self.period))
        return self.owners.shape[0] == rows, self.owners.shape[1] == columns

    @cached_property
    def _seams(self) -> Seams:
        found = Seams.of(self.owners)
        rows, columns, patches = found.rows, found.columns, found.patches
        inside = (self.periodic[0] | (rows[:, 0] <= rows[:, 1])) & (self.periodic[1] | (columns[:, 0] <= columns[:, 1]))
        return Seams(rows[inside], columns[inside], patches[inside])

    @cached_property
    def _mixture(self) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32], Plane] | None:
        """Texels close to a seam with the patch beyond it and its share there."""
        if self.feather <= 0.0:
            return None
        rows, columns, patches = self._seams.rows, self._seams.columns, self._seams.patches
        beyond = numpy.full(self.owners.shape, -1, numpy.int32)
        beyond[rows[:, 0], columns[:, 0]], beyond[rows[:, 1], columns[:, 1]] = patches[:, 1], patches[:, 0]
        down, across = distance_transform_edt(beyond < 0, return_distances=False, return_indices=True)
        distance = numpy.hypot(down - numpy.arange(len(down))[:, None], across - numpy.arange(across.shape[1]))
        near = (distance * self.pitch < self.feather / 2.0) & (self.owners[down, across] == self.owners)
        share = 0.5 - distance[near] * self.pitch / self.feather
        return *near.nonzero(), beyond[down, across][near], (share * share * (3.0 - 2.0 * share)).astype(numpy.float32)

    @cached_property
    def _surroundings(self) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], Plane]:
        """Nearest held texel to each texel, and how much of what holding changed there still counts."""
        kept = numpy.zeros(self.owners.shape, numpy.bool) if self.held is None else self.held[1]
        around = [min(size, math.ceil(self.reach / self.pitch)) * wraps for size, wraps in zip(kept.shape, self.periodic, strict=True)]
        down, across = distance_transform_edt(~numpy.pad(kept, [(pad, pad) for pad in around], mode="wrap"), return_distances=False, return_indices=True)[
            :, around[0] : around[0] + kept.shape[0], around[1] : around[1] + kept.shape[1]
        ]
        apart = numpy.hypot(down - around[0] - numpy.arange(kept.shape[0])[:, None], across - around[1] - numpy.arange(kept.shape[1])) * self.pitch
        share = numpy.clip(1.0 - apart / max(self.reach, self.pitch), 0.0, 1.0)
        return (down - around[0]) % kept.shape[0], (across - around[1]) % kept.shape[1], (share * share * (3.0 - 2.0 * share))[..., None].astype(numpy.float32)

    def _projected(self, sources: tuple[Exemplar, ...], name: str, rises: dict[str, Plane], earlier: Plane | None, /) -> Generator[float, None, Outcome[Plane]]:
        """One property over the target. Heights leave in `rises` what leveling added to their slope, which slopes and normals then take on."""
        channel = sources[0].maps.listing.channels[name]
        case = channel.transform
        grids: list[Grid] = []
        for item in sources:
            sampled = item.grid(item.plane(name), self.pitch, labels=case is Transform.IDENTITY)
            if isinstance(sampled, Error):
                return sampled
            grids.append(sampled.ok)
            yield 0.4 * len(grids) / len(sources)
        limits = [(grid.values.min(axis=(0, 1)), grid.values.max(axis=(0, 1))) for grid in grids]
        order = 0 if case is Transform.IDENTITY else 3

        def read(patch: int, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> tuple[Plane, NDArray[numpy.bool]]:
            placement = self.placements[patch]
            values, usable = grids[placement.source].under(placement.located(rows, columns, self.pitch, self.period), order=order)
            return placement.carried(case, numpy.clip(values, *limits[placement.source])), usable

        plane = numpy.zeros((*self.owners.shape, channel.lanes), numpy.float32)

        def show(band: "slice[int, int, None]", /) -> None:
            owners = self.owners[band]
            for patch in numpy.unique(owners[owners >= 0]).tolist():
                rows, columns = (owners == patch).nonzero()
                plane[rows + band.start, columns] = read(patch, rows + band.start, columns)[0]

        by_rows(show, len(plane), plane[0].size)
        yield 0.6
        if self._mixture is not None and case is not Transform.IDENTITY:
            rows, columns, beyond, share = self._mixture
            for patch in numpy.unique(beyond).tolist():
                here = beyond == patch
                values, usable = read(patch, rows[here], columns[here])
                plane[rows[here], columns[here]] += (share[here] * usable)[:, None] * (values - plane[rows[here], columns[here]])
            yield 0.7
        match case:
            case Transform.HEIGHT if self.reach > 0.0:
                plane, rises[name] = self._leveled(plane, read)
            case Transform.NONE if self.reach > 0.0:
                tinted = 3 * channel.color
                plane = _light(self._leveled(_density(plane, tinted), lambda *texels: _dense(read(*texels), tinted))[0], tinted)
                numpy.clip(plane, channel.least, channel.most, out=plane)
            case Transform.GRADIENT | Transform.DIRECTION_UP if (rise := rises.get(_RELIEF.get(name, ""))) is not None:
                plane = _tilted(plane, rise, case)
            case _:
                pass
        if earlier is not None and self.held is not None and self.held[1].any():
            yield 0.9
            if case in {Transform.HEIGHT, Transform.NONE}:
                down, across, share = self._surroundings
                change = (earlier - plane)[down, across] * share
                plane += change
                if case is Transform.HEIGHT:
                    rises[name] = rises.get(name, 0.0) + _rise(change[..., 0], self.pitch)
            plane = numpy.where(self.held[1][..., None], earlier, plane)
        return Ok(plane)

    def _leveled(self, plane: Plane, read: _Reader, /) -> tuple[Plane, Plane]:
        """Shifts both sides of every seam until they meet, less with distance from it.

        A step between two patches is taken out as far as it holds along their seam. What a few texels
        alone differ by belongs to the pattern and stays.

        Returns:
            Shifted values, and what the shift adds to the rise of the first lane to the right and down.
        """
        rows, columns = self._seams.rows, self._seams.columns
        crossing = numpy.zeros((len(rows), plane.shape[2]), numpy.float32)
        for (first, second), part in self._seams.grouped():
            turned = self._seams.patches[part, 0] != first
            near, far = turned.astype(numpy.intp), 1 - turned
            here, there = ((rows[part, side], columns[part, side]) for side in (near, far))
            own, other = plane[here], plane[there]
            (beyond, seen), (before, shown) = read(first, *there), read(second, *here)
            total = numpy.maximum(1.0, seen.astype(numpy.float32) + shown)[:, None]
            missing = ((beyond - own) * seen[:, None] + (other - before) * shown[:, None]) / total - (other - own)
            middle = numpy.median(missing, axis=0)
            spread = 2.0 * numpy.median(abs(missing - middle), axis=0)
            crossing[part] = numpy.clip(missing, middle - spread, middle + spread) * numpy.where(turned, -1.0, 1.0)[:, None]
        shape = plane.shape[:2]
        size = tuple(extent if wraps else extent + math.ceil(4.0 * self.reach / self.pitch) for extent, wraps in zip(shape, self.periodic, strict=True))
        around = 2.0 * numpy.cos(2.0 * numpy.pi * numpy.fft.fftfreq(size[0]))[:, None] + 2.0 * numpy.cos(2.0 * numpy.pi * numpy.fft.rfftfreq(size[1])) - 4.0 - (self.pitch / self.reach) ** 2
        shift = numpy.empty_like(plane)
        for lane in range(plane.shape[2]):
            sources = numpy.zeros(size, numpy.float32)
            numpy.add.at(sources, (rows[:, 0], columns[:, 0]), crossing[:, lane])
            numpy.subtract.at(sources, (rows[:, 1], columns[:, 1]), crossing[:, lane])
            shift[..., lane] = irfft2(rfft2(sources, workers=-1) / around.astype(numpy.float32), s=size, workers=-1)[: shape[0], : shape[1]]
        rise = _rise(shift[..., 0], self.pitch)
        rise[rows[:, 0], columns[:, 0], (rows[:, 0] != rows[:, 1]).astype(numpy.intp)] -= crossing[:, 0] / self.pitch
        return plane + shift, rise


# --- [OPERATIONS] -----------------------------------------------------------------------


def _density(values: Plane, tinted: int, /) -> Plane:
    """Logarithm of the first lanes, in which light that falls off across a photograph is a shift."""
    return numpy.concatenate((numpy.log(numpy.maximum(values[..., :tinted], _DARKEST)), values[..., tinted:]), axis=-1)


def _dense(found: tuple[Plane, NDArray[numpy.bool]], tinted: int, /) -> tuple[Plane, NDArray[numpy.bool]]:
    return _density(found[0], tinted), found[1]


def _light(density: Plane, tinted: int, /) -> Plane:
    return numpy.concatenate((numpy.exp(density[..., :tinted]), density[..., tinted:]), axis=-1)


def _rise(height: Plane, pitch: float, /) -> Plane:
    """Meters gained for each meter right and down on a target that repeats."""
    return numpy.stack([(numpy.roll(height, -1, axis=axis) - height) / numpy.float32(pitch) for axis in (1, 0)], axis=2)


def _tilted(values: Plane, rise: Plane, case: Transform, /) -> Plane:
    """Adds a rise to the right and down to a gradient, or tips a normal by it."""
    if case is Transform.GRADIENT:
        return values + rise
    tipped = numpy.concatenate((values[..., :2] + values[..., 2:] * rise * (-1.0, 1.0), values[..., 2:]), axis=2, dtype=numpy.float32)
    return tipped / numpy.maximum(numpy.linalg.norm(tipped, axis=2, keepdims=True), 1e-12)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PatchPlan"]
