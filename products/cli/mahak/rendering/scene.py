"""Draws one window: a surface formed or mapped, laid on a panel or around a body, in the light and through the camera of each picture. Blender runs it as a script, a job's folder and that of its answer last in its arguments."""

from collections.abc import Generator, Iterable, Iterator, Mapping
import ctypes
from enum import IntEnum
from itertools import batched, chain
import math
from pathlib import Path
import sys
import tempfile
from typing import Final, Protocol, Self

import bpy
from expression import Error, Ok
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
from rasm.nodes.expressions.values import Expr, Input

from rasm.datablocks.rna.structs import resolve_path
from rasm.datablocks.rna.writes import assigned
from rasm.lighting_design.rigs import placement
from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Card, Light, Sun
from rasm.lights.placement import place_rig, remove_rig
from rasm.mahak.rendering.drawings import Job, Report
from rasm.mahak.views import shots, windows
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import Rig
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions import values
from rasm.nodes.trees.editing import emptied
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_oetf, xyz_to_oklab
from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import Outcome
from rasm.records.mappings import grouped
from rasm.textures.materials.listing import Channel, Listing, Plane
from rasm.textures.materials.maps import MaterialMaps, OpenPBR, Window
from rasm.textures.materials.programs import Raster, Tile
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import TextureSet

# --- [VALUES] ---------------------------------------------------------------------------

CELLS: Final = 960
RINGS: Final = 64
TEXELS: Final = 2**23
SMALLEST: Final = 64
GRAY: Final = 0.18
RULING: Final = 0.01
SAMPLES: Final = 64
NAMESPACE: Final = "window"

# --- [TYPES] ----------------------------------------------------------------------------

type Box = tuple[int, int, int, int]
type Extent = tuple[float, float, float, float]


class RefusedError(Exception):
    """A part of the scene Blender or a library refused, by its messages."""


class Slot(IntEnum):
    """Material of a face: the window at its own texels, the rest of it at one texel a cell, or the back of a slab."""

    FINE = 0
    COARSE = 1
    BACK = 2


class Camera(msgspec.Struct, frozen=True, kw_only=True):
    """A camera over a window, by the meters its columns span, its distance, its height in radians and the place it looks at from the middle."""

    width: float
    away: float
    elevation: float
    parallel: bool
    target: tuple[float, float]
    size: tuple[int, int]

    @classmethod
    def of(cls, frame: Frame, window: windows.Window, /) -> Self:
        """Takes the camera of a picture, square on where it states no elevation and without perspective where it states no distance."""
        (wide, high), (right, down) = window.across, window.target
        return cls(
            width=frame.width or wide,
            away=frame.distance or 3.0 * max(wide, high),
            elevation=math.radians(90.0 if frame.elevation is None else frame.elevation),
            parallel=frame.distance is None,
            target=(right - 0.5 * wide, 0.5 * high - down),
            size=(frame.columns, frame.rows),
        )

    @property
    def direction(self) -> Vector:
        """Unit vector from the place it looks at toward the camera."""
        return Vector((0.0, -math.cos(self.elevation), math.sin(self.elevation)))

    def seen(self, points: NDArray[numpy.float64], /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Pixels from the left and from the top at which points of the scene appear."""
        across, along, up = points[..., 0] - self.target[0], points[..., 1] - self.target[1], points[..., 2]
        sine, cosine = math.sin(self.elevation), math.cos(self.elevation)
        depth = self.away - up * sine + along * cosine
        scale = self.size[0] / self.width * (1.0 if self.parallel else self.away / depth)
        return 0.5 * self.size[0] + across * scale, 0.5 * self.size[1] - (along * sine + up * cosine) * scale

    def faced(self, points: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
        """Tells the cells of a grid that lie open to the camera, before relief tilts them, from those turned away or folded into a corner of a body."""
        normal = numpy.cross(points[1:, 1:] - points[:-1, :-1], points[:-1, 1:] - points[1:, :-1])
        along = numpy.asarray(self.direction)
        sight = along if self.parallel else (*self.target, 0.0) + self.away * along - points[1:, 1:]
        size = numpy.linalg.vector_norm(normal, axis=-1)
        return numpy.asarray(((normal * sight).sum(-1) > 0.0) & (size > 0.02 * size.max()), numpy.bool)

    def placed(self, scene: bpy.types.Scene, /) -> None:
        """Stands the camera in a scene."""
        data = bpy.data.cameras.new("camera")
        data.type, data.sensor_fit = "ORTHO" if self.parallel else "PERSP", "HORIZONTAL"
        data.ortho_scale, data.angle = self.width, 2.0 * math.atan(0.5 * self.width / self.away)
        data.clip_start, data.clip_end = 0.01 * self.away, 100.0 * self.away
        held = placed(scene, "camera", data)
        held.location, held.rotation_euler = Vector((*self.target, 0.0)) + self.away * self.direction, self.direction.to_track_quat("Z", "Y").to_euler()
        scene.camera = held
        scene.render.resolution_x, scene.render.resolution_y = self.size


# --- [SURFACES]


class Laid(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A shader over some meters of a window, left, top, right and bottom from its corner.

    `maps` hold what it is made of, `heights` the meters each vertex of the window rises and `reach` those light and
    relief carry a detail over.
    """

    surface: Input
    displacement: Input | None
    thickness: Input
    extent: Extent
    maps: MaterialMaps
    heights: Plane | None
    reach: float


class Surface(Protocol):
    """Properties over a window, by texels from its corner."""

    @property
    def shape(self) -> tuple[int, int]:
        """Columns and rows it is held at."""

    @property
    def covered(self) -> tuple[float, float]:
        """Meters those span across and down."""

    @property
    def tiled(self) -> bool:
        """Whether it starts again past those."""

    @property
    def shading(self) -> tuple[str, ...]:
        """Properties a shader is built from, with the color a texel shows."""

    def baked(self, area: Box, properties: tuple[str, ...], /) -> MaterialMaps:
        """Holds properties over an area at its own texels."""

    def coarse(self) -> MaterialMaps:
        """Holds what a shader is built from at one texel a vertex."""


class Former(Protocol):
    """What forms a surface without end at any place and pitch."""

    @property
    def listing(self) -> Listing:
        """What a texel holds."""

    def raster(self, tile: Tile, /, *, origin: tuple[float, float]) -> Outcome[Raster]:
        """Lays the surface over a tile, `origin` the point in meters under its first corner."""


class Evaluator(msgspec.Struct, frozen=True):
    """The shaders of one design built for the processor, with the listing of what a texel holds."""

    library: ctypes.CDLL
    listing: Listing
    lanes: int

    @classmethod
    def open(cls, folder: Path, /) -> Self:
        """Binds the library a worker compiled."""
        library = ctypes.CDLL(str(folder / "plate.so"))
        library.texels_formed.argtypes = (ctypes.c_void_p, ctypes.c_uint, ctypes.c_float, ctypes.c_void_p)
        library.texels_formed.restype = None
        return cls(library, msgspec.json.decode((folder / "channels.json").read_bytes(), type=Listing), ctypes.c_uint.in_dll(library, "sample_lanes").value)

    def raster(self, tile: Tile, /, *, origin: tuple[float, float]) -> Outcome[Raster]:
        """Lays the design over a tile, `origin` the point in meters under its first corner."""
        pitch = tile.texel(0.0)

        def read(properties: Mapping[str, Channel], window: Window, _: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            yield 0.0
            return Ok(self.formed(properties, (origin[0] + window.left * pitch, origin[1] + window.top * pitch), pitch, (window.height, window.width)))

        return Ok(Raster(listing=self.listing, shape=tile.shape, texel=pitch, uv_map=tile.uv_map, read=read))

    def formed(self, properties: Mapping[str, Channel], origin: tuple[float, float], pitch: float, shape: tuple[int, int], /) -> Mapping[str, Plane]:
        """Evaluates texels from a corner, rows side by side, and holds a plane for a property only where it varies."""
        rows, columns = shape
        appearance = {"color": slice(self.lanes - 4, self.lanes - 1), "resolved_roughness": slice(self.lanes - 1, self.lanes)}
        places = {name: appearance.get(name, slice(held.property, held.property + held.lanes)) for name, held in properties.items()}
        across, down = (numpy.asarray(corner + (numpy.arange(count) + 0.5) * pitch, numpy.float32) for corner, count in zip(origin, (columns, rows), strict=True))
        planes = {name: numpy.empty((rows, columns, place.stop - place.start), numpy.float32) for name, place in places.items()}
        varied = {name: numpy.zeros(rows, numpy.bool) for name in places}

        def sampled(band: "slice[int, int, None]", /) -> Plane:
            points = numpy.stack(numpy.meshgrid(across, down[band]), -1)
            samples = numpy.empty((*points.shape[:2], self.lanes), numpy.float32)
            self.library.texels_formed(points.ctypes.data, points.shape[0] * points.shape[1], pitch, samples.ctypes.data)
            return samples

        start = sampled(numpy.s_[0:1])[0, 0].copy()

        def held(band: "slice[int, int, None]", /) -> None:
            samples = sampled(band)
            for name, place in places.items():
                differs = (samples[..., place] != start[place]).any((1, 2))
                varied[name][band] = differs
                if differs.any():
                    planes[name][band] = samples[..., place]

        by_rows(held, rows, columns * self.lanes)
        for name, differs in varied.items():
            if differs.any():
                planes[name][~differs] = start[places[name]]
        return {name: planes[name] if varied[name].any() else start[place][None, None] for name, place in places.items()}


class Formed(msgspec.Struct, frozen=True, kw_only=True):
    """A window of a surface formed at any place and pitch, so an area of it holds the texels the whole would."""

    former: Former
    window: windows.Window

    @property
    def shape(self) -> tuple[int, int]:
        """Columns and rows of the window."""
        return self.window.texels

    @property
    def covered(self) -> tuple[float, float]:
        """The whole window, as a surface formed anywhere has no end."""
        return self.window.across

    @property
    def tiled(self) -> bool:
        """Never, as it goes on without an end."""
        return False

    @property
    def shading(self) -> tuple[str, ...]:
        """Properties of a texel a shader reads, with the color it shows."""
        return *OpenPBR.properties(self.former.listing), "color"

    def raster(self, pitch: float, shape: tuple[int, int], /, *, shift: tuple[float, float] = (0.0, 0.0)) -> Raster:
        """Lays rows and columns of texels over the surface from the window's corner or some meters right of it and below."""
        (x, y), (right, down) = self.window.origin, shift
        return required(self.former.raster(Tile(shape, pitch=pitch, across="clamp", down="clamp"), origin=(x + right, y + down)))

    def baked(self, area: Box, properties: tuple[str, ...], /) -> MaterialMaps:
        """Forms an area on the texel grid of the window."""
        (left, top, right, bottom), (columns, rows) = area, self.shape
        return required(self.raster(self.window.pitch, (rows, columns)).maps(properties, window=Window(left, top, right - left, bottom - top)))

    def coarse(self) -> MaterialMaps:
        """Forms texels as wide as the narrower side of a cell, the middle of the first on the first vertex."""
        pitch = min(self.covered) / CELLS
        columns, rows = (round(span / pitch) for span in self.covered)
        return picked(required(self.raster(pitch, (rows + 1, columns + 1), shift=(-0.5 * pitch, -0.5 * pitch)).maps(self.shading)), (rows, columns), 0.5)

    def moved(self) -> dict[str, float]:
        """Measures what a closing camera changes: the mean color of one area between texels of 0.25, 1 and 4 mm, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""

        def color(pitch: float, side: int, shift: float, /) -> Plane:
            return required(self.raster(pitch, (side, side), shift=(shift, 0.0)).maps("color"))["color"][..., :3]

        pitch = self.window.pitch
        means = numpy.array([color(0.064 / side, side, 0.0).mean((0, 1)) for side in (256, 64, 16)])
        shifted = [xyz_to_oklab(color(pitch, SMALLEST, shift * pitch / 16.0) @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}


class Scanned(msgspec.Struct, frozen=True, kw_only=True):
    """A window of a map set at the texels its files hold."""

    maps: MaterialMaps
    covered: tuple[float, float]

    @classmethod
    def read(cls, files: Iterable[Path], covered: tuple[float, float], relief: float, /, *, tiled: bool) -> Outcome[Self]:
        """Reads the maps that cover some meters, the full range of their heights standing for those of the relief."""

        def shown(maps: MaterialMaps, /) -> Self:
            seen = {name: maps.values[held][..., :lanes] for name, held, lanes in (("color", "base_color", 3), ("resolved_roughness", "specular_roughness", 1)) if held in maps.values}
            return cls(maps=msgspec.structs.replace(maps, values={**maps.values, **seen}, uv_map=None if tiled else ""), covered=covered)

        return TextureSet.read(files, size=covered).bind(lambda held: held.maps(depth=relief)).map(shown)

    @property
    def shape(self) -> tuple[int, int]:
        """Columns and rows of its least detailed map."""
        rows, columns = self.maps.extent
        return columns, rows

    @property
    def tiled(self) -> bool:
        """Whether its maps follow no chart."""
        return self.maps.uv_map is None

    @property
    def shading(self) -> tuple[str, ...]:
        """Every property its maps state."""
        return tuple(self.maps.values)

    def baked(self, area: Box, properties: tuple[str, ...], /) -> MaterialMaps:
        """Cuts an area out of the maps that state some properties."""
        left, top, right, bottom = area
        held = msgspec.structs.replace(self.maps, values={name: self.maps.values[name] for name in properties if name in self.maps.values})
        return held.window(Window(left, top, right - left, bottom - top))

    def coarse(self) -> MaterialMaps:
        """Takes the texel each vertex lies in."""
        return picked(self.maps, self.maps.extent, 0.0)


# --- [BODIES]


class Body(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The mesh a window is laid on: a grid of vertices, the meters from the window's corner each column and row reads the surface at, and where the window itself starts in it."""

    mesh: bpy.types.Mesh
    points: NDArray[numpy.float64]
    across: NDArray[numpy.float64]
    down: NDArray[numpy.float64]
    corners: NDArray[numpy.intp]
    start: int
    closed: bool

    @classmethod
    def of(cls, points: NDArray[numpy.float64], across: NDArray[numpy.float64], down: NDArray[numpy.float64], /, *, closed: bool) -> Self:
        """Makes the mesh of a grid of points, rows from the top, with a flat back on vertices of its own around the rim of a closed one."""
        rows, columns = points.shape[:2]
        index = numpy.arange(rows * columns).reshape(rows, columns)
        quads = numpy.stack((index[:-1, :-1], index[1:, :-1], index[1:, 1:], index[:-1, 1:]), -1).ravel()
        rim = numpy.concatenate((index[0, :-1], index[:-1, -1], index[-1, :0:-1], index[:0:-1, 0])) if closed else index[:0].ravel()
        vertices = numpy.concatenate((points.reshape(-1, 3), points.reshape(-1, 3)[rim])).astype(numpy.float32)
        loops = numpy.concatenate((quads, index.size + numpy.arange(len(rim)))).astype(numpy.int32)
        starts = numpy.arange(0, len(quads) + closed, 4, numpy.int32)
        mesh = bpy.data.meshes.new(NAMESPACE)
        mesh.vertices.add(len(vertices))
        mesh.vertices.foreach_set("co", memoryview(vertices.ravel()))
        mesh.loops.add(len(loops))
        mesh.loops.foreach_set("vertex_index", memoryview(loops))
        mesh.polygons.add(len(starts))
        mesh.polygons.foreach_set("loop_start", memoryview(starts))
        mesh.update(calc_edges=True)
        mesh.shade_smooth()
        for _ in Slot:
            mesh.materials.append(None)
        return cls(mesh=mesh, points=points, across=across, down=down, corners=numpy.concatenate((quads, rim)), start=(columns - CELLS - 1) // 2, closed=closed)

    @property
    def inner(self) -> tuple["slice[int, int, None]", "slice[int, int, None]"]:
        """Rows and columns of the window itself."""
        held = slice(self.start, self.start + CELLS + 1)
        return held, held

    def raised(self, heights: Plane, /) -> NDArray[numpy.float64]:
        """Points of the window itself, raised along their normals."""
        normals = numpy.empty(3 * len(self.mesh.vertices), numpy.float32)
        self.mesh.vertex_normals.foreach_get("vector", memoryview(normals))
        points, facing = (held[self.inner] for held in (self.points, normals[: self.points.size].reshape(self.points.shape)))
        return points + facing * heights[..., None]

    def charted(self, layer: str, extent: Extent, /) -> None:
        """Lays the picture of an extent over the mesh in a chart of its own."""
        left, top, right, bottom = extent
        chart = numpy.stack(numpy.meshgrid((self.across - left) / (right - left), 1.0 - (self.down - top) / (bottom - top)), -1).reshape(-1, 2)
        held = self.mesh.uv_layers.get(layer) or self.mesh.uv_layers.new(name=layer)
        if held is None:
            raise RefusedError(f"Blender lays no more charts on a mesh than it has, {layer} among them")
        held.uv.foreach_set("vector", memoryview(chart[self.corners].astype(numpy.float32).ravel()))

    def slotted(self, box: Box, /) -> None:
        """Gives the fine material to every cell that reads the surface inside a box of cells, those past the window's edge included, and the coarse one to the rest."""
        left, top, right, bottom = box

        def within(places: NDArray[numpy.float64], first: int, last: int, /) -> NDArray[numpy.bool]:
            low, high = places[self.start + first], places[self.start + last]
            held = (places >= low - 1e-6 * (high - low)) & (places <= high + 1e-6 * (high - low))
            return numpy.asarray(held[:-1] & held[1:], numpy.bool)

        slots = numpy.where(numpy.logical_and.outer(within(self.down, top, bottom), within(self.across, left, right)), Slot.FINE, Slot.COARSE).astype(numpy.int32)
        self.mesh.polygons.foreach_set("material_index", memoryview(numpy.concatenate((slots.ravel(), numpy.full(int(self.closed), Slot.BACK, numpy.int32)))))
        self.mesh.update()


# --- [OPERATIONS] -----------------------------------------------------------------------


def required[T](result: Outcome[T], /) -> T:
    """Stops a drawing when a requested part of its scene could not be installed."""
    match result:
        case Ok(value):
            return value
        case Error(faults):
            raise RefusedError(*(fault.message for fault in faults))


# --- [BODIES]


def panel(across: tuple[float, float], covered: tuple[float, float], thickness: float | None, /, *, around: float, tiled: bool) -> Body:
    """Lays a window on a flat sheet, or on a slab of a thickness in meters.

    The sheet goes on past the picture by `around` meters on every side, in cells that grow and on the window
    mirrored at its edges, so relief there still shades the picture, a camera looking along it sees no end of it
    and light inside a slab leaves it as from a wide one.

    Returns:
        The mesh with the meters each of its columns and rows reads the surface at.
    """

    def steps(span: float, /) -> NDArray[numpy.float64]:
        rings = numpy.arange(1, RINGS + 1) if around else numpy.arange(0)
        outer = rings * span / CELLS + max(around - RINGS * span / CELLS, 0.0) * (rings / RINGS) ** 3
        held = numpy.concatenate((-outer[::-1], numpy.linspace(0.0, span, CELLS + 1), span + outer))
        return numpy.pad(held, 1, mode="edge") if thickness is not None else held

    def read(places: NDArray[numpy.float64], span: float, /) -> NDArray[numpy.float64]:
        return places if tiled else span * (1.0 - numpy.abs(1.0 - numpy.mod(places / span, 2.0)))

    spans = across if tiled else covered
    x, y = map(steps, spans)
    points = numpy.dstack((*numpy.meshgrid(x - 0.5 * across[0], 0.5 * across[1] - y), numpy.zeros((len(y), len(x)))))
    if thickness is not None:
        points[[0, -1], :, 2] = points[:, [0, -1], 2] = -thickness
    return Body.of(points, read(x, spans[0]), read(y, spans[1]), closed=thickness is not None)


def solid(across: float, depth: float, /) -> Body:
    """Lays a window around a closed slab half as wide, the surface running over its rounded rim and down sides a break left uneven."""
    steps = numpy.linspace(0.0, across, CELLS + 1)
    plane, half, radius = numpy.stack(numpy.meshgrid(steps - 0.5 * across, 0.5 * across - steps), -1), 0.25 * across, 0.02 * across
    waves, turns = numpy.arange(1, 25), numpy.random.default_rng(1).uniform(0.0, math.tau, (2, 2, 24))

    def broken(axis: int, /) -> NDArray[numpy.float64]:
        along, side = numpy.clip(plane[..., 1 - axis] / half, -1.0, 1.0), (plane[..., axis] > 0.0).astype(int)
        return numpy.asarray(half * (1.0 - 0.015 * numpy.abs(numpy.sin(numpy.multiply.outer(along, waves) + turns[axis, side]) / waves**0.8).sum(-1)), dtype=numpy.float64)

    edge = numpy.stack((broken(0), broken(1)), -1)
    past = numpy.maximum(numpy.abs(plane) - (edge - radius), 0.0)
    bend = numpy.minimum(past / radius, math.pi / 2.0)
    down = radius * (1.0 - numpy.cos(bend)) + numpy.maximum(past - radius * math.pi / 2.0, 0.0)
    flat = numpy.sign(plane) * (numpy.minimum(numpy.abs(plane), edge - radius) + radius * numpy.sin(bend))
    return Body.of(numpy.dstack((flat, -numpy.minimum(down.max(-1), depth))), steps, steps, closed=True)


# --- [SHADERS]


def picked(maps: MaterialMaps, counts: tuple[int, int], lead: float, /) -> MaterialMaps:
    """Takes one texel for each vertex of a mesh laid over some rows and columns, its corner some texels into the first."""
    under = numpy.ix_(*(numpy.minimum((numpy.arange(CELLS + 1) * count / CELLS + lead).astype(numpy.intp), most - 1) for count, most in zip(counts, maps.extent, strict=True)))
    return msgspec.structs.replace(maps, values={**maps.values, **{name: plane[under] for name, plane in maps.varying.items()}}, shape=(CELLS + 1, CELLS + 1))


def shaded(maps: MaterialMaps, layer: str, extent: Extent, /, *, heights: Plane | None = None) -> Laid:
    """Builds the shader of some maps on a chart of the mesh."""
    shader = SurfaceFields.from_maps(maps, name=layer, uv_map=layer).outputs(1.0)
    scattered = maps["subsurface_color"][..., 3].max() > 0.0
    return Laid(
        surface=shader["surface"],
        displacement=shader["displacement"],
        thickness=shader.get("thickness"),
        extent=extent,
        maps=maps,
        heights=heights,
        reach=0.0 if heights is None else 2.0 * (float(numpy.ptp(heights)) + float(maps["subsurface_radius_scale"][..., :3].max()) * scattered),
    )


def fine(surface: Surface, area: Box, /) -> Laid:
    """Shades an area of a window at its own texels."""
    (across, down), (left, top, right, bottom) = (span / count for span, count in zip(surface.covered, surface.shape, strict=True)), area
    return shaded(surface.baked(area, surface.shading), "fine", (left * across, top * down, right * across, bottom * down))


def rough(surface: Surface, /) -> Laid:
    """Shades a whole window at one texel a vertex, its heights those a renderer reads there between the full texels, held a few rows at a time."""
    maps, (columns, rows), (wide, high) = surface.coarse(), surface.shape, surface.covered

    def stood(count: int, /) -> tuple[NDArray[numpy.intp], Plane]:
        at = numpy.clip(numpy.arange(CELLS + 1) * count / CELLS - 0.5, 0.0, count - 1.0)
        first = numpy.minimum(at.astype(numpy.intp), count - 2)
        return first, (at - first).astype(numpy.float32)

    (left, across), (above, down) = stood(columns), stood(rows)

    def between(held: tuple[int, ...], /) -> Plane:
        low, high = int(above[held[0]]), int(above[held[-1]]) + 2
        plane = numpy.broadcast_to(surface.baked((0, low, columns, high), ("height", "coat_height")).outermost[..., 0], (high - low, columns))
        beside = plane[:, left] * (1.0 - across) + plane[:, left + 1] * across
        row, share = above[list(held)] - low, down[list(held), None]
        return numpy.asarray(beside[row] * (1.0 - share) + beside[row + 1] * share, numpy.float32)

    heights = numpy.concatenate(tuple(map(between, batched(range(CELLS + 1), RINGS))))
    top = heights[..., None]
    raised = {"height": top + maps["height"] - maps["coat_height"], "coat_height": top} if "coat_height" in maps.values else {"height": top}
    x, y = 0.5 * wide / CELLS, 0.5 * high / CELLS
    return shaded(msgspec.structs.replace(maps, values={**maps.values, **raised}), "rough", (-x, -y, wide + x, high + y), heights=heights)


def seen(surface: Surface, /) -> dict[shots.Channel, Plane]:
    """Color, roughness and height in meters over a window, those its surface states."""
    columns, rows = surface.shape
    lanes = (shots.Channel.COLOR, "color"), (shots.Channel.ROUGHNESS, "resolved_roughness"), (shots.Channel.HEIGHT, "height"), (shots.Channel.HEIGHT, "coat_height")
    maps = surface.baked((0, 0, columns, rows), tuple(name for _, name in lanes))
    held = {channel: plane if channel is shots.Channel.COLOR else plane[..., 0] for channel, name in lanes if (plane := maps.values.get(name)) is not None}
    return {channel: numpy.broadcast_to(plane, (rows, columns, *plane.shape[2:])) for channel, plane in held.items()}


# --- [PARTS]


def parts(camera: Camera, points: NDArray[numpy.float64], faced: NDArray[numpy.bool], texels: int, margin: tuple[int, int], /) -> Iterator[tuple[Box, Box]]:
    """Divides a picture until the surface each part sees fits in memory at full texels.

    Each part comes with the cells of the window laid at full texels for it: those lying open to the camera that its pixels
    see, raised as they are, and as many more on every side as light and relief reach over and memory allows.

    Yields:
        Left, top, right and bottom of a part in pixels, and of its cells.
    """
    x, y = camera.seen(points)
    low_x, low_y, high_x, high_y = (
        reach_of.reduce((held[:-1, :-1], held[1:, :-1], held[:-1, 1:], held[1:, 1:])) for reach_of, held in ((numpy.minimum, x), (numpy.minimum, y), (numpy.maximum, x), (numpy.maximum, y))
    )
    most = TEXELS * CELLS**2 / texels

    def cells(part: Box, /) -> Box:
        left, top, right, bottom = part
        shown = faced & (high_x >= left - 1) & (low_x <= right + 1) & (high_y >= top - 1) & (low_y <= bottom + 1)
        rows, columns = numpy.flatnonzero(shown.any(1)), numpy.flatnonzero(shown.any(0))
        return (int(columns[0]), int(rows[0]), int(columns[-1]) + 1, int(rows[-1]) + 1) if rows.size else (0, 0, 1, 1)

    def size(box: Box, /) -> int:
        return (box[2] - box[0]) * (box[3] - box[1])

    def grown(box: Box, /) -> Box:
        (across, down), room = margin, max(most - size(box), 0.0)
        around = (box[2] - box[0]) * down + (box[3] - box[1]) * across
        share = min(1.0, room / max(around + math.sqrt(around**2 + 4.0 * across * down * room), 1.0))
        x, y = int(share * across), int(share * down)
        return max(box[0] - x, 0), max(box[1] - y, 0), min(box[2] + x, CELLS), min(box[3] + y, CELLS)

    def divided(part: Box, /) -> Iterator[tuple[Box, Box]]:
        left, top, right, bottom = part
        x, y = (left + right) // 2, (top + bottom) // 2
        halves = (
            *((((left, top, x, bottom), (x, top, right, bottom)),) if right - left > SMALLEST else ()),
            *((((left, top, right, y), (left, y, right, bottom)),) if bottom - top > SMALLEST else ()),
        )
        box = cells(part)
        match min(halves, key=lambda pair: sum(size(cells(half)) for half in pair), default=None):
            case pair if pair is not None and size(box) > 0.5 * most:
                yield from chain.from_iterable(map(divided, pair))
            case _:
                yield part, grown(box)

    yield from divided((0, 0, *camera.size))


# --- [MATERIALS]


def installed(surface: Input, displacement: Input | None, thickness: Input = None, /) -> bpy.types.Material:
    """Makes a material of a shader and the relief that moves the mesh and shades what the mesh cannot hold."""
    return required(
        emptied(bpy.data.materials.new(NAMESPACE)).bind(
            lambda held: install_surface(held, surface, NAMESPACE, displacement=displacement, thickness=thickness, method="BUMP" if displacement is None else "BOTH")
        )
    )


def faults(listing: Listing, ranges: Mapping[str, Plane], reflectance: float, /) -> tuple[str, ...]:
    """Names what makes a surface void: values that are not finite or leave the limits of their listing, a black surface, or one flat color without relief."""

    def refused(name: str, low: float, high: float, /) -> str | None:
        held = listing.channels[name]
        least, most = -math.inf if held.least is None else held.least, math.inf if held.most is None else held.most
        return None if least - 1e-5 <= low <= high <= most + 1e-5 else f"{name} runs from {low:.4g} to {high:.4g}, outside {least:g} to {most:g}"

    clear = any(float(ranges[name][1, 3]) > 0.0 for name in ("transmission_color", "subsurface_color"))
    shaped = any((held[0] != held[1]).any() for name, held in ranges.items() if name in {"base_color", "conductor", "height", "coat_height"})
    return tuple(
        filter(
            None,
            (
                *(refused(name, float(held[0].min()), float(held[1].max())) for name, held in ranges.items()),
                f"black, with a mean reflectance of {reflectance:.4f}" if reflectance < 0.004 and not clear else None,
                None if shaped else "flat, one color without relief",
            ),
        )
    )


# --- [LIGHT]


def placed(scene: bpy.types.Scene, name: str, data: bpy.types.ID, /) -> bpy.types.Object:
    """Puts an object of its own around some data into the scene."""
    held = bpy.data.objects.new(name, data)
    scene.collection.objects.link(held)
    return held


def square(name: str, side: float, surface: Input, /) -> bpy.types.Mesh:
    """Makes a flat square around the origin, facing up, with a material of its own."""
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata([(-side, -side, 0.0), (side, -side, 0.0), (side, side, 0.0), (-side, side, 0.0)], (), [(0, 1, 2, 3)])
    mesh.materials.append(installed(surface, None))
    return mesh


def bearing(azimuth: float, /) -> float:
    """Radians from the camera's side toward its right, of degrees counted from its right away from it."""
    return math.remainder(math.radians(azimuth + 90.0), math.tau)


def lit(scene: bpy.types.Scene, rig: Rig, span: float, gain: tuple[float, float, float], /) -> None:
    """Lights a scene by a rig in place of the last one, so that a card in the plane reads the same whichever its lamps are, times a gain for each primary.

    Lamps are suns of the angle each spans, which light the whole window alike. A flag shows in what the thing
    reflects and never to the camera.
    """
    lamps = tuple(
        Light(emitter=Sun(), azimuth=bearing(lamp.azimuth), elevation=math.radians(lamp.elevation), size=math.radians(lamp.width), stops=math.log2(lamp.share), temperature=lamp.kelvin)
        for lamp in rig.lamps
        if lamp.share > 0.0
    )
    sky = AmbientLight(temperature=rig.kelvin, stops=math.log2(rig.sky)) if rig.sky > 0.0 else None
    flags = tuple(Card(azimuth=bearing(flag.azimuth), elevation=math.radians(flag.elevation), size=math.radians(flag.width)) for flag in (rig.flag,) if flag is not None)
    metered = placement.Rig(illuminance=rig.illuminance, meter=Angle(elevation=math.pi / 2.0), color_strength=1.0, lights=lamps, ambient=sky, cards=flags)
    red, green, blue = (2.0**metered.exposure * share for share in gain)
    required(place_rig(scene, metered, namespace=NAMESPACE, reach=span, gel=(red, green, blue)))


def ruled(scene: bpy.types.Scene, span: float, depth: float, /) -> None:
    """Hangs a sheet ruled every centimeter behind a surface, which passes the light from behind it."""
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    lines = tuple(values.math("LESS_THAN", values.math("PINGPONG", place[axis], 0.5 * RULING), 0.015 * RULING) for axis in ("X", "Y"))
    paper = values.math("SUBTRACT", 1.0, values.math("MAXIMUM", *lines))
    placed(scene, "backdrop", square("backdrop", 4.0 * span, Expr.of(bpy.types.ShaderNodeBsdfTranslucent, paper))).location = (0.0, 0.0, -depth)


# --- [RENDERING]


def staged(name: str, /) -> bpy.types.Scene:
    """Makes an empty scene that Cycles samples alike wherever a part of a picture lies."""
    scene = bpy.data.scenes.new(name)
    cycles: dict[str, str | int | bool] = {"device": "CPU", "use_denoising": False, "use_adaptive_sampling": False, "samples": SAMPLES}
    required(
        assigned(
            scene,
            {
                ("render", "engine"): "CYCLES",
                ("render", "dither_intensity"): 0.0,
                ("render", "resolution_percentage"): 100,
                ("render", "image_settings", "color_mode"): "RGB",
                ("display_settings", "display_device"): "sRGB",
                ("view_settings", "view_transform"): "Standard",
                **{("cycles", member): value for member, value in cycles.items()},
            },
        )
    )
    return scene


def traced(scene: bpy.types.Scene, part: Box, scratch: Path, /) -> Plane:
    """Traces a part of the picture a scene's camera takes and reads it as the scene wrote it."""
    render, (left, top, right, bottom) = scene.render, part
    columns, rows = render.resolution_x, render.resolution_y
    render.use_border = render.use_crop_to_border = part != (0, 0, columns, rows)
    render.border_min_x, render.border_max_x = (min((edge + 0.5) / columns, 1.0) for edge in (left, right))
    render.border_min_y, render.border_max_y = (min((rows - edge + 0.5) / rows, 1.0) for edge in (bottom, top))
    with tempfile.TemporaryDirectory(dir=scratch) as folder:
        render.filepath = str(Path(folder, f"part{render.file_extension}"))
        bpy.ops.render.render(write_still=True, scene=scene.name)
        image = OpenImageIO.ImageBuf(render.filepath)
        pixels = image.get_pixels(image.spec().format)
    if pixels is None or pixels.shape[:2] != (bottom - top, right - left):
        raise RefusedError(f"Blender wrote {None if pixels is None else pixels.shape} for a part of {right - left} by {bottom - top} pixels", image.geterror())
    return pixels[..., :3]


def carded(rig: Rig, scratch: Path, /) -> tuple[float, float, float]:
    """Reads what a white card lying in the plane, its face to the lamps, shows in a light, from a gray one."""
    scene = staged("card")
    scene.render.image_settings.file_format, scene.render.image_settings.color_depth = "OPEN_EXR", "32"
    placed(scene, "card", square("card", 1.0, Expr.of(bpy.types.ShaderNodeBsdfDiffuse, (GRAY, GRAY, GRAY, 1.0))))
    lit(scene, msgspec.structs.replace(rig, flag=None), 1.0, (1.0, 1.0, 1.0))
    behind = bool(rig.lamps) and all(lamp.elevation < 0.0 for lamp in rig.lamps)
    Camera(width=1.0, away=3.0, elevation=math.radians(-90.0 if behind else 90.0), parallel=True, target=(0.0, 0.0), size=(16, 16)).placed(scene)
    red, green, blue = (traced(scene, (0, 0, 16, 16), scratch).mean((0, 1)) / GRAY).tolist()
    required(remove_rig(scene, namespace=NAMESPACE))
    bpy.data.batch_remove(ids=(scene,))
    return red, green, blue


def written(path: Path, codes: NDArray[numpy.uint8], /) -> None:
    """Writes display codes as a picture that tells nothing of its maker."""
    image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes))
    if not image.write(str(path)):
        raise RefusedError(image.geterror())


def plotted(channel: shots.Channel, plane: Plane, /) -> NDArray[numpy.uint8]:
    """Shows one plane as a picture: color through the sRGB curve, roughness as it is and height from its lowest to its highest."""
    low, high = numpy.percentile(plane, (0.5, 99.5)) if channel is shots.Channel.HEIGHT else (0.0, 1.0)
    shown = numpy.clip((plane - low) / max(float(high - low), 1e-12), 0.0, 1.0)
    return numpy.rint(255.0 * (srgb_oetf(shown) if channel is shots.Channel.COLOR else numpy.repeat(shown[..., None], 3, -1))).astype(numpy.uint8)


def body_of(surface: Surface, window: windows.Window, /) -> Body:
    """Lays a window on what its pictures show: a body, or a panel as thick as they state, going on past them unless they show the whole of it."""
    first, across = window.frames[0], window.across
    whole = first.view is not None and first.view.shot.whole > 0
    match first:
        case Frame(form=shots.Form.OBJECT):
            return solid(across[0], first.thickness or 0.2 * across[0])
        case _:
            return panel(across, surface.covered, first.thickness, around=0.0 if whole else max(0.25 * max(across), 4.0 * (first.thickness or 0.0)), tiled=surface.tiled)


def pictured(surface: Surface, body: Body, window: windows.Window, out: Path, /) -> Report:
    """Draws every lit picture of a window through its camera, in parts where the window holds more texels than fit."""
    scene, (across, down) = staged(NAMESPACE), surface.shape
    slots = placed(scene, NAMESPACE, body.mesh).material_slots
    match window.frames[0]:
        case Frame(backdrop=float(behind), thickness=thickness):
            ruled(scene, max(window.across), behind + (thickness or 0.0))
        case _:
            pass
    parted = across * down > TEXELS and not surface.tiled
    ranges, reflectances, counts = dict[str, Plane](), list[float](), list[int]()
    whites = dict[str, tuple[float, float, float]]()

    def surfaced(laid: Laid, slot: Slot, layer: str, /) -> tuple[bpy.types.ID, ...]:
        """Installs a shader for some faces of the body and returns what that added to the file."""
        before = frozenset((*bpy.data.materials, *bpy.data.images))
        body.charted(layer, laid.extent)
        slots[slot].material = installed(laid.surface, laid.displacement, laid.thickness)
        if body.closed and (slot is Slot.COARSE or not parted):
            slots[Slot.BACK].material = installed(laid.surface, None, laid.thickness)
        reflectances.append(float(laid.maps["base_color" if "color" not in laid.maps.values else "color"][..., :3].mean()))
        for name in laid.maps.values:
            held = laid.maps.reach(name)
            prior = ranges.get(name, held)
            ranges[name] = numpy.stack((numpy.minimum(prior[0], held[0]), numpy.maximum(prior[1], held[1])))
        return tuple(held for held in (*bpy.data.materials, *bpy.data.images) if held not in before)

    def texels(box: Box, /) -> Box:
        """Texels of some cells, with one more on every side for the pixels between two of them."""
        left, top, right, bottom = box
        return max(left * across // CELLS - 1, 0), max(top * down // CELLS - 1, 0), min(-(-right * across // CELLS) + 1, across), min(-(-bottom * down // CELLS) + 1, down)

    def roughed() -> tuple[NDArray[numpy.float64], tuple[int, int]]:
        """Covers the whole window at one texel a vertex, and returns its points as they rise and the cells a detail reaches across and down."""
        laid = rough(surface)
        surfaced(laid, Slot.COARSE, "rough")
        wide, high = (math.ceil(laid.reach * CELLS / span) for span in surface.covered)
        return body.raised(laid.heights) if laid.heights is not None else body.points, (wide, high)

    def pictures(camera: Camera, frames: tuple[tuple[Frame, Rig], ...], divisions: tuple[tuple[Box, Box], ...], scratch: Path, /) -> None:
        """Draws the pictures of one camera part by part, each written once its last part is in."""
        camera.placed(scene)
        scene.render.use_persistent_data = len(frames) > 1
        canvases = dict[str, NDArray[numpy.uint8]]()
        for part, box in divisions:
            added = surfaced(fine(surface, texels(box)), Slot.FINE, "fine")
            body.slotted(box)
            left, top, right, bottom = part
            for frame, rig in frames:
                reading = readings[rig]
                white = frame.white or reading
                gain = white[0] / max(reading[0], 1e-6), white[1] / max(reading[1], 1e-6), white[2] / max(reading[2], 1e-6)
                whites[frame.file] = white
                lit(scene, rig, max(camera.width, camera.width * frame.rows / frame.columns), gain)
                canvas = canvases.setdefault(frame.file, numpy.empty((frame.rows, frame.columns, 3), numpy.uint8))
                canvas[top:bottom, left:right] = traced(scene, part, scratch)
                if part is divisions[-1][0]:
                    written(out / frame.file, canvases.pop(frame.file))
            bpy.data.batch_remove(ids=added)

    points, margin = roughed() if parted else (body.points, (0, 0))
    with tempfile.TemporaryDirectory() as folder:
        scratch = Path(folder)
        taken = tuple((frame, rig) for frame in window.frames if (rig := frame.lighting) is not None)
        readings = {rig: carded(rig, scratch) for rig in dict.fromkeys(rig for _, rig in taken)}
        for camera, frames in grouped((Camera.of(frame, window), (frame, rig)) for frame, rig in taken).items():
            divisions = tuple(parts(camera, points, camera.faced(body.points[body.inner]), across * down, margin)) if parted else (((0, 0, *camera.size), (0, 0, CELLS, CELLS)),)
            counts.append(len(divisions))
            pictures(camera, frames, divisions, scratch)
    return Report(
        faults=faults(surface.former.listing, ranges, reflectances[0]) if isinstance(surface, Formed) else (),
        motion=surface.moved() if isinstance(surface, Formed) and window.frames[0].moving and window.frames[0].index in {None, 0} else {},
        whites=whites,
        output_transform=scene.display_settings.display_device,
        settings={
            **{name.removeprefix("use_"): str(resolve_path(scene, ("cycles", name), coerce=True)) for name in ("device", "use_denoising", "samples")},
            "exposure": str(scene.view_settings.exposure),
            "gamma": str(scene.view_settings.gamma),
            "look": scene.view_settings.look,
            "view_transform": scene.view_settings.view_transform,
            "parts": str(max(counts)),
        },
    )


def drawn(folder: Path, out: Path, /) -> Report:
    """Draws the pictures of a job and saves the planes behind its maps and crops beside them."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    job = msgspec.json.decode((folder / "job.json").read_bytes(), type=Job)
    window, view, built = job.window, job.window.frames[0].view, folder.parents[1]
    tiled = job.covered is not None and view is not None and view.shot.whole > 1
    match job.covered:
        case None:
            former: Former = required(SurfaceLibrary.open(built)) if (built / "surface.so").is_file() else Evaluator.open(built)
            surface: Surface = Formed(former=former, window=window)
        case covered:
            surface = required(Scanned.read((folder / "maps").iterdir(), covered, job.relief, tiled=tiled))
    shown = tuple(frame for frame in window.frames if frame.channel is not None)
    planes = seen(surface) if shown or window.frames[0].crop else {}
    for channel, plane in planes.items():
        numpy.save(out / f"{channel}.npy", plane, allow_pickle=False)
    for frame in shown:
        if frame.channel in planes:
            written(out / frame.file, plotted(frame.channel, planes[frame.channel]))
    report = pictured(surface, body_of(surface, window), window, out) if len(shown) < len(window.frames) else Report()
    return msgspec.structs.replace(report, renderer=f"Blender {bpy.app.version_string} {bpy.app.build_hash.decode()} CYCLES")


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def entered(folder: Path, out: Path, /) -> None:
    """Writes the report of a job beside its pictures, or what refused it."""
    try:
        report = drawn(folder, out)
    except RefusedError as refused:
        report = Report(refused=tuple(filter(None, map(str, refused.args))) or ("refused without a reason",))
    (out / "report.json").write_bytes(msgspec.json.encode(report))


entered(*map(Path, sys.argv[-2:]))
