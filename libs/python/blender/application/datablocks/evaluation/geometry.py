"""Evaluated geometry: copies in arrays that outlive the dependency graph, an evaluated mesh to query while a scope holds it, and bounds in the world."""

from collections.abc import Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager
from functools import partial
from types import MappingProxyType
from typing import overload, Self, TYPE_CHECKING

import bpy
from expression import NOTHING, Option, option, Some
from expression.extra.result import catch
from mathutils import Vector
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import DTYPES
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.structs import ArrayRecord

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type AttributeOwner = bpy.types.Mesh | bpy.types.PointCloud | bpy.types.Curves | bpy.types.GreasePencil | bpy.types.GreasePencilDrawing


class AttributeColumn(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Values of one attribute, one row for each element of its domain in Blender's order, a matrix with its rows first."""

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
                values=tuple(value.value for value in attribute.data) if isinstance(attribute, bpy.types.StringAttribute) else member_values(attribute, "data"),
            )
            for attribute in (held if names is None else map(held.get, names))
            if attribute is not None
        })


class GeometryComponent(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """One component of a geometry in object space, each array under the name Blender has for the attribute.

    Points are in `position`. A mesh has its topology in `.edge_verts`, `.corner_vert` and `.corner_edge`, and face or curve `n` holds the corners or points from `offsets[n]` up to `offsets[n + 1]`.
    Instances have their transforms in `instance_transform`, and in `.reference_index` the row of `references` each one places.
    """

    attributes: Mapping[str, AttributeColumn]
    offsets: NDArray[numpy.int32] | None = None
    materials: tuple[IdReference[bpy.types.Material] | None, ...] = ()
    references: tuple["Geometry | IdReference[bpy.types.Object] | IdReference[bpy.types.Collection] | None", ...] = ()


class Geometry(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """What an object or an instance evaluates to, by component, with the world transform of an object."""

    name: str
    components: "Mapping[rna_enums.GeometryComponentTypeItems, GeometryComponent]"
    matrix_world: NDArray[numpy.float32] | None = None

    @classmethod
    def of(
        cls,
        source: bpy.types.Object,
        depsgraph: bpy.types.Depsgraph,
        /,
        *,
        attributes: Iterable[str] | None = None,
        components: "Iterable[rna_enums.GeometryComponentTypeItems]" = ("MESH", "CURVE", "POINTCLOUD", "INSTANCES"),
        base_mesh: bool = False,
    ) -> Outcome[Self]:
        """Copies what an object evaluates to, its mesh before the last subdivision for `base_mesh`.

        Naming `position` and what is read beside it keeps a frame of a crowd small.

        Returns:
            Those of the chosen components the object has, with the named attributes each has or all of them. Python reads no arrays of a volume, and layers of Grease Pencil have drawings of their own.
        """
        names, kinds = None if attributes is None else tuple(attributes), tuple(components)

        def component(held: bpy.types.GeometrySet, kind: str, /) -> GeometryComponent | None:
            match kind:
                case "MESH" if (mesh := held.mesh_base if base_mesh else held.mesh) is not None:
                    offsets = numpy.append(member_values(mesh, "polygons", "loop_start", numpy.int32), numpy.int32(len(mesh.loops)))
                    return GeometryComponent(attributes=AttributeColumn.of(mesh, names), offsets=offsets, materials=_materials(mesh.materials))
                case "CURVE" if (curves := held.curves) is not None:
                    offsets = member_values(curves, "curve_offset_data", "value", numpy.int32)
                    return GeometryComponent(attributes=AttributeColumn.of(curves, names), offsets=offsets, materials=_materials(curves.materials))
                case "POINTCLOUD" if (cloud := held.pointcloud) is not None:
                    return GeometryComponent(attributes=AttributeColumn.of(cloud, names), materials=_materials(cloud.materials))
                case "INSTANCES" if references := held.instance_references():
                    chosen = None if names is None else (*names, "instance_transform", ".reference_index")
                    return GeometryComponent(attributes=AttributeColumn.of(held.instances_pointcloud(), chosen), references=tuple(map(referenced, references)))
                case _:
                    return None

        def referenced(value: bpy.types.GeometrySet | bpy.types.Object | bpy.types.Collection | None, /) -> "Geometry | IdReference[bpy.types.Object] | IdReference[bpy.types.Collection] | None":
            match value:
                case bpy.types.GeometrySet() as held:
                    return copied(held)
                case bpy.types.Object() as item:
                    return IdReference.of(item)
                case bpy.types.Collection() as collection:
                    return IdReference.of(collection)
                case None:
                    return None

        def copied(held: bpy.types.GeometrySet, matrix: NDArray[numpy.float32] | None = None, /) -> Self:
            return cls(name=held.name, components=MappingProxyType({kind: found for kind in kinds if (found := component(held, kind)) is not None}), matrix_world=matrix)

        def evaluated() -> Self:
            item = (source.original or source).evaluated_get(depsgraph)
            return copied(item.evaluated_geometry(), numpy.array(item.matrix_world, dtype=numpy.float32))

        return bpy_call(source, evaluated)

    def realized(self, transforms: NDArray[numpy.float32] | None = None, /) -> "Iterator[tuple[Geometry | IdReference[bpy.types.Object] | IdReference[bpy.types.Collection], NDArray[numpy.float32]]]":
        """Yields this geometry and everything it instances at any depth, once each, with a `(copies, 4, 4)` array of the transforms into the world or the space given."""
        world = numpy.identity(4, dtype=numpy.float32) if self.matrix_world is None else self.matrix_world
        at = world[None] if transforms is None else transforms
        yield self, at
        if (held := self.components.get("INSTANCES")) is None:
            return
        local, rows = (numpy.asarray(held.attributes[name].values) for name in ("instance_transform", ".reference_index"))
        for index, reference in enumerate(held.references):
            placed = (at[:, None] @ local[rows == index][None]).reshape(-1, 4, 4)
            match reference:
                case Geometry():
                    yield from reference.realized(placed)
                case IdReference():
                    yield reference, placed
                case None:
                    pass


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COPIES]


@overload
def member_values(owner: BpyStruct, collection: str, member: str | None = None, /) -> NDArray[numpy.float32 | numpy.int32 | numpy.bool_]: ...
@overload
def member_values[T: numpy.generic[object]](owner: BpyStruct, collection: str, member: str, dtype: type[T], /) -> NDArray[T]: ...
def member_values(owner: BpyStruct, collection: str, member: str | None = None, dtype: type[numpy.generic[object]] | None = None, /) -> NDArray[numpy.generic[object]]:
    """Copies one numeric member of every item in a struct's collection at once.

    `mesh, "vertices", "co", numpy.float32` reads vertices, and `attribute, "data"` the values of an attribute in the type Blender keeps them in.

    Returns:
        A row for each item, `(vertices, 3)` for coordinates, a matrix with its rows first, and an enum as the number of its item.

    Raises:
        TypeError: The items have no such member that is a number.
    """
    held = rna_definition(owner).properties[collection]
    item = held.fixed_type if isinstance(held, bpy.types.CollectionProperty) else None
    prop = held if item is None else next((found for found in item.properties if type(found) in DTYPES), None) if member is None else item.properties[member]
    if prop is None or type(prop) not in DTYPES:
        raise TypeError(owner, collection, member)
    items, shape = getattr(owner, collection), Descriptor.dimensions(prop)
    values = numpy.empty((len(items), *shape), dtype=DTYPES[type(prop)])
    flat = values.reshape(-1)
    items.foreach_get(prop.identifier, flat.view(numpy.uint32) if isinstance(prop, bpy.types.IntProperty) and prop.subtype == "UNSIGNED" else flat)
    return (values.swapaxes(-1, -2) if len(shape) == 2 else values).astype(dtype or values.dtype, copy=False)


def _materials(slots: bpy.types.IDMaterials, /) -> tuple[IdReference[bpy.types.Material] | None, ...]:
    return tuple(IdReference.of(material) if material is not None else None for material in slots)


# --- [QUERIES]


@contextmanager
def evaluated_mesh(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, *, preserve_all_data_layers: bool = False) -> Generator[Outcome[bpy.types.Mesh]]:
    """Yields evaluated mesh, cleared at scope exit."""
    copy = source.evaluated_get(depsgraph)
    try:
        yield (
            catch(copy.to_mesh, exception=RuntimeError)(preserve_all_data_layers=preserve_all_data_layers, depsgraph=depsgraph)
            .map_error(partial(Fault.of, BlenderReason.REFUSED, source))
            .bind(lambda mesh: option.of_optional(mesh).to_result_with(partial(Fault.of, Reason.ABSENT, source, member="to_mesh")))
        )
    finally:
        copy.to_mesh_clear()


def surface_hit(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, origin: Vector, distance: float, direction: Vector | None = None) -> Outcome[Option[tuple[Vector, Vector, int]]]:
    """Finds the first evaluated surface along a direction, or the nearest one without it.

    Returns:
        Location, normal and face in object space, or Nothing within the distance.
    """

    def surface(found: tuple[bool, Vector, Vector, int], /) -> Option[tuple[Vector, Vector, int]]:
        struck, location, normal, face = found
        return Some((location, normal, face)) if struck else NOTHING

    query = partial(source.ray_cast, origin, direction) if direction is not None else partial(source.closest_point_on_mesh, origin)
    return catch(query, exception=RuntimeError)(distance=distance, depsgraph=depsgraph).map(surface).map_error(partial(Fault.of, BlenderReason.REFUSED, source))


# --- [BOUNDS]


def bound_corners(items: Iterable[bpy.types.Object], depsgraph: bpy.types.Depsgraph, /, *, include_instances: bool = True) -> NDArray[numpy.float64]:
    """Copies the eight corners of each object's evaluated bounds in world space, and by default of every instance the object makes.

    Returns:
        A row of three for each corner, none for an object without geometry.
    """
    sources = frozenset(item.original or item for item in items)
    boxes: dict[tuple[int, int], tuple[tuple[float, float, float], ...]] = {}

    def box(item: bpy.types.Object, /) -> tuple[tuple[float, float, float], ...]:
        corners = tuple(tuple(corner) for corner in item.bound_box)
        return corners if (any(map(any, corners)) and any(value != -1.0 for corner in corners for value in corner)) or _has_points(item) else ()

    def shared(item: bpy.types.Object, /) -> tuple[tuple[float, float, float], ...]:
        data = item.data
        key = (item.original or item).as_pointer(), 0 if data is None else data.as_pointer()
        return boxes[key] if key in boxes else boxes.setdefault(key, box(item))

    alone = tuple((box(item), item.matrix_world) for source in sources for item in (source.evaluated_get(depsgraph),))
    made = (
        tuple(
            shared(item) if item is not None and instance.is_instance and instance.show_self and parent is not None and (parent.original or parent) in sources else ()
            for instance in depsgraph.object_instances
            for item, parent in ((instance.object, instance.parent),)
        )
        if sources and include_instances
        else ()
    )
    drawn = numpy.fromiter(map(bool, made), dtype=numpy.bool_, count=len(made))
    corners = numpy.asarray([held for held in (*(held for held, _ in alone), *made) if held], dtype=numpy.float64).reshape(-1, 8, 3)
    placed = numpy.asarray([matrix for held, matrix in alone if held], dtype=numpy.float64).reshape(-1, 4, 4)
    matrices = numpy.concatenate((placed, member_values(depsgraph, "object_instances", "matrix_world", numpy.float64)[drawn])) if drawn.any() else placed
    return (corners @ matrices[:, :3, :3].transpose(0, 2, 1) + matrices[:, None, :3, 3]).reshape(-1, 3)


def _has_points(item: bpy.types.Object, /) -> bool:
    match item.data:
        case bpy.types.Mesh(vertices=points) | bpy.types.PointCloud(points=points) | bpy.types.Curves(points=points) | bpy.types.Lattice(points=points) | bpy.types.Armature(bones=points):
            return bool(len(points))
        case bpy.types.Curve(splines=splines):
            return any(len(spline.points) or len(spline.bezier_points) for spline in splines)
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AttributeColumn", "Geometry", "GeometryComponent", "bound_corners", "evaluated_mesh", "member_values", "surface_hit"]
