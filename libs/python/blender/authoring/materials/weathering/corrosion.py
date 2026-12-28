"""Corrosion of metal in the open, at the rate its air sets, and the thin film a bright face grows indoors."""

from enum import Enum
from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import bodies, gathered, ruggedness, spread_since
from rasm.materials.forming.processes import Amount, Layer, Length, number, picked, Process, Share, Substance, SurfaceState, Temperature, Years
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.materials.weathering.deposits import Preference
from rasm.nodes.expressions.values import clamp, Expr, Input, math, mix, positive

# --- [TYPES] ----------------------------------------------------------------------------

type Settling = Annotated[Amount, msgspec.Meta(extra={"unit": "mg/(m2 d)"})]
type Rate = Annotated[Input[float], msgspec.Meta(ge=0.0)]
type Sensitivity = Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0)]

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
        over = math("SUBTRACT", climate.temperature, self.reference)
        warmth = over * mix(over < 0.0, self.warming, self.cooling)
        return math("POWER", settling, self.exponent) * math("EXPONENT", math("MULTIPLY", self.humidity, climate.humidity) + warmth) * self.loss


# --- [METALS]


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
        return Layer(substance=Substance.of(color, self.roughness), thickness=positive(grown * uneven) * self.limit, hiding=number(self.hiding))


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


# --- [PROCESSES]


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
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds how long each place has corroded, takes that much metal, and builds both layers from it."""
        seed, answer = held.object + self.seed, picked(Corroding, self.metal, self.answer)
        years = math("MINIMUM", self.age, held.age) * held.bare
        speed = self.preference.rate(held, seed + 60.0) * self.speed
        since = spread_since(held.site, years, spacing=self.spacing, speed=speed, delay=self.delay, variety=self.variety, raggedness=self.raggedness, seed=seed)
        corroding = positive(since)
        first = (answer.sulfur.lost(self.climate, self.climate.sulfur) + answer.chloride.lost(self.climate, self.climate.chloride)) * 0.000001
        lost = answer.lost(first, corroding)

        grains = ruggedness(held.site, self.crystal, 0.55, seed=seed + 61.0, octaves=3.0) * self.crumble
        patches = math("EXPONENT", ruggedness(held.site, math("MULTIPLY", self.spacing, 2.0), 0.55, seed=seed + 62.0) * self.crumble)
        inner = answer.inner.layer(lost, corroding, patches)
        started = math("MINIMUM", corroding, answer.outer.onset)
        outer = answer.outer.layer(lost - answer.lost(first, started), corroding - started, patches * (1.0 + grains))
        ahead = math("EXPONENT", math("MINIMUM", since, 0.0) * speed / math("ADD", self.bleed, 0.000001))
        soaked = msgspec.structs.replace(outer, thickness=outer.thickness + ahead * self.stain * (1.0 - math("EXPONENT", years * -0.5)))

        dug = gathered(bodies(held.stock, self.pit, self.pits, raggedness=0.25, seed=seed + 63.0), math("MULTIPLY", self.pit, 0.12))
        deepened = dug[1] * self.digging * (1.0 - math("EXPONENT", corroding * -0.2))
        eaten = msgspec.structs.replace(held.carved(lost + deepened, self.pit, deviation=math("MULTIPLY", self.pit, 0.01)), age=held.age)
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
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Follows growth against wear from the film the metal already had."""
        years = math("MINIMUM", self.age, held.age) * held.bare
        uneven = math("EXPONENT", ruggedness(held.stock, self.patch, 0.6, seed=held.object + self.seed) * self.unevenness)
        gained = self.preference.rate(held, held.object + self.seed + 1.0) * uneven * self.growth
        settled = gained / (gained + self.wear)
        share = settled + (held.thin_film_thickness / self.limit - settled) * math("EXPONENT", (gained + self.wear) * years * -1.0)
        dulled = msgspec.structs.replace(held.body, color=held.body.color * (1.0 - clamp(share) * self.dulling))
        return msgspec.structs.replace(held, body=dulled, thin_film_thickness=positive(share) * self.limit, thin_film_ior=number(self.ior))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Corroding", "Corrosion", "Tarnish"]
