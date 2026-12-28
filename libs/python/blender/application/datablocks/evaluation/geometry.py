"""Evaluated geometry copied into arrays that outlive the dependency graph."""

from collections.abc import Container, Iterable, Iterator, Mapping
from types import MappingProxyType
from typing import Self, TYPE_CHECKING

import bpy
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.arrays import member_values
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.values import DTYPES
from rasm.records.faults import Outcome
from rasm.records.structs import ArrayRecord

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type AttributeOwner = bpy.types.Mesh | bpy.types.PointCloud | bpy.types.Curves | bpy.types.GreasePencil | bpy.types.GreasePencilDrawing


class AttributeColumn(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Values of one attribute, one row for each element of its domain in Blender's order."""

    domain: "rna_enums.AttributeDomainItems"
    data_type: "rna_enums.AttributeTypeItems"
    values: NDArray[numpy.float32 | numpy.int32 | numpy.bool_] | tuple[bytes, ...]

    @classmethod
    def of(cls, owner: AttributeOwner, names: Iterable[str] | None = None, /) -> Mapping[str, Self]:
        """Copies the named attributes an owner has, every one without names, keyed by name."""
        held = owner.attributes
        return MappingProxyType({
            attribute.name: cls(
                domain=attribute.domain,
                data_type=attribute.data_type,
                values=tuple(value.value for value in attribute.data) if isinstance(attribute, bpy.types.StringAttribute) else attribute_values(attribute),
            )
            for attribute in (held if names is None else map(held.get, names))
            if attribute is not None
        })


class PointGeometry(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Points of a cloud in object space."""

    positions: NDArray[numpy.float32]
    attributes: Mapping[str, AttributeColumn]


class MeshGeometry(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Polygons of a mesh in object space. Face `n` holds the corners from `face_offsets[n]` up to `face_offsets[n + 1]`."""

    positions: NDArray[numpy.float32]
    edges: NDArray[numpy.int32]
    corner_vertices: NDArray[numpy.int32]
    corner_edges: NDArray[numpy.int32]
    face_offsets: NDArray[numpy.int32]
    face_materials: NDArray[numpy.int32]
    materials: tuple[IdReference[bpy.types.Material] | None, ...]
    attributes: Mapping[str, AttributeColumn]


class CurvesGeometry(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Control points of curves in object space. Curve `n` holds the points from `curve_offsets[n]` up to `curve_offsets[n + 1]`."""

    positions: NDArray[numpy.float32]
    curve_offsets: NDArray[numpy.int32]
    materials: tuple[IdReference[bpy.types.Material] | None, ...]
    attributes: Mapping[str, AttributeColumn]


class GeometryInstances(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Instances a geometry places, one row each. `references[reference_indices[n]]` is what instance `n` places."""

    transforms: NDArray[numpy.float32]
    reference_indices: NDArray[numpy.int32]
    references: tuple["Geometry | IdReference[bpy.types.Object] | IdReference[bpy.types.Collection] | None", ...]
    attributes: Mapping[str, AttributeColumn]


class Geometry(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Mesh, curves, points and instances an object or an instance evaluates to, with the world transform of an object."""

    name: str
    mesh: MeshGeometry | None = None
    curves: CurvesGeometry | None = None
    points: PointGeometry | None = None
    instances: GeometryInstances | None = None
    matrix_world: NDArray[numpy.float32] | None = None

    @classmethod
    def of(
        cls,
        source: bpy.types.Object,
        depsgraph: bpy.types.Depsgraph,
        /,
        *,
        attributes: Iterable[str] | None = (),
        components: Container[type[MeshGeometry | CurvesGeometry | PointGeometry | GeometryInstances]] = (MeshGeometry, CurvesGeometry, PointGeometry, GeometryInstances),
        base_mesh: bool = False,
    ) -> Outcome[Self]:
        """Copies the chosen components of an object with the named attributes each has, all of them for `None`, its mesh before the last subdivision for `base_mesh`."""
        names = None if attributes is None else tuple(attributes)

        def referenced(value: bpy.types.GeometrySet | bpy.types.Object | bpy.types.Collection | None, /) -> "Geometry | IdReference[bpy.types.Object] | IdReference[bpy.types.Collection] | None":
            match value:
                case bpy.types.GeometrySet() as held:
                    return copied(held)
                case bpy.types.Object() as placed:
                    return IdReference.of(placed)
                case bpy.types.Collection() as placed:
                    return IdReference.of(placed)
                case None:
                    return None

        def copied(held: bpy.types.GeometrySet, matrix: NDArray[numpy.float32] | None = None, /) -> Self:
            mesh = (held.mesh_base if base_mesh else held.mesh) if MeshGeometry in components else None
            curves = held.curves if CurvesGeometry in components else None
            points = held.pointcloud if PointGeometry in components else None
            instances = held.instances_pointcloud() if GeometryInstances in components else None
            return cls(
                name=held.name,
                matrix_world=matrix,
                mesh=_mesh(mesh, names) if mesh is not None else None,
                curves=_curves(curves, names) if curves is not None else None,
                points=PointGeometry(positions=member_values(points, "points", "co", numpy.float32), attributes=AttributeColumn.of(points, names)) if points is not None else None,
                instances=GeometryInstances(
                    transforms=attribute_values(instances.attributes["instance_transform"]).astype(numpy.float32, copy=False),
                    reference_indices=attribute_values(instances.attributes[".reference_index"]).astype(numpy.int32, copy=False),
                    references=tuple(map(referenced, held.instance_references())),
                    attributes=AttributeColumn.of(instances, names),
                )
                if instances is not None
                else None,
            )

        def evaluated() -> Self:
            item = (source.original or source).evaluated_get(depsgraph)
            return copied(item.evaluated_geometry(), numpy.array(item.matrix_world, dtype=numpy.float32))

        return bpy_call(source, evaluated)

    def realized(self, transforms: NDArray[numpy.float32] | None = None, /) -> "Iterator[tuple[Geometry | IdReference[bpy.types.Object] | IdReference[bpy.types.Collection], NDArray[numpy.float32]]]":
        """Yields this geometry and everything it instances at any depth, once each, with a `(copies, 4, 4)` array of the transforms into the world or the space given."""
        world = numpy.identity(4, dtype=numpy.float32) if self.matrix_world is None else self.matrix_world
        at = world[None] if transforms is None else transforms
        yield self, at
        if (held := self.instances) is None:
            return
        for index, reference in enumerate(held.references):
            local = held.transforms[held.reference_indices == index]
            placed = (at[:, None] @ local[None]).reshape(-1, 4, 4)
            match reference:
                case Geometry():
                    yield from reference.realized(placed)
                case IdReference():
                    yield reference, placed
                case None:
                    pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def _mesh(mesh: bpy.types.Mesh, names: tuple[str, ...] | None, /) -> MeshGeometry:
    return MeshGeometry(
        positions=member_values(mesh, "vertices", "co", numpy.float32),
        edges=member_values(mesh, "edges", "vertices", numpy.int32),
        corner_vertices=member_values(mesh, "loops", "vertex_index", numpy.int32),
        corner_edges=member_values(mesh, "loops", "edge_index", numpy.int32),
        face_offsets=numpy.append(member_values(mesh, "polygons", "loop_start", numpy.int32), numpy.int32(len(mesh.loops))),
        face_materials=member_values(mesh, "polygons", "material_index", numpy.int32),
        materials=_materials(mesh.materials),
        attributes=AttributeColumn.of(mesh, names),
    )


def _curves(curves: bpy.types.Curves, names: tuple[str, ...] | None, /) -> CurvesGeometry:
    return CurvesGeometry(
        positions=member_values(curves, "position_data", "vector", numpy.float32),
        curve_offsets=member_values(curves, "curve_offset_data", "value", numpy.int32),
        materials=_materials(curves.materials),
        attributes=AttributeColumn.of(curves, names),
    )


def _materials(slots: bpy.types.IDMaterials, /) -> tuple[IdReference[bpy.types.Material] | None, ...]:
    return tuple(IdReference.of(material) if material is not None else None for material in slots)


def attribute_values(attribute: bpy.types.Attribute, /) -> NDArray[numpy.float32 | numpy.int32 | numpy.bool_]:
    """Copies a numeric attribute in RNA's scalar format, with matrix rows in NumPy axis order."""
    data = attribute.bl_rna.properties["data"]
    item = data.fixed_type if isinstance(data, bpy.types.CollectionProperty) else None
    member = next((prop for prop in (() if item is None else item.properties) if type(prop) in DTYPES), None)
    if member is None:
        raise TypeError(attribute.data_type)
    return member_values(attribute, data.identifier, member.identifier, DTYPES[type(member)])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AttributeColumn", "CurvesGeometry", "Geometry", "GeometryInstances", "MeshGeometry", "PointGeometry", "attribute_values"]
