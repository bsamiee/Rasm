"""Clay formed by hand or machine, fired in lots, and glazed."""

from functools import reduce
from math import tau
from typing import Annotated

import bpy
import msgspec

from rasm.materials.patterns.fields import bodies, deviate, gathered, patches, profile, ruggedness, strands
from rasm.materials.patterns.processes import Amount, Layer, Length, number, Offset, Process, Share, Substance, SurfaceState, Temperature
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.nodes.expressions.terms import clamped, Expr, math, mixed, positive, rgba, Scalar, vector, xyz
from rasm.nodes.expressions.textures import WhiteNoise

# --- [TYPES] ----------------------------------------------------------------------------

type Warming = Annotated[Scalar, msgspec.Meta(ge=-400.0, le=400.0, extra={"unit": "K"})]


class Marks(msgspec.Struct, frozen=True, kw_only=True):
    """Strokes the wire, the die or the mold drew along a face."""

    share: Annotated[Share, msgspec.Meta(description="Share of the face they cover")] = 0.18
    length: Annotated[Length, msgspec.Meta(description="Length of a stroke", extra={"usual": (0.005, 0.1)})] = 0.035
    width: Annotated[Length, msgspec.Meta(description="Breadth of the widest stroke", extra={"usual": (0.0003, 0.004)})] = 0.0012
    depth: Annotated[Length, msgspec.Meta(description="Depth of the deepest", extra={"usual": (0.0, 0.001)})] = 0.00025
    stray: Annotated[Length, msgspec.Meta(description="Distance strokes stray from their line")] = 0.002


class Creases(msgspec.Struct, frozen=True, kw_only=True):
    """Folds where clay thrown into a mold closed over itself."""

    share: Annotated[Share, msgspec.Meta(description="Share of the face that folded")] = 0.35
    distance: Annotated[Length, msgspec.Meta(description="Distance between folds", extra={"usual": (0.01, 0.06)})] = 0.022
    width: Annotated[Length, msgspec.Meta(description="Breadth of a fold", extra={"usual": (0.0005, 0.005)})] = 0.0018
    depth: Annotated[Length, msgspec.Meta(description="Depth of a fold", extra={"usual": (0.0, 0.003)})] = 0.0011
    stretch: Annotated[Amount, msgspec.Meta(description="Length of a fold along the piece over its distance to the next")] = 2.2


class Forming(Process, frozen=True, kw_only=True):
    """Shapes clay in a sanded mold or through a die, and dries it."""

    marks: Marks = Marks()
    creases: Creases = Creases()
    swell: Annotated[Length, msgspec.Meta(description="Standard deviation of the face from flat", extra={"usual": (0.0, 0.002)})] = 0.0006
    reach: Annotated[Length, msgspec.Meta(description="Distance between swells", extra={"usual": (0.02, 0.1)})] = 0.07
    raggedness: Annotated[Share, msgspec.Meta(description="Departure each halving keeps", extra={"usual": (0.4, 0.7)})] = 0.55
    sand: Annotated[Share, msgspec.Meta(description="Share of the face the sand of the mold bonded to")] = 0.12
    grain: Annotated[Length, msgspec.Meta(description="Breadth of that sand", extra={"usual": (0.0003, 0.002)})] = 0.0009
    sand_color: Color = (0.56, 0.43, 0.29, 1.0)
    pits: Annotated[Share, msgspec.Meta(description="Share of the face lost where grains fell or burned out")] = 0.05
    pit: Annotated[Length, msgspec.Meta(description="Diameter of the largest pit", extra={"usual": (0.001, 0.008)})] = 0.0035
    cracked: Annotated[Share, msgspec.Meta(description="Share of pieces that cracked as they dried", extra={"usual": (0.0, 0.05)})] = 0.03
    gape: Annotated[Length, msgspec.Meta(description="Width of a drying crack", extra={"usual": (0.0002, 0.001)})] = 0.0006

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Folds, scores, sands and cracks each piece in its own place of the stock."""
        seed, stock = held.object + self.seed, held.stock
        folds, tool = self.creases, self.marks
        swelling = ruggedness(stock, self.reach, self.raggedness, seed=seed) * self.swell

        bent = stock + xyz(y=ruggedness(stock, math("MULTIPLY", folds.distance, 2.0), seed=seed + 1.0, octaves=2.0) * folds.distance * 0.5)
        lines = abs(ruggedness(bent / xyz(folds.stretch, 1.0, 1.0), folds.distance, 0.45, seed=seed + 2.0, octaves=3.0)) * folds.distance * 0.3
        folded = patches(ruggedness(stock, self.reach, 0.5, seed=seed + 3.0), folds.share, 0.8)
        crease = positive(1.0 - lines * 2.0 / folds.width) ** 1.5 * folded * folds.depth

        strokes = strands(stock, tool.length, tool.width, tool.share, stray=tool.stray, seed=seed + 4.0)
        scored = reduce(lambda total, stroke: total + stroke.pressure * mixed(stroke.marks["Red"], 0.3, 1.0), strokes, number(0.0)) * tool.depth

        dried = held.draw(self.seed, 5.0)
        across = vector("DOT_PRODUCT", held.within, xyz(math("COSINE", dried["Green"] * tau), math("SINE", dried["Green"] * tau)))
        split = abs(across + ruggedness(stock, 0.03, 0.6, seed=seed + 6.0) * 0.004)
        gash = positive(1.0 - split * 2.0 / self.gape) * (dried["Red"] < self.cracked) * self.gape * 3.0

        lost, sunk, _ = gathered(bodies(stock, self.pit, self.pits, raggedness=0.3, seed=seed + 7.0), math("MULTIPLY", self.pit, 0.1))
        stuck, proud, shade = gathered(bodies(stock, self.grain, self.sand, halvings=1, seed=seed + 8.0), math("MULTIPLY", self.grain, 0.15))
        sanded = Substance.of(self.sand_color, 0.75).toned(mixed(shade, 0.6, 1.3)).over(held.body, stuck * (1.0 - lost))
        shaped = msgspec.structs.replace(held, body=sanded).raised(swelling, self.reach, deviation=self.swell)
        marked = shaped.raised(crease * -1.0 - gash, folds.width, deviation=math("MULTIPLY", folds.depth, 0.2)).raised(scored * -1.0, tool.width, deviation=math("MULTIPLY", tool.depth, 0.3))
        return marked.raised(sunk * -0.8, self.pit, deviation=math("MULTIPLY", self.pit, 0.02)).raised(proud * 0.6, self.grain, deviation=math("MULTIPLY", self.grain, 0.05))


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

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds the heat each place reached, and answers it in the heart first and then in the skin."""
        seed = held.object + self.seed
        draws, flicker = held.draw(self.seed, 1.0), held.draw(self.seed, 2.0)
        place = ruggedness(held.center, self.gathering, 0.5, seed=seed + 3.0, octaves=2.0)
        apart = math("SQRT", math("SUBTRACT", 1.0, math("POWER", self.likeness, 2.0)))

        def ranked(own: Expr, /) -> Expr:
            """Uniform rank of a piece, drawn toward those around it."""
            return 1.0 / (1.0 + math("EXPONENT", (place * self.likeness + deviate(own) * apart) * -1.702))

        weights = tuple(number(lot.weight) for lot in self.lots)
        target = ranked(draws["Red"]) * reduce(lambda total, weight: total + weight, weights)

        def picked(state: tuple[Expr, Expr, Expr, Expr], entry: tuple[int, Lot, Expr], /) -> tuple[Expr, Expr, Expr, Expr]:
            (below, index, heat, tint), (order, lot, weight) = state, entry
            chosen = target > below
            toned = mixed(0.0, lot.tint, lot.tint, socket_type=bpy.types.NodeSocketColor) * math("EXPONENT", deviate(draws["Blue"]) * lot.stray)
            return below + weight, mixed(chosen, index, float(order)), mixed(chosen, heat, lot.heat), mixed(chosen, tint, toned)

        start = number(0.0), number(0.0), number(0.0), rgba(1.0, 1.0, 1.0)
        _, lot, warmer, tint = reduce(picked, zip(range(len(self.lots)), self.lots, weights, strict=True), start)

        axis = held.within / held.half_extent
        length = axis["X"] * (flicker["Red"] - 0.5) * self.ends
        across = ruggedness(held.stock, 0.05, 0.6, seed=seed + 4.0) * self.drift
        reached = deviate(ranked(draws["Green"])) * self.spread + warmer + self.temperature
        licked = patches(ruggedness(held.stock, self.flame.reach, 0.55, seed=seed + 5.0) + deviate(flicker["Green"]) * 0.6, 0.5, math("MULTIPLY", self.flame.front, 4.0))
        scorched = math("EXPONENT", math("MINIMUM", held.edge_distance, 0.0) / self.margin) * self.rim
        surface_heat = reached + length + across + scorched + licked * (flicker["Blue"] < self.flame.share) * self.flame.heat

        clay = held.body
        core = self._tinted(clay, reached, tint)
        starved = msgspec.structs.replace(core, color=core.color * self.heart)
        shown = self._tinted(clay, surface_heat, tint)
        closed = clamped((surface_heat - self.maturity) / self.range)
        fired = msgspec.structs.replace(
            held, body=starved, lot=lot, heat=surface_heat, pores=held.pores * (1.0 - closed * 0.85), hardness=clamped(held.hardness + (surface_heat - self.maturity) / self.range * 0.12)
        )
        crown = positive(1.0 - vector("DOT_PRODUCT", axis, axis) * 0.5) * clamped((reached - self.maturity) / self.range) * self.bow
        return fired.coated(Layer(substance=shown, thickness=number(self.skin), hiding=math("MULTIPLY", self.skin, 0.25))).raised(crown)

    def _tinted(self, clay: Substance, heat: Expr, tint: Expr, /) -> Substance:
        """Clay in the color and gloss a heat leaves, passing through its own color at maturity."""
        over = clamped((heat - self.maturity) / self.range, -1.0, 1.0)
        cool, hot = positive(over * -1.0), positive(over)
        color = clay.color * tint * mixed(cool, (1.0, 1.0, 1.0, 1.0), self.soft) * mixed(hot, (1.0, 1.0, 1.0, 1.0), self.hard)
        return msgspec.structs.replace(clay, color=color, roughness=mixed(hot, clay.roughness, self.sintered))


class Glaze(Process, frozen=True, kw_only=True):
    """Melts glass over a fired body, which thins on an arris, pools in a hollow and shows the clay through it."""

    color: Annotated[Color, msgspec.Meta(description="Color light keeps on its way through one millimeter and back")] = (0.60, 0.80, 0.72, 1.0)
    thickness: Annotated[Length, msgspec.Meta(description="Mean thickness fired", extra={"usual": (0.0001, 0.0015)})] = 0.0004
    unevenness: Annotated[Share, msgspec.Meta(description="Change of thickness from place to place", extra={"usual": (0.0, 0.4)})] = 0.15
    cover: Annotated[Share, msgspec.Meta(description="1 where glaze was laid. A picture or an attribute linked here leaves clay bare")] = 1.0
    leveling: Annotated[Share, msgspec.Meta(description="How far the melt filled the relief beneath it")] = 0.8
    pool: Annotated[Length, msgspec.Meta(description="Deepest it stands in a hollow", extra={"usual": (0.0005, 0.004)})] = 0.0016
    thinning: Annotated[Share, msgspec.Meta(description="Share of the thickness an arris lost")] = 0.6
    margin: Annotated[Length, msgspec.Meta(description="Distance from the arris over which it thins", extra={"usual": (0.001, 0.01)})] = 0.0035
    clouding: Annotated[Share, msgspec.Meta(description="Share of light turned back within the glass, 1 for an opaque glaze")] = 0.08
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of the glass", extra={"usual": (0.02, 0.4)})] = 0.06
    ior: Ior = 1.51
    pinholes: Annotated[Share, msgspec.Meta(description="Share of the face where bubbles broke as the melt set", extra={"usual": (0.0, 0.03)})] = 0.004
    pinhole: Annotated[Length, msgspec.Meta(description="Diameter of the largest", extra={"usual": (0.0002, 0.002)})] = 0.0009

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Levels a film over the relief it meets, so it is deep in what lies low and thin on what stands proud."""
        seed = held.object + self.seed
        rim = math("EXPONENT", math("MINIMUM", held.edge_distance, 0.0) / self.margin) * self.thinning
        laid = positive(1.0 + ruggedness(held.stock, 0.03, 0.4, seed=seed, octaves=2.0) * self.unevenness) * (1.0 - rim) * self.thickness
        inside = 1.0 - profile(held.edge_distance, (0.0, math("MULTIPLY", self.margin, 0.3)))
        film = math("MINIMUM", positive(laid + held.hollow * self.leveling), self.pool) * inside * self.cover
        glass = Layer(substance=Substance.of(self.color, self.roughness, ior=self.ior), thickness=film, hiding=number(0.001), clear=number(1.0) - self.clouding)
        mouth, sunk, _ = gathered(bodies(held.stock, self.pinhole, self.pinholes, halvings=1, seed=seed + 2.0), math("MULTIPLY", self.pinhole, 0.2))
        return held.glazed(glass).carved(mouth * sunk * 2.0, self.pinhole)


class GlazeSpeckle(Process, frozen=True, kw_only=True):
    """Lets iron in the body bleed into a glaze as dark specks that run with it."""

    color: Color = (0.10, 0.045, 0.02, 1.0)
    share: Annotated[Share, msgspec.Meta(description="Share of the face", extra={"usual": (0.0, 0.1)})] = 0.02
    size: Annotated[Length, msgspec.Meta(description="Diameter of the largest speck", extra={"usual": (0.0003, 0.003)})] = 0.0012
    running: Annotated[Amount, msgspec.Meta(description="Length of a speck over its breadth where the melt ran")] = 1.6

    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Lays each speck in the glass, faded toward its outline."""
        drawn = held.stock / xyz(1.0, self.running, 1.0)
        strewn = bodies(drawn, self.size, self.share, raggedness=0.3, seed=held.object + self.seed)
        cover, _, _ = gathered(strewn, math("MULTIPLY", self.size, 0.5))
        shade = WhiteNoise().node(held.element, socket="Value")
        return held.coated(Layer(substance=Substance.of(self.color, 0.1), thickness=cover * mixed(shade, 0.00002, 0.00005), hiding=number(0.00003)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Creases", "Firing", "Flame", "Forming", "Glaze", "GlazeSpeckle", "Lot", "Marks"]
