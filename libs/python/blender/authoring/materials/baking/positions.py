"""An object read once as it renders, and the texels of its UDIM tiles: where each lies, what it belongs to, and what is painted on it."""

from collections.abc import Callable, Collection, Generator, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, lru_cache, partial
from types import MappingProxyType
from typing import Final, Literal, override, Self

import bpy
from expression import Error, fst, identity, Ok
from mathutils import Color, Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.geometry import evaluated_mesh, member_values
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.transactions import unwrap
from rasm.textures.geometry import EVERY, MeshAtlas, MeshBody, MeshPlacement, MeshScene, MeshShape, Openness, Space
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import in_bands, Window
from rasm.textures.materials.programs import Atlas, Raster, Supply

# --- [VALUES] ---------------------------------------------------------------------------

_BAND: Final = 2**22
_SURFACES: Final = frozenset(("CURVE", "FONT", "MESH", "META", "SURFACE"))

# --- [TYPES] ----------------------------------------------------------------------------


class SurfaceDomain(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Top-first planes of one UDIM tile of an object, which nothing writes to once they are read.

    - `uv_map`: Layer on the evaluated geometry
    - `corner`: UV under the lower left corner
    - `pitch`: Meters a texel spans on the median of the covered area
    - `positions`: Points in the chosen frame in meters, coverage in the fourth lane. It is below 0 where a texel past the border of a chart shows the surface go on
    - `charts`: Number of the chart each texel lies on or past the border of, as the mesh states it, 0 where nothing lies
    - `slots`: Material slot of each texel counted from 1, 0 where nothing lies
    - `materials`: Material of each slot, those a modifier adds behind the object's own included
    - `sky`: Way the sky stands open to each texel, right, down and outward, with the open share in the fourth lane, for an object read among others
    - `curvature`: Measures the largest and smallest curvature in 1/m of such an object within some radii in meters, one plane for each
    - `attributes`: What is painted on the mesh by name, each plane formed when it is first asked for. Colors are in linear Rec.709 with their alpha, and it is 0 where nothing lies
    """

    receiver: bpy.types.Object
    uv_map: str
    corner: tuple[int, int]
    pitch: float
    positions: Plane
    charts: NDArray[numpy.uint32]
    slots: NDArray[numpy.uint32]
    materials: tuple[bpy.types.Material | None, ...]
    sky: Supply | None = None
    curvature: Callable[[tuple[float, ...]], Generator[float, None, Outcome[tuple[Plane, ...]]]] | None = None
    attributes: Mapping[str, Plane] = MappingProxyType({})

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.charts.shape
        return rows, columns

    @cached_property
    def _curved(self) -> dict[float, Supply]:
        return {}

    def curving(self, radii: tuple[float, ...], /) -> Generator[float, None, Outcome[None]]:
        """Measures the curvature of an object read among others within each radius nobody asked for before, and lets go of those nobody asks for now.

        Returns:
            Nothing, or the fault of the mesh.

        Yields:
            Share done.
        """
        absent = () if self.curvature is None else tuple(radius for radius in radii if radius not in self._curved)
        planes = (yield from self.curvature(absent)) if self.curvature is not None and absent else Ok(())

        def held(found: tuple[Plane, ...], /) -> None:
            known = self._curved | {radius: Supply(plane, ("convexity",), radius=radius, basis="object") for radius, plane in zip(absent, found, strict=True)}
            self._curved.clear()
            self._curved.update((radius, known[radius]) for radius in radii if radius in known)

        return planes.map(held)

    def atlas(self, groups: tuple[frozenset[int], ...], pitch: float | None, /) -> Atlas:
        """Gives the texels at a stated or measured pitch, those of each group of material slots under a number from 1, or without numbers where one group holds them all.

        The same choices are one value until others are asked for, as a device keeps its planes for as long as that value lives.
        """
        return self._grouped(groups, pitch, (*self._curved.values(), *(() if self.sky is None else (self.sky,))))

    @cached_property
    def _grouped(self) -> Callable[[tuple[frozenset[int], ...], float | None, tuple[Supply, ...]], Atlas]:
        positions, charts, slots, measured, last, uv_map = self.positions, self.charts, self.slots, self.pitch, int(self.slots.max()), self.uv_map

        @lru_cache(maxsize=1)
        def grouped(groups: tuple[frozenset[int], ...], pitch: float | None, given: tuple[Supply, ...], /) -> Atlas:
            numbers = numpy.zeros(last + 1, numpy.uint32)
            for number, group in enumerate(groups, 1):
                numbers[[slot + 1 for slot in group]] = number
            apart = len(groups) > 1 or not numbers[numpy.unique(slots[slots > 0])].all()
            return Atlas(positions, charts, measured if pitch is None else pitch, uv_map=uv_map, slots=numbers[slots] if apart else None, given=given)

        return grouped

    @cached_property
    def formed(self) -> dict[frozenset[int], tuple[Atlas, object, Raster]]:
        """The newest raster of the design in some slots, with the texels and the options it lies by. An edited design goes on from it, so only the changed stage and those behind it are formed again."""
        return {}


class _Painted(Mapping[str, Plane]):
    """Planes by name, each formed when it is first asked for and kept."""

    def __init__(self, names: Iterable[str], form: Callable[[str], Plane], /) -> None:
        """Takes the names there are and what forms one."""
        self._names, self._form = tuple(names), cache(form)

    @override
    def __getitem__(self, name: str) -> Plane:
        if name not in self._names:
            raise KeyError(name)
        return self._form(name)

    @override
    def __iter__(self) -> Iterator[str]:
        return iter(self._names)

    @override
    def __len__(self) -> int:
        return len(self._names)


class _Paint(msgspec.Struct, frozen=True, eq=False):
    """Everything painted on a mesh by the elements that hold it, colors in linear Rec.709.

    - `rows`: Row of the element behind each corner of each triangle, by the domain of that element
    - `attributes`: Domain and values of each attribute that holds one to four numbers
    - `groups`: Number of each vertex group
    - `weights`: Vertex, group and weight, one to a column
    """

    rows: Mapping[str, NDArray[numpy.int32]]
    attributes: Mapping[str, tuple[str, NDArray[numpy.float32]]]
    groups: Mapping[str, int]
    weights: NDArray[numpy.float64]
    vertices: int

    @classmethod
    def of(cls, receiver: bpy.types.Object, mesh: bpy.types.Mesh, rows: Mapping[str, NDArray[numpy.int32]], wanted: Collection[str] | None, /) -> Self:
        """Copies the attributes of an evaluated mesh and the vertex groups wanted, or all of them where `None` is."""
        linear = numpy.array([Color(axis).from_scene_linear_to_rec709_linear()[:] for axis in numpy.eye(3).tolist()], numpy.float32)

        def lanes(attribute: bpy.types.Attribute, /) -> NDArray[numpy.float32]:
            values = member_values(attribute, "data")
            held = values.reshape(len(values), -1).astype(numpy.float32)
            if isinstance(attribute, bpy.types.FloatColorAttribute | bpy.types.ByteColorAttribute):
                held[:, :3] = held[:, :3] @ linear
            return held

        numbers = (item for item in mesh.attributes if item.domain in rows and not item.name.startswith(".") and not isinstance(item, bpy.types.StringAttribute))
        read = {item.name: (item.domain, lanes(item)) for item in numbers}
        groups = {group.name: group.index for group in receiver.vertex_groups if wanted is None or group.name in wanted}
        kept = frozenset(groups.values())
        weights = [(vertex.index, held.group, held.weight) for vertex in mesh.vertices for held in vertex.groups if held.group in kept] if groups else []
        return cls(rows, {name: held for name, held in read.items() if held[1].shape[1] <= 4}, groups, numpy.array(weights, numpy.float64).reshape(-1, 3).T, len(mesh.vertices))

    @property
    def names(self) -> tuple[str, ...]:
        """Attributes, then the vertex groups that share the name of none."""
        return (*self.attributes, *(name for name in self.groups if name not in self.attributes))

    def corners(self, name: str, triangles: NDArray[numpy.integer], /) -> Plane:
        """Reads what is painted at the three corners of some triangles."""
        if name in self.attributes:
            domain, values = self.attributes[name]
            return values[self.rows[domain][triangles]]
        vertices, groups, weights = self.weights
        held, values = groups == self.groups[name], numpy.zeros((self.vertices, 1), numpy.float32)
        values[vertices[held].astype(numpy.int64), 0] = weights[held]
        return values[self.rows["POINT"][triangles]]


class _Unwrapped(MeshBody, frozen=True, kw_only=True, eq=False):
    """A mesh with the normal and UV coordinates of every corner and the material slot of every triangle."""

    normals: NDArray[numpy.float32]
    coordinates: NDArray[numpy.float32]
    slots: NDArray[numpy.uint32]
    frame: NDArray[numpy.float64]

    @classmethod
    def of(cls, mesh: bpy.types.Mesh, uv_map: bpy.types.MeshUVLoopLayer, rows: Mapping[str, NDArray[numpy.int32]], stretch: NDArray[numpy.float64], slots: int, /) -> Self:
        """Reads a mesh, a face past the last slot wearing that one as it does in a render."""
        normals, coordinates = member_values(mesh, "corner_normals", "vector", numpy.float32), member_values(uv_map, "uv", "vector", numpy.float32)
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
    _paint: _Paint
    _shape: MeshShape
    _pairs: NDArray[numpy.uint32]
    _scene: MeshScene
    _sheltered: tuple[Openness, ContentHash] | None
    _identities: dict[int, ContentHash] = msgspec.field(default_factory=dict)

    @classmethod
    def read(
        cls,
        context: bpy.types.Context,
        receiver: bpy.types.Object,
        /,
        *,
        uv_map: str = "",
        space: Literal["OBJECT", "WORLD"] = "OBJECT",
        reach: float | None = None,
        error: float = 0.02,
        excluded: Iterable[bpy.types.Object] = (),
        groups: Collection[str] | None = None,
    ) -> Outcome[Self]:
        """Reads the mesh of an object with its modifiers as they render, its slots, its UV map and what is painted on it.

        Vertex groups count as painted, all of them or those named in `groups`, as Blender gives their
        weights one vertex at a time. With a `reach` in meters the object is measured among everything
        else a render shows, apart from what is `excluded`, to an `error` in the share of the sky each place sees.

        Returns:
            The object, or the fault of its mesh or its UV map.
        """
        if (scene := context.scene) is None or (layer := context.view_layer) is None:
            return Error(Fault.of(Reason.ABSENT, context, member="scene"))
        unit, left = length_scale(scene.unit_settings), frozenset(excluded)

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
            whole = space == "WORLD"
            frame = numpy.diag((unit, unit, unit, 1.0)) if whole else _metered(placed, matrix.translation, unit)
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
                _paint=_Paint.of(receiver, mesh, rows, groups),
                _sheltered=None if reach is None else (Openness(toward=(0.0, 0.0, 1.0), reach=reach, error=error), _surroundings(((body, placed), *around))),
            )

            def joined(shape: MeshShape, scene: MeshScene, /) -> Outcome[Self]:
                return shape.edges().map(lambda held: made(_shape=shape, _scene=scene, _pairs=held[0]["faces"][held[0]["faces"][:, 1] != EVERY]))

            return _scene(((body, placed), *around)).bind(lambda held: joined(*held))

        return bpy_call(receiver, measured).bind(identity)

    # --- [TEXELS]

    def domain(self, tile: int, shape: tuple[int, int], /, *, reach: int = 0) -> Generator[float, None, Outcome[SurfaceDomain]]:
        """Finds where every texel of one UDIM tile lies, its chart, its slot and, for an object read among others, how far it is sheltered.

        Texels past the border of a chart, `reach` of them, show the surface where it goes on across the seam.

        Returns:
            Planes of `shape` rows and columns, or a fault for a tile without faces.

        Yields:
            Share done.
        """
        rows, columns = shape
        corner = _corner(tile)
        charts, slots = numpy.zeros((2, rows, columns), numpy.uint32)
        positions, sky = numpy.zeros((rows, columns, 4), numpy.float32), None if self._sheltered is None else numpy.tile(numpy.array((0.0, 0.0, 1.0, 1.0), numpy.float32), (rows, columns, 1))

        def measured(atlas: MeshAtlas, window: Window, /) -> Generator[float, None, Outcome[MeshAtlas]]:
            band = slice(window.top, window.top + window.height)

            def written(sites: NDArray[numpy.void], numbers: NDArray[numpy.uint32], points: Plane, seen: Plane | None, /) -> MeshAtlas:
                there = sites["coverage"] != 0.0
                charts[band], slots[band][there], positions[band][there] = numbers, self._mesh.slots[sites["triangle"][there]] + 1, points + self._origin
                if sky is not None and seen is not None:
                    sky[band] = seen
                return atlas

            yield 1.0
            return self._found(window, atlas).map(lambda found: written(*found))

        def described(atlas: MeshAtlas, /) -> Outcome[SurfaceDomain]:
            if not (positions[..., 3] > 0.0).any():
                return Error(Fault.of(Reason.ABSENT, self.receiver, member=f"faces on UDIM tile {tile}"))
            for plane in (charts, slots, positions, *(() if sky is None else (sky,))):
                plane.setflags(write=False)
            return Ok(
                SurfaceDomain(
                    receiver=self.receiver,
                    uv_map=self.uv_map,
                    corner=corner,
                    pitch=atlas.pitch,
                    positions=positions,
                    charts=charts,
                    slots=slots,
                    materials=self.materials,
                    sky=None if sky is None else Supply(sky, ("sky", "visibility"), basis="object"),
                    curvature=None if sky is None else partial(_curvature, atlas),
                    attributes=_Painted(self._paint.names, partial(self._painted, atlas)),
                )
            )

        return (yield from in_bands(shape, self._shape.atlas(shape, corner=corner, reach=reach), measured, texels=_BAND)).bind(described)

    def _painted(self, atlas: MeshAtlas, name: str, /) -> Plane:
        """Forms the plane of one attribute from the corners of the triangle under each texel."""
        rows, columns = atlas.shape
        plane = numpy.zeros((rows, columns, self._paint.corners(name, numpy.zeros(1, numpy.int64)).shape[-1]), numpy.float32)
        for window in Window.cut(atlas.shape, (max(1, _BAND // columns), columns)):
            sites, _ = unwrap(atlas.sites((window.left, window.top, window.width, window.height)))
            there = sites["coverage"] != 0.0
            inner = sites[there]
            shares = numpy.column_stack((1.0 - inner["weights"].sum(axis=1), inner["weights"]))[..., None]
            plane[window.top : window.top + window.height][there] = (self._paint.corners(name, inner["triangle"]) * shares).sum(axis=1)
        plane.setflags(write=False)
        return plane

    def _found(self, window: Window, atlas: MeshAtlas, /) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32], Plane, Plane | None]]:
        """Measures one window.

        Returns:
            Sites and charts of the window, the place of each site there is, and how the sky stands open to each texel.
        """
        part = (window.left, window.top, window.width, window.height)

        def placed(sites: NDArray[numpy.void], charts: NDArray[numpy.uint32], /) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32], Plane, Plane | None]]:
            points = self._scene.at(sites[sites["coverage"] != 0.0]).positions(space=self._space)
            seen = Ok(None) if self._sheltered is None else atlas.texels(part, scene=self._scene).openness(self._sheltered[0]).map(fst)
            return combined(points, seen).map(lambda places, sky: (sites, charts, places, sky))

        return atlas.sites(part).bind(lambda found: placed(*found))

    # --- [IDENTITY]

    def blank(self, tile: int, /) -> SurfaceDomain:
        """One texel for each slot on a tile, with what is painted there as the corners of its triangles hold it, for what is decided before any texel is measured."""
        there = numpy.flatnonzero(self._there(tile))
        numbers = numpy.unique(self._mesh.slots[there])[None] + numpy.uint32(1)
        lanes = _Painted(self._paint.names, lambda name: self._paint.corners(name, there))
        points = numpy.ones((*numbers.shape, 4), numpy.float32)
        return SurfaceDomain(
            receiver=self.receiver, uv_map=self.uv_map, corner=_corner(tile), pitch=1.0, positions=points, charts=numpy.ones_like(numbers), slots=numbers, materials=self.materials, attributes=lanes
        )

    def identity(self, tile: int, /) -> ContentHash:
        """Tells what a bake of one tile reads of the object from what it read before: the faces there with their place and slot, and what shelters them. What is painted counts through the design that follows it."""
        if tile not in self._identities:
            mesh, there = self._mesh, self._there(tile)
            faces = (mesh.positions[mesh.triangles[there]], mesh.normals[there], mesh.coordinates[there], mesh.slots[there], mesh.frame)
            placed = () if self._space is Space.BODY else (self._placed,)
            self._identities[tile] = content_hash(UnwrappedObject, self.uv_map, tile, self._sheltered, arrays=(*faces, *placed))
        return self._identities[tile]

    def _there(self, tile: int, /) -> NDArray[numpy.bool_]:
        """Finds the triangles that reach into a tile, and those beside them, which it shows past the borders of its charts."""
        local = self._mesh.coordinates - numpy.asarray(_corner(tile), numpy.float32)
        there = (local.min(axis=1) < 1.0).all(axis=1) & (local.max(axis=1) > 0.0).all(axis=1)
        beside = numpy.zeros_like(there)
        beside[self._pairs[there[self._pairs].any(axis=1)]] = True
        return there | beside


# --- [OPERATIONS] -----------------------------------------------------------------------


def evaluate_as_rendered(scope: ExitStack, scene: bpy.types.Scene, receiver: bpy.types.Object, /) -> None:
    """Evaluates the modifiers of an object at the settings a render takes until the scope closes, apart from subdivision the render engine dices itself."""
    unwrap(write(scene.render, {"simplify_subdivision": scene.render.simplify_subdivision_render}, scope=scope))
    for modifier in receiver.modifiers:
        unwrap(write(modifier, {"show_viewport": modifier.show_render}, scope=scope))
        if isinstance(modifier, bpy.types.MultiresModifier) or (isinstance(modifier, bpy.types.SubsurfModifier) and not modifier.use_adaptive_subdivision):
            unwrap(write(modifier, {"levels": modifier.render_levels}, scope=scope))


def _curvature(atlas: MeshAtlas, radii: tuple[float, ...], /) -> Generator[float, None, Outcome[tuple[Plane, ...]]]:
    """Measures the curvature of a tile within each radius, which holds whatever stands around the object."""

    def measured(planes: NDArray[numpy.float32], window: Window, /) -> Generator[float, None, Outcome[NDArray[numpy.float32]]]:
        yield 1.0
        found = atlas.texels((window.left, window.top, window.width, window.height)).curvature(radii)
        return found.map(lambda bent: numpy.copyto(planes[:, window.top : window.top + window.height], bent)).map(lambda _: planes)

    whole = yield from in_bands(atlas.shape, Ok(numpy.zeros((len(radii), *atlas.shape, 2), numpy.float32)), measured, texels=_BAND)
    return whole.map(tuple)


def uv_density(context: bpy.types.Context, receiver: bpy.types.Object, uv_map: str = "", /) -> Outcome[float | None]:
    """Measures the repeats of a UV map along one meter of an object as it stands in the scene.

    Returns:
        Repeats, `None` for an object without a UV map, or a fault for a named map it lacks.
    """

    def read(mesh: bpy.types.Mesh, /) -> Outcome[float | None]:
        active = mesh.uv_layers.active
        name = uv_map or ("" if active is None else active.name)
        unit = length_scale(context.scene.unit_settings) if context.scene is not None else 1.0
        densities = uv_densities(mesh, stretch=numpy.asarray(receiver.matrix_world.to_3x3(), numpy.float64) * unit)
        return Ok(densities.get(name)) if name in densities or not uv_map else Error(Fault.of(Reason.ABSENT, receiver, member=uv_map))

    with evaluated_mesh(receiver, context.evaluated_depsgraph_get()) as held:
        return held.bind(read)


def uv_densities(mesh: bpy.types.Mesh, /, *, stretch: NDArray[numpy.float64] | None = None) -> dict[str, float]:
    """Repeats of each UV map along one unit of the mesh, or of the space a 3 by 3 `stretch` maps it into, taken over its whole area."""

    def spread(corners: NDArray[numpy.floating], /) -> float:
        first, second = (numpy.pad(corners[:, end] - corners[:, 0], ((0, 0), (0, 3 - corners.shape[-1]))) for end in (1, 2))
        return float(numpy.linalg.norm(numpy.cross(first, second), axis=-1).sum(dtype=numpy.float64))

    rows, places = _corner_rows(mesh), member_values(mesh, "vertices", "co", numpy.float32)
    area = spread((places if stretch is None else places @ stretch.T)[rows["POINT"]])
    laid = {layer.name: spread(member_values(layer, "uv", "vector", numpy.float32)[rows["CORNER"]]) for layer in mesh.uv_layers}
    return {name: (covered / area) ** 0.5 if area > 0.0 and covered > 0.0 else 1.0 for name, covered in laid.items()}


# --- [MESHES]


def _corner_rows(mesh: bpy.types.Mesh, /) -> Mapping[str, NDArray[numpy.int32]]:
    """Row of the element behind each corner of each triangle, by the domain of that element, and the material slot of each triangle."""
    mesh.calc_loop_triangles()
    points, corners, faces, slots = (member_values(mesh, "loop_triangles", member, numpy.int32) for member in ("vertices", "loops", "polygon_index", "material_index"))
    return {"POINT": points, "CORNER": corners, "FACE": faces[:, None].repeat(3, axis=1), "slot": slots}


def _body(mesh: bpy.types.Mesh, rows: Mapping[str, NDArray[numpy.int32]], stretch: NDArray[numpy.float64], /) -> MeshBody:
    return MeshBody(positions=member_values(mesh, "vertices", "co", numpy.float32), triangles=rows["POINT"].astype(numpy.uint32), frame=stretch)


def _slot_materials(evaluated: bpy.types.Object, mesh: bpy.types.Mesh, /) -> tuple[bpy.types.Material | None, ...]:
    """Material of each slot, the object's own choice before that of its mesh, with slots a modifier adds after them."""
    chosen = {index: slot.material for index, slot in enumerate(evaluated.material_slots) if slot.link == "OBJECT"}
    worn = (chosen.get(index, mesh.materials[index] if index < len(mesh.materials) else None) for index in range(max(len(evaluated.material_slots), len(mesh.materials))))
    return tuple(held if isinstance(held := None if material is None else material.original, bpy.types.Material) else None for material in worn)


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

__all__ = ["SurfaceDomain"]
