"""Rigs in lux and stops, those that follow the light in a picture, and their placement around a target in meters and watts."""

from collections.abc import Callable, Iterable
from functools import partial
from itertools import islice
import math
import sys
from typing import Annotated, Final, Literal, Self

from expression import Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray
import PyOpenColorIO

from rasm.lighting_design.rigs.emitters import Angle, Area, Card, Distance, Emitter, Light, LightRole, Point, Radii, Spot, Sun
from rasm.lighting_design.rigs.skies import CLEAR_HAZE, ClearSky, Haze, OvercastSky, PhotographedSky, RoomSky, Sky, SkyPicture
from rasm.lighting_design.rigs.stated import shining, StatedLamp, StatedRig
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb
from rasm.rasters.color.processors import luma, WorkingSpace
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Count, NonNegative, Positive, Unit
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

BACKLIT: Final = math.log2(1.35)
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
        """Places a lamp by its offset from the rig center in meters to the right, away and up, its radiant watts and its meters across. Refuses one at its target."""
        x, y, z = offset
        a, b, c = light.target or (0.0, 0.0, 0.0)
        right, up, back = x - a, z - b, -y - c
        distance = math.hypot(right, up, back)

        def seen(ratio: float) -> Outcome[Self]:
            angle, half = Angle.toward(right, up, back), math.atan(ratio) if isinstance(light.emitter, Area) else math.asin(min(1.0, ratio))
            lamp = msgspec.structs.replace(light, azimuth=angle.azimuth, elevation=angle.elevation, size=2.0 * half)
            return _finite(lamp, "watts per square meter", lambda: power / lamp.flux(distance)).map(lambda delivered: cls(light=lamp, distance=distance, irradiance=delivered))

        return _finite(light, "size seen from the target", lambda: width / 2.0 / distance).bind(seen)

    @property
    def location(self) -> tuple[float, float, float]:
        """Meters to the right, up and back from the center of the rig."""
        right, up, back = self.light.location(self.distance)
        x, y, z = self.light.target or (0.0, 0.0, 0.0)
        return right + x, up + y, back + z

    @property
    def power(self) -> Outcome[float]:
        """Radiant watts before the lamp's stops, or watts per square meter for a sun."""
        return _finite(self.light, "watts", lambda: self.irradiance * math.exp2(-self.light.stops) * self.light.flux(self.distance))


class PlacedRig(msgspec.Struct, frozen=True, kw_only=True):
    """Lamps, cards and sky around a target of a radius in meters, which the distance of a card counts. `strength` makes the light the sky states by direction watts per square meter and steradian."""

    radius: Positive
    lights: tuple[PlacedLight, ...] = ()
    cards: tuple[Card, ...] = ()
    sky: Sky | None = None
    strength: NonNegative = 0.0


# --- [RIGS]


class Rig(Case, frozen=True, kw_only=True):
    """Lamps, sky and cards around a target, `distance` radii of it away. A lamp of zero stops puts `illuminance` lux on a card facing it, or on one facing the `meter` angle."""

    illuminance: Positive = math.pi * LUMENS_PER_WATT
    meter: Angle | None = None
    distance: Radii = 2.5
    color_strength: NonNegative = 0.85
    color_saturation: NonNegative = 1.0
    lights: tuple[Light, ...] = (Light(),)
    sky: Sky | None = None
    cards: tuple[Card, ...] = ()

    @staticmethod
    def of(stated: StatedRig, /) -> "Rig":
        """Returns a rig in the form every host saves, with its lamps for the slope and the rim of its picture."""
        (level, _), sky = stated.open, stated.sky
        if not level:
            around = _room(stated)
        elif sky.kind == "clear":
            held, color = sky.clear, _level_color(sky.temperature, sky.gel.color)
            around = msgspec.structs.replace(held, sun=held.sun.turned(0.0, side=stated.side), stops=math.log2(level), color=color, ground=sky.ground, sunlit=sky.sun / sky.level)
        else:
            around = OvercastSky(horizon=sky.horizon, ground=_ground(stated), stops=math.log2(level), color=_gel_color(sky.temperature, sky.gel.color), temperature=sky.temperature or None)
        return _standing(stated, (*stated.lit, *stated.beside), around)

    @classmethod
    def measured(cls, key: PlacedLight, /, *others: PlacedLight) -> Self:
        """Keeps the measured distances in meters and the key's lux, with every other lamp in stops against it."""
        lamps = tuple(msgspec.structs.replace(held.light, distance=Distance(held.distance), stops=math.log2(held.irradiance / key.irradiance)) for held in (key, *others))
        return cls(illuminance=key.irradiance * LUMENS_PER_WATT, lights=lamps, color_strength=1.0)

    @classmethod
    def daylight(cls, elevation: Annotated[float, msgspec.Meta(ge=0.0, le=math.pi / 2.0)], *, azimuth: float = 0.0, haze: Haze = CLEAR_HAZE, altitude: float = 0.0) -> Self:
        """Returns the sun at a height with the clear sky that comes with it, at the lux photometers read of both together on level ground."""
        sky = ClearSky(sun=Angle(azimuth=azimuth, elevation=elevation), haze=haze, altitude=altitude)
        return cls._outdoors(sky.sun, sky.light[0], sky.level, sky)

    @classmethod
    def photographed(cls, sky: PhotographedSky, config: PyOpenColorIO.Config, /, *, clipped: bool = False, haze: Haze = CLEAR_HAZE, altitude: float = 0.0) -> Outcome[Self]:
        """Returns a panorama as a rig: its brightest light at the azimuth it states, a sun in it as a lamp the picture no longer shows, both at the lux of a clear day at the height of that sun.

        A `clipped` sun is up and brighter than the file holds, so its lamp takes the light and color measured in such a haze and at such an altitude in meters. An `OUTSIDE` fault holds the ratio of a sun brighter than the clearest air allows.
        """

        def lit(picture: SkyPicture, way: Angle, beam: NDArray[numpy.float64], brightest: float) -> Outcome[Self]:
            sun, kept, rise, luminance = msgspec.structs.replace(way, azimuth=sky.sun.azimuth), picture.level(brightest), math.sin(way.elevation), BT709_RGB_TO_XYZ[1]
            held = msgspec.structs.replace(sky, sun=sun, bearing=way.azimuth, brightest=brightest, level=kept)
            day, clearest = (ClearSky(sun=sun, haze=depth, altitude=altitude) for depth in (haze, 0.0))
            gain = (float(day.light[0] @ luminance) * rise + day.level) / (float(beam @ picture.weights) * rise + kept)
            limit = math.sqrt(2.0) * float(clearest.light[0] @ luminance) * rise / clearest.level
            light, level = (day.light[0], day.level) if clipped else (beam * sky.balance * gain, kept * gain)
            over = _finite(held, "light beside its sun", lambda: float(light @ luminance) * rise / level)
            allowed = over.filter_with(lambda ratio: ratio <= limit, lambda ratio: Fault.of(Reason.OUTSIDE, sky.file, f"{ratio:.1f}", member=f"a sun up to {limit:.1f} times its sky"))
            return allowed.map(lambda _: cls._outdoors(sun, light, level, held))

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
        match self.sky:
            case None | OvercastSky(horizon=1.0, ground=None):
                return False
            case _:
                return True

    def turned(self, angle: float, /, *, side: Literal[-1, 1] = 1) -> Self:
        """Turns the lamps, cards and sky about the target's vertical, toward the camera's right, from their places on the other side of the camera at a `side` of -1."""
        match self.sky:
            case ClearSky(sun=sun) | PhotographedSky(sun=sun) as open_sky:
                sky: Sky | None = msgspec.structs.replace(open_sky, sun=sun.turned(angle, side=side))
            case RoomSky(turn=turn) as room:
                sky = msgspec.structs.replace(room, turn=math.remainder(turn + angle, math.tau))
            case still:
                sky = still
        lights, cards = tuple(light.turned(angle, side=side) for light in self.lights), tuple(card.turned(angle, side=side) for card in self.cards)
        return msgspec.structs.replace(self, lights=lights, cards=cards, sky=sky)

    def mirrored(self, view: Angle, /) -> Self:
        """Stands the first light where a level surface mirrors it into a view: a lamp there alone, a sun at the light of its new height, and a photographed sky turned, as its height is fixed."""
        seen, others = view.turned(math.pi), self.lights[1:]
        match self.sky:
            case ClearSky() as held:
                sky = msgspec.structs.replace(held, sun=Angle(azimuth=seen.azimuth, elevation=max(seen.elevation, 0.0)), sunlit=float(bool(self.lights)))
                day = self._outdoors(sky.sun, sky.light[0], sky.level, sky)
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
            front = Angle(azimuth=sky.turn) if isinstance(sky, RoomSky) and sky.room.softbox_width else sky.sun
            return sky.file, tuple(angle.direction for angle in (*rig.lights, front) if angle is not None)

        (file, own), (other_file, held) = stood(self), stood(other)
        return file == other_file and len(own) == len(held) and all(math.sumprod(first, second) >= math.cos(within) for first, second in zip(own, held, strict=True))

    # --- [EXPOSURE]

    @property
    def exposure(self) -> float:
        """Stops of camera exposure that show a white card at the metered lux as one."""
        return math.log2(math.pi * LUMENS_PER_WATT / self.illuminance)

    def place(self, radius: float, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR, gel: Rgb = (1.0, 1.0, 1.0)) -> Outcome[PlacedRig]:
        """Places the rig around a target of a radius in meters, the colors of its lamps and sky graded in the working space and then seen through a gel. Refuses a lamp edge-on to the metered card."""
        colors = numpy.asarray([held.color for held in (*self.lights, self.sky) if held is not None], dtype=numpy.float64).reshape(-1, 3)

        def graded(weights: NDArray[numpy.float64]) -> Outcome[tuple[Rgb, ...]]:
            mixed = 1.0 - min(self.color_strength, 1.0) * (1.0 - colors)
            gray = (mixed @ weights)[:, None]
            saturated = gray + (mixed - gray) * max(self.color_strength, 1.0) * self.color_saturation
            return converted_value(tuple[Rgb, ...], self, (numpy.maximum(saturated, 0.0) * gel).tolist())

        def lit(light: Light, distance: float) -> Outcome[PlacedLight]:
            facing = Ok(1.0 if self.meter is None else abs(math.sumprod(self.meter.direction, light.direction)))
            metered = facing.filter_with(lambda share: share > sys.float_info.epsilon, partial(Fault.of, Reason.OUTSIDE, light, member="an angle that lights the metered card"))
            watts = metered.bind(lambda share: _finite(light, "watts per square meter", lambda: self.illuminance / LUMENS_PER_WATT * math.exp2(light.stops) / share))
            return watts.map(lambda irradiance: PlacedLight(light=light, distance=distance, irradiance=irradiance))

        def shown(sky: Sky) -> Outcome[float]:
            read = sky.picture(config).map(lambda picture: picture.level(sky.brightest)) if isinstance(sky, PhotographedSky) and sky.level is None else Ok(sky.level or 0.0)
            return read.bind(lambda level: _finite(sky, "world radiance", lambda: self.illuminance / LUMENS_PER_WATT * math.exp2(sky.stops) / level))

        distances = tuple(light.distance.meters if isinstance(light.distance, Distance) else (light.distance or self.distance) * radius for light in self.lights)

        def placed(tints: tuple[Rgb, ...], _: float) -> Outcome[PlacedRig]:
            lamps = accumulated(lit(msgspec.structs.replace(light, color=tint), distance) for light, tint, distance in zip(self.lights, tints, distances))
            sky = None if self.sky is None else msgspec.structs.replace(self.sky, color=tints[-1])
            strength = Ok(0.0) if sky is None else shown(sky)
            return combined(lamps, strength).map(lambda lights, watts: PlacedRig(radius=radius, lights=lights, cards=self.cards, sky=sky, strength=watts))

        reach = _finite(self, "meters", lambda: max((self.distance * radius, *distances, *(card.distance * radius for card in self.cards))))
        return combined(luma(config, working).bind(graded), reach).bind(placed)


class Matched(Case, frozen=True, kw_only=True):
    """Rig whose lamps and sky follow the light in a picture, up to `count` lamps: those in a role of the rig in its order, then one for each further color.

    A picture tells where its lights stood, their color and their stops against the key. `rig` states the rest: what stands in each role, how wide and far away it is, and how many stops over the backlight its rim is. What it leaves out stays out.
    Cards keep their angle to the key, and a lamp from above stands as stated. A further color comes from a lamp like that of the accent, or of the rim. `keeps_fill` is how far the fill stays at its own stops under the key, whatever the contrast of the picture.
    """

    rig: Rig = Rig(lights=(Light(size=KEY_SIZE), Light(role=LightRole.FILL, size=math.radians(44.0)), Light(role=LightRole.RIM, size=KEY_SIZE)), sky=OvercastSky(horizon=1.0))
    count: Count = 3
    keeps_fill: Unit = 0.0
    tint: Rgb = (1.0, 1.0, 1.0)

    @classmethod
    def of(cls, stated: StatedRig, /) -> Self:
        """Returns how a rig in the form every host saves follows a picture. The sun of its day is the key where no lamp is one."""
        keyed = any(lamp.role is LightRole.KEY for lamp in stated.lamps)
        lamps = stated.lit[len(stated.lit) - len(stated.lamps) if keyed else 0 :]
        rig = _standing(stated, lamps, OvercastSky(horizon=stated.sky.horizon, ground=_ground(stated)) if stated.sky.level else _room(stated))
        return cls(rig=msgspec.structs.replace(rig, color_strength=1.0 - stated.keeps_color), keeps_fill=stated.keeps_fill, tint=stated.tint if any(stated.tint) else (1.0, 1.0, 1.0))

    def arrange(self, reading: LightingReading) -> Outcome[Rig]:
        """Returns the rig with the lamps and sky a reading of the picture gives, a sky alone where the picture has no direction of light."""
        stood = {light.role: light for light in reversed(self.rig.lights)}
        base = stood[LightRole.KEY].stops if LightRole.KEY in stood else 0.0
        key = Angle(azimuth=reading.direction[0] * math.pi / 2.0, elevation=reading.direction[1] * math.pi / 2.0)

        def luminance(color: NDArray[numpy.float64]) -> float:
            return max(float(color @ BT709_RGB_TO_XYZ[1]), Samples.floor)

        def filtered(color: NDArray[numpy.float64]) -> Rgb:
            """Returns the color of a light through the tint, its luminance 1 as its stops alone say how bright it is."""
            mixed = 1.0 - self.rig.color_strength * (1.0 - color / max(float(color.max()), Samples.floor) * self.tint)
            return _level_color(0.0, numpy.maximum(mixed, 0.0))

        def follow(light: Light, angle: Angle, stops: float, color: NDArray[numpy.float64]) -> Light:
            return msgspec.structs.replace(light, azimuth=angle.azimuth, elevation=angle.elevation, stops=stops, color=filtered(color), temperature=None)

        def standing(light: Light) -> tuple[Light, ...]:
            stops = light.stops - base
            match light.role:
                case LightRole.KEY:
                    return (follow(light, key, 0.0, reading.key),)
                case LightRole.FILL:
                    return (follow(light, Angle(azimuth=-key.azimuth), self.keeps_fill * stops - (1.0 - self.keeps_fill) * reading.contrast, reading.fill),)
                case LightRole.RIM:
                    behind = reading.backlight.filter(lambda over: over >= BACKLIT).to_list()
                    return tuple(follow(light, key.turned(math.pi), stops + over, color) for color in reading.rim.to_list() for over in behind)
                case LightRole.TOP:
                    return (msgspec.structs.replace(light, stops=stops),)
                case LightRole.ACCENT:
                    return ()

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def lit() -> Rig:
            if reading.hardness <= 0.0:
                return msgspec.structs.replace(self.rig, color_strength=1.0, lights=(), sky=OvercastSky(horizon=1.0, color=filtered(reading.key)))
            level, sky = math.log2(luminance(reading.key)), self.rig.sky
            form = stood.get(LightRole.ACCENT, msgspec.structs.replace(stood.get(LightRole.RIM, Light(size=KEY_SIZE)), role=LightRole.ACCENT, stops=base))
            accents = (
                follow(
                    form,
                    Angle(azimuth=(swatch.position[0] - 0.5) * math.pi, elevation=(swatch.position[1] - 0.5) * math.pi),
                    form.stops - base + math.log2(luminance(swatch.color)) - level,
                    swatch.color,
                )
                for swatch in reading.palette[1:]
                if swatch.color.max() > 0.0
            )
            lights = (*(lamp for light in self.rig.lights for lamp in standing(light)), *accents)
            around = sky if sky is None or isinstance(sky, RoomSky) else msgspec.structs.replace(sky, color=filtered(reading.ambient), stops=math.log2(luminance(reading.ambient)) - level)
            turn = key.azimuth - (stood[LightRole.KEY].azimuth if LightRole.KEY in stood else 0.0)
            return msgspec.structs.replace(self.rig, color_strength=1.0, lights=tuple(islice(lights, self.count)), sky=around, cards=tuple(card.turned(turn) for card in self.rig.cards))

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _finite(subject: object, unit: str, value: Callable[[], float], /) -> Outcome[float]:
    """Returns a number float64 holds, or a fault over the subject that asks for more."""
    refused = partial(Fault.of, Reason.OUTSIDE, subject, member=f"finite {unit}")
    return catch(numpy.errstate(divide="raise", over="raise", invalid="raise")(value), exception=ArithmeticError)().map_error(refused).filter_with(math.isfinite, refused)


# --- [STATED]


def _standing(stated: StatedRig, lamps: Iterable[StatedLamp], sky: Sky | None, /) -> Rig:
    cards = (Card(azimuth=held.angle.azimuth, elevation=held.angle.elevation, distance=held.distance, size=min(held.size, math.pi), aspect=held.aspect, color=held.color) for held in stated.cards)
    return Rig(
        illuminance=stated.exposure[0] or Rig().illuminance,
        distance=stated.distance,
        color_strength=1.0,
        lights=tuple(map(_light, lamps)),
        sky=sky,
        cards=tuple(card.turned(0.0, side=stated.side) for card in cards),
    )


def _ground(stated: StatedRig, /) -> float | None:
    """Returns the share its ground gives back, nothing under an even sky that goes on below."""
    return None if (stated.sky.ground, stated.sky.horizon) == (1.0, 1.0) else stated.sky.ground


def _room(stated: StatedRig, /) -> RoomSky | None:
    return None if stated.room is None else RoomSky(room=stated.room)


def _level_color(temperature: float, gel: ArrayLike, /) -> Rgb:
    red, green, blue = map(float, shining(temperature, gel))
    return red, green, blue


def _gel_color(temperature: float, gel: ArrayLike, /) -> Rgb:
    """Returns the color of a gel by which a body of this temperature shines through it at a luminance of 1, as Blender keeps the two apart."""
    color = numpy.asarray(gel, dtype=numpy.float64)
    red, green, blue = map(float, color / (float(shining(temperature, (1.0, 1.0, 1.0)) * color @ BT709_RGB_TO_XYZ[1]) or 1.0))
    return red, green, blue


def _light(lamp: StatedLamp, /) -> Light:
    """Returns a lamp by the kind Blender has. A bulb with a cone is a disc that faces the target, whose light falls off the axis by one cosine more than that of a ball."""
    spread, way, focus = min(lamp.beam, math.pi), lamp.angle, max(lamp.focus, 0.0)
    match lamp.shape:
        case "distant":
            emitter: Emitter = Sun()
        case "sphere":
            emitter = Point() if lamp.beam > 0.9999 * math.tau else Spot(beam=spread, blend=lamp.blend, focus=1.0 + focus)
        case "ellipse" | "rectangle" | "tube":
            emitter = Area(shape="ELLIPSE" if lamp.shape == "ellipse" else "RECTANGLE", aspect=lamp.aspect, spread=spread, edge=lamp.edge, fade=lamp.fade, focus=focus)
    return Light(
        role=lamp.role,
        emitter=emitter,
        azimuth=way.azimuth,
        elevation=way.elevation,
        distance=lamp.distance or None,
        size=min(lamp.size, math.pi),
        stops=lamp.stops,
        color=_gel_color(lamp.temperature, lamp.gel.color),
        temperature=lamp.temperature or None,
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUMENS_PER_WATT", "Matched", "PlacedLight", "PlacedRig", "Rig"]
