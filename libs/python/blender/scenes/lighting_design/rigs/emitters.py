"""Lamps and cards by the angle each stands at around a target."""

from enum import auto, StrEnum
from functools import cached_property
import math
import sys
from typing import Annotated, Final, Literal, override, Self

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters.color.colorimetry import Rgb
from rasm.records.fields import Bearing, Finite, Inclination, NonNegative, Positive, Unit
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

_NODES, _WEIGHTS = numpy.polynomial.legendre.leggauss(32)
PLACES: Final = (_NODES + 1.0) / 2.0
SHARES: Final = _WEIGHTS / 2.0

# --- [TYPES] ----------------------------------------------------------------------------

type AngularSize = Annotated[float, msgspec.Meta(ge=0.0, le=math.pi)]
type Beam = Annotated[float, msgspec.Meta(ge=math.radians(1.0), le=math.pi)]
type Radii = Annotated[float, msgspec.Meta(gt=1.0, le=sys.float_info.max)]

# --- [EMITTERS]


class Point(Case, frozen=True, kw_only=True):
    """Bulb emitting in every direction."""


class Spot(Case, frozen=True, kw_only=True):
    """Bulb whose light a cone of `beam` radians cuts off, `blend` the share of it that falls away, and `focus` the power of the cosine by which its light falls off the axis."""

    beam: Beam = math.pi / 4.0
    blend: Unit = 0.15
    focus: NonNegative = 0.0

    def kept(self, half: float, /) -> float:
        """Returns what its focus leaves of the light a card a meter away gets from a bulb of this half width in meters."""
        return float(SHARES @ (1.0 - PLACES * half**2 / (1.0 + half**2)) ** (self.focus / 2.0))


class Area(Case, frozen=True, kw_only=True, dict=True):
    """Flat panel facing the target, `aspect` its width over its height, `spread` the angle Cycles opens its grid to, `edge` the light at its rim over that in the middle, 0.5 behind one cloth, and `fade` that at the upper end of its longer side, or at its own right, over the other end.

    Its light falls off the axis by the cosine of a matte face, and by that to the power of `focus` more.
    """

    shape: Literal["ELLIPSE", "RECTANGLE"] = "ELLIPSE"
    aspect: Positive = 1.0
    spread: Beam = math.pi
    edge: Positive = 1.0
    fade: Positive = 1.0
    focus: NonNegative = 0.0

    @cached_property
    def mean(self) -> float:
        """Mean light over the face, the middle of an even one being 1."""
        if self.shape == "RECTANGLE":
            return float(SHARES @ self._light(PLACES[:, None], PLACES) @ SHARES)
        turns = PLACES * math.pi / 2.0
        return 2.0 * float((SHARES * PLACES) @ self._light(PLACES[:, None] * numpy.cos(turns), PLACES[:, None] * numpy.sin(turns)) @ SHARES)

    def flux(self, half: float, /) -> float:
        """Returns the watts that put one watt per square meter on a card a meter away, `half` the panel's half width in meters, through the falloff of Cycles' grid."""
        area, norm = (math.pi, numpy.hypot) if self.shape == "ELLIPSE" else (4.0, numpy.maximum)
        corner, limit = math.atan(1.0 / self.aspect), self.spread / 2.0
        spans = numpy.array((corner, math.pi / 2.0 - corner))
        turns = numpy.array(((0.0,), (corner,))) + spans[:, None] * PLACES
        x, y = numpy.cos(turns), self.aspect * numpy.sin(turns)
        edges = numpy.minimum(numpy.arctan(half / norm(x, y)), limit)
        angles = edges[..., None] * PLACES
        away = numpy.tan(angles) / half
        light = self._light(away * x[..., None], away * y[..., None]) * (math.tan(limit) - numpy.tan(angles)) * numpy.sin(angles) * numpy.cos(angles) ** (1.0 + self.focus)
        delivered = 4.0 * float(spans @ (edges * (light @ SHARES)) @ SHARES) / (math.tan(limit) - limit)
        return math.pi * area * half**2 / self.aspect * self.mean / delivered

    def _light(self, x: NDArray[numpy.float64], y: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        """Light at places from the middle to the rim, 0 to 1 across and up, averaged over the four quarters of the face."""
        rim = numpy.square(x) + numpy.square(y) - (numpy.square(x * y) / 2.0 if self.shape == "RECTANGLE" else 0.0)
        along = y if self.aspect <= 1.0 else x
        return numpy.asarray(self.edge**rim * math.sqrt(self.fade) * numpy.cosh(along * math.log(self.fade) / 2.0), dtype=numpy.float64)


class Sun(Case, frozen=True, kw_only=True):
    """Distant lamp lighting the whole target from one direction."""


type Emitter = Point | Spot | Area | Sun

# --- [POSITIONS]


class Angle(msgspec.Struct, frozen=True, kw_only=True):
    """Direction seen from the target: azimuth from the camera's side toward its right, elevation above the target's level."""

    azimuth: Bearing = 0.0
    elevation: Inclination = 0.0

    @classmethod
    def toward(cls, right: float, up: float, back: float, /) -> Self:
        """Returns the angle something stands at, seen from the target."""
        return cls(azimuth=math.atan2(right, back), elevation=math.atan2(up, math.hypot(right, back)))

    @property
    def direction(self) -> tuple[float, float, float]:
        """Unit vector away from the target over right, up, and back toward the camera."""
        level = math.cos(self.elevation)
        return level * math.sin(self.azimuth), math.sin(self.elevation), level * math.cos(self.azimuth)

    def location(self, distance: float, /) -> tuple[float, float, float]:
        """Returns the meters to the target's right, up, and back at a distance."""
        right, up, back = self.direction
        return distance * right, distance * up, distance * back

    def turned(self, angle: float, /, *, side: Literal[-1, 1] = 1) -> Self:
        """Turns the direction about the target's vertical, toward the camera's right, from its place on the other side of the camera at a `side` of -1."""
        return msgspec.structs.replace(self, azimuth=math.remainder(side * self.azimuth + angle, math.tau))


class Distance(msgspec.Struct, frozen=True):
    """A fixed distance in meters, independent of the radius of a rig."""

    meters: Positive


# --- [LAMPS_AND_CARDS]


class LightRole(StrEnum):
    """Job of a lamp in its rig."""

    KEY = auto()
    FILL = auto()
    RIM = auto()
    TOP = auto()
    ACCENT = auto()


class Light(Angle, frozen=True, kw_only=True, dict=True):
    """Lamp of an angular diameter at a distance in rig radii or fixed meters from its target.

    The target is the rig center or a point in meters to its right, up and back. Angles and illumination are relative to that point.
    Stops count against the rig's exposure and `normalize` keeps power constant on resize.
    """

    role: LightRole = LightRole.KEY
    emitter: Emitter = Area()
    distance: Radii | Distance | None = None
    target: tuple[Finite, Finite, Finite] | None = None
    size: AngularSize = 2.0 * math.atan(0.2)
    stops: Finite = 0.0
    normalize: bool = True
    color: Rgb = (1.0, 1.0, 1.0)
    temperature: Positive | None = None
    ies_profile: str | None = None

    @cached_property
    def bare(self) -> Self:
        """The lamp without what shapes its beam past a cone: a grid, a focus, an uneven face and an IES file."""
        match self.emitter:
            case Area() as panel:
                emitter: Emitter = msgspec.structs.replace(panel, spread=math.pi, edge=1.0, fade=1.0, focus=0.0)
            case Spot() as bulb:
                emitter = msgspec.structs.replace(bulb, focus=0.0)
            case even:
                emitter = even
        return msgspec.structs.replace(self, emitter=emitter, ies_profile=None)

    @override
    def turned(self, angle: float, /, *, side: Literal[-1, 1] = 1) -> Self:
        """Turns the target with the lamp around the center of the rig."""
        lamp = super().turned(angle, side=side)
        if self.target is None:
            return lamp
        right, up, back = self.target
        sine, cosine = math.sin(angle), math.cos(angle)
        return msgspec.structs.replace(lamp, target=(side * right * cosine + back * sine, up, back * cosine - side * right * sine))

    def width(self, distance: float, /) -> float:
        """Returns the meters across that span the lamp's angle from a distance."""
        half = self.size / 2.0
        return 2.0 * distance * (math.tan(half) if isinstance(self.emitter, Area) else math.sin(half))

    def flux(self, distance: float, /) -> float:
        """Returns the watts that put one watt per square meter on a card facing the lamp from a distance, one for a sun."""
        return 1.0 if isinstance(self.emitter, Sun) else distance**2 * self._watts

    @cached_property
    def _watts(self) -> float:
        """Power per unit irradiance at one meter for this angular size."""
        half = self.width(0.5)
        match self.emitter:
            case Sun():
                return 1.0
            case Point():
                return 4.0 * math.pi * (1.0 + half**2)
            case Spot() as bulb:
                return 4.0 * math.pi * (1.0 + half**2) / bulb.kept(half)
            case Area() as panel:
                return panel.flux(half)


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

__all__ = ["Angle", "AngularSize", "Area", "Card", "Distance", "Emitter", "Light", "LightRole", "Point", "Spot", "Sun"]
