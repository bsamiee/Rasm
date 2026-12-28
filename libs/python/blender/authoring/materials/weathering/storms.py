"""Rain that falls on a mesh as time plays, runs over it, soaks in and leaves its salt."""

from typing import Annotated

import bpy
import msgspec
from rasm.nodes.expressions.matrices import combine_transform, invert_matrix, transform_direction, transform_point
from rasm.nodes.expressions.values import boolean_math, Expr, Input, math, positive, vector_math
from rasm.nodes.geometry.attributes import POSITION
from rasm.nodes.groups.functions import node_group

from rasm.materials.weathering.events import Exposed
from rasm.materials.weathering.transport import Exposure, Flow, Pores, simulate, Solute, transport, Wetting
from rasm.nodes.geometry.meshes import join_geometry
from rasm.nodes.geometry.queries import object_geometry, raycast, self_object_transform, transform_geometry

# --- [TYPES] ----------------------------------------------------------------------------

type Seconds = Annotated[Input[float], bpy.types.NodeSocketFloatTimeAbsolute, msgspec.Meta(ge=0.0)]

# --- [OPERATIONS] -----------------------------------------------------------------------


def rainfall(geometry: Expr, shelter: Input, wind: Input, reach: Input[float], gusts: Input[float], /) -> Expr:
    """Rain a face receives over what open level ground does, nothing where the mesh or a shelter stands in its way."""
    receiver = self_object_transform()
    upright = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    covector = Expr.of(bpy.types.FunctionNodeTransposeMatrix, invert_matrix(receiver), socket_type=bpy.types.NodeSocketMatrix)
    normal = vector_math("NORMALIZE", transform_direction(upright, covector))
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
    supply = rainfall(geometry, shelter, wind, reach, gusts) * math("DIVIDE", rain, duration)

    def advanced(earlier: Expr, time: Expr, elapsed: Expr, /) -> Expr:
        """Lets the weather of one frame pass, wet while it rains and dry after."""
        begin, passing = time * pace, elapsed * pace
        wet = math("MINIMUM", positive(math("SUBTRACT", duration, begin)), passing)
        exposure = Exposure(initial_attribute=attribute, initial_geometry=earlier, start_time=begin, wet_time=wet, dry_time=passing - wet, time_step=step, evaporation=evaporation)
        return transport(geometry, supply, attribute=attribute, exposure=exposure, flow=flow, wetting=wetting, pores=pores, solute=solute)

    return Exposed.under(attribute).published(simulate(geometry, advanced), attribute, "POINT")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["storm"]
