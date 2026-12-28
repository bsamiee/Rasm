"""Rigs by name: measured setups, portrait patterns, days by the height of their sun, and rigs that follow the light in a picture, stated once for every host."""

from collections.abc import Mapping
from functools import partial
from importlib.resources import files
from itertools import chain, islice
import math
from types import MappingProxyType
from typing import Annotated, Final, Literal

from expression import option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, AngularSize, Area, Card, Emitter, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Finite
from rasm.records.names import label
from rasm.records.structs import Case

# --- [TYPES] ----------------------------------------------------------------------------

type SunHeight = Annotated[float, msgspec.Meta(gt=0.0, le=math.pi / 2.0)]


class Matched(Case, frozen=True, kw_only=True):
    """Rig whose key, fill, rim, accents and sky follow the light in a picture, up to `count` lamps.

    `fill`, `rim` and `ambient` are stops. A fill of `None` keeps the picture's contrast, and a rim or ambient of `None` leaves that light out.
    `size` is the angle the key spans, and `rim_size` that of the rim and each accent. A picture does not tell how wide its lights were, so the rig states it.
    """

    rig: Rig = Rig()
    count: Count = 3
    key: Emitter = Area()
    size: AngularSize = math.radians(17.0)
    rim_size: AngularSize = math.radians(17.0)
    fill_size: AngularSize = math.radians(44.0)
    fill: Finite | None = None
    rim: Finite | None = 0.0
    ambient: Finite | None = 0.0
    tint: Rgb = (1.0, 1.0, 1.0)

    def arrange(self, reading: LightingReading) -> Outcome[Rig]:
        """Returns the rig with the lamps and sky a reading of the picture gives, a sky alone where the picture has no direction of light."""

        def peak(color: NDArray[numpy.float64]) -> float:
            return max(float(color.max()), Samples.floor)

        def filtered(color: NDArray[numpy.float64]) -> Rgb:
            values = color / peak(color) * self.tint
            return values.item(0), values.item(1), values.item(2)

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def lit() -> Rig:
            if reading.hardness <= 0.0:
                return msgspec.structs.replace(self.rig, lights=(), ambient=AmbientLight(color=filtered(reading.key)))
            azimuth, elevation = (component * math.pi / 2.0 for component in reading.direction)
            level = math.log2(peak(reading.key))
            key = Light(emitter=self.key, azimuth=azimuth, elevation=elevation, size=self.size, color=filtered(reading.key))
            fill = Light(role=LightRole.FILL, azimuth=-azimuth, stops=-reading.contrast if self.fill is None else self.fill, size=self.fill_size, color=filtered(reading.fill))
            rim = option.of_optional(self.rim).bind(
                lambda offset: reading.rim.map2(
                    lambda color, backlight: Light(role=LightRole.RIM, azimuth=key.turned(math.pi).azimuth, elevation=elevation, stops=backlight + offset, size=self.rim_size, color=filtered(color)),
                    reading.backlight,
                )
            )
            accents = (
                Light(
                    role=LightRole.ACCENT,
                    azimuth=(2.0 * swatch.position[0] - 1.0) * math.pi / 2.0,
                    elevation=(2.0 * swatch.position[1] - 1.0) * math.pi / 2.0,
                    stops=math.log2(peak(swatch.color)) - level,
                    size=self.rim_size,
                    color=filtered(swatch.color),
                )
                for swatch in reading.palette[1:]
            )
            return msgspec.structs.replace(
                self.rig,
                lights=tuple(islice(chain((key, fill), rim.to_list(), accents), self.count)),
                ambient=option.of_optional(self.ambient).map(lambda offset: AmbientLight(color=filtered(reading.ambient), stops=math.log2(peak(reading.ambient)) - level + offset)).to_optional(),
            )

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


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

SKY_COLOR: Final[Rgb] = (0.625, 1.0, 1.61)
WHITE_AIR_MASS: Final = 1.74

_DOCUMENT: Final = msgspec.json.decode(files().joinpath("light_rigs.json").read_bytes(), type=_Document)


def daylight(elevation: SunHeight, /, *, azimuth: float = 0.0, haze: float = 0.0) -> Rig:
    """Returns the rig of a sun at a height with the clear sky that comes with it, metered on level ground.

    The sun brings `127.5 exp(-0.21 m) sin h` klx to level ground through an air mass `m`, and the sky `0.8 + 15.5 sqrt(sin h)` klx,
    so the sky outshines a low sun. Through more air the sun loses blue and gains red, near white above 35 degrees.

    Args:
        elevation: Height of the sun above the horizon in radians.
        azimuth: Its angle from the camera's side toward the camera's right.
        haze: Stops of light the sky has over a clear one.
    """
    height = math.sin(elevation)
    air = 1.0 / (height + 0.50572 * (math.degrees(elevation) + 6.07995) ** -1.6364)
    sun, sky = 127_500.0 * math.exp(-0.21 * air) * height, (800.0 + 15_500.0 * math.sqrt(height)) * math.exp2(haze)
    path = max(air - WHITE_AIR_MASS, 0.0)
    lamp = Light(emitter=Sun(), azimuth=azimuth, elevation=elevation, size=math.radians(0.53), stops=math.log2(sun / (sun + sky)), color=_even((math.exp(0.0495 * path), 1.0, math.exp(-0.15 * path))))
    return Rig(illuminance=sun + sky, meter=Angle(elevation=math.pi / 2.0), color_strength=1.0, lights=(lamp,), ambient=AmbientLight(color=_even(SKY_COLOR), stops=math.log2(sky / (sun + sky))))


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

# --- [OPERATIONS] -----------------------------------------------------------------------


def _even(color: Rgb, /) -> Rgb:
    """Scales a color to the luminance of white, so it changes no lux."""
    luminance = float(numpy.asarray(color) @ numpy.asarray(BT709_RGB_TO_XYZ)[1])
    return color[0] / luminance, color[1] / luminance, color[2] / luminance


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS", "Matched", "daylight"]
