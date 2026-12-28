"""Shelter, curvature, thickness, edges, contact and drainage of triangle meshes, in meters."""

from collections.abc import Callable, Iterable, Sequence
import ctypes
from enum import IntEnum
from functools import cache
import math
from pathlib import Path
import sys
from typing import Any, Final, Self
from weakref import finalize

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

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

# --- [NATIVE]


class _Vector(ctypes.Structure):
    _fields_ = (("x", ctypes.c_float), ("y", ctypes.c_float), ("z", ctypes.c_float))


class _Body(ctypes.Structure):
    _fields_ = (
        ("positions", ctypes.c_void_p),
        ("vertex_count", ctypes.c_size_t),
        ("triangles", ctypes.c_void_p),
        ("triangle_count", ctypes.c_size_t),
        ("normals", ctypes.c_void_p),
        ("coordinates", ctypes.c_void_p),
        ("slots", ctypes.c_void_p),
        ("parts", ctypes.c_void_p),
        ("frame", ctypes.c_void_p),
    )


class _Placement(ctypes.Structure):
    _fields_ = (("shape", ctypes.c_void_p), ("frame", ctypes.c_float * 12), ("identity", ctypes.c_uint32), ("shelters", ctypes.c_uint32))


class _Raster(ctypes.Structure):
    _fields_ = (("slot", ctypes.c_uint32), ("corner", ctypes.c_float * 2), ("width", ctypes.c_uint32), ("height", ctypes.c_uint32), ("reach", ctypes.c_uint32))


class _Openness(ctypes.Structure):
    _fields_ = (("toward", _Vector), ("spread", ctypes.c_float), ("reach", ctypes.c_float), ("error", ctypes.c_float), ("space", ctypes.c_uint32))


class _Thickness(ctypes.Structure):
    _fields_ = (("spread", ctypes.c_float), ("reach", ctypes.c_float), ("error", ctypes.c_float))


class _EdgeSearch(ctypes.Structure):
    _fields_ = (("body", ctypes.c_uint32), ("kind", ctypes.c_uint32), ("crease", ctypes.c_float), ("gap", ctypes.c_float))


class _Line(ctypes.Structure):
    _fields_ = (("points", ctypes.c_void_p), ("count", ctypes.c_size_t), ("closed", ctypes.c_uint32), ("reserved", ctypes.c_uint32))


class _Rain(ctypes.Structure):
    _fields_ = (
        ("up", _Vector),
        ("fall", _Vector),
        ("gusts", ctypes.c_float),
        ("spacing", ctypes.c_float),
        ("cling", ctypes.c_float),
        ("absorption", ctypes.c_float),
        ("splash", ctypes.c_float),
        ("rebound", ctypes.c_float),
    )


class _LinePlanes(ctypes.Structure):
    _fields_ = (("distances", ctypes.c_void_p), ("heights", ctypes.c_void_p), ("strokes", ctypes.c_void_p), ("lines", ctypes.c_void_p))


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


class Progress:
    """Share of a long call that is done, and the means to stop it from another thread."""

    def __init__(self) -> None:
        """Starts at nothing done."""
        self.cancelled = ctypes.c_uint32()
        self.done = ctypes.c_double()

    @property
    def share(self) -> float:
        """Share from 0 to 1."""
        return self.done.value

    def cancel(self) -> None:
        """Has the call return early with a fault."""
        self.cancelled.value = 1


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


class MeshLines(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """Edges found on a body or strokes drawn over it."""

    library: ctypes.CDLL
    handle: int


class MeshAtlas(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """One UV tile of a shape as a raster. `pitch` is what a texel spans in meters on the median of the covered area.

    Windows are left, top, width and height in texels, by default the whole tile. Planes run from the top row, are measured only where they change and
    stop at creases and seams. `detail` is the width in meters of the smallest thing whose effect counts, 0 to go by the values alone.
    """

    library: ctypes.CDLL
    handle: int
    shape: tuple[int, int]
    pitch: float

    def sites(self, window: tuple[int, int, int, int] | None = None, /, *, body: int = 0) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Reads the `SITE` on one body of the shape under each texel, and its chart from 1, 0 where none lies.

        Returns:
            Sites, and charts whose number holds the top bit where the picture lies mirrored over the shape, seen from outside.
            A texel past a border has the site the surface goes on at, with a coverage of -1, and the number of the chart it lies past.
        """
        rectangle, shape = self._window(window)
        sites, charts = numpy.empty(shape, SITE), numpy.empty(shape, numpy.uint32)
        return self._measured(self.library.mesh_atlas_sites_read(self.handle, rectangle, body, sites.ctypes, charts.ctypes), (sites, charts))

    def continued(self, window: tuple[int, int, int, int] | None = None, /) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Finds, as `CONTINUATION` rows, the texel where the surface goes on for each one within the reach of the atlas past a border.

        Returns:
            Rows, their texels outside the raster on another tile, and a bit for each of the 8 neighbors that the texel there leads back to.
        """
        rectangle, (height, width) = self._window(window)
        rows, mutual, count = numpy.empty(height * width, CONTINUATION), numpy.empty(height * width, numpy.uint32), ctypes.c_size_t()
        status = self.library.mesh_atlas_continue(self.handle, rectangle, rows.ctypes, mutual.ctypes, len(rows), ctypes.byref(count))
        return self._measured(status, count).map(lambda found: (rows[: found.value].copy(), mutual[: found.value].copy()))

    # --- [SHAPE]

    def curvature(
        self, radii: Sequence[float], window: tuple[int, int, int, int] | None = None, /, *, error: float = 0.02, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[NDArray[numpy.float32]]:
        """Measures the largest and smallest curvature in 1/m within each radius, one plane for each, positive on crests. It holds for every placement."""
        rectangle, shape = self._window(window)
        sizes = numpy.array(radii, numpy.float32)
        found = numpy.empty((len(sizes), *shape, 2), numpy.float32)
        return self._measured(self.library.mesh_atlas_curvature_measure(self.handle, rectangle, sizes.ctypes, len(sizes), error, detail, *_asked(progress), found.ctypes), found)

    def thickness(
        self, window: tuple[int, int, int, int] | None = None, /, *, spread: float = 0.5, reach: float = 0.0, error: float = 0.05, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[NDArray[numpy.float32]]:
        """Measures the meters of body behind each texel, 0 where it has no far side. It holds for every placement."""
        rectangle, shape = self._window(window)
        depths = numpy.empty(shape, numpy.float32)
        stated = _Thickness(spread, reach, error)
        return self._measured(self.library.mesh_atlas_thickness_measure(self.handle, rectangle, ctypes.byref(stated), detail, *_asked(progress), depths.ctypes), depths)

    # --- [SURROUNDINGS]

    def openness(
        self, scene: "MeshScene", asked: Openness, window: tuple[int, int, int, int] | None = None, /, *, body: int = 0, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures how far the directions asked for are open.

        Returns:
            Mean open direction with the open share in the fourth lane, and what arrives against a surface facing `toward` in the open.
        """
        rectangle, shape = self._window(window)
        planes = numpy.empty((*shape, 4), numpy.float32), numpy.empty(shape, numpy.float32)
        stated = _openness(asked)
        call = self.library.mesh_atlas_openness_measure
        return self._measured(call(self.handle, scene.handle, body, rectangle, ctypes.byref(stated), detail, *_asked(progress), planes[0].ctypes, planes[1].ctypes), planes)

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
        stated = _LinePlanes(*(plane.ctypes.data for plane in (made.distances, made.heights, made.strokes, made.lines)))
        call = self.library.mesh_atlas_lines_measure
        return self._measured(call(self.handle, scene.handle, body, rectangle, lines.handle, reach, _Vector(*up), *_asked(progress), ctypes.byref(stated)), made)

    def water(
        self, drainage: "MeshDrainage", window: tuple[int, int, int, int] | None = None, /, *, body: int = 0, error: float = 0.005, detail: float = 0.0, progress: Progress | None = None
    ) -> Outcome[Water]:
        """Reads the water on a body under each texel, `error` the greatest error of the splash as a depth."""
        rectangle, shape = self._window(window)
        made = _water(shape)
        call = self.library.mesh_atlas_drainage_measure
        planes = (made.runoff.ctypes, made.arriving.ctypes, made.splash.ctypes)
        return self._measured(call(self.handle, drainage.handle, body, rectangle, error, detail, *_asked(progress), *planes), made)

    # --- [CHANGES]

    def openness_changes(self, before: "MeshScene", after: "MeshScene", asked: Openness, /, *, body: int = 0) -> Outcome[NDArray[numpy.void]]:
        """Lists the `WINDOW` rows to measure again in `after`, as bodies that differ between the scenes can change nothing beyond the error elsewhere."""
        stated = _openness(asked)
        return self._changes(lambda *rows: self.library.mesh_openness_changes_find(self.handle, before.handle, after.handle, body, ctypes.byref(stated), *rows))

    def water_changes(self, before: "MeshDrainage", after: "MeshDrainage", /, *, body: int = 0) -> Outcome[NDArray[numpy.void]]:
        """Lists the `WINDOW` rows in which the water on a body differs between two drainages."""
        return self._changes(lambda *rows: self.library.mesh_drainage_changes_find(self.handle, before.handle, after.handle, body, *rows))

    # --- [RESULTS]

    def _changes(self, find: Callable[..., int], /) -> Outcome[NDArray[numpy.void]]:
        rows, columns = self.shape
        windows, count = numpy.empty(((rows + 127) // 128) * ((columns + 127) // 128), WINDOW), ctypes.c_size_t()
        return self._measured(find(windows.ctypes, len(windows), ctypes.byref(count)), count).map(lambda found: windows[: found.value].copy())

    def _measured[T](self, status: int, value: T, /) -> Outcome[T]:
        return _checked(self.library, "atlas", status).map(lambda _: value)

    def _window(self, window: tuple[int, int, int, int] | None, /) -> tuple[ctypes.Array[ctypes.c_uint32], tuple[int, int]]:
        rows, columns = self.shape
        left, top, width, height = window or (0, 0, columns, rows)
        return (ctypes.c_uint32 * 4)(left, top, width, height), (height, width)


class MeshShape(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """A mesh prepared once to be measured in any number of scenes, copied from its arrays. Equal meshes share one preparation. `triangles` counts them."""

    library: ctypes.CDLL
    handle: int
    triangles: int

    @classmethod
    def of(cls, bodies: Sequence[MeshBody], /, *, progress: Progress | None = None, library: Path | None = None) -> Outcome[tuple[Self, ...]]:
        """Prepares the meshes side by side.

        Returns:
            Shapes in the order of `bodies`, or a fault naming the mesh refused.
        """
        path = library or SHIPPED.with_name({"darwin": "lib{}.dylib", "win32": "{}.dll"}.get(sys.platform, "lib{}.so").format("meshes"))
        try:
            native = _library(path)
        except OSError as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        kept = tuple(map(_arrays, bodies))
        rows = (_Body * len(kept))(*(_row(arrays) for arrays in kept))
        handles, refused = (ctypes.c_void_p * len(kept))(), ctypes.c_size_t(len(kept))
        status = native.mesh_shapes_create(rows, len(rows), *_asked(progress), ctypes.byref(refused), handles)
        subject = f"mesh {refused.value}" if refused.value < len(kept) else "meshes"
        return _checked(native, subject, status).map(
            lambda _: tuple(_owned(cls(native, handle or 0, body.triangles.size // 3), native.mesh_shape_destroy) for handle, body in zip(handles, bodies, strict=True))
        )

    def edges(self) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.uint32]]]:
        """Reads the edges between places as `EDGE` rows, and for each triangle the three from each corner to the next.

        Returns:
            Edges, whose ends are the first vertices of those that share a place and whose second face is `EVERY` on a free border, and three edges a triangle.
        """
        edges, count, sides = ctypes.c_void_p(), ctypes.c_size_t(), ctypes.c_void_p()
        status = self.library.mesh_shape_edges_read(self.handle, ctypes.byref(edges), ctypes.byref(count), ctypes.byref(sides))
        return _checked(self.library, "edges", status).map(lambda _: (_copied(edges, count.value, EDGE), _copied(sides, 3 * self.triangles, numpy.dtype(numpy.uint32)).reshape(-1, 3)))

    def tiles(self, *, slot: int = EVERY) -> Outcome[tuple[tuple[float, float], ...]]:
        """Lists the lower left corners of the UV tiles the mapping of a material slot covers."""

        def read(capacity: int, /) -> Outcome[NDArray[numpy.float32]]:
            corners, count = numpy.empty((capacity, 2), numpy.float32), ctypes.c_size_t()
            status = self.library.mesh_shape_tiles_read(self.handle, slot, corners.ctypes, capacity, ctypes.byref(count))
            return _checked(self.library, "tiles", status).bind(lambda _: Ok(corners[: count.value]) if count.value <= capacity else read(count.value))

        return read(16).map(lambda corners: tuple((float(u), float(v)) for u, v in corners))

    def atlas(self, shape: tuple[int, int], /, *, slot: int = EVERY, corner: tuple[float, float] = (0.0, 0.0), reach: int = 0) -> Outcome[MeshAtlas]:
        """Lays `shape` rows and columns over the UV tile whose lower left corner is `corner`, for the triangles of one material slot or all.

        Returns:
            Atlas whose planes go on past the border of a chart for `reach` texels, to where the surface goes on.
        """
        rows, columns = shape
        raster = _Raster(slot, (ctypes.c_float * 2)(*corner), columns, rows, reach)
        handle, pitch = ctypes.c_void_p(), ctypes.c_float()
        status = self.library.mesh_atlas_create(self.handle, ctypes.byref(raster), ctypes.byref(pitch), ctypes.byref(handle))
        return _checked(self.library, "atlas", status).map(lambda _: _owned(MeshAtlas(self.library, handle.value or 0, shape, pitch.value), self.library.mesh_atlas_destroy))


class MeshPlacement(msgspec.Struct, frozen=True, eq=False):
    """A shape in a scene. `frame` turns, mirrors and moves it without stretch, and `identity` tells it from others of the same shape.

    A body that only `shelters`, as the leaves of a tree, has no water followed over it.
    """

    shape: MeshShape
    frame: NDArray[numpy.float64] | None = None
    identity: int = 0
    shelters: bool = False


class MeshDrainage(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """Rain followed over every body of a scene. Any tile of any body reads it."""

    library: ctypes.CDLL
    handle: int


class MeshScene(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """A measured body and the bodies that shelter it, shed water onto it or touch it. Moving one needs only a new scene of the same shapes."""

    library: ctypes.CDLL
    handle: int

    @classmethod
    def of(cls, placements: Sequence[MeshPlacement], /, *, progress: Progress | None = None) -> Outcome[Self]:
        """Places the shapes. Their order numbers them in every site and reading.

        Returns:
            Scene, or a fault naming the placement refused.
        """
        if not placements:
            return Error(Fault.of(Reason.ABSENT, "scene", member="placements"))
        native = placements[0].shape.library
        rows = (_Placement * len(placements))(*(_Placement(held.shape.handle, (ctypes.c_float * 12)(*_frame(held.frame).ravel()), held.identity, held.shelters) for held in placements))
        handle, refused = ctypes.c_void_p(), ctypes.c_size_t(len(placements))
        status = native.mesh_scene_create(rows, len(rows), *_asked(progress), ctypes.byref(refused), ctypes.byref(handle))
        subject = f"placement {refused.value}" if refused.value < len(placements) else "scene"
        return _checked(native, subject, status).map(lambda _: _owned(cls(native, handle.value or 0), native.mesh_scene_destroy))

    # --- [SITES]

    def found(self, points: NDArray[numpy.float32], /, *, body: int = EVERY, besides: int = EVERY, reach: float = math.inf) -> Outcome[tuple[NDArray[numpy.void], NDArray[numpy.float32]]]:
        """Finds the nearest `SITE` to each point of the scene, on one body, on any, or on any `besides` one.

        Returns:
            Sites with their distances in meters, body `EVERY` and the largest number where none is within `reach`.
        """
        places = _packed(points, numpy.float32).reshape(-1, 3)
        sites, distances = numpy.empty(len(places), SITE), numpy.empty(len(places), numpy.float32)
        status = self.library.mesh_sites_find(self.handle, places.ctypes, len(places), body, besides, reach, sites.ctypes, distances.ctypes)
        return self._measured("points", status, (sites, distances))

    def positions(self, sites: NDArray[numpy.void], /, *, space: Space = Space.SCENE) -> Outcome[NDArray[numpy.float32]]:
        """Places the sites in meters, coverage in the fourth lane, less than 0 past the border of a chart."""
        places = numpy.empty((*sites.shape, 4), numpy.float32)
        return self._measured("sites", self.library.mesh_sites_read(self.handle, _packed(sites, SITE).ctypes, sites.size, space, places.ctypes, None, None, None), places)

    def frames(self, sites: NDArray[numpy.void], /, *, space: Space = Space.SCENE) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Reads the unit normal at each site with coverage in the fourth lane, and the unit tangent along rising u with the sign of its bitangent."""
        planes = numpy.empty((*sites.shape, 4), numpy.float32), numpy.empty((*sites.shape, 4), numpy.float32)
        return self._measured("sites", self.library.mesh_sites_read(self.handle, _packed(sites, SITE).ctypes, sites.size, space, None, planes[0].ctypes, planes[1].ctypes, None), planes)

    def parts(self, sites: NDArray[numpy.void], /) -> Outcome[NDArray[numpy.uint32]]:
        """Names the part under each site, the same while other parts change."""
        parts = numpy.empty(sites.shape, numpy.uint32)
        return self._measured("sites", self.library.mesh_sites_read(self.handle, _packed(sites, SITE).ctypes, sites.size, Space.SCENE, None, None, None, parts.ctypes), parts)

    def facing(self, sites: NDArray[numpy.void], /, *, up: tuple[float, float, float] = (0.0, 0.0, 1.0)) -> Outcome[NDArray[numpy.float32]]:
        """Measures unit gravity to the right and down the raster, then the outward normal against up, with coverage in the fourth lane."""
        facings = numpy.empty((*sites.shape, 4), numpy.float32)
        return self._measured("sites", self.library.mesh_sites_face(self.handle, _packed(sites, SITE).ctypes, sites.size, _Vector(*up), facings.ctypes), facings)

    # --- [MEASURES]

    def curvature(self, sites: NDArray[numpy.void], radii: Sequence[float], /, *, space: Space = Space.SCENE) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures the largest and smallest curvature in 1/m within each radius, positive on crests.

        Returns:
            Both curvatures, and the unit direction of the largest, one plane for each radius.
        """
        sizes = numpy.array(radii, numpy.float32)
        found, ways = (numpy.empty((len(sizes), *sites.shape, lanes), numpy.float32) for lanes in (2, 3))
        call = self.library.mesh_curvature_measure
        return self._measured("curvature", call(self.handle, _packed(sites, SITE).ctypes, sites.size, sizes.ctypes, len(sizes), space, found.ctypes, ways.ctypes), (found, ways))

    def openness(self, sites: NDArray[numpy.void], asked: Openness, /) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.float32]]]:
        """Measures at each site how far the directions asked for are open.

        Returns:
            Mean open direction with the open share in the fourth lane, and what arrives against a surface facing `toward` in the open.
        """
        stated = _openness(asked)
        planes = numpy.empty((*sites.shape, 4), numpy.float32), numpy.empty(sites.shape, numpy.float32)
        call = self.library.mesh_openness_measure
        return self._measured("openness", call(self.handle, _packed(sites, SITE).ctypes, sites.size, ctypes.byref(stated), planes[0].ctypes, planes[1].ctypes), planes)

    def thickness(self, sites: NDArray[numpy.void], /, *, spread: float = 0.5, reach: float = 0.0, error: float = 0.05) -> Outcome[tuple[NDArray[numpy.float32], NDArray[numpy.void]]]:
        """Measures the meters of its own body behind each site, 0 where it has no far side.

        Returns:
            Meters, and the `SITE` the shortest way out ends at, body `EVERY` where none was found.
        """
        stated = _Thickness(spread, reach, error)
        depths, ends = numpy.empty(sites.shape, numpy.float32), numpy.empty(sites.shape, SITE)
        call = self.library.mesh_thickness_measure
        return self._measured("thickness", call(self.handle, _packed(sites, SITE).ctypes, sites.size, ctypes.byref(stated), depths.ctypes, ends.ctypes), (depths, ends))

    # --- [WATER]

    def drainage(self, rain: Rain, /, *, before: MeshDrainage | None = None, progress: Progress | None = None) -> Outcome[MeshDrainage]:
        """Follows rain down every body, along valleys and from one to the next, until it falls off, soaks in or stands.

        Returns:
            Drainage every tile of every body reads, its arrival of rain taken over from `before` wherever no changed body stands in the way.
        """
        stated = _Rain(_Vector(*rain.up), _Vector(*rain.fall), rain.gusts, rain.spacing, rain.cling, rain.absorption, rain.splash, rain.rebound)
        handle = ctypes.c_void_p()
        status = self.library.mesh_drainage_create(self.handle, ctypes.byref(stated), None if before is None else before.handle, *_asked(progress), ctypes.byref(handle))
        return _checked(self.library, "rain", status).map(lambda _: _owned(MeshDrainage(self.library, handle.value or 0), self.library.mesh_drainage_destroy))

    def water(self, drainage: MeshDrainage, sites: NDArray[numpy.void], /) -> Outcome[Water]:
        """Reads the water at each site."""
        made = _water(sites.shape)
        call = self.library.mesh_drainage_measure
        return self._measured("water", call(drainage.handle, _packed(sites, SITE).ctypes, sites.size, made.runoff.ctypes, made.arriving.ctypes, made.splash.ctypes), made)

    # --- [LINES]

    def edges(self, kind: EdgeKind, /, *, body: int = 0, crease: float = 0.35, gap: float = 0.001, progress: Progress | None = None) -> Outcome[MeshLines]:
        """Finds the edges of one kind on a body, `crease` the least turn between faces and `gap` the greatest distance between bodies that touch."""
        search, handle = _EdgeSearch(body, kind, crease, gap), ctypes.c_void_p()
        return self._lines(self.library.mesh_lines_find(self.handle, ctypes.byref(search), *_asked(progress), ctypes.byref(handle)), handle)

    def strokes(self, strokes: Iterable[Stroke], /) -> Outcome[MeshLines]:
        """Takes drawn curves, painted strokes and dabs, or a datum such as the ground line."""
        kept = tuple((_packed(stroke.points, numpy.float32).reshape(-1, 5), stroke.closed) for stroke in strokes)
        rows = (_Line * len(kept))(*(_Line(points.ctypes.data, len(points), closed, 0) for points, closed in kept))
        handle = ctypes.c_void_p()
        return self._lines(self.library.mesh_lines_create(rows, len(rows), ctypes.byref(handle)), handle)

    def nearest(self, lines: MeshLines, sites: NDArray[numpy.void], /, *, reach: float = math.inf, up: tuple[float, float, float] = (0.0, 0.0, 1.0)) -> Outcome[NDArray[numpy.void]]:
        """Reads the nearest line to each site as `READING` rows.

        Returns:
            Distance, and height against gravity, in meters. Both are the largest number and `line` is `EVERY` where none is within `reach`.
        """
        readings = numpy.empty(sites.shape, READING)
        call = self.library.mesh_lines_measure
        return self._measured("lines", call(lines.handle, self.handle, _packed(sites, SITE).ctypes, sites.size, reach, _Vector(*up), readings.ctypes), readings)

    # --- [RESULTS]

    def _measured[T](self, subject: str, status: int, value: T, /) -> Outcome[T]:
        return _checked(self.library, subject, status).map(lambda _: value)

    def _lines(self, status: int, handle: ctypes.c_void_p, /) -> Outcome[MeshLines]:
        return _checked(self.library, "lines", status).map(lambda _: _owned(MeshLines(self.library, handle.value or 0), self.library.mesh_lines_destroy))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def _library(path: Path, /) -> ctypes.CDLL:
    """Opens the native library once and states the argument types of its calls."""
    native = ctypes.CDLL(str(path.resolve()))
    pointer, count, number, real = ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_float
    signatures: dict[str, tuple[type[ctypes._CDataType], ...]] = {
        "mesh_shapes_create": (pointer, count, pointer, pointer, pointer, pointer),
        "mesh_shape_edges_read": (pointer, pointer, pointer, pointer),
        "mesh_scene_create": (pointer, count, pointer, pointer, pointer, pointer),
        "mesh_sites_find": (pointer, pointer, count, number, number, real, pointer, pointer),
        "mesh_sites_read": (pointer, pointer, count, number, pointer, pointer, pointer, pointer),
        "mesh_sites_face": (pointer, pointer, count, _Vector, pointer),
        "mesh_atlas_create": (pointer, pointer, pointer, pointer),
        "mesh_atlas_sites_read": (pointer, pointer, number, pointer, pointer),
        "mesh_atlas_continue": (pointer, pointer, pointer, pointer, count, pointer),
        "mesh_shape_tiles_read": (pointer, number, pointer, count, pointer),
        "mesh_atlas_curvature_measure": (pointer, pointer, pointer, count, real, real, pointer, pointer, pointer),
        "mesh_atlas_openness_measure": (pointer, pointer, number, pointer, pointer, real, pointer, pointer, pointer, pointer),
        "mesh_atlas_thickness_measure": (pointer, pointer, pointer, real, pointer, pointer, pointer),
        "mesh_atlas_lines_measure": (pointer, pointer, number, pointer, pointer, real, _Vector, pointer, pointer, pointer),
        "mesh_atlas_drainage_measure": (pointer, pointer, number, pointer, real, real, pointer, pointer, pointer, pointer, pointer),
        "mesh_openness_changes_find": (pointer, pointer, pointer, number, pointer, pointer, count, pointer),
        "mesh_drainage_changes_find": (pointer, pointer, pointer, number, pointer, count, pointer),
        "mesh_curvature_measure": (pointer, pointer, count, pointer, count, number, pointer, pointer),
        "mesh_openness_measure": (pointer, pointer, count, pointer, pointer, pointer),
        "mesh_thickness_measure": (pointer, pointer, count, pointer, pointer, pointer),
        "mesh_lines_create": (pointer, count, pointer),
        "mesh_lines_find": (pointer, pointer, pointer, pointer, pointer),
        "mesh_lines_measure": (pointer, pointer, pointer, count, real, _Vector, pointer),
        "mesh_drainage_create": (pointer, pointer, pointer, pointer, pointer, pointer),
        "mesh_drainage_measure": (pointer, pointer, count, pointer, pointer, pointer),
    }
    for name, arguments in signatures.items():
        call = getattr(native, name)
        call.argtypes, call.restype = arguments, number
    for name in ("mesh_shape_destroy", "mesh_scene_destroy", "mesh_atlas_destroy", "mesh_lines_destroy", "mesh_drainage_destroy"):
        call = getattr(native, name)
        call.argtypes, call.restype = (pointer,), None
    native.mesh_status_describe.argtypes, native.mesh_status_describe.restype = (number,), ctypes.c_char_p
    return native


def _checked(library: ctypes.CDLL, subject: str, status: int, /) -> Outcome[None]:
    return Ok(None) if status == 0 else Error(Fault.of(Reason.FAILED, subject, library.mesh_status_describe(status).decode()))


def _owned[T: MeshAtlas | MeshDrainage | MeshLines | MeshScene | MeshShape](made: T, destroy: Callable[[int], None], /) -> T:
    """Releases the native object with the last reader of its record."""
    finalize(made, destroy, made.handle)
    return made


def _asked(progress: Progress | None, /) -> tuple[object, object]:
    return (None, None) if progress is None else (ctypes.byref(progress.cancelled), ctypes.byref(progress.done))


def _openness(asked: Openness, /) -> _Openness:
    return _Openness(_Vector(*asked.toward), asked.spread, asked.reach, asked.error, asked.space)


def _water(shape: tuple[int, ...], /) -> Water:
    return Water(numpy.empty((*shape, 2), numpy.float32), numpy.empty(shape, numpy.float32), numpy.empty(shape, numpy.float32))


def _copied(rows: ctypes.c_void_p, count: int, kind: numpy.dtype[Any], /) -> NDArray[Any]:
    return numpy.frombuffer(ctypes.string_at(rows, count * kind.itemsize), kind) if count else numpy.empty(0, kind)


def _frame(matrix: NDArray[numpy.float64] | None, /) -> NDArray[numpy.float32]:
    """Three axes and the origin, one to a row."""
    return _packed(numpy.asarray(numpy.eye(4) if matrix is None else matrix, numpy.float32)[:3, :4].T, numpy.float32)


def _packed(values: NDArray[numpy.generic], kind: numpy.typing.DTypeLike, /) -> NDArray[numpy.generic]:
    return numpy.require(values, dtype=kind, requirements=("C", "A"))


def _arrays(body: MeshBody, /) -> tuple[NDArray[numpy.generic] | None, ...]:
    """Packs each array as the native rows lay it out, in the order of its fields."""
    layouts = (
        (body.positions, numpy.float32),
        (body.triangles, numpy.uint32),
        (body.normals, numpy.float32),
        (body.coordinates, numpy.float32),
        (body.slots, numpy.uint32),
        (body.parts, numpy.uint32),
    )
    return (*(None if values is None else _packed(values, kind) for values, kind in layouts), _frame(body.frame))


def _row(arrays: tuple[NDArray[numpy.generic] | None, ...], /) -> _Body:
    positions, triangles, *rest = arrays
    held = (None if array is None else array.ctypes.data for array in rest)
    return _Body(*(field for rows in (positions, triangles) if rows is not None for field in (rows.ctypes.data, rows.size // 3)), *held)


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
    "Progress",
    "Rain",
    "Space",
    "Stroke",
    "Water",
]
