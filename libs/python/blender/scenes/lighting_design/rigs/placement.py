"""Rigs in lux and stops, and their placement around a target in meters and watts."""

from collections.abc import Callable
from functools import partial
import math
import sys
from typing import Final, Self

from expression import Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.lighting_design.errors import LightingReason
from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Area, Card, Emitter, Light, LightRole, Radii
from rasm.rasters.color.colorimetry import Rgb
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

    @classmethod
    def from_power(cls, light: Light, distance: float, power: float, /) -> Outcome[Self]:
        """Places a lamp of known watts, or watts per square meter for a sun, before its stops."""
        return _finite(light, "watts per square meter", lambda: power * math.exp2(light.stops) / light.flux(distance)).map(lambda held: cls(light=light, distance=distance, irradiance=held))

    @property
    def location(self) -> tuple[float, float, float]:
        """Meters from the target to its right, up, and back toward the camera."""
        return self.light.location(self.distance)

    @property
    def width(self) -> float:
        """Meters across the lamp."""
        return self.light.width(self.distance)

    @property
    def power(self) -> Outcome[float]:
        """Radiant watts before the lamp's stops, or watts per square meter for a sun."""
        return _finite(self.light, "watts", lambda: self.irradiance * math.exp2(-self.light.stops) * self.light.flux(self.distance))


class PlacedCard(msgspec.Struct, frozen=True, kw_only=True):
    """Card at meters from the target."""

    card: Card
    distance: Positive

    @property
    def location(self) -> tuple[float, float, float]:
        """Meters from the target to its right, up, and back toward the camera."""
        return self.card.location(self.distance)

    @property
    def width(self) -> float:
        """Meters across the card."""
        return self.card.width(self.distance)


class Background(msgspec.Struct, frozen=True, kw_only=True):
    """Uniform world radiance."""

    color: Rgb
    temperature: Positive | None = None
    strength: NonNegative


class PlacedRig(msgspec.Struct, frozen=True, kw_only=True):
    """Lamps, cards and sky around a target of a radius in meters."""

    radius: Positive
    lights: tuple[PlacedLight, ...] = ()
    cards: tuple[PlacedCard, ...] = ()
    background: Background | None = None

    def filtered(self, gel: Rgb, /) -> Self:
        """Puts a color over every lamp and the sky, each primary multiplied by its own number."""

        def through(color: Rgb) -> Rgb:
            return color[0] * gel[0], color[1] * gel[1], color[2] * gel[2]

        lights = tuple(msgspec.structs.replace(held, light=msgspec.structs.replace(held.light, color=through(held.light.color))) for held in self.lights)
        sky = self.background
        return msgspec.structs.replace(self, lights=lights, background=None if sky is None else msgspec.structs.replace(sky, color=through(sky.color)))


# --- [RIGS]


class Fixture(msgspec.Struct, frozen=True, kw_only=True):
    """Lamp measured on set: its meters to the camera's right, away from it and up from the target, its width in meters and its radiant watts."""

    role: LightRole
    offset: tuple[Finite, Finite, Finite]
    power: NonNegative
    width: NonNegative
    temperature: Positive | None = None
    emitter: Emitter = Area()

    @property
    def distance(self) -> float:
        """Meters from the target."""
        return math.hypot(*self.offset)

    @property
    def light(self) -> Light:
        """Lamp by its angle and the angular diameter its width spans."""
        right, away, up = self.offset
        ratio = self.width / 2.0 / self.distance
        half = math.atan(ratio) if isinstance(self.emitter, Area) else math.asin(min(1.0, ratio))
        return Light(role=self.role, emitter=self.emitter, azimuth=math.atan2(right, -away), elevation=math.atan2(up, math.hypot(right, away)), size=2.0 * half, temperature=self.temperature)

    def placed(self) -> Outcome[PlacedLight]:
        """Places the lamp where and as bright as it was measured."""
        return PlacedLight.from_power(self.light, self.distance, self.power)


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
    ambient: AmbientLight | None = None
    cards: tuple[Card, ...] = ()

    @classmethod
    def measured(cls, key: Fixture, /, *others: Fixture) -> Self:
        """Returns the rig of measured lamps at the lux the key delivers, every other lamp in stops against it."""
        lights = tuple(fixture.light for fixture in (key, *others))
        delivered = tuple(fixture.power / light.flux(fixture.distance) for fixture, light in zip((key, *others), lights, strict=True))
        return cls(
            illuminance=delivered[0] * LUMENS_PER_WATT, lights=tuple(msgspec.structs.replace(light, stops=math.log2(share / delivered[0])) for light, share in zip(lights, delivered, strict=True))
        )

    # --- [ANGLES]

    def turned(self, angle: float, /) -> Self:
        """Turns the lamps and cards about the target's vertical, toward the camera's right."""
        return msgspec.structs.replace(self, lights=tuple(light.turned(angle) for light in self.lights), cards=tuple(card.turned(angle) for card in self.cards))

    def mirrored(self, view: Angle, /) -> Self:
        """Stands the first lamp where a level surface mirrors it into a view."""
        seen = view.turned(math.pi)
        return msgspec.structs.replace(self, lights=(*(msgspec.structs.replace(light, azimuth=seen.azimuth, elevation=seen.elevation) for light in self.lights[:1]), *self.lights[1:]))

    def same_angles(self, other: Self, /, *, within: float = math.radians(5.0)) -> bool:
        """Whether both rigs light a target from the same sides, their lamps taken in order."""
        return len(self.lights) == len(other.lights) and all(math.sumprod(own.direction, held.direction) >= math.cos(within) for own, held in zip(self.lights, other.lights, strict=True))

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

    def place(self, radius: float, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PlacedRig]:
        """Places the rig around a target of a radius in meters, with its colors graded in the working space."""
        sky = self.ambient
        colors = numpy.asarray((*(light.color for light in self.lights), *(() if sky is None else (sky.color,))), dtype=numpy.float32).reshape(-1, 3)

        def graded(weights: NDArray[numpy.float64]) -> Outcome[tuple[Rgb, ...]]:
            grade = PyOpenColorIO.GroupTransform([
                PyOpenColorIO.MatrixTransform.Fit(newMin=[max(0.0, 1.0 - self.color_strength)] * 3 + [0.0]),
                PyOpenColorIO.MatrixTransform.Sat(max(self.color_strength, 1.0) * self.color_saturation, weights.tolist()),
                PyOpenColorIO.RangeTransform(minInValue=0.0, minOutValue=0.0),
            ])
            return processor(config, grade).bind(
                lambda built: catch(msgspec.convert, exception=msgspec.ValidationError)(applied(built.getDefaultCPUProcessor(), colors).tolist(), type=tuple[Rgb, ...]).map_error(
                    partial(Fault.of, Reason.FAILED, self)
                )
            )

        def placed(held: tuple[Rgb, ...], distance: float, cards: tuple[PlacedCard, ...]) -> Outcome[PlacedRig]:
            lights = accumulated(
                self.irradiance(light).map(lambda irradiance: PlacedLight(light=msgspec.structs.replace(light, color=color), distance=distance, irradiance=irradiance))
                for light, color in zip(self.lights, held)
            )
            if sky is None:
                return lights.map(lambda lamps: PlacedRig(radius=radius, lights=lamps, cards=cards))
            strength = _finite(sky, "world radiance", lambda: self.illuminance / LUMENS_PER_WATT / math.pi * math.exp2(sky.stops))
            return combined(lights, strength).map(
                lambda lamps, radiance: PlacedRig(radius=radius, lights=lamps, cards=cards, background=Background(color=held[-1], temperature=sky.temperature, strength=radiance))
            )

        def standing(radii: float) -> Outcome[float]:
            return _finite(self, "meters", lambda: radii * radius)

        cards = accumulated(standing(card.distance).map(lambda meters: PlacedCard(card=card, distance=meters)) for card in self.cards)
        return combined(luma(config, working).bind(graded), standing(self.distance), cards).bind(placed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _finite(subject: object, unit: str, value: Callable[[], float], /) -> Outcome[float]:
    overflowed = partial(Fault.of, LightingReason.OVERFLOW, subject, member=unit)
    return catch(value, exception=ArithmeticError)().map_error(overflowed).filter_with(math.isfinite, overflowed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LUMENS_PER_WATT", "Background", "Fixture", "PlacedCard", "PlacedLight", "PlacedRig", "Rig"]
