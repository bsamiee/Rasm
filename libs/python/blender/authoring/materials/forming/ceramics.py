"""Clay formed by hand or machine, fired in lots, and glazed."""

from functools import reduce
from math import tau
from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import allotted, Amount, Coverage, deviate, Length, likened, Offset, Population, profile, Relief, ruggedness, Share, Strokes, Temperature, Variation
from rasm.materials.forming.processes import Layer, number, Process, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math

# --- [TYPES] ----------------------------------------------------------------------------

type Warming = Annotated[Input[float], msgspec.Meta(ge=-400.0, le=400.0, extra={"unit": "K"})]


class Creases(msgspec.Struct, frozen=True, kw_only=True):
    """Folds where clay thrown into a mold closed over itself."""

    place: Annotated[Coverage, msgspec.Meta(description="Part of the face that folded")] = Coverage(share=0.35, size=0.07, raggedness=0.5, border=0.8)
    distance: Annotated[Length, msgspec.Meta(description="Distance between folds", extra={"usual": (0.01, 0.06)})] = 0.022
    width: Annotated[Length, msgspec.Meta(description="Breadth of a fold", extra={"usual": (0.0005, 0.005)})] = 0.0018
    depth: Annotated[Length, msgspec.Meta(description="Depth of a fold", extra={"usual": (0.0, 0.003)})] = 0.0011
    stretch: Annotated[Amount, msgspec.Meta(description="Length of a fold along the piece over its distance to the next")] = 2.2


class Forming(Process, frozen=True, kw_only=True):
    """Shapes clay in a sanded mold or through a die, and dries it."""

    marks: Annotated[Strokes, msgspec.Meta(description="Strokes the wire, the die or the mold drew along a face")] = Strokes()
    creases: Creases = Creases()
    swell: Annotated[Relief, msgspec.Meta(description="Departure of the face from flat")] = Relief(height=0.0006, wavelength=0.07)
    sand: Annotated[Population, msgspec.Meta(description="Sand of the mold that bonded to the face")] = Population(size=0.0009, share=0.12, halvings=1)
    sand_color: Color = (0.56, 0.43, 0.29, 1.0)
    pits: Annotated[Population, msgspec.Meta(description="Hollows where grains fell or burned out")] = Population(size=0.0035, share=0.05, raggedness=0.3)
    cracked: Annotated[Share, msgspec.Meta(description="Share of pieces that cracked as they dried", extra={"usual": (0.0, 0.05)})] = 0.03
    gape: Annotated[Length, msgspec.Meta(description="Width of a drying crack", extra={"usual": (0.0002, 0.001)})] = 0.0006

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Folds, scores, sands and cracks each piece in its own place of the stock."""
        stock = held.stock
        folds, tool = self.creases, self.marks
        bent = stock + combine_xyz(y=ruggedness(stock, folds.distance * 2.0, seed=seed + 1.0, octaves=2.0) * folds.distance * 0.5)
        lines = abs(ruggedness(bent / combine_xyz(folds.stretch, 1.0, 1.0), folds.distance, 0.45, seed=seed + 2.0, octaves=3.0)) * folds.distance * 0.3
        crease = positive(1.0 - lines * 2.0 / folds.width) ** 1.5 * folds.place.over(stock, seed + 3.0) * folds.depth

        scored = reduce(lambda total, stroke: total + stroke.pressure * mix(stroke.marks["Red"], 0.3, 1.0), tool.drawn(stock, seed + 4.0), number(0.0)) * tool.depth

        dried = held.draw(seed, 5.0)
        across = vector_math("DOT_PRODUCT", held.within, combine_xyz(math("COSINE", dried["Green"] * tau), math("SINE", dried["Green"] * tau)))
        split = abs(across + ruggedness(stock, 0.03, 0.6, seed=seed + 6.0) * 0.004)
        gash = positive(1.0 - split * 2.0 / self.gape) * (dried["Red"] < self.cracked) * self.gape * 3.0

        pit, grain = self.pits.size, self.sand.size
        lost, sunk, _ = self.pits.cover(stock, seed + 7.0, pit * 0.1)
        stuck, proud, shade = self.sand.cover(stock, seed + 8.0, grain * 0.15)
        sanded = Substance.of(self.sand_color, 0.75).toned(mix(shade, 0.6, 1.3)).over(held.body, stuck * (1.0 - lost))
        shaped = msgspec.structs.replace(held, body=sanded).roughened(self.swell, stock, seed)
        marked = shaped.raised(crease * -1.0 - gash, folds.width, deviation=folds.depth * 0.2).raised(scored * -1.0, tool.width, deviation=tool.depth * 0.3)
        return marked.raised(sunk * -0.8, pit, deviation=pit * 0.02).raised(proud * 0.6, grain, deviation=grain * 0.05)


class Lot(msgspec.Struct, frozen=True, kw_only=True):
    """Pieces of one clay from one part of the kiln."""

    weight: Annotated[Amount, msgspec.Meta(description="Share of the pieces, against the weights of the other lots")] = 1.0
    heat: Annotated[Warming, msgspec.Meta(description="Difference from the temperature of the kiln")] = 0.0
    tint: Annotated[Color, msgspec.Meta(description="Tint of the clay")] = (1.0, 1.0, 1.0, 1.0)
    stray: Annotated[Share, msgspec.Meta(description="Standard deviation of tone within the lot", extra={"usual": (0.0, 0.3)})] = 0.08


class Flame(msgspec.Struct, frozen=True, kw_only=True):
    """Places the flame licked."""

    share: Annotated[Share, msgspec.Meta(description="Share of pieces it reached", extra={"usual": (0.0, 0.4)})] = 0.14
    heat: Annotated[Warming, msgspec.Meta(description="Heat it added")] = 90.0
    reach: Annotated[Length, msgspec.Meta(description="Size of a licked patch", extra={"usual": (0.05, 0.2)})] = 0.11
    front: Annotated[Share, msgspec.Meta(description="Share of that size over which it fades")] = 0.5


class Firing(Process, frozen=True, kw_only=True):
    """Fires pieces in lots, one heat deciding their color, gloss, pores, hardness and bow."""

    temperature: Annotated[Temperature, msgspec.Meta(description="Temperature the middle of the kiln reached", extra={"usual": (1150.0, 1420.0)})] = 1290.0
    maturity: Annotated[Temperature, msgspec.Meta(description="Temperature at which the clay keeps its own color")] = 1290.0
    range: Annotated[Temperature, msgspec.Meta(description="Distance from there to the soft and to the hard tint", extra={"usual": (60.0, 160.0)})] = 110.0
    spread: Annotated[Warming, msgspec.Meta(description="Standard deviation between pieces", extra={"usual": (5.0, 45.0)})] = 24.0
    drift: Annotated[Warming, msgspec.Meta(description="Standard deviation across one piece", extra={"usual": (5.0, 45.0)})] = 14.0
    ends: Annotated[Warming, msgspec.Meta(description="Difference from one end of a piece to the other")] = 30.0
    rim: Annotated[Warming, msgspec.Meta(description="Heat added at an arris")] = 14.0
    margin: Annotated[Length, msgspec.Meta(description="Distance the heat of an arris reaches in", extra={"usual": (0.002, 0.02)})] = 0.008
    soft: Annotated[Color, msgspec.Meta(description="Tint of clay fired one range too low")] = (1.45, 1.35, 1.15, 1.0)
    hard: Annotated[Color, msgspec.Meta(description="Tint of clay fired one range too high")] = (0.36, 0.34, 0.42, 1.0)
    heart: Annotated[Color, msgspec.Meta(description="Tint of the body below the skin, starved of air")] = (0.72, 0.66, 0.68, 1.0)
    skin: Annotated[Length, msgspec.Meta(description="Depth of the skin, below which a chip shows the heart", extra={"usual": (0.0002, 0.003)})] = 0.0008
    sintered: Annotated[Share, msgspec.Meta(description="Roughness of a skin fired one range too high", extra={"usual": (0.15, 0.85)})] = 0.42
    bow: Annotated[Offset, msgspec.Meta(description="Rise of the middle of a piece fired one range too high", extra={"usual": (-0.003, 0.003)})] = 0.0012
    likeness: Annotated[Share, msgspec.Meta(description="How far neighbors come from one lot and one heat")] = 0.25
    gathering: Annotated[Length, msgspec.Meta(description="Size of a place whose pieces resemble each other", extra={"usual": (0.2, 3.0)})] = 0.7
    flame: Flame = Flame()
    lots: tuple[Lot, ...] = (Lot(weight=0.76), Lot(weight=0.17, heat=-45.0, tint=(1.18, 1.1, 0.96, 1.0)), Lot(weight=0.07, heat=95.0, tint=(0.92, 0.9, 0.95, 1.0)))

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Finds the heat each place reached, and answers it in the heart first and then in the skin."""
        draws, flicker = held.draw(seed, 1.0), held.draw(seed, 2.0)
        place = ruggedness(held.center, self.gathering, 0.5, seed=seed + 3.0, octaves=2.0)
        read = allotted(likened(draws["Red"], place, self.likeness), (lot.weight for lot in self.lots))
        lot, warmer = read(map(float, range(len(self.lots)))), read(lot.heat for lot in self.lots)
        tint = read(lot.tint for lot in self.lots) * math("EXPONENT", deviate(draws["Blue"]) * read(lot.stray for lot in self.lots))

        axis = held.within / held.half_extent
        length = axis["X"] * (flicker["Red"] - 0.5) * self.ends
        across = ruggedness(held.stock, 0.05, 0.6, seed=seed + 4.0) * self.drift
        reached = deviate(likened(draws["Green"], place, self.likeness)) * self.spread + warmer + self.temperature
        licked = Coverage(share=0.5, size=self.flame.reach, border=self.flame.front * 4.0).over(held.stock, seed + 5.0, shift=deviate(flicker["Green"]) * 0.6)
        scorched = held.arris(self.margin) * self.rim
        surface_heat = reached + length + across + scorched + licked * (flicker["Blue"] < self.flame.share) * self.flame.heat

        clay = held.body
        core = self._tinted(clay, reached, tint)
        starved = msgspec.structs.replace(core, color=core.color * self.heart)
        shown = self._tinted(clay, surface_heat, tint)
        closed = clamp((surface_heat - self.maturity) / self.range)
        fired = msgspec.structs.replace(
            held, body=starved, lot=lot, heat=surface_heat, pores=held.pores * (1.0 - closed * 0.85), hardness=clamp(held.hardness + (surface_heat - self.maturity) / self.range * 0.12)
        )
        crown = positive(1.0 - vector_math("DOT_PRODUCT", axis, axis) * 0.5) * clamp((reached - self.maturity) / self.range) * self.bow
        return fired.coated(Layer(substance=shown, thickness=number(self.skin), hiding=number(self.skin * 0.25))).raised(crown)

    def _tinted(self, clay: Substance, heat: Expr, tint: Expr, /) -> Substance:
        """Clay in the color and gloss a heat leaves, passing through its own color at maturity."""
        over = clamp((heat - self.maturity) / self.range, -1.0, 1.0)
        cool, hot = positive(over * -1.0), positive(over)
        color = clay.color * tint * mix(cool, (1.0, 1.0, 1.0, 1.0), self.soft) * mix(hot, (1.0, 1.0, 1.0, 1.0), self.hard)
        return msgspec.structs.replace(clay, color=color, roughness=mix(hot, clay.roughness, self.sintered))


class Glaze(Process, frozen=True, kw_only=True):
    """Melts glass over a fired body, which thins on an arris, pools in a hollow and shows the clay through it."""

    color: Annotated[Color, msgspec.Meta(description="Color light keeps on its way through one millimeter and back")] = (0.60, 0.80, 0.72, 1.0)
    thickness: Annotated[Length, msgspec.Meta(description="Mean thickness fired", extra={"usual": (0.0001, 0.0015)})] = 0.0004
    unevenness: Annotated[Variation, msgspec.Meta(description="Change of that thickness")] = Variation(amount=0.15, raggedness=0.4)
    cover: Annotated[Share, msgspec.Meta(description="1 where glaze was laid. A picture or an attribute linked here leaves clay bare")] = 1.0
    leveling: Annotated[Share, msgspec.Meta(description="How far the melt filled the relief beneath it")] = 0.8
    pool: Annotated[Length, msgspec.Meta(description="Deepest it stands in a hollow", extra={"usual": (0.0005, 0.004)})] = 0.0016
    thinning: Annotated[Share, msgspec.Meta(description="Share of the thickness an arris lost")] = 0.6
    margin: Annotated[Length, msgspec.Meta(description="Distance from the arris over which it thins", extra={"usual": (0.001, 0.01)})] = 0.0035
    clouding: Annotated[Share, msgspec.Meta(description="Share of light turned back within the glass, 1 for an opaque glaze")] = 0.08
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of the glass", extra={"usual": (0.02, 0.4)})] = 0.06
    ior: Ior = 1.51
    pinholes: Annotated[Population, msgspec.Meta(description="Holes where bubbles broke as the melt set")] = Population(size=0.0009, share=0.004, halvings=1)

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Levels a film over the relief it meets, so it is deep in what lies low and thin on what stands proud."""
        laid = positive(1.0 + self.unevenness.at(held.stock, seed, octaves=2.0)) * (1.0 - held.arris(self.margin) * self.thinning) * self.thickness
        inside = 1.0 - profile(held.edge_distance, (0.0, self.margin * 0.3))
        film = math("MINIMUM", positive(laid + held.hollow * self.leveling), self.pool) * inside * self.cover
        glass = Layer.of(self.color, self.roughness, film, 0.001, ior=self.ior, clear=1.0 - self.clouding)
        mouth, sunk, _ = self.pinholes.cover(held.stock, seed + 2.0, self.pinholes.size * 0.2)
        return held.glazed(glass).carved(mouth * sunk * 2.0, self.pinholes.size)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Firing", "Forming", "Glaze"]
