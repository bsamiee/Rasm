"""Layers of cloud as volumes in meters, and the density field they are made of."""

from contextlib import ExitStack
from functools import partial
from itertools import product
from typing import Annotated, Final

import bpy
from mathutils import Color, Vector
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects.creation import acquire_object
from rasm.datablocks.objects.geometry import write_mesh
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import Outcome
from rasm.records.transactions import commit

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


@node_group(bpy.types.ShaderNodeTree, key=item_key("worlds", "cloud_density"), name=bpy.path.display_name("cloud_density"))
def cloud_density(
    position: Annotated[Expr, bpy.types.NodeSocketVector],
    extent: Annotated[Expr, bpy.types.NodeSocketVector],
    coverage: Input[float],
    mass_size: Input[float],
    detail_size: Input[float],
    erosion: Input[float],
    rise: Input[float],
    fall: Input[float],
    weather: Input[float] = 1.0,
    offset: Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
    wind_shear: Annotated[Expr | tuple[float, float, float], bpy.types.NodeSocketVector] = (0.0, 0.0, 0.0),
) -> Expr:
    """Returns a cloud water fraction in layer coordinates, with independent weather, elevation, mass, and erosion fields."""
    height = math("MULTIPLY", position["Z"] / extent["Z"] + 0.5, 1.0, clamp=True)

    def ramp(edge: Input[float], value: Expr) -> Expr:
        return Expr(
            kind=bpy.types.ShaderNodeMapRange,
            inputs=(("Value", value), ("From Max", math("MAXIMUM", edge, float(numpy.finfo(numpy.float32).eps)))),
            members={"interpolation_type": "SMOOTHSTEP"},
            socket="Result",
        )

    profile = ramp(rise, height) * ramp(fall, 1.0 - height)
    edge = math("MINIMUM", *(extent[axis] * 0.5 - abs(position[axis]) for axis in ("X", "Y")))
    moving = position + offset + height * wind_shear

    def texture(kind: type[bpy.types.Node], scale: Input[float], socket: str) -> Expr:
        return Expr(kind=kind, inputs=(("Vector", moving), ("Scale", math("DIVIDE", 1.0, scale))), socket=socket)

    mass = texture(bpy.types.ShaderNodeTexNoise, mass_size, "Fac")
    detail = texture(bpy.types.ShaderNodeTexVoronoi, detail_size, "Distance")
    threshold = 1.0 - math("MULTIPLY", weather, coverage, clamp=True)
    density = math("MAXIMUM", mass - threshold - detail * erosion * (1.0 - profile), 0.0)
    return density * profile * ramp(mass_size, edge)


def place_cloud_layer(scene: bpy.types.Scene, cloud: CloudLayer, namespace: str, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Object]:
    """Places an independent native cloud volume that scatters and shadows under scene lighting."""
    name = f"{scene.name} Cloud Layer"
    meters_per_unit = length_scale(scene.unit_settings)
    position = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Object", socket_type=bpy.types.NodeSocketVector) * meters_per_unit
    density = cloud_density(position, combine_xyz(*cloud.extent[:]), cloud.coverage, cloud.mass_size, cloud.detail_size, cloud.erosion, cloud.rise, cloud.fall)
    extinction = density * (cloud.extinction * meters_per_unit)
    albedo = cloud.albedo[:]
    volume = Expr(
        kind=bpy.types.ShaderNodeVolumeCoefficients,
        inputs=(
            ("Absorption Coefficients", vector_math("SCALE", tuple(1.0 - value for value in albedo), extinction)),
            ("Scatter Coefficients", vector_math("SCALE", albedo, extinction)),
            ("Diameter", cloud.diameter),
        ),
        members={"phase": "MIE"},
        socket="Volume",
        socket_type=bpy.types.NodeSocketShader,
    )
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Volume", volume),), members={"is_active_output": True})

    def shade(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
        return reconcile_tree(output, material, namespace, scope=rollback).map(lambda _: material)

    def meshed(mesh: bpy.types.Mesh) -> Outcome[bpy.types.Mesh]:
        corners = numpy.array(tuple(product((-0.5, 0.5), repeat=3))) * cloud.extent[:] / meters_per_unit
        return (
            write_mesh(mesh, corners, ((0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)))
            .bind(lambda _: bpy_call(name, bpy.data.materials.new, name))
            .bind(lambda material: CLOUD_MATERIAL.adopt(namespace, material, source=scene, fill=shade, scope=rollback))
            .map(mesh.materials.append)
            .map(lambda _: mesh)
        )

    with ExitStack() as rollback:
        return commit(
            acquire_object((CLOUD_OBJECT, CLOUD_MESH), name, partial(bpy.data.meshes.new, name), scene.collection, namespace, source=scene, scope=rollback, fill=meshed).bind(
                lambda pair: write(pair[0], {"location": tuple(component / meters_per_unit for component in cloud.center)}).map(lambda _: pair[0])
            ),
            rollback,
            scope,
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
