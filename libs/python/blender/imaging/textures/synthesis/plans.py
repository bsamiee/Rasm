"""One choice of patches, read in windows of any property the exemplars hold."""

from collections.abc import Callable, Generator, Mapping, Sequence
from functools import cache, partial
from itertools import accumulate
import math
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import distance_transform_edt, median
from scipy.sparse import coo_array
from scipy.sparse.linalg import splu, SuperLU

from rasm.rasters.files.buffers import by_rows, pack_array, unpack_array
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.progress import portion
from rasm.textures.materials.listing import Channel, Plane, Transform
from rasm.textures.materials.maps import COVERAGE, Window
from rasm.textures.materials.programs import Raster, stepped
from rasm.textures.synthesis.exemplars import all_hold, Exemplar, Placement, Scan, stretched, summed

# --- [VALUES] ---------------------------------------------------------------------------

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
    area: NDArray[numpy.float64]
    row: NDArray[numpy.intp]
    column: NDArray[numpy.intp]

    @classmethod
    def of(cls, owners: NDArray[numpy.int32], extent: tuple[int, int], side: int, /) -> Self:
        """Divides a target into cells of about `side` texels, 3 at least, so the parts around a texel at a seam hold the patch beyond it."""
        grid = max(1, extent[0] // side), max(1, extent[1] // side)

        def parted(band: "slice[int, int, None]", /) -> NDArray[numpy.int64]:
            rows, columns = (owners[band] >= 0).nonzero()
            rows += band.start
            found, first, count = numpy.unique(_key(rows, columns, grid, extent, owners[rows, columns]), return_index=True, return_counts=True)
            return numpy.stack((found, count, rows[first], columns[first]))

        parts, counts, rows, columns = numpy.concatenate(by_rows(parted, owners.shape[0], owners.shape[1]), axis=1)
        keys, first, member = numpy.unique(parts, return_index=True, return_inverse=True)
        return cls(extent, grid, keys, summed(member, counts, len(keys)), rows[first], columns[first])

    def part(self, rows: NDArray[numpy.int64], columns: NDArray[numpy.int64], patches: NDArray[numpy.int32], extent: tuple[int, int] | None = None, /) -> NDArray[numpy.intp]:
        """Part of patches in cells by row and column, or in those under texels of an `extent`, -1 where a patch has none."""
        keys = _key(rows, columns, self.grid, extent or self.grid, patches)
        place = numpy.minimum(numpy.searchsorted(self.keys, keys), len(self.keys) - 1)
        return numpy.where(self.keys[place] == keys, place, -1)

    def beside(self, down: int, across: int, /) -> NDArray[numpy.intp]:
        """Part of the same patch a few cells away from every part, -1 where it has none."""
        row, column = numpy.divmod(self.keys >> 32, self.grid[1])
        return self.part(row + down, column + across, (self.keys & (2**32 - 1)).astype(numpy.int32))

    def around(self, patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> Callable[[Plane], Plane]:
        """Reads the shifts of parts at texels of patches, each from the four parts around it, so shifts run smoothly over the cells a patch reaches."""
        at = numpy.stack([(texels + 0.5) * count / size - 0.5 for texels, count, size in zip((rows, columns), self.grid, self.extent, strict=True)])
        low = numpy.floor(at).astype(numpy.int64)
        (below, right), corners = at - low, ((0, 0), (0, 1), (1, 0), (1, 1))
        parts = numpy.stack([self.part(low[0] + down, low[1] + across, patches) for down, across in corners])
        shares = (parts >= 0) * numpy.stack([(below if down else 1.0 - below) * (right if across else 1.0 - right) for down, across in corners])
        weights = (shares / shares.sum(axis=0)).astype(numpy.float32)
        return lambda shifts: numpy.einsum("ct,ctl->tl", weights, shifts[parts])


class PatchPlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Patches chosen for a target, each texel naming the one it shows. It holds nothing of the exemplars, which are given again wherever it is read.

    - `placements`: Patches by number, some of them covered whole by others
    - `owners`: `(rows, columns)` index into `placements`, -1 where the target is left bare
    - `pitch`: Meters between texels
    - `period`: Meters right and down after which the patches come round again. A target that does not repeat ends before it
    - `reach`: Meters from a seam over which a difference in tone between its patches fades out, 0 to leave it and that in height
    - `feather`: Meters over which two patches mix across their seam
    - `held`: An earlier plan of the same extent, and the texels that show what it showed
    """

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

    def packed(self) -> bytes:
        """The plan as few bytes, some 90 KB for 1,056 by 1,536 texels, for a file to keep. `unpacked` reads them."""
        return msgspec.msgpack.encode(self, enc_hook=pack_array)

    @staticmethod
    def unpacked(data: bytes, /) -> Outcome["PatchPlan"]:
        """Reads a plan that `packed` wrote, a fault for bytes that hold none."""
        return catch(_plans().decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.INVALID, PatchPlan))

    def under(self, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /) -> NDArray[numpy.int32]:
        """Patches at every crossing of some rows and columns of the target as it comes round, -1 past what it covers."""
        (height, width), (tall, wide) = self.extent, self.owners.shape
        down, across = rows % height, columns % width
        found = self.owners[numpy.ix_(numpy.minimum(down, tall - 1), numpy.minimum(across, wide - 1))]
        return numpy.where((down < tall)[:, None] & (across < wide), found, -1)

    def at(self, pitch: float, /, *, shape: tuple[int, int] | None = None, mask: NDArray[numpy.bool] | None = None) -> "PatchPlan":
        """The same choice at another distance between texels, each with the patch under its middle, over `shape` rows and columns where stated and bare where a `mask` stretched over the target leaves it out."""
        tall, wide = self.owners.shape
        rows, columns = shape or (max(1, round(tall * self.pitch / pitch)), max(1, round(wide * self.pitch / pitch)))
        down, across = (((numpy.arange(count) + 0.5) * pitch / self.pitch).astype(numpy.intp) for count in (rows, columns))
        owners = self.under(down, across)
        if mask is not None:
            owners = numpy.where(mask[numpy.ix_(numpy.minimum(down, tall - 1) * mask.shape[0] // tall, numpy.minimum(across, wide - 1) * mask.shape[1] // wide)], owners, -1)
        return msgspec.structs.replace(self, owners=owners, pitch=pitch)

    def raster(self, exemplars: Sequence[Exemplar], /) -> Raster:
        """Returns the target as a surface to read whole, in windows or in steps, bare texels as uncovered ones.

        It holds every property all exemplars hold: those the plan was made from, or others of the same sizes in their places.
        """
        sources, readings = tuple(exemplars), dict[tuple[str, ...], Outcome[_Reading]]()
        listing, (rows, columns) = sources[0].maps.listing, self.owners.shape

        def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            stated = sources[0].maps.values if listing.stored.keys() <= properties.keys() else ()
            names = tuple(name for name in dict.fromkeys((*properties, *stated)) if all_hold(sources, name) or (name in properties and listing.channels[name].derived))
            begun = 0.0
            if names not in readings:
                readings[names], begun = (yield from portion(_Reading.of(self, sources, names), start=0.0, share=0.3)), 0.3
            match readings[names]:
                case Ok(reading):

                    def formed(area: Window, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
                        yield 0.0
                        shown, laid = reading.shown(area)
                        whole: Plane = laid[..., None].astype(numpy.float32)
                        held = {**{name: shown[name] for name in names}, COVERAGE: shown[COVERAGE] * whole if COVERAGE in shown else whole}
                        labels = {name for name in held if listing.channels[name].transform is Transform.IDENTITY}
                        middles = numpy.s_[reduction // 2 :: reduction, reduction // 2 :: reduction]
                        blocks = area.height // reduction, reduction, area.width // reduction, reduction, -1
                        return Ok({name: plane[middles] if reduction == 1 or name in labels else plane.reshape(blocks).mean(axis=(1, 3)) for name, plane in held.items()})

                    return (yield from portion(stepped(formed, window, reduction, rows=2**21 // (window.width * reduction)), start=begun, share=1.0 - begun))
                case Error(faults):
                    return Error(faults)

        return Raster(listing=listing, shape=(rows, columns), texel=self.pitch, repeats=(rows == self.extent[0], columns == self.extent[1]), read=read)


class _Reading(msgspec.Struct, frozen=True, eq=False):
    """A plan ready to show some properties anywhere, its patches leveled.

    Each seam takes out what its patches usually differ by there, and shifts change slowly inside a
    patch. A tone fades back to that of the exemplar over the reach, and a height over the whole
    target alone, as nothing says where its zero lies. Texels that stay keep the shift they had.

    - `scans`: The exemplars at the pitch of the target
    - `lanes`: Place of each property among those a scan holds side by side
    - `shifts`: What leveling adds to a property in every part of a patch, a height with its rise to the right and down
    - `earlier`: The same of the plan whose texels stay, with those texels
    """

    plan: PatchPlan
    scans: tuple[Scan, ...]
    lanes: Mapping[str, "slice[int, int, None]"]
    cells: _Cells
    shifts: Mapping[str, Plane]
    earlier: "tuple[_Reading, NDArray[numpy.bool]] | None"

    @classmethod
    def of(cls, plan: PatchPlan, sources: tuple[Exemplar, ...], names: tuple[str, ...], /) -> Generator[float, None, Outcome[Self]]:
        """Reads the exemplars at the pitch of the target and levels patches until they meet at one tone and one height, yielding the share done."""
        channels = sources[0].maps.listing.channels
        named = tuple(dict.fromkeys((*names, *(_RELIEF[name] for name in names if name in _RELIEF and all_hold(sources, _RELIEF[name])))))
        scans, earlier = Scan.of(sources, plan.pitch, named), None
        if isinstance(scans, Error):
            return scans
        if plan.held is not None:
            before, mask = plan.held
            read = yield from portion(cls.of(before.at(plan.pitch, shape=(plan.owners.shape[0], plan.owners.shape[1])), sources, names), start=0.0, share=0.4)
            if isinstance(read, Error):
                return read
            earlier = read.ok, mask
        lanes = {name: numpy.s_[last - channels[name].lanes : last] for name, last in zip(named, accumulate(channels[name].lanes for name in named), strict=True)}
        cells = _Cells.of(plan.owners, plan.extent, max(3, round(plan.reach / plan.pitch / 8.0), max(plan.extent) // 256))
        reading = cls(plan, scans.ok, lanes, cells, {}, earlier)
        toned = [name for name in named if channels[name].transform in {Transform.HEIGHT, Transform.NONE} and name != COVERAGE and plan.reach > 0.0 and len(cells.keys)]
        return Ok(msgspec.structs.replace(reading, shifts=(yield from portion(reading.leveled(toned), start=0.4, share=0.6)) if toned else {}))

    def leveled(self, names: list[str], /) -> Generator[float, None, dict[str, Plane]]:
        """Finds the shift of every part of a patch in each tone and height.

        A color that steps by more than 0.5 in its logarithm meets another substance there, not light falling off, and shifts nothing.

        Returns:
            Shifts of each part by the name of what they shift.

        Yields:
            Share done.
        """
        yield 0.0
        cells, lanes, channels, reach = self.cells, self.lanes, self.scans[0].channels, self.plan.reach / self.plan.pitch
        rows, columns, patches = seams(self.plan)
        (one, first), (other, second) = (read_patches(self.plan, self.scans, numpy.tile(side, 2), rows.ravel(), columns.ravel(), order=1) for side in patches)
        both, count = first & second, len(cells.keys)
        begins, ends = (cells.part(rows[side], columns[side], patches[side], cells.extent) for side in (0, 1))
        joints, member, meetings = numpy.unique(begins * count + ends, return_inverse=True, return_counts=True)
        within, onward, diagonal = numpy.tile(member, 2)[both], [cells.beside(1, 0), cells.beside(0, 1)], numpy.arange(count)
        tails = numpy.concatenate((joints // count, *(numpy.flatnonzero(part >= 0) for part in onward)))
        heads = numpy.concatenate((joints % count, *(part[part >= 0] for part in onward)))
        weights = numpy.concatenate((meetings, numpy.ones(len(tails) - len(joints))))
        places = numpy.concatenate((tails, heads, tails, heads, diagonal)), numpy.concatenate((heads, tails, tails, heads, diagonal))
        stays, kept = numpy.zeros(0, numpy.intp), dict[str, Plane]()
        if self.earlier is not None:
            before, mask = self.earlier
            stays = numpy.flatnonzero(stretched(mask, (self.plan.owners.shape[0], self.plan.owners.shape[1]))[cells.row, cells.column])
            taken = before.cells.around((cells.keys[stays] & (2**32 - 1)).astype(numpy.int32), cells.row[stays], cells.column[stays])
            kept = {name: taken(shift) for name, shift in before.shifts.items()}

        @cache
        def system(fading: float, /) -> SuperLU:
            screen = cells.area / fading**2
            screen[stays] = 1e6
            matrix = coo_array((numpy.concatenate((-weights, -weights, weights, weights, screen)), places), shape=(count, count)).tocsc()
            return splu(matrix, permc_spec="MMD_AT_PLUS_A", diag_pivot_thresh=0.0, options={"SymmetricMode": True})

        def shifted(name: str, /) -> Plane:
            channel, lane = channels[name], lanes[name]
            apart = _dense(one[both, lane], channel) - _dense(other[both, lane], channel)
            if not apart.any() and name not in kept:
                return numpy.zeros((count, 3 if channel.transform is Transform.HEIGHT else channel.lanes), numpy.float32)
            steps = numpy.nan_to_num(numpy.stack([median(values, within, numpy.arange(len(joints))) for values in apart.T], axis=1)) * meetings[:, None]
            if channel.color:
                steps[(numpy.abs(steps[:, :3]) > 0.5 * meetings[:, None]).any(axis=1)] = 0.0
            aims = numpy.zeros((count, channel.lanes))
            numpy.add.at(aims, joints % count, steps)
            numpy.subtract.at(aims, joints // count, steps)
            aims[stays] = 1e6 * kept[name][:, : channel.lanes] if name in kept else 0.0
            if channel.transform is not Transform.HEIGHT:
                return system(reach).solve(aims).astype(numpy.float32)
            shift = system(max(cells.extent)).solve(aims)

            def rise(down: int, across: int, length: float, /) -> Plane:
                ends = [cells.beside(way * down, way * across) for way in (1, -1)]
                ahead, behind = (numpy.where(part[:, None] >= 0, shift[part], shift) for part in ends)
                return (ahead - behind) / (length * numpy.maximum(1, sum((part >= 0).astype(int) for part in ends)))[:, None]

            sides = rise(0, 1, self.plan.period[0] / cells.grid[1]), rise(1, 0, self.plan.period[1] / cells.grid[0])
            return numpy.concatenate((shift, *sides), axis=1, dtype=numpy.float32)

        found = dict[str, Plane]()
        for name in names:
            yield 0.2 + 0.8 * len(found) / len(names)
            found[name] = shifted(name)
        return found

    def shown(self, window: Window, /) -> tuple[dict[str, Plane], NDArray[numpy.bool]]:
        """Forms every property over a window, with the texels a patch covers. Patches mix over the feather once leveled, and labels keep a sharp seam."""
        plan, channels, shape = self.plan, self.scans[0].channels, (window.height, window.width)
        corner, margin = numpy.asarray(((window.top,), (window.left,))), math.ceil(plan.feather / 2.0 / plan.pitch) + 1 if plan.feather > 0.0 else 0
        owners = plan.under(*(first + numpy.arange(-margin, count + margin) for first, count in zip(corner[:, 0], shape, strict=True)))
        inner = numpy.s_[margin : margin + window.height, margin : margin + window.width]
        laid = owners[inner] >= 0
        if not channels:
            return {}, laid

        def leveled(patches: NDArray[numpy.int32], texels: NDArray[numpy.intp], met: NDArray[numpy.intp], /) -> tuple[Plane, NDArray[numpy.bool]]:
            """What patches show at texels of the window, shifted as where each is met."""
            values, usable = read_patches(plan, self.scans, patches, *(texels + corner))
            if self.shifts:
                taken = self.cells.around(patches, *(met + corner))
                for name, lane in self.lanes.items():
                    if (source := name if name in self.shifts else _RELIEF.get(name, "")) in self.shifts:
                        values[:, lane] = _shifted(values[:, lane], channels[name], taken(self.shifts[source]))
            return values, usable

        plane = numpy.concatenate([numpy.broadcast_to(numpy.asarray(channel.unformed, numpy.float32), (*shape, channel.lanes)) for channel in channels.values()], axis=2)
        texels = numpy.stack(laid.nonzero())
        plane[laid] = leveled(owners[inner][laid], texels, texels)[0]
        if margin:
            texels, met, beyond, share = _mixture(owners, plan.feather / plan.pitch, inner)
            values, usable = leveled(beyond, texels, met - margin)
            mixes = numpy.concatenate([numpy.full(channel.lanes, channel.transform is not Transform.IDENTITY) for channel in channels.values()])
            plane[*texels] += (share * usable)[:, None] * mixes * (values - plane[*texels])
        planes = {name: plane[..., lane] for name, lane in self.lanes.items()}
        if self.earlier is None:
            return planes, laid
        before, mask = self.earlier
        rows = numpy.s_[window.top : window.top + window.height]
        kept = stretched(mask, (plan.owners.shape[0], plan.owners.shape[1]), rows)[:, window.left : window.left + window.width, None]
        held = before.shown(window)[0] if kept.any() else planes
        return {name: numpy.where(kept, held[name], own) for name, own in planes.items()}, laid


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _plans() -> msgspec.msgpack.Decoder[PatchPlan]:
    return msgspec.msgpack.Decoder(PatchPlan, dec_hook=unpack_array)


def read_patches(
    plan: PatchPlan, scans: Sequence[Scan], patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /, *, order: int = 3
) -> tuple[Plane, NDArray[numpy.bool]]:
    """Every property side by side as one patch of a plan holds it at each texel of the target, with whether it may show it."""
    lanes = sum(channel.lanes for channel in scans[0].channels.values())
    values, usable, numbers = numpy.empty((len(rows), lanes), numpy.float32), numpy.empty(len(rows), numpy.bool), numpy.unique(patches).tolist()

    def show(part: "slice[int, int, None]", /) -> None:
        for patch in numbers[part]:
            here, placement = numpy.flatnonzero(patches == patch), plan.placements[patch]
            values[here], usable[here] = scans[placement.source].read(placement, rows[here], columns[here], plan.pitch, plan.period, order=order)

    by_rows(show, len(numbers), values.size // max(1, len(numbers)))
    return values, usable


def seams(plan: PatchPlan, /) -> tuple[NDArray[numpy.intp], NDArray[numpy.intp], NDArray[numpy.int32]]:
    """Rows, columns and patches of all texels where two patches meet, where the target comes round included, each `(2, meetings)` with the texel above or to the left first."""
    height, width = plan.extent

    def met(band: "slice[int, int, None]", /) -> NDArray[numpy.intp]:
        here = plan.under(numpy.arange(band.start, band.stop + 1), numpy.arange(width + 1))
        first, found = here[:-1, :-1], []
        for second, down, across in ((here[1:, :-1], 1, 0), (here[:-1, 1:], 0, 1)):
            rows, columns = ((first != second) & (first >= 0) & (second >= 0)).nonzero()
            below, right = (rows + band.start + down) % height, (columns + across) % width
            found.append(numpy.stack((rows + band.start, below, columns, right, first[rows, columns], second[rows, columns])))
        return numpy.concatenate(found, axis=1)

    rows, columns, patches = numpy.split(numpy.concatenate(by_rows(met, plan.owners.shape[0], width), axis=1), 3)
    return rows, columns, patches.astype(numpy.int32)


def _key(rows: NDArray[numpy.int64], columns: NDArray[numpy.int64], grid: tuple[int, int], extent: tuple[int, int], patches: NDArray[numpy.int32], /) -> NDArray[numpy.int64]:
    """Cell of a grid under places of an extent, with a patch, as one number."""
    cells = rows % extent[0] * grid[0] // extent[0] * grid[1] + columns % extent[1] * grid[1] // extent[1]
    return numpy.asarray((cells << 32) + patches, numpy.int64)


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
    met, share = nearest[:, *inner][:, near].astype(numpy.intp), 0.5 - distance[inner][near] / feather
    return numpy.stack(near.nonzero()), met, beyond[*met], (share * share * (3.0 - 2.0 * share)).astype(numpy.float32)


def _dense(values: Plane, channel: Channel, /) -> Plane:
    """Logarithm of a color, in which light that falls off across a photograph is a shift."""
    return numpy.concatenate((numpy.log(numpy.maximum(values[:, :3], 1e-3)), values[:, 3:]), axis=1) if channel.color else values


def _shifted(values: Plane, channel: Channel, shift: Plane, /) -> Plane:
    """Adds what leveling found to a tone or a height, or the rise of that height to its slope or normal."""
    match channel.transform:
        case Transform.HEIGHT:
            return values + shift[:, :1]
        case Transform.GRADIENT:
            return values + shift[:, 1:]
        case Transform.DIRECTION_UP:
            tipped = numpy.concatenate((values[:, :2] + values[:, 2:] * shift[:, 1:] * numpy.asarray((-1.0, 1.0), numpy.float32), values[:, 2:]), axis=1)
            return tipped / numpy.maximum(numpy.linalg.norm(tipped, axis=1, keepdims=True), 1e-12)
        case _:
            tone = numpy.concatenate((values[:, :3] * numpy.exp(shift[:, :3]), values[:, 3:] + shift[:, 3:]), axis=1) if channel.color else values + shift
            return numpy.clip(tone, channel.least, channel.most)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PatchPlan"]
