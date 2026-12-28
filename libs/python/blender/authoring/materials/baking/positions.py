"""An object read once as it renders, and the texels of its UDIM tiles: where each lies, what it belongs to, and what is painted on it."""

from collections import Counter
from collections.abc import Callable, Collection, Generator, Iterable, Iterator, Mapping
from contextlib import ExitStack
from dataclasses import dataclass, field, replace
from functools import cache, partial, reduce
from itertools import starmap
from typing import Annotated, Final, Literal, Self

import bpy
from expression import Error, fst, identity, Ok
from mathutils import Color, Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.values import length_scale
from rasm.datablocks.rna.writes import write
from rasm.materials.surfaces.fields import primaries
from rasm.nodes.expressions.values import Expr, Input, math, vector_math
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.geometry.fields import capture_attribute, EdgeFaces, POSITION
from rasm.nodes.groups.definitions import node_group
from rasm.records.faults import combined, Fault, Outcome, present, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.progress import chained, each
from rasm.records.transactions import unwrap
from rasm.textures.geometry import EVERY, MeshAtlas, MeshBody, MeshPlacement, MeshScene, MeshShape, Openness, Space
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import in_bands, Window
from rasm.textures.materials.programs import Atlas, Raster, Supply

# --- [VALUES] ---------------------------------------------------------------------------

KEPT_TEXELS: Final = 2**24
"""Texels of measured tiles kept for the next bake, all of them together."""

_BAND: Final = 2**22
_UNFOLDED: Final = "Unfolded"
_EDGE: Final = 1e-3

# --- [TYPES] ----------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True, eq=False)
class SurfaceDomain:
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
    - `painted`: Plane of what is painted on the mesh under a name, `None` where nothing is. Colors are in linear Rec.709 with their alpha, and it is 0 where nothing lies
    - `curved`: Curvature measured on this mesh, by radius in meters
    - `formed`: Newest raster of the design in some slots, with how it lies. The next bake goes on from it, so only a changed stage and those behind it are formed again,
        those that read a curvature measured since, and the wear where the sky opens otherwise than before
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
    painted: Callable[[str], Plane | None] = dict[str, Plane]().get
    formed: dict[frozenset[int], tuple[object, Raster]] = field(default_factory=dict, init=False)
    curved: dict[float, Supply] = field(default_factory=dict, init=False)
    _laid: dict[object, Atlas] = field(default_factory=dict, init=False)

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.charts.shape
        return rows, columns

    @property
    def worn(self) -> frozenset[int]:
        """Material slots that lie on the tile."""
        return frozenset(numpy.flatnonzero(numpy.bincount(self.slots.ravel())[1:]).tolist())

    def curving(self, radii: tuple[float, ...], /) -> Generator[float, None, Outcome[None]]:
        """Measures the curvature of an object read among others within each radius nobody asked for before, and lets go of those nobody asks for now.

        Returns:
            Nothing, or the fault of the mesh.

        Yields:
            Share done.
        """
        absent = () if self.curvature is None else tuple(radius for radius in radii if radius not in self.curved)
        planes = (yield from self.curvature(absent)) if self.curvature is not None and absent else Ok(())

        def held(found: tuple[Plane, ...], /) -> None:
            known = self.curved | {radius: Supply(plane, ("convexity",), radius=radius, basis="object") for radius, plane in zip(absent, found, strict=True)}
            self.curved.clear()
            self.curved.update((radius, known[radius]) for radius in radii if radius in known)

        return planes.map(held)

    def atlas(self, groups: tuple[frozenset[int], ...], pitch: float | None, /) -> Atlas:
        """Gives the texels at a stated or measured pitch, with what was measured there.

        Returns:
            Texels of each group of material slots under a number from 1, or without numbers where one group holds
            them all. The same choices are one value until others are asked for, as a device keeps its planes for
            as long as that value lives.
        """
        asked = groups, pitch, tuple(self.curved)
        if asked not in self._laid:
            numbers = numpy.zeros(int(self.slots.max()) + 1, numpy.uint32)
            for number, group in enumerate(groups, 1):
                numbers[[slot + 1 for slot in group]] = number
            apart = not any(self.worn <= group for group in groups)
            given = (*self.curved.values(), *(() if self.sky is None else (self.sky,)))
            self._laid.clear()
            self._laid[asked] = Atlas(self.positions, self.charts, self.pitch if pitch is None else pitch, uv_map=self.uv_map, slots=numbers[self.slots] if apart else None, given=given)
        return self._laid[asked]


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
        linear = primaries(Color.from_scene_linear_to_rec709_linear)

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

    def found(self, name: str, /) -> tuple[NDArray[numpy.float32], NDArray[numpy.int32]] | None:
        """Values painted under a name, attributes before vertex groups, and the row of each corner of each triangle among them."""
        if name in self.attributes:
            domain, values = self.attributes[name]
            return values, self.rows[domain]
        if name not in self.groups:
            return None
        vertices, groups, weights = self.weights
        held, values = groups == self.groups[name], numpy.zeros((self.vertices, 1), numpy.float32)
        values[vertices[held].astype(numpy.int64), 0] = weights[held]
        return values, self.rows["POINT"]

    def plane(self, atlas: MeshAtlas, name: str, /) -> Plane | None:
        """Forms the plane of one attribute from the corners of the triangle under each texel."""
        if (found := self.found(name)) is None:
            return None
        (rows, columns), (values, corners) = atlas.shape, found
        plane = numpy.zeros((rows, columns, values.shape[-1]), numpy.float32)
        for window in _bands(atlas.shape):
            sites, _ = unwrap(atlas.texels(msgspec.structs.astuple(window)).sites())
            there = sites["coverage"] != 0.0
            inner = sites[there]
            shares = numpy.column_stack((1.0 - inner["weights"].sum(axis=1), inner["weights"]))[..., None]
            plane[window.texels()][there] = (values[corners[inner["triangle"]]] * shares).sum(axis=1)
        plane.setflags(write=False)
        return plane


class UnwrappedMesh(MeshBody, frozen=True, kw_only=True, eq=False):
    """A mesh with the normal and UV coordinates of every corner and the material slot of every triangle."""

    normals: NDArray[numpy.float32]
    coordinates: NDArray[numpy.float32]
    slots: NDArray[numpy.uint32]
    frame: NDArray[numpy.float64]

    @classmethod
    def of(
        cls,
        mesh: bpy.types.Mesh,
        uv_map: bpy.types.MeshUVLoopLayer,
        /,
        *,
        stretch: NDArray[numpy.float64] | None = None,
        slots: int | None = None,
        rows: Mapping[str, NDArray[numpy.int32]] | None = None,
    ) -> Self:
        """Reads a mesh in meters or under a stretch into meters, a face past the last slot wearing that one as it does in a render."""
        rows = rows or _corner_rows(mesh)
        stretch = numpy.eye(4) if stretch is None else stretch
        normals, coordinates = member_values(mesh, "corner_normals", "vector", numpy.float32), member_values(uv_map, "uv", "vector", numpy.float32)
        worn = numpy.clip(rows["slot"], 0, max((len(mesh.materials) if slots is None else slots) - 1, 0)).astype(numpy.uint32)
        body = _body(mesh, rows, stretch)
        return cls(positions=body.positions, triangles=body.triangles, normals=normals[rows["CORNER"]], coordinates=coordinates[rows["CORNER"]], slots=worn, frame=stretch)

    @property
    def tiles(self) -> Mapping[int, frozenset[int]]:
        """UDIM tiles by number with the material slots of the faces whose middle lies on them."""
        across, up = numpy.floor(self.coordinates.mean(axis=1)).astype(numpy.int64).T
        standing = (across >= 0) & (across < 10) & (up >= 0)
        pairs = numpy.unique(numpy.column_stack((1001 + across + 10 * up, self.slots))[standing], axis=0)
        return {int(tile): frozenset(pairs[pairs[:, 0] == tile, 1].tolist()) for tile in numpy.unique(pairs[:, 0])}


class _Surroundings(msgspec.Struct, frozen=True, eq=False):
    """What hides the sky from an object, itself included.

    - `openness`: Directions each place is searched in, and how far
    - `bodies`: Each body of the scene by its mesh and by where it stands beside the object
    """

    scene: MeshScene
    openness: Openness
    bodies: tuple[ContentHash, ...]

    def changed(self, atlas: MeshAtlas, earlier: Self, /) -> tuple[Window, ...] | None:
        """Finds where on a tile the sky can open otherwise than among what stood there earlier.

        Bodies too small to count one by one can count together, so each that came, went or moved is held to its part of the error.

        Returns:
            Windows outside which the earlier sky holds, or `None` where only measuring the whole tile is certain, or as quick.
        """
        if self.openness != earlier.openness:
            return None
        then, now = Counter(earlier.bodies), Counter(self.bodies)
        moved = ((then - now) + (now - then)).total()
        found = atlas.openness_changes(earlier.scene, self.scene, msgspec.structs.replace(self.openness, error=self.openness.error / max(1, moved)))
        windows = found.map(lambda rows: tuple(starmap(Window, rows.tolist()))).to_option().to_optional()
        rows, columns = atlas.shape
        return windows if windows is not None and 2 * sum(window.width * window.height for window in windows) <= rows * columns else None


class _Tile(msgspec.Struct, frozen=True, eq=False):
    """One UDIM tile as it was measured, for the next reading of an object whose mesh lies the same.

    - `around`: What the sky of the domain was measured among
    - `whole`: The last sky measured over every texel, and among what. Each later one starts from it, so errors never add up
    """

    atlas: MeshAtlas
    domain: SurfaceDomain
    around: _Surroundings | None = None
    whole: tuple[_Surroundings, Supply] | None = None


@dataclass(slots=True, kw_only=True, eq=False)
class UnwrappedObject:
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
    _mesh: UnwrappedMesh
    _paint: _Paint
    _shape: MeshShape
    _pairs: NDArray[numpy.uint32]
    _scene: MeshScene
    _around: _Surroundings | None
    _identities: dict[int, ContentHash] = field(default_factory=dict)
    _tiles: dict[tuple[int, tuple[int, int], int], _Tile] = field(default_factory=dict)
    _earlier: dict[tuple[int, tuple[int, int], int], _Tile] = field(default_factory=dict)

    @property
    def wearing(self) -> Mapping[int, bpy.types.Material]:
        """Material each slot of the object holds now, and those a modifier fills held when it was read."""
        own = tuple(slot.material for slot in self.receiver.material_slots)
        return {slot: material for slot, material in enumerate((*own, *self.materials[len(own) :])) if material is not None}

    @property
    def kept_texels(self) -> int:
        """Texels of this reading and the one before, at every resolution still held."""
        return sum(value.domain.charts.size for value in (*self._earlier.values(), *self._tiles.values()))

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
        earlier: Self | None = None,
    ) -> Outcome[Self]:
        """Reads the mesh of an object with its modifiers as they render, its slots, its UV map and what is painted on it.

        Vertex groups count as painted, all of them or those named in `groups`, as Blender gives their
        weights one vertex at a time. With a `reach` in meters the object is measured among everything
        else a render shows, apart from what is `excluded`, to an `error` in the share of the sky each place sees.
        What was measured on an `earlier` reading holds where the mesh lies the same, and its sky is measured
        again only where something that moved can change it.

        Returns:
            The object, or the fault of its mesh or its UV map.
        """
        unit, left = length_scale(context.scene), frozenset(excluded)

        def measured() -> Outcome[Self]:
            with ExitStack() as scope:
                beside = () if reach is None else _held_objects(scene_of(context)[1].layer_collection, lambda held: held.collection.hide_render)
                shown = frozenset(item for item in beside if not item.hide_render)
                evaluate_as_rendered(scope, context, receiver, *shown)
                chart = unfold(scope, context, receiver, receiver, uv_map)
                graph = context.evaluated_depsgraph_get()
                evaluated = receiver.evaluated_get(graph)
                matrix = evaluated.matrix_world.copy()
                around = () if reach is None else _neighbors(graph, shown, receiver, left, matrix.translation, unit)
                mesh = scope.enter_context(evaluated_mesh(receiver, graph, preserve_all_data_layers=True))
                return mesh.bind(lambda held: described(held, chart, slot_materials(evaluated, held), matrix, around))

        def described(
            mesh: bpy.types.Mesh, chart: str, materials: tuple[bpy.types.Material | None, ...], matrix: Matrix, around: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], /
        ) -> Outcome[Self]:
            held = mesh.uv_layers.get(chart)
            if held is None:
                return Error(Fault.of(Reason.ABSENT, receiver, member=chart or "face"))
            rows = _corner_rows(mesh)
            stretch, placed = _split(matrix, matrix.translation, unit)
            body = UnwrappedMesh.of(mesh, held, rows=rows, stretch=stretch, slots=len(materials))
            tiles = body.tiles
            if not tiles:
                return Error(Fault.of(Reason.ABSENT, receiver, member=f"faces on the UDIM tiles of {held.name}"))
            bodies = _nearby(((body, placed), *around), reach)
            whole, stands, meters = space == "WORLD", _split(matrix, Vector(), unit)[1], numpy.diag((unit, unit, unit, 1.0))
            made = partial(
                cls,
                receiver=receiver,
                uv_map=held.name,
                materials=materials,
                tiles=tiles,
                frame=meters if whole else numpy.linalg.inv(stands) @ meters,
                _space=Space.SCENE if whole else Space.BODY,
                _origin=numpy.asarray((*matrix.translation, 0.0) if whole else (0.0,) * 4, numpy.float32) * unit,
                _placed=stands,
                _mesh=body,
                _paint=_Paint.of(receiver, mesh, rows, groups),
            )

            def joined(shape: MeshShape, scene: MeshScene, /) -> Outcome[Self]:
                hidden = None if reach is None else _Surroundings(scene, Openness(toward=(0.0, 0.0, 1.0), reach=reach, error=error), _identified(bodies))
                read = shape.edges().map(lambda held: made(_shape=shape, _scene=scene, _around=hidden, _pairs=held[0]["faces"][held[0]["faces"][:, 1] != EVERY]))
                return read if earlier is None else read.map(lambda current: cls._after(current, earlier))

            return _scene(bodies).bind(lambda held: joined(*held))

        return bpy_call(receiver, measured).bind(identity)

    # --- [TEXELS]

    def domain(self, tile: int, shape: tuple[int, int], /, *, reach: int = 0) -> Generator[float, None, Outcome[SurfaceDomain]]:
        """Finds where every texel of one UDIM tile lies, its chart, its slot and, for an object read among others, how far it is sheltered.

        Texels past the border of a chart, `reach` of them, show the surface where it goes on across the seam.
        Tiles measured before are kept while all of them together are small.

        Returns:
            Planes of `shape` rows and columns, or a fault for a tile without faces.

        Yields:
            Share done.
        """
        key, (rows, columns) = (tile, shape, reach), shape
        if key in self._tiles:
            return Ok(self._tiles[key].domain)

        def held(found: _Tile, /) -> SurfaceDomain:
            if len(self.tiles) * rows * columns <= KEPT_TEXELS:
                self._tiles[key] = found
                self._earlier.pop(key, None)
                total = self.kept_texels
                while total > KEPT_TEXELS:
                    smallest = min((*self._earlier, *self._tiles), key=lambda entry: entry[1][0] * entry[1][1])
                    held_tiles = self._earlier if smallest in self._earlier else self._tiles
                    total -= held_tiles.pop(smallest).domain.charts.size
            return found.domain

        earlier = self._earlier.get(key)
        steps = self._opened(earlier) if earlier is not None else chained(self._measured(tile, shape, reach), self._opened, share=1.0 if self._around is None else 0.25)
        return (yield from steps).map(held)

    def _measured(self, tile: int, shape: tuple[int, int], reach: int, /) -> Generator[float, None, Outcome[_Tile]]:
        """Finds where every texel of a tile lies, on which chart and in which slot."""
        corner, (rows, columns) = _corner(tile), shape
        charts, slots = numpy.zeros((2, rows, columns), numpy.uint32)
        positions = numpy.zeros((rows, columns, 4), numpy.float32)

        def read(atlas: MeshAtlas, window: Window, /) -> Generator[float, None, Outcome[MeshAtlas]]:
            band = window.texels()

            def written(found: tuple[Plane, NDArray[numpy.void], NDArray[numpy.uint32]], /) -> MeshAtlas:
                points, sites, numbers = found
                there = sites["coverage"] != 0.0
                charts[band], slots[band][there], positions[band][there] = numbers, self._mesh.slots[sites["triangle"][there]] + 1, points[there] + self._origin
                return atlas

            yield 1.0
            return atlas.texels(msgspec.structs.astuple(window), scene=self._scene).position_sites(space=self._space).map(written)

        def described(atlas: MeshAtlas, /) -> Outcome[_Tile]:
            if not (positions[..., 3] > 0.0).any():
                return Error(Fault.of(Reason.ABSENT, self.receiver, member=f"faces on UDIM tile {tile}"))
            for plane in (charts, slots, positions):
                plane.setflags(write=False)
            domain = SurfaceDomain(
                receiver=self.receiver,
                uv_map=self.uv_map,
                corner=corner,
                pitch=atlas.pitch,
                positions=positions,
                charts=charts,
                slots=slots,
                materials=self.materials,
                curvature=None if self._around is None else partial(_curvature, atlas),
            )
            return Ok(_Tile(atlas, domain))

        return (yield from in_bands(shape, self._shape.atlas(shape, corner=corner, reach=reach), read, texels=_BAND)).bind(described)

    def _opened(self, held: _Tile, /) -> Generator[float, None, Outcome[_Tile]]:
        """Shows what is painted and worn now on a tile, and measures its sky, where it was measured before only as far as what moved since can change it."""
        around, atlas = self._around, held.atlas

        def dressed(sky: Supply | None, whole: tuple[_Surroundings, Supply] | None, /) -> _Tile:
            domain = replace(held.domain, receiver=self.receiver, materials=self.materials, sky=sky, painted=cache(partial(self._paint.plane, atlas)))
            domain.formed.update(held.domain.formed)
            domain.curved.update(held.domain.curved)
            return _Tile(atlas, domain, around, whole)

        if around is None or (held.around is not None and (held.around.openness, held.around.bodies) == (around.openness, around.bodies)):
            return Ok(dressed(held.domain.sky, held.whole))
        match held.whole:
            case (then, before) if (changed := around.changed(atlas, then)) is not None:
                if not changed:
                    return Ok(dressed(before, held.whole))
                plane, windows, whole = before.plane.astype(numpy.float32), changed, held.whole
            case _:
                plane, windows, whole = numpy.empty((*atlas.shape, 4), numpy.float32), _bands(atlas.shape), None

        def seen(entry: tuple[int, Window], /) -> Generator[float, None, Outcome[None]]:
            index, window = entry
            yield (index + 1) / len(windows)
            found = atlas.texels(msgspec.structs.astuple(window), scene=around.scene).openness(around.openness)
            return found.map(fst).map(partial(numpy.copyto, plane[window.texels()]))

        def shown(_: tuple[None, ...], /) -> _Tile:
            plane.setflags(write=False)
            sky = Supply(plane, ("sky", "visibility"), basis="object")
            return dressed(sky, whole or (around, sky))

        return (yield from each(enumerate(windows), seen)).map(shown)

    # --- [IDENTITY]

    def blank(self, tile: int, /) -> SurfaceDomain:
        """One texel for each slot on a tile, with what is painted there as the corners of its triangles hold it, for what is decided before any texel is measured."""
        there = numpy.flatnonzero(self._there(tile))
        numbers = numpy.unique(self._mesh.slots[there])[None] + numpy.uint32(1)
        points = numpy.ones((*numbers.shape, 4), numpy.float32)

        def painted(name: str, /) -> Plane | None:
            found = self._paint.found(name)
            return None if found is None else found[0][found[1][there]]

        return SurfaceDomain(
            receiver=self.receiver, uv_map=self.uv_map, corner=_corner(tile), pitch=1.0, positions=points, charts=numpy.ones_like(numbers), slots=numbers, materials=self.materials, painted=painted
        )

    def identity(self, tile: int, /) -> ContentHash:
        """Tells what a bake of one tile reads of the object from what it read before: the faces there with their place and slot, and what shelters them. What is painted counts through the design that follows it."""
        if tile not in self._identities:
            mesh, there = self._mesh, self._there(tile)
            faces = (mesh.positions[mesh.triangles[there]], mesh.normals[there], mesh.coordinates[there], mesh.slots[there], mesh.frame)
            placed = () if self._space is Space.BODY else (self._placed,)
            around = None if self._around is None else (self._around.openness, self._around.bodies)
            self._identities[tile] = content_hash(UnwrappedObject, self.uv_map, tile, around, arrays=(*faces, *placed))
        return self._identities[tile]

    def _after(self, earlier: Self, /) -> Self:
        """Takes over the tiles an earlier reading measured where every texel still has its place, chart and slot, both of them sheltered or neither."""

        def lying(held: Self, /) -> tuple[NDArray[numpy.generic] | None, ...]:
            return (*msgspec.structs.astuple(held._mesh), *(() if held._space is Space.BODY else (held._placed, held._origin)))

        if not earlier._tiles and not earlier._earlier:
            return self
        alike = (self.uv_map, self._space, self._around is None) == (earlier.uv_map, earlier._space, earlier._around is None)
        stands = alike and all(
            left is right or (left is not None and right is not None and numpy.array_equal(left.view(numpy.uint8), right.view(numpy.uint8)))
            for left, right in zip(lying(self), lying(earlier), strict=True)
        )
        return replace(self, _earlier={**earlier._earlier, **earlier._tiles}) if stands else self

    def _there(self, tile: int, /) -> NDArray[numpy.bool_]:
        """Finds the triangles that reach into a tile, and those beside them, which it shows past the borders of its charts."""
        local = self._mesh.coordinates - numpy.asarray(_corner(tile), numpy.float32)
        there = (local.min(axis=1) < 1.0).all(axis=1) & (local.max(axis=1) > 0.0).all(axis=1)
        beside = numpy.zeros_like(there)
        beside[self._pairs[there[self._pairs].any(axis=1)]] = True
        return there | beside


# --- [OPERATIONS] -----------------------------------------------------------------------


def evaluate_as_rendered(scope: ExitStack, context: bpy.types.Context, receiver: bpy.types.Object, /, *others: bpy.types.Object) -> None:
    """Evaluates an object as a render takes it until the scope closes, apart from subdivision the render engine dices itself.

    What an open edit changed counts, and so do the object and `others` where a viewport hides them, by themselves or with their collection.
    """
    scene, layer = scene_of(context)
    if receiver.data is not None and receiver.update_from_editmode():
        receiver.data.update_tag()
    unwrap(write(scene.render, {"simplify_subdivision": scene.render.simplify_subdivision_render}, scope=scope))
    for modifier in receiver.modifiers:
        unwrap(write(modifier, {"show_viewport": modifier.show_render}, scope=scope))
        if isinstance(modifier, bpy.types.MultiresModifier) or (isinstance(modifier, bpy.types.SubsurfModifier) and not modifier.use_adaptive_subdivision):
            unwrap(write(modifier, {"levels": modifier.render_levels}, scope=scope))
    drawn = frozenset(_held_objects(layer.layer_collection, lambda held: held.hide_viewport or held.collection.hide_viewport))
    for item in dict.fromkeys((receiver, *others)):
        if item.hide_viewport:
            unwrap(write(item, {"hide_viewport": False}, scope=scope))
        if item not in drawn:
            scene.collection.objects.link(item)
            scope.callback(scene.collection.objects.unlink, item)
        if item.hide_get(view_layer=layer):
            item.hide_set(state=False, view_layer=layer)
            scope.callback(item.hide_set, state=True, view_layer=layer)


def scene_of(context: bpy.types.Context, /) -> tuple[bpy.types.Scene, bpy.types.ViewLayer]:
    """Scene and view layer of a context, which Blender leaves out of one without a window."""
    return unwrap(combined(present(context, "scene", context.scene), present(context, "view layer", context.view_layer)).outcome)


def _curvature(atlas: MeshAtlas, radii: tuple[float, ...], /) -> Generator[float, None, Outcome[tuple[Plane, ...]]]:
    """Measures the curvature of a tile within each radius, which holds whatever stands around the object."""

    def measured(planes: NDArray[numpy.float32], window: Window, /) -> Generator[float, None, Outcome[NDArray[numpy.float32]]]:
        def filled(bent: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
            planes[:, *window.texels()] = bent
            return planes

        yield 1.0
        return atlas.texels(msgspec.structs.astuple(window)).curvature(radii).map(filled)

    whole = yield from in_bands(atlas.shape, Ok(numpy.zeros((len(radii), *atlas.shape, 2), numpy.float32)), measured, texels=_BAND)
    return whole.map(lambda planes: (*planes,))


# --- [CHARTS]


def _chart_of(mesh: bpy.types.Mesh, receiver: bpy.types.Object, uv_map: str, /, *, repeats: bool) -> bpy.types.MeshUVLoopLayer | None:
    """UV map of an evaluated object that a bake fills: the one named, else the active one where an artist laid the surface out on UDIM tiles, else the one that `unfold` makes.

    One that `repeats` a texture over the surface, whose faces run across tiles, serves for a tile alone. Those of
    a curve or a text never do, as Blender puts every span on the same square and the face of a letter on a line.

    Returns:
        The layer, `None` where the object has none that serves.
    """
    drawn = mesh.uv_layers.active or next(iter(mesh.uv_layers), None)
    if uv_map or drawn is None or not isinstance(receiver.data, bpy.types.Mesh):
        return mesh.uv_layers.get(uv_map or _UNFOLDED)
    corners = member_values(drawn, "uv", "vector", numpy.float32)[_corner_rows(mesh)["CORNER"]]
    low, high = (numpy.floor(ends) for ends in (corners.min(axis=1) + _EDGE, corners.max(axis=1) - _EDGE))
    standing = (low == high).all(axis=1) & (low >= 0.0).all(axis=1) & (low[:, 0] < 10.0)
    spread = bool(len(corners)) and bool(numpy.ptp(corners, axis=(0, 1)).all())
    return drawn if spread and (repeats or standing.mean() > 0.95) else mesh.uv_layers.get(_UNFOLDED)


def unfold(scope: ExitStack, context: bpy.types.Context, receiver: bpy.types.Object, wearer: bpy.types.Object, uv_map: str = "", /, *, repeats: bool = False) -> str:
    """Gives `wearer`, the receiver or a copy of it, a UV map until the scope closes where the receiver has none that serves, through a modifier behind the others, so it follows whatever changes the object.

    Returns:
        Name of the map that serves, or the one asked for where the object can have none.
    """
    with evaluated_mesh(receiver, context.evaluated_depsgraph_get()) as held:
        faces, chart = held.map(lambda mesh: (len(mesh.polygons), layer.name if (layer := _chart_of(mesh, receiver, uv_map, repeats=repeats)) is not None else None)).default_value((0, None))
    if chart is None and faces and uv_map in {"", _UNFOLDED}:
        unwrap(attach_modifier(_unfolded.group, wearer, "object_charts", scope=scope))
        return _UNFOLDED
    return chart or uv_map


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def _unfolded(geometry: Annotated[Expr, bpy.types.NodeSocketGeometry]) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    """Cuts a surface where it turns from one of its six sides to another, and lays the pieces beside each other in the proportions the object gives them. X comes a little ahead of Y and Y of Z, so faces that stand between two agree."""
    scale = vector_math("ABSOLUTE", Expr.of(bpy.types.GeometryNodeObjectInfo, Expr.of(bpy.types.GeometryNodeSelfObject), socket="Scale"))
    normal = Expr.of(bpy.types.GeometryNodeInputNormal, socket="True Normal", socket_type=bpy.types.NodeSocketVector)
    held, (place,) = capture_attribute(geometry, "POINT", (POSITION,))
    sized = Expr.of(bpy.types.GeometryNodeSetPosition, held, None, vector_math("MULTIPLY", POSITION, scale))
    ways = normal["X"], normal["Y"], normal["Z"]
    toward = tuple((way, abs(way) * lead) for way, lead in zip(ways, (1.0, 0.99, 0.98), strict=True))
    most = reduce(partial(math, "MAXIMUM"), (reach for _, reach in toward))
    side = reduce(Expr.__add__, ((reach >= most) * (2.0 * order + (way < 0.0)) for order, (way, reach) in enumerate(toward, 1)))
    chart = Expr.of(bpy.types.GeometryNodeUVUnwrap, None, ~EdgeFaces.of(side).shared, 0.01, None, "Conformal")
    return Expr.of(bpy.types.GeometryNodeSetPosition, store_chart(sized, _UNFOLDED, chart), None, place)


def store_chart(geometry: Input, name: Input, chart: Input, /) -> Expr:
    """Writes the UV map of a mesh in Geometry Nodes."""
    inputs = (("Geometry", geometry), ("Name", name), ("Value", chart))
    return Expr(kind=bpy.types.GeometryNodeStoreNamedAttribute, inputs=inputs, members={"data_type": "FLOAT2", "domain": "CORNER"}, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def uv_density(context: bpy.types.Context, receiver: bpy.types.Object, uv_map: str = "", /, *, repeats: bool = True) -> Outcome[tuple[str, float] | None]:
    """Measures the repeats of a UV map along one meter of an object as it stands in the scene, those of the map `unfold` makes where it has none that serves.

    Returns:
        Name and repeats, `None` for an object without a face, or a fault for a named map it lacks.
    """

    def read(chart: str, mesh: bpy.types.Mesh, /) -> Outcome[tuple[str, float] | None]:
        if chart not in mesh.uv_layers:
            return Error(Fault.of(Reason.ABSENT, receiver, member=chart)) if chart else Ok(None)
        stretch = numpy.asarray(receiver.matrix_world.to_3x3(), numpy.float64) * length_scale(context.scene)
        return Ok((chart, uv_densities(mesh, stretch=stretch)[chart]))

    def measured() -> Outcome[tuple[str, float] | None]:
        with ExitStack() as scope:
            chart = unfold(scope, context, receiver, receiver, uv_map, repeats=repeats)
            return scope.enter_context(evaluated_mesh(receiver, context.evaluated_depsgraph_get())).bind(partial(read, chart))

    return bpy_call(receiver, measured).bind(identity)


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


def rendered_materials(context: bpy.types.Context, receiver: bpy.types.Object, /) -> Outcome[tuple[bpy.types.Material | None, ...]]:
    """Material of each slot of an object as it renders, those a modifier adds behind its own included."""

    def read() -> Outcome[tuple[bpy.types.Material | None, ...]]:
        with ExitStack() as scope:
            evaluate_as_rendered(scope, context, receiver)
            graph = context.evaluated_depsgraph_get()
            return scope.enter_context(evaluated_mesh(receiver, graph)).map(partial(slot_materials, receiver.evaluated_get(graph)))

    return bpy_call(receiver, read).bind(identity)


def slot_materials(evaluated: bpy.types.Object, mesh: bpy.types.Mesh, /) -> tuple[bpy.types.Material | None, ...]:
    """Material of each slot, the object's own choice before that of its mesh, with slots a modifier adds after them."""
    chosen = {index: slot.material for index, slot in enumerate(evaluated.material_slots) if slot.link == "OBJECT"}
    worn = (chosen.get(index, mesh.materials[index] if index < len(mesh.materials) else None) for index in range(max(len(evaluated.material_slots), len(mesh.materials))))
    return tuple(held if isinstance(held := None if material is None else material.original, bpy.types.Material) else None for material in worn)


def _bands(shape: tuple[int, int], /) -> tuple[Window, ...]:
    """Full-width windows of a tile that are measured one at a time."""
    return Window.cut(shape, (max(1, _BAND // shape[1]), shape[1]))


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


def _scene(bodies: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], /) -> Outcome[tuple[MeshShape, MeshScene]]:
    """Prepares each mesh once and places it wherever it stands, the first body first."""
    meshes = tuple(dict.fromkeys(body for body, _ in bodies))

    def placed(shapes: tuple[MeshShape, ...], /) -> Outcome[tuple[MeshShape, MeshScene]]:
        held = dict(zip(meshes, shapes, strict=True))
        return MeshScene.of([MeshPlacement(held[body], frame, index) for index, (body, frame) in enumerate(bodies)]).map(lambda scene: (shapes[0], scene))

    return MeshShape.of(meshes).bind(placed)


def _identified(bodies: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], /) -> tuple[ContentHash, ...]:
    """Tells each body by its mesh and its place, in an order of their own, as Blender lists them in another after an edit."""
    unique = dict.fromkeys(body for body, _ in bodies)
    meshes = {body: content_hash(MeshBody, arrays=tuple(held for held in (body.positions, body.triangles, body.frame) if held is not None)) for body in unique}
    first, *neighbors = (content_hash(MeshPlacement, meshes[body], arrays=(frame,)) for body, frame in bodies)
    return first, *sorted(neighbors)


def _nearby(bodies: tuple[tuple[MeshBody, NDArray[numpy.float64]], ...], reach: float | None, /) -> tuple[tuple[MeshBody, NDArray[numpy.float64]], ...]:
    """Keeps the first body and those whose box comes within a reach in meters of its box, 0 for any, as nothing farther shelters it."""
    if reach is None or reach <= 0 or len(bodies) == 1:
        return bodies

    def box(body: MeshBody, /) -> NDArray[numpy.float64]:
        """Middle of a mesh and half its size, in meters along its own axes."""
        places = body.positions if body.frame is None else body.positions @ body.frame[:3, :3].T
        low, high = places.min(axis=0), places.max(axis=0)
        return numpy.stack(((low + high) / 2.0, (high - low) / 2.0)).astype(numpy.float64)

    boxes = {mesh: box(mesh) for mesh in dict.fromkeys(body for body, _ in bodies)}
    frames, (middles, halves) = numpy.stack([frame for _, frame in bodies]), numpy.stack([boxes[body] for body, _ in bodies], axis=1)
    places = numpy.einsum("nij,nj->ni", frames[:, :3, :3], middles) + frames[:, :3, 3]
    sizes = numpy.einsum("nij,nj->ni", numpy.abs(frames[:, :3, :3]), halves)
    gaps = numpy.linalg.norm(numpy.maximum(numpy.abs(places - places[0]) - sizes - sizes[0], 0.0), axis=1)
    return tuple(entry for entry, gap in zip(bodies, gaps.tolist(), strict=True) if gap <= reach)


def _held_objects(layer: bpy.types.LayerCollection, hides: Callable[[bpy.types.LayerCollection], bool], /) -> Iterator[bpy.types.Object]:
    """Objects of a view layer in the collections that nothing hides."""
    if not hides(layer):
        yield from () if layer.exclude else layer.collection.objects
        for child in layer.children:
            yield from _held_objects(child, hides)


def _neighbors(
    graph: bpy.types.Depsgraph, shown: frozenset[bpy.types.Object], receiver: bpy.types.Object, excluded: frozenset[bpy.types.Object], origin: Vector, unit: float, /
) -> tuple[tuple[MeshBody, NDArray[numpy.float64]], ...]:
    """Reads every other surface a render shows, a mesh that stands in several places once."""
    meshes = dict[tuple[int, bytes], MeshBody | None]()

    def placed(instance: bpy.types.DepsgraphObjectInstance, /) -> tuple[MeshBody | None, NDArray[numpy.float64]] | None:
        held = instance.object
        if held is None or not isinstance(held.data, bpy.types.Curve | bpy.types.Mesh | bpy.types.MetaBall) or not instance.show_self:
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

__all__ = ["SurfaceDomain", "UnwrappedMesh"]
