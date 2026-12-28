"""Detached geometry components and attributes from an evaluated dependency graph."""

from collections.abc import Callable, Iterable
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok, option
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.transforms import matrix_rows
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import DTYPES
from rasm.records.faults import Fault, Outcome

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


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


class CurvesGeometry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Object-local curve control points, offsets, materials, and attributes."""

    positions: NDArray[numpy.float32]
    curve_offsets: NDArray[numpy.int32]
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
    curves: CurvesGeometry | None = None
    matrix_world: tuple[tuple[float, ...], ...] | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------


def geometry(
    source: bpy.types.Object,
    depsgraph: bpy.types.Depsgraph,
    /,
    *,
    mesh_attributes: Iterable[str] | None = (),
    point_attributes: Iterable[str] | None = (),
    instance_attributes: Iterable[str] | None = (),
    curve_attributes: Iterable[str] | None = (),
    base_mesh: bool = False,
) -> Outcome[Geometry]:
    """Copy selected components, with None omitting a component and an empty selection copying only topology."""
    mesh_names = None if mesh_attributes is None else tuple(mesh_attributes)
    point_names = None if point_attributes is None else tuple(point_attributes)
    curve_names = None if curve_attributes is None else tuple(curve_attributes)
    transform, index = "instance_transform", ".reference_index"
    instance_names = None if instance_attributes is None else tuple(name for name in instance_attributes if name not in {transform, index})

    def reference(value: bpy.types.GeometrySet | bpy.types.Object | bpy.types.Collection | None, /) -> "Geometry | tuple[rna_enums.IdTypeItems, IdName] | None":
        match value:
            case bpy.types.GeometrySet():
                return project(value)
            case None:
                return None
            case _:
                return value.id_type, IdName.of(value.original or value)

    def instances(held: bpy.types.GeometrySet, names: tuple[str, ...], /) -> GeometryInstances | None:
        def copied(placements: bpy.types.PointCloud) -> GeometryInstances:
            return GeometryInstances(
                transforms=attribute_values(placements.attributes[transform]),
                reference_indices=attribute_values(placements.attributes[index]),
                references=tuple(map(reference, held.instance_references())),
                attributes=attribute_columns(placements, names),
            )

        return option.of_optional(held.instances_pointcloud()).map(copied).to_optional()

    def project(held: bpy.types.GeometrySet, /, matrix: tuple[tuple[float, ...], ...] | None = None) -> Geometry:
        return Geometry(
            name=held.name,
            matrix_world=matrix,
            mesh=_mesh(mesh, mesh_names) if mesh_names is not None and (mesh := held.mesh_base if base_mesh else held.mesh) is not None else None,
            curves=_curves(curves, curve_names) if curve_names is not None and (curves := held.curves) is not None else None,
            points=PointGeometry(positions=_bulk(points.points, "co", numpy.float32, (3,)), attributes=attribute_columns(points, point_names))
            if point_names is not None and (points := held.pointcloud) is not None
            else None,
            instances=instances(held, instance_names) if instance_names is not None else None,
        )

    return evaluated_geometry(source, depsgraph, lambda evaluated, held: project(held, matrix_rows(evaluated.matrix_world)))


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
        attributes=attribute_columns(mesh, names),
    )


def _curves(curves: bpy.types.Curves, names: tuple[str, ...], /) -> CurvesGeometry:
    return CurvesGeometry(
        positions=_bulk(curves.position_data, "vector", numpy.float32, (3,)),
        curve_offsets=_bulk(curves.curve_offset_data, "value", numpy.int32),
        materials=tuple(IdName.of(material) if material is not None else None for material in curves.materials),
        attributes=attribute_columns(curves, names),
    )


def evaluated_geometry[T](source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, read: Callable[[bpy.types.Object, bpy.types.GeometrySet], T], /) -> Outcome[T]:
    """Copies values from evaluated geometry while its geometry set stays alive."""
    try:
        evaluated = (source.original or source).evaluated_get(depsgraph)
        held = evaluated.evaluated_geometry()
        return Ok(read(evaluated, held))
    except (KeyError, ReferenceError, RuntimeError, TypeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, source, error))


def attribute_columns(
    owner: bpy.types.Mesh | bpy.types.PointCloud | bpy.types.Curves | bpy.types.GreasePencil | bpy.types.GreasePencilDrawing, /, names: Iterable[str] | None = None
) -> tuple[AttributeColumn, ...]:
    """Copies all available attributes, or distinct named attributes in requested order."""
    attributes = owner.attributes
    return tuple(
        AttributeColumn(
            name=attribute.name,
            domain=attribute.domain,
            data_type=attribute.data_type,
            values=tuple(value.value for value in attribute.data) if isinstance(attribute, bpy.types.StringAttribute) else attribute_values(attribute),
        )
        for attribute in (attributes if names is None else map(attributes.get, dict.fromkeys(names)))
        if attribute is not None
    )


def attribute_values(attribute: bpy.types.Attribute, /) -> NDArray[numpy.float32 | numpy.int32 | numpy.bool_]:
    """Copies a numeric attribute in RNA's scalar format, with matrix rows in NumPy axis order."""
    definition = attribute.bl_rna.properties["data"]
    element = definition.fixed_type if isinstance(definition, bpy.types.CollectionProperty) else None
    member = next((prop for prop in (() if element is None else element.properties) if isinstance(prop, bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.BoolProperty)), None)
    if member is None:
        raise TypeError(attribute.data_type)
    shape = tuple(filter(None, member.array_dimensions))
    values = _bulk(getattr(attribute, definition.identifier), member.identifier, DTYPES[type(member)], shape)
    return values.swapaxes(-1, -2) if len(shape) == 2 else values


def _bulk[T: numpy.float32 | numpy.int32 | numpy.bool_, V](data: "bpy.types.bpy_prop_collection[V]", member: str, dtype: type[T], /, shape: tuple[int, ...] = ()) -> NDArray[T]:
    values = numpy.empty((len(data), *shape), dtype=dtype)
    data.foreach_get(member, values.reshape(-1))
    return values


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AttributeColumn", "CurvesGeometry", "Geometry", "GeometryInstances", "MeshGeometry", "PointGeometry", "attribute_columns", "attribute_values", "evaluated_geometry", "geometry"]
