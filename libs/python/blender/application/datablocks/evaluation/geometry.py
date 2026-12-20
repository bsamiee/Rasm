"""Detached geometry components and attributes from an evaluated dependency graph."""

from collections.abc import Iterable
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok, option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.references import IdName
from rasm.records.faults import Fault, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


class AttributeColumn(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Detached attribute in its native domain and value order."""

    name: str
    domain: "rna_enums.AttributeDomainItems"
    data_type: "rna_enums.AttributeTypeItems"
    values: NDArray[numpy.float32 | numpy.int32 | numpy.bool_] | tuple[bytes, ...]


class PointGeometry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Object-local positions and requested point columns."""

    positions: NDArray[numpy.float32]
    attributes: tuple[AttributeColumn, ...]


class MeshGeometry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Object-local polygon topology and requested mesh columns."""

    positions: NDArray[numpy.float32]
    edges: NDArray[numpy.int32]
    corner_vertices: NDArray[numpy.int32]
    corner_edges: NDArray[numpy.int32]
    face_offsets: NDArray[numpy.int32]
    face_materials: NDArray[numpy.int32]
    materials: tuple[IdName | None, ...]
    attributes: tuple[AttributeColumn, ...]


class GeometryInstances(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Native instance point columns and their ordered prototype table."""

    transforms: NDArray[numpy.float32 | numpy.int32 | numpy.bool_]
    reference_indices: NDArray[numpy.float32 | numpy.int32 | numpy.bool_]
    references: tuple["Geometry | tuple[rna_enums.IdTypeItems, IdName] | None", ...]
    attributes: tuple[AttributeColumn, ...]


class Geometry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Detached geometry components, with a world transform for an object root."""

    name: str
    mesh: MeshGeometry | None
    points: PointGeometry | None
    instances: GeometryInstances | None
    matrix_world: tuple[tuple[float, ...], ...] | None = None


def _bulk[T: numpy.float32 | numpy.int32 | numpy.bool_, V](data: "bpy.types.bpy_prop_collection[V]", member: str, dtype: type[T], /, shape: tuple[int, ...] = ()) -> NDArray[T]:
    values = numpy.empty((len(data), *shape), dtype=dtype)
    data.foreach_get(member, values.reshape(-1))
    return values


def attribute_values(attribute: bpy.types.Attribute, /) -> NDArray[numpy.float32 | numpy.int32 | numpy.bool_]:
    """Copies a numeric attribute in RNA's scalar format, with matrix rows in NumPy axis order."""
    definition = attribute.bl_rna.properties["data"]
    element = definition.fixed_type if isinstance(definition, bpy.types.CollectionProperty) else None
    members = element.properties if element is not None else ()
    member = next((prop for prop in members if isinstance(prop, bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.BoolProperty)), None)
    dtype: type[numpy.float32 | numpy.int32 | numpy.bool_]
    match member:
        case bpy.types.FloatProperty():
            dtype = numpy.float32
        case bpy.types.IntProperty():
            dtype = numpy.int32
        case bpy.types.BoolProperty():
            dtype = numpy.bool_
        case _:
            raise TypeError(attribute.data_type)
    shape = tuple(filter(None, member.array_dimensions))
    values = _bulk(getattr(attribute, definition.identifier), member.identifier, dtype, shape)
    return values.swapaxes(-1, -2) if len(shape) == 2 else values


def _columns(owner: bpy.types.Mesh | bpy.types.PointCloud, names: tuple[str, ...], /) -> tuple[AttributeColumn, ...]:
    return tuple(
        AttributeColumn(
            name=attribute.name,
            domain=attribute.domain,
            data_type=attribute.data_type,
            values=tuple(value.value for value in attribute.data) if isinstance(attribute, bpy.types.StringAttribute) else attribute_values(attribute),
        )
        for name in names
        if (attribute := owner.attributes.get(name)) is not None
    )


def _mesh(mesh: bpy.types.Mesh, names: tuple[str, ...], /) -> MeshGeometry:
    corners = mesh.loops
    faces = mesh.polygons
    offsets = numpy.empty(len(faces) + 1, dtype=numpy.int32)
    faces.foreach_get("loop_start", offsets[:-1])
    offsets[-1] = len(corners)
    return MeshGeometry(
        positions=_bulk(mesh.vertices, "co", numpy.float32, (3,)),
        edges=_bulk(mesh.edges, "vertices", numpy.int32, (2,)),
        corner_vertices=_bulk(corners, "vertex_index", numpy.int32),
        corner_edges=_bulk(corners, "edge_index", numpy.int32),
        face_offsets=offsets,
        face_materials=_bulk(faces, "material_index", numpy.int32),
        materials=tuple(IdName.of(material) if material is not None else None for material in mesh.materials),
        attributes=_columns(mesh, names),
    )


def geometry(
    source: bpy.types.Object,
    depsgraph: bpy.types.Depsgraph,
    /,
    *,
    mesh_attributes: Iterable[str] | None = (),
    point_attributes: Iterable[str] | None = (),
    instance_attributes: Iterable[str] | None = (),
    base_mesh: bool = False,
) -> Outcome[Geometry]:
    """Copy selected geometry from the evaluated dependency graph before its next update."""
    mesh_names = None if mesh_attributes is None else tuple(dict.fromkeys(mesh_attributes))
    point_names = None if point_attributes is None else tuple(dict.fromkeys(point_attributes))
    transform, index = "instance_transform", ".reference_index"
    instance_names = None if instance_attributes is None else tuple(name for name in dict.fromkeys(instance_attributes) if name not in {transform, index})

    def reference(value: bpy.types.GeometrySet | bpy.types.Object | bpy.types.Collection | None, /) -> "Geometry | tuple[rna_enums.IdTypeItems, IdName] | None":
        match value:
            case bpy.types.GeometrySet():
                return project(value)
            case None:
                return None
            case _:
                return value.id_type, IdName.of(value.original or value)

    def project(held: bpy.types.GeometrySet, /, matrix: tuple[tuple[float, ...], ...] | None = None) -> Geometry:
        return Geometry(
            name=held.name,
            matrix_world=matrix,
            mesh=_mesh(mesh, mesh_names) if mesh_names is not None and (mesh := held.mesh_base if base_mesh else held.mesh) is not None else None,
            points=PointGeometry(positions=_bulk(points.points, "co", numpy.float32, (3,)), attributes=_columns(points, point_names))
            if point_names is not None and (points := held.pointcloud) is not None
            else None,
            instances=(
                option
                .of_optional(held.instances_pointcloud())
                .map(
                    lambda placements: GeometryInstances(
                        transforms=attribute_values(placements.attributes[transform]),
                        reference_indices=attribute_values(placements.attributes[index]),
                        references=tuple(map(reference, held.instance_references())),
                        attributes=_columns(placements, instance_names),
                    )
                )
                .to_optional()
            )
            if instance_names is not None
            else None,
        )

    try:
        evaluated = (source.original or source).evaluated_get(depsgraph)
        return Ok(project(evaluated.evaluated_geometry(), tuple(row[:] for row in evaluated.matrix_world[:])))
    except (KeyError, RuntimeError, TypeError) as error:
        return Error(Fault.of(HostReason.REFUSED, source, error))


__all__ = ["AttributeColumn", "Geometry", "GeometryInstances", "MeshGeometry", "PointGeometry", "attribute_values", "geometry"]
