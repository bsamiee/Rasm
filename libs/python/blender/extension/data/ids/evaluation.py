"""Evaluated dependency graphs, durable updates, copied instances, and scoped geometry."""

from collections.abc import Callable, Generator, Iterable
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ...errors import HostReason
from ..lifecycle.events import Change
from .references import Handle, IdName

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class SceneSample(msgspec.Struct, frozen=True):
    """Scene position before time remapping."""

    frame: int
    subframe: float = 0.0

    @classmethod
    def of(cls, scene: bpy.types.Scene, /) -> Self:
        """Reads Blender's exact scene position."""
        return cls(scene.frame_current, scene.frame_subframe)

    def apply(self, scene: bpy.types.Scene, /) -> None:
        """Evaluates the scene and camera at this position."""
        scene.frame_set(self.frame, subframe=self.subframe)

    @classmethod
    def preserve(cls, scope: ExitStack, scene: bpy.types.Scene, /) -> None:
        """Restores scene evaluation before restoring its active camera."""
        scope.callback(setattr, scene, "camera", scene.camera)
        scope.callback(cls.of(scene).apply, scene)


class Update(msgspec.Struct, frozen=True, kw_only=True):
    """Original ID changes kept past handler call."""

    handle: Handle[bpy.types.ID]
    changes: Change

    @classmethod
    def of(cls, item: bpy.types.DepsgraphUpdate) -> Option[Self]:
        """Copies native update during handler call, Nothing for an update naming no ID."""
        return option.of_optional(item.id).map(lambda block: cls(handle=Handle.of(block), changes=Change.of(item)))


class Instancing(msgspec.Struct, frozen=True, kw_only=True):
    """Instancer data of a generated instance, with generated and UV coordinates copied as tuples."""

    instancer: bpy.types.Object
    persistent_id: tuple[int, ...]
    random_id: int
    orco: tuple[float, ...]
    uv: tuple[float, ...]
    particle_system: Option[str]


class Instance(msgspec.Struct, frozen=True, kw_only=True):
    """Copied instance values with an original object live in the current database."""

    source: bpy.types.Object
    matrix: tuple[tuple[float, ...], ...]
    show_self: bool
    show_particles: bool
    instancing: Option[Instancing]


class Hit(msgspec.Struct, frozen=True, kw_only=True):
    """Object-space surface hit with location and normal coordinate tuples."""

    location: tuple[float, ...]
    normal: tuple[float, ...]
    face: int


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


# --- [OPERATIONS] -----------------------------------------------------------------------


def instances(depsgraph: bpy.types.Depsgraph) -> tuple[Instance, ...]:
    """Copies instance values within the native iterator's lifetime."""
    return tuple(
        Instance(source=source, matrix=tuple(row[:] for row in item.matrix_world[:]), show_self=item.show_self, show_particles=item.show_particles, instancing=instancing(item))
        for item in depsgraph.object_instances
        if (evaluated := (item.instance_object if item.is_instance else item.object)) is not None and isinstance(source := evaluated.original, bpy.types.Object)
    )


def instancing(item: bpy.types.DepsgraphObjectInstance, /) -> Option[Instancing]:
    if (parent := item.parent) is not None and isinstance(original := parent.original, bpy.types.Object):
        return Some(
            Instancing(
                instancer=original,
                persistent_id=tuple(item.persistent_id),
                random_id=item.random_id,
                orco=item.orco[:],
                uv=tuple(item.uv),
                particle_system=option.of_optional(item.particle_system).map(lambda system: system.name),
            )
        )
    return NOTHING


def evaluated_depsgraph(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Depsgraph]:
    """Returns the layer's ensured, updated dependency graph, refused fault while evaluation runs."""
    with bpy.context.temp_override(scene=view_layer.id_data, view_layer=view_layer):
        return catch(bpy.context.evaluated_depsgraph_get, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, view_layer))


def playback[T](view_layer: bpy.types.ViewLayer, moments: Iterable[SceneSample], read: Callable[[bpy.types.Depsgraph], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Reads detached values from each unique viewport sample and restores the scene position."""
    scene = view_layer.id_data
    if not isinstance(scene, bpy.types.Scene):
        return Error(Fault.of(Reason.ABSENT, view_layer, member=bpy.types.Scene))
    requested = tuple(moments)
    original = SceneSample.of(scene)

    def sampled(moment: SceneSample, /) -> Outcome[T]:
        if moment != SceneSample.of(scene):
            moment.apply(scene)
        return evaluated_depsgraph(view_layer).bind(read)

    with ExitStack() as restore:
        if any(moment != original for moment in requested):
            SceneSample.preserve(restore, scene)
        return accumulated(sampled(moment).map(lambda value: (moment, value)) for moment in dict.fromkeys(requested)).map(lambda values: tuple(map(dict(values).__getitem__, requested)))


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
    """Copies selected components from an already evaluated graph before its next update.

    Establish frame and subframe with Scene.frame_set before obtaining the graph.
    Pass None to skip a component. Requested names absent from a component are omitted.
    Embedded instance prototypes carry their own components, while object and collection
    references retain Blender's ID kind and name. Instance transforms and reference indices
    have dedicated columns. Transforms are local to their set.

    Returns:
        Detached components and object pose, or a refusal from Blender.
    """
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


@contextmanager
def meshed(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, *, preserve_all_data_layers: bool = False) -> Generator[Outcome[bpy.types.Mesh]]:
    """Yields evaluated mesh, cleared at scope exit."""
    copy = source.evaluated_get(depsgraph)
    try:
        yield (
            catch(copy.to_mesh, exception=RuntimeError)(preserve_all_data_layers=preserve_all_data_layers, depsgraph=depsgraph)
            .map_error(partial(Fault.of, HostReason.REFUSED, source))
            .bind(lambda mesh: option.of_optional(mesh).to_result_with(partial(Fault.of, Reason.ABSENT, source, member="to_mesh")))
        )
    finally:
        copy.to_mesh_clear()


def hit(source: bpy.types.Object, depsgraph: bpy.types.Depsgraph, origin: Vector, distance: float, direction: Option[Vector] = NOTHING) -> Outcome[Option[Hit]]:
    """Returns object-space surface hit, Nothing on miss.

    Args:
        source: Object whose evaluated surface the query tests.
        depsgraph: Evaluation the surface reads.
        origin: Object-space query point.
        distance: Farthest hit distance.
        direction: Ray direction casting from origin, Nothing for the nearest surface point.

    Returns:
        Optional hit, refused fault for a refused query.
    """

    def surface(found: tuple[bool, Vector, Vector, int], /) -> Option[Hit]:
        struck, location, normal, face = found
        return Some(Hit(location=location[:], normal=normal[:], face=face)) if struck else NOTHING

    query = partial(source.ray_cast, origin, direction.value) if isinstance(direction, Some) else partial(source.closest_point_on_mesh, origin)
    return catch(query, exception=RuntimeError)(distance=distance, depsgraph=depsgraph).map(surface).map_error(partial(Fault.of, HostReason.REFUSED, source))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AttributeColumn",
    "Geometry",
    "GeometryInstances",
    "Hit",
    "Instance",
    "Instancing",
    "MeshGeometry",
    "PointGeometry",
    "SceneSample",
    "Update",
    "attribute_values",
    "evaluated_depsgraph",
    "geometry",
    "hit",
    "instances",
    "meshed",
    "playback",
]
