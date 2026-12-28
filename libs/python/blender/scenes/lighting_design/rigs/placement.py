"""Rigs in lux and stops, and their placement around a target in meters and watts."""

from collections.abc import Callable
from functools import partial
import math
from pathlib import Path
import sys
from typing import Annotated, Final, Self

from expression import Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.lighting_design.rigs.emitters import Angle, Area, Card, Emitter, Light, LightRole, Radii, Sun
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, ClearSky, Haze, OvercastSky, PhotographedSky, Projection, Sky, SkyPicture
from rasm.rasters.camera.panoramas import Equirectangular
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.rasters.color.processors import luma, processor, WorkingSpace
from rasm.rasters.files.buffers import applied
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

LUMENS_PER_WATT: Final = 683.0

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PLACED]


class PlacedLight(msgspec.Struct, frozen=True, kw_only=True):
    """Lamp at meters from the target with the watts per square meter it puts on a card facing it."""

    light: Light
    distance: Positive
    irradiance: NonNegative

    @property
    def power(self) -> Outcome[float]:
        """Radiant watts before the lamp's stops, or watts per square meter for a sun."""
        return _finite(self.light, "watts", lambda: self.irradiance * math.exp2(-self.light.stops) * self.light.flux(self.distance))


class PlacedCard(msgspec.Struct, frozen=True, kw_only=True):
    """Card at meters from the target."""

    card: Card
    distance: Positive


class PlacedSky(msgspec.Struct, frozen=True, kw_only=True):
    """Sky with what the light it states by direction is multiplied by for watts per square meter and steradian."""

    sky: Sky
    strength: NonNegative


class PlacedRig(msgspec.Struct, frozen=True, kw_only=True):
    """Lamps, cards and sky around a target."""

    lights: tuple[PlacedLight, ...] = ()
    cards: tuple[PlacedCard, ...] = ()
    sky: PlacedSky | None = None


# --- [RIGS]


class Fixture(msgspec.Struct, frozen=True, kw_only=True):
    """Lamp measured on set: its meters to the camera's right, away from it and up from the target, its width in meters and its radiant watts."""

    role: LightRole
    offset: tuple[Finite, Finite, Finite]
    power: Positive
    width: NonNegative
    temperature: Positive | None = None
    emitter: Emitter = Area()

    def placed(self) -> Outcome[PlacedLight]:
        """Places the lamp where and as bright as it was measured, by its angle and the angular diameter its width spans, refusing one at the target itself."""
        right, away, up = self.offset
        distance = math.hypot(*self.offset)

        def standing(ratio: float) -> Outcome[PlacedLight]:
            half = math.atan(ratio) if isinstance(self.emitter, Area) else math.asin(min(1.0, ratio))
            light = Light(role=self.role, emitter=self.emitter, azimuth=math.atan2(right, -away), elevation=math.atan2(up, math.hypot(right, away)), size=2.0 * half, temperature=self.temperature)
            return _finite(light, "watts per square meter", lambda: self.power / light.flux(distance)).map(lambda delivered: PlacedLight(light=light, distance=distance, irradiance=delivered))

        return _finite(self, "size seen from the target", lambda: self.width / 2.0 / distance).bind(standing)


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
    def measured(cls, key: Fixture, /, *others: Fixture) -> Outcome[Self]:
        """Returns the rig of measured lamps at the lux the key delivers, every other lamp in stops against it."""

        def stated(placed: tuple[PlacedLight, ...]) -> Self:
            delivered = placed[0].irradiance
            return cls(illuminance=delivered * LUMENS_PER_WATT, lights=tuple(msgspec.structs.replace(held.light, stops=math.log2(held.irradiance / delivered)) for held in placed))

        return accumulated(fixture.placed() for fixture in (key, *others)).map(stated)

    @classmethod
    def daylight(cls, elevation: Annotated[float, msgspec.Meta(ge=0.0, le=math.pi / 2.0)], *, azimuth: float = 0.0, haze: Haze = CLEAR_HAZE, altitude: float = 0.0) -> Self:
        """Returns the sun at a height with the clear sky that comes with it, at the lux photometers read of both together on level ground.

        Args:
            elevation: Height of the sun above the horizon in radians.
            azimuth: Its angle from the camera's side toward the camera's right.
            haze: Optical depth of dust and mist straight up, which takes light from the sun and gives most of it to the sky.
            altitude: Meters above the sea, where thinner air does the opposite.
        """
        sky = ClearSky(sun=Angle(azimuth=azimuth, elevation=elevation), haze=haze, altitude=altitude)
        beam, dome = sky.light
        return cls._outdoors(sky.sun, beam, float(dome @ BT709_RGB_TO_XYZ[1]), sky)

    @classmethod
    def photographed(
        cls,
        path: Path | str,
        config: PyOpenColorIO.Config,
        /,
        *,
        white_balance: float | None = None,
        clipped: bool = False,
        haze: Haze = CLEAR_HAZE,
        altitude: float = 0.0,
        projection: Projection | None = None,
    ) -> Outcome[Self]:
        """Reads a panorama as a sky with its brightest light at the camera's side. A sun in it becomes a lamp and leaves the picture.

        Args:
            path: Panorama with its horizon level.
            config: Color configuration naming its color space.
            white_balance: Temperature in kelvin it was developed at, whose color its light gets back.
            clipped: Whether its sun is up and brighter than the file holds. The lamp then takes the light and color measured under such a haze.
            haze: Optical depth of the haze that day, for a clipped sun and for the lux of both.
            altitude: Meters above the sea it was taken at.
            projection: Way the picture maps the sphere, equirectangular when left out.

        Returns:
            Rig at the lux of a clear day at the height of the sun, or a sky alone for a picture that shows none. An `OUTSIDE` fault holds the ratio of a sun brighter than the clearest air allows.
        """
        sky, luminance = PhotographedSky(file=str(path), white_balance=white_balance, projection=projection or Equirectangular()), BT709_RGB_TO_XYZ[1]

        def bearing(way: Angle) -> float:
            return math.remainder(math.pi - way.azimuth, math.tau)

        def lit(picture: SkyPicture, way: Angle, beam: NDArray[numpy.float64], brightest: float) -> Outcome[Self]:
            sun, kept, rise = Angle(elevation=way.elevation), picture.level(brightest), math.sin(way.elevation)
            held = msgspec.structs.replace(sky, bearing=bearing(way), brightest=brightest, level=kept)
            day, clearest = (ClearSky(sun=sun, haze=depth, altitude=altitude).light for depth in (haze, 0.0))
            (sunlight, skylight), (most, least) = (day @ luminance).tolist(), (clearest @ luminance).tolist()
            gain, limit = (sunlight * rise + skylight) / (float(beam @ picture.weights) * rise + kept), math.sqrt(2.0) * most * rise / least
            light, level = (day[0], skylight) if clipped else (beam * sky.balance * gain, kept * gain)
            return (
                _finite(held, "light beside its sun", lambda: float(light @ luminance) * rise / level)
                .filter_with(lambda ratio: ratio <= limit, lambda ratio: Fault.of(Reason.OUTSIDE, path, f"{ratio:.1f}", member=f"a sun up to {limit:.1f} times its sky"))
                .map(lambda _: cls._outdoors(sun, light, level, held))
            )

        def read(picture: SkyPicture) -> Outcome[Self]:
            alone = msgspec.structs.replace(sky, bearing=bearing(picture.glow), level=picture.level(None))
            return picture.sun(1.0 if clipped else 20.0).map(lambda found: lit(picture, *found)).default_with(lambda: Ok(cls(color_strength=1.0, lights=(), sky=alone)))

        return sky.picture(config).bind(read)

    @classmethod
    def _outdoors(cls, sun: Angle, beam: NDArray[numpy.float64], level: float, sky: Sky, /) -> Self:
        """Returns the rig of a sun, by lux of each primary on a card facing it, and of a sky, by lux on a level one."""
        facing = float(beam @ BT709_RGB_TO_XYZ[1])
        illuminance = facing * math.sin(sun.elevation) + level
        red, green, blue = (beam / facing).tolist()
        lamp = Light(emitter=Sun(), azimuth=sun.azimuth, elevation=sun.elevation, size=math.radians(0.53), stops=math.log2(facing / illuminance), color=(red, green, blue))
        return cls(illuminance=illuminance, color_strength=1.0, lights=(lamp,), sky=msgspec.structs.replace(sky, stops=math.log2(level / illuminance)))

    # --- [ANGLES]

    @property
    def outdoors(self) -> bool:
        """Whether its sky has a horizon, which lies level however a camera tilts."""
        match self.sky:
            case None | OvercastSky(horizon=1.0):
                return False
            case _:
                return True

    def turned(self, angle: float, /) -> Self:
        """Turns the lamps, cards and sky about the target's vertical, toward the camera's right."""

        def swung(sky: Sky | None) -> Sky | None:
            match sky:
                case ClearSky(sun=sun):
                    return msgspec.structs.replace(sky, sun=sun.turned(angle))
                case PhotographedSky(azimuth=azimuth):
                    return msgspec.structs.replace(sky, azimuth=math.remainder(azimuth + angle, math.tau))
                case _:
                    return sky

        return msgspec.structs.replace(self, lights=tuple(light.turned(angle) for light in self.lights), cards=tuple(card.turned(angle) for card in self.cards), sky=swung(self.sky))

    def mirrored(self, view: Angle, /) -> Self:
        """Stands the first light where a level surface mirrors it into a view: a lamp there alone, a sun at the light of its new height, and a photographed sky turned, as its height is fixed."""
        seen = view.turned(math.pi)
        match self.sky:
            case ClearSky(haze=haze, altitude=altitude):
                day = self.daylight(max(seen.elevation, 0.0), azimuth=seen.azimuth, haze=haze, altitude=altitude)
                return msgspec.structs.replace(self, illuminance=day.illuminance, lights=day.lights, sky=day.sky)
            case PhotographedSky(azimuth=azimuth):
                return self.turned(seen.azimuth - azimuth)
            case _:
                first = (msgspec.structs.replace(light, azimuth=seen.azimuth, elevation=seen.elevation) for light in self.lights[:1])
                return msgspec.structs.replace(self, lights=(*first, *self.lights[1:]))

    def same_angles(self, other: Self, /, *, within: float = math.radians(5.0)) -> bool:
        """Whether both rigs light a target from the same sides, their lamps taken in order and photographed skies of one file alone."""
        skies = tuple(rig.sky or OvercastSky() for rig in (self, other))
        own, held = ((*(light.direction for light in rig.lights), *sky.directions) for rig, sky in zip((self, other), skies, strict=True))
        return skies[0].file == skies[1].file and len(own) == len(held) and all(math.sumprod(first, second) >= math.cos(within) for first, second in zip(own, held, strict=True))

    # --- [EXPOSURE]

    @property
    def exposure(self) -> float:
        """Stops of camera exposure that show a white card at the metered lux as one."""
        return math.log2(math.pi * LUMENS_PER_WATT / self.illuminance)

    def irradiance(self, light: Light, /) -> Outcome[float]:
        """Returns the watts per square meter a lamp puts on a card facing it, refusing a lamp edge-on to the metered card."""
        facing = 1.0 if self.meter is None else abs(math.sumprod(self.meter.direction, light.direction))
        return (
            Ok(facing)
            .filter_with(lambda held: held > sys.float_info.epsilon, partial(Fault.of, Reason.OUTSIDE, light, member="an angle that lights the metered card"))
            .bind(lambda held: _finite(light, "watts per square meter", lambda: self.illuminance / LUMENS_PER_WATT * math.exp2(light.stops) / held))
        )

    # --- [PLACEMENT]

    def place(self, radius: float, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR, gel: Rgb = (1.0, 1.0, 1.0)) -> Outcome[PlacedRig]:
        """Places the rig around a target of a radius in meters, the colors of its lamps and sky graded in the working space and then seen through a gel."""
        sky = self.sky
        colors = numpy.asarray((*(light.color for light in self.lights), *(() if sky is None else (sky.color,))), dtype=numpy.float32).reshape(-1, 3)

        def graded(weights: NDArray[numpy.float64]) -> Outcome[tuple[Rgb, ...]]:
            grade = PyOpenColorIO.GroupTransform([
                PyOpenColorIO.MatrixTransform.Fit(newMin=[max(0.0, 1.0 - self.color_strength)] * 3 + [0.0]),
                PyOpenColorIO.MatrixTransform.Sat(max(self.color_strength, 1.0) * self.color_saturation, weights.tolist()),
                PyOpenColorIO.RangeTransform(minInValue=0.0, minOutValue=0.0),
                PyOpenColorIO.MatrixTransform.Scale([*gel, 1.0]),
            ])
            return processor(config, grade).bind(
                lambda built: catch(msgspec.convert, exception=msgspec.ValidationError)(applied(built.getDefaultCPUProcessor(), colors).tolist(), type=tuple[Rgb, ...]).map_error(
                    partial(Fault.of, Reason.FAILED, self)
                )
            )

        def meters(radii: float) -> Outcome[float]:
            return _finite(self, "meters", lambda: radii * radius)

        def leveled(stated: Sky) -> Outcome[Sky]:
            match stated:
                case PhotographedSky(level=None, brightest=brightest):
                    return stated.picture(config).map(lambda picture: msgspec.structs.replace(stated, level=picture.level(brightest)))
                case _:
                    return Ok(stated)

        def lit(held: Sky, tint: Rgb) -> Outcome[PlacedSky]:
            strength = _finite(held, "world radiance", lambda: self.illuminance / LUMENS_PER_WATT * math.exp2(held.stops) / (held.level or 0.0))
            return strength.map(lambda watts: PlacedSky(sky=msgspec.structs.replace(held, color=tint), strength=watts))

        def placed(tints: tuple[Rgb, ...], distance: float, cards: tuple[PlacedCard, ...]) -> Outcome[PlacedRig]:
            lights = accumulated(
                self.irradiance(light).map(lambda irradiance: PlacedLight(light=msgspec.structs.replace(light, color=tint), distance=distance, irradiance=irradiance))
                for light, tint in zip(self.lights, tints)
            )
            dome: Outcome[PlacedSky | None] = Ok(None) if sky is None else leveled(sky).bind(lambda held: lit(held, tints[-1]))
            return combined(lights, dome).map(lambda lamps, held: PlacedRig(lights=lamps, cards=cards, sky=held))

        cards = accumulated(meters(card.distance).map(lambda distance: PlacedCard(card=card, distance=distance)) for card in self.cards)
        return combined(luma(config, working).bind(graded), meters(self.distance), cards).bind(placed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _finite(subject: object, unit: str, value: Callable[[], float], /) -> Outcome[float]:
    """Returns a number float64 holds, or a fault over the subject that asks for more."""
    refused = partial(Fault.of, Reason.OUTSIDE, subject, member=f"finite {unit}")
    return catch(numpy.errstate(divide="raise", over="raise", invalid="raise")(value), exception=ArithmeticError)().map_error(refused).filter_with(math.isfinite, refused)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUMENS_PER_WATT", "Fixture", "PlacedCard", "PlacedLight", "PlacedRig", "PlacedSky", "Rig"]
