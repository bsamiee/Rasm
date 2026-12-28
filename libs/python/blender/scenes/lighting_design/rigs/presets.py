"""Rigs by name: measured setups, portrait patterns, days by the height of their sun and looks matched to a picture, stated once for every host."""

from collections.abc import Mapping
from importlib.resources import files
import math
from types import MappingProxyType
from typing import Final, Literal

import msgspec

from rasm.lighting_design.rigs.daylight import daylight
from rasm.lighting_design.rigs.emitters import Area, Card, Emitter, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.layouts import Matched
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------


class _Lit(msgspec.Struct, frozen=True, kw_only=True):
    kind: Literal["panel", "spot", "bulb", "sun"] = "panel"
    shape: Literal["ellipse", "rectangle"] = "ellipse"
    beam: float = 45.0
    blend: float = 0.15
    aspect: float = 1.0
    edge: float = 1.0
    fade: float = 1.0

    @property
    def emitter(self) -> Emitter:
        match self.kind:
            case "panel":
                return Area(shape="ELLIPSE" if self.shape == "ellipse" else "RECTANGLE", aspect=self.aspect, edge=self.edge, fade=self.fade)
            case "spot":
                return Spot(beam=math.radians(self.beam), blend=self.blend)
            case "bulb":
                return Point()
            case "sun":
                return Sun()


class _Lamp(_Lit, frozen=True, kw_only=True):
    role: Literal["key", "fill", "rim", "top", "accent"]
    azimuth: float
    elevation: float
    size: float
    stops: float
    kelvin: float | None = None

    @property
    def light(self) -> Light:
        return Light(
            role=LightRole[self.role.upper()],
            emitter=self.emitter,
            azimuth=math.radians(self.azimuth),
            elevation=math.radians(self.elevation),
            size=math.radians(self.size),
            stops=self.stops,
            temperature=self.kelvin,
        )


class _Card(msgspec.Struct, frozen=True, kw_only=True):
    azimuth: float
    elevation: float
    size: float
    distance: float
    color: Rgb
    aspect: float = 1.0

    @property
    def card(self) -> Card:
        return Card(azimuth=math.radians(self.azimuth), elevation=math.radians(self.elevation), size=math.radians(self.size), distance=self.distance, aspect=self.aspect, color=self.color)


class _Rig(msgspec.Struct, frozen=True, kw_only=True):
    title: str | None = None
    illuminance: float
    distance: float
    lamps: tuple[_Lamp, ...]
    cards: tuple[_Card, ...] = ()


class _Match(_Lit, frozen=True, kw_only=True):
    distance: float
    color_strength: float
    size: float
    tint: Rgb
    rim_size: float = 17.0
    fill: float | None = None
    rim: float | None = None


class _Day(msgspec.Struct, frozen=True, kw_only=True):
    elevation: float
    azimuth: float
    haze: float = 0.0


class _Document(msgspec.Struct, frozen=True, kw_only=True):
    rigs: Mapping[str, _Rig]
    days: Mapping[str, _Day]
    matches: Mapping[str, _Match]


# --- [VALUES] ---------------------------------------------------------------------------

_DOCUMENT: Final = msgspec.json.decode(files().joinpath("light_rigs.json").read_bytes(), type=_Document)

RIGS: Final[Mapping[str, Rig | Matched]] = MappingProxyType(
    {
        row.title or label(name): Rig(illuminance=row.illuminance, distance=row.distance, lights=tuple(lamp.light for lamp in row.lamps), cards=tuple(held.card for held in row.cards))
        for name, row in _DOCUMENT.rigs.items()
    }
    | {label(name): daylight(math.radians(row.elevation), azimuth=math.radians(row.azimuth), haze=row.haze) for name, row in _DOCUMENT.days.items()}
    | {
        label(name): Matched(
            rig=Rig(distance=row.distance, color_strength=row.color_strength),
            key=row.emitter,
            size=math.radians(row.size),
            rim_size=math.radians(row.rim_size),
            fill=row.fill,
            rim=row.rim,
            tint=row.tint,
        )
        for name, row in _DOCUMENT.matches.items()
    }
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS"]
