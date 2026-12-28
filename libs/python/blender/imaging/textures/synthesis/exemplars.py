"""Photographs and scans a synthesis takes its patches from, where a patch of one lies, and what patches of them show at any texel."""

from collections.abc import Iterable, Mapping, Sequence
from itertools import starmap
import math
from typing import Self

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import gaussian_filter, map_coordinates, zoom

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ
from rasm.rasters.files.buffers import by_rows, reduced
from rasm.records.faults import completed, Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.textures.materials.listing import Channel, Plane, Transform
from rasm.textures.materials.maps import MaterialMaps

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
        return self.jacobian @ ((step + span / 2.0) % span - span / 2.0) + numpy.asarray(self.of)[:, None]

    def carried(self, transform: Transform, values: Plane, /) -> Plane:
        """Values of a property, `(texels, lanes)`, as the patch holds them, raised, turned and moved with it."""

        def axis(angle: Plane, /) -> Plane:
            """Angle on the target of a line at an angle on the exemplar, both from right toward down."""
            right, down = numpy.linalg.solve(self.jacobian, numpy.stack((numpy.cos(angle), numpy.sin(angle))))
            return numpy.arctan2(down, right)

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
                return numpy.hypot(values[:, :1], values[:, 1:]) * numpy.stack((numpy.cos(angle), numpy.sin(angle)), axis=1)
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
    def of(cls, exemplar: Exemplar, pitch: float, names: Iterable[str], /) -> Outcome[Self]:
        """Reads some properties of an exemplar, colors with the light of the photograph evened out."""
        maps, (rows, columns), scale = exemplar.maps, exemplar.maps.extent, min(1.0, exemplar.pitch / pitch)
        channels, shape = {name: maps.listing.channels[name] for name in names}, (max(1, round(rows * scale)), max(1, round(columns * scale)))

        def averaged(plane: Plane, /) -> Outcome[Plane]:
            return Ok(plane) if shape == (rows, columns) or plane.shape[:2] == (1, 1) else reduced(plane, (0.0, 0.0, float(columns), float(rows)), shape[::-1])

        def evened(plane: Plane, usable: Plane, /) -> Plane:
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
            return plane[down, across]

        down, across = nearest(self.usable, share * numpy.asarray(self.usable.shape)[:, None] - 0.5)
        usable = self.usable[down, across] & (wraps | ((share >= 0.0) & (share < 1.0))).all(axis=0)
        return numpy.concatenate([placement.carried(self.channels[name].transform, sampled(name, plane)) for name, plane in self.planes.items()], axis=1, dtype=numpy.float32), usable


class Patchwork(msgspec.Struct, frozen=True, eq=False):
    """Patches laid from scans on a target of one pitch that comes round after `period` meters right and down."""

    scans: tuple[Scan, ...]
    placements: Sequence[Placement]
    pitch: float
    period: tuple[float, float]

    def read(self, patches: NDArray[numpy.int32], rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], /, *, order: int = 3) -> tuple[Plane, NDArray[numpy.bool]]:
        """Every property side by side as one patch holds it at each texel of the target, with whether it may show it."""
        lanes = sum(channel.lanes for channel in self.scans[0].channels.values())
        values, usable, numbers = numpy.empty((len(rows), lanes), numpy.float32), numpy.empty(len(rows), numpy.bool), numpy.unique(patches).tolist()

        def show(part: "slice[int, int, None]", /) -> None:
            for patch in numbers[part]:
                here, placement = numpy.flatnonzero(patches == patch), self.placements[patch]
                values[here], usable[here] = self.scans[placement.source].read(placement, rows[here], columns[here], self.pitch, self.period, order=order)

        by_rows(show, len(numbers), values.size // max(1, len(numbers)))
        return values, usable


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
    return plane[down[rows or slice(None), None], across]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "Placement"]
