"""Rigs in lux and stops, those that follow the light in a picture and the stock ones by name, and their placement around a target in meters and watts."""

from collections.abc import Callable, Mapping
from functools import partial
from itertools import islice
import math
import sys
from types import MappingProxyType
from typing import Annotated, Any, Final, Self

from expression import Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.lighting_design.references.setups import LOOKS, named_looks
from rasm.lighting_design.rigs.emitters import Angle, Area, Card, Light, LightRole, Point, Radii, Spot, Sun
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, ClearSky, Haze, LIGHT_RIGS, OvercastSky, PhotographedSky, Sky, SkyPicture
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.rasters.color.processors import luma, WorkingSpace
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Count, NonNegative, Positive
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

KEY_SIZE: Final = math.radians(17.0)
LUMENS_PER_WATT: Final = 683.0

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PLACED]


class PlacedLight(msgspec.Struct, frozen=True, kw_only=True):
    """Lamp at meters from the target with the watts per square meter it puts on a card facing it."""

    light: Light
    distance: Positive
    irradiance: NonNegative

    @classmethod
    def measured(cls, light: Light, offset: tuple[float, float, float], /, *, power: float, width: float) -> Outcome[Self]:
        """Places a lamp where and as bright as it was measured on set, by its meters to the camera's right, away from it and up from the target, its radiant watts and its meters across. Refuses one at the target itself."""
        (right, away, up), distance = offset, math.hypot(*offset)

        def seen(ratio: float) -> Outcome[Self]:
            angle, half = Angle.toward(right, up, -away), math.atan(ratio) if isinstance(light.emitter, Area) else math.asin(min(1.0, ratio))
            lamp = msgspec.structs.replace(light, azimuth=angle.azimuth, elevation=angle.elevation, size=2.0 * half)
            return _finite(lamp, "watts per square meter", lambda: power / lamp.flux(distance)).map(lambda delivered: cls(light=lamp, distance=distance, irradiance=delivered))

        return _finite(light, "size seen from the target", lambda: width / 2.0 / distance).bind(seen)

    @property
    def power(self) -> Outcome[float]:
        """Radiant watts before the lamp's stops, or watts per square meter for a sun."""
        return _finite(self.light, "watts", lambda: self.irradiance * math.exp2(-self.light.stops) * self.light.flux(self.distance))


class PlacedSky(msgspec.Struct, frozen=True, kw_only=True):
    """Sky with what the light it states by direction is multiplied by for watts per square meter and steradian."""

    sky: Sky
    strength: NonNegative


class PlacedRig(msgspec.Struct, frozen=True, kw_only=True):
    """Lamps, cards and sky around a target of a radius in meters, which the distance of a card counts."""

    radius: Positive
    lights: tuple[PlacedLight, ...] = ()
    cards: tuple[Card, ...] = ()
    sky: PlacedSky | None = None


# --- [RIGS]


class Rig(Case, frozen=True, kw_only=True):
    """Lamps, sky and cards around a target. A lamp of zero stops puts `illuminance` lux on a card facing it, or on one facing the `meter` angle.

    `distance` counts radii of the target, so a rig fits a ring and a car alike.
    """

    illuminance: Positive = math.pi * LUMENS_PER_WATT
    meter: Angle | None = None
    distance: Radii = 2.5
    color_strength: NonNegative = 0.85
    color_saturation: NonNegative = 1.0
    lights: tuple[Light, ...] = (Light(),)
    sky: Sky | None = None
    cards: tuple[Card, ...] = ()

    @classmethod
    def measured(cls, key: PlacedLight, /, *others: PlacedLight) -> Self:
        """Returns the rig of measured lamps at the lux the key delivers, every other lamp in stops against it."""
        lamps = tuple(msgspec.structs.replace(held.light, stops=math.log2(held.irradiance / key.irradiance)) for held in (key, *others))
        return cls(illuminance=key.irradiance * LUMENS_PER_WATT, lights=lamps)

    @classmethod
    def daylight(cls, elevation: Annotated[float, msgspec.Meta(ge=0.0, le=math.pi / 2.0)], *, azimuth: float = 0.0, haze: Haze = CLEAR_HAZE, altitude: float = 0.0) -> Self:
        """Returns the sun at a height with the clear sky that comes with it, at the lux photometers read of both together on level ground.

        Haze takes light from the sun and gives most of it to the sky, and the thinner air of an altitude does the opposite. The azimuth counts from the camera's side toward its right.
        """
        sky = ClearSky(sun=Angle(azimuth=azimuth, elevation=elevation), haze=haze, altitude=altitude)
        return cls._outdoors(sky.sun, sky.light[0], sky.level, sky)

    @classmethod
    def photographed(cls, sky: PhotographedSky, config: PyOpenColorIO.Config, /, *, clipped: bool = False, haze: Haze = CLEAR_HAZE, altitude: float = 0.0) -> Outcome[Self]:
        """Returns a panorama as a rig: its brightest light at the azimuth it states, a sun in it as a lamp the picture no longer shows, both at the lux of a clear day at the height of that sun.

        A `clipped` sun is up and brighter than the file holds, so its lamp takes the light and color measured in such a haze and at such an altitude in meters. An `OUTSIDE` fault holds the ratio of a sun brighter than the clearest air allows.
        """
        luminance = BT709_RGB_TO_XYZ[1]

        def lit(picture: SkyPicture, way: Angle, beam: NDArray[numpy.float64], brightest: float) -> Outcome[Self]:
            sun, kept, rise = msgspec.structs.replace(way, azimuth=sky.sun.azimuth), picture.level(brightest), math.sin(way.elevation)
            held = msgspec.structs.replace(sky, sun=sun, bearing=way.azimuth, brightest=brightest, level=kept)
            day, clearest = (ClearSky(sun=sun, haze=depth, altitude=altitude) for depth in (haze, 0.0))
            gain = (float(day.light[0] @ luminance) * rise + day.level) / (float(beam @ picture.weights) * rise + kept)
            limit = math.sqrt(2.0) * float(clearest.light[0] @ luminance) * rise / clearest.level
            light, level = (day.light[0], day.level) if clipped else (beam * sky.balance * gain, kept * gain)
            return (
                _finite(held, "light beside its sun", lambda: float(light @ luminance) * rise / level)
                .filter_with(lambda ratio: ratio <= limit, lambda ratio: Fault.of(Reason.OUTSIDE, sky.file, f"{ratio:.1f}", member=f"a sun up to {limit:.1f} times its sky"))
                .map(lambda _: cls._outdoors(sun, light, level, held))
            )

        def read(picture: SkyPicture) -> Outcome[Self]:
            glow = picture.glow
            alone = msgspec.structs.replace(sky, sun=msgspec.structs.replace(glow, azimuth=sky.sun.azimuth), bearing=glow.azimuth, level=picture.level(sky.brightest))
            return picture.sun(1.0 if clipped else 20.0).map(lambda found: lit(picture, *found)).default_with(lambda: Ok(cls(color_strength=1.0, lights=(), sky=alone)))

        return sky.picture(config).bind(read)

    @classmethod
    def _outdoors(cls, sun: Angle, beam: NDArray[numpy.float64], level: float, sky: Sky, /) -> Self:
        """Returns the rig of a sun, by lux of each primary on a card facing it, and of a sky, by lux on a level one."""
        facing = float(beam @ BT709_RGB_TO_XYZ[1])
        illuminance, (red, green, blue) = facing * math.sin(sun.elevation) + level, (beam / facing).tolist()
        lamp = Light(emitter=Sun(), azimuth=sun.azimuth, elevation=sun.elevation, size=math.radians(0.53), stops=math.log2(facing / illuminance), color=(red, green, blue))
        return cls(illuminance=illuminance, color_strength=1.0, lights=(lamp,), sky=msgspec.structs.replace(sky, stops=math.log2(level / illuminance)))

    # --- [ANGLES]

    @property
    def outdoors(self) -> bool:
        """Whether its sky has a horizon, which lies level however a camera tilts."""
        return self.sky is not None and not (isinstance(self.sky, OvercastSky) and self.sky.horizon == 1.0)

    def turned(self, angle: float, /) -> Self:
        """Turns the lamps, cards and sky about the target's vertical, toward the camera's right."""
        sky = self.sky if self.sky is None or self.sky.sun is None else msgspec.structs.replace(self.sky, sun=self.sky.sun.turned(angle))
        return msgspec.structs.replace(self, lights=tuple(light.turned(angle) for light in self.lights), cards=tuple(card.turned(angle) for card in self.cards), sky=sky)

    def mirrored(self, view: Angle, /) -> Self:
        """Stands the first light where a level surface mirrors it into a view: a lamp there alone, a sun at the light of its new height, and a photographed sky turned, as its height is fixed."""
        seen, others = view.turned(math.pi), self.lights[1:]
        match self.sky:
            case ClearSky(haze=haze, altitude=altitude):
                day = self.daylight(max(seen.elevation, 0.0), azimuth=seen.azimuth, haze=haze, altitude=altitude)
                return msgspec.structs.replace(self, illuminance=day.illuminance, lights=(*day.lights[: len(self.lights)], *others), sky=day.sky)
            case PhotographedSky(sun=sun):
                return self.turned(seen.azimuth - sun.azimuth)
            case _:
                first = (msgspec.structs.replace(light, azimuth=seen.azimuth, elevation=seen.elevation) for light in self.lights[:1])
                return msgspec.structs.replace(self, lights=(*first, *others))

    def same_angles(self, other: Self, /, *, within: float = math.radians(5.0)) -> bool:
        """Whether both rigs light a target from the same sides, their lamps taken in order and photographed skies of one file alone."""

        def stood(rig: Rig) -> tuple[str | None, tuple[tuple[float, float, float], ...]]:
            sky = rig.sky or OvercastSky()
            return sky.file, tuple(angle.direction for angle in (*rig.lights, sky.sun) if angle is not None)

        (file, own), (other_file, held) = stood(self), stood(other)
        return file == other_file and len(own) == len(held) and all(math.sumprod(first, second) >= math.cos(within) for first, second in zip(own, held, strict=True))

    # --- [EXPOSURE]

    @property
    def exposure(self) -> float:
        """Stops of camera exposure that show a white card at the metered lux as one."""
        return math.log2(math.pi * LUMENS_PER_WATT / self.illuminance)

    def irradiance(self, light: Light, /) -> Outcome[float]:
        """Returns the watts per square meter a lamp puts on a card facing it, refusing a lamp edge-on to the metered card."""
        facing = 1.0 if self.meter is None else abs(math.sumprod(self.meter.direction, light.direction))
        lit = Ok(facing).filter_with(lambda held: held > sys.float_info.epsilon, partial(Fault.of, Reason.OUTSIDE, light, member="an angle that lights the metered card"))
        return lit.bind(lambda held: _finite(light, "watts per square meter", lambda: self.illuminance / LUMENS_PER_WATT * math.exp2(light.stops) / held))

    # --- [PLACEMENT]

    def place(self, radius: float, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR, gel: Rgb = (1.0, 1.0, 1.0)) -> Outcome[PlacedRig]:
        """Places the rig around a target of a radius in meters, the colors of its lamps and sky graded in the working space and then seen through a gel."""
        colors = numpy.asarray([held.color for held in (*self.lights, self.sky) if held is not None], dtype=numpy.float64).reshape(-1, 3)

        def graded(weights: NDArray[numpy.float64]) -> Outcome[tuple[Rgb, ...]]:
            mixed = 1.0 - min(self.color_strength, 1.0) * (1.0 - colors)
            gray = (mixed @ weights)[:, None]
            saturated = gray + (mixed - gray) * max(self.color_strength, 1.0) * self.color_saturation
            return converted_value(tuple[Rgb, ...], self, (numpy.maximum(saturated, 0.0) * gel).tolist())

        def shown(sky: Sky) -> Outcome[PlacedSky | None]:
            read = sky.picture(config).map(lambda picture: picture.level(sky.brightest)) if isinstance(sky, PhotographedSky) and sky.level is None else Ok(sky.level or 0.0)
            strength = read.bind(lambda level: _finite(sky, "world radiance", lambda: self.illuminance / LUMENS_PER_WATT * math.exp2(sky.stops) / level))
            return strength.map(lambda watts: PlacedSky(sky=sky, strength=watts))

        def placed(tints: tuple[Rgb, ...], _: float) -> Outcome[PlacedRig]:
            tinted = tuple(msgspec.structs.replace(light, color=tint) for light, tint in zip(self.lights, tints))
            lamps = accumulated(self.irradiance(light).map(lambda watts, light=light: PlacedLight(light=light, distance=self.distance * radius, irradiance=watts)) for light in tinted)
            dome: Outcome[PlacedSky | None] = Ok(None) if self.sky is None else shown(msgspec.structs.replace(self.sky, color=tints[-1]))
            return combined(lamps, dome).map(lambda lights, sky: PlacedRig(radius=radius, lights=lights, cards=self.cards, sky=sky))

        reach = _finite(self, "meters", lambda: max((self.distance, *(card.distance for card in self.cards))) * radius)
        return combined(luma(config, working).bind(graded), reach).bind(placed)


class Matched(Case, frozen=True, kw_only=True):
    """Rig whose lamps and sky follow the light in a picture, up to `count` lamps in the order the rig states them.

    A picture tells where its lights stood, their color and their stops against the key. `rig` states what it does not: what stands in each role, how wide it is and how tight its grid,
    and stops over those of the picture. Cards keep their angle to the key. A role or a sky the rig leaves out stays out, and a lamp in a role no picture tells, such as a top light, stands as stated.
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
            level, (across, up) = math.log2(peak(reading.key)), reading.direction
            key = Angle(azimuth=across * math.pi / 2.0, elevation=up * math.pi / 2.0)
            found: dict[LightRole, tuple[tuple[Angle, float, NDArray[numpy.float64]], ...]] = {
                LightRole.KEY: ((key, 0.0, reading.key),),
                LightRole.FILL: ((Angle(azimuth=-key.azimuth), 0.0 if self.keeps_fill else -reading.contrast, reading.fill),),
                LightRole.RIM: tuple((key.turned(math.pi), stops, color) for color in reading.rim.to_list() for stops in reading.backlight.to_list()),
                LightRole.ACCENT: tuple(
                    (Angle(azimuth=(x - 0.5) * math.pi, elevation=(y - 0.5) * math.pi), math.log2(peak(swatch.color)) - level, swatch.color)
                    for swatch in reading.palette[1:]
                    for x, y in (swatch.position,)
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


def _finite(subject: object, unit: str, value: Callable[[], float], /) -> Outcome[float]:
    """Returns a number float64 holds, or a fault over the subject that asks for more."""
    refused = partial(Fault.of, Reason.OUTSIDE, subject, member=f"finite {unit}")
    return catch(numpy.errstate(divide="raise", over="raise", invalid="raise")(value), exception=ArithmeticError)().map_error(refused).filter_with(math.isfinite, refused)


# --- [LOOKS]


def _shining(row: Mapping[str, Any], /, **own: object) -> dict[str, Any]:
    return {**row, "color": row["gel"]["color"], "temperature": row["temperature"] or None, **own}


def _light(row: Mapping[str, Any], /) -> Light:
    bulb = Point if math.isclose(row["beam"], math.tau, abs_tol=1e-6) else Spot
    kind = {"sun": Sun, "bulb": bulb}.get(row["emitter"], Area)
    outline = {"rectangle": "RECTANGLE"}.get(row["emitter"], "ELLIPSE")
    return msgspec.convert(_shining(row, emitter={**row, "kind": kind.__name__, "shape": outline, "spread": min(row["beam"], math.pi)}), Light)


def _rig(row: Mapping[str, Any], /) -> Rig:
    stated = row["sky"]
    sky = _shining(stated, kind=OvercastSky.__name__, stops=math.log2(stated["level"])) if stated["level"] else None
    return msgspec.convert({**row, "color_strength": 1.0, "lights": tuple(map(_light, row["lamps"])), "sky": sky}, Rig)


def _matched(row: Mapping[str, Any], /) -> Matched:
    return msgspec.convert({**row, "rig": msgspec.structs.replace(_rig(row["rig"]), color_strength=row["color_strength"]), "keeps_fill": bool(row["keeps_fill"])}, Matched)


# --- [COMPOSITION] ----------------------------------------------------------------------

_LOOKS: Final[Mapping[str, Mapping[str, Any]]] = {**LOOKS, **LIGHT_RIGS}

RIGS: Final[Mapping[str, Rig | Matched]] = MappingProxyType(
    named_looks("imaging_studio_rig", _rig, _LOOKS) | named_looks("imaging_studio_day", lambda day: Rig.daylight(**day), _LOOKS) | named_looks("imaging_rig_match", _matched, _LOOKS)
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUMENS_PER_WATT", "RIGS", "Matched", "PlacedLight", "PlacedRig", "PlacedSky", "Rig"]
