"""Rigs by name: measured setups, portrait patterns, days by the height of their sun, and rigs that follow the light in a picture, stated once for every host."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import islice
import math
from types import MappingProxyType
from typing import Any, Final

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.references.presets import LOOKS
from rasm.lighting_design.rigs.emitters import Angle, Area, Light, LightRole, Point, Spot, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import LIGHT_RIGS, OvercastSky
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count
from rasm.records.names import label
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

KEY_SIZE: Final = math.radians(17.0)

# --- [TYPES] ----------------------------------------------------------------------------


class Matched(Case, frozen=True, kw_only=True):
    """Rig whose lamps and sky follow the light in a picture, up to `count` lamps in the order the rig states them.

    A picture tells where its lights stood, their color and their stops against the key. `rig` states what it does not: what
    stands in each role, how wide it is and how tight its grid, and stops over those of the picture. Cards keep their angle
    to the key. A role or a sky the rig leaves out stays out, and a lamp in a role no picture tells, such as a top light, stands as stated.
    Under `keeps_fill` the fill stands at its own stops over the key, whatever the contrast of the picture.
    """

    rig: Rig = Rig(
        lights=(Light(size=KEY_SIZE), Light(role=LightRole.FILL, size=math.radians(44.0)), Light(role=LightRole.RIM, size=KEY_SIZE), Light(role=LightRole.ACCENT, size=KEY_SIZE)),
        sky=OvercastSky(horizon=1.0),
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
                return msgspec.structs.replace(self.rig, lights=(), sky=OvercastSky(horizon=1.0, color=filtered(reading.key)))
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
            sky, stated = self.rig.sky, next((light.azimuth for light in self.rig.lights if light.role is LightRole.KEY), 0.0)
            return msgspec.structs.replace(
                self.rig,
                lights=tuple(islice(lights, self.count)),
                sky=None if sky is None else msgspec.structs.replace(sky, color=filtered(reading.ambient), stops=sky.stops + math.log2(peak(reading.ambient)) - level),
                cards=tuple(card.turned(key.azimuth - stated) for card in self.rig.cards),
            )

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _laid(record: str, stated: Any, under: Mapping[str, Any] = MappingProxyType({}), /) -> dict[str, Any]:
    """Lays what a look states over the look it stands on, each part in full. A name alone stands for the look of that name, and entries of a list change by theirs."""
    own: Mapping[str, Any] = stated if isinstance(stated, dict) else {"base": stated}
    held = _laid(record, _DOCUMENT[record][own["base"]]) if "base" in own else under

    def laid(key: str, value: Any) -> Any:
        match _PARTS.get(key), value, held.get(key):
            case None, _, _:
                return value
            case part, list(entries), _:
                return [_laid(part, entry) for entry in entries]
            case part, dict(changes), list(entries):
                return [_laid(part, changes.get(entry["name"], {}), entry) for entry in entries if changes.get(entry["name"], entry) is not None]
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
    stated = row["sky"]
    sky = {"kind": OvercastSky.__name__, **_glow(stated), "stops": math.log2(stated["level"]), "horizon": stated["horizon"]} if stated["level"] else None
    return msgspec.convert({**row, "color_strength": 1.0, "lights": tuple(map(_light, row["lamps"])), "sky": sky, "cards": row.get("cards", ())}, Rig)


def _matched(row: Mapping[str, Any], /) -> Matched:
    rig = msgspec.structs.replace(_rig(row["rig"]), color_strength=row["color_strength"])
    return msgspec.convert({**row, "rig": rig, "keeps_fill": bool(row["keeps_fill"])}, Matched)


def _named[T](record: str, made: Callable[[Mapping[str, Any]], T], /) -> dict[str, T]:
    return {look.get("title", label(name)): made(_laid(record, look)) for name, look in _DOCUMENT[record].items()}


# --- [COMPOSITION] ----------------------------------------------------------------------

_DOCUMENT: Final[Mapping[str, Mapping[str, Any]]] = {**LOOKS, **LIGHT_RIGS}
_PARTS: Final = {"cards": "imaging_studio_card", "gel": "imaging_gel", "lamps": "imaging_studio_lamp", "rig": "imaging_studio_rig", "sky": "imaging_studio_sky"}

RIGS: Final[Mapping[str, Rig | Matched]] = MappingProxyType(_named("imaging_studio_rig", _rig) | _named("imaging_studio_day", lambda day: Rig.daylight(**day)) | _named("imaging_rig_match", _matched))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS", "Matched"]
