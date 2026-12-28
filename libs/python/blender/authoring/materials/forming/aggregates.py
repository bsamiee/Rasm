"""Mineral bodies: the matrix, the spots strewn in it, the stones packed in it, and the cracks through it."""

from functools import reduce
from math import e
from typing import Annotated, Final, override

import bpy
import msgspec

from rasm.materials.forming.fields import bodies, cracked, gathered, packed, patches, profile, ruggedness
from rasm.materials.forming.processes import Amount, Layer, Length, number, Process, Share, Substance, SurfaceState
from rasm.materials.surfaces.inputs import Color, Ior
from rasm.nodes.expressions.values import combine_xyz, Component, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.interfaces.sockets import Fixed

# --- [VALUES] ---------------------------------------------------------------------------

TRACES: Final[tuple[Component, ...]] = ("X", "Y", "Z")

# --- [TYPES] ----------------------------------------------------------------------------


class Matrix(Process, frozen=True, kw_only=True):
    """Forms the body of clay, paste, earth or another fine mineral, uneven in tone and broken in face."""

    color: Color = (0.40, 0.165, 0.085, 1.0)
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of the dry matrix", extra={"usual": (0.6, 0.95)})] = 0.88
    ior: Ior = 1.5
    porosity: Annotated[Share, msgspec.Meta(description="Share of the matrix that is open pore, which water darkens", extra={"usual": (0.0, 0.5)})] = 0.25
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.45
    relief: Annotated[Length, msgspec.Meta(description="Standard deviation of a broken face", extra={"usual": (0.0, 0.001)})] = 0.00025
    pitch: Annotated[Length, msgspec.Meta(description="Longest distance between rises", extra={"usual": (0.002, 0.03)})] = 0.006
    persistence: Annotated[Share, msgspec.Meta(description="Height each halving of that distance keeps", extra={"usual": (0.45, 0.6)})] = 0.55
    mottle: Annotated[Share, msgspec.Meta(description="Standard deviation of tone from uneven mixing", extra={"usual": (0.02, 0.3)})] = 0.1
    patch: Annotated[Length, msgspec.Meta(description="Distance between patches of tone", extra={"usual": (0.01, 0.1)})] = 0.04
    marbling: Annotated[Share, msgspec.Meta(description="Tone each halving of that distance keeps", extra={"usual": (0.5, 0.85)})] = 0.65

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Replaces the substance and keeps the place, the pieces and the relief."""
        seed = held.object + self.seed
        tone = math("EXPONENT", ruggedness(held.stock, self.patch, self.marbling, seed=seed + 1.0) * self.mottle)
        body = held.replaced(Substance.of(self.color, self.roughness, ior=self.ior).toned(tone), hardness=self.hardness, pores=self.porosity)
        return body.raised(ruggedness(held.stock, self.pitch, self.persistence, seed=seed + 2.0) * self.relief, self.pitch, deviation=self.relief)


class Spots(Process, frozen=True, kw_only=True):
    """Strews grains, flecks, bubbles or pits over a face, in sizes that halve."""

    pale: Annotated[Color, msgspec.Meta(description="Color of the palest spot")] = (0.62, 0.47, 0.30, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest spot")] = (0.12, 0.07, 0.05, 1.0)
    opacity: Annotated[Share, msgspec.Meta(description="Share of the ground a spot hides, 0 leaving its relief alone")] = 1.0
    size: Annotated[Length, msgspec.Meta(description="Diameter of the largest spot", extra={"usual": (0.0003, 0.02)})] = 0.003
    share: Annotated[Share, msgspec.Meta(description="Area all of them take, up to about a third", extra={"usual": (0.0, 0.3)})] = 0.08
    relief: Annotated[Input[float], msgspec.Meta(ge=-2.0, le=2.0, description="Rise of a spot over its radius, a pit below 0", extra={"usual": (-0.8, 0.6)})] = 0.15
    raggedness: Annotated[Share, msgspec.Meta(description="Departure of the outline over the radius", extra={"usual": (0.0, 0.3)})] = 0.2
    grading: Annotated[Share, msgspec.Meta(description="Share of the size over which a spot fades out")] = 0.12
    gathering: Annotated[Amount, msgspec.Meta(description="How far spots crowd in some places and leave others clear, 0 for an even spread", extra={"usual": (0.0, 2.0)})] = 0.0
    cluster: Annotated[Length, msgspec.Meta(description="Distance between crowded places", extra={"usual": (0.01, 1.0)})] = 0.12
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of a spot")] = 0.8
    halvings: Annotated[int, Fixed] = 3

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Lays spots as one skin, or sinks them as pits that show what lies below."""
        strewn = bodies(held.stock, self.size, self.share, raggedness=self.raggedness, halvings=self.halvings, gathering=self.gathering, cluster=self.cluster, seed=held.object + self.seed)
        cover, rise, shade = gathered(strewn, math("MULTIPLY", self.size, self.grading))
        skin = Layer(substance=Substance.of(mix(shade, self.dark, self.pale), self.roughness), thickness=cover * self.opacity * 0.0002, hiding=number(0.00003))
        return held.pressed(rise * self.relief, math("MULTIPLY", self.size, 0.5), deviation=math("MULTIPLY", self.size, 0.03)).coated(skin)


class Aggregate(Process, frozen=True, kw_only=True):
    """Packs stones in the body until only a film of paste parts them, then grinds or washes the face down to them."""

    pale: Annotated[Color, msgspec.Meta(description="Color of the palest stone")] = (0.62, 0.53, 0.40, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest stone")] = (0.075, 0.085, 0.085, 1.0)
    size: Annotated[Length, msgspec.Meta(description="Breadth of the coarsest stone", extra={"usual": (0.004, 0.04)})] = 0.016
    volume: Annotated[Share, msgspec.Meta(description="Share of the body the stones fill, which is their share of any cut face", extra={"usual": (0.1, 0.75)})] = 0.66
    film: Annotated[Length, msgspec.Meta(description="Paste between two stones that touch", extra={"usual": (0.0, 0.002)})] = 0.0006
    roundness: Annotated[Share, msgspec.Meta(description="0 for crushed stone, 1 for river gravel")] = 0.55
    variety: Annotated[Share, msgspec.Meta(description="Change of tone within a stone", extra={"usual": (0.05, 0.5)})] = 0.18
    roughness: Annotated[Share, msgspec.Meta(description="Roughness of a stone's own face", extra={"usual": (0.2, 0.9)})] = 0.62
    hardness: Annotated[Share, msgspec.Meta(description="Resistance to wear, Mohs over 10")] = 0.65
    cover: Annotated[Length, msgspec.Meta(description="Depth of paste over the first stones")] = 0.0012
    cut: Annotated[Length, msgspec.Meta(description="Depth ground off the face, which leaves stones flush", extra={"usual": (0.0, 0.01)})] = 0.0
    recess: Annotated[Length, msgspec.Meta(description="Depth of paste washed from between the stones", extra={"usual": (0.0, 0.008)})] = 0.004
    scour: Annotated[Share, msgspec.Meta(description="Unevenness of the wash", extra={"usual": (0.0, 0.3)})] = 0.2
    lost: Annotated[Share, msgspec.Meta(description="Share of exposed stones that fell out", extra={"usual": (0.0, 0.1)})] = 0.03
    halvings: Annotated[int, Fixed] = 2

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Takes the paste down, and stands each stone in it by as much as the wash bared, rounded toward its outline."""
        seed = held.object + self.seed
        wash = positive(1.0 + ruggedness(held.site, 0.08, 0.6, seed=seed + 9.0) * self.scour) * self.recess
        depth = wash + self.cut
        section = held.stock + combine_xyz(z=depth * -1.0)
        stones = packed(section, self.size, self.volume, film=self.film, roundness=self.roundness, halvings=self.halvings, seed=seed)

        def stood(state: tuple[Expr, Expr, Expr, Expr], body: tuple[Expr, Expr, Expr, Expr], /) -> tuple[Expr, Expr, Expr, Expr]:
            (cover, rise, shade, gone), (share, dome, mark, draw) = state, body
            taken = share * (1.0 - cover)
            return cover + taken, rise + taken * dome, mix(taken, shade, mark), mix(taken, gone, draw)

        edge = math("MAXIMUM", held.step, math("MULTIPLY", self.size, 0.03))
        members = ((stone.cover(edge), stone.dome, stone.shade, stone.draw(1.0)["Red"]) for stone in stones)
        cover, dome, shade, draw = reduce(stood, members, (number(0.0), number(0.0), number(0.5), number(1.0)))
        bared = cover * profile(depth - self.cover, (0.0, math("MULTIPLY", self.size, 0.08)))
        fallen = draw < self.lost

        grain = math("MULTIPLY", self.size, 0.12)
        figure = math("EXPONENT", ruggedness(section, grain, 0.6, seed=seed + 5.0) * self.variety)
        paste = held.carved(depth)
        socket = paste.raised(dome * math("MULTIPLY", self.size, -0.25), self.size)
        stone = Substance.of(mix(shade, self.dark, self.pale), self.roughness).toned(figure)
        rock = paste.raised(dome * wash, self.size, deviation=math("MULTIPLY", self.recess, 0.2)).replaced(stone, hardness=self.hardness, pores=held.pores * 0.1)
        return paste.joined(socket, bared * fallen).joined(msgspec.structs.replace(rock, plane=held.plane - self.cut), bared * (1.0 - fallen))


class Fractures(Process, frozen=True, kw_only=True):
    """Cracks a surface piece by piece, each crack ending on an older one, and stains what they open."""

    along: Annotated[Length, msgspec.Meta(description="Length of the oldest cracks", extra={"usual": (0.01, 4.0)})] = 0.09
    across: Annotated[Length, msgspec.Meta(description="Distance between them", extra={"usual": (0.01, 2.0)})] = 0.05
    spread: Annotated[Share, msgspec.Meta(description="Variation of spacing")] = 0.6
    share: Annotated[Share, msgspec.Meta(description="Share of the cracks that opened")] = 0.85
    aperture: Annotated[Length, msgspec.Meta(description="Opening of the oldest cracks", extra={"usual": (0.00003, 0.005)})] = 0.00012
    scaling: Annotated[Share, msgspec.Meta(description="Opening each younger generation keeps")] = 0.7
    depth: Annotated[Length, msgspec.Meta(description="Depth of the oldest cracks", extra={"usual": (0.0001, 0.02)})] = 0.0004
    bend: Annotated[Length, msgspec.Meta(description="Departure of a crack from its line")] = 0.004
    reach: Annotated[Length, msgspec.Meta(description="Distance between those departures")] = 0.03
    stain: Annotated[Color, msgspec.Meta(description="Color of the dirt that entered")] = (0.075, 0.045, 0.026, 1.0)
    stained: Annotated[Share, msgspec.Meta(description="Share of the light that dirt hides at a crack")] = 0.6
    soaking: Annotated[Length, msgspec.Meta(description="Distance the stain enters the body beside a crack", extra={"usual": (0.0, 0.003)})] = 0.0002
    traces: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Distance in meters to drawn cracks of three generations, as Trace Distances stores it. Below 0 reads none")] = (
        -1.0,
        -1.0,
        -1.0,
    )
    divisions: Annotated[int, Fixed] = 3

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Opens each generation as a V, narrower and shallower than the one before it."""
        seed = held.object + self.seed
        stray = combine_xyz(*(ruggedness(held.stock, self.reach, 0.5, seed=seed + stream) for stream in (31.0, 32.0))) * self.bend
        cracks, _ = cracked(combine_xyz(held.stock["X"], held.stock["Y"]) + stray, self.along, self.across, divisions=self.divisions, spread=self.spread, share=self.share, seed=seed)

        def deepened(state: tuple[Expr, Expr], crack: tuple[Expr, Expr, Expr], /) -> tuple[Expr, Expr]:
            (groove, dirt), (distance, opened, size) = state, crack
            half = size * self.aperture * 0.5
            cut = positive(1.0 - distance / half) * opened * size * self.depth
            soaked = math("EXPONENT", positive(distance - half) / math("ADD", self.soaking, 0.000001) * -1.0) * opened * size
            return math("MAXIMUM", groove, cut), math("MAXIMUM", dirt, soaked)

        drawn = vector_math("ADD", self.traces, (0.0, 0.0, 0.0))
        traced = ((drawn[axis], 1.0 - (drawn[axis] < 0.0), generation) for generation, axis in enumerate(TRACES))
        grown = ((crack.distance, crack.opened, max(index - 1, 0)) for index, crack in enumerate(cracks))
        sized = ((distance, opened, math("POWER", self.scaling, float(generation))) for distance, opened, generation in (*grown, *traced))
        groove, dirt = reduce(deepened, sized, (number(0.0), number(0.0)))
        depths = math("LOGARITHM", math("SUBTRACT", 1.0, math("MULTIPLY", self.stained, 0.999)), e) * -1.0
        entered = Layer(substance=Substance.of(self.stain, 0.9), thickness=dirt * depths, hiding=number(1.0))
        return held.carved(groove, math("MULTIPLY", self.aperture, 2.0)).coated(entered)


class Patches(Process, frozen=True, kw_only=True):
    """Lays a second substance over part of a face with a ragged border, as a repair, a wash or a painted place does."""

    color: Color = (0.55, 0.50, 0.42, 1.0)
    roughness: Share = 0.85
    cover: Annotated[Share, msgspec.Meta(description="Share it takes. A picture or a painted attribute linked here places it")] = 0.3
    size: Annotated[Length, msgspec.Meta(description="Distance between places", extra={"usual": (0.05, 2.0)})] = 0.4
    raggedness: Annotated[Share, msgspec.Meta(description="Departure each halving of the border keeps", extra={"usual": (0.4, 0.7)})] = 0.6
    thickness: Annotated[Length, msgspec.Meta(description="Thickness of the layer", extra={"usual": (0.0, 0.01)})] = 0.0006
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath")] = 0.0001

    @override
    def formed(self, held: SurfaceState, /) -> SurfaceState:
        """Lays it thinning toward its border, and fresh."""
        cover = patches(ruggedness(held.site, self.size, self.raggedness, seed=held.object + self.seed), self.cover, 0.25)
        laid = held.laid(Layer(substance=Substance.of(self.color, self.roughness), thickness=cover * self.thickness, hiding=number(self.hiding)), math("MULTIPLY", self.size, 0.1))
        return msgspec.structs.replace(laid, age=held.age * (1.0 - cover))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Aggregate", "Fractures", "Matrix", "Patches", "Spots"]
