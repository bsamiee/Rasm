"""One choice of patches, read in windows of any property the exemplars hold."""

from collections.abc import Generator, Mapping, Sequence
from functools import cached_property, lru_cache
import math
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt, median
from scipy.sparse import coo_array
from scipy.sparse.linalg import splu, SuperLU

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
    def of(cls, owners: NDArray[numpy.int32], extent: tuple[int, int], side: int, /) -> Self:
        """Divides a target into cells of about `side` texels."""
        grid = max(1, extent[0] // side), max(1, extent[1] // side)

        def parted(band: "slice[int, int, None]", /) -> NDArray[numpy.int64]:
            rows, columns = (owners[band] >= 0).nonzero()
            rows += band.start
            found, first, count = numpy.unique(_key(rows, columns, grid, extent, owners[rows, columns]), return_index=True, return_counts=True)
            return numpy.stack((found, count, rows[first], columns[first]))

        parts, counts, rows, columns = numpy.concatenate(by_rows(parted, owners.shape[0], owners.shape[1]), axis=1)
        keys, first, member = numpy.unique(parts, return_index=True, return_inverse=True)
        return cls(extent, grid, keys, numpy.bincount(member, counts), rows[first], columns[first])

    def part(self, rows: NDArray[numpy.int64], columns: NDArray[numpy.int64], patches: NDArray[numpy.int32], extent: tuple[int, int] | None = None, /) -> NDArray[numpy.intp]:
        """Part of patches in cells by row and column, or in those under texels of an `extent`, -1 where a patch has none."""
        keys = _key(rows, columns, self.grid, extent or self.grid, patches)
        place = numpy.minimum(numpy.searchsorted(self.keys, keys), len(self.keys) - 1)
        return numpy.where(self.keys[place] == keys, place, -1)

    def beside(self, down: int, across: int, /) -> NDArray[numpy.intp]:
        """Part of the same patch a few cells away from every part, -1 where it has none."""
        row, column = numpy.divmod(self.keys >> 32, self.grid[1])
        return self.part(row + down, column + across, (self.keys & (2**32 - 1)).astype(numpy.int32))

    def around(self, patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> tuple[NDArray[numpy.intp], Plane]:
        """The parts whose shifts a texel of a patch takes, `(4, texels)`, with the share of each, so shifts run smoothly over the cells the patch reaches."""
        at = numpy.stack([(texels + 0.5) * count / size - 0.5 for texels, count, size in zip((rows, columns), self.grid, self.extent, strict=True)])
        low = numpy.floor(at).astype(numpy.int64)
        (below, right), corners = at - low, ((0, 0), (0, 1), (1, 0), (1, 1))
        parts = numpy.stack([self.part(low[0] + down, low[1] + across, patches) for down, across in corners])
        shares = (parts >= 0) * numpy.stack([(below if down else 1.0 - below) * (right if across else 1.0 - right) for down, across in corners])
        return parts, (shares / shares.sum(axis=0)).astype(numpy.float32)


class _Reading(msgspec.Struct, frozen=True, eq=False):
    """What a plan needs before it can show some properties anywhere.

    - `lanes`: Place of each property among those the patchwork reads side by side
    - `shifts`: What leveling adds to a property in every part of a patch, a height with its rise to the right and down
    - `earlier`: The same of the plan whose texels stay
    """

    work: Patchwork
    lanes: Mapping[str, "slice[int, int, None]"]
    shifts: Mapping[str, Plane]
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
        listing, (rows, columns) = sources[0].maps.listing, self.owners.shape

        def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            stated = (name for name in sources[0].maps.values if listing.stored.keys() <= properties.keys())
            wanted = (name for name in dict.fromkeys((*properties, *stated)) if _held(sources, name) or (name in properties and listing.channels[name].derived))
            planes = {name: [item.maps[name] for item in sources] for name in wanted}
            even = {name: held[0] for name, held in planes.items() if all(plane.shape[:2] == (1, 1) and numpy.array_equal(plane, held[0]) for plane in held)}
            names, begun = tuple(name for name in planes if name not in even), 0.0
            if names not in readings:
                readings[names], begun = (yield from portion(self._prepared(sources, names), start=0.0, share=0.3)), 0.3
            match readings[names]:
                case Ok(reading):

                    def formed(area: Window, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
                        yield 0.0
                        shown, laid = self._shown(reading, area, names)
                        covered = even.get(COVERAGE, shown.get(COVERAGE, numpy.ones((1, 1, 1), numpy.float32)))
                        held = {**shown, **even, COVERAGE: covered if laid.all() else covered * laid[..., None]}
                        return Ok({name: _reduced(plane, reduction, listing.channels[name].transform) for name, plane in held.items()})

                    return (yield from portion(stepped(formed, window, reduction, rows=_FORMED // (window.width * reduction)), start=begun, share=1.0 - begun))
                case Error(faults):
                    return Error(faults)

        return Raster(listing=listing, shape=(rows, columns), texel=self.pitch, repeats=(rows == self.extent[0], columns == self.extent[1]), read=read)

    # --- [LEVELING]

    @cached_property
    def _cells(self) -> _Cells:
        return _Cells.of(self.owners, self.extent, max(1, round(self.reach / self.pitch / 8.0), max(self.extent) // 256))

    @cached_property
    def _earlier(self) -> "tuple[PatchPlan, NDArray[numpy.bool]] | None":
        """The earlier plan over the texels of this one."""
        if self.held is None or self.held[0].owners.shape == self.owners.shape:
            return self.held
        shape = self.owners.shape[0], self.owners.shape[1]
        return msgspec.structs.replace(self.held[0], owners=stretched(self.held[0].owners, shape), pitch=self.pitch), self.held[1]

    def _prepared(self, sources: tuple[Exemplar, ...], names: tuple[str, ...], /) -> Generator[float, None, Outcome[_Reading]]:
        """Reads the exemplars at the pitch of the target and levels patches until they meet at one tone and one height.

        Each seam takes out what its patches usually differ by there, and shifts change slowly inside a
        patch. A tone fades back to that of the exemplar over the reach, and a height over the whole
        target alone, as nothing says where its zero lies. Texels that stay keep the shift they had.
        """
        channels = sources[0].maps.listing.channels
        named = tuple(dict.fromkeys((*names, *(_RELIEF[name] for name in names if name in _RELIEF and _held(sources, _RELIEF[name])))))
        scans = completed(Scan.of(item, self.pitch, named) for item in sources)
        earlier = Ok(None) if self._earlier is None else (yield from portion(self._earlier[0]._prepared(sources, names), start=0.0, share=0.4))
        if isinstance(scans, Error) or isinstance(earlier, Error):
            return scans if isinstance(scans, Error) else earlier
        ends = numpy.cumsum((0, *(channels[name].lanes for name in named))).tolist()
        work, lanes, shifts = Patchwork(scans.ok, self.placements, self.pitch, self.period), dict(zip(named, map(slice, ends, ends[1:]), strict=False)), dict[str, Plane]()
        toned = [name for name in named if channels[name].transform in {Transform.HEIGHT, Transform.NONE} and name != COVERAGE and self.reach > 0.0]
        if not toned or not len(self._cells.keys):
            return Ok(_Reading(work, lanes, shifts, earlier.ok))
        yield 0.5
        cells, (rows, columns, patches) = self._cells, seams(self.owners, self.extent)
        (one, first), (other, second) = (work.read(numpy.tile(held, 2), rows.ravel(), columns.ravel(), order=1) for held in patches)
        both, count = first & second, len(cells.keys)
        begins, ends = (cells.part(rows[side], columns[side], patches[side], cells.extent) for side in (0, 1))
        joints, member, meetings = numpy.unique(begins * count + ends, return_inverse=True, return_counts=True)
        within, onward = numpy.tile(member, 2)[both], [cells.beside(1, 0), cells.beside(0, 1)]
        tails = numpy.concatenate((joints // count, *(numpy.flatnonzero(part >= 0) for part in onward)))
        heads, weights = numpy.concatenate((joints % count, *(part[part >= 0] for part in onward))), numpy.ones(len(tails))
        weights[: len(joints)] = meetings
        stays, kept = numpy.zeros(0, numpy.intp), (numpy.zeros((4, 0), numpy.intp), numpy.zeros((4, 0), numpy.float32))
        if self._earlier is not None:
            stays = numpy.flatnonzero(stretched(self._earlier[1], (self.owners.shape[0], self.owners.shape[1]))[cells.row, cells.column])
            kept = self._earlier[0]._cells.around((cells.keys[stays] & (2**32 - 1)).astype(numpy.int32), cells.row[stays], cells.column[stays])

        @lru_cache
        def system(reach: float, /) -> SuperLU:
            screen, diagonal = cells.area / reach**2, numpy.arange(count)
            screen[stays] = 1e6
            places = numpy.concatenate((tails, heads, tails, heads, diagonal)), numpy.concatenate((heads, tails, tails, heads, diagonal))
            matrix = coo_array((numpy.concatenate((-weights, -weights, weights, weights, screen)), places), shape=(count, count)).tocsc()
            return splu(matrix, permc_spec="MMD_AT_PLUS_A", diag_pivot_thresh=0.0, options={"SymmetricMode": True})

        for done, name in enumerate(toned):
            yield 0.6 + 0.4 * done / len(toned)
            high, apart = channels[name].transform is Transform.HEIGHT, _dense(one[both, lanes[name]], channels[name]) - _dense(other[both, lanes[name]], channels[name])
            steps = numpy.nan_to_num(numpy.stack([median(lane, within, numpy.arange(len(joints))) for lane in apart.T], axis=1)) * meetings[:, None]
            aims = numpy.zeros((count, channels[name].lanes))
            numpy.add.at(aims, joints % count, steps)
            numpy.subtract.at(aims, joints // count, steps)
            aims[stays] = 1e6 * _taken(earlier.ok.shifts[name], *kept)[:, : aims.shape[1]] if earlier.ok is not None and name in earlier.ok.shifts else 0.0
            shift = system(max(cells.extent) if high else self.reach / self.pitch).solve(aims)

            def rise(down: int, across: int, length: float, shift: Plane = shift) -> Plane:
                ends = [cells.beside(way * down, way * across) for way in (1, -1)]
                ahead, behind = (numpy.where(part[:, None] >= 0, shift[part], shift) for part in ends)
                return (ahead - behind) / (length * numpy.maximum(1, sum((part >= 0).astype(int) for part in ends)))[:, None]

            sides = (rise(0, 1, self.period[0] / cells.grid[1]), rise(1, 0, self.period[1] / cells.grid[0])) if high else ()
            shifts[name] = numpy.concatenate((shift, *sides), axis=1, dtype=numpy.float32)
        return Ok(_Reading(work, lanes, shifts, earlier.ok))

    # --- [TEXELS]

    def _shown(self, reading: _Reading, window: Window, names: tuple[str, ...], /) -> tuple[dict[str, Plane], NDArray[numpy.bool]]:
        """Properties over a window with the texels a patch covers. Patches mix over the feather once leveled, and labels keep a sharp seam."""
        channels, corner = reading.work.scans[0].channels, numpy.asarray(((window.top,), (window.left,)))
        margin = math.ceil(self.feather / 2.0 / self.pitch) + 1 if self.feather > 0.0 else 0
        owners = around(self.owners, self.extent, *(first + numpy.arange(-margin, count + margin) for first, count in ((window.top, window.height), (window.left, window.width))))
        inner = numpy.s_[margin : margin + window.height, margin : margin + window.width]

        def leveled(patches: NDArray[numpy.int32], texels: NDArray[numpy.intp], met: NDArray[numpy.intp], /) -> tuple[Plane, NDArray[numpy.bool]]:
            """What patches show at texels of the window, shifted as where each is met."""
            values, usable = reading.work.read(patches, *(texels + corner))
            near = self._cells.around(patches, *(met + corner)) if reading.shifts else (numpy.zeros(0), numpy.zeros(0))
            for name, part in reading.lanes.items():
                source = name if name in reading.shifts else _RELIEF.get(name, "")
                if source in reading.shifts:
                    values[:, part] = _shifted(values[:, part], channels[name], _taken(reading.shifts[source], *near))
            return values, usable

        laid = owners[inner] >= 0
        if not names:
            return {}, laid
        plane = numpy.concatenate([numpy.broadcast_to(numpy.float32(channel.unformed), (*laid.shape, channel.lanes)) for channel in channels.values()], axis=2)
        texels = numpy.stack(laid.nonzero())
        plane[laid] = leveled(owners[inner][laid], texels, texels)[0]
        if margin:
            texels, met, beyond, share = _mixture(owners, self.feather / self.pitch, inner)
            values, usable = leveled(beyond, texels, met - margin)
            mixes = numpy.concatenate([numpy.full(channel.lanes, channel.transform is not Transform.IDENTITY) for channel in channels.values()])
            plane[*texels] += (share * usable)[:, None] * mixes * (values - plane[*texels])
        planes = {name: plane[..., reading.lanes[name]] for name in names}
        if self._earlier is None or reading.earlier is None:
            return planes, laid
        kept = stretched(self._earlier[1], (self.owners.shape[0], self.owners.shape[1]), numpy.s_[window.top : window.top + window.height])[:, window.left : window.left + window.width, None]
        before = self._earlier[0]._shown(reading.earlier, window, names)[0] if kept.any() else planes
        return {name: numpy.where(kept, before[name], held) for name, held in planes.items()}, laid


# --- [OPERATIONS] -----------------------------------------------------------------------


def around(owners: NDArray[numpy.int32], extent: tuple[int, int], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> NDArray[numpy.int32]:
    """Owners at rows and columns of a target that comes round after `extent`, -1 past what it covers."""
    down, across = rows % extent[0], columns % extent[1]
    found = owners[numpy.ix_(numpy.minimum(down, owners.shape[0] - 1), numpy.minimum(across, owners.shape[1] - 1))]
    return numpy.where((down < owners.shape[0])[:, None] & (across < owners.shape[1]), found, -1)


def seams(owners: NDArray[numpy.int32], extent: tuple[int, int], /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32]]:
    """Finds every meeting of two patches on a target that comes round after `extent` rows and columns.

    Returns:
        Rows, columns and patches of the texels that meet, each `(2, meetings)`, the first texel above or to the left of the second.
    """

    def met(band: "slice[int, int, None]", /) -> NDArray[numpy.intp]:
        here = around(owners, extent, numpy.arange(band.start, band.stop + 1), numpy.arange(extent[1] + 1))
        first, found = here[:-1, :-1], []
        for second, down, across in ((here[1:, :-1], 1, 0), (here[:-1, 1:], 0, 1)):
            rows, columns = ((first != second) & (first >= 0) & (second >= 0)).nonzero()
            below, right = (rows + band.start + down) % extent[0], (columns + across) % extent[1]
            found.append(numpy.stack((rows + band.start, below, columns, right, first[rows, columns], second[rows, columns])))
        return numpy.concatenate(found, axis=1)

    rows, columns, patches = numpy.split(numpy.concatenate(by_rows(met, owners.shape[0], extent[1]), axis=1), 3)
    return rows, columns, patches.astype(numpy.int32)


def _held(sources: tuple[Exemplar, ...], name: str, /) -> bool:
    return all(item.maps.sampled(name) is not None for item in sources)


def _key(rows: NDArray[numpy.int64], columns: NDArray[numpy.int64], grid: tuple[int, int], extent: tuple[int, int], patches: NDArray[numpy.int32], /) -> NDArray[numpy.int64]:
    """Cell of a grid under places of an extent, with a patch, as one number."""
    return ((rows % extent[0] * grid[0] // extent[0] * grid[1] + columns % extent[1] * grid[1] // extent[1]) << 32) + patches


def _taken(shifts: Plane, parts: NDArray[numpy.intp], shares: Plane, /) -> Plane:
    return numpy.einsum("ct,ctl->tl", shares, shifts[parts])


def _mixture(
    owners: NDArray[numpy.int32], feather: float, inner: "tuple[slice[int, int, None], slice[int, int, None]]", /
) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32], Plane]:
    """Texels of the inner part of a window close to a seam, the texel of the window at which each meets the patch beyond it, and that patch with its share."""
    beyond = numpy.full(owners.shape, -1, numpy.int32)
    for first, second in ((numpy.s_[:-1], numpy.s_[1:]), (numpy.s_[:, :-1], numpy.s_[:, 1:])):
        apart = (owners[first] != owners[second]) & (owners[first] >= 0) & (owners[second] >= 0)
        beyond[first][apart], beyond[second][apart] = owners[second][apart], owners[first][apart]
    if not (beyond >= 0).any():
        return numpy.zeros((2, 0), numpy.intp), numpy.zeros((2, 0), numpy.intp), numpy.zeros(0, numpy.int32), numpy.zeros(0, numpy.float32)
    distance, nearest = distance_transform_edt(beyond < 0, return_indices=True)
    near = ((distance < feather / 2.0) & (owners[*nearest] == owners))[inner]
    met, share = nearest[:, *inner][:, near], 0.5 - distance[inner][near] / feather
    return numpy.stack(near.nonzero()), met, beyond[*met], (share * share * (3.0 - 2.0 * share)).astype(numpy.float32)


def _dense(values: Plane, channel: Channel, /) -> Plane:
    """Logarithm of a color, in which light that falls off across a photograph is a shift."""
    return numpy.concatenate((numpy.log(numpy.maximum(values[:, :3], _DARKEST)), values[:, 3:]), axis=1) if channel.color else values


def _shifted(values: Plane, channel: Channel, shift: Plane, /) -> Plane:
    """Adds what leveling found to a tone or a height, or the rise of that height to its slope or normal."""
    match channel.transform:
        case Transform.HEIGHT:
            return values + shift[:, :1]
        case Transform.GRADIENT:
            return values + shift[:, 1:]
        case Transform.DIRECTION_UP:
            tipped = numpy.concatenate((values[:, :2] + values[:, 2:] * shift[:, 1:] * numpy.float32((-1.0, 1.0)), values[:, 2:]), axis=1)
            return tipped / numpy.maximum(numpy.linalg.norm(tipped, axis=1, keepdims=True), 1e-12)
        case _:
            tone = numpy.concatenate((values[:, :3] * numpy.exp(shift[:, :3]), values[:, 3:] + shift[:, 3:]), axis=1) if channel.color else values + shift
            return tone.clip(channel.least, channel.most)


def _reduced(plane: Plane, reduction: int, transform: Transform, /) -> Plane:
    """Mean of each square of texels, or the label in its middle."""
    if reduction == 1 or plane.shape[:2] == (1, 1):
        return plane
    if transform is Transform.IDENTITY:
        return plane[reduction // 2 :: reduction, reduction // 2 :: reduction]
    return plane.reshape(plane.shape[0] // reduction, reduction, plane.shape[1] // reduction, reduction, plane.shape[2]).mean(axis=(1, 3))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PatchPlan"]
