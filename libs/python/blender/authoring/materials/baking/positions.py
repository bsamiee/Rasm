"""The texels of an unwrapped object: where each lies, what it belongs to, and what is painted on it."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import StrEnum
from functools import cached_property
from itertools import batched, chain
from types import MappingProxyType
from typing import Literal

import bpy
from expression import Error, identity
from mathutils import Color
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.sparse import coo_array
from scipy.sparse.csgraph import connected_components

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.rna.writes import write
from rasm.image_data.pixels import read_pixels
from rasm.materials.baking.cycles import bake_maps
from rasm.materials.baking.passes import Bake, ShaderField
from rasm.nodes.expressions.textures import AmbientOcclusion
from rasm.nodes.expressions.values import combine_color, Expr, Input
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.transactions import unwrap
from rasm.textures.geometry import principal_curvatures
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.programs import Atlas

# --- [TYPES] ----------------------------------------------------------------------------


class SurfaceSpace(StrEnum):
    """Axes in which the material is patterned over a mesh."""

    OBJECT = "Object"
    WORLD = "World"


class SurfaceDomain(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Top-first planes of one unit square of a UV map.

    - `uv_map`: Layer on the evaluated geometry
    - `corner`: UV under the lower left corner, whole numbers for one UDIM tile of several
    - `slot`: Material slot the texels are limited to, `None` for all of them
    - `positions`: Points in the chosen frame in meters, coverage in the fourth lane
    - `charts`: Chart numbers from 1, 0 outside the charts
    - `slots`: Material slot of each texel counted from 1, 0 outside the charts
    - `mesh`: Principal curvatures in 1/m and scene openness when a reach was supplied
    - `attributes`: Attributes of the evaluated mesh by name, colors in linear Rec.709 with their alpha, 0 outside the charts
    """

    receiver: bpy.types.Object
    uv_map: str
    positions: Plane
    charts: NDArray[numpy.uint32]
    slots: NDArray[numpy.uint32]
    corner: tuple[int, int] = (0, 0)
    slot: int | None = None
    mesh: Plane | None = None
    attributes: Mapping[str, Plane] = MappingProxyType({})

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.charts.shape
        return rows, columns

    @cached_property
    def pitch(self) -> float:
        """Typical metric spacing across both directions within charts."""
        return Atlas(self.positions, self.charts).texel

    def atlas(self, pitch: float | None = None, slot: int | None = None, /) -> Atlas:
        """Texels a material forms on, those of one slot or all of them, at a stated or measured spacing."""
        spacing = self.pitch if pitch is None else pitch
        if slot is None:
            return Atlas(self.positions, self.charts, spacing)
        held = self.slots == slot + 1
        return Atlas(self.positions * held[..., None], self.charts * held, spacing)


# --- [OPERATIONS] -----------------------------------------------------------------------


def surface_domain(
    context: bpy.types.Context,
    receiver: bpy.types.Object,
    shape: tuple[int, int],
    /,
    *,
    uv_map: str = "",
    space: SurfaceSpace = SurfaceSpace.OBJECT,
    slot: int | None = None,
    corner: tuple[int, int] = (0, 0),
    reach: float | None = None,
    samples: int = 16,
    attributes: Iterable[str] = (),
) -> Outcome[SurfaceDomain]:
    """Finds where every texel of a UV map lies on the object as it renders, what is painted there and, with a `reach` in meters, what the object's own form and the scene around it hide.

    Returns:
        Planes of `shape` rows and columns, or the fault of the mesh, a missing attribute or the bake.
    """
    scene = context.scene
    if scene is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    rows, columns = shape
    unit = length_scale(scene.unit_settings)
    target = Bake(image=(columns, rows), clear=True, margin=0)
    names = tuple(dict.fromkeys(attributes))

    def baked() -> Outcome[SurfaceDomain]:
        with ExitStack() as scope:
            _rendered(scope, receiver)
            graph = context.evaluated_depsgraph_get()
            evaluated = receiver.evaluated_get(graph)
            matrix = evaluated.matrix_world.copy()
            mesh = bpy.data.meshes.new_from_object(evaluated, preserve_all_data_layers=True, depsgraph=graph)
            scope.callback(bpy.data.meshes.remove, mesh)
            mesh.transform(matrix.to_3x3().to_4x4())
            if matrix.is_negative:
                mesh.flip_normals()
            layer = mesh.uv_layers.get(uv_map) if uv_map else mesh.uv_layers.active
            if not isinstance(layer, bpy.types.MeshUVLoopLayer):
                return Error(Fault.of(Reason.ABSENT, receiver, member=uv_map or "active UV map"))
            painted = {name: lanes for name in names if (lanes := _painted(mesh.attributes.get(name)))}
            if len(painted) < len(names):
                return Error(Fault.of(Reason.ABSENT, receiver, member=tuple(name for name in names if name not in painted)))
            chart = layer.name
            charts, slots = _charts(mesh, layer, slot, corner)
            if not charts.any():
                return Error(Fault.of(Reason.ABSENT, receiver, slot, member=f"faces on UV tile {corner}"))
            mesh.materials.clear()
            mesh.materials.append(None)
            surface = bpy.data.objects.new(receiver.name, mesh)
            scope.callback(bpy.data.objects.remove, surface)
            scene.collection.objects.link(surface)
            if space is SurfaceSpace.WORLD or reach is not None:
                surface.location = matrix.translation
            if reach is not None:
                unwrap(write(receiver, {"hide_render": True}, scope=scope))

            def stored(domain: Literal["FACE", "POINT"], values: NDArray[numpy.float32], /) -> Expr:
                attribute = mesh.attributes.new(domain, "FLOAT", domain)
                if not isinstance(attribute, bpy.types.FloatAttribute):
                    raise TypeError(attribute)
                attribute.data.foreach_set("value", numpy.ascontiguousarray(values))
                return _attribute(attribute.name, "Fac")

            lanes: tuple[Input[float], ...] = (stored("FACE", charts), stored("FACE", slots), *chain.from_iterable(painted.values()))
            if reach is not None:
                lanes += (AmbientOcclusion(distance=reach / unit, samples=samples).node(), *(stored("POINT", bend) for bend in _convexity(mesh, unit).T))

            def arranged(images: tuple[Plane, ...], /) -> SurfaceDomain:
                placed, *packed = images
                planes = numpy.concatenate([image[..., :3] for image in packed], axis=-1)[..., : len(lanes)]
                numbers, owners = (numpy.rint(planes[..., lane]).astype(numpy.uint32) for lane in range(2))
                points, covered = placed[..., :3], numbers > 0
                if space is SurfaceSpace.OBJECT:
                    points = (points - numpy.asarray(surface.location, numpy.float32)) @ numpy.asarray(matrix.to_quaternion().to_matrix(), numpy.float32)
                bounds = numpy.cumsum([2, *map(len, painted.values())])
                held = {name: planes[..., first:last] for name, first, last in zip(painted, bounds[:-1], bounds[1:], strict=True)}
                return SurfaceDomain(
                    receiver=receiver,
                    uv_map=chart,
                    corner=corner,
                    slot=slot,
                    positions=numpy.concatenate((points * unit, covered[..., None]), axis=-1, dtype=numpy.float32),
                    charts=numbers,
                    slots=owners,
                    mesh=None if reach is None else numpy.dstack((planes[..., -2:], planes[..., -3], covered)).astype(numpy.float32),
                    attributes={name: _rec709(plane) if isinstance(mesh.attributes[name], _COLORS) else plane.copy() for name, plane in held.items()},
                )

            def read(images: tuple[bpy.types.Image, ...], /) -> Outcome[SurfaceDomain]:
                scope.callback(bpy.data.batch_remove, ids=images)
                return completed(map(read_pixels, images)).map(arranged)

            passes = (msgspec.structs.replace(target, source=ShaderField(value=combine_color(*pack, *(0.0,) * (3 - len(pack))))) for pack in batched(lanes, 3))
            return bake_maps(context, surface, (msgspec.structs.replace(target, source="POSITION"), *passes), uv_map=chart).bind(read)

    return bpy_call(receiver, baked).bind(identity)


def _rendered(scope: ExitStack, receiver: bpy.types.Object, /) -> None:
    """Evaluates the modifiers of an object as a render does, apart from subdivision the render engine dices itself."""
    for modifier in receiver.modifiers:
        unwrap(write(modifier, {"show_viewport": modifier.show_render}, scope=scope))
        if isinstance(modifier, bpy.types.MultiresModifier) or (isinstance(modifier, bpy.types.SubsurfModifier) and not modifier.use_adaptive_subdivision):
            unwrap(write(modifier, {"levels": modifier.render_levels}, scope=scope))


# --- [ATTRIBUTES]

_COLORS = (bpy.types.FloatColorAttribute, bpy.types.ByteColorAttribute)


def _attribute(name: str, output: Literal["Fac", "Vector", "Color"], /) -> Expr:
    kind = {"Fac": bpy.types.NodeSocketFloat, "Vector": bpy.types.NodeSocketVector, "Color": bpy.types.NodeSocketColor}[output]
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket=output, socket_type=kind)


def _painted(attribute: bpy.types.Attribute | None, /) -> tuple[Expr, ...]:
    """Lanes of a numeric attribute, none for one that is absent or holds no numbers a shader reads."""
    match attribute:
        case bpy.types.FloatAttribute() | bpy.types.IntAttribute() | bpy.types.BoolAttribute() | bpy.types.ByteIntAttribute():
            return (_attribute(attribute.name, "Fac"),)
        case bpy.types.Float2Attribute():
            vector = _attribute(attribute.name, "Vector")
            return vector["X"], vector["Y"]
        case bpy.types.FloatVectorAttribute():
            vector = _attribute(attribute.name, "Vector")
            return vector["X"], vector["Y"], vector["Z"]
        case bpy.types.FloatColorAttribute() | bpy.types.ByteColorAttribute():
            color = _attribute(attribute.name, "Color")
            return color["Red"], color["Green"], color["Blue"], color["Alpha"]
        case _:
            return ()


def _rec709(plane: Plane, /) -> Plane:
    linear = numpy.array([Color(axis).from_scene_linear_to_rec709_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)
    return numpy.concatenate((plane[..., :3] @ linear, plane[..., 3:]), axis=-1)


# --- [GEOMETRY]


def _charts(mesh: bpy.types.Mesh, uv_map: bpy.types.MeshUVLoopLayer, slot: int | None, corner: tuple[int, int], /) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Moves the bake copy to one UV tile and the selected slot, and connects faces only across UV-continuous edges.

    Returns:
        Chart and material slot of each face counted from 1, 0 for faces left out.
    """
    count, corners = len(mesh.polygons), len(mesh.loops)
    starts, sizes, owners = numpy.empty((3, count), numpy.int32)
    for name, held in (("loop_start", starts), ("loop_total", sizes), ("material_index", owners)):
        mesh.polygons.foreach_get(name, held)
    vertices, edges = numpy.empty((2, corners), numpy.int32)
    mesh.loops.foreach_get("vertex_index", vertices)
    mesh.loops.foreach_get("edge_index", edges)
    coordinates = numpy.empty((corners, 2), numpy.float32)
    uv_map.uv.foreach_get("vector", coordinates.ravel())
    coordinates -= numpy.array(corner, numpy.float32)
    faces = numpy.repeat(numpy.arange(count), sizes)
    least, most = (reach.reduceat(coordinates, starts, axis=0) if count else coordinates for reach in (numpy.minimum, numpy.maximum))
    kept = (least < 1.0).all(axis=1) & (most > 0.0).all(axis=1) & (slot is None or owners == slot)
    active = kept[faces]
    coordinates[~active] = -1.0
    if corner != (0, 0) or not kept.all():
        uv_map.uv.foreach_set("vector", coordinates.ravel())
    indices = numpy.arange(corners)
    following = indices + 1
    following[starts + sizes - 1] = starts
    forward = vertices <= vertices[following]
    first = numpy.where(forward, indices, following)[active]
    last = numpy.where(forward, following, indices)[active]
    boundaries, links = numpy.unique(numpy.column_stack((edges[active], coordinates[first], coordinates[last])), axis=0, return_inverse=True)
    joined = faces[active]
    graph = coo_array((numpy.ones(len(joined), dtype=numpy.bool_), (joined, links + count)), shape=(count + len(boundaries),) * 2)
    _, labels = connected_components(graph, directed=False)
    charts, slots = (numpy.where(kept, numbers + 1, 0).astype(numpy.float32) for numbers in (labels[:count], owners))
    return charts, slots


def _convexity(mesh: bpy.types.Mesh, unit: float, /) -> NDArray[numpy.float32]:
    """Reads evaluated vertices, normals and edges in the physical frame of the mesh."""
    points, normals = numpy.empty((2, len(mesh.vertices), 3), numpy.float32)
    ends = numpy.empty((len(mesh.edges), 2), numpy.int32)
    for held, member, lanes in ((mesh.vertices, "co", points), (mesh.vertex_normals, "vector", normals), (mesh.edges, "vertices", ends)):
        held.foreach_get(member, lanes.ravel())
    return principal_curvatures(points * unit, normals, ends.view(numpy.uint32))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceDomain", "SurfaceSpace", "surface_domain"]
