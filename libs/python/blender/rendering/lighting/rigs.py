"""Light rigs placed about target by delivered irradiance, Blender 5.4 physical light controls, and scene-linear reference synthesis."""

from enum import Enum, IntEnum
from functools import partial
import math
import sys
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, override, Self

from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.analysis.lighting import LightingReading
from rasm.imaging.analysis.metering import Samples
from rasm.imaging.color.calibration import Colors
from rasm.imaging.color.colorimetry import Rgb
from rasm.imaging.color.processors import luma, processor
from rasm.imaging.files.buffers import applied
from rasm.imaging.geometry.units import Bearing, Inclination
from rasm.imaging.sampling.tiles import rng, Seed, SEED_BOUND
from rasm.records import accumulated, Case, combined, content_hash, Fault, Finite, joined, NonNegative, Outcome, Positive, Reason, Unit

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


class ReferenceFamily(IntEnum):
    """Lighting reference family."""

    SKY = 1
    STUDIO = 2
    PORTRAIT = 3
    CINEMATIC = 4
    ENVIRONMENT = 5


class ReferenceDistribution(IntEnum):
    """Seeded reference color and placement strategy."""

    BALANCED = 1
    VIVID = 2
    SOFT = 3


class Gel(Enum):
    """Lighting gel, valued by its scene-linear RGB tint."""

    WARM = (1.0, 0.78, 0.5)
    DEEP_WARM = (1.0, 0.58, 0.28)
    NEUTRAL = (1.0, 1.0, 1.0)
    COOL = (0.6, 0.72, 1.0)
    SKY = (0.5, 0.68, 1.0)
    MAGENTA = (1.0, 0.3, 0.85)
    CYAN = (0.2, 0.85, 0.95)
    PINK = (1.0, 0.45, 0.7)
    BLUE = (0.3, 0.5, 1.0)
    GREEN = (0.45, 0.95, 0.5)
    FIRE = (1.0, 0.5, 0.2)
    TEAL = (0.2, 0.72, 0.72)


# --- [MODELS] ---------------------------------------------------------------------------

# --- [EMITTERS]


class Source(Case, frozen=True, kw_only=True):
    """Emitter case base holding the solid angle factor its radiant power takes over the irradiance it delivers."""

    coefficient: ClassVar[float] = math.pi

    def power(self, reach: float, extent: float, irradiance: float) -> Outcome[float]:
        """Returns radiant watts delivering irradiance at reach from a light subtending extent."""
        return scaled((self.coefficient, reach, reach, 1.0 + extent**2, irradiance))


class Point(Source, frozen=True, kw_only=True):
    """Sphere light emitting in every direction."""

    coefficient = 4.0 * math.pi


class Spot(Source, frozen=True, kw_only=True):
    """Sphere light with beam limited to cone."""

    coefficient = 4.0 * math.pi
    cone: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=math.pi)] = math.pi / 4.0
    blend: Unit = 0.15


class Disk(Source, frozen=True, kw_only=True):
    """Disk area light facing target with native Blender 5.4 beam `spread` in radians."""

    spread: Spread = math.pi


class Sun(Source, frozen=True, kw_only=True):
    """Distant light at uniform irradiance."""

    @override
    def power(self, reach: float, extent: float, irradiance: float) -> Outcome[float]:
        """Returns the irradiance as watts per square meter, a distant light holding it at any reach."""
        return Ok(irradiance)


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
            scale = max(hardness, abs(reading.contrast))
            size = math.pi - 2.0 * math.atan2(hardness / scale, self.softness * (reading.contrast / scale))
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
        return self.light.emitter.power(self.reach, self.light.extent, self.irradiance)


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
                PyOpenColorIO.MatrixTransform.Sat(max(self.color_strength, 1.0), weights),
                PyOpenColorIO.MatrixTransform.Sat(self.color_saturation, weights),
                PyOpenColorIO.RangeTransform(minInValue=0.0, minOutValue=0.0),
            ])

        def placed(arranged: Arranged, built: PyOpenColorIO.Processor, reach: float) -> Outcome[Option[PlacedRig]]:
            operation = built.getDefaultCPUProcessor()

            def graded(color: Rgb) -> Outcome[Rgb]:
                return catch(
                    lambda: msgspec.convert(applied(operation, numpy.asarray([color], dtype=numpy.float32))[0].tolist(), type=tuple[Finite, Finite, Finite]), exception=msgspec.ValidationError
                )().map_error(partial(Fault.of, Reason.FAILED, color))

            def light_at(light: Light) -> Outcome[PlacedLight]:
                return combined(
                    lambda color, value: PlacedLight(light=msgspec.structs.replace(light, color=color), reach=reach, irradiance=value), graded(light.color), scaled((self.irradiance,), light.stops)
                )

            def world(ambient: AmbientLight) -> Outcome[Option[Background]]:
                return combined(lambda color, strength: Some(Background(color=color, strength=strength)), graded(ambient.color), scaled((self.irradiance, 1.0 / math.pi), ambient.stops))

            return combined(
                lambda lights, background: Some(PlacedRig(lights=lights, background=background)),
                accumulated(light_at(light) for light in arranged.lights),
                option.of_optional(arranged.ambient).map(world).default_value(Ok(NOTHING)),
            )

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


# --- [REFERENCES]


class Highlight(msgspec.Struct, frozen=True, kw_only=True):
    """Colored Gaussian glow."""

    position: tuple[Finite, Finite] = (0.5, 0.5)
    sharpness: NonNegative = 1.2
    intensity: NonNegative = 0.8
    color: Rgb = (1.0, 1.0, 1.0)


class Dapple(msgspec.Struct, frozen=True, kw_only=True):
    """Seeded random spots, each spread the variation above its base."""

    count: Annotated[int, msgspec.Meta(ge=0)] = 12
    sharpness: NonNegative = 8.0
    intensity: NonNegative = 0.3
    sharpness_spread: NonNegative = 14.0
    intensity_spread: NonNegative = 0.5
    seed: Seed = 0


class Blinds(msgspec.Struct, frozen=True, kw_only=True):
    """Horizontal slat shadows."""

    cycles: NonNegative = 6.0
    shade: Unit = 0.45


class Rim(msgspec.Struct, frozen=True, kw_only=True):
    """Colored glow rising toward edges."""

    amount: NonNegative = 0.6
    color: Rgb = (1.0, 1.0, 1.0)
    radius: Annotated[float, msgspec.Meta(ge=0.0, le=math.sqrt(2.0))] = 0.5
    falloff: NonNegative = 1.4


class ReferenceImage(msgspec.Struct, frozen=True, kw_only=True):
    """Scene-linear lighting reference image."""

    # --- [STATE]

    tint: Rgb = (1.0, 1.0, 1.0)
    level: NonNegative = 0.08
    gradient: tuple[Finite, Finite] = (0.0, 0.0)
    highlights: tuple[Highlight, ...] = ()
    dapple: Dapple | None = None
    blinds: Blinds | None = None
    rim: Rim | None = None
    vignette: Unit = 0.0

    # --- [DISTRIBUTIONS]

    @classmethod
    def drawn(cls, distribution: ReferenceDistribution, seed: int) -> Self:
        """Draws editable reference from distribution and seed."""
        generator = rng(content_hash(ReferenceDistribution), seed, int(distribution))
        draw = DRAWS[distribution]

        def uniform(low: float, high: float) -> float:
            return float(generator.uniform(low, high))

        def chosen[T](items: tuple[T, ...]) -> T:
            return items[int(generator.integers(len(items)))]

        highlights = tuple(
            Highlight(position=position, sharpness=uniform(*draw.sharpness), intensity=uniform(*draw.intensity), color=color) for position, color in draw.placement.slots(generator, draw.colors)
        )
        rim_on, vignette_on = float(generator.random()) < draw.rim_chance, float(generator.random()) < draw.vignette_chance
        stripes, dapple_count = chosen(draw.cycles), chosen(draw.dapples)
        return cls(
            tint=chosen(draw.tints),
            level=uniform(*draw.level),
            gradient=(uniform(*draw.gradient), uniform(*draw.gradient)),
            highlights=highlights,
            rim=Rim(amount=uniform(0.0, draw.rim_amount)) if rim_on else None,
            vignette=uniform(*draw.vignette) if vignette_on else 0.0,
            blinds=Blinds(cycles=stripes) if stripes > 0.0 else None,
            dapple=Dapple(count=dapple_count, seed=int(generator.integers(SEED_BOUND + 1))) if dapple_count > 0 else None,
        )

    # --- [DRAWING]

    def plane(self, size: int) -> Outcome[NDArray[numpy.float32]]:
        """Returns unclipped float32 RGB of square image."""

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def formed() -> NDArray[numpy.float32]:
            @numpy.errstate(over="ignore", under="ignore")
            def glow(x: float, y: float, sharpness: float) -> NDArray[numpy.float64]:
                match sharpness:
                    case 0.0:
                        return numpy.ones_like(reach)
                    case _:
                        distance: NDArray[numpy.float64] = numpy.hypot(across - x, along - y)
                        numpy.multiply(distance, math.sqrt(sharpness), out=distance)
                        numpy.square(distance, out=distance)
                        numpy.multiply(distance, -4.0, out=distance)
                        numpy.exp(distance, out=distance)
                        return distance

            centers = (numpy.arange(size, dtype=numpy.float64) + 0.5 - size / 2.0) / (size / 2.0)
            xs, ys = numpy.meshgrid(centers, -centers, sparse=True)
            across, along = (xs + 1.0) / 2.0, (ys + 1.0) / 2.0
            reach, tint = numpy.hypot(xs, ys), numpy.array(self.tint)
            lit = self.level * tint + numpy.maximum(self.gradient[0] * across + self.gradient[1] * along, 0.0)[..., None] * tint
            highlights = (glow(*spot.position, spot.sharpness)[..., None] * spot.intensity * spot.color for spot in self.highlights)
            dapples = (
                dapple.intensity * envelope * tint + float(intensity) * dapple.intensity_spread * envelope * tint
                for dapple in (self.dapple,)
                if dapple is not None
                for x, y, sharpness, intensity in rng(content_hash(Dapple), dapple.seed).random((dapple.count, 4))
                for envelope in ((glow(x, y, dapple.sharpness) * glow(x, y, float(sharpness * dapple.sharpness_spread)))[..., None],)
            )
            lit = sum(dapples, start=sum(highlights, start=lit))
            match self.blinds:
                case Blinds() as blinds:
                    rows = size - 2.0 * numpy.arange(size) - 1.0
                    phase = numpy.remainder((numpy.remainder(blinds.cycles, 2.0 * size) / size) * rows, 2.0)
                    numpy.multiply(lit, (blinds.shade + (1.0 - blinds.shade) * ((phase > 0.0) & (phase < 1.0)))[:, None, None], out=lit)
                case None:
                    pass
            match self.rim:
                case Rim(radius=radius, falloff=falloff, amount=amount, color=color) if amount != 0.0:
                    numpy.add(lit, (numpy.maximum(reach - radius, 0.0) ** falloff * amount)[..., None] * color, out=lit)
                case _:
                    pass
            numpy.square(reach, out=reach)
            numpy.minimum(reach, 1.0, out=reach)
            numpy.multiply(reach, self.vignette, out=reach)
            numpy.subtract(1.0, reach, out=reach)
            numpy.multiply(lit, reach[..., None], out=lit)
            return numpy.ascontiguousarray(lit, dtype=numpy.float32)

        return formed().map_error(partial(Fault.of, RenderReason.OVERFLOW, self, member="float32 radiance"))


class Scattered(msgspec.Struct, frozen=True, kw_only=True):
    """Highlight count range with offsets drawn over the whole frame."""

    count: tuple[int, int]
    horizontal: tuple[float, float]
    vertical: tuple[float, float]

    def slots(self, generator: numpy.random.Generator, colors: Colors) -> tuple[tuple[tuple[float, float], Rgb], ...]:
        """Returns a drawn count of frame positions over the whole frame, each with a drawn color."""
        return tuple(
            (((float(generator.uniform(*self.horizontal)) + 1.0) / 2.0, (float(generator.uniform(*self.vertical)) + 1.0) / 2.0), colors[int(generator.integers(len(colors)))])
            for _ in range(int(generator.integers(self.count[0], self.count[1] + 1)))
        )


class Slotted(msgspec.Struct, frozen=True, kw_only=True):
    """Highlights at one drawn slot group, each slot pairing a position with the color at its index."""

    positions: tuple[tuple[float, float], ...]
    spreads: tuple[tuple[tuple[int, ...], ...], ...]
    jitter: float

    def slots(self, generator: numpy.random.Generator, colors: Colors) -> tuple[tuple[tuple[float, float], Rgb], ...]:
        """Returns the jittered positions of one drawn slot group, each with the color at its slot index."""
        spread = self.spreads[int(generator.integers(len(self.spreads)))]
        return tuple(
            (((x + float(generator.uniform(-self.jitter, self.jitter)) + 1.0) / 2.0, (y + float(generator.uniform(-self.jitter, self.jitter)) + 1.0) / 2.0), colors[index])
            for index in spread[int(generator.integers(len(spread)))]
            for x, y in (self.positions[index],)
        )


class Draw(msgspec.Struct, frozen=True, kw_only=True):
    """Ranges one reference distribution draws its fields from."""

    colors: Colors
    placement: Scattered | Slotted
    sharpness: tuple[float, float]
    intensity: tuple[float, float]
    level: tuple[float, float]
    gradient: tuple[float, float]
    tints: Colors
    rim_chance: float
    rim_amount: float
    vignette_chance: float
    vignette: tuple[float, float]
    cycles: tuple[float, ...] = (0.0,)
    dapples: tuple[int, ...] = (0,)


# --- [OPERATIONS] -----------------------------------------------------------------------


def scaled(factors: tuple[float, ...], stops: float = 0.0) -> Outcome[float]:
    """Returns product times 2**stops as float, overflow as `RenderReason.OVERFLOW` fault."""

    @catch(exception=FloatingPointError)
    @numpy.errstate(over="raise")
    def product() -> float:
        return float(numpy.prod(factors) * numpy.exp2(stops))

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

DRAWS: Final = MappingProxyType({
    ReferenceDistribution.BALANCED: Draw(
        colors=tuple(gel.value for gel in Gel),
        placement=Scattered(count=(1, 3), horizontal=(-0.8, 0.8), vertical=(-0.7, 0.85)),
        sharpness=(0.7, 2.4),
        intensity=(0.5, 1.1),
        level=(0.03, 0.5),
        gradient=(0.0, 0.6),
        tints=tuple(gel.value for gel in Gel),
        rim_chance=0.4,
        rim_amount=1.2,
        vignette_chance=0.5,
        vignette=(0.0, 0.5),
        cycles=(0.0, 0.0, 0.0, 5.0, 7.0),
        dapples=(0, 0, 0, 12),
    ),
    ReferenceDistribution.VIVID: Draw(
        colors=((1.4, 0.12, 0.85), (0.15, 0.75, 1.35), (1.35, 0.55, 0.05), (0.25, 1.05, 0.35), (0.75, 0.25, 1.35)),
        placement=Slotted(
            positions=((-0.62, 0.18), (0.62, 0.18), (0.0, 0.58), (-0.38, -0.42), (0.38, -0.42)),
            spreads=(((0, 1, 3), (0, 1, 4), (0, 2, 4), (1, 2, 4)), ((0, 1, 2, 3), (0, 1, 3, 4), (0, 2, 3, 4)), ((0, 1, 2, 3, 4),)),
            jitter=0.08,
        ),
        sharpness=(1.3, 2.1),
        intensity=(0.85, 1.45),
        level=(0.03, 0.1),
        gradient=(0.0, 0.15),
        tints=((0.42, 0.46, 0.52),),
        rim_chance=0.25,
        rim_amount=0.5,
        vignette_chance=1.0,
        vignette=(0.15, 0.45),
    ),
    ReferenceDistribution.SOFT: Draw(
        colors=((1.0, 0.96, 0.92), (0.94, 0.96, 1.0), (0.98, 0.95, 0.9)),
        placement=Scattered(count=(1, 2), horizontal=(-0.45, 0.45), vertical=(-0.35, 0.55)),
        sharpness=(0.55, 1.0),
        intensity=(0.35, 0.65),
        level=(0.32, 0.55),
        gradient=(0.0, 0.25),
        tints=((0.97, 0.95, 0.92), (0.93, 0.95, 0.98)),
        rim_chance=0.0,
        rim_amount=0.0,
        vignette_chance=0.3,
        vignette=(0.0, 0.2),
    ),
})

REFERENCES: Final = MappingProxyType({
    name: (family, recipe)
    for family, recipes in {
        ReferenceFamily.SKY: MappingProxyType({
            "Golden Hour": ReferenceImage(level=0.2, gradient=(0.9, 0.1), tint=Gel.WARM.value, highlights=(Highlight(position=(0.85, 0.65), intensity=0.7, color=Gel.WARM.value),)),
            "Sunrise": ReferenceImage(level=0.16, gradient=(0.5, 0.2), tint=(1.0, 0.7, 0.45), highlights=(Highlight(position=(0.2, 0.4), sharpness=1.4, color=(1.0, 0.65, 0.4)),)),
            "Blue Hour": ReferenceImage(level=0.12, gradient=(0.0, 0.6), tint=Gel.COOL.value),
            "Midday": ReferenceImage(level=0.4, gradient=(0.0, 0.5), highlights=(Highlight(position=(0.55, 0.9), sharpness=1.4, intensity=0.6, color=Gel.NEUTRAL.value),)),
            "Harsh Noon": ReferenceImage(level=0.25, highlights=(Highlight(position=(0.5, 0.925), sharpness=3.0, intensity=1.1, color=Gel.NEUTRAL.value),), vignette=0.45),
            "Overcast": ReferenceImage(level=0.55, gradient=(0.0, 0.25), tint=(0.95, 0.97, 1.0)),
            "Foggy Morning": ReferenceImage(level=0.5, gradient=(0.0, 0.3), tint=(0.9, 0.95, 1.0), vignette=0.2),
            "Night Sky": ReferenceImage(level=0.04, gradient=(0.0, 0.25), tint=Gel.COOL.value, highlights=(Highlight(position=(0.7, 0.9), sharpness=6.0, intensity=0.5, color=(0.8, 0.9, 1.0)),)),
            "Top Sky": ReferenceImage(gradient=(0.0, 0.95), tint=(0.85, 0.92, 1.0)),
        }),
        ReferenceFamily.STUDIO: MappingProxyType({
            "Softbox": ReferenceImage(level=0.5, highlights=(Highlight(position=(0.5, 0.7), sharpness=0.6, intensity=0.5, color=Gel.NEUTRAL.value),)),
            "Softbox Left": ReferenceImage(level=0.18, highlights=(Highlight(position=(0.2, 0.675), sharpness=0.9, color=Gel.NEUTRAL.value),)),
            "Softbox Right": ReferenceImage(level=0.18, highlights=(Highlight(position=(0.8, 0.675), sharpness=0.9, color=Gel.NEUTRAL.value),)),
            "Beauty Dish": ReferenceImage(level=0.2, highlights=(Highlight(position=(0.5, 0.725), sharpness=1.6, intensity=0.9, color=Gel.NEUTRAL.value),), rim=Rim(amount=0.25)),
            "Ring Light": ReferenceImage(level=0.18, highlights=(Highlight(sharpness=0.8, intensity=0.7, color=Gel.NEUTRAL.value),), rim=Rim(amount=0.7)),
            "Broad Light": ReferenceImage(level=0.16, highlights=(Highlight(position=(0.275, 0.625), sharpness=1.0, intensity=0.85, color=(1.0, 0.96, 0.9)),)),
            "Short Light": ReferenceImage(level=0.12, highlights=(Highlight(position=(0.775, 0.65), sharpness=1.3, intensity=0.85, color=(1.0, 0.96, 0.9)),), vignette=0.2),
        }),
        ReferenceFamily.PORTRAIT: MappingProxyType({
            "Rembrandt Right": ReferenceImage(level=0.06, highlights=(Highlight(position=(0.75, 0.725), sharpness=1.6, intensity=1.1, color=Gel.WARM.value),)),
            "Under Light": ReferenceImage(level=0.06, highlights=(Highlight(position=(0.5, 0.15), sharpness=1.6, intensity=1.0, color=(1.0, 0.95, 0.9)),)),
            "Hair Light": ReferenceImage(level=0.1, highlights=(Highlight(position=(0.5, 0.75), sharpness=1.0, intensity=0.5, color=Gel.NEUTRAL.value),), rim=Rim(amount=0.9)),
        }),
        ReferenceFamily.CINEMATIC: MappingProxyType({
            "Teal & Orange": ReferenceImage(
                highlights=(Highlight(position=(0.8, 0.625), intensity=0.9, color=Gel.DEEP_WARM.value), Highlight(position=(0.2, 0.45), sharpness=1.0, intensity=0.6, color=Gel.TEAL.value))
            ),
            "Neon M/C": ReferenceImage(
                level=0.04, highlights=(Highlight(position=(0.225, 0.65), intensity=0.9, color=Gel.MAGENTA.value), Highlight(position=(0.775, 0.45), intensity=0.9, color=Gel.CYAN.value))
            ),
            "Neon B/P": ReferenceImage(
                level=0.04, highlights=(Highlight(position=(0.25, 0.5), intensity=0.9, color=Gel.BLUE.value), Highlight(position=(0.775, 0.65), intensity=0.9, color=Gel.PINK.value))
            ),
            "Firelight": ReferenceImage(
                level=0.06, gradient=(0.0, -0.1), tint=Gel.FIRE.value, highlights=(Highlight(position=(0.5, 0.25), sharpness=1.0, intensity=0.9, color=Gel.FIRE.value),), vignette=0.35
            ),
            "Moonlit Window": ReferenceImage(level=0.04, highlights=(Highlight(position=(0.75, 0.6), sharpness=1.0, color=Gel.SKY.value),), blinds=Blinds(cycles=5.0), vignette=0.35),
            "Horror Uplight": ReferenceImage(level=0.04, highlights=(Highlight(position=(0.5, 0.15), sharpness=1.6, intensity=1.0, color=Gel.GREEN.value),), vignette=0.45),
        }),
        ReferenceFamily.ENVIRONMENT: MappingProxyType({
            "Window Light": ReferenceImage(level=0.12, highlights=(Highlight(position=(0.775, 0.675), sharpness=0.8, intensity=0.85, color=(1.0, 0.98, 0.92)),)),
            "Window Blinds": ReferenceImage(level=0.1, highlights=(Highlight(position=(0.75, 0.65), sharpness=0.8, intensity=0.9, color=Gel.WARM.value),), blinds=Blinds(cycles=7.0)),
            "Forest Dapple": ReferenceImage(level=0.1, gradient=(0.0, 0.3), tint=Gel.GREEN.value, dapple=Dapple(count=14, seed=7)),
            "Underwater": ReferenceImage(level=0.12, gradient=(0.0, 0.4), tint=Gel.TEAL.value, dapple=Dapple(seed=3)),
            "Snow Bounce": ReferenceImage(level=0.6, gradient=(0.0, 0.2), tint=(0.95, 0.98, 1.0), highlights=(Highlight(position=(0.5, 0.25), sharpness=0.8, intensity=0.3, color=Gel.NEUTRAL.value),)),
            "Desert": ReferenceImage(level=0.35, gradient=(0.2, 0.4), tint=(1.0, 0.85, 0.6), highlights=(Highlight(position=(0.65, 0.85), sharpness=1.4, intensity=0.6, color=Gel.WARM.value),)),
            "Street Lamp": ReferenceImage(level=0.03, highlights=(Highlight(position=(0.5, 0.7), sharpness=2.0, intensity=1.0, color=(1.0, 0.8, 0.5)),), vignette=0.6),
            "Stage Spot": ReferenceImage(level=0.02, highlights=(Highlight(position=(0.5, 0.8), sharpness=2.6, intensity=1.2, color=Gel.NEUTRAL.value),), vignette=0.6),
            "Concert RGB": ReferenceImage(
                level=0.04,
                highlights=(
                    Highlight(position=(0.2, 0.7), sharpness=1.4, color=Gel.BLUE.value),
                    Highlight(position=(0.5, 0.75), sharpness=1.4, color=Gel.MAGENTA.value),
                    Highlight(position=(0.8, 0.7), sharpness=1.4, color=Gel.CYAN.value),
                ),
            ),
            "Sci-Fi Panel": ReferenceImage(level=0.06, highlights=(Highlight(position=(0.75, 0.5), sharpness=1.0, intensity=0.7, color=Gel.CYAN.value),), blinds=Blinds(cycles=4.0), vignette=0.3),
        }),
    }.items()
    for name, recipe in recipes.items()
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "REFERENCES",
    "RIGS",
    "AmbientLight",
    "Arranged",
    "Background",
    "Blinds",
    "Dapple",
    "Disk",
    "Emitter",
    "Gel",
    "Highlight",
    "Layout",
    "Light",
    "LightRole",
    "Matched",
    "PlacedLight",
    "PlacedRig",
    "Point",
    "ReferenceDistribution",
    "ReferenceFamily",
    "ReferenceImage",
    "Rig",
    "Rim",
    "Spot",
    "Sun",
]
