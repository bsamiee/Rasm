"""Metal: its reflection from measured optical constants, the way its sheet or casting lies, and what the air turns it into at the rate it sets."""

from enum import Enum
from typing import Annotated, override

import bpy
import msgspec

from rasm.materials.forming.fields import bodies, gathered, ruggedness, spread_since
from rasm.materials.forming.processes import Amount, Layer, Length, number, picked, Process, Share, Substance, SurfaceState, Temperature, Years
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.materials.weathering.deposits import Preference
from rasm.nodes.expressions.values import clamp, combine_color, combine_xyz, Expr, Input, math, mix, positive, vector_math

# --- [TYPES] ----------------------------------------------------------------------------

type Settling = Annotated[Amount, msgspec.Meta(extra={"unit": "mg/(m2 d)"})]
type Rate = Annotated[Input[float], msgspec.Meta(ge=0.0)]
type Sensitivity = Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0)]

# --- [METAL]


class Indices(msgspec.Struct, frozen=True, kw_only=True):
    """Complex refractive index of a metal in red, green and blue light, at 650, 550 and 450 nm."""

    refractive_index: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Index of refraction n")] = (0.238, 1.007, 1.24)
    extinction: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Extinction coefficient k")] = (3.626, 2.582, 2.393)


class Alloy(Enum):
    """Measured metals, `CUSTOM` taking the indices stated beside it.

    Copper and gold use Johnson and Christy (1972), iron uses their 1974
    transition-metal measurements, and tin bronze samples Callet's
    polished copper with 10% tin in Virtual Restoration of Bronze, Fig. 6,
    with extinction given by the product of their plotted values.
    Ferritic stainless steel uses Karlsson and Ribbing's Avesta 393 M (1982).
    """

    COPPER = Indices()
    TIN_BRONZE = Indices(refractive_index=(0.34, 0.70, 0.94), extinction=(3.25, 2.10, 1.70))
    STAINLESS_STEEL = Indices(refractive_index=(2.194, 1.904, 1.494), extinction=(3.481, 3.170, 2.771))
    IRON = Indices(refractive_index=(2.911, 2.950, 2.585), extinction=(3.089, 2.932, 2.767))
    GOLD = Indices(refractive_index=(0.156, 0.424, 1.383), extinction=(3.602, 2.472, 1.915))
    CUSTOM = None


class Metal(Process, frozen=True, kw_only=True):
    """Makes the body of metal, rolled flat or cast uneven, for tools to work and air to change."""

    alloy: Annotated[Alloy | Expr, msgspec.Meta(description="Metal it is made of")] = Alloy.COPPER
    indices: Annotated[Indices, msgspec.Meta(description="Optical constants of a metal of your own, read where Alloy is Custom")] = Indices()
    measured: Annotated[Share, msgspec.Meta(description="1 reflects as the measured metal does, 0 takes Color and Edge Tint")] = 1.0
    color: Color = (0.82, 0.55, 0.32, 1.0)
    edge_tint: Annotated[Color, msgspec.Meta(description="Tint of what it reflects at a grazing angle")] = (0.95, 0.91, 0.87, 1.0)
    roughness: Annotated[Share, msgspec.Meta(description="Roughness inside the finest mark", extra={"usual": (0.03, 0.6)})] = 0.24
    mottle: Annotated[Share, msgspec.Meta(description="Change of that roughness from place to place", extra={"usual": (0.0, 0.4)})] = 0.1
    patch: Annotated[Length, msgspec.Meta(description="Size of those places", extra={"usual": (0.005, 0.2)})] = 0.03
    swell: Annotated[Length, msgspec.Meta(description="Standard deviation of the sheet from flat", extra={"usual": (0.0, 0.003)})] = 0.0001
    reach: Annotated[Length, msgspec.Meta(description="Distance between its swells", extra={"usual": (0.02, 1.0)})] = 0.25
    relief: Annotated[Length, msgspec.Meta(description="Standard deviation of a cast or rolled skin", extra={"usual": (0.0, 0.0003)})] = 0.000002
    grain: Annotated[Length, msgspec.Meta(description="Distance between the rises of that skin", extra={"usual": (0.0002, 0.005)})] = 0.0008
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.35

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Replaces the substance by the metal, and lays its swells and its skin over the relief it finds."""
        indices = picked(Alloy, self.alloy, self.indices)
        face, edge = conductor_colors(indices.refractive_index, indices.extinction)
        gloss = clamp(math("EXPONENT", ruggedness(held.stock, self.patch, 0.55, seed=seed) * self.mottle) * self.roughness, 0.005, 1.0)
        body = Substance(color=mix(self.measured, self.color, face), roughness=gloss, ior=number(1.5), metalness=number(1.0), edge_tint=mix(self.measured, self.edge_tint, edge))
        read = math("GREATER_THAN", self.measured, 0.5)
        metal = msgspec.structs.replace(
            held.replaced(body, hardness=self.hardness), refractive_index=vector_math("SCALE", indices.refractive_index, read), extinction=vector_math("SCALE", indices.extinction, read)
        )
        swelling = ruggedness(held.stock, self.reach, 0.4, seed=seed + 1.0, octaves=3.0) * self.swell
        skin = ruggedness(held.stock, self.grain, 0.55, seed=seed + 2.0, octaves=3.0) * self.relief
        return metal.raised(swelling, self.reach, deviation=self.swell).raised(skin, self.grain, deviation=self.relief)


# --- [AIR]


class Climate(msgspec.Struct, frozen=True, kw_only=True):
    """Air a metal stands in, by the measures of ISO 9223."""

    temperature: Annotated[Temperature, msgspec.Meta(description="Mean of the year", extra={"usual": (253.0, 313.0)})] = 284.0
    humidity: Annotated[Share, msgspec.Meta(description="Relative humidity, mean of the year", extra={"usual": (0.34, 0.93)})] = 0.76
    sulfur: Annotated[Settling, msgspec.Meta(description="Sulfur dioxide settling in a day, 2 in the country and 90 beside industry", extra={"usual": (0.7, 150.0)})] = 15.0
    chloride: Annotated[Settling, msgspec.Meta(description="Sea salt settling in a day, 3 inland and 300 on a shore", extra={"usual": (0.4, 760.0)})] = 5.0


class Pollutant(msgspec.Struct, frozen=True, kw_only=True):
    """Answer of a metal to one pollutant."""

    loss: Annotated[Rate, msgspec.Meta(description="Micrometers lost in the first year at 1 mg a day in dry air")] = 1.77
    exponent: Annotated[Rate, msgspec.Meta(description="Power of the amount that settles")] = 0.52
    humidity: Annotated[Rate, msgspec.Meta(description="Growth of the logarithm of the loss from dry air to saturated")] = 2.0
    reference: Annotated[Temperature, msgspec.Meta(description="Temperature the two rates below count from")] = 283.15
    cooling: Annotated[Sensitivity, msgspec.Meta(description="Growth of that logarithm for each kelvin below it")] = 0.15
    warming: Annotated[Sensitivity, msgspec.Meta(description="Growth of that logarithm for each kelvin above it")] = -0.054

    def lost(self, climate: Climate, settling: Input[float], /) -> Expr:
        """Micrometers this pollutant takes in the first year."""
        over = climate.temperature - self.reference
        warmth = over * mix(over < 0.0, self.warming, self.cooling)
        return math("POWER", settling, self.exponent) * math("EXPONENT", self.humidity * climate.humidity + warmth) * self.loss


# --- [ANSWERS]


class Product(msgspec.Struct, frozen=True, kw_only=True):
    """Layer a metal turns into."""

    fresh: Annotated[Color, msgspec.Meta(description="Color as it forms")] = (0.36, 0.132, 0.018, 1.0)
    aged: Annotated[Color, msgspec.Meta(description="Color it turns to")] = (0.155, 0.081, 0.034, 1.0)
    turning: Annotated[Years, msgspec.Meta(description="Time in which it turns")] = 3.0
    roughness: Share = 0.74
    swelling: Annotated[Amount, msgspec.Meta(description="Thickness of it for each thickness of metal lost, after what washed away")] = 3.05
    limit: Annotated[Length, msgspec.Meta(description="Thickness at which it dissolves as fast as it grows", extra={"usual": (0.000004, 0.01)})] = 0.01
    onset: Annotated[Years, msgspec.Meta(description="Time before the first of it forms")] = 0.0
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath", extra={"usual": (0.000002, 0.0001)})] = 0.000017

    def layer(self, lost: Expr, years: Expr, uneven: Expr, /) -> Layer:
        """The layer after a depth of metal was lost to it."""
        grown = 1.0 - math("EXPONENT", lost * self.swelling / math("MAXIMUM", self.limit, 0.0000001) * -1.0)
        color = mix(1.0 - math("EXPONENT", years * -1.0 / self.turning), self.fresh, self.aged)
        return Layer.of(color, self.roughness, positive(grown * uneven) * self.limit, self.hiding)


class Corrodible(msgspec.Struct, frozen=True, kw_only=True):
    """How a metal answers the air, and the two layers it turns into."""

    sulfur: Annotated[Pollutant, msgspec.Meta(description="Answer to sulfur dioxide")] = Pollutant()
    chloride: Annotated[Pollutant, msgspec.Meta(description="Answer to sea salt")] = Pollutant(loss=0.102, exponent=0.62, humidity=3.3, reference=273.15, cooling=0.04, warming=0.04)
    exponent: Annotated[Share, msgspec.Meta(description="Exponent of the loss over years, low where the layer protects the metal")] = 0.523
    inner: Annotated[Product, msgspec.Meta(description="Dense layer that clings to the metal")] = Product(
        fresh=(0.06, 0.045, 0.038, 1.0), aged=(0.07, 0.062, 0.058, 1.0), turning=1.0, roughness=0.64, swelling=0.7, limit=0.0001, hiding=0.000005
    )
    outer: Annotated[Product, msgspec.Meta(description="Loose layer the weather builds over it")] = Product()

    def lost(self, first: Expr, years: Expr, /) -> Expr:
        """Meters lost after some years, at a constant rate from the twentieth, by ISO 9224."""
        early = math("MINIMUM", years, 20.0)
        depth = math("POWER", early, self.exponent) * first
        return depth + positive(years - 20.0) * depth / 20.0 * self.exponent


class Corroding(Enum):
    """Metals with measured rates, `CUSTOM` taking the answer stated beside it."""

    STEEL = Corrodible()
    WEATHERING_STEEL = Corrodible(exponent=0.3, outer=Product(fresh=(0.48, 0.19, 0.09, 1.0), aged=(0.17, 0.06, 0.027, 1.0), turning=4.5, roughness=0.82, swelling=2.93, limit=0.0004, hiding=0.000007))
    ZINC = Corrodible(
        sulfur=Pollutant(loss=0.0129, exponent=0.44, humidity=4.6, cooling=0.038, warming=-0.071),
        chloride=Pollutant(loss=0.0175, exponent=0.57, humidity=0.8, reference=273.15, cooling=0.085, warming=0.085),
        exponent=0.813,
        inner=Product(fresh=(0.42, 0.43, 0.44, 1.0), aged=(0.30, 0.31, 0.32, 1.0), turning=1.0, roughness=0.55, swelling=0.53, limit=0.00001),
        outer=Product(fresh=(0.78, 0.78, 0.75, 1.0), aged=(0.55, 0.56, 0.55, 1.0), roughness=0.8, swelling=5.25, limit=0.001, hiding=0.00001),
    )
    COPPER = Corrodible(
        sulfur=Pollutant(loss=0.0053, exponent=0.26, humidity=5.9, cooling=0.126, warming=-0.08),
        chloride=Pollutant(loss=0.01025, exponent=0.27, humidity=3.6, reference=273.15, cooling=0.049, warming=0.049),
        exponent=0.667,
        inner=Product(fresh=(0.17, 0.042, 0.016, 1.0), aged=(0.07, 0.022, 0.012, 1.0), turning=6.0, roughness=0.31, swelling=0.89, limit=0.000006, hiding=0.000003),
        outer=Product(fresh=(0.21, 0.265, 0.252, 1.0), aged=(0.33, 0.43, 0.395, 1.0), turning=40.0, roughness=0.75, swelling=2.68, limit=0.00004, onset=7.0, hiding=0.000014),
    )
    CUSTOM = None


# --- [CORROSION]


class Corrosion(Process, frozen=True, kw_only=True):
    """Corrodes bare metal for years, from edges and strewn places outward, at the rate of its air: rust, or the patina of copper and zinc.

    Whatever covers the metal protects it, so rust starts where paint chipped.
    """

    metal: Annotated[Corroding | Expr, msgspec.Meta(description="Metal that corrodes")] = Corroding.STEEL
    answer: Annotated[Corrodible, msgspec.Meta(description="Answer of a metal of your own, read where Metal is Custom")] = Corrodible()
    climate: Climate = Climate()
    age: Annotated[Years, msgspec.Meta(description="Time in the open")] = 10.0
    spacing: Annotated[Length, msgspec.Meta(description="Distance between the first places attacked", extra={"usual": (0.005, 0.2)})] = 0.03
    delay: Annotated[Years, msgspec.Meta(description="Mean wait before a place starts")] = 0.5
    speed: Annotated[Length, msgspec.Meta(description="Distance a front covers in a year", extra={"usual": (0.0005, 0.3)})] = 0.02
    variety: Annotated[Share, msgspec.Meta(description="Doublings and halvings of the speed between places")] = 1.0
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of a front from a smooth outline")] = 0.45
    crystal: Annotated[Length, msgspec.Meta(description="Size of the grains of the crust", extra={"usual": (0.0002, 0.005)})] = 0.001
    crumble: Annotated[Share, msgspec.Meta(description="Unevenness of the crust over its thickness")] = 0.35
    pits: Annotated[Share, msgspec.Meta(description="Share of the face attack dug into")] = 0.08
    pit: Annotated[Length, msgspec.Meta(description="Diameter of the largest pit", extra={"usual": (0.0005, 0.02)})] = 0.003
    digging: Annotated[Share, msgspec.Meta(description="Depth of a pit over its radius", extra={"usual": (0.05, 0.6)})] = 0.2
    bleed: Annotated[Length, msgspec.Meta(description="Distance dissolved metal soaks past a front", extra={"usual": (0.0, 0.03)})] = 0.004
    stain: Annotated[Length, msgspec.Meta(description="Thickness of what it leaves at the front", extra={"usual": (0.0, 0.00002)})] = 0.000005
    preference: Preference = Preference(edge=1.0, pit=1.0, moisture=2.0, reach=0.002, clustering=0.9, cluster=0.12)

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Finds how long each place has corroded, takes that much metal, and builds both layers from it."""
        answer = picked(Corroding, self.metal, self.answer)
        years = math("MINIMUM", self.age, held.age) * held.bare
        speed = self.preference.rate(held, seed + 60.0) * self.speed
        since = spread_since(held.site, years, spacing=self.spacing, speed=speed, delay=self.delay, variety=self.variety, raggedness=self.raggedness, seed=seed)
        corroding = positive(since)
        first = (answer.sulfur.lost(self.climate, self.climate.sulfur) + answer.chloride.lost(self.climate, self.climate.chloride)) * 0.000001
        lost = answer.lost(first, corroding)

        grains = ruggedness(held.site, self.crystal, 0.55, seed=seed + 61.0, octaves=3.0) * self.crumble
        patches = math("EXPONENT", ruggedness(held.site, self.spacing * 2.0, 0.55, seed=seed + 62.0) * self.crumble)
        inner = answer.inner.layer(lost, corroding, patches)
        started = math("MINIMUM", corroding, answer.outer.onset)
        outer = answer.outer.layer(lost - answer.lost(first, started), corroding - started, patches * (1.0 + grains))
        ahead = math("EXPONENT", math("MINIMUM", since, 0.0) * speed / (self.bleed + 0.000001))
        soaked = msgspec.structs.replace(outer, thickness=outer.thickness + ahead * self.stain * (1.0 - math("EXPONENT", years * -0.5)))

        dug = gathered(bodies(held.stock, self.pit, self.pits, raggedness=0.25, seed=seed + 63.0), self.pit * 0.12)
        deepened = dug[1] * self.digging * (1.0 - math("EXPONENT", corroding * -0.2))
        eaten = msgspec.structs.replace(held.carved(lost + deepened, self.pit, deviation=self.pit * 0.01), age=held.age)
        crusted = eaten.laid(inner, self.crystal).laid(soaked, self.crystal, deviation=outer.thickness * 0.2)
        return msgspec.structs.replace(crusted, pores=mix(outer.opacity, held.pores, 0.35), hardness=mix(outer.opacity, held.hardness, held.hardness * 0.6))


class Tarnish(Process, frozen=True, kw_only=True):
    """Grows a film thinner than light is long on bright metal, which colors it straw, violet and blue as it thickens."""

    age: Annotated[Years, msgspec.Meta(description="Time since it was polished")] = 1.0
    growth: Annotated[Rate, msgspec.Meta(description="Share of the last thickness the film gains in a year", extra={"unit": "1/a", "usual": (0.05, 5.0)})] = 0.8
    wear: Annotated[Rate, msgspec.Meta(description="Share of the film hands or cloths rub off in a year", extra={"unit": "1/a", "usual": (0.0, 5.0)})] = 0.0
    limit: Annotated[Length, msgspec.Meta(description="Thickness it stops at", extra={"usual": (0.00000002, 0.0000004)})] = 0.00000012
    ior: Ior = 2.6
    unevenness: Annotated[Share, msgspec.Meta(description="Change of its growth from place to place")] = 0.35
    patch: Annotated[Length, msgspec.Meta(description="Size of those places", extra={"usual": (0.005, 0.3)})] = 0.04
    dulling: Annotated[Share, msgspec.Meta(description="Share of the light a full film takes")] = 0.15
    preference: Preference = Preference(edge=0.4, pit=0.4, moisture=1.0, reach=0.01, clustering=0.0)

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Follows growth against wear from the film the metal already had."""
        years = math("MINIMUM", self.age, held.age) * held.bare
        uneven = math("EXPONENT", ruggedness(held.stock, self.patch, 0.6, seed=seed) * self.unevenness)
        gained = self.preference.rate(held, seed + 1.0) * uneven * self.growth
        settled = gained / (gained + self.wear)
        share = settled + (held.thin_film_thickness / self.limit - settled) * math("EXPONENT", (gained + self.wear) * years * -1.0)
        dulled = msgspec.structs.replace(held.body, color=held.body.color * (1.0 - clamp(share) * self.dulling))
        return msgspec.structs.replace(held, body=dulled, thin_film_thickness=positive(share) * self.limit, thin_film_ior=number(self.ior))


# --- [OPERATIONS] -----------------------------------------------------------------------


def conductor_colors(index: Input, extinction: Input, /) -> tuple[Expr, Expr]:
    """Projects complex optical constants to the facing color and edge tint of a coated OpenPBR substrate."""
    n, k = (vector_math("MAXIMUM", value, 0.0) for value in (index, extinction))
    n2, k2 = n * n, k * k
    facing = 1.0 - 4.0 * n / (n2 + 2.0 * n + 1.0 + k2)
    cosine = 1.0 / 7.0
    c2, s2 = cosine * cosine, 1.0 - cosine * cosine
    difference = n2 - k2 - s2
    norm2 = difference * difference + 4.0 * n2 * k2
    norm = combine_xyz(*(math("SQRT", norm2[channel]) for channel in ("X", "Y", "Z")))
    real2 = (norm + difference) * 0.5
    term = 2.0 * cosine * combine_xyz(*(math("SQRT", real2[channel]) for channel in ("X", "Y", "Z")))
    perpendicular = (norm + c2 - term) / (norm + c2 + term)
    parallel = (norm * c2 + s2 * s2 - term * s2) / (norm * c2 + s2 * s2 + term * s2)
    edge = perpendicular * (1.0 + parallel) * 0.5 / (facing + (1.0 - facing) * (1.0 - cosine) ** 5)
    facing_rgb, edge_rgb = (combine_color(*(math("ADD", value[channel], 0.0, clamp=True) for channel in ("X", "Y", "Z"))) for value in (facing, edge))
    return facing_rgb, edge_rgb


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Alloy", "Corroding", "Corrosion", "Metal", "Tarnish"]
