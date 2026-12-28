"""Irradiance, color grading and placement around a subject."""

from functools import partial
import math
import sys
from typing import Annotated, Self

from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from rasm.lighting.errors import LightingReason

from rasm.lighting.rigs.emitters import Disk, Emitter, Light, LightRole, Point, Spot, Sun
from rasm.lighting.rigs.layouts import Arranged, Layout, Matched
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import luma, processor, WorkingSpace
from rasm.rasters.files.buffers import applied
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Finite, NonNegative, Positive

# --- [TYPES] ----------------------------------------------------------------------------

type Distance = Annotated[float, msgspec.Meta(gt=1.0, le=sys.float_info.max)]


class PlacedLight(msgspec.Struct, frozen=True, kw_only=True):
    """Light at target distance with delivered irradiance."""

    light: Light
    reach: Positive
    irradiance: NonNegative
    physical_radius: NonNegative | None = None

    @classmethod
    def from_power(cls, light: Light, reach: float, power: float, /, *, physical_radius: float | None = None) -> Outcome[Self]:
        """Places a light of known base power in watts, or irradiance for the sun."""
        return _scaled((power,), denominator=_power_factors(light.emitter, reach, light.extent, physical_radius)).map(
            lambda irradiance: cls(light=light, reach=reach, irradiance=irradiance, physical_radius=physical_radius)
        )

    @property
    def location(self) -> tuple[float, float, float]:
        """Position in meters over target right, up, and back."""
        right, up, back = self.light.direction
        return self.reach * right, self.reach * up, self.reach * back

    @property
    def radius(self) -> float:
        """Emitter radius in meters."""
        return self.reach * self.light.extent if self.physical_radius is None else self.physical_radius

    @property
    def power(self) -> Outcome[float]:
        """Base radiant watts, or watts per square meter for sun, before `light.exposure`."""
        return _scaled((self.irradiance, *_power_factors(self.light.emitter, self.reach, self.light.extent, self.physical_radius)))


class Background(msgspec.Struct, frozen=True, kw_only=True):
    """Uniform world radiance."""

    color: Rgb
    strength: NonNegative


class PlacedRig(msgspec.Struct, frozen=True, kw_only=True):
    """Lights placed about target sphere with world."""

    lights: tuple[PlacedLight, ...]
    background: Option[Background]


class Fixture(msgspec.Struct, frozen=True, kw_only=True):
    """Measured emitter with right, front and up offsets in meters and temperature in kelvin."""

    role: LightRole
    offset: tuple[Finite, Finite, Finite]
    watts: NonNegative
    side: NonNegative
    temperature: Positive | None = None
    emitter: Emitter = Disk()

    @property
    def distance(self) -> float:
        """Distance to the target in meters."""
        return math.hypot(*self.offset)

    @property
    def irradiance(self) -> float:
        """Watts per square meter at the target."""
        return _product((self.watts,), denominator=_power_factors(self.emitter, self.distance, 0.0, self.side / 2.0))

    def placed(self) -> Outcome[PlacedLight]:
        """Places the measured emitter at its actual size and distance."""
        reach = self.distance
        radius = self.side / 2.0
        size = 2.0 * math.atan2(radius, reach) if isinstance(self.emitter, Disk) else None
        return PlacedLight.from_power(self.light(size=size), reach, self.watts, physical_radius=radius)

    def light(self, *, stops: float = 0.0, size: float | None = None) -> Light:
        """Convert measured offsets to a rig direction and angular diameter."""
        right, front, up = self.offset
        diameter = 2.0 * math.asin(min(1.0, (self.side / 2.0) / self.distance)) if size is None else size
        return Light(
            role=self.role, emitter=self.emitter, azimuth=math.atan2(right, -front), elevation=math.atan2(up, math.hypot(right, front)), size=diameter, temperature=self.temperature, stops=stops
        )


class Rig(msgspec.Struct, frozen=True, kw_only=True):
    """Lights about target at key irradiance."""

    irradiance: NonNegative = math.pi
    distance: Distance = 2.5
    color_strength: NonNegative = 0.85
    color_saturation: NonNegative = 1.0
    layout: Layout = Matched()

    @classmethod
    def measured(cls, key: Fixture, /, *others: Fixture) -> Self:
        """Returns arranged rig of measured lights at the irradiance `key` delivers."""
        irradiance = key.irradiance
        key_stops = math.log2(irradiance)
        return cls(irradiance=irradiance, layout=Arranged(lights=(key.light(), *(fixture.light(stops=math.log2(fixture.irradiance) - key_stops) for fixture in others))))

    def arranged(self, reading: Option[LightingReading]) -> Outcome[Option[Arranged]]:
        """Returns stated layout, or matched layout when reading exists."""
        match self.layout:
            case Arranged() as arranged:
                return Ok(Some(arranged))
            case Matched() as matched:
                return reading.map(lambda found: matched.arranged(found).map(Some)).default_value(Ok(NOTHING))

    def placements(self, config: PyOpenColorIO.Config, radius: float, reading: Option[LightingReading], *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Option[PlacedRig]]:
        """Places a rig graded in the working color space, when a matched layout has a reading."""

        def grade(weights: NDArray[numpy.float64]) -> Outcome[PyOpenColorIO.Processor]:
            return processor(
                config,
                PyOpenColorIO.GroupTransform([
                    PyOpenColorIO.MatrixTransform.Fit(newMin=[max(0.0, 1.0 - self.color_strength)] * 3 + [0.0]),
                    PyOpenColorIO.MatrixTransform.Sat(max(self.color_strength, 1.0) * self.color_saturation, weights.tolist()),
                    PyOpenColorIO.RangeTransform(minInValue=0.0, minOutValue=0.0),
                ]),
            )

        def placed(layout: Arranged) -> Outcome[Option[PlacedRig]]:
            return combined(luma(config, working).bind(grade), _scaled((self.distance, radius))).bind(partial(self._placed, layout)).map(Some)

        return self.arranged(reading).bind(lambda arranged: arranged.map(placed).default_value(Ok(NOTHING)))

    def _placed(self, layout: Arranged, built: PyOpenColorIO.Processor, reach: float) -> Outcome[PlacedRig]:
        ambient = option.of_optional(layout.ambient)
        colors = tuple(light.color for light in (*layout.lights, *ambient.to_list()))
        graded = applied(built.getDefaultCPUProcessor(), numpy.asarray(colors, dtype=numpy.float32).reshape(-1, 3))

        def placed(values: tuple[Rgb, ...]) -> Outcome[PlacedRig]:
            lights = accumulated(
                _scaled((self.irradiance,), light.stops).map(lambda delivered: PlacedLight(light=msgspec.structs.replace(light, color=color), reach=reach, irradiance=delivered))
                for light, color in zip(layout.lights, values)
            )
            background = ambient.map(lambda world: _scaled((self.irradiance, 1.0 / math.pi), world.stops).map(lambda strength: Some(Background(color=values[-1], strength=strength))))
            return combined(lights, background.default_value(Ok(NOTHING))).map(lambda emitters, world: PlacedRig(lights=emitters, background=world))

        return catch(msgspec.convert, exception=msgspec.ValidationError)(graded.tolist(), type=tuple[Rgb, ...]).map_error(partial(Fault.of, Reason.FAILED, colors)).bind(placed)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _power_factors(emitter: Emitter, reach: float, extent: float, radius: float | None) -> tuple[float, ...]:
    match emitter:
        case Sun():
            return ()
        case Disk():
            solid_angle = math.pi
        case Point() | Spot():
            solid_angle = 4.0 * math.pi
    if radius is None:
        return solid_angle, reach, reach, 1.0 + extent**2
    scale = max(reach, radius)
    return solid_angle, scale, scale, 1.0 + (min(reach, radius) / scale) ** 2


def _product(factors: tuple[float, ...], stops: float = 0.0, *, denominator: tuple[float, ...] = ()) -> float:
    fraction, exponent = math.modf(stops)
    mantissas, powers = zip(*map(math.frexp, (*factors, *denominator)), (1.0, 0), strict=True)
    split = len(factors)
    mantissa = math.prod(mantissas[:split]) / math.prod(mantissas[split:])
    return math.ldexp(mantissa * math.exp2(fraction), sum(powers[:split]) - sum(powers[split:]) + int(exponent))


def _scaled(factors: tuple[float, ...], stops: float = 0.0, *, denominator: tuple[float, ...] = ()) -> Outcome[float]:
    return catch(_product, exception=OverflowError)(factors, stops, denominator=denominator).map_error(
        partial(Fault.of, LightingReason.OVERFLOW, (factors, stops, denominator), member="float64 scaling")
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Background", "Fixture", "PlacedLight", "PlacedRig", "Rig"]
