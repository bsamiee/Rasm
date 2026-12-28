"""Rigs by name: measured setups, portrait patterns, days by the height of their sun, and rigs that follow the light in a picture, stated once for every host."""

from collections.abc import Mapping
from functools import partial
from importlib.resources import files
from itertools import islice
import math
from types import MappingProxyType
from typing import Annotated, Any, Final

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Area, Card, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Finite
from rasm.records.names import label
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

FILL_SIZE: Final = math.radians(44.0)
KEY_SIZE: Final = math.radians(17.0)
SKY_COLOR: Final[Rgb] = (0.625, 1.0, 1.61)
WHITE_AIR_MASS: Final = 1.74

# --- [TYPES] ----------------------------------------------------------------------------


class Matched(Case, frozen=True, kw_only=True):
    """Rig whose lamps and sky follow the light in a picture, up to `count` lamps in the order the rig states them.

    A picture tells where its lights stood, their color and their stops against the key. `rig` states what it does not: what
    stands in each role, how wide it is and how tight its grid, and stops over those of the picture. Cards keep their angle
    to the key. A role or a sky the rig leaves out stays out, and a lamp in a role no picture tells, such as a top light, stands as stated.
    `fill` is stops against the key in place of the picture's own contrast.
    """

    rig: Rig = Rig(
        lights=(Light(size=KEY_SIZE), Light(role=LightRole.FILL, size=FILL_SIZE), Light(role=LightRole.RIM, size=KEY_SIZE), Light(role=LightRole.ACCENT, size=KEY_SIZE)), ambient=AmbientLight()
    )
    count: Count = 3
    fill: Finite | None = None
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
            level = math.log2(peak(reading.key))
            key = Angle(azimuth=reading.direction[0] * math.pi / 2.0, elevation=reading.direction[1] * math.pi / 2.0)
            found: dict[LightRole, tuple[tuple[Angle, float, NDArray[numpy.float64]], ...]] = {
                LightRole.KEY: ((key, 0.0, reading.key),),
                LightRole.FILL: ((Angle(azimuth=-key.azimuth), -reading.contrast if self.fill is None else self.fill, reading.fill),),
                LightRole.RIM: tuple((key.turned(math.pi), stops, color) for color in reading.rim.to_list() for stops in reading.backlight.to_list()),
                LightRole.ACCENT: tuple(
                    (Angle(azimuth=(swatch.position[0] - 0.5) * math.pi, elevation=(swatch.position[1] - 0.5) * math.pi), math.log2(peak(swatch.color)) - level, swatch.color)
                    for swatch in reading.palette[1:]
                ),
            }
            lights = (
                msgspec.structs.replace(light, azimuth=angle.azimuth, elevation=angle.elevation, stops=light.stops + stops, color=filtered(color))
                for light in self.rig.lights
                for angle, stops, color in found.get(light.role, ((light, 0.0, numpy.asarray(light.color, dtype=numpy.float64)),))
            )
            sky, stated = self.rig.ambient, next((light.azimuth for light in self.rig.lights if light.role is LightRole.KEY), 0.0)
            return msgspec.structs.replace(
                self.rig,
                lights=tuple(islice(lights, self.count)),
                ambient=None if sky is None else msgspec.structs.replace(sky, color=filtered(reading.ambient), stops=sky.stops + math.log2(peak(reading.ambient)) - level),
                cards=tuple(card.turned(key.azimuth - stated) for card in self.rig.cards),
            )

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


# --- [OPERATIONS] -----------------------------------------------------------------------


def daylight(elevation: Annotated[float, msgspec.Meta(gt=0.0, le=math.pi / 2.0)], *, azimuth: float = 0.0, haze: float = 0.0) -> Rig:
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


def _even(color: Rgb, /) -> Rgb:
    """Scales a color to the luminance of white, so it changes no lux."""
    luminance = float(numpy.asarray(color) @ numpy.asarray(BT709_RGB_TO_XYZ)[1])
    return color[0] / luminance, color[1] / luminance, color[2] / luminance


# --- [DOCUMENT]


def _radians(row: Mapping[str, Any], /) -> dict[str, Any]:
    """Restates the angles of a row, which the document counts in degrees."""
    return {name: math.radians(value) if name in {"azimuth", "beam", "elevation", "size"} else value for name, value in row.items()}


def _light(row: Mapping[str, Any], /) -> Light:
    stated = _radians(row)
    source = {"panel": Area, "spot": Spot, "bulb": Point, "sun": Sun}[row.get("kind", "panel")]
    emitter = stated | {"kind": source.__name__, "shape": row.get("shape", "ellipse").upper()}
    return msgspec.convert(stated | {"emitter": emitter, "temperature": row.get("kelvin")}, Light)


def _rig(row: Mapping[str, Any], /) -> Rig:
    return msgspec.convert({**row, "lights": tuple(map(_light, row["lamps"])), "cards": tuple(msgspec.convert(_radians(card), Card) for card in row.get("cards", ()))}, Rig)


def _matched(row: Mapping[str, Any], /) -> Matched:
    accent = Light(role=LightRole.ACCENT, size=math.radians(row.get("rim_size", 17.0)))
    rims = tuple(msgspec.structs.replace(accent, role=LightRole.RIM, stops=stops) for stops in (row.get("rim"),) if stops is not None)
    lights = (_light(row), Light(role=LightRole.FILL, size=FILL_SIZE), *rims, accent)
    rig = msgspec.convert({"distance": row["distance"], "color_strength": row["color_strength"], "lights": lights, "ambient": AmbientLight()}, Rig)
    return msgspec.convert({"rig": rig, "fill": row.get("fill"), "tint": row["tint"]}, Matched)


# --- [COMPOSITION] ----------------------------------------------------------------------

_DOCUMENT: Final = msgspec.json.decode(files().joinpath("light_rigs.json").read_bytes(), type=dict[str, dict[str, dict[str, Any]]])

RIGS: Final[Mapping[str, Rig | Matched]] = MappingProxyType(
    {row.get("title", label(name)): _rig(row) for name, row in _DOCUMENT["rigs"].items()}
    | {label(name): daylight(**_radians(row)) for name, row in _DOCUMENT["days"].items()}
    | {label(name): _matched(row) for name, row in _DOCUMENT["matches"].items()}
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS", "Matched", "daylight"]
