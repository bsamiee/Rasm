"""Photographs and scans a synthesis takes its patches from, where a patch of one lies, and the features patches are compared by."""

from collections.abc import Mapping
from itertools import starmap
import math
from typing import Self

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.linalg import block_diag
from scipy.ndimage import gaussian_filter, map_coordinates, zoom

from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, xyz_to_oklab
from rasm.rasters.files.buffers import by_rows, reduced
from rasm.records.faults import completed, Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.textures.materials.listing import Plane, Transform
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
        rows = _turn(turn, mirrored=mirrored).tolist()
        return cls(source=source, of=of, at=at, derivative=((rows[0][0], rows[0][1]), (rows[1][0], rows[1][1])), datum=datum)

    @property
    def jacobian(self) -> NDArray[numpy.float64]:
        """Derivative as a matrix over `(right, down)` columns."""
        return numpy.asarray(self.derivative)

    @property
    def square(self) -> bool:
        """Whether every texel lands on one texel of an exemplar of the same pitch."""
        steps = abs(self.jacobian)
        return bool((numpy.isin(steps, (0.0, 1.0))).all() and (steps.sum(axis=0) == 1.0).all())

    def located(self, rows: NDArray[numpy.intp], columns: NDArray[numpy.intp], pitch: float, period: tuple[float, float], /) -> NDArray[numpy.float64]:
        """Rows and columns of the exemplar under texels of the target, both `pitch` meters apart, by the shortest way round a target repeating after `period` meters right and down."""
        span = numpy.asarray(period)[:, None]
        step = (numpy.stack((columns, rows)) + 0.5) * pitch - numpy.asarray(self.at)[:, None]
        under = (self.jacobian @ ((step + span / 2.0) % span - span / 2.0) + numpy.asarray(self.of)[:, None]) / pitch - 0.5
        return (numpy.rint(under) if self.square else under)[::-1]

    def carried(self, transform: Transform, values: Plane, /) -> Plane:
        """Values of a property as the patch holds them, raised, turned and moved with it."""
        jacobian = self.jacobian.astype(numpy.float32)
        match transform:
            case Transform.HEIGHT:
                return values + numpy.float32(self.datum)
            case Transform.POSITION:
                return numpy.asarray((values - self.of) @ numpy.linalg.inv(self.jacobian).T + self.at, numpy.float32)
            case Transform.NONE | Transform.IDENTITY:
                return values
            case _ if self.derivative == ((1.0, 0.0), (0.0, 1.0)):
                return values
            case Transform.GRADIENT:
                return numpy.concatenate((values[..., :2] @ jacobian, values[..., 2:]), axis=-1, dtype=numpy.float32)
            case Transform.DIRECTION_UP | Transform.DIRECTION_DOWN:
                upward = numpy.asarray((1.0, -1.0 if transform is Transform.DIRECTION_UP else 1.0), numpy.float32)
                turned = ((values[..., :2] * upward) @ jacobian) * upward
                length = numpy.linalg.norm(values, axis=-1, keepdims=True) / numpy.maximum(numpy.sqrt(numpy.square(turned).sum(axis=-1, keepdims=True) + numpy.square(values[..., 2:])), 1e-12)
                return numpy.concatenate((turned, values[..., 2:]), axis=-1, dtype=numpy.float32) * length
            case Transform.MOMENT:
                angle = numpy.arctan2(values[..., 1], values[..., 0]) / 2.0
                right, down = self._axis(numpy.cos(angle), numpy.sin(angle))
                length = numpy.hypot(values[..., 0], values[..., 1]) / (right**2 + down**2)
                return numpy.stack((length * (right**2 - down**2), length * 2.0 * right * down), axis=-1, dtype=numpy.float32)
            case Transform.AXIS:
                right, down = self._axis(numpy.cos(values[..., 1]), -numpy.sin(values[..., 1]))
                angle = numpy.arctan2(-down, right)
                return numpy.stack((values[..., 0], angle - numpy.pi * numpy.rint(angle / numpy.pi)), axis=-1, dtype=numpy.float32)

    def _axis(self, right: Plane, down: Plane, /) -> Plane:
        return numpy.moveaxis(numpy.stack((right, down), axis=-1) @ numpy.linalg.inv(self.jacobian).T, -1, 0)


class Grid(msgspec.Struct, frozen=True, eq=False):
    """Values of an exemplar at one pitch, the texels a patch may take, and the axes, rows then columns, on which it repeats."""

    values: Plane
    usable: NDArray[numpy.bool]
    periodic: tuple[bool, bool]

    def under(self, located: NDArray[numpy.float64], /, *, order: int = 1) -> tuple[Plane, NDArray[numpy.bool]]:
        """Values at fractional rows and columns through a spline of `order`, with which of them are usable."""
        shape = numpy.asarray(self.usable.shape)[:, None]
        nearest = numpy.rint(located).astype(numpy.intp)
        wrapped = numpy.where(numpy.asarray(self.periodic)[:, None], nearest % shape, nearest)
        inside = ((wrapped >= 0) & (wrapped < shape)).all(axis=0)
        rows, columns = numpy.clip(wrapped, 0, shape - 1)
        held = inside & self.usable[rows, columns]
        return (self.values[rows, columns] if order == 0 or (nearest == located).all() else self._between(located, order)), held

    def _between(self, located: NDArray[numpy.float64], order: int, /) -> Plane:
        low, high = numpy.floor(located.min(axis=1)).astype(numpy.intp) - 8, numpy.ceil(located.max(axis=1)).astype(numpy.intp) + 9
        spans = starmap(numpy.arange, zip(low, high, strict=True))
        near = numpy.ix_(*(span % size if wraps else numpy.clip(span, 0, size - 1) for span, size, wraps in zip(spans, self.usable.shape, self.periodic, strict=True)))
        found = numpy.empty((located.shape[1], self.values.shape[2]), numpy.float32)
        for lane in range(found.shape[1]):
            map_coordinates(self.values[*near, lane], located - low[:, None], order=order, output=found[:, lane], mode="mirror")
        return found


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

    def grid(self, values: Plane, pitch: float, /, *, labels: bool = False) -> Outcome[Grid]:
        """Values over the whole exemplar resampled to a pitch, usable where every texel under one is. Labels take the one most texels there bear."""
        held = numpy.ones((*self.maps.extent, 1), numpy.float32) if self.usable is None else self.usable[..., None].astype(numpy.float32)
        resampled = completed((_commonest(values, self.pitch / pitch) if labels else _resampled(values, self.pitch / pitch), _resampled(held, self.pitch / pitch)))
        return resampled.map(lambda planes: Grid(planes[0], planes[1][..., 0] > 1.0 - 1e-4, self.periodic))

    def plane(self, name: str, /) -> Plane:
        """A property over the whole exemplar, colors with the light of the photograph evened out."""
        rows, columns = self.maps.extent
        channel = self.maps.listing.channels[name]
        values = numpy.broadcast_to(self.maps[name], (rows, columns, channel.lanes))
        if self.evened is None or not channel.color:
            return values
        step = max(1, min(rows, columns) // 256)
        brightness = values[::step, ::step, :3] @ BT709_RGB_TO_XYZ[1]
        held = numpy.ones(brightness.shape) if self.usable is None else self.usable[::step, ::step].astype(numpy.float64)
        spread = self.evened / (step * self.pitch)
        around = gaussian_filter(brightness * held, spread) / numpy.maximum(gaussian_filter(held, spread), 1e-6)
        gain = numpy.asarray(
            zoom(numpy.average(brightness, weights=held) / numpy.maximum(around, 1e-6), (rows / around.shape[0], columns / around.shape[1]), order=1, mode="nearest", grid_mode=True), numpy.float32
        )
        return numpy.concatenate((values[..., :3] * gain[..., None], values[..., 3:]), axis=2, dtype=numpy.float32)


class Features(msgspec.Struct, frozen=True, eq=False):
    """Axes two patches are compared along, in deviations over all exemplars.

    Height comes first where `relief` holds, compared up to a shift. The others are the directions in
    which color and the remaining properties vary most, color counting twice as much as those together.
    """

    names: tuple[str, ...]
    relief: bool
    mean: Plane
    basis: Plane

    @classmethod
    def of(cls, exemplars: tuple[Exemplar, ...], pitch: float, weights: Mapping[str, float], /) -> Outcome[Self]:
        """Measures the varying properties every exemplar holds at a pitch, each by its weight."""
        listing = exemplars[0].maps.listing
        held = tuple(name for name in listing.channels if weights.get(name, 1.0) > 0.0 and all(item.maps.sampled(name) is not None for item in exemplars))
        parents = {name for name, (parent, _) in listing.subchannels.items() if parent in held}
        varying = {name for item in exemplars for name in item.maps.varying} - parents
        told = {name: listing.channels[name].transform for name in held if name in varying}
        relief = next((name for name, case in told.items() if case is Transform.HEIGHT), None)
        plain = tuple(name for name, case in told.items() if case is Transform.NONE or (case is Transform.DIRECTION_UP and relief is None))
        names = plain if relief is None else (relief, *plain)
        blank = cls(names, relief is not None, numpy.zeros(0, numpy.float32), numpy.zeros((0, 0), numpy.float32))
        lanes = [(name, lane, listing.channels[name].color and lane < 3) for name in names for lane in range(listing.channels[name].lanes if told[name] is not Transform.DIRECTION_UP else 1)]
        tinted = sum(color for _, _, color in lanes) // 3
        others = len(lanes) - 3 * tinted - blank.relief

        def measured(grids: tuple[Grid, ...], /) -> Self:
            rows = numpy.concatenate([grid.values[grid.usable] for grid in grids])
            mean, spread = rows.mean(axis=0, dtype=numpy.float64), rows.std(axis=0, dtype=numpy.float64)
            hues = {name: math.hypot(*(spread[index] for index, (owner, _, color) in enumerate(lanes) if color and owner == name)) for name in names}

            def scaled(index: int, name: str, /, *, color: bool) -> float:
                share, wide = (1.0 / math.sqrt(tinted), hues[name]) if color else (0.7 if name == relief else 0.5 / math.sqrt(others), float(spread[index]))
                return weights.get(name, 1.0) * share / wide if wide > 1e-6 else 0.0

            scale = numpy.asarray([scaled(index, name, color=color) for index, (name, _, color) in enumerate(lanes)])
            free = numpy.s_[int(blank.relief) :]
            _, strength, axes = numpy.linalg.svd((rows[:: max(1, len(rows) // 2**15), free] - mean[free]) * scale[free], full_matrices=False)
            kept = min(6, 1 + int((numpy.cumsum(strength**2) < 0.995 * (strength**2).sum()).sum()))
            basis = block_diag(numpy.diag(scale[: int(blank.relief)]), scale[free][:, None] * axes[:kept].T)
            return msgspec.structs.replace(blank, mean=mean.astype(numpy.float32), basis=basis.astype(numpy.float32))

        return completed(blank.stacked(item, pitch) for item in exemplars).map(measured)

    def stacked(self, exemplar: Exemplar, pitch: float, /) -> Outcome[Grid]:
        """Every compared property side by side at a pitch, colors in Oklab and normals by how upright they are."""

        def seen(name: str, grid: Grid, /) -> Plane:
            channel = exemplar.maps.listing.channels[name]
            if channel.color:
                shown = numpy.empty_like(grid.values)

                def show(rows: "slice[int, int, None]", /) -> None:
                    shown[rows][..., :3] = xyz_to_oklab(grid.values[rows][..., :3] @ BT709_RGB_TO_XYZ.T)
                    shown[rows][..., 3:] = grid.values[rows][..., 3:]

                by_rows(show, len(shown), shown[0].size)
                return shown
            return grid.values[..., 2:] if channel.transform is Transform.DIRECTION_UP else grid.values

        grids = completed(exemplar.grid(exemplar.plane(name), pitch) for name in self.names)
        return grids.map(lambda held: Grid(numpy.concatenate(list(starmap(seen, zip(self.names, held, strict=True))), axis=2), held[0].usable, exemplar.periodic))

    def grid(self, exemplar: Exemplar, pitch: float, /) -> Outcome[Grid]:
        """An exemplar at a pitch along the compared axes."""

        def turned(stacked: Grid, /) -> Grid:
            values = numpy.empty((*stacked.usable.shape, self.basis.shape[1]), numpy.float32)

            def turn(rows: "slice[int, int, None]", /) -> None:
                values[rows] = (stacked.values[rows] - self.mean) @ self.basis

            by_rows(turn, len(values), stacked.values[0].size)
            return Grid(values, stacked.usable, stacked.periodic)

        return self.stacked(exemplar, pitch).map(turned)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _turn(turn: float, /, *, mirrored: bool) -> NDArray[numpy.float64]:
    quarters = turn / (math.pi / 2.0)
    cosine, sine = (float(round(value)) if quarters == round(quarters) else value for value in (math.cos(turn), math.sin(turn)))
    return numpy.asarray(((-1.0 if mirrored else 1.0, 0.0), (0.0, 1.0))) @ numpy.asarray(((cosine, -sine), (sine, cosine)))


def _resampled(values: Plane, ratio: float, /) -> Outcome[Plane]:
    """Averages the texels under each coarser one, or runs a cubic spline between them for a finer pitch."""
    shape = rows, columns = tuple(max(1, round(size * ratio)) for size in values.shape[:2])
    if shape == values.shape[:2]:
        return Ok(values)
    if ratio < 1.0:
        return reduced(numpy.asarray(values, numpy.float32), (0.0, 0.0, float(values.shape[1]), float(values.shape[0])), (columns, rows))
    finer = numpy.asarray(zoom(values, (rows / values.shape[0], columns / values.shape[1], 1.0), order=3, mode="nearest", grid_mode=True), numpy.float32)
    return Ok(numpy.clip(finer, values.min(axis=(0, 1)), values.max(axis=(0, 1))))


def _commonest(values: Plane, ratio: float, /) -> Outcome[Plane]:
    rows, columns = (max(1, round(size * ratio)) for size in values.shape[:2])
    taps = math.ceil(1.0 / ratio)
    if (rows, columns) == values.shape[:2]:
        return Ok(values)
    down, across = (((numpy.arange(count * taps) + 0.5) * size / (count * taps)).astype(numpy.intp) for count, size in zip((rows, columns), values.shape[:2], strict=True))
    near = numpy.asarray(values[down[:, None], across], numpy.float32).reshape(rows, taps, columns, taps, -1).swapaxes(1, 2).reshape(rows, columns, taps * taps, -1)
    alike = (near[:, :, :, None] == near[:, :, None]).all(axis=4).sum(axis=3)
    return Ok(numpy.take_along_axis(near, alike.argmax(axis=2)[..., None, None], axis=2)[:, :, 0])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Exemplar", "Placement"]
