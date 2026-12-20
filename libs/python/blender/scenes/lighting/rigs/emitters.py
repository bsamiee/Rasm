"""Light sources and their angular extents."""

from enum import IntEnum
import math
import sys
from typing import Annotated

import msgspec

from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.geometry.units import Bearing, Inclination
from rasm.records.fields import Case, Finite, Positive, Unit

# --- [TYPES] ---------------------------------------------------------------------------

type Emitter = Point | Spot | Disk | Sun
type Diameter = Annotated[float, msgspec.Meta(ge=0.0, le=math.pi)]
type Spread = Annotated[float, msgspec.Meta(gt=0.0, le=math.pi)]


class LightRole(IntEnum):
    """Light role in rig."""

    KEY = 1
    FILL = 2
    RIM = 3
    SKY = 4
    ACCENT = 5


# --- [MODELS] ---------------------------------------------------------------------------

# --- [EMITTERS]


class Point(Case, frozen=True, kw_only=True):
    """Sphere light emitting in every direction."""


class Spot(Case, frozen=True, kw_only=True):
    """Sphere light with beam limited to cone."""

    cone: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=math.pi)] = math.pi / 4.0
    blend: Unit = 0.15


class Disk(Case, frozen=True, kw_only=True):
    """Disk area light facing target with native beam `spread` in radians."""

    spread: Spread = math.pi


class Sun(Case, frozen=True, kw_only=True):
    """Distant light at uniform irradiance."""


# --- [LIGHTS]


class Light(msgspec.Struct, frozen=True, kw_only=True):
    """Rig light with irradiance offset, exposure/normalize controls, blackbody temperature, and optional IES profile."""

    role: LightRole = LightRole.KEY
    emitter: Emitter = Disk()
    azimuth: Bearing = 0.0
    elevation: Inclination = 0.0
    stops: Finite = 0.0
    exposure: Finite = 0.0
    normalize: bool = True
    size: Diameter = 2.0 * math.asin(0.2)
    color: Rgb = (1.0, 1.0, 1.0)
    temperature: Positive | None = None
    ies_profile: str | None = None

    @property
    def use_temperature(self) -> bool:
        """Whether blackbody temperature drives the light color."""
        return self.temperature is not None

    @property
    def direction(self) -> tuple[float, float, float]:
        """Unit vector toward light over right, up, and back."""
        horizontal = math.cos(self.elevation)
        return horizontal * math.sin(self.azimuth), math.sin(self.elevation), horizontal * math.cos(self.azimuth)

    @property
    def extent(self) -> float:
        """Sine of half angle light subtends at target center."""
        return math.sin(self.size / 2.0)


class AmbientLight(msgspec.Struct, frozen=True, kw_only=True):
    """World light color and irradiance offset."""

    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["AmbientLight", "Diameter", "Disk", "Emitter", "Light", "LightRole", "Point", "Spot", "Sun"]
