"""Place volumetric cloud layers and author their density fields."""

from contextlib import ExitStack
from functools import partial
from typing import Annotated, Final

import bmesh
import bpy
from expression import NOTHING, Option, Some
from expression.extra.result import catch
from mathutils import Color, Matrix, Vector
import numpy

from rasm.addons.commands.calls import Call
from rasm.addons.commands.dialogs import Popup
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.rna.writes import written
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr, math, Scalar, vector, xyz
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.graphs.topology import OUTPUTS
from rasm.nodes.interfaces.records import item_key
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import Fault, Outcome
from rasm.records.transactions import commit
from rasm.scene_editing.objects.creation import owned_object

# --- [VALUES] ---------------------------------------------------------------------------

CLOUD_OBJECT: Final = Ownership(kind=bpy.types.Object, key="cloud_layer", persistence=Persistence.USED, single=False)
CLOUD_MESH: Final = Ownership(kind=bpy.types.Mesh, key=CLOUD_OBJECT.key, persistence=Persistence.USED, single=False)
CLOUD_MATERIAL: Final = Ownership(kind=bpy.types.Material, key=CLOUD_OBJECT.key, persistence=Persistence.USED, single=False)

# --- [TYPES] ----------------------------------------------------------------------------


class CloudLayer(bpy.types.PropertyGroup):
    """Bounded cloud layer with dimensions in meters and extinction per meter."""

    center: Annotated[Vector, bpy.props.FloatVectorProperty(name="Center (m)", size=3, default=(0.0, 0.0, 1500.0))]
    extent: Annotated[Vector, bpy.props.FloatVectorProperty(name="Extent (m)", size=3, min=0.01, default=(16000.0, 16000.0, 800.0))]
    coverage: Annotated[float, bpy.props.FloatProperty(name="Coverage", subtype="FACTOR", min=0.0, max=1.0, default=0.6)]
    mass_size: Annotated[float, bpy.props.FloatProperty(name="Mass Scale (m)", min=0.01, default=1200.0)]
    detail_size: Annotated[float, bpy.props.FloatProperty(name="Erosion Scale (m)", min=0.01, default=170.0)]
    erosion: Annotated[float, bpy.props.FloatProperty(name="Erosion", subtype="FACTOR", min=0.0, max=1.0, default=0.24)]
    rise: Annotated[float, bpy.props.FloatProperty(name="Base Transition", subtype="FACTOR", min=0.0, max=1.0, default=0.17)]
    fall: Annotated[float, bpy.props.FloatProperty(name="Top Transition", subtype="FACTOR", min=0.0, max=1.0, default=0.46)]
    extinction: Annotated[float, bpy.props.FloatProperty(name="Extinction (1/m)", min=0.0, soft_max=0.1, default=0.015, precision=4)]
    diameter: Annotated[float, bpy.props.FloatProperty(name="Droplet Diameter (μm)", min=0.0, max=50.0, default=20.0)]
    albedo: Annotated[Color, bpy.props.FloatVectorProperty(name="Scattering Albedo", subtype="COLOR", size=3, min=0.0, max=1.0, default=(0.999, 0.999, 0.999))]


# --- [OPERATIONS] -----------------------------------------------------------------------


@grouped(kind=bpy.types.ShaderNodeTree, key=Some(item_key("worlds", "cloud_density")), name=Some(bpy.path.display_name("cloud_density")))
def cloud_density(
    position: Annotated[Expr, bpy.types.NodeSocketVector],
    extent: Annotated[Expr, bpy.types.NodeSocketVector],
    coverage: Scalar,
    mass_size: Scalar,
    detail_size: Scalar,
    erosion: Scalar,
    rise: Scalar,
    fall: Scalar,
    weather: Scalar = 1.0,
    offset: Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    wind_shear: Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
) -> Expr:
    """Returns a cloud water fraction in layer coordinates, with independent weather, elevation, mass, and erosion fields."""
    height = math("MULTIPLY", position["Z"] / extent["Z"] + 0.5, 1.0, clamp=True)

    def ramp(edge: Scalar, value: Expr) -> Expr:
        return Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Value", value), ("From Max", math("MAXIMUM", edge, float(numpy.finfo(numpy.float32).eps)))),
            members={"interpolation_type": "SMOOTHSTEP"},
            socket="Result",
        )

    profile = ramp(rise, height) * ramp(fall, 1.0 - height)
    edge = math("MINIMUM", *(extent[axis] * 0.5 - abs(position[axis]) for axis in ("X", "Y")))
    moving = position + offset + height * wind_shear

    def texture(kind: type[bpy.types.Node], scale: Scalar, socket: str) -> Expr:
        return Expr(kind=kind, inputs=(("Vector", moving), ("Scale", math("DIVIDE", 1.0, scale))), socket=socket)

    mass = texture(bpy.types.ShaderNodeTexNoise, mass_size, "Fac")
    detail = texture(bpy.types.ShaderNodeTexVoronoi, detail_size, "Distance")
    threshold = 1.0 - math("MULTIPLY", weather, coverage, clamp=True)
    density = math("MAXIMUM", mass - threshold - detail * erosion * (1.0 - profile), 0.0)
    return density * profile * ramp(mass_size, edge)


def placed_cloud(scene: bpy.types.Scene, cloud: CloudLayer, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Object]:
    """Places an independent native cloud volume that scatters and shadows under scene lighting."""
    name = f"{scene.name} Cloud Layer"
    meters_per_unit = length_scale(scene.unit_settings)
    position = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector) * meters_per_unit
    density = cloud_density(position, xyz(*cloud.extent[:]), cloud.coverage, cloud.mass_size, cloud.detail_size, cloud.erosion, cloud.rise, cloud.fall)
    extinction = density * (cloud.extinction * meters_per_unit)
    albedo = cloud.albedo[:]
    volume = Expr(
        kind=bpy.types.ShaderNodeVolumeCoefficients,
        inputs=(
            ("Absorption Coefficients", vector("SCALE", tuple(1.0 - value for value in albedo), extinction)),
            ("Scatter Coefficients", vector("SCALE", albedo, extinction)),
            ("Diameter", cloud.diameter),
        ),
        members={"phase": "MIE"},
        socket="Volume",
        socket_type=bpy.types.NodeSocketShader,
    )
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Volume", volume),), members={"is_active_output": True}, key=Some(OUTPUTS))

    def prepared(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
        return (
            lower_expressions(bpy.types.ShaderNodeTree, output)
            .bind(lambda graph: tree_of(material).bind(lambda tree: reconcile_tree(graph, tree, identity.manifest.id, scope=Some(rollback))))
            .map(lambda _: material)
        )

    def meshed(mesh: bpy.types.Mesh) -> Outcome[bpy.types.Mesh]:
        with ExitStack() as native:
            bounds = bmesh.new()
            native.callback(bounds.free)
            extent = tuple(component / meters_per_unit for component in cloud.extent)
            bmesh.ops.create_cube(bounds, size=1.0, matrix=Matrix.Diagonal((*extent, 1.0)))
            bounds.to_mesh(mesh)
        return (
            catch(bpy.data.materials.new, exception=RuntimeError)(name)
            .map_error(partial(Fault.of, BlenderReason.REFUSED, name))
            .bind(lambda material: CLOUD_MATERIAL.adopt(identity.manifest.id, material, source=Some(scene), filled=prepared, scope=Some(rollback)))
            .map(mesh.materials.append)
            .map(lambda _: mesh)
        )

    with ExitStack() as rollback:
        return commit(
            owned_object((CLOUD_OBJECT, CLOUD_MESH), name, partial(bpy.data.meshes.new, name), scene.collection, identity.manifest.id, of=Some(scene), scope=Some(rollback), seeded=meshed).bind(
                lambda pair: written(pair[0], ("location",), tuple(component / meters_per_unit for component in cloud.center)).map(lambda _: pair[0])
            ),
            rollback,
            scope,
        )


@Operator.of(CloudLayer, invoke=Some(Popup[CloudLayer].dialog()))
def cloud_place(call: Call[CloudLayer]) -> Outcome[Done]:
    """Adds an editable atmospheric cloud volume to the scene."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: placed_cloud(scene, call.properties, call.identity)).map(lambda _: Done())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CloudLayer", "cloud_density", "placed_cloud"]
