"""An object read once as it renders, and the texels of its UDIM tiles: where each lies, what it belongs to, and what is painted on it."""

from collections.abc import Callable, Generator, Iterable, Iterator, Mapping
from contextlib import ExitStack
from enum import StrEnum
from functools import cache, cached_property, partial
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, identity, Ok
from mathutils import Color, Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.geometry import attribute_values
from rasm.datablocks.evaluation.meshes import evaluated_mesh
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.progress import run_steps
from rasm.records.transactions import unwrap
from rasm.textures.geometry import MeshAtlas, MeshBody, MeshPlacement, MeshScene, MeshShape, Space
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import Window
from rasm.textures.materials.programs import Atlas

# --- [VALUES] ---------------------------------------------------------------------------

_BAND: Final = 2**22
_SURFACES: Final = frozenset(("CURVE", "FONT", "MESH", "META", "SURFACE"))

# --- [TYPES] ----------------------------------------------------------------------------


class SurfaceSpace(StrEnum):
    """Axes in which the material is patterned over a mesh."""

    OBJECT = "Object"
    WORLD = "World"


class SurfaceDomain(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Top-first planes of one UDIM tile of an object, which nothing writes to once they are read.

    - `uv_map`: Layer on the evaluated geometry
    - `corner`: UV under the lower left corner
    - `pitch`: Meters a texel spans on the median of the covered area
    - `positions`: Points in the chosen frame in meters, coverage in the fourth lane
    - `charts`: Chart numbers from 1, 0 outside the charts
    - `slots`: Material slot of each texel counted from 1, 0 outside the charts
    - `mesh`: Principal curvatures in 1/m and scene openness where a reach was supplied
    - `attributes`: What is painted on the mesh by name, colors in linear Rec.709 with their alpha, 0 outside the charts
    """

    receiver: bpy.types.Object
    uv_map: str
    corner: tuple[int, int]
    pitch: float
    positions: Plane
    charts: NDArray[numpy.uint32]
    slots: NDArray[numpy.uint32]
    mesh: Plane | None = None
    attributes: Mapping[str, Plane] = MappingProxyType({})

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.charts.shape
        return rows, columns

    @cached_property
    def atlas(self) -> Callable[[frozenset[int], float | None], Atlas]:
        """Gives the texels of some material slots at a stated or measured pitch, one object for each choice, as a device keeps its planes for as long as that object lives."""
        positions, charts, slots, measured = self.positions, self.charts, self.slots, self.pitch
        laid = partial(Atlas, uv_map=self.uv_map, given={} if self.mesh is None else {"mesh": self.mesh})

        @cache
        def worn(chosen: frozenset[int], pitch: float | None, /) -> Atlas:
            held = numpy.isin(slots, [slot + 1 for slot in chosen])
            spacing = measured if pitch is None else pitch
            if numpy.array_equal(held, charts > 0):
                return laid(positions, charts, spacing)
            covered = positions.copy()
            covered[..., 3] *= held
            return laid(covered, charts * held, spacing)

        return worn


class _Unwrapped(MeshBody, frozen=True, kw_only=True, eq=False):
    """A mesh with the normal and UV coordinates of every corner and the material slot of every triangle."""

    normals: NDArray[numpy.float32]
    coordinates: NDArray[numpy.float32]
    slots: NDArray[numpy.uint32]
    frame: NDArray[numpy.float64]

    @classmethod
    def of(cls, mesh: bpy.types.Mesh, uv_map: bpy.types.MeshUVLoopLayer, rows: Mapping[str, NDArray[numpy.int32]], stretch: NDArray[numpy.float64], slots: int, /) -> Self:
        """Reads a mesh, a face past the last slot wearing that one as it does in a render."""
        normals, coordinates = (numpy.empty((len(mesh.loops), lanes), numpy.float32) for lanes in (3, 2))
        mesh.corner_normals.foreach_get("vector", normals.ravel())
        uv_map.uv.foreach_get("vector", coordinates.ravel())
        worn = numpy.clip(rows["slot"], 0, max(slots - 1, 0)).astype(numpy.uint32)
        body = _body(mesh, rows, stretch)
        return cls(positions=body.positions, triangles=body.triangles, normals=normals[rows["CORNER"]], coordinates=coordinates[rows["CORNER"]], slots=worn, frame=stretch)

    @property
    def tiles(self) -> Mapping[int, frozenset[int]]:
        """UDIM tiles by number with the material slots of the faces whose middle lies on them."""
        across, up = numpy.floor(self.coordinates.mean(axis=1)).astype(numpy.int64).T
        standing = (across >= 0) & (across < 10) & (up >= 0)
        pairs = numpy.unique(numpy.column_stack((1001 + across + 10 * up, self.slots))[standing], axis=0)
        return {int(tile): frozenset(pairs[pairs[:, 0] == tile, 1].tolist()) for tile in numpy.unique(pairs[:, 0])}


class UnwrappedObject(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An object read once as it renders, to be measured on any of its UDIM tiles at any size.

    - `uv_map`: UV layer the tiles lie on
    - `materials`: Material of each slot as it renders, slots a modifier adds included
    - `tiles`: Numbers of the UDIM tiles that hold faces, with the material slots of those faces
    - `frame`: Matrix from the world in scene units into the meters positions are in
    """

    receiver: bpy.types.Object
    uv_map: str
    materials: tuple[bpy.types.Material | None, ...]
    tiles: Mapping[int, frozenset[int]]
    frame: NDArray[numpy.float64]
    _space: Space
    _origin: NDArray[numpy.float32]
    _placed: NDArray[numpy.float64]
    _mesh: _Unwrapped
    _painted: Mapping[str, NDArray[numpy.float32]]
    _shape: MeshShape
    _scene: MeshScene
    _sheltered: tuple[float, int, ContentHash] | None

    @classmethod
    def read(
        cls,
        context: bpy.types.Context,
        receiver: bpy.types.Object,
        /,
        *,
        uv_map: str = "",
        space: SurfaceSpace = SurfaceSpace.OBJECT,
        attributes: Iterable[str] = (),
        reach: float | None = None,
        samples: int = 64,
        excluded: Iterable[bpy.types.Object] = (),
    ) -> Outcome[Self]:
        """Reads the mesh of an object with its modifiers as they render, its slots, its UV map and what is painted on it.

        Vertex groups count as painted, and a name the mesh lacks is left out. With a `reach` in meters
        the object is measured among everything else a render shows, apart from what is `excluded`.

        Returns:
            The object, or the fault of its mesh, its UV map or an attribute that holds no numbers.
        """
        if (scene := context.scene) is None or (layer := context.view_layer) is None:
            return Error(Fault.of(Reason.ABSENT, context, member="scene"))
        unit, names, left = length_scale(scene.unit_settings), tuple(dict.fromkeys(attributes)), frozenset(excluded)

        def measured() -> Outcome[Self]:
            with ExitStack() as scope:
                evaluate_as_rendered(scope, scene, receiver)
                graph = context.evaluated_depsgraph_get()
                evaluated = receiver.evaluated_get(graph)
                matrix = evaluated.matrix_world.copy()
                around = () if reach is None else _neighbors(graph, frozenset(_rendered(layer.layer_collection)), receiver, left, matrix.translation, unit)
                mesh = scope.enter_context(evaluated_mesh(receiver, graph, preserve_all_data_layers=True))
                return mesh.bind(lambda held: described(held, _slot_materials(evaluated, held), matrix, around))

        def described(mesh: bpy.types.Mesh, materials: tuple[bpy.types.Material | None, ...], matrix: Matrix, around: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], /) -> Outcome[Self]:
            held = mesh.uv_layers.get(uv_map) if uv_map else mesh.uv_layers.active
            if not isinstance(held, bpy.types.MeshUVLoopLayer):
                return Error(Fault.of(Reason.ABSENT, receiver, member=uv_map or "active UV map"))
            rows = _corner_rows(mesh)
            stretch, placed = _split(matrix, matrix.translation, unit)
            body = _Unwrapped.of(mesh, held, rows, stretch, len(materials))
            tiles = body.tiles
            if not tiles:
                return Error(Fault.of(Reason.ABSENT, receiver, member=f"faces on the UDIM tiles of {held.name}"))
            whole = space is SurfaceSpace.WORLD
            frame = numpy.diag((unit, unit, unit, 1.0)) if whole else _metered(placed, matrix.translation, unit)
            painted = accumulated(_painted(receiver, mesh, rows, name).map(lambda values, name=name: (name, values)) for name in names)
            made = partial(
                cls,
                receiver=receiver,
                uv_map=held.name,
                materials=materials,
                tiles=tiles,
                frame=frame,
                _space=Space.SCENE if whole else Space.BODY,
                _origin=numpy.asarray((*matrix.translation, 0.0) if whole else (0.0,) * 4, numpy.float32) * unit,
                _placed=_split(matrix, Vector(), unit)[1],
                _mesh=body,
            )
            return combined(painted, _scene(((body, placed), *around))).map(
                lambda values, scene: made(
                    _painted={name: lanes for name, lanes in values if lanes is not None},
                    _shape=scene[0],
                    _scene=scene[1],
                    _sheltered=None if reach is None else (reach, samples, _surroundings(((body, placed), *around))),
                )
            )

        return bpy_call(receiver, measured).bind(identity)

    # --- [TEXELS]

    def domain(self, tile: int, shape: tuple[int, int], /) -> Outcome[SurfaceDomain]:
        """Finds the texels of one tile without stopping between its bands."""
        return run_steps(self.measuring(tile, shape))

    def measuring(self, tile: int, shape: tuple[int, int], /) -> Generator[float, None, Outcome[SurfaceDomain]]:
        """Finds where every texel of one UDIM tile lies, its chart, its slot, what is painted there and, where a reach was given, how far it is sheltered.

        Returns:
            Planes of `shape` rows and columns, or a fault for a tile without faces.

        Yields:
            Share done.
        """
        rows, columns = shape
        corner = _corner(tile)
        charts, slots = numpy.zeros((2, rows, columns), numpy.uint32)
        positions, mesh = numpy.zeros((rows, columns, 4), numpy.float32), None if self._sheltered is None else numpy.zeros((rows, columns, 4), numpy.float32)
        painted = {name: numpy.zeros((rows, columns, values.shape[-1]), numpy.float32) for name, values in self._painted.items()}
        laid = self._shape.atlas(shape, corner=corner)
        for window in Window.cut(shape, (max(1, _BAND // columns), columns)):
            band = slice(window.top, window.top + window.height)
            match laid.bind(partial(self._found, window, max(1.0, min(shape) / 1024.0))):
                case Error(faults):
                    return Error(faults)
                case Ok((numbers, triangles, shares, points, form)):
                    covered = numbers > 0
                    charts[band], slots[band][covered], positions[band][covered] = numbers, self._mesh.slots[triangles] + 1, points + self._origin
                    for name, values in self._painted.items():
                        painted[name][band][covered] = (values[triangles] * shares).sum(axis=1)
                    if mesh is not None:
                        mesh[band][covered] = form
            yield (window.top + window.height) / rows

        def described(atlas: MeshAtlas, /) -> Outcome[SurfaceDomain]:
            if not charts.any():
                return Error(Fault.of(Reason.ABSENT, self.receiver, member=f"faces on UDIM tile {tile}"))
            for plane in (charts, slots, positions, *painted.values(), *(() if mesh is None else (mesh,))):
                plane.setflags(write=False)
            return Ok(
                SurfaceDomain(
                    receiver=self.receiver, uv_map=self.uv_map, corner=corner, pitch=atlas.pitch, positions=positions, charts=charts, slots=slots, mesh=mesh, attributes=MappingProxyType(painted)
                )
            )

        return laid.bind(described)

    def _found(self, window: Window, finest: float, atlas: MeshAtlas, /) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32], Plane, Plane, Plane | None]]:
        """Measures the covered texels of one window.

        Returns:
            Charts of the window, then for each covered texel its triangle, the shares of the three corners, its place, and its curvatures and openness.
        """

        def measured(sites: NDArray[numpy.void], charts: NDArray[numpy.uint32], /) -> Outcome[tuple[NDArray[numpy.uint32], NDArray[numpy.uint32], Plane, Plane, Plane | None]]:
            inner = sites[charts > 0]
            weights = inner["weights"]
            shares = numpy.column_stack((1.0 - weights.sum(axis=1), weights))[..., None]
            if not len(inner):
                return Ok((charts, inner["triangle"], shares, numpy.empty((0, 4), numpy.float32), numpy.empty((0, 4), numpy.float32)))
            return combined(self._scene.positions(inner, space=self._space), Ok(None) if self._sheltered is None else formed(inner, *self._sheltered[:2])).map(
                lambda points, form: (charts, inner["triangle"], shares, points, form)
            )

        def formed(sites: NDArray[numpy.void], reach: float, samples: int, /) -> Outcome[Plane]:
            measures = combined(self._scene.curvature(sites, (finest * atlas.pitch,)), self._scene.openness(sites, reach=reach, samples=samples))
            return measures.map(lambda curved, sky: numpy.column_stack((curved[0][0], sky[0][:, 3], numpy.ones(len(sites), numpy.float32))))

        return atlas.sites((window.left, window.top, window.width, window.height)).bind(lambda found: measured(*found))

    # --- [IDENTITY]

    def blank(self, tile: int, /) -> SurfaceDomain:
        """One texel for each slot on a tile, with what is painted at 0, for what is decided before any texel is measured."""
        numbers = numpy.array([sorted(slot + 1 for slot in self.tiles[tile])], numpy.uint32)
        lanes = {name: numpy.zeros((*numbers.shape, values.shape[-1]), numpy.float32) for name, values in self._painted.items()}
        points = numpy.ones((*numbers.shape, 4), numpy.float32)
        return SurfaceDomain(receiver=self.receiver, uv_map=self.uv_map, corner=_corner(tile), pitch=1.0, positions=points, charts=numpy.ones_like(numbers), slots=numbers, attributes=lanes)

    def identity(self, tile: int, /) -> ContentHash:
        """Tells what a bake of one tile reads of the object from what it read before: the faces there with their place, slot and paint, and what shelters them."""
        mesh = self._mesh
        local = mesh.coordinates - numpy.asarray(_corner(tile), numpy.float32)
        there = (local.min(axis=1) < 1.0).all(axis=1) & (local.max(axis=1) > 0.0).all(axis=1)
        faces = (mesh.positions[mesh.triangles[there]], mesh.normals[there], mesh.coordinates[there], mesh.slots[there], mesh.frame)
        names = tuple(sorted(self._painted))
        placed = () if self._space is Space.BODY else (self._placed,)
        return content_hash(UnwrappedObject, self.uv_map, tile, names, self._sheltered, arrays=(*faces, *placed, *(self._painted[name][there] for name in names)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def evaluate_as_rendered(scope: ExitStack, scene: bpy.types.Scene, receiver: bpy.types.Object, /) -> None:
    """Evaluates the modifiers of an object at the settings a render takes until the scope closes, apart from subdivision the render engine dices itself."""
    unwrap(write(scene.render, {"simplify_subdivision": scene.render.simplify_subdivision_render}, scope=scope))
    for modifier in receiver.modifiers:
        unwrap(write(modifier, {"show_viewport": modifier.show_render}, scope=scope))
        if isinstance(modifier, bpy.types.MultiresModifier) or (isinstance(modifier, bpy.types.SubsurfModifier) and not modifier.use_adaptive_subdivision):
            unwrap(write(modifier, {"levels": modifier.render_levels}, scope=scope))


# --- [MESHES]


def _corner_rows(mesh: bpy.types.Mesh, /) -> Mapping[str, NDArray[numpy.int32]]:
    """Row of the element behind each corner of each triangle, by the domain of that element, and the material slot of each triangle."""
    mesh.calc_loop_triangles()
    count = len(mesh.loop_triangles)
    points, corners = numpy.empty((2, count, 3), numpy.int32)
    faces, slots = numpy.empty((2, count), numpy.int32)
    for member, rows in (("vertices", points), ("loops", corners), ("polygon_index", faces), ("material_index", slots)):
        mesh.loop_triangles.foreach_get(member, rows.ravel())
    return {"POINT": points, "CORNER": corners, "FACE": faces[:, None].repeat(3, axis=1), "slot": slots}


def _body(mesh: bpy.types.Mesh, rows: Mapping[str, NDArray[numpy.int32]], stretch: NDArray[numpy.float64], /) -> MeshBody:
    points = numpy.empty((len(mesh.vertices), 3), numpy.float32)
    mesh.vertices.foreach_get("co", points.ravel())
    return MeshBody(positions=points, triangles=rows["POINT"].astype(numpy.uint32), frame=stretch)


def _slot_materials(evaluated: bpy.types.Object, mesh: bpy.types.Mesh, /) -> tuple[bpy.types.Material | None, ...]:
    """Material of each slot, the object's own choice before that of its mesh, with slots a modifier adds after them."""
    chosen = {index: slot.material for index, slot in enumerate(evaluated.material_slots) if slot.link == "OBJECT"}
    worn = (chosen.get(index, mesh.materials[index] if index < len(mesh.materials) else None) for index in range(max(len(evaluated.material_slots), len(mesh.materials))))
    return tuple(held if isinstance(held := None if material is None else material.original, bpy.types.Material) else None for material in worn)


def _painted(receiver: bpy.types.Object, mesh: bpy.types.Mesh, rows: Mapping[str, NDArray[numpy.int32]], name: str, /) -> Outcome[NDArray[numpy.float32] | None]:
    """Reads an attribute or vertex group at each corner of each triangle, colors in linear Rec.709, none for a name the mesh lacks."""
    attribute, group = mesh.attributes.get(name), receiver.vertex_groups.find(name)
    if attribute is None:
        if group < 0:
            return Ok(None)
        weights = numpy.fromiter((next((held.weight for held in vertex.groups if held.group == group), 0.0) for vertex in mesh.vertices), numpy.float32, len(mesh.vertices))
        return Ok(weights[rows["POINT"]][..., None])
    refused = Error(Fault.of(Reason.OUTSIDE, receiver, f"{attribute.data_type} on {attribute.domain}", member=f"numbers on points, corners or faces for {name}"))
    if attribute.domain not in rows or isinstance(attribute, bpy.types.StringAttribute):
        return refused
    values = attribute_values(attribute)
    lanes = values.reshape(len(values), -1).astype(numpy.float32)
    if isinstance(attribute, bpy.types.FloatColorAttribute | bpy.types.ByteColorAttribute):
        lanes[:, :3] = lanes[:, :3] @ numpy.array([Color(axis).from_scene_linear_to_rec709_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)
    return Ok(lanes[rows[attribute.domain]]) if lanes.shape[1] <= 4 else refused


def _corner(tile: int, /) -> tuple[int, int]:
    up, across = divmod(tile - 1001, 10)
    return across, up


# --- [PLACEMENT]


def _split(matrix: Matrix, origin: Vector, unit: float, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
    """Splits a world matrix into the stretch of a shape in meters, and its turn and place in meters from an origin nearby, where 32 bits still resolve a texel."""
    turn = numpy.asarray(matrix.to_quaternion().to_matrix(), numpy.float64)
    stretch, placed = numpy.eye(4), numpy.eye(4)
    stretch[:3, :3] = turn.T @ numpy.asarray(matrix.to_3x3(), numpy.float64) * unit
    placed[:3, :3], placed[:3, 3] = turn, (numpy.asarray(matrix.translation, numpy.float64) - numpy.asarray(origin, numpy.float64)) * unit
    return stretch, placed


def _metered(placed: NDArray[numpy.float64], origin: Vector, unit: float, /) -> NDArray[numpy.float64]:
    """Matrix from the world in scene units into the axes of an object in meters."""
    frame = numpy.eye(4)
    frame[:3, :3] = placed[:3, :3].T * unit
    frame[:3, 3] = -frame[:3, :3] @ numpy.asarray(origin, numpy.float64)
    return frame


def _scene(bodies: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], /) -> Outcome[tuple[MeshShape, MeshScene]]:
    """Prepares each mesh once and places it wherever it stands, the first body first."""
    meshes = tuple({id(body): body for body, _ in bodies}.values())

    def placed(shapes: tuple[MeshShape, ...], /) -> Outcome[tuple[MeshShape, MeshScene]]:
        held = dict(zip(map(id, meshes), shapes, strict=True))
        return MeshScene.of([MeshPlacement(held[id(body)], frame, index) for index, (body, frame) in enumerate(bodies)]).map(lambda scene: (shapes[0], scene))

    return MeshShape.of(meshes).bind(placed)


def _surroundings(bodies: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], /) -> ContentHash:
    meshes = {id(body): body for body, _ in bodies}
    order = tuple(tuple(meshes).index(id(body)) for body, _ in bodies)
    arrays = (array for body in meshes.values() for array in (body.positions, body.triangles, body.frame) if array is not None)
    return content_hash(MeshScene, order, arrays=(*arrays, numpy.stack([frame for _, frame in bodies])))


def _rendered(layer: bpy.types.LayerCollection, /) -> Iterator[bpy.types.Object]:
    """Objects a render of a view layer shows, by the collections that hold them."""
    if not layer.exclude and not layer.collection.hide_render:
        yield from (item for item in layer.collection.objects if not item.hide_render)
        for child in layer.children:
            yield from _rendered(child)


def _neighbors(
    graph: bpy.types.Depsgraph, shown: frozenset[bpy.types.Object], receiver: bpy.types.Object, excluded: frozenset[bpy.types.Object], origin: Vector, unit: float, /
) -> tuple[tuple[MeshBody, NDArray[numpy.float64]], ...]:
    """Reads every other surface a render shows, a mesh that stands in several places once."""
    meshes = dict[tuple[int, bytes], MeshBody | None]()

    def placed(instance: bpy.types.DepsgraphObjectInstance, /) -> tuple[MeshBody | None, NDArray[numpy.float64]] | None:
        held = instance.object
        if held is None or held.data is None or held.type not in _SURFACES or not instance.show_self:
            return None
        own, parent = held.original, instance.parent if instance.is_instance else held
        holder = None if parent is None else parent.original
        if own is None or own.hide_render or holder not in shown or (own == receiver and not instance.is_instance) or not excluded.isdisjoint((own, holder)):
            return None
        stretch, frame = _split(instance.matrix_world, origin, unit)
        key = (held.data.as_pointer(), numpy.round(stretch, 6).tobytes())
        if key not in meshes:
            mesh = held.to_mesh()
            meshes[key] = None if mesh is None or not mesh.polygons else _body(mesh, _corner_rows(mesh), stretch)
            held.to_mesh_clear()
        return meshes[key], frame

    return tuple((body, frame) for found in map(placed, graph.object_instances) if found is not None for body, frame in (found,) if body is not None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SurfaceDomain", "SurfaceSpace", "UnwrappedObject", "evaluate_as_rendered"]
