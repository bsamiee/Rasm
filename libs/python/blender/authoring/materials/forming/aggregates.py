"""Mineral bodies: the matrix, the spots strewn in it, the stones packed in it, the cracks through it and the patches laid over it."""

from functools import reduce
from math import e
from typing import Annotated, override

import bpy
import msgspec

from rasm.materials.forming.fields import Amount, Coverage, cracked, fading, Length, notch, packed, Population, profile, Relief, Share, Stretch, Variation, Years
from rasm.materials.forming.processes import Coating, Layer, number, Process, Solid, SurfaceState
from rasm.materials.surfaces.inputs import Color
from rasm.nodes.expressions.values import clamp, combine_transform, combine_xyz, Expr, Input, math, mix, positive, transform_direction, vector_math
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.geometry.fields import object_geometry, POSITION, self_object_transform, shader_attribute
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.interfaces.sockets import Fixed

# --- [TYPES] ----------------------------------------------------------------------------


class Matrix(Process, frozen=True, kw_only=True):
    """Forms the body of clay, cement paste, earth or another fine mineral, uneven in tone and broken in face."""

    color: Color = (0.40, 0.165, 0.085, 1.0)
    solid: Solid = Solid(roughness=0.88, hardness=0.45, pores=0.25)
    relief: Annotated[Relief, msgspec.Meta(description="Broken face")] = Relief(height=0.00025, wavelength=0.006)
    mottle: Annotated[Variation, msgspec.Meta(description="Tone from uneven mixing")] = Variation(amount=0.1, wavelength=0.04, raggedness=0.65)
    cloud_color: Annotated[Color, msgspec.Meta(description="Second shade it dried or was poured in")] = (0.27, 0.25, 0.225, 1.0)
    clouds: Annotated[Coverage, msgspec.Meta(description="Where the second shade lies")] = Coverage(share=0.0, size=0.7, stretch=1.8, border=2.0)

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Replaces the substance and keeps the place, the pieces and the relief."""
        body = held.made(mix(self.clouds.over(held.stock, seed + 3.0), self.color, self.cloud_color), self.solid)
        return body.mottled(self.mottle, held.stock, seed + 1.0).roughened(self.relief, held.stock, seed + 2.0)


class Spots(Process, frozen=True, kw_only=True):
    """Strews grains, flecks, bubbles, pits or the iron specks of a glaze over a face, in sizes that halve."""

    pale: Annotated[Color, msgspec.Meta(description="Color of the palest spot")] = (0.62, 0.47, 0.30, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest spot")] = (0.12, 0.07, 0.05, 1.0)
    roughness: Share = 0.8
    opacity: Annotated[Share, msgspec.Meta(description="Share of the ground a spot hides, 0 leaving its relief alone")] = 1.0
    bodies: Population = Population(halvings=3)
    relief: Annotated[Input[float], msgspec.Meta(ge=-2.0, le=2.0, description="Rise of a spot over its radius, a pit below 0", extra={"usual": (-0.8, 0.6)})] = 0.15
    stretch: Annotated[Stretch, msgspec.Meta(description="Height of a spot over its breadth, as where a melt ran", extra={"usual": (0.5, 3.0)})] = 1.0
    grading: Annotated[Share, msgspec.Meta(description="Share of the size over which a spot fades out")] = 0.12

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Lays spots as one skin, or sinks them as pits that show what lies below."""
        size = self.bodies.size
        cover, rise, shade = self.bodies.cover(held.stock / combine_xyz(1.0, self.stretch, 1.0), seed, size * self.grading)
        skin = Layer.of(mix(shade, self.dark, self.pale), self.roughness, cover * hidden(self.opacity) * 0.00003, 0.00003)
        return held.pressed(rise * self.relief, size * 0.5, deviation=size * 0.03).coated(skin)


class Aggregate(Process, frozen=True, kw_only=True):
    """Packs stones in the body until only a film of paste parts them, then grinds or washes the face down to them."""

    pale: Annotated[Color, msgspec.Meta(description="Color of the palest stone")] = (0.62, 0.53, 0.40, 1.0)
    dark: Annotated[Color, msgspec.Meta(description="Color of the darkest stone")] = (0.075, 0.085, 0.085, 1.0)
    solid: Annotated[Solid, msgspec.Meta(description="What a stone is like")] = Solid(roughness=0.62, hardness=0.65, pores=0.02)
    size: Annotated[Length, msgspec.Meta(description="Breadth of the coarsest stone", extra={"usual": (0.004, 0.04)})] = 0.016
    volume: Annotated[Share, msgspec.Meta(description="Share of the body the stones fill, which is their share of any cut face", extra={"usual": (0.1, 0.75)})] = 0.66
    film: Annotated[Length, msgspec.Meta(description="Paste between two stones that touch", extra={"usual": (0.0, 0.002)})] = 0.0006
    roundness: Annotated[Share, msgspec.Meta(description="0 for crushed stone, 1 for river gravel")] = 0.55
    figure: Annotated[Variation, msgspec.Meta(description="Tone within a stone")] = Variation(amount=0.18, wavelength=0.002)
    cover: Annotated[Length, msgspec.Meta(description="Depth of paste over the first stones")] = 0.0012
    cut: Annotated[Length, msgspec.Meta(description="Depth ground off the face, which leaves stones flush", extra={"usual": (0.0, 0.01)})] = 0.0
    recess: Annotated[Length, msgspec.Meta(description="Depth of paste washed from between the stones", extra={"usual": (0.0, 0.008)})] = 0.004
    scour: Annotated[Variation, msgspec.Meta(description="Unevenness of the wash")] = Variation(amount=0.2, wavelength=0.08)
    lost: Annotated[Share, msgspec.Meta(description="Share of exposed stones that fell out", extra={"usual": (0.0, 0.1)})] = 0.03
    halvings: Annotated[int, Fixed] = 2

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Takes the paste down, and stands each stone in it by as much as the wash bared, rounded toward its outline."""
        wash = positive(1.0 + self.scour.at(held.site, seed + 9.0)) * self.recess
        depth = wash + self.cut
        section = held.stock + combine_xyz(z=depth * -1.0)
        stones = packed(section, self.size, self.volume, film=self.film, roundness=self.roundness, halvings=self.halvings, seed=seed)

        def stood(state: tuple[Expr, Expr, Expr, Expr], body: tuple[Expr, Expr, Expr, Expr], /) -> tuple[Expr, Expr, Expr, Expr]:
            (cover, rise, shade, gone), (share, dome, mark, draw) = state, body
            taken = share * (1.0 - cover)
            return cover + taken, rise + taken * dome, mix(taken, shade, mark), mix(taken, gone, draw)

        edge = math("MAXIMUM", held.step, self.size * 0.03)
        members = ((stone.cover(edge), stone.dome, stone.shade, stone.draw(1.0)["Red"]) for stone in stones)
        cover, dome, shade, draw = reduce(stood, members, (number(0.0), number(0.0), number(0.5), number(1.0)))
        bared = cover * profile(depth - self.cover, (0.0, self.size * 0.08))
        fallen = draw < self.lost

        paste = held.carved(depth)
        socket = paste.raised(dome * (self.size * -0.25), self.size)
        rock = paste.raised(dome * wash, self.size, deviation=self.recess * 0.2).made(mix(shade, self.dark, self.pale), self.solid).mottled(self.figure, section, seed + 5.0)
        return paste.joined(socket, bared * fallen).joined(msgspec.structs.replace(rock, plane=held.plane - self.cut), bared * (1.0 - fallen))


class Fractures(Process, frozen=True, kw_only=True):
    """Cracks a surface piece by piece, each crack ending on an older one, and stains what they open.

    `attribute` names the distances `trace_distances` keeps on a mesh, whose curves then open as cracks.
    """

    along: Annotated[Length, msgspec.Meta(description="Length of the oldest cracks", extra={"usual": (0.01, 4.0)})] = 0.09
    across: Annotated[Length, msgspec.Meta(description="Distance between them", extra={"usual": (0.01, 2.0)})] = 0.05
    spread: Annotated[Share, msgspec.Meta(description="Variation of spacing")] = 0.6
    share: Annotated[Share, msgspec.Meta(description="Share of the cracks that opened")] = 0.85
    aperture: Annotated[Length, msgspec.Meta(description="Opening of the oldest cracks", extra={"usual": (0.00003, 0.005)})] = 0.00012
    scaling: Annotated[Share, msgspec.Meta(description="Opening each younger generation keeps")] = 0.7
    depth: Annotated[Length, msgspec.Meta(description="Depth of the oldest cracks", extra={"usual": (0.0001, 0.02)})] = 0.0004
    bend: Annotated[Relief, msgspec.Meta(description="Departure of a crack from its line")] = Relief(height=0.004, wavelength=0.03, raggedness=0.5)
    stain: Annotated[Color, msgspec.Meta(description="Color of the dirt that entered")] = (0.075, 0.045, 0.026, 1.0)
    stained: Annotated[Share, msgspec.Meta(description="Share of the light that dirt hides at a crack")] = 0.6
    soaking: Annotated[Length, msgspec.Meta(description="Distance the stain enters the body beside a crack", extra={"usual": (0.0, 0.003)})] = 0.0002
    traces: Annotated[
        Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Distance in meters to drawn cracks of three generations, the widest first, read where Attribute is empty. 0 reads none")
    ] = (0.0, 0.0, 0.0)
    attribute: Annotated[str, Fixed] = ""
    divisions: Annotated[int, Fixed] = 3

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Opens each generation as a V, narrower and shallower than the one before it."""
        stray = combine_xyz(*(self.bend.at(held.stock, seed + stream) for stream in (31.0, 32.0)))
        cracks, _ = cracked(combine_xyz(held.stock["X"], held.stock["Y"]) + stray, self.along, self.across, divisions=self.divisions, spread=self.spread, share=self.share, seed=seed)

        def deepened(state: tuple[Expr, Expr], crack: tuple[Expr, Expr, Expr], /) -> tuple[Expr, Expr]:
            (groove, dirt), (distance, opened, size) = state, crack
            width = size * self.aperture
            cut = notch(distance, width) * opened * size * self.depth
            return math("MAXIMUM", groove, cut), math("MAXIMUM", dirt, fading(distance - width * 0.5, self.soaking) * opened * size)

        drawn = shader_attribute(self.attribute, bpy.types.NodeSocketVector) if self.attribute else vector_math("ADD", self.traces, (0.0, 0.0, 0.0))
        traced = ((lane, lane > 0.0, generation) for generation, lane in enumerate((drawn["X"], drawn["Y"], drawn["Z"])))
        grown = ((crack.distance, crack.opened, max(index - 1, 0)) for index, crack in enumerate(cracks))
        sized = ((distance, opened, math("POWER", self.scaling, float(generation))) for distance, opened, generation in (*grown, *traced))
        groove, dirt = reduce(deepened, sized, (number(0.0), number(0.0)))
        return held.carved(groove, self.aperture * 2.0).coated(Layer.of(self.stain, 0.9, dirt * hidden(self.stained), 1.0))


class Patches(Process, frozen=True, kw_only=True):
    """Lays a second substance over part of a face with a ragged border, as a repair, a wash, a painted place or the fines that bleed from cement do."""

    film: Coating = Coating(color=(0.55, 0.50, 0.42, 1.0), roughness=0.85)
    thickness: Annotated[Length, msgspec.Meta(description="Thickness of the layer", extra={"usual": (0.0, 0.01)})] = 0.0006
    place: Coverage = Coverage(share=0.3, size=0.4, raggedness=0.6, border=0.25)
    age: Annotated[Years, msgspec.Meta(description="Time since it was laid")] = 0.0

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Lays it thinning toward its border."""
        cover = self.place.over(held.site, seed)
        laid = held.laid(self.film.layer(cover * self.thickness), self.place.size * 0.1)
        return msgspec.structs.replace(laid, age=held.years(mix(cover, held.age, self.age)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def hidden(share: Input[float], /) -> Expr:
    """Thickness of a layer, over the one that hides two thirds, at which it hides a share."""
    return math("LOGARITHM", 1.0 - share * 0.999, e) * -1.0


@node_group(
    bpy.types.GeometryNodeTree, members={"is_modifier": True, "description": "Keeps how far each point of a mesh is from drawn curves, for a Fractures process to open them", "color_tag": "ATTRIBUTE"}
)
def trace_distances(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    primary: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Curves of the widest cracks")] = None,
    secondary: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Curves of the next ones")] = None,
    tertiary: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Curves of the finest ones")] = None,
    reach: Annotated[Length, msgspec.Meta(description="Farthest distance kept", extra={"usual": (0.005, 0.1)})] = 0.02,
    spacing: Annotated[
        Length, msgspec.Meta(description="Edge the mesh is divided to beside a curve, a quarter of a crack's width or less. 0 leaves it as it is", extra={"usual": (0.0001, 0.005)})
    ] = 0.0005,
    sheet: Annotated[int | Expr, bpy.types.NodeSocketInt, msgspec.Meta(description="Number of the sheet a point lies on, where folds of a mesh come near each other")] = 0,
    trace_sheet: Annotated[int | Expr, bpy.types.NodeSocketInt, msgspec.Meta(description="Number of the sheet a curve was drawn on")] = 0,
    attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Name a Fractures process reads the distances by")] = "drawn_cracks",
    meters_per_unit: Annotated[Amount, msgspec.Meta(description="Meters in one unit of the scene")] = 1.0,
) -> Expr:
    """Stores the distance in meters from every point of a mesh to three sets of curves, as one vector attribute.

    Faces divide where a curve is nearer than they are wide, those beside it down to Spacing. They share
    no edge with the wider ones around them, so a storm belongs before this modifier.

    Returns:
        The mesh with the attribute, 0 standing for a set without curves.
    """
    frame, geometries = self_object_transform(), bpy.types.NodeSocketGeometry
    wires = tuple(Expr.of(bpy.types.GeometryNodeCurveToMesh, object_geometry(drawn, combine_transform()), socket="Mesh", socket_type=geometries) for drawn in (primary, secondary, tertiary))

    def near(wire: Expr, /) -> Expr:
        return Expr.of(bpy.types.GeometryNodeProximity, wire, trace_sheet, frame @ POSITION, sheet, target_element="EDGES")

    # --- [DIVISION]

    end = Expr.of(bpy.types.GeometryNodeInputMeshEdgeVertices, socket="Position 1", socket_type=bpy.types.NodeSocketVector)
    edge = vector_math("LENGTH", transform_direction(end - end.at("Position 2", bpy.types.NodeSocketVector), frame))
    breadth, traced = Expr.of(bpy.types.GeometryNodeFieldOnDomain, edge, domain="EDGE"), near(Expr.of(bpy.types.GeometryNodeJoinGeometry, wires))
    broad = traced.at("Is Valid", bpy.types.NodeSocketBool) * (breadth > math("MAXIMUM", spacing, traced.at("Distance", bpy.types.NodeSocketFloat)))

    def divided(_step: Expr, held: Expr, /) -> Expr:
        parts = Expr.of(bpy.types.GeometryNodeSeparateGeometry, held, broad, domain="FACE", socket="Selection", socket_type=geometries)
        faces = Expr.of(bpy.types.GeometryNodeSeparateComponents, parts, socket="Mesh", socket_type=geometries)
        return Expr.of(bpy.types.GeometryNodeJoinGeometry, (parts.at("Inverted", geometries), Expr.of(bpy.types.GeometryNodeSubdivideMesh, faces, 1)))

    halvings = math("LOGARITHM", Expr.of(bpy.types.GeometryNodeAttributeStatistic, geometry, None, breadth, socket="Max", domain="FACE") / spacing, 2.0)
    fine = repeat_zone(Expr.of(bpy.types.FunctionNodeFloatToInt, clamp(halvings, 0.0, 16.0), rounding_mode="CEILING"), geometry, divided)

    # --- [DISTANCES]

    def distance(wire: Expr, /) -> Expr:
        nearest = near(wire)
        held = math("MAXIMUM", math("MINIMUM", nearest.at("Distance", bpy.types.NodeSocketFloat), reach) * meters_per_unit, 0.000001)
        return held * nearest.at("Is Valid", bpy.types.NodeSocketBool)

    return Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, fine, None, attribute, combine_xyz(*map(distance, wires)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Aggregate", "Fractures", "Matrix", "Patches", "Spots", "trace_distances"]
