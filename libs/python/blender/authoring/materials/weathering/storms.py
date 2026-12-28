"""Rain and what a gutter lets fall, over a mesh at one moment or as time plays, and the water, damp and salt a material shows of it."""

from typing import Annotated, Final, override

import bpy
import msgspec

from rasm.materials.forming.fields import profile, ruggedness
from rasm.materials.forming.processes import Amount, Layer, Length, number, Process, Share, SurfaceState
from rasm.materials.surfaces.inputs import Color
from rasm.materials.weathering.transport import Budget, Exposed, Flow, Pores, Seconds, Solute, transport, Wetting
from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.matrices import combine_transform
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.expressions.zones import simulation_zone
from rasm.nodes.geometry.attributes import capture_attribute, INDEX, named_attribute, POSITION
from rasm.nodes.geometry.meshes import object_geometry, raycast, sample_at_nearest, self_object_transform, transform_geometry
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.sockets import Fixed

# --- [VALUES] ---------------------------------------------------------------------------

_LEAKING: Final = "storm_source"

# --- [TYPES] ----------------------------------------------------------------------------


class Salt(msgspec.Struct, frozen=True, kw_only=True):
    """Crystals water leaves where it dries."""

    loading: Annotated[Amount, msgspec.Meta(description="Salt on every place, beside what a storm left", extra={"unit": "kg/m2", "usual": (0.0, 0.5)})] = 0.0
    color: Color = (0.80, 0.78, 0.73, 1.0)
    roughness: Share = 0.95
    density: Annotated[Input[float], msgspec.Meta(ge=1.0, description="Density of the crust with its air", extra={"unit": "kg/m3"})] = 900.0
    crystal: Annotated[Length, msgspec.Meta(description="Size of a crystal", extra={"usual": (0.0002, 0.003)})] = 0.0009
    gathering: Annotated[Share, msgspec.Meta(description="How far crystals stand apart instead of forming a film")] = 0.7
    hiding: Annotated[Length, msgspec.Meta(description="Thickness that hides what lies beneath")] = 0.00004


class Water(Process, frozen=True, kw_only=True):
    """Wets a surface: water in its pores, a film on its face, and salt where it dried.

    `attribute` names the storm on the mesh to read, empty for none. Each control adds to it.
    """

    film: Annotated[Length, msgspec.Meta(description="Depth of water on the face", extra={"usual": (0.0, 0.001)})] = 0.0
    moisture: Annotated[Share, msgspec.Meta(description="Share of the pores that hold water")] = 0.0
    pooling: Annotated[Share, msgspec.Meta(description="How far a film leaves crests for the hollows beside them")] = 0.6
    strength: Annotated[Amount, msgspec.Meta(description="Factor on what the storm left, 1 as it was simulated")] = 1.0
    salt: Salt = Salt()
    attribute: Annotated[str, Fixed] = ""

    @override
    def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
        """Adds what the storm left on the mesh, whose depth the mesh takes and relief finer than the mesh parts, salt lying in crystals where there is little and as a crust where there is more."""
        salt, strength = self.salt, self.strength
        left = Exposed.shaded(self.attribute) if self.attribute else Exposed.read(lambda _, kind: combine_xyz() if kind is bpy.types.NodeSocketVector else number(0.0))
        film, loading = left.film * strength + self.film, (left.residue + left.pore_solute + left.dissolved) * strength + salt.loading
        grown = positive(ruggedness(held.site, salt.crystal, 0.5, seed=seed, octaves=2.0) + 0.4) * 1.45
        crust = Layer.of(salt.color, salt.roughness, loading / salt.density * mix(salt.gathering, 1.0, grown), salt.hiding)
        salted = held.laid(crust, salt.crystal, deviation=salt.crystal * 0.02)
        lower = profile(held.hollow / math("MAXIMUM", film, 0.0002), (-1.0, 1.0)) * 2.0
        moisture = clamp(held.moisture + clamp(left.absorbed) * strength + self.moisture)
        return msgspec.structs.replace(salted, water=held.water + film * mix(self.pooling, 1.0, lower), carried=salted.carried + film, moisture=moisture, deposit=held.deposit + loading)


class Source(msgspec.Struct, frozen=True, kw_only=True):
    """Gutter, sill, pipe or roof whose water lands on this mesh beside the rain, all of it, first where it is nearest."""

    origin: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Mesh the water leaves, which also keeps the rain off")] = None
    mask: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Attribute of it that says where it leaks, empty for all of it")] = ""
    rate: Annotated[Amount, msgspec.Meta(description="Water all of it lets go", extra={"unit": "m3/s", "usual": (0.0, 0.0001)})] = 0.0
    concentration: Annotated[Amount, msgspec.Meta(description="Salt or metal that water carries", extra={"unit": "kg/m3"})] = 0.0
    storm: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Name of a storm on it, whose run-off takes the place of Mask, Rate and Concentration")] = ""
    spread: Annotated[Length, msgspec.Meta(description="Distance below it over which its water reaches this mesh", extra={"usual": (0.02, 2.0)})] = 0.3


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(
    bpy.types.GeometryNodeTree, members={"is_modifier": True, "description": "Rain and what a gutter lets fall run over the mesh, soak in and leave salt where they dry", "color_tag": "GEOMETRY"}
)
def storm(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    rain: Annotated[Length, msgspec.Meta(description="Depth of rain that falls on open level ground", extra={"usual": (0.001, 0.08)})] = 0.012,
    duration: Annotated[Seconds, msgspec.Meta(description="Time it falls over, after which the mesh dries")] = 1800.0,
    moment: Annotated[Seconds, msgspec.Meta(description="Time since the first drop at which the mesh is shown, read where Pace is 0")] = 1800.0,
    pace: Annotated[
        Amount, msgspec.Meta(description="Seconds of weather in each second of animation, played from the first frame. 0 shows one moment, whatever the frame", extra={"usual": (0.0, 1000.0)})
    ] = 0.0,
    wind: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Meters water drifts sideways for each meter it falls, in the world")] = (0.0, 0.0, 0.0),
    gusts: Annotated[Share, msgspec.Meta(description="Share of it gusts throw against upright faces")] = 0.25,
    evaporation: Annotated[Amount, msgspec.Meta(description="Depth a wet face loses in a second", extra={"unit": "m/s"})] = 6.0e-8,
    step: Annotated[Seconds, msgspec.Meta(description="Longest step of the simulation, in which water crosses one face at most. Shorter follows fast water", extra={"usual": (0.1, 30.0)})] = 10.0,
    shelter: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Roof, sill or neighbor that keeps water off")] = None,
    reach: Annotated[Length, msgspec.Meta(description="Farthest shelter or source that counts")] = 10.0,
    attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Name the Water process of a material reads the storm by")] = "water",
    guides: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Curves drawn on the mesh for water to follow")] = None,
    hold: Annotated[Length, msgspec.Meta(description="Distance from a curve at which it takes hold of the water", extra={"usual": (0.005, 0.2)})] = 0.04,
    source: Source = Source(),
    flow: Flow = Flow(),
    wetting: Wetting = Wetting(),
    pores: Pores = Pores(),
    solute: Solute = Solute(),
) -> Expr:
    """Rains on a mesh and dries it, water and salt conserved.

    Water runs between faces, so give the mesh faces about as wide as a stream. The Water process of a
    material shows film, damp and salt, and a bake of that material keeps them as maps. Two storms under
    names of their own leave two kinds of salt, as the lime of a wall and the copper of its gutter.

    Returns:
        The mesh, with an `Exposed` record under the attribute on its points and a `Budget` on its faces.
    """
    area, scale, still = Expr.of(bpy.types.GeometryNodeInputMeshFaceArea, socket="Area"), positive(flow.meters_per_unit), combine_transform()
    toward, normal = vector_math("SUBTRACT", (0.0, 0.0, 1.0), wind), Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    donor, sent, relayed = object_geometry(source.origin, still), Budget.under(source.storm), compare("NOT_EQUAL", source.storm, "")
    leaking = switch(relayed, named_attribute(source.mask, default=1.0), sent.released_water)

    def total(mesh: Expr, field: Expr, /) -> Expr:
        """Sum over a mesh of what each square meter holds."""
        return Expr.of(bpy.types.GeometryNodeAttributeStatistic, mesh, None, field * area, socket="Sum", domain="FACE") * scale * scale

    world = transform_geometry(geometry, self_object_transform())
    ways = Expr.of(bpy.types.GeometryNodeJoinGeometry, (world, object_geometry(shelter, still), Expr.of(bpy.types.GeometryNodeStoreNamedAttribute, donor, None, _LEAKING, leaking, domain="CORNER")))
    above = raycast(ways, POSITION + normal * (0.001 / scale), vector_math("SCALE", vector_math("NORMALIZE", toward), reach / scale), named_attribute(_LEAKING))
    open_face = positive(vector_math("DOT_PRODUCT", normal, toward)) + (1.0 - abs(normal["Z"])) * gusts
    near = 1.0 / (1.0 + (above.at("Hit Distance") * scale / source.spread) ** 4.0)
    world, landing = capture_attribute(world, "FACE", {"Rain": open_face * ~above, "Source": open_face * above.at("Attribute") * near})
    falling, poured = (Expr.of(bpy.types.GeometryNodeSampleIndex, world, field, INDEX, domain="FACE") for field in landing.values())
    share, ran_off, salt = poured / total(world, landing["Source"]), total(donor, sent.released_water), total(donor, sent.released_salt)
    led = msgspec.structs.replace(flow, gravity=_guided(flow.gravity, guides, hold / scale))

    def weathered(earlier: Expr | None, begin: Input[float], passing: Expr, /) -> Expr:
        """Lets the weather of one interval pass, wet while it rains and dry after."""
        inflow = share * switch(relayed, source.rate, ran_off / passing)
        return transport(
            geometry,
            falling * (rain / duration),
            inflow,
            inflow * switch(relayed, source.concentration, salt / ran_off),
            earlier=earlier,
            attribute=attribute,
            time=passing,
            rain_time=positive(duration - begin),
            step=step,
            evaporation=evaporation,
            flow=led,
            wetting=wetting,
            pores=pores,
            solute=solute,
        )

    def advanced(elapsed: Expr, held: dict[str, Expr], /) -> dict[str, Expr]:
        return {"geometry": weathered(held["geometry"], held["time"] * pace, elapsed * pace), "time": held["time"] + elapsed}

    played = simulation_zone({"geometry": geometry, "time": number(0.0)}, advanced)["geometry"]
    return Exposed.under(attribute).published(switch(positive(pace) > 0.0, weathered(None, 0.0, number(moment)), played), attribute, "POINT")


def _guided(gravity: Input, guides: Input, width: Expr, /) -> Expr:
    """Turns gravity along the nearest of drawn curves, within a width of it."""
    place = self_object_transform() @ POSITION
    points = Expr(
        kind=bpy.types.GeometryNodeCurveToPoints,
        members={"mode": "LENGTH"},
        inputs=(("Curve", object_geometry(guides, combine_transform())), ("Length", width * 0.5)),
        socket="Points",
        socket_type=bpy.types.NodeSocketGeometry,
    )
    nearest = Expr.of(bpy.types.GeometryNodeProximity, points, None, place, target_element="POINTS")
    along = vector_math("NORMALIZE", sample_at_nearest(points, points.at("Tangent", bpy.types.NodeSocketVector), place))
    held = nearest.at("Is Valid", bpy.types.NodeSocketBool) * clamp(2.0 - nearest.at("Distance", bpy.types.NodeSocketFloat) * 2.0 / width)
    return mix(held, gravity, vector_math("SCALE", along, vector_math("LENGTH", gravity)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Source", "Water", "storm"]
