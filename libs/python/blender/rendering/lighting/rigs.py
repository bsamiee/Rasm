"""Light rigs placed about target by delivered irradiance, Blender 5.4 physical light controls, and scene-linear reference synthesis."""

from enum import IntEnum
from functools import partial
import math
import sys
from types import MappingProxyType
from typing import Annotated, Final, Self

from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.analysis.lighting import LightingReading
from rasm.imaging.analysis.metering import Samples
from rasm.imaging.color.colorimetry import Rgb
from rasm.imaging.color.processors import luma, processor
from rasm.imaging.files.buffers import applied
from rasm.imaging.geometry.units import Bearing, Inclination
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.fields import Case, Finite, NonNegative, Positive, Unit

from ..errors import RenderReason

# --- [TYPES] ----------------------------------------------------------------------------

type Emitter = Point | Spot | Disk | Sun
type Layout = Arranged | Matched
type Distance = Annotated[float, msgspec.Meta(gt=1.0, le=sys.float_info.max)]
type Diameter = Annotated[float, msgspec.Meta(ge=0.0, le=math.pi)]
type Spread = Annotated[float, msgspec.Meta(gt=0.0, le=math.pi)]


class LightRole(IntEnum):
    """Light role in rig."""

    KEY = 1
    FILL = 2
    RIM = 3
    SKY = 4
    ACCENT = 5


# --- [MODELS] ---------------------------------------------------------------------------

# --- [EMITTERS]


class Point(Case, frozen=True, kw_only=True):
    """Sphere light emitting in every direction."""


class Spot(Case, frozen=True, kw_only=True):
    """Sphere light with beam limited to cone."""

    cone: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=math.pi)] = math.pi / 4.0
    blend: Unit = 0.15


class Disk(Case, frozen=True, kw_only=True):
    """Disk area light facing target with native Blender 5.4 beam `spread` in radians."""

    spread: Spread = math.pi


class Sun(Case, frozen=True, kw_only=True):
    """Distant light at uniform irradiance."""


# --- [LIGHTS]


class Light(msgspec.Struct, frozen=True, kw_only=True):
    """Rig light with irradiance offset, Blender 5.4 exposure/normalize controls, blackbody temperature, and optional IES profile."""

    role: LightRole = LightRole.KEY
    emitter: Emitter = Disk()
    azimuth: Bearing = 0.0
    elevation: Inclination = 0.0
    stops: Finite = 0.0
    exposure: Finite = 0.0
    normalize: bool = True
    size: Diameter = 2.0 * math.asin(0.2)
    color: Rgb = (1.0, 1.0, 1.0)
    temperature: Positive | None = None
    ies_profile: str | None = None

    @property
    def use_temperature(self) -> bool:
        """Whether blackbody temperature drives the light color."""
        return self.temperature is not None

    @property
    def direction(self) -> tuple[float, float, float]:
        """Unit vector toward light over right, up, and back."""
        horizontal = math.cos(self.elevation)
        return horizontal * math.sin(self.azimuth), math.sin(self.elevation), horizontal * math.cos(self.azimuth)

    @property
    def extent(self) -> float:
        """Sine of half angle light subtends at target center."""
        return math.sin(self.size / 2.0)


class AmbientLight(msgspec.Struct, frozen=True, kw_only=True):
    """World light color and irradiance offset."""

    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0


class Arranged(Case, frozen=True, kw_only=True):
    """Lights and world light as stated."""

    lights: tuple[Light, ...] = (Light(),)
    ambient: AmbientLight | None = None


class Matched(Case, frozen=True, kw_only=True):
    """Lights derived from reference reading."""

    count: Annotated[int, msgspec.Meta(ge=1, le=8)] = 3
    key: Emitter = Disk()
    softness: NonNegative = 1.0
    fill_size: Diameter = math.radians(44.0)
    fill: Finite | None = None
    rim: Finite | None = 0.0
    ambient: Finite | None = 0.0
    tint: Rgb = (1.0, 1.0, 1.0)

    def arranged(self, reading: LightingReading) -> Outcome[Arranged]:
        """Derives key, fill, rim, accent, and world lights up to count."""

        def peak(color: NDArray[numpy.float64]) -> float:
            return max(float(color.max()), Samples.floor)

        def filtered(color: NDArray[numpy.float64]) -> tuple[float, float, float]:
            values = color * self.tint / peak(color)
            return values.item(0), values.item(1), values.item(2)

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def lit() -> Arranged:
            hardness = reading.hardness
            match hardness:
                case closed if closed <= 0.0:
                    return Arranged(lights=(), ambient=AmbientLight(color=filtered(reading.key)))
            azimuth, elevation = (component * math.pi / 2.0 for component in reading.direction)
            contrast = max(0.0, reading.contrast)
            scale = max(hardness, contrast)
            size = 2.0 * math.atan2(self.softness * (contrast / scale), hardness / scale)
            key = Light(emitter=self.key, azimuth=azimuth, elevation=elevation, size=size, color=filtered(reading.key))
            fill = Light(role=LightRole.FILL, azimuth=-azimuth, stops=self.fill if self.fill is not None else -reading.contrast, size=self.fill_size, color=filtered(reading.fill))
            rim = option.of_optional(self.rim).bind(
                lambda offset: reading.rim.map2(
                    lambda color, backlight: Light(
                        role=LightRole.RIM, azimuth=math.remainder(azimuth + math.pi, math.tau), elevation=elevation, stops=backlight + offset, size=size, color=filtered(color)
                    ),
                    reading.backlight,
                )
            )
            accents = (
                Light(
                    role=LightRole.ACCENT,
                    azimuth=(2.0 * swatch.position[0] - 1.0) * math.pi / 2.0,
                    elevation=(2.0 * swatch.position[1] - 1.0) * math.pi / 2.0,
                    stops=math.log2(peak(swatch.color)) - math.log2(peak(reading.key)),
                    size=size,
                    color=filtered(swatch.color),
                )
                for swatch in reading.palette[1:]
            )
            return Arranged(
                lights=(key, fill, *rim.to_list(), *accents)[: self.count],
                ambient=option
                .of_optional(self.ambient)
                .map(lambda offset: AmbientLight(color=filtered(reading.ambient), stops=math.log2(peak(reading.ambient)) - math.log2(peak(reading.key)) + offset))
                .to_optional(),
            )

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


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
            case Disk() | Point() | Spot() as emitter:
                coefficient = math.pi if isinstance(emitter, Disk) else math.tau * 2.0
                return scaled((coefficient, self.reach, self.reach, 1.0 + self.light.extent**2, self.irradiance))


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
        blend = min(self.color_strength, 1.0)

        def transform(weights: list[float]) -> PyOpenColorIO.GroupTransform:
            return PyOpenColorIO.GroupTransform([
                PyOpenColorIO.MatrixTransform.Fit(newMin=[1.0 - blend] * 3 + [0.0]),
                PyOpenColorIO.MatrixTransform.Sat(max(self.color_strength, 1.0) * self.color_saturation, weights),
                PyOpenColorIO.RangeTransform(minInValue=0.0, minOutValue=0.0),
            ])

        def placed(arranged: Arranged, built: PyOpenColorIO.Processor, reach: float) -> Outcome[Option[PlacedRig]]:
            ambient = option.of_optional(arranged.ambient)
            colors = tuple(light.color for light in (*arranged.lights, *ambient.to_list()))
            graded = applied(built.getDefaultCPUProcessor(), numpy.asarray(colors, dtype=numpy.float32).reshape(-1, 3))

            def assembled(colors: tuple[Rgb, ...]) -> Outcome[Option[PlacedRig]]:
                return combined(
                    lambda lights, background: Some(PlacedRig(lights=lights, background=background)),
                    accumulated(
                        scaled((self.irradiance,), light.stops).map(lambda value: PlacedLight(light=msgspec.structs.replace(light, color=color), reach=reach, irradiance=value))
                        for light, color in zip(arranged.lights, colors)
                    ),
                    ambient.map(lambda world: scaled((self.irradiance, 1.0 / math.pi), world.stops).map(lambda strength: Some(Background(color=colors[-1], strength=strength)))).default_value(
                        Ok(NOTHING)
                    ),
                )

            return catch(msgspec.convert, exception=msgspec.ValidationError)(graded.tolist(), type=tuple[Rgb, ...]).map_error(partial(Fault.of, Reason.FAILED, colors)).bind(assembled)

        return self.arranged(reading).bind(
            lambda arranged: arranged.map(
                lambda layout: joined(partial(placed, layout), luma(config).bind(lambda weights: processor(config, transform(weights.tolist()))), scaled((self.distance, radius)))
            ).default_value(Ok(NOTHING))
        )

    @classmethod
    def measured(cls, key: Fixture, /, *others: Fixture) -> Self:
        """Returns arranged rig of measured lights at the irradiance `key` delivers."""
        return cls(
            irradiance=key.irradiance,
            layout=Arranged(
                lights=tuple(
                    Light(
                        role=fixture.role,
                        azimuth=math.atan2(fixture.offset[0], -fixture.offset[1]),
                        elevation=math.atan2(fixture.offset[2], math.hypot(*fixture.offset[:2])),
                        size=2.0 * math.asin(fixture.side / (2.0 * fixture.distance)),
                        stops=math.log2(fixture.irradiance / key.irradiance),
                        temperature=fixture.temperature,
                    )
                    for fixture in (key, *others)
                )
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def scaled(factors: tuple[float, ...], stops: float = 0.0) -> Outcome[float]:
    """Returns product times 2**stops as float, overflow as `RenderReason.OVERFLOW` fault."""

    @catch(exception=OverflowError)
    def product() -> float:
        fraction, exponent = math.modf(stops)
        mantissas, powers = zip(*(math.frexp(value) for value in factors), (1.0, 0), strict=True)
        return math.ldexp(math.prod(mantissas) * math.exp2(fraction), sum(powers) + int(exponent))

    return product().map_error(partial(Fault.of, RenderReason.OVERFLOW, f"{factors} x 2^{stops}", member="float64 scaling"))


# --- [TABLES] ---------------------------------------------------------------------------

RIGS: Final = MappingProxyType({
    "Three-Point": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(1.6, -1.6, 0.30), watts=250.0, side=0.6, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(-1.6, -1.2, -0.10), watts=90.0, side=1.5, temperature=6500.0),
        Fixture(role=LightRole.RIM, offset=(0.5, 1.6, 0.80), watts=400.0, side=0.4, temperature=5000.0),
    ),
    "Hard Low Key": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(2.0, -1.0, 0.40), watts=450.0, side=0.4, temperature=4500.0),
        Fixture(role=LightRole.FILL, offset=(-1.5, -1.0, -0.20), watts=25.0, side=1.0, temperature=7000.0),
        Fixture(role=LightRole.RIM, offset=(-0.4, 1.5, 0.80), watts=200.0, side=0.3, temperature=4200.0),
    ),
    "Side Key": Rig.measured(Fixture(role=LightRole.KEY, offset=(2.4, -0.6, 1.00), watts=550.0, side=0.3, temperature=4200.0)),
    "Soft High Key": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(1.2, -2.0, 0.50), watts=300.0, side=2.0, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(-1.2, -2.0, 0.50), watts=250.0, side=2.0, temperature=5500.0),
        Fixture(role=LightRole.SKY, offset=(0.0, 0.0, 2.20), watts=180.0, side=1.5, temperature=5500.0),
    ),
    "Rim Only": Rig.measured(Fixture(role=LightRole.RIM, offset=(0.0, 1.5, 1.20), watts=600.0, side=0.5, temperature=5000.0)),
    "Glamour": Rig.measured(
        Fixture(role=LightRole.KEY, offset=(0.0, -1.6, 1.40), watts=350.0, side=0.7, temperature=5500.0),
        Fixture(role=LightRole.FILL, offset=(0.0, -1.0, -0.40), watts=80.0, side=1.5, temperature=6000.0),
    ),
    "Auto": Rig(),
    "Portrait": Rig(distance=2.4, layout=Matched(softness=1.1, tint=(1.0, 0.97, 0.92))),
    "Rembrandt": Rig(color_strength=0.9, distance=2.4, layout=Matched(key=Spot(), softness=0.9, rim=math.log2(0.8), fill=math.log2(0.12), tint=(1.0, 0.95, 0.85))),
    "Butterfly": Rig(color_strength=0.8, distance=2.3, layout=Matched(softness=1.3, rim=math.log2(0.6), fill=math.log2(0.45), tint=(1.0, 0.97, 0.95))),
    "Loop": Rig(distance=2.4, layout=Matched(softness=1.1, rim=math.log2(0.7), fill=math.log2(0.3), tint=(1.0, 0.96, 0.9))),
    "Split": Rig(color_strength=0.9, distance=2.4, layout=Matched(softness=0.8, rim=math.log2(0.5), fill=math.log2(0.08), tint=(1.0, 0.98, 0.95))),
    "Clamshell": Rig(color_strength=0.7, distance=2.2, layout=Matched(softness=2.2, rim=None, fill=math.log2(0.85), tint=(1.0, 0.97, 0.96))),
    "Beauty": Rig(color_strength=0.75, distance=2.2, layout=Matched(softness=2.4, rim=math.log2(0.5), fill=math.log2(0.8), tint=(1.0, 0.96, 0.95))),
    "Cinematic": Rig(color_strength=1.0, distance=2.6, layout=Matched(key=Spot(), softness=0.7, rim=math.log2(1.5), fill=math.log2(0.15), tint=(1.05, 0.95, 0.85))),
    "Dramatic": Rig(color_strength=0.9, layout=Matched(key=Spot(), softness=0.45, rim=math.log2(0.8), fill=math.log2(0.05), tint=(1.0, 0.98, 0.92))),
    "Film Noir": Rig(color_strength=0.95, layout=Matched(key=Spot(), softness=0.4, rim=math.log2(1.2), fill=math.log2(0.03), tint=(0.98, 0.99, 1.0))),
    "Low Key": Rig(color_strength=0.9, layout=Matched(key=Spot(), softness=0.6, rim=math.log2(0.6), fill=math.log2(0.05), tint=(1.0, 0.97, 0.92))),
    "High Key": Rig(color_strength=0.55, distance=2.8, layout=Matched(softness=2.6, rim=None, fill=math.log2(0.9))),
    "Studio": Rig(color_strength=0.6, distance=2.8, layout=Matched(softness=2.2, rim=None, fill=math.log2(0.7))),
    "Product": Rig(color_strength=0.6, distance=2.7, layout=Matched(softness=2.0, rim=None, fill=math.log2(0.6))),
    "Soft Even": Rig(color_strength=0.5, distance=3.0, layout=Matched(softness=3.0, rim=None, fill=math.log2(0.95))),
    "Rim / Hair": Rig(layout=Matched(rim=math.log2(2.0), fill=math.log2(0.3), tint=(1.0, 0.98, 0.95))),
    "Backlight": Rig(color_strength=0.9, distance=2.7, layout=Matched(softness=1.2, rim=None, fill=math.log2(0.25), tint=(1.0, 0.97, 0.9))),
    "Outdoor": Rig(distance=3.0, layout=Matched(key=Sun(), rim=None, fill=math.log2(0.4), tint=(1.0, 0.97, 0.9))),
    "Sunset": Rig(color_strength=1.0, distance=3.0, layout=Matched(key=Sun(), rim=None, fill=math.log2(0.35), tint=(1.1, 0.82, 0.55))),
    "Twilight": Rig(color_strength=0.9, distance=2.9, layout=Matched(softness=1.6, rim=None, fill=math.log2(0.6), tint=(0.7, 0.8, 1.05))),
    "Neon": Rig(color_strength=1.0, layout=Matched(rim=math.log2(1.4), fill=math.log2(0.4))),
    "Candlelight": Rig(color_strength=1.0, distance=2.4, layout=Matched(key=Point(), softness=1.4, rim=None, fill=math.log2(0.5), tint=(1.12, 0.72, 0.42))),
    "Moonlight": Rig(color_strength=0.95, distance=3.0, layout=Matched(key=Sun(), softness=1.2, rim=None, fill=math.log2(0.3), tint=(0.6, 0.72, 1.05))),
    "Underlight": Rig(color_strength=0.9, distance=2.4, layout=Matched(key=Spot(), softness=0.9, rim=None, fill=math.log2(0.15), tint=(1.0, 0.95, 0.9))),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS", "AmbientLight", "Arranged", "Background", "Disk", "Emitter", "Layout", "Light", "LightRole", "Matched", "PlacedLight", "PlacedRig", "Point", "Rig", "Spot", "Sun"]
