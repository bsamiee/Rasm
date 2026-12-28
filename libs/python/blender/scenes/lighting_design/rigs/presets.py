"""Rigs by name: measured setups, portrait patterns, days by the height of their sun, and rigs that follow the light in a picture, stated once for every host."""

from collections.abc import Callable, Mapping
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

from rasm.lighting_design.references.presets import LOOKS
from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Area, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count
from rasm.records.names import label
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

CLEAR_HAZE: Final = 0.084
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
    Under `keeps_fill` the fill stands at its own stops over the key, whatever the contrast of the picture.
    """

    rig: Rig = Rig(
        lights=(Light(size=KEY_SIZE), Light(role=LightRole.FILL, size=FILL_SIZE), Light(role=LightRole.RIM, size=KEY_SIZE), Light(role=LightRole.ACCENT, size=KEY_SIZE)), ambient=AmbientLight()
    )
    count: Count = 3
    keeps_fill: bool = False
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
                LightRole.FILL: ((Angle(azimuth=-key.azimuth), 0.0 if self.keeps_fill else -reading.contrast, reading.fill),),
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


def daylight(elevation: Annotated[float, msgspec.Meta(gt=0.0, le=math.pi / 2.0)], *, azimuth: float = 0.0, haze: Annotated[float, msgspec.Meta(ge=0.0)] = CLEAR_HAZE) -> Rig:
    """Returns the rig of a sun at a height with the sky that comes with it, metered on level ground.

    On a clear day the sun brings `127.5 exp(-0.21 m) sin h` klx to level ground through an air mass `m`, and the sky
    `0.8 + 15.5 sqrt(sin h)` klx, so the sky outshines a low sun. Haze takes `exp(-m)` from the sun for each unit of depth, and the
    sky gains 0.78 of it. Through more air the sun loses blue and gains red, near white above 35 degrees.

    Args:
        elevation: Height of the sun above the horizon in radians.
        azimuth: Its angle from the camera's side toward the camera's right.
        haze: Optical depth of the dust and mist straight up: 0.02 on a high mountain, 0.15 on a summer day, 0.45 over a city.
    """
    height = math.sin(elevation)
    air = 1.0 / (height + 0.50572 * (math.degrees(elevation) + 6.07995) ** -1.6364)
    clear = 127_500.0 * math.exp(-0.21 * air) * height
    sun = clear * math.exp((CLEAR_HAZE - haze) * air)
    sky = 800.0 + 15_500.0 * math.sqrt(height) + 0.78 * (clear - sun)
    path = max(air - WHITE_AIR_MASS, 0.0)
    lamp = Light(emitter=Sun(), azimuth=azimuth, elevation=elevation, size=math.radians(0.53), stops=math.log2(sun / (sun + sky)), color=_even((math.exp(0.0495 * path), 1.0, math.exp(-0.15 * path))))
    return Rig(illuminance=sun + sky, meter=Angle(elevation=math.pi / 2.0), color_strength=1.0, lights=(lamp,), ambient=AmbientLight(color=_even(SKY_COLOR), stops=math.log2(sky / (sun + sky))))


def _even(color: Rgb, /) -> Rgb:
    """Scales a color to the luminance of white, so it changes no lux."""
    luminance = float(numpy.asarray(color) @ numpy.asarray(BT709_RGB_TO_XYZ)[1])
    return color[0] / luminance, color[1] / luminance, color[2] / luminance


# --- [DOCUMENT]


def _laid(record: str, stated: object, under: Mapping[str, Any] = MappingProxyType({}), /) -> dict[str, Any]:
    """Lays what a look states over the look it stands on, each part in full. A name alone stands for the look of that name, and entries of a list change by theirs."""
    own: Mapping[str, Any] = stated if isinstance(stated, Mapping) else {"base": stated}
    held = _laid(record, _DOCUMENT[record][own["base"]]) if "base" in own else under

    def laid(key: str, value: object) -> object:
        match _PARTS.get(key), value, held.get(key):
            case None, _, _:
                return value
            case part, list(), _:
                return [_laid(part, entry) for entry in value]
            case part, Mapping(), list() as entries:
                return [_laid(part, value.get(entry["name"], {}), entry) for entry in entries if value.get(entry["name"], entry) is not None]
            case part, _, before:
                return _laid(part, value, before or {})

    return {**held, **{key: laid(key, value) for key, value in own.items() if key not in {"base", "title"}}}


def _glow(row: Mapping[str, Any], /) -> dict[str, Any]:
    return {"color": tuple(row["gel"]["color"]), "temperature": row["temperature"] or None, **{name: row[name] for name in ("azimuth", "elevation", "size", "stops", "role") if name in row}}


def _light(row: Mapping[str, Any], /) -> Light:
    beam: dict[str, object] = {} if math.isclose(row["beam"], math.tau, abs_tol=1e-6) else {"beam": row["beam"], "blend": row["blend"]}
    match row["emitter"]:
        case "sun":
            emitter = {"kind": Sun.__name__}
        case "bulb":
            emitter = {"kind": Spot.__name__, **beam} if beam else {"kind": Point.__name__}
        case outline:
            shape = {"disc": "ELLIPSE", "rectangle": "RECTANGLE"}[outline]
            emitter = {"kind": Area.__name__, "shape": shape, "aspect": row["aspect"], "edge": row["edge"], "fade": row["fade"], "spread": min(row["beam"], math.pi)}
    return msgspec.convert({**_glow(row), "emitter": emitter}, Light)


def _rig(row: Mapping[str, Any], /) -> Rig:
    sky = row["sky"]
    ambient = {**_glow(sky), "stops": math.log2(sky["level"]), "horizon": sky["horizon"]} if sky["level"] else None
    return msgspec.convert({**row, "color_strength": 1.0, "lights": tuple(map(_light, row["lamps"])), "ambient": ambient, "cards": row.get("cards", ())}, Rig)


def _matched(row: Mapping[str, Any], /) -> Matched:
    rig = msgspec.structs.replace(_rig(row["rig"]), color_strength=row["color_strength"])
    return msgspec.convert({**row, "rig": rig, "keeps_fill": bool(row["keeps_fill"])}, Matched)


def _named[T](record: str, made: Callable[[Mapping[str, Any]], T], /) -> dict[str, T]:
    return {look.get("title", label(name)): made(_laid(record, look)) for name, look in _DOCUMENT[record].items()}


# --- [COMPOSITION] ----------------------------------------------------------------------

_DOCUMENT: Final[Mapping[str, Mapping[str, Any]]] = {**LOOKS, **msgspec.json.decode(files().joinpath("light_rigs.json").read_bytes(), type=dict[str, dict[str, Any]])}
_PARTS: Final = {"cards": "imaging_studio_card", "gel": "imaging_gel", "lamps": "imaging_studio_lamp", "rig": "imaging_studio_rig", "sky": "imaging_studio_sky"}

RIGS: Final[Mapping[str, Rig | Matched]] = MappingProxyType(_named("imaging_studio_rig", _rig) | _named("imaging_studio_day", lambda day: daylight(**day)) | _named("imaging_rig_match", _matched))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLEAR_HAZE", "RIGS", "Matched", "daylight"]
