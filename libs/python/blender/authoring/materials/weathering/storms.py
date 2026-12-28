"""Rain that falls on a mesh as time plays, runs over it, soaks in and leaves its salt, and the water, damp and salt a material shows of it."""

from typing import Annotated, override

import bpy
import msgspec

from rasm.materials.forming.fields import profile, ruggedness
from rasm.materials.forming.processes import Amount, Layer, Length, Process, Share, SurfaceState
from rasm.materials.surfaces.inputs import Color
from rasm.materials.weathering.events import Exposed, placed_normal, ZERO
from rasm.materials.weathering.transport import Exposure, Flow, Pores, simulate, Solute, transport, Wetting
from rasm.nodes.expressions.matrices import combine_transform, transform_point
from rasm.nodes.expressions.values import boolean_math, clamp, combine_xyz, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.geometry.attributes import POSITION
from rasm.nodes.geometry.meshes import join_geometry
from rasm.nodes.geometry.queries import object_geometry, raycast, self_object_transform, transform_geometry
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.sockets import Fixed

# --- [TYPES] ----------------------------------------------------------------------------

type Seconds = Annotated[Input[float], bpy.types.NodeSocketFloatTimeAbsolute, msgspec.Meta(ge=0.0)]
type Loading = Annotated[Input[float], msgspec.Meta(ge=0.0, extra={"unit": "kg/m2"})]


class Salt(msgspec.Struct, frozen=True, kw_only=True):
    """Crystals water leaves where it dries."""

    loading: Annotated[Loading, msgspec.Meta(description="Salt on every place, beside what a storm left", extra={"usual": (0.0, 0.5)})] = 0.0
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
        storm = Exposed.shaded(self.attribute) if self.attribute else Exposed.read(lambda _, kind: combine_xyz() if kind is bpy.types.NodeSocketVector else ZERO)
        film, loading = storm.film * strength + self.film, (storm.residue + storm.pore_solute + storm.dissolved) * strength + salt.loading
        grown = positive(ruggedness(held.site, salt.crystal, 0.5, seed=seed, octaves=2.0) + 0.4) * 1.45
        crust = Layer.of(salt.color, salt.roughness, loading / salt.density * mix(salt.gathering, 1.0, grown), salt.hiding)
        salted = held.laid(crust, salt.crystal, deviation=salt.crystal * 0.02)
        lower = profile(held.hollow / math("MAXIMUM", film, 0.0002), (-1.0, 1.0)) * 2.0
        moisture = clamp(held.moisture + clamp(storm.absorbed) * strength + self.moisture)
        return msgspec.structs.replace(salted, water=held.water + film * mix(self.pooling, 1.0, lower), carried=salted.carried + film, moisture=moisture, deposit=held.deposit + loading)


# --- [OPERATIONS] -----------------------------------------------------------------------


def rainfall(geometry: Expr, shelter: Input, wind: Input, reach: Input[float], gusts: Input[float], /) -> Expr:
    """Rain a face receives over what open level ground does, nothing where the mesh or a shelter stands in its way."""
    receiver = self_object_transform()
    normal = vector_math("NORMALIZE", placed_normal(receiver))
    toward = vector_math("SUBTRACT", (0.0, 0.0, 1.0), wind)
    start = transform_point(POSITION, receiver) + normal * 0.001
    ways = join_geometry(transform_geometry(geometry, receiver), object_geometry(shelter, combine_transform()))
    covered = raycast(ways, start, vector_math("SCALE", vector_math("NORMALIZE", toward), reach))
    arriving = positive(vector_math("DOT_PRODUCT", normal, toward)) + (1.0 - abs(normal["Z"])) * gusts
    return arriving * boolean_math("NOT", covered)


@node_group(
    bpy.types.GeometryNodeTree, members={"is_modifier": True, "description": "Rain runs over the mesh as the animation plays, soaks in and leaves salt where it dries", "color_tag": "GEOMETRY"}
)
def storm(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry],
    /,
    *,
    rain: Annotated[Input[float], msgspec.Meta(ge=0.0, description="Depth of rain that falls on open level ground", extra={"unit": "m", "usual": (0.001, 0.08)})] = 0.012,
    duration: Annotated[Seconds, msgspec.Meta(description="Time it falls over, after which the mesh dries")] = 1800.0,
    pace: Annotated[Input[float], msgspec.Meta(ge=0.0, description="Seconds of weather in each second of animation")] = 240.0,
    wind: Annotated[Input, bpy.types.NodeSocketVector, msgspec.Meta(description="Meters rain drifts sideways for each meter it falls, in the world")] = (0.0, 0.0, 0.0),
    gusts: Annotated[Input[float], bpy.types.NodeSocketFloatFactor, msgspec.Meta(ge=0.0, le=1.0, description="Share of the rain gusts throw against upright faces")] = 0.25,
    evaporation: Annotated[Input[float], msgspec.Meta(ge=0.0, description="Depth a wet face loses in a second, in meters")] = 6.0e-8,
    step: Annotated[Seconds, msgspec.Meta(description="Longest step of the simulation. Shorter follows fast water, longer plays faster")] = 0.5,
    shelter: Annotated[Input, bpy.types.NodeSocketObject, msgspec.Meta(description="Roof, sill or neighbor that keeps rain off")] = None,
    reach: Annotated[Input[float], bpy.types.NodeSocketFloatDistance, msgspec.Meta(ge=0.0, description="Farthest shelter that counts")] = 10.0,
    attribute: Annotated[Input, bpy.types.NodeSocketString, msgspec.Meta(description="Name the Water process of a material reads the storm by")] = "water",
    flow: Flow = Flow(outlet=1.0),
    wetting: Wetting = Wetting(),
    pores: Pores = Pores(pore_capacity=0.0015, sorptivity=0.00012, uptake_rate=0.002, pore_drying=0.00002),
    solute: Solute = Solute(concentration=0.4, solubility=200.0, dissolution_rate=0.02),
) -> Expr:
    """Rains on a mesh and dries it, water and salt conserved from frame to frame.

    Play the animation from its first frame. Water runs between faces, so give the mesh faces about as
    wide as a stream. Its Water process then shows film, damp and salt in the material, and a bake of
    that material keeps them as maps.

    Returns:
        The mesh, with an `Exposed` record under the attribute on its points.
    """
    supply = rainfall(geometry, shelter, wind, reach, gusts) * (rain / duration)

    def advanced(earlier: Expr, time: Expr, elapsed: Expr, /) -> Expr:
        """Lets the weather of one frame pass, wet while it rains and dry after."""
        begin, passing = time * pace, elapsed * pace
        wet = math("MINIMUM", positive(duration - begin), passing)
        exposure = Exposure(initial_attribute=attribute, initial_geometry=earlier, start_time=begin, wet_time=wet, dry_time=passing - wet, time_step=step, evaporation=evaporation)
        return transport(geometry, supply, attribute=attribute, exposure=exposure, flow=flow, wetting=wetting, pores=pores, solute=solute)

    return Exposed.under(attribute).published(simulate(geometry, advanced), attribute, "POINT")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Water", "storm"]
