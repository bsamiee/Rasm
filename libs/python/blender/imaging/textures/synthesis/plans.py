"""One choice of patches carried through every property of the exemplars."""

from collections.abc import Callable, Mapping, Sequence
from functools import cached_property
import math
from types import MappingProxyType
from typing import Final

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft2, rfft2
from scipy.ndimage import distance_transform_edt

from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import completed, Outcome
from rasm.textures.materials.listing import Plane, Transform
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.synthesis.exemplars import Exemplar
from rasm.textures.synthesis.placements import Grid, Placement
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
    """

    exemplars: tuple[Exemplar, ...]
    placements: tuple[Placement, ...]
    owners: NDArray[numpy.int32]
    pitch: float
    period: tuple[float, float]
    reach: float = 0.0
    feather: float = 0.0

    def held(self, kept: NDArray[numpy.bool], /) -> tuple[tuple[Placement, NDArray[numpy.bool]], ...]:
        """Patches with the part of each inside a mask over the target, to hold in another synthesis."""
        rows, columns = self.owners.shape
        inside = kept[numpy.arange(rows)[:, None] * kept.shape[0] // rows, numpy.arange(columns) * kept.shape[1] // columns]
        shown = numpy.where(inside, self.owners, -1)
        return tuple((self.placements[patch], shown == patch) for patch in numpy.unique(shown[shown >= 0]).tolist())

    def maps(self, exemplars: Sequence[Exemplar] = (), /) -> Outcome[MaterialMaps]:
        """Every property all exemplars hold, over the target. Other exemplars of the same sizes take the places of those the plan was made from."""
        sources = tuple(exemplars) or self.exemplars
        listing = sources[0].maps.listing
        shared = tuple(name for name in sources[0].maps.values if all(item.maps.sampled(name) is not None for item in sources))
        rises: dict[str, Plane] = {}

        def carried(name: str, /) -> Outcome[tuple[str, Plane]]:
            uniform = [item.maps[name] for item in sources]
            if all(plane.shape[:2] == (1, 1) and numpy.array_equal(plane, uniform[0]) for plane in uniform):
                return Ok((name, uniform[0]))
            return self._projected(sources, name, rises).map(lambda plane: (name, plane))

        ordered = sorted(shared, key=lambda name: listing.channels[name].transform is not Transform.HEIGHT)
        planes = completed(map(carried, ordered))
        return planes.map(lambda held: MaterialMaps.of(listing, held, metadata=sources[0].maps.metadata, pitch=self.pitch))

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

    def _projected(self, sources: tuple[Exemplar, ...], name: str, rises: dict[str, Plane], /) -> Outcome[Plane]:
        channel = sources[0].maps.listing.channels[name]
        case = channel.transform

        def joined(grids: tuple[Grid, ...], /) -> Plane:
            order = 0 if case is Transform.IDENTITY else 3
            limits = [(grid.values.min(axis=(0, 1)), grid.values.max(axis=(0, 1))) for grid in grids]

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
            if self._mixture is not None and case is not Transform.IDENTITY:
                rows, columns, beyond, share = self._mixture
                for patch in numpy.unique(beyond).tolist():
                    here = beyond == patch
                    values, usable = read(patch, rows[here], columns[here])
                    plane[rows[here], columns[here]] += (share[here] * usable)[:, None] * (values - plane[rows[here], columns[here]])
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
            return plane

        return completed(item.grid(item.plane(name), self.pitch, labels=case is Transform.IDENTITY) for item in sources).map(joined)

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
        rise = numpy.stack([numpy.roll(shift[..., 0], -1, axis=axis) - shift[..., 0] for axis in (1, 0)], axis=2)
        rise[rows[:, 0], columns[:, 0], (rows[:, 0] != rows[:, 1]).astype(numpy.intp)] -= crossing[:, 0]
        return plane + shift, rise / numpy.float32(self.pitch)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _density(values: Plane, tinted: int, /) -> Plane:
    """Logarithm of the first lanes, in which light that falls off across a photograph is a shift."""
    return numpy.concatenate((numpy.log(numpy.maximum(values[..., :tinted], _DARKEST)), values[..., tinted:]), axis=-1)


def _dense(found: tuple[Plane, NDArray[numpy.bool]], tinted: int, /) -> tuple[Plane, NDArray[numpy.bool]]:
    return _density(found[0], tinted), found[1]


def _light(density: Plane, tinted: int, /) -> Plane:
    return numpy.concatenate((numpy.exp(density[..., :tinted]), density[..., tinted:]), axis=-1)


def _tilted(values: Plane, rise: Plane, case: Transform, /) -> Plane:
    """Adds a rise to the right and down to a gradient, or tips a normal by it."""
    if case is Transform.GRADIENT:
        return values + rise
    tipped = numpy.concatenate((values[..., :2] + values[..., 2:] * rise * (-1.0, 1.0), values[..., 2:]), axis=2, dtype=numpy.float32)
    return tipped / numpy.maximum(numpy.linalg.norm(tipped, axis=2, keepdims=True), 1e-12)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PatchPlan"]
