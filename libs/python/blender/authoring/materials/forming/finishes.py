"""What blades, hammers, abrasives and feet leave on a face, whatever it is made of."""

from enum import Enum
from functools import reduce
from math import pi
from statistics import NormalDist
from typing import Annotated, override

import msgspec

from rasm.materials.forming.fields import draws, patches, resolved, ruggedness, strands
from rasm.materials.forming.processes import Amount, Angle, Length, number, Offset, Place, Process, Share, Substance, SurfaceState
from rasm.nodes.expressions.conditions import menu_switches
from rasm.nodes.expressions.textures import Voronoi
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math, vector_rotate
from rasm.nodes.interfaces.sockets import Fixed

# --- [TYPES] ----------------------------------------------------------------------------


class ToolPath(Enum):
    """Way a tool moved over a piece."""

    STRAIGHT = "Along one direction, as a planer or a lathe along a shaft"
    ROUND = "Around a middle, as a lathe over the end of a shaft or a spinning pad"


class Machined(Process, frozen=True, kw_only=True):
    """Cuts each piece with a saw, a planer or a lathe, pass beside pass, or stands the passes proud, as a cast of sawn boards does."""

    path: Annotated[ToolPath | Expr, msgspec.Meta(description="Way the tool moved")] = ToolPath.STRAIGHT
    middle: Annotated[Place, msgspec.Meta(description="Middle of a round path, from the middle of a piece. A disc saw turned about one its radius below")] = (0.0, 0.0, 0.0)
    angle: Annotated[Angle, msgspec.Meta(description="Direction of a straight path, from the length of a piece")] = 0.0
    crossing: Annotated[Angle, msgspec.Meta(ge=0.0, description="Angle between two sets of straight passes, 0 for one set")] = 0.0
    feed: Annotated[Length, msgspec.Meta(description="Distance between passes", extra={"usual": (0.00005, 0.01)})] = 0.0005
    ridge: Annotated[
        Offset,
        msgspec.Meta(
            description="Height of the ridge between two passes, a groove standing proud below 0. The tip of a tool leaves the square of the feed over eight times its radius",
            extra={"usual": (-0.0005, 0.0005)},
        ),
    ] = 0.000026
    fullness: Annotated[Amount, msgspec.Meta(description="Section of a pass: 1 a sharp score as a saw leaves, 2 the round of a tip, more flatter", extra={"usual": (0.8, 6.0)})] = 2.0
    unevenness: Annotated[Share, msgspec.Meta(description="How much fainter some passes are than others")] = 0.0
    runout: Annotated[Length, msgspec.Meta(description="Farthest one pass cuts below the next", extra={"usual": (0.0, 0.00001)})] = 0.000002
    shake: Annotated[Share, msgspec.Meta(description="Departure of a pass from its line, over the feed", extra={"usual": (0.0, 0.4)})] = 0.0
    faded: Annotated[Share, msgspec.Meta(description="Share of the face where a later tool or the set of the blade left no pass")] = 0.0
    depth: Annotated[Length, msgspec.Meta(description="Stock taken off above the ridges", extra={"usual": (0.0, 0.002)})] = 0.0

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Finds the pass each place was cut by, and how far it lies from the middle of that pass."""
        own, height = held.draw(seed, 1.0), math("ABSOLUTE", self.ridge)
        strayed = ruggedness(held.stock, self.feed * 10.0, 0.5, seed=seed, octaves=3.0) * self.shake + own["Green"]

        def passed(across: Expr, stream: float, /) -> Expr:
            """Depth one set of passes cuts below its highest ridges."""
            place = across / self.feed + strayed
            line = math("FLOOR", place)
            marks = draws(combine_xyz(line, own["Blue"] * 64.0), seed + stream)
            section = math("POWER", 1.0 - abs((place - line) * 2.0 - 1.0) ** self.fullness, 2.0 / self.fullness)
            return section * height * mix(self.unevenness, 1.0, marks["Red"]) + marks["Green"] * self.runout

        def straight(turn: Input[float], stream: float, /) -> Expr:
            return passed(vector_rotate(held.within, turn * -1.0)["Y"], stream)

        half, out = self.crossing * 0.5, vector_math("SUBTRACT", held.within, self.middle) * (1.0, 1.0, 0.0)
        crossed = math("MAXIMUM", straight(self.angle + half, 1.0), straight(self.angle - half, 2.0))
        cut, along = menu_switches(
            self.path,
            {
                ToolPath.STRAIGHT: (mix(math("GREATER_THAN", self.crossing, 0.0), straight(self.angle, 1.0), crossed), vector_rotate((1.0, 0.0, 0.0), self.angle)),
                ToolPath.ROUND: (passed(vector_math("LENGTH", out), 3.0), vector_rotate(vector_math("NORMALIZE", out), pi / 2.0)),
            },
        )
        lost = patches(ruggedness(held.stock, self.feed * 25.0, 0.5, seed=seed + 1.0), self.faded, 0.8) * math("GREATER_THAN", self.faded, 0.0)
        kept = 1.0 - lost
        worked = held.pressed(cut * kept * mix(math("LESS_THAN", self.ridge, 0.0), -1.0, 1.0) - self.depth, self.feed, deviation=height * 0.3)
        aligned = abs(math("COSINE", self.crossing)) * (1.0 - resolved(held.footprint, self.feed)) * kept * 0.85
        return msgspec.structs.replace(worked, anisotropy=held.anisotropy * lost).stroked(along, aligned)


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
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Lets each pass, finer than the last, cut into what the ones before it left."""
        reached = patches(ruggedness(held.site, self.patch, 0.55, seed=seed), self.share, 0.4)
        depth = self.size * (self.slope * 0.25)

        def struck(floor: Expr, order: int, /) -> Expr:
            """Bowl of the nearest blow, its middle lower the closer the blow landed to the face."""
            pitch = self.size * 0.72**order
            distance = Voronoi(scale=1.0, randomness=self.spread).node(held.site / pitch + combine_xyz(seed, order * 7.0, seed + order), socket="Distance")
            bowl = (distance * distance - 0.25) * pitch * self.slope
            return math("SMOOTH_MIN", floor, bowl, depth * self.softness)

        cut = positive(reduce(struck, range(self.passes), number(0.0)) * -1.0) * reached
        crushed = Substance.of((0.84, 0.84, 0.82, 1.0), 0.95, ior=held.body.ior).over(held.body, reached * self.bruising)
        return msgspec.structs.replace(held, body=crushed).carved(cut, self.size, deviation=depth * 0.4)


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
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Draws each pass at its own angle, the deepest scratch at a place deciding what is left there."""
        ranks = tuple(NormalDist().inv_cdf((order + 0.5) / self.passes) for order in range(self.passes))
        lengthwise = vector_rotate(held.within, self.angle * -1.0)
        pressed = math("EXPONENT", ruggedness(lengthwise / combine_xyz(12.0, 1.0, 1.0), self.band, 0.4, seed=seed, octaves=2.0) * self.unevenness)
        section = math("MULTIPLY_ADD", self.burr, 4.0, 1.0)
        shifted = held.stock - held.within

        def drawn(state: tuple[Expr, Expr], pass_: tuple[int, float], /) -> tuple[Expr, Expr]:
            order, rank = pass_
            turned = vector_rotate(held.within, math("MULTIPLY_ADD", self.spread, rank, self.angle) * -1.0)
            strokes = strands(turned + combine_xyz(shifted["X"], shifted["Y"]), self.length, self.width, self.share / self.passes, stray=self.stray, halvings=self.halvings, seed=seed + 20.0 * order)
            cuts = tuple(stroke.pressure * (1.0 - stroke.across * stroke.across * section) * mix(stroke.marks["Red"], 0.25, 1.0) for stroke in strokes)
            return reduce(lambda held_, cut: (math("MAXIMUM", held_[0], cut), math("MAXIMUM", held_[1], cut * -1.0)), cuts, state)

        cut, lip = reduce(drawn, enumerate(ranks), (number(0.0), number(0.0)))
        scored = held.pressed((lip * (1.0 - (cut > 0.0)) - cut) * pressed * self.depth, self.width, deviation=self.depth * 0.4)

        aligned = math("EXPONENT", math("POWER", self.spread, 2.0) * -2.0) * (1.0 - resolved(held.footprint, self.width)) * self.share * 0.85
        return scored.stroked(vector_rotate((1.0, 0.0, 0.0), self.angle), aligned)


class Abrasion(Process, frozen=True, kw_only=True):
    """Rubs a face down from its highest places: a hone, a sander, feet or hands."""

    depth: Annotated[Length, msgspec.Meta(description="Depth below the face the plane reaches", extra={"usual": (0.0, 0.01)})] = 0.0004
    pressure: Annotated[Share, msgspec.Meta(description="How far hard matter is cut to the same plane as soft, 1 for a machine")] = 0.7
    polish: Annotated[Share, msgspec.Meta(description="Share of the roughness it takes where it touched")] = 0.4
    share: Annotated[Share, msgspec.Meta(description="Share of the area it reached. Link a painted path here")] = 1.0
    patch: Annotated[Length, msgspec.Meta(description="Size of the places it reached", extra={"usual": (0.05, 2.0)})] = 0.3

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Cuts only what stands above the plane, so layers survive in hollows and part on crests."""
        reached = patches(ruggedness(held.site, self.patch, 0.55, seed=seed), self.share, 0.6)
        yielding = mix(self.pressure, positive(1.0 - held.hardness), 1.0)
        touched = positive(yielding * self.depth - held.hollow) * reached
        return held.carved(touched, self.patch).polished(clamp(touched * 20000.0) * self.polish)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Abrasion", "Blows", "Machined", "Scratches", "ToolPath"]
