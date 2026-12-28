"""Metal: its reflection from measured optical constants, the way its sheet or casting lies, and what the air turns it into at the rate it sets."""

from enum import Enum
from typing import Annotated, override, Self

import bpy
import msgspec

from rasm.materials.forming.fields import Amount, fading, Fronts, Length, Population, Relief, Share, Signed, Temperature, usual, Variation, Years
from rasm.materials.forming.processes import Crust, Layer, number, picked, Process, Solid, Substance, SurfaceState
from rasm.materials.surfaces.closures import conductor_colors
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.materials.weathering.deposits import Preference
from rasm.nodes.expressions.values import clamp, Expr, Input, math, mix, positive, vector_math
from rasm.records.faults import named, Outcome
from rasm.textures.materials.listing import listed, Listing

# --- [TYPES] ----------------------------------------------------------------------------

type Settling = Annotated[Amount, msgspec.Meta(extra={"unit": "mg/(m2 d)"})]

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
    roughness: Annotated[Share, msgspec.Meta(description="Roughness inside the finest mark"), usual(0.03, 0.6)] = 0.24
    mottle: Annotated[Variation, msgspec.Meta(description="Change of that roughness")] = Variation(amount=0.1, raggedness=0.55)
    swell: Annotated[Relief, msgspec.Meta(description="Departure of the sheet from flat")] = Relief(height=0.0001, wavelength=0.25, raggedness=0.4)
    skin: Annotated[Relief, msgspec.Meta(description="Cast or rolled skin")] = Relief(height=0.000002, wavelength=0.0008)
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.35

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Replaces the substance by the metal, and lays its swells and its skin over the relief it finds."""
        indices = picked(Alloy, self.alloy, self.indices)
        face, edge = conductor_colors(indices.refractive_index, indices.extinction)
        gloss = clamp(self.mottle.factor(held.stock, seed) * self.roughness, 0.005, 1.0)
        body = Substance(color=mix(self.measured, self.color, face), roughness=gloss, ior=number(1.5), metalness=number(1.0), edge_tint=mix(self.measured, self.edge_tint, edge))
        read = math("GREATER_THAN", self.measured, 0.5)
        metal = msgspec.structs.replace(
            held.replaced(body, Solid(hardness=self.hardness)), refractive_index=vector_math("SCALE", indices.refractive_index, read), extinction=vector_math("SCALE", indices.extinction, read)
        )
        return metal.roughened(self.swell, held.stock, seed + 1.0, octaves=3.0).roughened(self.skin, held.stock, seed + 2.0, octaves=3.0)


# --- [AIR]


class Climate(msgspec.Struct, frozen=True, kw_only=True):
    """Air a metal stands in, by the measures of ISO 9223."""

    temperature: Annotated[Temperature, msgspec.Meta(description="Mean of the year"), usual(253.0, 313.0)] = 284.0
    humidity: Annotated[Share, msgspec.Meta(description="Relative humidity, mean of the year"), usual(0.34, 0.93)] = 0.76
    sulfur: Annotated[Settling, msgspec.Meta(description="Sulfur dioxide settling in a day, 2 in the country and 90 beside industry"), usual(0.7, 150.0)] = 15.0
    chloride: Annotated[Settling, msgspec.Meta(description="Sea salt settling in a day, 3 inland and 300 on a shore"), usual(0.4, 760.0)] = 5.0

    @classmethod
    def of(cls, place: str, /, *, listing: Listing | None = None) -> Outcome[Self]:
        """Takes the air of a place the shader library lists, as `isfahan`, `urban` or `marine`, from its packaged listing if none is given."""
        return (
            listed(listing)
            .bind(lambda held: named("listing", "shading_climate", held.parts))
            .bind(lambda part: named(part.title, place, part.bases).map(part.standard))
            .map(lambda stated: msgspec.structs.replace(cls(), **{name: value for name, value in stated.items() if name in cls.__struct_fields__}))
        )


class Pollutant(msgspec.Struct, frozen=True, kw_only=True):
    """Answer of a metal to one pollutant."""

    loss: Annotated[Amount, msgspec.Meta(description="Micrometers lost in the first year at 1 mg a day in dry air")] = 1.77
    exponent: Annotated[Amount, msgspec.Meta(description="Power of the amount that settles")] = 0.52
    humidity: Annotated[Amount, msgspec.Meta(description="Growth of the logarithm of the loss from dry air to saturated")] = 2.0
    reference: Annotated[Temperature, msgspec.Meta(description="Temperature the two rates below count from")] = 283.15
    cooling: Annotated[Signed, msgspec.Meta(description="Growth of that logarithm for each kelvin below it")] = 0.15
    warming: Annotated[Signed, msgspec.Meta(description="Growth of that logarithm for each kelvin above it")] = -0.054

    def lost(self, climate: Climate, settling: Input[float], /) -> Expr:
        """Micrometers this pollutant takes in the first year."""
        over = climate.temperature - self.reference
        warmth = over * mix(over < 0.0, self.warming, self.cooling)
        return math("POWER", settling, self.exponent) * math("EXPONENT", self.humidity * climate.humidity + warmth) * self.loss


# --- [ANSWERS]


class Product(Crust, frozen=True, kw_only=True):
    """Layer a metal turns into."""

    swelling: Annotated[Amount, msgspec.Meta(description="Thickness of it for each thickness of metal lost, after what washed away")] = 3.05
    limit: Annotated[Length, msgspec.Meta(description="Thickness at which it dissolves as fast as it grows"), usual(0.000004, 0.01)] = 0.01
    onset: Annotated[Years, msgspec.Meta(description="Time before the first of it forms")] = 0.0

    def grown(self, lost: Expr, years: Expr, uneven: Expr, /) -> Layer:
        """The layer after a depth of metal was lost to it."""
        return self.aged_layer(positive((1.0 - fading(lost * self.swelling, self.limit)) * uneven) * self.limit, years)


class Corrodible(msgspec.Struct, frozen=True, kw_only=True):
    """How a metal answers the air, and the two layers it turns into."""

    sulfur: Annotated[Pollutant, msgspec.Meta(description="Answer to sulfur dioxide")] = Pollutant()
    chloride: Annotated[Pollutant, msgspec.Meta(description="Answer to sea salt")] = Pollutant(loss=0.102, exponent=0.62, humidity=3.3, reference=273.15, cooling=0.04, warming=0.04)
    exponent: Annotated[Share, msgspec.Meta(description="Exponent of the loss over years, low where the layer protects the metal")] = 0.523
    inner: Annotated[Product, msgspec.Meta(description="Dense layer that clings to the metal")] = Product(
        color=(0.06, 0.045, 0.038, 1.0), aged=(0.07, 0.062, 0.058, 1.0), turning=1.0, roughness=0.64, swelling=0.7, limit=0.0001, hiding=0.000005
    )
    outer: Annotated[Product, msgspec.Meta(description="Loose layer the weather builds over it")] = Product(
        color=(0.36, 0.132, 0.018, 1.0), aged=(0.155, 0.081, 0.034, 1.0), turning=3.0, roughness=0.74, hiding=0.000017
    )

    def lost(self, first: Expr, years: Expr, /) -> Expr:
        """Meters lost after some years, at a constant rate from the twentieth, by ISO 9224."""
        early = math("MINIMUM", years, 20.0)
        depth = math("POWER", early, self.exponent) * first
        return depth + positive(years - 20.0) * depth / 20.0 * self.exponent


class Corroding(Enum):
    """Metals with measured rates, `CUSTOM` taking the answer stated beside it."""

    STEEL = Corrodible()
    WEATHERING_STEEL = Corrodible(exponent=0.3, outer=Product(color=(0.48, 0.19, 0.09, 1.0), aged=(0.17, 0.06, 0.027, 1.0), turning=4.5, roughness=0.82, swelling=2.93, limit=0.0004, hiding=0.000007))
    ZINC = Corrodible(
        sulfur=Pollutant(loss=0.0129, exponent=0.44, humidity=4.6, cooling=0.038, warming=-0.071),
        chloride=Pollutant(loss=0.0175, exponent=0.57, humidity=0.8, reference=273.15, cooling=0.085, warming=0.085),
        exponent=0.813,
        inner=Product(color=(0.42, 0.43, 0.44, 1.0), aged=(0.30, 0.31, 0.32, 1.0), turning=1.0, roughness=0.55, swelling=0.53, limit=0.00001, hiding=0.000017),
        outer=Product(color=(0.78, 0.78, 0.75, 1.0), aged=(0.55, 0.56, 0.55, 1.0), turning=3.0, roughness=0.8, swelling=5.25, limit=0.001, hiding=0.00001),
    )
    COPPER = Corrodible(
        sulfur=Pollutant(loss=0.0053, exponent=0.26, humidity=5.9, cooling=0.126, warming=-0.08),
        chloride=Pollutant(loss=0.01025, exponent=0.27, humidity=3.6, reference=273.15, cooling=0.049, warming=0.049),
        exponent=0.667,
        inner=Product(color=(0.17, 0.042, 0.016, 1.0), aged=(0.07, 0.022, 0.012, 1.0), turning=6.0, roughness=0.31, swelling=0.89, limit=0.000006, hiding=0.000003),
        outer=Product(color=(0.21, 0.265, 0.252, 1.0), aged=(0.33, 0.43, 0.395, 1.0), turning=40.0, roughness=0.75, swelling=2.68, limit=0.00004, onset=7.0, hiding=0.000014),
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
    fronts: Fronts = Fronts(spacing=0.03, delay=0.5, speed=0.02, raggedness=0.45)
    crumble: Annotated[Variation, msgspec.Meta(description="Thickness from grain to grain of the crust")] = Variation(amount=0.35, wavelength=0.001, raggedness=0.55)
    pits: Annotated[Population, msgspec.Meta(description="Hollows attack dug")] = Population(raggedness=0.25)
    digging: Annotated[Share, msgspec.Meta(description="Depth of a pit over its radius"), usual(0.05, 0.6)] = 0.2
    bleed: Annotated[Length, msgspec.Meta(description="Distance dissolved metal soaks past a front"), usual(0.0, 0.03)] = 0.004
    stain: Annotated[Length, msgspec.Meta(description="Thickness of what it leaves at the front"), usual(0.0, 0.00002)] = 0.000005
    preference: Preference = Preference(edge=1.0, reach=0.002, places=Variation(amount=0.9, wavelength=0.12, raggedness=0.55))

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Finds how long each place has corroded, takes that much metal, and builds both layers from it."""
        answer = picked(Corroding, self.metal, self.answer)
        years, rate = held.years(self.age) * held.bare, self.preference.rate(held, seed + 60.0)
        since = self.fronts.since(held.site, years, rate, seed)
        corroding = positive(since)
        first = (answer.sulfur.lost(self.climate, self.climate.sulfur) + answer.chloride.lost(self.climate, self.climate.chloride)) * 0.000001
        lost = answer.lost(first, corroding)

        grain, pit = self.crumble.wavelength, self.pits.size
        patches = msgspec.structs.replace(self.crumble, wavelength=self.fronts.spacing * 2.0).factor(held.site, seed + 62.0)
        inner = answer.inner.grown(lost, corroding, patches)
        started = math("MINIMUM", corroding, answer.outer.onset)
        outer = answer.outer.grown(lost - answer.lost(first, started), corroding - started, patches * (1.0 + self.crumble.at(held.site, seed + 61.0, octaves=3.0)))
        ahead = fading(since * rate * self.fronts.speed * -1.0, self.bleed)
        soaked = msgspec.structs.replace(outer, thickness=outer.thickness + ahead * self.stain * (1.0 - fading(years, 2.0)))

        _, dug, _ = self.pits.cover(held.stock, seed + 63.0, pit * 0.12)
        eaten = msgspec.structs.replace(held.carved(lost + dug * self.digging * (1.0 - fading(corroding, 5.0)), pit, deviation=pit * 0.01), age=held.age)
        crusted = eaten.laid(inner, grain).laid(soaked, grain, deviation=outer.thickness * 0.2)
        return msgspec.structs.replace(crusted, pores=mix(outer.opacity, held.pores, 0.35), hardness=mix(outer.opacity, held.hardness, held.hardness * 0.6))


class Tarnish(Process, frozen=True, kw_only=True):
    """Grows a film thinner than light is long on bright metal, which colors it straw, violet and blue as it thickens."""

    age: Annotated[Years, msgspec.Meta(description="Time since it was polished")] = 1.0
    growth: Annotated[Amount, msgspec.Meta(description="Share of the last thickness the film gains in a year", extra={"unit": "1/a"}), usual(0.05, 5.0)] = 0.8
    wear: Annotated[Amount, msgspec.Meta(description="Share of the film hands or cloths rub off in a year", extra={"unit": "1/a"}), usual(0.0, 5.0)] = 0.0
    limit: Annotated[Length, msgspec.Meta(description="Thickness it stops at"), usual(0.00000002, 0.0000004)] = 0.00000012
    ior: Ior = 2.6
    unevenness: Annotated[Variation, msgspec.Meta(description="Change of its growth")] = Variation(amount=0.35, wavelength=0.04)
    dulling: Annotated[Share, msgspec.Meta(description="Share of the light a full film takes")] = 0.15
    preference: Preference = Preference(edge=0.4, pit=0.4, moisture=1.0, reach=0.01, places=Variation())

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Follows growth against wear from the film the metal already had."""
        gained = self.preference.rate(held, seed + 1.0) * self.unevenness.factor(held.stock, seed) * self.growth
        settled = gained / (gained + self.wear)
        share = settled + (held.thin_film_thickness / self.limit - settled) * fading((gained + self.wear) * held.years(self.age) * held.bare, 1.0)
        dulled = msgspec.structs.replace(held.body, color=held.body.color * (1.0 - clamp(share) * self.dulling))
        return msgspec.structs.replace(held, body=dulled, thin_film_thickness=positive(share) * self.limit, thin_film_ior=number(self.ior))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Alloy", "Climate", "Corroding", "Corrosion", "Metal", "Tarnish"]
