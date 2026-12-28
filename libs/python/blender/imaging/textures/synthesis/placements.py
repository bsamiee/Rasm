"""Where a patch of an exemplar lies on the target, and what the exemplar holds under any texel of it."""

from itertools import starmap
import math
from typing import Self

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import map_coordinates

from rasm.textures.materials.listing import Plane, Transform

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def _turn(turn: float, /, *, mirrored: bool) -> NDArray[numpy.float64]:
    quarters = turn / (math.pi / 2.0)
    cosine, sine = (float(round(value)) if quarters == round(quarters) else value for value in (math.cos(turn), math.sin(turn)))
    return numpy.asarray(((-1.0 if mirrored else 1.0, 0.0), (0.0, 1.0))) @ numpy.asarray(((cosine, -sine), (sine, cosine)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Placement"]
