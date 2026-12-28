"""Shelter, curvature, thickness, edges, contact and drainage of triangle meshes, in meters."""

from collections.abc import Iterable, Mapping, Sequence
import ctypes
from enum import IntEnum
from functools import cache
import math
from pathlib import Path
from typing import Final, Self

from expression import Error
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.library import Handle, NativeLibrary, Progress
from rasm.bindings.listing import NativeType
from rasm.records.faults import Fault, Outcome, Reason
from rasm.textures.materials.listing import SHIPPED

# --- [VALUES] ---------------------------------------------------------------------------

EVERY: Final = 0xFFFF_FFFF
SITE: Final = numpy.dtype([("body", "u4"), ("triangle", "u4"), ("weights", "f4", 2), ("coverage", "f4")])
EDGE: Final = numpy.dtype([("ends", "u4", 2), ("faces", "u4", 2)])
READING: Final = numpy.dtype([("distance", "f4"), ("height", "f4"), ("along", "f4"), ("side", "f4"), ("width", "f4"), ("pressure", "f4"), ("line", "u4")])
CONTINUATION: Final = numpy.dtype([("at", "u4", 2), ("texel", "f4", 2), ("right", "f4", 2), ("down", "f4", 2)])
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
    - `splash`: Depth thrown there by drops landing nearby
    """

    runoff: NDArray[numpy.float32]
    arriving: NDArray[numpy.float32]
    splash: NDArray[numpy.float32]


class LinePlanes(msgspec.Struct, frozen=True, eq=False):
    """Nearest line under each texel. `distances` and `heights` hold the largest number and `lines` holds `EVERY` where none is within reach.

    - `heights`: Meters above the nearest place of the line against gravity
    - `strokes`: Meters from the start of the line, side, width and pressure
    """

    distances: NDArray[numpy.float32]
    heights: NDArray[numpy.float32]
    strokes: NDArray[numpy.float32]
    lines: NDArray[numpy.uint32]


# --- [HELD]


class MeshLines(msgspec.Struct, frozen=True, eq=False):
    """Edges found on a body or strokes drawn over it."""

    library: NativeLibrary[None]
    native: Handle


class MeshAtlas(msgspec.Struct, frozen=True, eq=False):
    """One UV tile of a shape as a raster. `pitch` is what a texel spans in meters on the median of the covered area.

    Windows are left, top, width and height in texels, by default the whole tile. Planes run from the top row, are measured only where they change and
    stop at creases and seams. `detail` is the width in meters of the smallest thing whose effect counts, 0 to go by the values alone.
    """

    library: NativeLibrary[None]
    native: Handle
    shape: tuple[int, int]
    pitch: float

    def sites(self, window: tuple[int, int, int, int] | None = None, /, *, body: int = 0) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Reads the `SITE` on one body of the shape under each texel, and its chart from 1, 0 where none lies.

        Returns:
            Sites, and charts whose number holds the top bit where the picture lies mirrored over the shape, seen from outside.
            A texel past a border has the site the surface goes on at, with a coverage of -1, and the number of the chart it lies past.
        """
        rectangle, shape = self._window(window)
        sites, charts = _records(shape, SITE), numpy.empty(shape, numpy.uint32)
        return self._measured("mesh_atlas_sites_read", (sites, charts), window=rectangle, body=body, sites=sites, charts=charts)

    def continued(self, window: tuple[int, int, int, int] | None = None, /) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Finds, as `CONTINUATION` rows, the texel where the surface goes on for each one within the reach of the atlas past a border.

        Returns:
            Rows, their texels outside the raster on another tile, and a bit for each of the 8 neighbors that the texel there leads back to.
        """
        rectangle, (height, width) = self._window(window)
        rows, mutual, count = _records(height * width, CONTINUATION), numpy.empty(height * width, numpy.uint32), ctypes.c_size_t()
        read = self._measured("mesh_atlas_continue", count, window=rectangle, continuations=rows, mutual=mutual, capacity=len(rows), count=count)
        return read.map(lambda found: (rows[: found.value].copy(), mutual[: found.value].copy()))

    # --- [SHAPE]

    def curvature(
        self, radii: Sequence[float], window: tuple[int, int, int, int] | None = None, /, *, error: float = 0.02, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[NDArray[numpy.float32]]:
        """Measures the largest and smallest curvature in 1/m within each radius, one plane for each, positive on crests. It holds for every placement."""
        rectangle, shape = self._window(window)
        sizes = numpy.array(radii, numpy.float32)
        found = numpy.empty((len(sizes), *shape, 2), numpy.float32)
        return self._measured(
            "mesh_atlas_curvature_measure", found, **(progress or Progress()).members, window=rectangle, radii=sizes, radius_count=len(sizes), error=error, detail=detail, convexities=found
        )

    def thickness(
        self, window: tuple[int, int, int, int] | None = None, /, *, spread: float = 0.5, reach: float = 0.0, error: float = 0.05, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[NDArray[numpy.float32]]:
        """Measures the meters of body behind each texel, 0 where it has no far side. It holds for every placement."""
        rectangle, shape = self._window(window)
        depths, asked = numpy.empty(shape, numpy.float32), {"spread": spread, "reach": reach, "error": error}
        return self._measured("mesh_atlas_thickness_measure", depths, **(progress or Progress()).members, window=rectangle, thickness=asked, detail=detail, depths=depths)

    # --- [SURROUNDINGS]

    def openness(
        self, scene: "MeshScene", asked: Openness, window: tuple[int, int, int, int] | None = None, /, *, body: int = 0, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures how far the directions asked for are open.

        Returns:
            Mean open direction with the open share in the fourth lane, and what arrives against a surface facing `toward` in the open.
        """
        rectangle, shape = self._window(window)
        directions, received = numpy.empty((*shape, 4), numpy.float32), numpy.empty(shape, numpy.float32)
        stated = {"scene": scene.native, "body": body, "window": rectangle, "openness": msgspec.structs.asdict(asked), "detail": detail}
        return self._measured("mesh_atlas_openness_measure", (directions, received), **(progress or Progress()).members, **stated, open=directions, received=received)

    def lines(
        self,
        scene: "MeshScene",
        lines: MeshLines,
        window: tuple[int, int, int, int] | None = None,
        /,
        *,
        body: int = 0,
        reach: float = math.inf,
        up: tuple[float, float, float] = (0.0, 0.0, 1.0),
        progress: Progress | None = None,
    ) -> Outcome[LinePlanes]:
        """Reads the nearest line under each texel, exact at each of them."""
        rectangle, shape = self._window(window)
        made = LinePlanes(numpy.empty(shape, numpy.float32), numpy.empty(shape, numpy.float32), numpy.empty((*shape, 4), numpy.float32), numpy.empty(shape, numpy.uint32))
        stated = {"scene": scene.native, "body": body, "window": rectangle, "lines": lines.native, "reach": reach, "up": up}
        return self._measured("mesh_atlas_lines_measure", made, **(progress or Progress()).members, **stated, planes=msgspec.structs.asdict(made))

    def water(
        self, drainage: "MeshDrainage", window: tuple[int, int, int, int] | None = None, /, *, body: int = 0, error: float = 0.005, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[Water]:
        """Reads the water on a body under each texel, `error` the greatest error of the splash as a depth."""
        rectangle, shape = self._window(window)
        made = _water(shape)
        stated = {"drainage": drainage.native, "body": body, "window": rectangle, "error": error, "detail": detail}
        return self._measured("mesh_atlas_drainage_measure", made, **(progress or Progress()).members, **stated, **msgspec.structs.asdict(made))

    # --- [CHANGES]

    def openness_changes(self, before: "MeshScene", after: "MeshScene", asked: Openness, /, *, body: int = 0) -> Outcome[NDArray[numpy.void]]:
        """Lists the `WINDOW` rows to measure again in `after`, as bodies that differ between the scenes can change nothing beyond the error elsewhere."""
        return self._changes("mesh_openness_changes_find", before=before.native, after=after.native, body=body, openness=msgspec.structs.asdict(asked))

    def water_changes(self, before: "MeshDrainage", after: "MeshDrainage", /, *, body: int = 0) -> Outcome[NDArray[numpy.void]]:
        """Lists the `WINDOW` rows in which the water on a body differs between two drainages."""
        return self._changes("mesh_drainage_changes_find", before=before.native, after=after.native, body=body)

    # --- [RESULTS]

    def _changes(self, function: str, /, **given: object) -> Outcome[NDArray[numpy.void]]:
        rows, columns = self.shape
        windows, count = _records(((rows + 127) // 128) * ((columns + 127) // 128), WINDOW), ctypes.c_size_t()
        return self._measured(function, count, **given, windows=windows, capacity=len(windows), count=count).map(lambda found: windows[: found.value].copy())

    def _measured[T](self, function: str, made: T, /, **given: object) -> Outcome[T]:
        return self.library.call(function, "atlas", self.native, **given).map(lambda _: made)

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
            handles, refused = (native.records.types.native(NativeType(type="mesh_shape", pointer=1)) * len(bodies))(), ctypes.c_size_t(len(bodies))
            rows = {"bodies": tuple(map(_body, bodies)), "count": len(bodies)}
            made = native.call("mesh_shapes_create", "meshes", **rows, **(progress or Progress()).members, refused=refused, shapes=handles)
            shapes = made.map(lambda _: tuple(cls(native, native.own("mesh_shape", handle), body.triangles.size // 3) for handle, body in zip(handles, bodies, strict=True)))
            return _refused(shapes, "mesh", refused.value, len(bodies))

        return _library(library or SHIPPED.with_name("meshes")).bind(prepared)

    def edges(self) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Reads the edges between places as `EDGE` rows, and for each triangle the three from each corner to the next.

        Returns:
            Edges, whose ends are the first vertices of those that share a place and whose second face is `EVERY` on a free border, and three edges a triangle.
        """
        native, count = self.library.records.types.native, ctypes.c_size_t()
        edges, sides = (native(NativeType(type=kind, pointer=1))() for kind in ("mesh_edge", "uint32_t"))
        read = self.library.call("mesh_shape_edges_read", "edges", self.native, edges=edges, count=count, sides=sides)
        return read.map(lambda _: (_copied(edges, count.value, EDGE), _copied(sides, 3 * self.triangles, numpy.dtype(numpy.uint32)).reshape(-1, 3)))

    def tiles(self, *, slot: int = EVERY) -> Outcome[tuple[tuple[float, float], ...]]:
        """Lists the lower left corners of the UV tiles the mapping of a material slot covers."""
        count = ctypes.c_size_t()

        def read(capacity: int, /) -> Outcome[NDArray[numpy.float32]]:
            corners = numpy.empty((capacity, 2), numpy.float32)
            return self.library.call("mesh_shape_tiles_read", "tiles", self.native, slot=slot, corners=corners, capacity=capacity, count=count).map(lambda _: corners)

        return read(0).bind(lambda _: read(count.value)).map(lambda corners: tuple((float(u), float(v)) for u, v in corners))

    def atlas(self, shape: tuple[int, int], /, *, slot: int = EVERY, corner: tuple[float, float] = (0.0, 0.0), reach: int = 0) -> Outcome[MeshAtlas]:
        """Lays `shape` rows and columns over the UV tile whose lower left corner is `corner`, for the triangles of one material slot or all.

        Returns:
            Atlas whose planes go on past the border of a chart for `reach` texels, to where the surface goes on.
        """
        rows, columns = shape
        raster, pitch = {"slot": slot, "corner": corner, "width": columns, "height": rows, "reach": reach}, ctypes.c_float()
        made = self.library.create("mesh_atlas_create", "atlas", self.native, raster=raster, pitch=pitch)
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

    def found(self, points: NDArray[numpy.float32], /, *, body: int = EVERY, besides: int = EVERY, reach: float = math.inf) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.float32]]]:
        """Finds the nearest `SITE` to each point of the scene, on one body, on any, or on any `besides` one.

        Returns:
            Sites with their distances in meters, body `EVERY` and the largest number where none is within `reach`.
        """
        places = _packed(points, numpy.float32).reshape(-1, 3)
        sites, distances = _records(len(places), SITE), numpy.empty(len(places), numpy.float32)
        stated = {"points": places, "count": len(places), "body": body, "except": besides, "reach": reach}
        return self.library.call("mesh_sites_find", "points", self.native, **stated, sites=sites, distances=distances).map(lambda _: (sites, distances))

    def positions(self, sites: NDArray[numpy.void], /, *, space: Space = Space.SCENE) -> Outcome[NDArray[numpy.float32]]:
        """Places the sites in meters, coverage in the fourth lane, less than 0 past the border of a chart."""
        places = numpy.empty((*sites.shape, 4), numpy.float32)
        return self._read(sites, space, places, positions=places)

    def frames(self, sites: NDArray[numpy.void], /, *, space: Space = Space.SCENE) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Reads the unit normal at each site with coverage in the fourth lane, and the unit tangent along rising u with the sign of its bitangent."""
        normals, tangents = numpy.empty((*sites.shape, 4), numpy.float32), numpy.empty((*sites.shape, 4), numpy.float32)
        return self._read(sites, space, (normals, tangents), normals=normals, tangents=tangents)

    def parts(self, sites: NDArray[numpy.void], /) -> Outcome[NDArray[numpy.uint32]]:
        """Names the part under each site, the same while other parts change."""
        parts = numpy.empty(sites.shape, numpy.uint32)
        return self._read(sites, Space.SCENE, parts, parts=parts)

    def facing(self, sites: NDArray[numpy.void], /, *, up: tuple[float, float, float] = (0.0, 0.0, 1.0)) -> Outcome[NDArray[numpy.float32]]:
        """Measures unit gravity to the right and down the raster, then the outward normal against up, with coverage in the fourth lane."""
        facings = numpy.empty((*sites.shape, 4), numpy.float32)
        return self._measured("mesh_sites_face", sites, facings, up=up, facings=facings)

    # --- [MEASURES]

    def curvature(self, sites: NDArray[numpy.void], radii: Sequence[float], /, *, space: Space = Space.SCENE) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures the largest and smallest curvature in 1/m within each radius, positive on crests.

        Returns:
            Both curvatures, and the unit direction of the largest, one plane for each radius.
        """
        sizes = numpy.array(radii, numpy.float32)
        found, ways = (numpy.empty((len(sizes), *sites.shape, lanes), numpy.float32) for lanes in (2, 3))
        return self._measured("mesh_curvature_measure", sites, (found, ways), radii=sizes, radius_count=len(sizes), space=space, convexities=found, directions=ways)

    def openness(self, sites: NDArray[numpy.void], asked: Openness, /) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures at each site how far the directions asked for are open.

        Returns:
            Mean open direction with the open share in the fourth lane, and what arrives against a surface facing `toward` in the open.
        """
        directions, received = numpy.empty((*sites.shape, 4), numpy.float32), numpy.empty(sites.shape, numpy.float32)
        return self._measured("mesh_openness_measure", sites, (directions, received), openness=msgspec.structs.asdict(asked), open=directions, received=received)

    def thickness(self, sites: NDArray[numpy.void], /, *, spread: float = 0.5, reach: float = 0.0, error: float = 0.05) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.void]]]:
        """Measures the meters of its own body behind each site, 0 where it has no far side.

        Returns:
            Meters, and the `SITE` the shortest way out ends at, body `EVERY` where none was found.
        """
        depths, ends = numpy.empty(sites.shape, numpy.float32), _records(sites.shape, SITE)
        return self._measured("mesh_thickness_measure", sites, (depths, ends), thickness={"spread": spread, "reach": reach, "error": error}, depths=depths, ends=ends)

    # --- [WATER]

    def drainage(self, rain: Rain, /, *, before: MeshDrainage | None = None, progress: Progress | None = None) -> Outcome[MeshDrainage]:
        """Follows rain down every body, along valleys and from one to the next, until it falls off, soaks in or stands.

        Returns:
            Drainage every tile of every body reads, its arrival of rain taken over from `before` wherever no changed body stands in the way.
        """
        stated = {"rain": msgspec.structs.asdict(rain), "before": None if before is None else before.native, **(progress or Progress()).members}
        return self.library.create("mesh_drainage_create", "rain", self.native, **stated).map(lambda handle: MeshDrainage(self.library, handle))

    def water(self, drainage: MeshDrainage, sites: NDArray[numpy.void], /) -> Outcome[Water]:
        """Reads the water at each site."""
        made, places = _water(sites.shape), _packed(sites, SITE)
        read = self.library.call("mesh_drainage_measure", "water", drainage.native, sites=places, count=places.size, **msgspec.structs.asdict(made))
        return read.map(lambda _: made)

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

    def nearest(self, lines: MeshLines, sites: NDArray[numpy.void], /, *, reach: float = math.inf, up: tuple[float, float, float] = (0.0, 0.0, 1.0)) -> Outcome[NDArray[numpy.void]]:
        """Reads the nearest line to each site as `READING` rows.

        Returns:
            Distance, and height against gravity, in meters. Both are the largest number and `line` is `EVERY` where none is within `reach`.
        """
        readings, places = _records(sites.shape, READING), _packed(sites, SITE)
        read = self.library.call("mesh_lines_measure", "lines", lines.native, scene=self.native, sites=places, count=places.size, reach=reach, up=up, readings=readings)
        return read.map(lambda _: readings)

    # --- [RESULTS]

    def _measured[T](self, function: str, sites: NDArray[numpy.void], made: T, /, **given: object) -> Outcome[T]:
        return self.library.call(function, "sites", self.native, sites=_packed(sites, SITE), count=sites.size, **given).map(lambda _: made)

    def _read[T](self, sites: NDArray[numpy.void], space: Space, made: T, /, **planes: object) -> Outcome[T]:
        return self._measured("mesh_sites_read", sites, made, space=space, **{**dict.fromkeys(("positions", "normals", "tangents", "parts")), **planes})


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _library(path: Path, /) -> Outcome[NativeLibrary[None]]:
    return NativeLibrary[None].open(path, None)


def _refused[T](outcome: Outcome[T], kind: str, index: int, count: int, /) -> Outcome[T]:
    """Names the row a library refused where it points to one."""
    return outcome.map_error(lambda faults: Fault.of(faults[0].reason, f"{kind} {index}", faults[0].cause)) if index < count else outcome


def _records(shape: int | tuple[int, ...], kind: "numpy.dtype[numpy.void]", /) -> NDArray[numpy.void]:
    return numpy.empty(shape, kind)


def _water(shape: tuple[int, ...], /) -> Water:
    return Water(numpy.empty((*shape, 2), numpy.float32), numpy.empty(shape, numpy.float32), numpy.empty(shape, numpy.float32))


def _copied[K: numpy.generic](rows: object, count: int, kind: "numpy.dtype[K]", /) -> NDArray[K]:
    return numpy.frombuffer(ctypes.string_at(rows, count * kind.itemsize), kind) if count else numpy.empty(0, kind)


def _packed(values: "NDArray[numpy.generic]", kind: "numpy.typing.DTypeLike", /) -> "NDArray[numpy.generic]":
    return numpy.require(values, dtype=kind, requirements=("C", "A"))


def _frame(matrix: NDArray[numpy.float64] | None, /) -> Mapping[str, tuple[float, ...]]:
    """States the three axes and the origin."""
    rows = numpy.asarray(numpy.eye(4) if matrix is None else matrix, numpy.float32)[:3, :4].T
    return {name: tuple(map(float, row)) for name, row in zip(("x", "y", "z", "origin"), rows, strict=True)}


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
    "READING",
    "SITE",
    "WINDOW",
    "EdgeKind",
    "LinePlanes",
    "MeshAtlas",
    "MeshBody",
    "MeshDrainage",
    "MeshLines",
    "MeshPlacement",
    "MeshScene",
    "MeshShape",
    "Openness",
    "Rain",
    "Space",
    "Stroke",
    "Water",
]
