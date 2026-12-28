"""One choice of patches, read in windows of any property the exemplars hold."""

from collections.abc import Generator, Mapping, Sequence
from functools import cached_property
import math
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt, median
from scipy.sparse import coo_array
from scipy.sparse.linalg import splu

from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import completed, Outcome
from rasm.records.progress import portion
from rasm.textures.materials.listing import Channel, Plane, Transform
from rasm.textures.materials.maps import COVERAGE, Window
from rasm.textures.materials.programs import Raster, stepped
from rasm.textures.synthesis.exemplars import Exemplar, Patchwork, Placement, Scan, stretched

# --- [VALUES] ---------------------------------------------------------------------------

_DARKEST: Final = 1e-3
_FORMED: Final = 2**21
_RELIEF: Final[Mapping[str, str]] = MappingProxyType({"slope": "height", "geometry_normal": "height", "coat_slope": "coat_height", "geometry_coat_normal": "coat_height"})

# --- [TYPES] ----------------------------------------------------------------------------


class Seams(msgspec.Struct, frozen=True, eq=False):
    """Neighboring texels two patches meet between, the first of each `(2, meetings)` above or to the left of the second."""

    rows: NDArray[numpy.intp]
    columns: NDArray[numpy.intp]
    patches: NDArray[numpy.int32]

    @classmethod
    def of(cls, owners: NDArray[numpy.int32], extent: tuple[int, int], /) -> "Seams":
        """Finds every meeting on a target that comes round after `extent` rows and columns, where nothing owns what `owners` leaves out."""

        def met(band: "slice[int, int, None]", /) -> NDArray[numpy.intp]:
            here = around(owners, extent, numpy.arange(band.start, band.stop + 1), numpy.arange(extent[1] + 1))
            first = here[:-1, :-1]

            def across(second: NDArray[numpy.int32], down: int, right: int, /) -> NDArray[numpy.intp]:
                rows, columns = ((first != second) & (first >= 0) & (second >= 0)).nonzero()
                texels = rows + band.start, (rows + band.start + down) % extent[0], columns, (columns + right) % extent[1]
                return numpy.stack((*texels, first[rows, columns], second[rows, columns]))

            return numpy.concatenate((across(here[1:, :-1], 1, 0), across(here[:-1, 1:], 0, 1)), axis=1)

        rows, columns, patches = numpy.split(numpy.concatenate(by_rows(met, owners.shape[0], extent[1]), axis=1), 3)
        return cls(rows, columns, patches.astype(numpy.int32))


class _Cells(msgspec.Struct, frozen=True, eq=False):
    """The part of each patch in each cell of a grid over the target, which leveling shifts as one.

    - `keys`: Cell and patch of each part as one number, in order
    - `area`: Texels of each, and `row` and `column` one of them
    """

    extent: tuple[int, int]
    grid: tuple[int, int]
    keys: NDArray[numpy.int64]
    area: NDArray[numpy.int64]
    row: NDArray[numpy.intp]
    column: NDArray[numpy.intp]

    @classmethod
    def of(cls, owners: NDArray[numpy.int32], extent: tuple[int, int], side: int, /) -> "_Cells":
        """Divides a target into cells of about `side` texels."""
        grid = max(1, extent[0] // side), max(1, extent[1] // side)

        def parted(band: "slice[int, int, None]", /) -> NDArray[numpy.int64]:
            rows, columns = (owners[band] >= 0).nonzero()
            rows += band.start
            keys = (rows * grid[0] // extent[0] * grid[1] + columns * grid[1] // extent[1] << 32) + owners[rows, columns]
            found, first, count = numpy.unique(keys, return_index=True, return_counts=True)
            return numpy.stack((found, count, rows[first], columns[first]))

        parts, counts, rows, columns = numpy.concatenate(by_rows(parted, owners.shape[0], owners.shape[1]), axis=1)
        keys, first, member = numpy.unique(parts, return_index=True, return_inverse=True)
        return cls(extent, grid, keys, numpy.bincount(member, counts), rows[first], columns[first])

    def beside(self, cells: NDArray[numpy.int64], patches: NDArray[numpy.int32], down: int, across: int, /) -> NDArray[numpy.intp]:
        """Part of a patch in the cell a few cells away, -1 where it has none."""
        row, column = numpy.divmod(cells, self.grid[1])
        keys = ((row + down) % self.grid[0] * self.grid[1] + (column + across) % self.grid[1] << 32) + patches
        place = numpy.minimum(numpy.searchsorted(self.keys, keys), len(self.keys) - 1)
        return numpy.where(self.keys[place] == keys, place, -1)

    def between(self, shifts: Plane, patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> Plane:
        """Shifts of patches at texels, smooth over the cells each patch reaches."""
        at = [(texels + 0.5) * count / size - 0.5 for texels, count, size in zip((rows, columns), self.grid, self.extent, strict=True)]
        (row, column), (below, right) = (numpy.floor(place).astype(numpy.int64) for place in at), (place - numpy.floor(place) for place in at)
        total, weight = numpy.zeros((len(rows), shifts.shape[1]), numpy.float32), numpy.zeros((len(rows), 1), numpy.float32)
        for down, across in ((0, 0), (0, 1), (1, 0), (1, 1)):
            part = self.beside((row % self.grid[0]) * self.grid[1] + column % self.grid[1], patches, down, across)
            share = (numpy.where(down, below, 1.0 - below) * numpy.where(across, right, 1.0 - right) * (part >= 0))[:, None].astype(numpy.float32)
            total += share * shifts[part]
            weight += share
        return total / weight


class _Reading(msgspec.Struct, frozen=True, eq=False):
    """What a plan needs before it can show some properties anywhere.

    - `lanes`: Place of each property among those a patchwork reads side by side
    - `shifts`: What leveling adds to every part of a patch, heights with their rise to the right and down, by the place of a property in `leveled`
    - `earlier`: The same of the plan whose texels stay
    """

    work: Patchwork
    lanes: Mapping[str, "slice[int, int, None]"]
    shifts: Plane
    leveled: Mapping[str, "slice[int, int, None]"]
    earlier: "_Reading | None"


class PatchPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Patches chosen for a target, each texel naming the one it shows.

    - `placements`: Patches by number, some of them covered whole by others
    - `owners`: `(rows, columns)` index into `placements`, -1 where the target is left bare
    - `pitch`: Meters between texels
    - `period`: Meters right and down after which the patches come round again. A target that does not repeat ends before it
    - `reach`: Meters from a seam over which a difference in tone between its patches fades out, 0 to leave it and that in height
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

    @property
    def extent(self) -> tuple[int, int]:
        """Rows and columns after which the patches come round again."""
        return round(self.period[1] / self.pitch), round(self.period[0] / self.pitch)

    def raster(self, exemplars: Sequence[Exemplar] = (), /) -> Raster:
        """The target as a surface to read whole, in windows or in steps, bare texels as uncovered ones.

        It holds every property all exemplars hold. Other exemplars of the same sizes take the places of those the plan was made from.
        """
        sources, readings = tuple(exemplars) or self.exemplars, dict[tuple[str, ...], Outcome[_Reading]]()
        listing, rows, columns = sources[0].maps.listing, *self.owners.shape

        def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            whole = listing.stored.keys() <= properties.keys()
            stated = {name for name, channel in listing.channels.items() if all(item.maps.sampled(name) is not None for item in sources) or (channel.derived and name in properties)}
            planes = {name: [item.maps[name] for item in sources] for name in stated if name in properties or (whole and listing.channels[name].derived)}
            even = {name: held[0] for name, held in planes.items() if all(plane.shape[:2] == (1, 1) and numpy.array_equal(plane, held[0]) for plane in held)}
            names, begun = tuple(name for name in planes if name not in even), 0.0
            if names not in readings:
                readings[names], begun = (yield from portion(self._prepared(sources, names), start=0.0, share=0.3)), 0.3
            match readings[names]:
                case Ok(reading):

                    def formed(area: Window, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
                        yield 0.0
                        shown, laid = self._shown(reading, area, tuple(name for name in names if name in planes))
                        held = {name: _reduced(plane, reduction, listing.channels[name].transform) for name, plane in {**shown, **even}.items()}
                        covered = held.get(COVERAGE, numpy.ones((1, 1, 1), numpy.float32))
                        return Ok({**held, COVERAGE: covered if laid.all() else covered * _reduced(laid[..., None].astype(numpy.float32), reduction, Transform.NONE)})

                    texels = window.width * reduction
                    return (yield from portion(stepped(formed, window, reduction, rows=_FORMED // texels), start=begun, share=1.0 - begun))
                case Error(faults):
                    return Error(faults)

        return Raster(listing=listing, shape=(rows, columns), texel=self.pitch, repeats=(rows == self.extent[0], columns == self.extent[1]), read=read)

    # --- [LEVELING]

    @cached_property
    def _cells(self) -> _Cells:
        return _Cells.of(self.owners, self.extent, max(1, round(self.reach / self.pitch / 8.0), max(self.extent) // 256))

    @cached_property
    def _seams(self) -> Seams:
        return Seams.of(self.owners, self.extent)

    def _prepared(self, sources: tuple[Exemplar, ...], names: tuple[str, ...], /) -> Generator[float, None, Outcome[_Reading]]:
        """Reads the exemplars at the pitch of the target and levels the patches in every property that has a tone or a height."""
        channels = sources[0].maps.listing.channels
        named = tuple(dict.fromkeys((*names, *(parent for name in names if (parent := _RELIEF.get(name)) and all(item.maps.sampled(parent) is not None for item in sources)))))
        scans = completed(Scan.of(item, self.pitch, named) for item in sources)
        yield 0.3
        earlier = None if self.held is None else (yield from portion(self.held[0]._prepared(sources, names), start=0.3, share=0.3))
        match scans, earlier:
            case Error(faults), _:
                return Error(faults)
            case _, Error(faults):
                return Error(faults)
            case Ok(read), _:
                before = None if earlier is None else earlier.ok
        work = Patchwork(read, self.placements, self.pitch, self.period)
        ends = numpy.cumsum((0, *(channels[name].lanes for name in named))).tolist()
        lanes = {name: slice(first, last) for name, first, last in zip(named, ends, ends[1:])}
        shifted = [name for name in named if channels[name].transform in {Transform.HEIGHT, Transform.NONE} and name != COVERAGE and self.reach > 0.0]
        leveled, shifts = dict[str, "slice[int, int, None]"](), numpy.zeros((len(self._cells.keys), 0), numpy.float32)
        if shifted:
            tones, heights = ([name for name in shifted if (channels[name].transform is Transform.HEIGHT) == high] for high in (False, True))
            for group in filter(None, (tones, heights)):
                found = self._leveled(work, group, lanes, before)
                sizes = numpy.cumsum((shifts.shape[1], *(3 if group is heights else channels[name].lanes for name in group))).tolist()
                leveled |= {name: slice(first, last) for name, first, last in zip(group, sizes, sizes[1:])}
                shifts = numpy.concatenate((shifts, found), axis=1)
                yield 0.9
        return Ok(_Reading(work, lanes, shifts, leveled, before))

    def _leveled(self, work: Patchwork, names: list[str], lanes: Mapping[str, "slice[int, int, None]"], earlier: _Reading | None, /) -> Plane:
        """Finds the shift of every part of a patch with which patches meet at one tone or one height.

        Each seam takes out what its patches usually differ by there, and shifts change slowly inside a
        patch. A tone fades back to that of the exemplar over the reach, and a height over the whole
        target alone, as nothing says where its zero lies. Texels that stay keep the shift they had.
        """
        cells, seams, channels = self._cells, self._seams, work.scans[0].channels
        high = channels[names[0]].transform is Transform.HEIGHT
        rows, columns = seams.rows.ravel(), seams.columns.ravel()
        (one, held), (other, shown) = (work.read(numpy.tile(patches, 2), rows, columns, order=1) for patches in seams.patches)
        both = held & shown
        apart = numpy.concatenate([_dense(one[both, lanes[name]], channels[name]) - _dense(other[both, lanes[name]], channels[name]) for name in names], axis=1)
        at = seams.rows * cells.grid[0] // cells.extent[0] * cells.grid[1] + seams.columns * cells.grid[1] // cells.extent[1]
        begins, ends = (cells.beside(at[side], seams.patches[side], 0, 0) for side in (0, 1))
        count = len(cells.keys)
        joints, member, meetings = numpy.unique(begins * count + ends, return_inverse=True, return_counts=True)
        within = numpy.tile(member, 2)[both]
        steps = numpy.nan_to_num(numpy.stack([median(lane, within, numpy.arange(len(joints))) for lane in apart.T], axis=1)) if len(within) else numpy.zeros((len(joints), apart.shape[1]))

        # --- [SYSTEM]

        cell, patch = cells.keys >> 32, (cells.keys & (2**32 - 1)).astype(numpy.int32)
        onward = [(numpy.arange(count), cells.beside(cell, patch, down, across)) for down, across in ((1, 0), (0, 1))]
        tails, heads = (numpy.concatenate((seam, *(pair[side][pair[1] >= 0] for pair in onward))) for side, seam in enumerate(numpy.divmod(joints, count)))
        weights = numpy.concatenate((meetings, numpy.ones(len(tails) - len(joints))))
        screen = cells.area / (max(cells.extent) if high else self.reach / self.pitch) ** 2
        aims = numpy.zeros((count, apart.shape[1]))
        numpy.add.at(aims, heads[: len(joints)], steps * meetings[:, None])
        numpy.subtract.at(aims, tails[: len(joints)], steps * meetings[:, None])
        if earlier is not None and self.held is not None:
            down, across = (texels.clip(0, size - 1) * kept // size for texels, size, kept in zip((cells.row, cells.column), self.owners.shape, self.held[1].shape, strict=True))
            stays = numpy.flatnonzero(self.held[1][down, across])
            before = self.held[0]._cells.between(earlier.shifts, patch[stays], cells.row[stays], cells.column[stays]) if earlier.leveled else numpy.zeros((len(stays), 0))
            pins = numpy.concatenate([before[:, earlier.leveled[name]][:, : 1 if high else None] if name in earlier.leveled else numpy.zeros((len(stays), lanes[name].stop - lanes[name].start)) for name in names], axis=1)
            screen[stays], aims[stays] = 1e6, 1e6 * pins
        diagonal = numpy.arange(count)
        entries = numpy.concatenate((-weights, -weights, weights, weights, screen))
        system = coo_array((entries, (numpy.concatenate((tails, heads, tails, heads, diagonal)), numpy.concatenate((heads, tails, tails, heads, diagonal)))), shape=(count, count))
        shifts = splu(system.tocsc(), permc_spec="MMD_AT_PLUS_A", diag_pivot_thresh=0.0, options={"SymmetricMode": True}).solve(aims)
        if not high:
            return shifts.astype(numpy.float32)

        def rise(down: int, across: int, length: float, /) -> NDArray[numpy.float64]:
            before, after = (cells.beside(cell, patch, way * down, way * across) for way in (-1, 1))
            ahead, behind = (numpy.where((part >= 0)[:, None], shifts[part], shifts) for part in (after, before))
            return (ahead - behind) / (numpy.maximum(1, (before >= 0).astype(int) + (after >= 0)) * length)[:, None]

        across, down = rise(0, 1, self.period[0] / cells.grid[1]), rise(1, 0, self.period[1] / cells.grid[0])
        return numpy.stack((shifts, across, down), axis=2).reshape(count, -1).astype(numpy.float32)

    # --- [TEXELS]

    def _shown(self, reading: _Reading, window: Window, names: tuple[str, ...], /) -> tuple[dict[str, Plane], NDArray[numpy.bool]]:
        """Properties over a window with the texels a patch covers. Leveled patches mix over the feather, labels alone keeping a sharp seam."""
        channels, lanes = reading.work.scans[0].channels, reading.lanes
        rows, columns = window.top + numpy.arange(window.height), window.left + numpy.arange(window.width)
        margin = math.ceil(self.feather / 2.0 / self.pitch) + 1 if self.feather > 0.0 else 0
        owners = around(self.owners, self.extent, *(numpy.arange(texels[0] - margin, texels[-1] + margin + 1) for texels in (rows, columns)))
        inner = numpy.s_[margin : margin + window.height, margin : margin + window.width]

        def leveled(patches: NDArray[numpy.int32], texels: "tuple[NDArray[numpy.intp], NDArray[numpy.intp]]", met: "tuple[NDArray[numpy.intp], NDArray[numpy.intp]]", /) -> tuple[Plane, NDArray[numpy.bool]]:
            """What patches show at texels, shifted as where each lies nearest."""
            values, usable = reading.work.read(patches, *texels)
            if reading.leveled:
                shifts = self._cells.between(reading.shifts, patches, *met)
                for name, part in lanes.items():
                    values[:, part] = _shifted(values[:, part], channels[name], shifts, reading.leveled.get(name), reading.leveled.get(_RELIEF.get(name, "")))
            return values, usable

        laid = owners[inner] >= 0
        plane = numpy.concatenate([numpy.broadcast_to(numpy.float32(channel.unformed), (*laid.shape, channel.lanes)) for channel in channels.values()], axis=2)
        down, across = laid.nonzero()
        plane[laid] = leveled(owners[inner][laid], (rows[down], columns[across]), (rows[down], columns[across]))[0]
        if margin:
            down, across, beyond, share, met = _mixture(owners, self.feather / self.pitch, inner)
            values, usable = leveled(beyond, (rows[down], columns[across]), (met[0] + window.top - margin, met[1] + window.left - margin))
            mixes = numpy.concatenate([numpy.full(channel.lanes, channel.transform is not Transform.IDENTITY) for channel in channels.values()])
            plane[down, across] += (share * usable)[:, None] * mixes * (values - plane[down, across])
        planes = {name: plane[..., lanes[name]] for name in names}
        if self.held is None or reading.earlier is None:
            return planes, laid
        kept = stretched(self.held[1], (self.owners.shape[0], self.owners.shape[1]), numpy.s_[window.top : window.top + window.height])[:, columns]
        if not kept.any():
            return planes, laid
        before, _ = self.held[0]._shown(reading.earlier, window, names)
        return {name: numpy.where(kept[..., None], before[name], held) for name, held in planes.items()}, laid


# --- [OPERATIONS] -----------------------------------------------------------------------


def around(owners: NDArray[numpy.int32], extent: tuple[int, int], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> NDArray[numpy.int32]:
    """Owners at rows and columns of a target that comes round after `extent`, -1 past what it covers."""
    down, across = rows % extent[0], columns % extent[1]
    found = owners[numpy.ix_(numpy.minimum(down, owners.shape[0] - 1), numpy.minimum(across, owners.shape[1] - 1))]
    return numpy.where((down < owners.shape[0])[:, None] & (across < owners.shape[1]), found, -1)


def _mixture(owners: NDArray[numpy.int32], feather: float, inner: "tuple[slice[int, int, None], slice[int, int, None]]", /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32], Plane, NDArray[numpy.intp]]:
    """Texels of the inner part of a window close to a seam, with the patch beyond it, its share there and the texel of the window at which they meet."""
    beyond = numpy.full(owners.shape, -1, numpy.int32)
    for first, second in ((numpy.s_[:-1], numpy.s_[1:]), (numpy.s_[:, :-1], numpy.s_[:, 1:])):
        apart = (owners[first] != owners[second]) & (owners[first] >= 0) & (owners[second] >= 0)
        beyond[first][apart], beyond[second][apart] = owners[second][apart], owners[first][apart]
    distance, (down, across) = distance_transform_edt(beyond < 0, return_indices=True) if (beyond >= 0).any() else (numpy.full(owners.shape, numpy.inf), numpy.indices(owners.shape))
    near = ((distance < feather / 2.0) & (owners[down, across] == owners))[inner]
    share = 0.5 - distance[inner][near] / feather
    return *near.nonzero(), beyond[down, across][inner][near], (share * share * (3.0 - 2.0 * share)).astype(numpy.float32), numpy.stack((down[inner][near], across[inner][near]))


def _dense(values: Plane, channel: Channel, /) -> Plane:
    """Logarithm of a color, in which light that falls off across a photograph is a shift."""
    return numpy.concatenate((numpy.log(numpy.maximum(values[:, :3], _DARKEST)), values[:, 3:]), axis=1) if channel.color else values


def _shifted(values: Plane, channel: Channel, shifts: Plane, own: "slice[int, int, None] | None", relief: "slice[int, int, None] | None", /) -> Plane:
    """Adds what leveling found to a property: a height, a tone, or the rise of the height a slope or normal belongs to."""
    match channel.transform:
        case Transform.HEIGHT if own is not None:
            return values + shifts[:, own][:, :1]
        case Transform.NONE if own is not None and channel.color:
            return numpy.concatenate((values[:, :3] * numpy.exp(shifts[:, own][:, :3]), values[:, 3:] + shifts[:, own][:, 3:]), axis=1).clip(channel.least, channel.most)
        case Transform.NONE if own is not None:
            return (values + shifts[:, own]).clip(channel.least, channel.most)
        case Transform.GRADIENT if relief is not None:
            return values + shifts[:, relief][:, 1:]
        case Transform.DIRECTION_UP if relief is not None:
            tipped = numpy.concatenate((values[:, :2] + values[:, 2:] * shifts[:, relief][:, 1:] * numpy.float32((-1.0, 1.0)), values[:, 2:]), axis=1)
            return tipped / numpy.maximum(numpy.linalg.norm(tipped, axis=1, keepdims=True), 1e-12)
        case _:
            return values


def _reduced(plane: Plane, reduction: int, transform: Transform, /) -> Plane:
    """Mean of each square of texels, or the label in its middle."""
    if reduction == 1 or plane.shape[:2] == (1, 1):
        return plane
    if transform is Transform.IDENTITY:
        return plane[reduction // 2 :: reduction, reduction // 2 :: reduction]
    rows, columns, lanes = plane.shape[0] // reduction, plane.shape[1] // reduction, plane.shape[2]
    return plane.reshape(rows, reduction, columns, reduction, lanes).mean(axis=(1, 3))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PatchPlan"]
