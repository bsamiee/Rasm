"""Photographs and scans a synthesis takes its patches from: where a patch of one lies, what it shows, what patches are compared by, and the search of every orientation for what fits a window."""

from collections.abc import Callable, Collection, Iterable, Mapping
from functools import cached_property, lru_cache
from itertools import accumulate, starmap
import math
from typing import Final, Self

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.fft import irfft2, next_fast_len, rfft2
from scipy.ndimage import gaussian_filter, map_coordinates, zoom
from scipy.signal import find_peaks

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.files.buffers import reduced
from rasm.records.faults import completed, Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.textures.materials.listing import Channel, Plane, Transform
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

_SHRUNK: Final = 4
_SEARCHED: Final = 4

# --- [TYPES] ----------------------------------------------------------------------------


class Placement(msgspec.Struct, frozen=True, kw_only=True):
    """One point of an exemplar laid on one point of the target, both in meters to the right and down from the top left.

    `derivative` gives the step right and down on the exemplar for one step right and one step down on
    the target. `datum` is the height in meters the patch is raised by.
    """

    source: int
    of: tuple[float, float]
    at: tuple[float, float]
    derivative: tuple[tuple[float, float], tuple[float, float]] = ((1.0, 0.0), (0.0, 1.0))
    datum: float = 0.0

    @classmethod
    def turned(cls, source: int, /, *, of: tuple[float, float], at: tuple[float, float], turn: float = 0.0, mirrored: bool = False, datum: float = 0.0) -> Self:
        """Lays a patch turned counterclockwise by `turn` radians, first mirrored left to right where asked."""
        quarters, across = turn / (math.pi / 2.0), -1.0 if mirrored else 1.0
        cosine, sine = (float(round(value)) if quarters == round(quarters) else value for value in (math.cos(turn), math.sin(turn)))
        return cls(source=source, of=of, at=at, derivative=((across * cosine, -across * sine), (sine, cosine)), datum=datum)

    @property
    def jacobian(self) -> NDArray[numpy.float64]:
        """Derivative as a matrix over `(right, down)` columns."""
        return numpy.asarray(self.derivative)

    def located(self, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], pitch: float, period: tuple[float, float], /) -> NDArray[numpy.float64]:
        """Meters right and down on the exemplar under texels of the target `pitch` meters apart, by the shortest way round a target repeating after `period` meters right and down."""
        span = numpy.asarray(period)[:, None]
        step = (numpy.stack((columns, rows)) + 0.5) * pitch - numpy.asarray(self.at)[:, None]
        wrapped = (step + span / 2.0) % span - span / 2.0
        return numpy.asarray(self.jacobian @ wrapped + numpy.asarray(self.of)[:, None], numpy.float64)

    def carried(self, transform: Transform, values: Plane, /) -> Plane:
        """Values of a property, `(texels, lanes)`, as the patch holds them, raised, turned and moved with it."""

        def axis(angle: Plane, /) -> Plane:
            """Angle on the target of a line at an angle on the exemplar, both from right toward down."""
            right, down = numpy.linalg.solve(self.jacobian, numpy.stack((numpy.cos(angle), numpy.sin(angle))))
            return numpy.asarray(numpy.arctan2(down, right), numpy.float32)

        match transform:
            case Transform.HEIGHT:
                return values + numpy.float32(self.datum)
            case Transform.POSITION:
                return numpy.asarray(numpy.linalg.solve(self.jacobian, (values - self.of).T).T + self.at, numpy.float32)
            case Transform.NONE | Transform.IDENTITY:
                return values
            case _ if self.derivative == ((1.0, 0.0), (0.0, 1.0)):
                return values
            case Transform.GRADIENT | Transform.DIRECTION_UP | Transform.DIRECTION_DOWN:
                upward = (1.0, -1.0 if transform is Transform.DIRECTION_UP else 1.0)
                turned = numpy.concatenate((values[:, :2] * upward @ self.jacobian * upward, values[:, 2:]), axis=1)
                lengths = (numpy.linalg.norm(vectors, axis=1, keepdims=True) for vectors in (values, turned))
                return turned if transform is Transform.GRADIENT else turned * numpy.divide(*lengths, where=turned.any(axis=1, keepdims=True), out=numpy.zeros((len(values), 1)))
            case Transform.MOMENT:
                angle = 2.0 * axis(numpy.arctan2(values[:, 1], values[:, 0]) / 2.0)
                direction = numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=1, dtype=numpy.float32)
                direction *= numpy.hypot(values[:, :1], values[:, 1:])
                return direction
            case Transform.AXIS:
                angle = -axis(-values[:, 1])
                return numpy.stack((values[:, 0], angle - numpy.pi * numpy.rint(angle / numpy.pi)), axis=1)


class Exemplar(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A photograph, scan or bake of known size to take patches from.

    - `width`: Meters across, left out where the maps state their pitch
    - `usable`: Texels a patch may hold, all of them where left out
    - `turns`: Angles in radians a patch may be turned by, counterclockwise. Left out, patches stay upright unless a guide paints a direction
    - `mirrored`: Whether a patch may also be mirrored
    - `periodic`: Rows and columns on which the maps already repeat
    - `amount`: What a guide's amount asks for more or less of, `(rows, columns)` in any unit. Left out, the detail each place holds
    - `weight`: How readily patches come from here beside the other exemplars
    - `evened`: Distance in meters past which a change in brightness is the light in the photograph and is taken out
    """

    maps: MaterialMaps
    width: Positive | None = None
    usable: NDArray[numpy.bool] | None = None
    turns: tuple[Finite, ...] | None = None
    mirrored: bool = False
    periodic: tuple[bool, bool] = (False, False)
    amount: Plane | None = None
    weight: NonNegative = 1.0
    evened: Positive | None = None

    @property
    def pitch(self) -> float:
        """Meters between texels, 0 where neither a width nor the maps state them."""
        return (self.maps.pitch or 0.0) if self.width is None else self.width / self.maps.extent[1]


class Scan(msgspec.Struct, frozen=True, eq=False):
    """An exemplar as a target of one pitch reads it, its texels averaged where they are finer.

    - `planes`: Property by name, one texel for one that is the same everywhere and labels at their own density
    - `usable`: Texels a patch may hold, as every texel under them may
    - `size`: Meters down and across
    """

    channels: Mapping[str, Channel]
    planes: Mapping[str, Plane]
    usable: NDArray[numpy.bool]
    size: tuple[float, float]
    periodic: tuple[bool, bool]

    @classmethod
    def of(cls, exemplars: Iterable[Exemplar], pitch: float, names: Collection[str], /) -> Outcome[tuple[Self, ...]]:
        """Reads some properties of every exemplar."""
        return completed(cls._read(exemplar, pitch, names) for exemplar in exemplars)

    @classmethod
    def _read(cls, exemplar: Exemplar, pitch: float, names: Collection[str], /) -> Outcome[Self]:
        """Reads one, colors with the light of the photograph evened out."""
        maps, (rows, columns), scale = exemplar.maps, exemplar.maps.extent, min(1.0, exemplar.pitch / pitch)
        channels, shape = {name: maps.listing.channels[name] for name in names}, (max(1, round(rows * scale)), max(1, round(columns * scale)))

        def averaged(plane: Plane, /) -> Outcome[Plane]:
            return Ok(plane) if shape == (rows, columns) or plane.shape[:2] == (1, 1) else reduced(plane, (0.0, 0.0, float(columns), float(rows)), shape[::-1])

        def evened(plane: Plane, usable: NDArray[numpy.bool], /) -> Plane:
            step = max(1, min(shape) // 256)
            brightness, held = plane[::step, ::step, :3] @ BT709_RGB_TO_XYZ[1], usable[::step, ::step, 0].astype(numpy.float64)
            spread = (exemplar.evened or 0.0) * shape[1] / (step * columns * exemplar.pitch)
            around = gaussian_filter(brightness * held, spread) / numpy.maximum(gaussian_filter(held, spread), 1e-6)
            gain = zoom(numpy.average(brightness, weights=held) / numpy.maximum(around, 1e-6), numpy.divide(shape, around.shape), order=1, mode="nearest", grid_mode=True)
            return numpy.concatenate((plane[..., :3] * gain[..., None], plane[..., 3:]), axis=2, dtype=numpy.float32)

        def scanned(planes: tuple[Plane, ...], /) -> Self:
            usable = numpy.broadcast_to(planes[0] > 1.0 - 1e-4, (*shape, 1))
            lit = {name for name, channel in channels.items() if channel.color and exemplar.evened is not None}
            held = {name: evened(plane, usable) if name in lit and plane.shape[:2] == shape else plane for name, plane in zip(channels, planes[1:], strict=True)}
            return cls(channels, held, usable[..., 0], (rows * exemplar.pitch, columns * exemplar.pitch), exemplar.periodic)

        usable = numpy.ones((1, 1, 1), numpy.float32) if exemplar.usable is None else exemplar.usable[..., None].astype(numpy.float32)
        planes = (Ok(maps[name]) if channel.transform is Transform.IDENTITY else averaged(maps[name]) for name, channel in channels.items())
        return completed((averaged(usable), *planes)).map(scanned)

    def whole(self, name: str, /) -> Plane:
        """A property over every texel of the scan, labels by the one in its middle."""
        return stretched(self.planes[name], (self.usable.shape[0], self.usable.shape[1]))

    def read(self, placement: Placement, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], pitch: float, period: tuple[float, float], /, *, order: int) -> tuple[Plane, NDArray[numpy.bool]]:
        """Every property side by side as a patch holds it at texels of the target, through a spline of `order` between texels, with which of them it may show."""
        wraps = numpy.asarray(self.periodic)[:, None]
        middle = numpy.asarray([math.floor(placement.at[1] / pitch)]), numpy.asarray([math.floor(placement.at[0] / pitch)])
        share, fixed = (placement.located(*texels, pitch, period)[::-1] / numpy.asarray(self.size)[:, None] for texels in ((rows, columns), middle))
        square = not (placement.jacobian % 1.0).any()

        def nearest(plane: "Plane | NDArray[numpy.bool]", at: NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
            size = numpy.asarray(plane.shape[:2])[:, None]
            texels = numpy.rint(at).astype(numpy.intp)
            return numpy.where(wraps, texels % size, texels.clip(0, size - 1))

        def sampled(name: str, plane: Plane, /) -> Plane:
            size = numpy.asarray(plane.shape[:2])
            at, first = (held * size[:, None] - 0.5 for held in (share, fixed))
            if square and numpy.allclose(self.size, size * pitch, rtol=1e-6):
                at = at + numpy.rint(first) - first
            elif plane.shape[:2] != (1, 1) and self.channels[name].transform not in {Transform.IDENTITY, Transform.AXIS}:
                return _splined(plane, numpy.where(wraps, at % size[:, None], at) if order == 1 else at, self.periodic, order)
            down, across = nearest(plane, at)
            return plane[down, across, ...]

        down, across = nearest(self.usable, share * numpy.asarray(self.usable.shape)[:, None] - 0.5)
        usable = self.usable[down, across] & (wraps | ((share >= 0.0) & (share < 1.0))).all(axis=0)
        return numpy.concatenate([placement.carried(self.channels[name].transform, sampled(name, plane)) for name, plane in self.planes.items()], axis=1, dtype=numpy.float32), usable


class Features(msgspec.Struct, frozen=True, eq=False):
    """Axes patches are compared along, in deviations over all exemplars.

    Height comes first where `relief` holds, compared up to a shift. The others are the directions in
    which color and the remaining properties vary most, color counting twice as much as those together.
    """

    channels: tuple[Channel, ...]
    relief: bool
    mean: Plane
    basis: Plane

    @staticmethod
    def names(sources: tuple[Exemplar, ...], weights: Mapping[str, float], /) -> tuple[str, ...]:
        """Properties to compare by: tones that vary and all exemplars hold, after the height or else the way a surface faces."""
        channels = sources[0].maps.listing.channels
        held = (name for name in sources[0].maps.values if weights.get(name, 1.0) > 0.0 and all_hold(sources, name))
        varying = [name for name in held if any(item.maps[name].shape[:2] != (1, 1) for item in sources)]
        relief = (name for case in (Transform.HEIGHT, Transform.DIRECTION_UP, Transform.GRADIENT) for name in varying if channels[name].transform is case)
        return *(name for name in (next(relief, None),) if name is not None), *(name for name in varying if channels[name].transform is Transform.NONE)

    @classmethod
    def of(cls, scans: tuple[Scan, ...], weights: Mapping[str, float], /) -> Self:
        """Measures what the scans hold, each property by its weight."""
        channels = tuple(scans[0].channels.values())
        relief, colors = channels[0].transform is Transform.HEIGHT, sum(channel.color for channel in channels)
        parts = [numpy.concatenate([compared(channel, scan.whole(channel.exchange)[scan.usable]) for scan in scans]) for channel in channels]
        shares = [1.0 / math.sqrt(colors) if channel.color else 0.7 if relief and not index else 0.5 / math.sqrt(len(channels) - colors - relief) for index, channel in enumerate(channels)]
        rows, spreads = numpy.concatenate(parts, axis=1), [float(numpy.linalg.norm(part.std(axis=0, dtype=numpy.float64))) for part in parts]
        scales = numpy.concatenate([
            numpy.full(part.shape[1], weights.get(channel.exchange, 1.0) * share / spread if spread > 1e-6 else 0.0)
            for channel, part, share, spread in zip(channels, parts, shares, spreads, strict=True)
        ])
        mean = rows.mean(axis=0, dtype=numpy.float64)
        _, strength, axes = numpy.linalg.svd((rows[:: max(1, len(rows) // 2**15), relief:] - mean[relief:]) * scales[relief:], full_matrices=False)
        kept = min(6, 1 + int((numpy.cumsum(strength**2) < 0.995 * (strength**2).sum()).sum()))
        basis = numpy.zeros((len(scales), relief + kept))
        basis[:relief, :relief], basis[relief:, relief:] = scales[:relief], scales[relief:, None] * axes[:kept].T
        return cls(channels, relief, mean.astype(numpy.float32), basis.astype(numpy.float32))

    def along(self, properties: Plane, /) -> Plane:
        """Properties side by side as a scan holds them, along the compared axes."""
        parts = numpy.split(properties, numpy.cumsum([channel.lanes for channel in self.channels])[:-1], axis=-1)
        told = numpy.concatenate(list(starmap(compared, zip(self.channels, parts, strict=True))), axis=-1, dtype=numpy.float32)
        return numpy.asarray((told - self.mean) @ self.basis, numpy.float32)

    def apart(self, one: Plane, other: Plane, both: NDArray[numpy.bool], /) -> Plane:
        """Distance of two patches at texels both cover, heights up to one shift, and more than any mismatch at the others."""
        shift = numpy.median((one - other)[both, : self.relief], axis=0) if both.any() else 0.0
        return distance(one - numpy.pad(numpy.atleast_1d(shift), (0, one.shape[1] - numpy.size(shift))), other, both)


class Candidates(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Every exemplar in every orientation a patch may take, each over a raster of `shape` texels with a blank rim.

    A texel of any raster is one number, so its neighbors are 1 and one row away, and -1 is blank.

    - `ways`: How each lies on its raster, middle on middle, the `searched` ones first
    - `extents`: Rows and columns each takes of its raster, and `sizes` those of each exemplar
    - `texels`: Texel of the exemplars, counted through all of them, under each texel of all rasters
    - `values`, `guided`: Features of each texel of the exemplars, and what a guide of some `strength` reads of it, the last one blank
    - `moments`: What each way does to a moment in the first two guided lanes, where a guide paints a direction
    """

    ways: tuple[Placement, ...]
    searched: int
    extents: tuple[tuple[int, int], ...]
    sizes: tuple[tuple[int, int], ...]
    shape: tuple[int, int]
    texels: NDArray[numpy.int32]
    values: Plane
    guided: Plane
    moments: Plane | None
    relief: bool
    strength: float
    pitch: float

    @classmethod
    def of(
        cls, sources: tuple[Exemplar, ...], scans: tuple[Scan, ...], values: list[Plane], guided: list[Plane], laid: list[Placement], pitch: float, /, *, turned: bool, relief: bool, strength: float
    ) -> Self:
        """Turns each scan every way its exemplar allows, all around where a guide paints a direction, and as each patch `laid` before lies."""
        starts, circle = tuple(accumulate((scan.usable.size for scan in scans), initial=0)), tuple(math.tau * step / 24 for step in range(24)) if turned else (0.0,)
        ways = [
            Placement.turned(index, of=(0.0, 0.0), at=(0.0, 0.0), turn=turn, mirrored=mirrored)
            for index, item in enumerate(sources)
            for mirrored in ((False, True) if item.mirrored else (False,))
            for turn in (circle if item.turns is None else item.turns)
        ]
        every = {(way.source, way.derivative): way for way in (*ways, *laid)}

        def lying(way: Placement, /) -> tuple[Placement, NDArray[numpy.int32]]:
            scan = scans[way.source]
            size, shape = numpy.asarray(scan.size)[:, None], numpy.asarray(scan.usable.shape)[:, None]
            columns, rows = numpy.ceil(abs(numpy.linalg.inv(way.jacobian)) @ scan.size[::-1] / pitch - 0.01).astype(int).tolist()
            middle = msgspec.structs.replace(way, of=(scan.size[1] / 2.0, scan.size[0] / 2.0), at=(columns * pitch / 2.0, rows * pitch / 2.0))
            under = middle.located(*numpy.indices((rows, columns)).reshape(2, -1), pitch, (4.0 * columns * pitch, 4.0 * rows * pitch))[::-1]
            texel = numpy.floor(under / size * shape).astype(numpy.intp)
            texel = numpy.where(numpy.asarray(scan.periodic)[:, None], texel % shape, texel)
            down, across = texel.clip(0, shape - 1)
            held = ((texel >= 0) & (texel < shape)).all(axis=0) & scan.usable[down, across]
            return middle, numpy.where(held, starts[way.source] + down * shape[1] + across, starts[-1]).reshape(rows, columns).astype(numpy.int32)

        middles, rasters = zip(*map(lying, every.values()), strict=True)
        rows, columns = (next_fast_len(1 + max(raster.shape[axis] for raster in rasters), real=True) for axis in (0, 1))
        texels = numpy.stack([numpy.pad(raster, ((0, rows - raster.shape[0]), (0, columns - raster.shape[1])), constant_values=starts[-1]) for raster in rasters]).ravel()
        flat, shown = (
            numpy.concatenate([*(plane.reshape(math.prod(plane.shape[:2]), plane.shape[2]) for plane in planes), numpy.zeros((1, planes[0].shape[2]))], dtype=numpy.float32)
            for planes in (values, guided)
        )
        moments = numpy.stack([way.carried(Transform.MOMENT, numpy.eye(2)) for way in middles]).astype(numpy.float32) if turned else None
        return cls(middles, len(ways), tuple(raster.shape for raster in rasters), tuple(scan.usable.shape for scan in scans), (rows, columns), texels, flat, shown, moments, relief, strength, pitch)

    def look(self, index: NDArray[numpy.intp], /) -> tuple[Plane, NDArray[numpy.bool]]:
        """Features of oriented texels, and which of them a patch may show."""
        texel = self.texels[index]
        return self.values[texel], texel < len(self.values) - 1

    def guides(self, index: NDArray[numpy.intp], /) -> Plane:
        """What a guide reads of oriented texels, a direction turned with them."""
        lanes = self.guided[self.texels[index]]
        if self.moments is not None:
            lanes[..., :2] = (lanes[..., None, :2] @ self.moments[index // math.prod(self.shape)])[..., 0, :]
        return lanes

    def window(self, number: int, row: int, column: int, shape: tuple[int, int], /) -> NDArray[numpy.intp]:
        """Oriented texels of a window whose top left one lies at a row and column."""
        rows, columns = (numpy.arange(size, dtype=numpy.intp) for size in shape)
        return (number * self.shape[0] + row + rows[:, None]) * self.shape[1] + column + columns

    def placed(self, number: int, row: int, column: int, shape: tuple[int, int], origin: tuple[int, int], datum: float, /) -> Placement:
        """Lays the middle of a window of a raster on that of a window of the target."""
        way, half = self.ways[number], numpy.asarray(shape[::-1]) / 2.0
        right, down = (numpy.asarray(way.of) + way.jacobian @ ((numpy.asarray((column, row)) + half) * self.pitch - numpy.asarray(way.at))).tolist()
        across, below = ((numpy.asarray(origin[::-1]) + half) * self.pitch).tolist()
        return msgspec.structs.replace(way, of=(right, down), at=(across, below), datum=datum)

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

        def searched(numbers: Iterable[int], times: int, /) -> dict[int, Plane]:
            shares, paints, bare = (_shrunk(plane, times) for plane in (shared, painted, needed))
            held, asked = _shrunk(known * shared, times) / numpy.maximum(shares, 1e-6), _shrunk(wanted * painted, times) / numpy.maximum(paints, 1e-6)
            share, pull = shares / max(float(shares.sum()), 1e-6), self.strength * paints / shares.size
            size, first = (self.shape[0] // times, self.shape[1] // times), held.shape[2]
            layers = numpy.concatenate((-2.0 * share * held, share, 100.0 * bare / bare.size, -2.0 * pull * asked, pull), axis=2, dtype=numpy.float32)
            seen = numpy.conj(rfft2(numpy.moveaxis(layers, -1, 0), s=size, workers=-1))
            own, level = float((share * numpy.square(held)).sum() + (pull * numpy.square(asked)).sum()), float((share[..., 0] * held[..., 0]).sum())

            def cost(number: int, /) -> Plane:
                spectrum = self.spectra(number, times)
                apart, height = irfft2(numpy.stack(((seen * spectrum).sum(axis=0), seen[first] * spectrum[0])), s=size, workers=-1)
                rows, columns = (extent // times - edge + 1 for extent, edge in zip(self.extents[number], shares.shape[:2], strict=True))
                return numpy.asarray(numpy.maximum(0.0, apart + own - self.relief * numpy.square(height - level))[:rows, :columns], numpy.float32)

            return {number: cost(number) for number in numbers if all(extent // times >= edge for extent, edge in zip(self.extents[number], shares.shape[:2], strict=True))}

        everyone = range(self.searched)
        if self.searched <= 2 * _SEARCHED or min(*shared.shape[:2], min(self.shape) // 8) < 4 * _SHRUNK:
            return searched(everyone, 1)
        rough = searched(everyone, _SHRUNK)
        return searched(sorted(rough, key=lambda number: float(rough[number].min()))[:_SEARCHED], 1)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _splined(plane: Plane, at: NDArray[numpy.float64], periodic: tuple[bool, bool], order: int, /) -> Plane:
    """Values between texels, never past those around them. Above the first order the texels near them alone are filtered."""
    if order == 1:
        return numpy.stack([map_coordinates(plane[..., lane], at, numpy.float32, order=1, mode="nearest") for lane in range(plane.shape[2])], axis=1)
    low, high = numpy.floor(at.min(axis=1)).astype(numpy.intp) - 8, numpy.ceil(at.max(axis=1)).astype(numpy.intp) + 9
    spans = starmap(numpy.arange, zip(low, high, strict=True))
    near = plane[numpy.ix_(*(span % size if wraps else span.clip(0, size - 1) for span, size, wraps in zip(spans, plane.shape, periodic, strict=False)))]
    values = numpy.stack([map_coordinates(near[..., lane], at - low[:, None], numpy.float32, order=order, mode="mirror") for lane in range(plane.shape[2])], axis=1)
    return values.clip(near.min(axis=(0, 1)), near.max(axis=(0, 1)))


def stretched[V: (numpy.bool, numpy.float32, numpy.int32)](plane: NDArray[V], shape: tuple[int, int], rows: "slice[int, int, None] | None" = None, /) -> NDArray[V]:
    """Lays a plane of any resolution over a raster of `shape`, or over some of its rows, each texel with what lies under its middle."""
    down, across = (((numpy.arange(count) + 0.5) * size / count).astype(numpy.intp) for count, size in zip(shape, plane.shape[:2], strict=True))
    return plane[down[rows or slice(None), None], across, ...]


def all_hold(sources: tuple[Exemplar, ...], name: str, /) -> bool:
    """Whether every exemplar states a property."""
    return all(item.maps.sampled(name) is not None for item in sources)


def distance(one: Plane, other: Plane, both: NDArray[numpy.bool] | None = None, /) -> Plane:
    """Distance of features, and more than any mismatch where not `both` are there."""
    apart = numpy.linalg.norm(one - other, axis=-1)
    return apart if both is None else numpy.where(both, apart, 4.0)


def summed(places: NDArray[numpy.intp], shares: NDArray[numpy.bool | numpy.intp | numpy.float32 | numpy.float64], count: int, /) -> NDArray[numpy.float64]:
    """Adds up shares by the place each one goes to."""
    return numpy.bincount(places, shares, count).astype(numpy.float64, copy=False)


def spacing(values: Plane, usable: NDArray[numpy.bool], /) -> tuple[tuple[float, float], tuple[float | None, float | None]]:
    """Reads an exemplar against itself shifted along its rows and its columns.

    Returns:
        Texels down and across over which it stays alike, and those after which it repeats, absent for an axis without a repeat.
    """
    size = tuple(next_fast_len(2 * extent, real=True) for extent in usable.shape)
    centered = numpy.where(usable[..., None], values - values[usable].mean(axis=0), 0.0)
    spectra, shown = rfft2(numpy.moveaxis(centered, -1, 0), s=size, workers=-1), rfft2(usable.astype(numpy.float64), s=size)
    alike = irfft2(numpy.square(numpy.abs(spectra)).sum(axis=0), s=size) / numpy.maximum(irfft2(numpy.square(numpy.abs(shown)), s=size), 1.0)

    def read(line: Plane, /) -> tuple[float, float | None]:
        half = line[: max(4, 2 * len(line) // 3)] / max(float(line[0]), 1e-12)
        near, (peaks, _) = float(next(iter(numpy.flatnonzero(half < 1.0 / math.e)), len(half) // 4)), find_peaks(half, height=0.3, prominence=0.25)
        if not len(peaks):
            return near, None
        first = float(peaks[half[peaks] >= 0.85 * half[peaks].max()][0])
        for turn in range(2, int(len(half) / first)):
            beside = numpy.arange(round(turn * first) - 2, min(len(half), round(turn * first) + 3))
            first = float(beside[half[beside].argmax()]) / turn if half[beside].max() > 0.3 else first
        return near, first

    (tall, rising), (wide, running) = read(alike[: usable.shape[0], 0]), read(alike[0, : usable.shape[1]])
    return (tall, wide), (rising, running)


def compared(channel: Channel, values: Plane, /) -> Plane:
    """A property as patches are compared by it, colors in Oklab, normals by how upright they are and slopes by how steep."""
    if channel.color:
        return numpy.concatenate((xyz_to_oklab(values[..., :3] @ BT709_RGB_TO_XYZ.T), values[..., 3:]), axis=-1, dtype=numpy.float32)
    return values[..., 2:] if channel.transform is Transform.DIRECTION_UP else numpy.linalg.norm(values, axis=-1, keepdims=True) if channel.transform is Transform.GRADIENT else values


def _shrunk(plane: Plane | NDArray[numpy.bool], times: int, /) -> Plane:
    rows, columns, lanes = plane.shape[0] // times, plane.shape[1] // times, plane.shape[2]
    return numpy.asarray(plane, numpy.float32) if times == 1 else plane[: rows * times, : columns * times].reshape(rows, times, columns, times, lanes).mean(axis=(1, 3), dtype=numpy.float32)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "Placement"]
