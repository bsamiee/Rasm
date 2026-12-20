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
from rasm.lighting.rigs.emitters import Disk, Light, LightRole, Point, Spot, Sun
from rasm.lighting.rigs.layouts import Arranged, Layout, Matched
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import luma, processor
from rasm.rasters.files.buffers import applied
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.fields import NonNegative, Positive

# --- [TYPES] ---------------------------------------------------------------------------

type Distance = Annotated[float, msgspec.Meta(gt=1.0, le=sys.float_info.max)]


# --- [MODELS] --------------------------------------------------------------------------


class PlacedLight(msgspec.Struct, frozen=True, kw_only=True):
    """Light at target distance with delivered irradiance."""

    light: Light
    reach: Positive
    irradiance: NonNegative

    @property
    def location(self) -> tuple[float, float, float]:
        """Position in meters over target right, up, and back."""
        right, up, back = self.light.direction
        return self.reach * right, self.reach * up, self.reach * back

    @property
    def radius(self) -> float:
        """Light sphere radius in meters."""
        return self.reach * self.light.extent

    @property
    def power(self) -> Outcome[float]:
        """Base radiant watts, or watts per square meter for sun, before `light.exposure`."""
        match self.light.emitter:
            case Sun():
                return Ok(self.irradiance)
            case Disk():
                solid_angle = math.pi
            case Point() | Spot():
                solid_angle = math.tau * 2.0
        return scaled((solid_angle, self.reach, self.reach, 1.0 + self.light.extent**2, self.irradiance))


class Background(msgspec.Struct, frozen=True, kw_only=True):
    """Uniform world radiance."""

    color: Rgb
    strength: NonNegative


class PlacedRig(msgspec.Struct, frozen=True, kw_only=True):
    """Lights placed about target sphere with world."""

    lights: tuple[PlacedLight, ...]
    background: Option[Background]


class Fixture(msgspec.Struct, frozen=True, kw_only=True):
    """Measured light: role, offset from target in meters, radiant watts, emitter side in meters, and color temperature in kelvin."""

    role: LightRole
    offset: tuple[float, float, float]
    watts: float
    side: float
    temperature: float

    @property
    def distance(self) -> float:
        """Meters from target."""
        return math.hypot(*self.offset)

    @property
    def irradiance(self) -> float:
        """Watts per square meter delivered at target."""
        return self.watts / (math.pi * (self.distance**2 + (self.side / 2.0) ** 2))


class Rig(msgspec.Struct, frozen=True, kw_only=True):
    """Lights about target at key irradiance."""

    irradiance: NonNegative = math.pi
    distance: Distance = 2.5
    color_strength: NonNegative = 0.85
    color_saturation: NonNegative = 1.0
    layout: Layout = Matched()

    def arranged(self, reading: Option[LightingReading]) -> Outcome[Option[Arranged]]:
        """Returns stated layout, or matched layout when reading exists."""
        match self.layout:
            case Arranged() as arranged:
                return Ok(Some(arranged))
            case Matched() as matched:
                return reading.map(lambda found: matched.arranged(found).map(Some)).default_value(Ok(NOTHING))

    def placements(self, config: PyOpenColorIO.Config, radius: float, reading: Option[LightingReading]) -> Outcome[Option[PlacedRig]]:
        """Places rig with graded colors, `NOTHING` for matched layout without reading."""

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
            return joined(partial(self._placed, layout), luma(config).bind(grade), scaled((self.distance, radius))).map(Some)

        return self.arranged(reading).bind(lambda arranged: arranged.map(placed).default_value(Ok(NOTHING)))

    def _placed(self, layout: Arranged, built: PyOpenColorIO.Processor, reach: float) -> Outcome[PlacedRig]:
        ambient = option.of_optional(layout.ambient)
        colors = tuple(light.color for light in (*layout.lights, *ambient.to_list()))
        graded = applied(built.getDefaultCPUProcessor(), numpy.asarray(colors, dtype=numpy.float32).reshape(-1, 3))

        def placed(values: tuple[Rgb, ...]) -> Outcome[PlacedRig]:
            lights = accumulated(
                scaled((self.irradiance,), light.stops).map(lambda delivered: PlacedLight(light=msgspec.structs.replace(light, color=color), reach=reach, irradiance=delivered))
                for light, color in zip(layout.lights, values)
            )
            background = ambient.map(lambda world: scaled((self.irradiance, 1.0 / math.pi), world.stops).map(lambda strength: Some(Background(color=values[-1], strength=strength))))
            return combined(lambda emitters, world: PlacedRig(lights=emitters, background=world), lights, background.default_value(Ok(NOTHING)))

        return catch(msgspec.convert, exception=msgspec.ValidationError)(graded.tolist(), type=tuple[Rgb, ...]).map_error(partial(Fault.of, Reason.FAILED, colors)).bind(placed)

    @classmethod
    def measured(cls, key: Fixture, /, *others: Fixture) -> Self:
        """Returns arranged rig of measured lights at the irradiance `key` delivers."""
        irradiance = key.irradiance
        return cls(
            irradiance=irradiance,
            layout=Arranged(
                lights=tuple(
                    Light(
                        role=fixture.role,
                        azimuth=math.atan2(fixture.offset[0], -fixture.offset[1]),
                        elevation=math.atan2(fixture.offset[2], math.hypot(*fixture.offset[:2])),
                        size=2.0 * math.asin(fixture.side / (2.0 * fixture.distance)),
                        stops=math.log2(fixture.irradiance / irradiance),
                        temperature=fixture.temperature,
                    )
                    for fixture in (key, *others)
                )
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def scaled(factors: tuple[float, ...], stops: float = 0.0) -> Outcome[float]:
    """Scales a product by exposure stops without overflowing intermediate factors."""

    @catch(exception=OverflowError)
    def product() -> float:
        fraction, exponent = math.modf(stops)
        mantissas, powers = zip(*(math.frexp(value) for value in factors), (1.0, 0), strict=True)
        return math.ldexp(math.prod(mantissas) * math.exp2(fraction), sum(powers) + int(exponent))

    return product().map_error(partial(Fault.of, LightingReason.OVERFLOW, f"{factors} x 2^{stops}", member="float64 scaling"))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Background", "Fixture", "PlacedLight", "PlacedRig", "Rig"]
