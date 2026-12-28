"""Shelter, curvature, thickness, edges, contact and drainage of triangle meshes, in meters."""

from collections.abc import Iterable, Mapping, Sequence
import ctypes
from enum import IntEnum
from functools import cache
import math
from pathlib import Path
from typing import Any, Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.library import Handle, NativeLibrary, Progress
from rasm.bindings.listing import installed
from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.listing import SHIPPED

# --- [VALUES] ---------------------------------------------------------------------------

EVERY: Final = 0xFFFF_FFFF
SITE: Final = numpy.dtype([("body", "u4"), ("triangle", "u4"), ("weights", "f4", 2), ("coverage", "f4")])
EDGE: Final = numpy.dtype([("ends", "u4", 2), ("faces", "u4", 2)])
CONTINUATION: Final = numpy.dtype([("column", "u4"), ("row", "u4"), ("texel", "f4", 2), ("right", "f4", 2), ("down", "f4", 2)])
WINDOW: Final = numpy.dtype([("x", "u4"), ("y", "u4"), ("width", "u4"), ("height", "u4")])

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CHOICES]


class Space(IntEnum):
    """Axes of a result: those all bodies share, those of the shape itself, or right and down the rows of a raster and outward."""

    SCENE = 0
    BODY = 1
    RASTER = 2


class EdgeKind(IntEnum):
    """Arrises, inner corners, free edges of open surfaces, and lines where another body touches or crosses."""

    CONVEX = 0
    CONCAVE = 1
    BOUNDARY = 2
    CONTACT = 3


class Openness(msgspec.Struct, frozen=True, kw_only=True):
    """Directions searched for what shelters a place, angles in radians and lengths in meters.

    - `toward`: Center of the directions, as up for the sky or against the fall of rain, by default the way each place faces
    - `spread`: Angle searched to every side of it
    - `reach`: Distance past which nothing shelters, 0 for any
    - `error`: Greatest error of a share, which decides how many directions are searched and where
    - `space`: Axes of the mean open direction
    """

    toward: tuple[float, float, float] = (0.0, 0.0, 0.0)
    spread: float = math.pi / 2.0
    reach: float = 0.0
    error: float = 0.02
    space: Space = Space.RASTER


class Rain(msgspec.Struct, frozen=True, kw_only=True):
    """Rain and how a surface sheds it, lengths in meters and angles in radians.

    - `fall`: Way it travels, by default straight down
    - `gusts`: Angle by which drops stray from that way
    - `spacing`: Width of the streams followed, 0 for one that suits the area of the bodies
    - `cling`: Overhang past upright that water still runs along before it falls
    - `absorption`: Share of running water taken up per meter
    - `splash`, `rebound`: Share of a landing drop thrown off again, and the greatest height it reaches
    """

    up: tuple[float, float, float] = (0.0, 0.0, 1.0)
    fall: tuple[float, float, float] = (0.0, 0.0, 0.0)
    gusts: float = 0.1
    spacing: float = 0.0
    cling: float = 0.35
    absorption: float = 0.0
    splash: float = 0.2
    rebound: float = 0.3


class Stroke(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A drawn curve, painted stroke or dab: rows of x, y, z in meters, width in meters and pressure, in drawing order."""

    points: NDArray[numpy.float32]
    closed: bool = False


class MeshBody(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A triangle mesh, with one row for each triangle corner in `normals` and `coordinates`, and one for each triangle in `slots` and `parts`.

    - `positions`: Finite vertices in the units `frame` scales to meters
    - `triangles`: Three vertices each, counterclockwise from outside
    - `normals`: Outward normals, by default those of flat faces
    - `coordinates`: UV coordinates, v up
    - `parts`: Identity of the part each triangle belongs to, by default found and named from the mesh
    - `frame`: Rows and columns of a 3 by 4 or 4 by 4 matrix into meters, by default meters already. It may stretch and mirror
    """

    positions: NDArray[numpy.float32]
    triangles: NDArray[numpy.uint32]
    normals: NDArray[numpy.float32] | None = None
    coordinates: NDArray[numpy.float32] | None = None
    slots: NDArray[numpy.uint32] | None = None
    parts: NDArray[numpy.uint32] | None = None
    frame: NDArray[numpy.float64] | None = None


class Water(msgspec.Struct, frozen=True, eq=False):
    """Water at each place, for rain of unit depth on open ground.

    - `runoff`: Meters of ground that shed through it, to the right and down
    - `arriving`: Depth that lands from the sky or from an edge above
    - `unsheltered`: Depth the same face takes with nothing around it, 0 where it turns away from the rain
    - `splash`: Depth thrown there by drops landing nearby
    """

    runoff: NDArray[numpy.float32]
    arriving: NDArray[numpy.float32]
    unsheltered: NDArray[numpy.float32]
    splash: NDArray[numpy.float32]


class LineReadings(msgspec.Struct, frozen=True, eq=False):
    """Nearest line to each place. `distances` and `heights` hold the largest number and `numbers` holds `EVERY` where none is within reach.

    - `distances`: Meters to the middle of the line
    - `heights`: Meters above that place against gravity
    - `strokes`: Meters from the start of the line, 1 to its left seen from outside and -1 to its right, width and pressure
    """

    distances: NDArray[numpy.float32]
    heights: NDArray[numpy.float32]
    strokes: NDArray[numpy.float32]
    numbers: NDArray[numpy.uint32]


# --- [HELD]


class MeshLines(msgspec.Struct, frozen=True, eq=False):
    """Edges found on a body or strokes drawn over it."""

    library: NativeLibrary[None]
    native: Handle


class MeshPlaces(msgspec.Struct, frozen=True, eq=False):
    """Places to measure, the sites of a scene or the texels of an atlas. Each plane read from them opens with the rows and columns of `shape`.

    Texels are measured only where values change, joined between, and never across a crease or seam. `error` is the greatest one of a value there.
    """

    library: NativeLibrary[None]
    shape: tuple[int, ...]
    stated: Mapping[str, object]

    # --- [FRAMES]

    def sites(self, *, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Reads the `SITE` under each and its chart from 1, 0 where none lies and for the sites of a scene.

        Returns:
            Sites, and charts whose number holds the top bit where the picture lies mirrored over the shape, seen from outside, which a mirrored placement turns over.
            A texel past a border has the site the surface goes on at and the number of the chart it lies past, with a coverage of -1 where no chart covers any of it.
        """
        sites, charts = _records(self.shape, SITE), numpy.empty(self.shape, numpy.uint32)
        return self._read((sites, charts), progress, sites=sites, charts=charts)

    def position_sites(self, *, space: Space = Space.SCENE, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Places them as `positions` does and reads what `sites` does, in one pass."""
        places, sites, charts = numpy.empty((*self.shape, 4), numpy.float32), _records(self.shape, SITE), numpy.empty(self.shape, numpy.uint32)
        return self._read((places, sites, charts), progress, space=space, sites=sites, charts=charts, positions=places)

    def positions(self, *, space: Space = Space.SCENE, progress: Progress | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Places them in meters, coverage in the fourth lane, less than 0 past the border of a chart."""
        places = numpy.empty((*self.shape, 4), numpy.float32)
        return self._read(places, progress, space=space, positions=places)

    def frames(self, *, space: Space = Space.SCENE, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Reads the unit normal of each with coverage in the fourth lane, and the unit tangent along rising u with the sign of its bitangent."""
        normals, tangents = numpy.empty((*self.shape, 4), numpy.float32), numpy.empty((*self.shape, 4), numpy.float32)
        return self._read((normals, tangents), progress, space=space, normals=normals, tangents=tangents)

    def facing(self, *, up: tuple[float, float, float] = (0.0, 0.0, 1.0), progress: Progress | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Measures unit gravity to the right and down the raster, then the outward normal against up, with coverage in the fourth lane."""
        facings = numpy.empty((*self.shape, 4), numpy.float32)
        return self._read(facings, progress, up=up, facings=facings)

    def parts(self, *, progress: Progress | None = None) -> Outcome[NDArray[numpy.uint32]]:
        """Names the part under each, the same while other parts change."""
        parts = numpy.empty(self.shape, numpy.uint32)
        return self._read(parts, progress, parts=parts)

    # --- [MEASURES]

    def curvature(self, radii: Sequence[float], /, *, error: float = 0.02, progress: Progress | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Measures the largest and smallest curvature in 1/m within each radius, one plane for each, positive on crests. It holds for every placement."""
        found = numpy.empty((len(radii), *self.shape, 2), numpy.float32)
        return self._bent(found, radii, progress, error=error, space=Space.SCENE, convexities=found, directions=None)

    def curvature_directions(self, radii: Sequence[float], /, *, space: Space = Space.SCENE, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures the curvatures at every texel by itself, as directions cannot be joined between them.

        Returns:
            Both curvatures, and the unit direction of the largest, one plane for each radius.
        """
        found, ways = (numpy.empty((len(radii), *self.shape, lanes), numpy.float32) for lanes in (2, 3))
        return self._bent((found, ways), radii, progress, error=1.0, space=space, convexities=found, directions=ways)

    def openness(self, asked: Openness, /, *, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures how far the directions asked for are open.

        Returns:
            Mean open direction with the open share in the fourth lane, and what arrives against a surface facing `toward` in the open.
        """
        directions, received = numpy.empty((*self.shape, 4), numpy.float32), numpy.empty(self.shape, numpy.float32)
        return self._measured("mesh_openness_measure", (directions, received), progress, openness=msgspec.structs.asdict(asked), open=directions, received=received)

    def thickness(self, *, spread: float = 0.5, reach: float = 0.0, error: float = 0.05, progress: Progress | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Measures the meters of its own body behind each, 0 where it has no far side. It holds for every placement."""
        depths = numpy.empty(self.shape, numpy.float32)
        return self._measured("mesh_thickness_measure", depths, progress, thickness={"spread": spread, "reach": reach, "error": error}, depths=depths, ends=None)

    def thickness_sites(self, *, spread: float = 0.5, reach: float = 0.0, error: float = 0.05, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.void]]]:
        """Measures the thickness at every texel by itself, as sites cannot be joined between them.

        Returns:
            Meters, and the `SITE` the shortest way out ends at, body `EVERY` where none was found.
        """
        depths, ends = numpy.empty(self.shape, numpy.float32), _records(self.shape, SITE)
        return self._measured("mesh_thickness_measure", (depths, ends), progress, thickness={"spread": spread, "reach": reach, "error": error}, depths=depths, ends=ends)

    def water(self, drainage: "MeshDrainage", /, *, error: float = 0.005, progress: Progress | None = None) -> Outcome[Water]:
        """Reads the water, `error` that of the splash as a depth."""
        made = Water(numpy.empty((*self.shape, 2), numpy.float32), *(numpy.empty(self.shape, numpy.float32) for _ in range(3)))
        return self._measured("mesh_drainage_measure", made, progress, drainage.native, error=error, **msgspec.structs.asdict(made))

    def lines(self, lines: MeshLines, /, *, reach: float = math.inf, up: tuple[float, float, float] = (0.0, 0.0, 1.0), progress: Progress | None = None) -> Outcome[LineReadings]:
        """Reads the nearest line to each, exact at every texel."""
        distances, heights = numpy.empty(self.shape, numpy.float32), numpy.empty(self.shape, numpy.float32)
        made = LineReadings(distances, heights, numpy.empty((*self.shape, 4), numpy.float32), numpy.empty(self.shape, numpy.uint32))
        return self._measured("mesh_lines_measure", made, progress, lines.native, reach=reach, up=up, **msgspec.structs.asdict(made))

    # --- [RESULTS]

    def _read[T](self, made: T, progress: Progress | None, /, **stated: object) -> Outcome[T]:
        nothing = dict.fromkeys(("sites", "charts", "positions", "normals", "tangents", "facings", "parts"))
        return self._measured("mesh_sites_read", made, progress, **{"space": Space.SCENE, "up": (0.0, 0.0, 1.0), **nothing, **stated})

    def _bent[T](self, made: T, radii: Sequence[float], progress: Progress | None, /, **stated: object) -> Outcome[T]:
        return self._measured("mesh_curvature_measure", made, progress, radii=numpy.array(radii, numpy.float32), radius_count=len(radii), **stated)

    def _measured[T](self, function: str, made: T, progress: Progress | None, /, *held: Handle, **stated: object) -> Outcome[T]:
        return self.library.call(function, "places", *held, places=self.stated, **(progress or Progress()).members, **stated).map(lambda _: made)


class MeshAtlas(msgspec.Struct, frozen=True, eq=False):
    """One UV tile of a shape as a raster. `pitch` is what a texel spans in meters on the median of the covered area.

    Windows are left, top, width and height in texels, by default the whole tile, and planes run from the top row.
    """

    library: NativeLibrary[None]
    native: Handle
    shape: tuple[int, int]
    pitch: float

    def texels(self, window: tuple[int, int, int, int] | None = None, /, *, scene: "MeshScene | None" = None, body: int = 0, detail: float = 0.0) -> MeshPlaces:
        """Takes the texels of a window as places to measure.

        Args:
            window: Texels, which have the same value in every window.
            scene: Bodies around them. Without one the shape stands by itself, for what depends on nothing else, as its curvature and thickness.
            body: Placement in the scene that the atlas lays flat.
            detail: Width in meters of the smallest thing whose effect counts, 0 to go by the values alone.

        Returns:
            Places in the rows and columns of the window.
        """
        rectangle, shape = self._window(window)
        return MeshPlaces(self.library, shape, {"scene": None if scene is None else scene.native, "atlas": self.native, "window": rectangle, "body": body, "detail": detail})

    def continued(self, window: tuple[int, int, int, int] | None = None, /, *, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Finds, as `CONTINUATION` rows, the texel where the surface goes on for each one within the reach of the atlas past a border.

        Returns:
            Rows, their texels outside the raster on another tile, and a bit for each of the 8 neighbors that the texel there leads back to.
        """
        rectangle, (height, width) = self._window(window)
        rows, mutual, count = _records(height * width, CONTINUATION), numpy.empty(height * width, numpy.uint32), ctypes.c_size_t()
        read = self._measured("mesh_atlas_continue", count, progress, window=rectangle, continuations=rows, mutual=mutual, capacity=len(rows), count=count)
        return read.map(lambda found: (rows[: found.value].copy(), mutual[: found.value].copy()))

    # --- [CHANGES]

    def openness_changes(self, before: "MeshScene", after: "MeshScene", asked: Openness, /, *, body: int = 0, progress: Progress | None = None) -> Outcome[NDArray[numpy.void]]:
        """Lists the `WINDOW` rows to measure again in `after`, as bodies that differ between the scenes can change nothing beyond the error elsewhere."""
        return self._changes("mesh_openness_changes_find", progress, before=before.native, after=after.native, body=body, openness=msgspec.structs.asdict(asked))

    def water_changes(self, before: "MeshDrainage", after: "MeshDrainage", /, *, body: int = 0, progress: Progress | None = None) -> Outcome[NDArray[numpy.void]]:
        """Lists the `WINDOW` rows in which the water on a body differs between two drainages."""
        return self._changes("mesh_drainage_changes_find", progress, before=before.native, after=after.native, body=body)

    # --- [RESULTS]

    def _changes(self, function: str, progress: Progress | None, /, **given: object) -> Outcome[NDArray[numpy.void]]:
        def read(capacity: int, /) -> Outcome[NDArray[numpy.void]]:
            windows, count = _records(capacity, WINDOW), ctypes.c_size_t()
            found = self._measured(function, count, progress, **given, windows=windows, capacity=capacity, count=count)
            return found.bind(lambda size: read(size.value) if size.value > capacity else Ok(windows[: size.value].copy()))

        return read(max(self.shape))

    def _measured[T](self, function: str, made: T, progress: Progress | None, /, **given: object) -> Outcome[T]:
        return self.library.call(function, "atlas", self.native, **(progress or Progress()).members, **given).map(lambda _: made)

    def _window(self, window: tuple[int, int, int, int] | None, /) -> tuple[Mapping[str, int], tuple[int, int]]:
        rows, columns = self.shape
        left, top, width, height = window or (0, 0, columns, rows)
        return {"x": left, "y": top, "width": width, "height": height}, (height, width)


class MeshShape(msgspec.Struct, frozen=True, eq=False):
    """A mesh prepared once to be measured in any number of scenes, copied from its arrays. Equal meshes share one preparation. `triangles` counts them."""

    library: NativeLibrary[None]
    native: Handle
    triangles: int

    @classmethod
    def of(cls, bodies: Sequence[MeshBody], /, *, progress: Progress | None = None, library: Path | None = None) -> Outcome[tuple[Self, ...]]:
        """Prepares the meshes side by side.

        Returns:
            Shapes in the order of `bodies`, or a fault naming the mesh refused.
        """

        def prepared(native: NativeLibrary[None], /) -> Outcome[tuple[Self, ...]]:
            handles, refused = (ctypes.POINTER(native.records.types.structure("mesh_shape")) * len(bodies))(), ctypes.c_size_t(len(bodies))
            rows = {"bodies": tuple(map(_body, bodies)), "count": len(bodies)}
            made = native.call("mesh_shapes_create", "meshes", **rows, **(progress or Progress()).members, refused=refused, shapes=handles)
            shapes = made.map(lambda _: tuple(cls(native, native.own("mesh_shape", handle), body.triangles.size // 3) for handle, body in zip(handles, bodies, strict=True)))
            return _refused(shapes, "mesh", refused.value, len(bodies))

        return _library(library or installed(SHIPPED.with_name("rasm-meshes.json")).with_suffix("")).bind(prepared)

    def edges(self, *, progress: Progress | None = None) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Reads the edges between places as `EDGE` rows, and for each triangle the three from each corner to the next.

        Returns:
            Edges, whose ends are the first vertices of those that share a place and whose second face is `EVERY` on a free border, and three edges a triangle.
        """
        edges, sides, count = ctypes.POINTER(self.library.records.types.structure("mesh_edge"))(), ctypes.POINTER(ctypes.c_uint32)(), ctypes.c_size_t()
        read = self.library.call("mesh_shape_edges_read", "edges", self.native, **(progress or Progress()).members, edges=edges, count=count, sides=sides)
        return read.map(lambda _: (_copied(edges, count.value, EDGE), _copied(sides, 3 * self.triangles, numpy.uint32).reshape(-1, 3)))

    def tiles(self, *, slot: int = EVERY) -> Outcome[tuple[tuple[float, float], ...]]:
        """Lists the lower left corners of the UV tiles the mapping of a material slot covers."""
        count = ctypes.c_size_t()

        def read(capacity: int, /) -> Outcome[NDArray[numpy.float32]]:
            corners = numpy.empty((capacity, 2), numpy.float32)
            return self.library.call("mesh_shape_tiles_read", "tiles", self.native, slot=slot, corners=corners, capacity=capacity, count=count).map(lambda _: corners)

        return read(0).bind(lambda _: read(count.value)).map(lambda corners: tuple((float(u), float(v)) for u, v in corners))

    def atlas(self, shape: tuple[int, int], /, *, slot: int = EVERY, corner: tuple[float, float] = (0.0, 0.0), reach: int = 0, progress: Progress | None = None) -> Outcome[MeshAtlas]:
        """Lays `shape` rows and columns over the UV tile whose lower left corner is `corner`, for the triangles of one material slot or all.

        Returns:
            Atlas whose planes go on past the border of a chart for `reach` texels, to where the surface goes on.
        """
        rows, columns = shape
        raster, pitch = {"slot": slot, "corner": corner, "width": columns, "height": rows, "reach": reach}, ctypes.c_float()
        made = self.library.create("mesh_atlas_create", "atlas", self.native, raster=raster, **(progress or Progress()).members, pitch=pitch)
        return made.map(lambda handle: MeshAtlas(self.library, handle, shape, pitch.value))


class MeshPlacement(msgspec.Struct, frozen=True, eq=False):
    """A shape in a scene. `frame` turns, mirrors and moves it without stretch, and `identity` tells it from others of the same shape.

    A body that only `shelters`, as the leaves of a tree, has no water followed over it.
    """

    shape: MeshShape
    frame: NDArray[numpy.float64] | None = None
    identity: int = 0
    shelters: bool = False


class MeshDrainage(msgspec.Struct, frozen=True, eq=False):
    """Rain followed over every body of a scene. Any tile of any body reads it."""

    library: NativeLibrary[None]
    native: Handle


class MeshScene(msgspec.Struct, frozen=True, eq=False):
    """A measured body and the bodies that shelter it, shed water onto it or touch it. Moving one needs only a new scene of the same shapes."""

    library: NativeLibrary[None]
    native: Handle

    @classmethod
    def of(cls, placements: Sequence[MeshPlacement], /, *, progress: Progress | None = None) -> Outcome[Self]:
        """Places the shapes. Their order numbers them in every site and reading.

        Returns:
            Scene, or a fault naming the placement refused.
        """
        if not placements:
            return Error(Fault.of(Reason.ABSENT, "scene", member="placements"))
        library, refused = placements[0].shape.library, ctypes.c_size_t(len(placements))
        rows = tuple({"shape": held.shape.native, "frame": _frame(held.frame), "identity": held.identity, "shelters": int(held.shelters)} for held in placements)
        made = library.create("mesh_scene_create", "scene", placements=rows, count=len(rows), **(progress or Progress()).members, refused=refused)
        return _refused(made.map(lambda handle: cls(library, handle)), "placement", refused.value, len(placements))

    # --- [SITES]

    def found(
        self, points: NDArray[numpy.float32], /, *, body: int = EVERY, besides: int = EVERY, reach: float = math.inf, progress: Progress | None = None
    ) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.float32]]]:
        """Finds the nearest `SITE` to each point of the scene, on one body, on any, or on any `besides` one.

        Returns:
            Sites with their distances in meters, body `EVERY` and the largest number where none is within `reach`.
        """
        places = _packed(points, numpy.float32).reshape(-1, 3)
        sites, distances = _records(len(places), SITE), numpy.empty(len(places), numpy.float32)
        stated = {"points": places, "count": len(places), "body": body, "except": besides, "reach": reach}
        return self.library.call("mesh_sites_find", "points", self.native, **stated, **(progress or Progress()).members, sites=sites, distances=distances).map(lambda _: (sites, distances))

    def at(self, sites: NDArray[numpy.void], /) -> MeshPlaces:
        """Takes sites of the scene as places to measure."""
        places = _packed(sites, SITE)
        return MeshPlaces(self.library, sites.shape, {"scene": self.native, "sites": places, "count": places.size})

    # --- [WATER]

    def drainage(self, rain: Rain, /, *, before: MeshDrainage | None = None, progress: Progress | None = None) -> Outcome[MeshDrainage]:
        """Follows rain down every body, along valleys and from one to the next, until it falls off, soaks in or stands.

        Returns:
            Drainage every tile of every body reads, its arrival of rain taken over from `before` wherever no changed body stands in the way.
        """
        stated = {"rain": msgspec.structs.asdict(rain), "before": None if before is None else before.native, **(progress or Progress()).members}
        return self.library.create("mesh_drainage_create", "rain", self.native, **stated).map(lambda handle: MeshDrainage(self.library, handle))

    # --- [LINES]

    def edges(self, kind: EdgeKind, /, *, body: int = 0, crease: float = 0.35, gap: float = 0.001, progress: Progress | None = None) -> Outcome[MeshLines]:
        """Finds the edges of one kind on a body, `crease` the least turn between faces and `gap` the greatest distance between bodies that touch."""
        search = {"body": body, "kind": kind, "crease": crease, "gap": gap}
        return self.library.create("mesh_lines_find", "edges", self.native, search=search, **(progress or Progress()).members).map(lambda handle: MeshLines(self.library, handle))

    def strokes(self, strokes: Iterable[Stroke], /) -> Outcome[MeshLines]:
        """Takes drawn curves, painted strokes and dabs, or a datum such as the ground line."""
        points = ((_packed(stroke.points, numpy.float32).reshape(-1, 5), stroke.closed) for stroke in strokes)
        rows = tuple({"points": held, "count": len(held), "closed": int(closed)} for held, closed in points)
        return self.library.create("mesh_lines_create", "strokes", lines=rows, count=len(rows)).map(lambda handle: MeshLines(self.library, handle))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _library(path: Path, /) -> Outcome[NativeLibrary[None]]:
    return NativeLibrary[None].open(None, path=path)


def _refused[T](outcome: Outcome[T], kind: str, index: int, count: int, /) -> Outcome[T]:
    """Names the row a library refused where it points to one."""
    return outcome.map_error(lambda faults: Fault.of(faults[0].reason, f"{kind} {index}", faults[0].cause)) if index < count else outcome


def _records(shape: int | tuple[int, ...], kind: "numpy.typing.DTypeLike", /) -> NDArray[numpy.void]:
    return numpy.empty(shape, kind)


def _copied(rows: "ctypes._Pointer[ctypes.Structure] | ctypes._Pointer[ctypes.c_uint32]", count: int, kind: "numpy.typing.DTypeLike", /) -> NDArray[Any]:
    return numpy.frombuffer(ctypes.string_at(rows, count * numpy.dtype(kind).itemsize), kind) if count else numpy.empty(0, kind)


def _packed(values: "NDArray[numpy.generic]", kind: "numpy.typing.DTypeLike", /) -> "NDArray[numpy.generic]":
    return numpy.require(values, dtype=kind, requirements=("C", "A"))


def _frame(matrix: NDArray[numpy.float64] | None, /) -> Mapping[str, tuple[float, ...]]:
    """States the three axes and the origin."""
    rows = numpy.asarray(numpy.eye(4) if matrix is None else matrix, numpy.float32)[:3, :4].T
    return {name: tuple(row) for name, row in zip(("x", "y", "z", "origin"), rows.tolist(), strict=True)}


def _body(body: MeshBody, /) -> Mapping[str, object]:
    """States a mesh with each array packed as its rows lie."""
    kinds = {"positions": numpy.float32, "triangles": numpy.uint32, "normals": numpy.float32, "coordinates": numpy.float32, "slots": numpy.uint32, "parts": numpy.uint32}
    arrays = {name: None if (values := getattr(body, name)) is None else _packed(values, kind) for name, kind in kinds.items()}
    return {**arrays, "vertex_count": body.positions.size // 3, "triangle_count": body.triangles.size // 3, "frame": _frame(body.frame)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "CONTINUATION",
    "EDGE",
    "EVERY",
    "SITE",
    "WINDOW",
    "EdgeKind",
    "LineReadings",
    "MeshAtlas",
    "MeshBody",
    "MeshDrainage",
    "MeshLines",
    "MeshPlacement",
    "MeshPlaces",
    "MeshScene",
    "MeshShape",
    "Openness",
    "Rain",
    "Space",
    "Stroke",
    "Water",
]
