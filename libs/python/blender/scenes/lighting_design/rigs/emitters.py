"""Lamps, sky and cards by the angle each stands at around a target."""

from enum import auto, StrEnum
import math
import sys
from typing import Annotated, Final, Literal, Self

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.color.colorimetry import Rgb
from rasm.records.fields import Bearing, Finite, Inclination, Positive, Unit
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

_NODES, _WEIGHTS = numpy.polynomial.legendre.leggauss(32)
_PLACES: Final = (_NODES + 1.0) / 2.0
_SHARES: Final = _WEIGHTS / 2.0

# --- [TYPES] ----------------------------------------------------------------------------

type AngularSize = Annotated[float, msgspec.Meta(ge=0.0, le=math.pi)]
type Beam = Annotated[float, msgspec.Meta(ge=math.radians(1.0), le=math.pi)]
type Radii = Annotated[float, msgspec.Meta(gt=1.0, le=sys.float_info.max)]

# --- [EMITTERS]


class Point(Case, frozen=True, kw_only=True):
    """Bulb emitting in every direction."""


class Spot(Case, frozen=True, kw_only=True):
    """Bulb whose light a cone of `beam` radians cuts off, `blend` the share of it that falls away."""

    beam: Beam = math.pi / 4.0
    blend: Unit = 0.15


class Area(Case, frozen=True, kw_only=True):
    """Flat panel facing the target, `aspect` its width over its height and `spread` the angle Cycles opens its grid to.

    `edge` is the light at its rim over that in the middle, 0.5 for a softbox behind one cloth, and `fade` the light at the
    upper end of its longer side, or at the lamp's own right, over that at the other. Neither changes its power.
    """

    shape: Literal["ELLIPSE", "RECTANGLE"] = "ELLIPSE"
    aspect: Positive = 1.0
    spread: Beam = math.pi
    edge: Positive = 1.0
    fade: Positive = 1.0

    @property
    def mean(self) -> float:
        """Mean light over the face, the middle of an even one being 1."""
        if self.shape == "RECTANGLE":
            return float(_SHARES @ self._light(_PLACES[:, None], _PLACES) @ _SHARES)
        turns = _PLACES * math.pi / 2.0
        return 2.0 * float((_SHARES * _PLACES) @ self._light(_PLACES[:, None] * numpy.cos(turns), _PLACES[:, None] * numpy.sin(turns)) @ _SHARES)

    def flux(self, half: float, /) -> float:
        """Returns the watts that put one watt per square meter on a card a meter away, `half` the panel's half width in meters, through the falloff of Cycles' grid."""
        area, norm = (math.pi, numpy.hypot) if self.shape == "ELLIPSE" else (4.0, numpy.maximum)
        corner, limit = math.atan(1.0 / self.aspect), self.spread / 2.0
        starts, spans = numpy.array((0.0, corner)), numpy.array((corner, math.pi / 2.0 - corner))
        turns = starts[:, None] + spans[:, None] * _PLACES
        x, y = numpy.cos(turns), self.aspect * numpy.sin(turns)
        edges = numpy.minimum(numpy.arctan(half / norm(x, y)), limit)
        angles = edges[..., None] * _PLACES
        away = numpy.tan(angles) / half
        light = self._light(away * x[..., None], away * y[..., None]) * (math.tan(limit) - numpy.tan(angles)) * numpy.sin(angles) * numpy.cos(angles)
        delivered = 4.0 * float(spans @ (edges * (light @ _SHARES)) @ _SHARES) / (math.tan(limit) - limit)
        return math.pi * area * half**2 / self.aspect * self.mean / delivered

    def _light(self, x: NDArray[numpy.float64], y: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        """Light at places from the middle to the rim, 0 to 1 across and up, averaged over the four quarters of the face."""
        rim = numpy.square(x) + numpy.square(y) - (numpy.square(x * y) / 2.0 if self.shape == "RECTANGLE" else 0.0)
        along = y if self.aspect <= 1.0 else x
        return numpy.asarray(self.edge**rim * math.sqrt(self.fade) * numpy.cosh(along * math.log(self.fade) / 2.0), dtype=numpy.float64)


class Sun(Case, frozen=True, kw_only=True):
    """Distant lamp lighting the whole target from one direction."""


type Emitter = Point | Spot | Area | Sun

# --- [ANGLES]


class Angle(msgspec.Struct, frozen=True, kw_only=True):
    """Direction seen from the target: azimuth from the camera's side toward its right, elevation above the target's level."""

    azimuth: Bearing = 0.0
    elevation: Inclination = 0.0

    @property
    def direction(self) -> tuple[float, float, float]:
        """Unit vector away from the target over right, up, and back toward the camera."""
        level = math.cos(self.elevation)
        return level * math.sin(self.azimuth), math.sin(self.elevation), level * math.cos(self.azimuth)

    def location(self, distance: float, /) -> tuple[float, float, float]:
        """Returns the meters to the target's right, up, and back at a distance."""
        right, up, back = self.direction
        return distance * right, distance * up, distance * back

    def turned(self, angle: float, /) -> Self:
        """Turns the direction about the target's vertical, toward the camera's right."""
        return msgspec.structs.replace(self, azimuth=math.remainder(self.azimuth + angle, math.tau))


class LightRole(StrEnum):
    """Job of a lamp in its rig."""

    KEY = auto()
    FILL = auto()
    RIM = auto()
    TOP = auto()
    ACCENT = auto()


class Light(Angle, frozen=True, kw_only=True):
    """Lamp of an angular diameter, `stops` its exposure against the rig's and `normalize` whether a later resize keeps its power or its brightness."""

    role: LightRole = LightRole.KEY
    emitter: Emitter = Area()
    size: AngularSize = 2.0 * math.atan(0.2)
    stops: Finite = 0.0
    normalize: bool = True
    color: Rgb = (1.0, 1.0, 1.0)
    temperature: Positive | None = None
    ies_profile: str | None = None

    def width(self, distance: float, /) -> float:
        """Returns the meters across that span the lamp's angle from a distance."""
        half = self.size / 2.0
        return 2.0 * distance * (math.tan(half) if isinstance(self.emitter, Area) else math.sin(half))

    def flux(self, distance: float, /) -> float:
        """Returns the watts that put one watt per square meter on a card facing the lamp from a distance, one for a sun."""
        half = self.width(0.5)
        match self.emitter:
            case Sun():
                return 1.0
            case Point() | Spot():
                return distance**2 * 4.0 * math.pi * (1.0 + half**2)
            case Area() as panel:
                return distance**2 * panel.flux(half)


class AmbientLight(msgspec.Struct, frozen=True, kw_only=True):
    """Sky, `stops` the exposure it alone gives a level card against the rig's.

    `horizon` is its light at the horizon over that overhead, rising with the sine of the height between them: 1 for an
    even sky, 0.45 for the mean overcast one and a third for the darker standard of the CIE. Below the horizon it stays as it is there.
    """

    color: Rgb = (1.0, 1.0, 1.0)
    temperature: Positive | None = None
    stops: Finite = 0.0
    horizon: Positive = 1.0

    @property
    def mean(self) -> float:
        """Light it gives a level card over that of an even sky as bright as its zenith."""
        return (2.0 + self.horizon) / 3.0


class Card(Angle, frozen=True, kw_only=True):
    """Panel facing the target from some radii of it: a flag in black, a bounce in any other color."""

    distance: Radii = 2.0
    size: AngularSize = math.radians(40.0)
    aspect: Positive = 1.0
    color: Rgb = (0.0, 0.0, 0.0)

    def width(self, distance: float, /) -> float:
        """Returns the meters across that span the card's angle from a distance."""
        return 2.0 * distance * math.tan(self.size / 2.0)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AmbientLight", "Angle", "AngularSize", "Area", "Card", "Emitter", "Light", "LightRole", "Point", "Spot", "Sun"]
