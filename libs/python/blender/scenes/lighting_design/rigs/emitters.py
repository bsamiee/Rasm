"""Lamps, sky and cards by the angle each stands at around a target."""

from enum import IntEnum
import math
import sys
from typing import Annotated, Literal, Self

import msgspec
import numpy

from rasm.rasters.color.colorimetry import Rgb
from rasm.records.fields import Bearing, Finite, Inclination, Positive, Unit
from rasm.records.structs import Case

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
    """Flat panel facing the target, `aspect` its width over its height and `spread` the angle Cycles opens its grid to."""

    shape: Literal["ELLIPSE", "RECTANGLE"] = "ELLIPSE"
    aspect: Positive = 1.0
    spread: Beam = math.pi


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


class LightRole(IntEnum):
    """Job of a lamp in its rig."""

    KEY = 1
    FILL = 2
    RIM = 3
    TOP = 4
    ACCENT = 5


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
        half = self.size / 2.0
        match self.emitter:
            case Sun():
                return 1.0
            case Point() | Spot():
                return distance**2 * 4.0 * math.pi * (1.0 + math.sin(half) ** 2)
            case Area() as panel:
                return distance**2 * _panel_flux(panel, math.tan(half))


class AmbientLight(msgspec.Struct, frozen=True, kw_only=True):
    """Even sky, `stops` the exposure it alone gives a card against the rig's."""

    color: Rgb = (1.0, 1.0, 1.0)
    temperature: Positive | None = None
    stops: Finite = 0.0


class Card(Angle, frozen=True, kw_only=True):
    """Panel facing the target from some radii of it: a flag in black, a bounce in any other color."""

    distance: Radii = 2.0
    size: AngularSize = math.radians(40.0)
    aspect: Positive = 1.0
    color: Rgb = (0.0, 0.0, 0.0)

    def width(self, distance: float, /) -> float:
        """Returns the meters across that span the card's angle from a distance."""
        return 2.0 * distance * math.tan(self.size / 2.0)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _panel_flux(panel: Area, half: float, /) -> float:
    """Returns the watts of a panel a meter away, `half` its half width in meters, integrating Cycles' grid falloff over its outline."""
    limit = panel.spread / 2.0
    corner = math.atan(1.0 / panel.aspect)
    area, norm = (math.pi, numpy.hypot) if panel.shape == "ELLIPSE" else (4.0, numpy.maximum)
    nodes, weights = numpy.polynomial.legendre.leggauss(32)
    starts = numpy.array((0.0, corner))
    spans = (numpy.array((corner, math.pi / 2.0)) - starts) / 2.0
    turns = spans[:, None] * (nodes + 1.0) + starts[:, None]
    edges = numpy.minimum(numpy.arctan(half / norm(numpy.cos(turns), panel.aspect * numpy.sin(turns))), limit)
    seen = math.tan(limit) * numpy.sin(edges) ** 2 - edges + numpy.sin(edges) * numpy.cos(edges)
    delivered = 2.0 * float(spans @ seen @ weights) / (math.tan(limit) - limit)
    return math.pi * area * half**2 / panel.aspect / delivered


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AmbientLight", "Angle", "AngularSize", "Area", "Card", "Emitter", "Light", "LightRole", "Point", "Radii", "Spot", "Sun"]
