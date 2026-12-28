"""What blades, hammers, abrasives and feet leave on a face, whatever it is made of."""

from enum import Enum
from functools import reduce
from math import pi
from statistics import NormalDist
from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import patches, resolved, ruggedness, strands
from rasm.materials.forming.processes import Amount, Angle, Length, number, Offset, Place, Process, Share, Substance, SurfaceState
from rasm.nodes.expressions.conditions import menu_switches
from rasm.nodes.expressions.textures import Voronoi, WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math, vector_rotate
from rasm.nodes.interfaces.sockets import Fixed

# --- [TYPES] ----------------------------------------------------------------------------


class SawMarks(Process, frozen=True, kw_only=True):
    """Scores each piece where the blade that cut it advanced, or stands those scores proud, as a cast of sawn boards does."""

    pitch: Annotated[Length, msgspec.Meta(description="Distance between two passes of the blade", extra={"usual": (0.001, 0.01)})] = 0.004
    depth: Annotated[Offset, msgspec.Meta(description="Depth of the deepest score, standing proud below 0", extra={"usual": (-0.0005, 0.0005)})] = 0.00015
    angle: Annotated[Angle, msgspec.Meta(description="Direction the blade ran in, from the length of a piece")] = pi / 2.0
    radius: Annotated[Length, msgspec.Meta(description="Radius of a disc, 0 for a wire or a band that cuts straight", extra={"usual": (0.0, 0.6)})] = 0.0
    unevenness: Annotated[Share, msgspec.Meta(description="How much fainter some scores are than others")] = 0.7
    shake: Annotated[Share, msgspec.Meta(description="Departure of a score from its line, over the pitch", extra={"usual": (0.0, 0.4)})] = 0.12
    faded: Annotated[Share, msgspec.Meta(description="Share of the face where a later tool or the set of the blade left none")] = 0.3

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Counts passes across the way the blade ran, bowed by its radius, and draws the depth of each."""
        seed, own = held.object + self.seed, held.draw(self.seed, 1.0)
        local = vector_rotate(held.within, math("MULTIPLY", self.angle, -1.0))
        bowed = local["Y"] + local["X"] * local["X"] / math("MULTIPLY", self.radius, 2.0)
        wandered = ruggedness(held.stock, math("MULTIPLY", self.pitch, 10.0), 0.5, seed=seed, octaves=3.0) * self.shake
        place = bowed / self.pitch + wandered + own["Green"]
        mark = WhiteNoise().node(combine_xyz(math("FLOOR", place), own["Blue"] * 64.0, seed), socket="Value")
        groove = 1.0 - abs(math("FRACT", place) * 2.0 - 1.0)
        kept = 1.0 - patches(ruggedness(held.stock, math("MULTIPLY", self.pitch, 25.0), 0.5, seed=seed + 1.0), self.faded, 0.8)
        cut = groove * groove * mix(self.unevenness, 1.0, mark) * kept * self.depth
        return held.pressed(cut * -1.0, self.pitch, deviation=math("MULTIPLY", math("ABSOLUTE", self.depth), 0.25))


class ToolPath(Enum):
    """Way a tool moved over a piece."""

    STRAIGHT = "Along one direction, as a planer or a lathe along a shaft"
    ROUND = "Around a middle, as a lathe over the end of a shaft or a spinning pad"


class Machined(Process, frozen=True, kw_only=True):
    """Cuts each piece down with the tip of a tool, pass beside pass, the ridges between them catching the light."""

    path: Annotated[ToolPath | Expr, msgspec.Meta(description="Way the tool moved")] = ToolPath.STRAIGHT
    middle: Annotated[Place, msgspec.Meta(description="Middle of a round path, from the middle of a piece")] = (0.0, 0.0, 0.0)
    angle: Annotated[Angle, msgspec.Meta(description="Direction of a straight path, from the length of a piece")] = 0.0
    crossing: Annotated[Angle, msgspec.Meta(ge=0.0, description="Angle between two sets of straight passes, 0 for one set")] = 0.0
    feed: Annotated[Length, msgspec.Meta(description="Distance between passes", extra={"usual": (0.00005, 0.003)})] = 0.0005
    nose: Annotated[Length, msgspec.Meta(description="Radius of the tip, less for sharper ridges", extra={"usual": (0.0001, 0.01)})] = 0.0012
    runout: Annotated[Length, msgspec.Meta(description="Farthest one pass cuts below the next", extra={"usual": (0.0, 0.00001)})] = 0.000002
    depth: Annotated[Length, msgspec.Meta(description="Stock taken off above the ridges", extra={"usual": (0.0, 0.002)})] = 0.0

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Finds the pass each place was cut by, and how far it lies from the middle of that pass."""
        seed = held.object + self.seed
        out = vector_math("SUBTRACT", held.within, self.middle)
        spoke = vector_math("NORMALIZE", combine_xyz(out["X"], out["Y"]))
        ridge = math("DIVIDE", math("MULTIPLY", self.feed, self.feed), math("MULTIPLY", self.nose, 8.0))

        def passed(across: Expr, stream: float, /) -> Expr:
            """Depth one set of passes cuts below its highest ridges."""
            place = across / self.feed
            line = math("FLOOR", place)
            aside = (place - line - 0.5) * 2.0
            return ridge * (1.0 - aside * aside) + WhiteNoise().node(combine_xyz(line, held.draw(self.seed, 1.0)["Red"] * 64.0, seed + stream), socket="Value") * self.runout

        def straight(turn: Input[float], stream: float, /) -> Expr:
            return passed(vector_rotate(held.within, math("MULTIPLY", turn, -1.0))["Y"], stream)

        half = math("MULTIPLY", self.crossing, 0.5)
        crossed = math("MAXIMUM", straight(math("ADD", self.angle, half), 1.0), straight(math("SUBTRACT", self.angle, half), 2.0))
        single = mix(math("GREATER_THAN", self.crossing, 0.0), straight(self.angle, 1.0), crossed)
        heading = held.turn + self.angle
        cut, lay = menu_switches(
            self.path,
            {
                ToolPath.STRAIGHT: (single, combine_xyz(math("COSINE", heading), math("SINE", heading))),
                ToolPath.ROUND: (passed(vector_math("LENGTH", combine_xyz(out["X"], out["Y"])), 3.0), vector_rotate(combine_xyz(spoke["Y"] * -1.0, spoke["X"]), held.turn)),
            },
        )
        worked = held.carved(cut + self.depth, self.feed, deviation=ridge * 0.3)
        aligned = abs(math("COSINE", self.crossing)) * (1.0 - resolved(held.footprint, self.feed)) * 0.85
        return msgspec.structs.replace(worked, lay=lay, anisotropy=aligned)


class Blows(Process, frozen=True, kw_only=True):
    """Strikes a face all over with a hammer, a point or shot, each dent meeting those beside it in a ridge."""

    size: Annotated[Length, msgspec.Meta(description="Distance between dents", extra={"usual": (0.0002, 0.04)})] = 0.006
    slope: Annotated[Amount, msgspec.Meta(description="Steepest slope of a dent's wall, its depth a quarter of that over its width", extra={"usual": (0.03, 0.8)})] = 0.35
    spread: Annotated[Share, msgspec.Meta(description="How far dents miss an even row")] = 0.9
    softness: Annotated[Share, msgspec.Meta(description="How far a ridge between two passes rounds off, over the depth of a dent")] = 0.2
    share: Annotated[Share, msgspec.Meta(description="Share of the face the tool reached. Link a painted path here")] = 1.0
    patch: Annotated[Length, msgspec.Meta(description="Size of the places it reached", extra={"usual": (0.05, 2.0)})] = 0.3
    bruising: Annotated[Share, msgspec.Meta(description="How far a struck face whitens, as crushed stone does")] = 0.0
    passes: Annotated[int, Fixed] = 2

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Lets each pass, finer than the last, cut into what the ones before it left."""
        seed = held.object + self.seed
        reached = patches(ruggedness(held.site, self.patch, 0.55, seed=seed), self.share, 0.4)
        depth = math("MULTIPLY", self.size, math("MULTIPLY", self.slope, 0.25))

        def struck(floor: Expr, order: int, /) -> Expr:
            """Bowl of the nearest blow, its middle lower the closer the blow landed to the face."""
            pitch = math("MULTIPLY", self.size, 0.72**order)
            distance = Voronoi(scale=1.0, randomness=self.spread).node(held.site / pitch + combine_xyz(seed, order * 7.0, seed + order), socket="Distance")
            bowl = (distance * distance - 0.25) * pitch * self.slope
            return math("SMOOTH_MIN", floor, bowl, math("MULTIPLY", depth, self.softness))

        cut = positive(reduce(struck, range(self.passes), number(0.0)) * -1.0) * reached
        crushed = Substance.of((0.84, 0.84, 0.82, 1.0), 0.95, ior=held.body.ior).over(held.body, reached * self.bruising)
        return msgspec.structs.replace(held, body=crushed).carved(cut, self.size, deviation=math("MULTIPLY", depth, 0.4))


class Scratches(Process, frozen=True, kw_only=True):
    """Draws scratches along one direction or every way, from a few scuffs to a brushed grain whose highlight stretches across it."""

    share: Annotated[Share, msgspec.Meta(description="Share of the face under scratches")] = 0.15
    length: Annotated[Length, msgspec.Meta(description="Length of the longest", extra={"usual": (0.005, 0.5)})] = 0.06
    width: Annotated[Length, msgspec.Meta(description="Breadth of the widest", extra={"usual": (0.00002, 0.002)})] = 0.00025
    depth: Annotated[Length, msgspec.Meta(description="Depth of the deepest", extra={"usual": (0.0, 0.0002)})] = 0.000008
    angle: Annotated[Angle, msgspec.Meta(description="Direction of the strokes, from the length of a piece")] = 0.0
    spread: Annotated[Amount, msgspec.Meta(le=pi, description="Standard deviation of that direction, above 1 for scuffs every way", extra={"unit": "rad", "usual": (0.0, 1.5)})] = 0.03
    stray: Annotated[Length, msgspec.Meta(description="Distance a scratch bends from its line")] = 0.0005
    burr: Annotated[Share, msgspec.Meta(description="Height of the lip thrown up beside a scratch, over its depth")] = 0.25
    unevenness: Annotated[Share, msgspec.Meta(description="Change of pressure between passes of the belt or the hand")] = 0.3
    band: Annotated[Length, msgspec.Meta(description="Width of a pass", extra={"usual": (0.005, 0.2)})] = 0.05
    passes: Annotated[int, Fixed] = 3
    halvings: Annotated[int, Fixed] = 1

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Draws each pass at its own angle, the deepest scratch at a place deciding what is left there."""
        seed = held.object + self.seed
        ranks = tuple(NormalDist().inv_cdf((order + 0.5) / self.passes) for order in range(self.passes))
        lengthwise = vector_rotate(held.within, math("MULTIPLY", self.angle, -1.0))
        pressed = math("EXPONENT", ruggedness(lengthwise / combine_xyz(12.0, 1.0, 1.0), self.band, 0.4, seed=seed, octaves=2.0) * self.unevenness)
        section = math("MULTIPLY_ADD", self.burr, 4.0, 1.0)
        shifted = held.stock - held.within

        def drawn(state: tuple[Expr, Expr], pass_: tuple[int, float], /) -> tuple[Expr, Expr]:
            order, rank = pass_
            turned = vector_rotate(held.within, math("MULTIPLY", math("MULTIPLY_ADD", self.spread, rank, self.angle), -1.0))
            strokes = strands(
                turned + combine_xyz(shifted["X"], shifted["Y"]), self.length, self.width, math("DIVIDE", self.share, self.passes), stray=self.stray, halvings=self.halvings, seed=seed + 20.0 * order
            )
            cuts = tuple(stroke.pressure * (1.0 - stroke.across * stroke.across * section) * mix(stroke.marks["Red"], 0.25, 1.0) for stroke in strokes)
            return reduce(lambda held_, cut: (math("MAXIMUM", held_[0], cut), math("MAXIMUM", held_[1], cut * -1.0)), cuts, state)

        cut, lip = reduce(drawn, enumerate(ranks), (number(0.0), number(0.0)))
        scored = held.pressed((lip * (1.0 - (cut > 0.0)) - cut) * pressed * self.depth, self.width, deviation=math("MULTIPLY", self.depth, 0.4))

        aligned = math("EXPONENT", math("MULTIPLY", math("POWER", self.spread, 2.0), -2.0)) * (1.0 - resolved(held.footprint, self.width)) * self.share * 0.85
        heading = held.turn + self.angle
        return msgspec.structs.replace(
            scored, lay=mix(aligned > held.anisotropy, held.lay, combine_xyz(math("COSINE", heading), math("SINE", heading))), anisotropy=math("MAXIMUM", held.anisotropy, aligned)
        )


class Abrasion(Process, frozen=True, kw_only=True):
    """Rubs a face down from its highest places: a hone, a sander, feet or hands."""

    depth: Annotated[Length, msgspec.Meta(description="Depth below the face the plane reaches", extra={"usual": (0.0, 0.01)})] = 0.0004
    pressure: Annotated[Share, msgspec.Meta(description="How far hard matter is cut to the same plane as soft, 1 for a machine")] = 0.7
    polish: Annotated[Share, msgspec.Meta(description="Share of the roughness it takes where it touched")] = 0.4
    share: Annotated[Share, msgspec.Meta(description="Share of the area it reached. Link a painted path here")] = 1.0
    patch: Annotated[Length, msgspec.Meta(description="Size of the places it reached", extra={"usual": (0.05, 2.0)})] = 0.3

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Cuts only what stands above the plane, so layers survive in hollows and part on crests."""
        reached = patches(ruggedness(held.site, self.patch, 0.55, seed=held.object + self.seed), self.share, 0.6)
        yielding = mix(self.pressure, positive(1.0 - held.hardness), 1.0)
        touched = positive(yielding * self.depth - held.hollow) * reached
        return held.carved(touched, self.patch).polished(clamp(touched * 20000.0) * self.polish)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Abrasion", "Blows", "Machined", "SawMarks", "Scratches", "ToolPath"]
