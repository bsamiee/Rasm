"""Draws one window: a surface formed or mapped, laid on a panel or around a body, in the light and through the camera of each picture. Blender runs it as a script, a job's folder and that of its answer last in its arguments."""

from collections.abc import Iterator, Mapping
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

from rasm.datablocks.rna.structs import resolve_path
from rasm.datablocks.rna.writes import assigned
from rasm.mahak.rendering.drawings import Job, Relief, Report
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import Rig
from rasm.mahak.views.shots import Channel, Form
from rasm.mahak.views.windows import Window
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import DisplacementMap, Textured
from rasm.nodes.expressions import terms
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf, srgb_oetf, xyz_to_oklab
from rasm.rasters.files.buffers import by_rows
from rasm.records.faults import combined, Outcome
from rasm.records.mappings import grouped
from rasm.textures.materials.channels import MapKind
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import MaterialMaps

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
    """A camera over the middle of a window, by the meters its columns span, its distance, its height in radians and the place it looks at."""

    width: float
    away: float
    elevation: float
    parallel: bool
    target: tuple[float, float]
    size: tuple[int, int]

    @classmethod
    def of(cls, frame: Frame, window: Window, /) -> Self:
        """Takes the camera of a picture, square on where it states no elevation and three spans off where it states no distance."""
        width, height = frame.width or window.across, (frame.width or window.across) * frame.rows / frame.columns
        elevation = 90.0 if frame.elevation is None else frame.elevation
        square = elevation >= 90.0
        return cls(
            width=width,
            away=frame.distance or 3.0 * max(width, height),
            elevation=math.radians(elevation),
            parallel=square and frame.distance is None,
            target=(0.5 * (width - window.across), 0.5 * (window.across - height)) if square and frame.form is not Form.OBJECT else (0.0, 0.0),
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
        return numpy.asarray(((normal * sight).sum(-1) > -0.2 * size * numpy.linalg.vector_norm(sight, axis=-1)) & (size > 0.02 * size.max()), numpy.bool)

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

    `ranges` hold the least and most value of each property, `heights` the meters each vertex of the window rises
    and `reach` those light and relief carry a detail over.
    """

    surface: Term
    displacement: Term | None
    thickness: Term = None
    extent: Extent
    ranges: Mapping[str, Plane] = {}
    reflectance: float = 1.0
    heights: Plane | None = None
    reach: float = 0.0


class Surface(Protocol):
    """What lies in a window. `texels` is its side, 0 where the surface is only ever laid whole."""

    @property
    def texels(self) -> int:
        """Side of the window in texels a part can be asked for by."""

    @property
    def covered(self) -> tuple[float, float]:
        """Meters it lies over from the window's corner."""

    def laid(self, area: Box, layer: str, /) -> Laid:
        """Shades an area of the window at its own texels."""

    def coarse(self, layer: str, /) -> Laid:
        """Shades the whole window at one texel a vertex, its heights those the full texels give each vertex."""

    def planes(self) -> dict[Channel, Plane]:
        """Color, roughness and height in meters over the window."""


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

    def baked(self, origin: tuple[float, float], pitch: float, shape: tuple[int, int], properties: tuple[str, ...], /) -> MaterialMaps:
        """Evaluates texels of a pitch in meters from a corner, rows side by side, and holds a plane for a property only where it varies."""
        rows, columns = shape
        appearance = {"color": slice(self.lanes - 4, self.lanes - 1), "resolved_roughness": slice(self.lanes - 1, self.lanes)}
        places = {name: appearance.get(name, slice(held.property, held.property + held.lanes)) for name in properties for held in (self.listing.channels[name],)}
        across, down = (numpy.asarray(corner + (numpy.arange(count) + 0.5) * pitch, numpy.float32) for corner, count in ((origin[0], columns), (origin[1], rows)))
        planes = {name: numpy.empty((rows, columns, place.stop - place.start), numpy.float32) for name, place in places.items()}
        varied = {name: numpy.zeros(rows, numpy.bool) for name in places}

        def sampled(band: "slice[int, int, None]", /) -> Plane:
            points = numpy.stack(numpy.meshgrid(across, down[band]), -1)
            samples = numpy.empty((*points.shape[:2], self.lanes), numpy.float32)
            self.library.texels_formed(points.ctypes.data, points.shape[0] * points.shape[1], pitch, samples.ctypes.data)
            return samples

        start = sampled(numpy.s_[0:1])[0, 0].copy()

        def formed(band: "slice[int, int, None]", /) -> None:
            samples = sampled(band)
            for name, place in places.items():
                differs = (samples[..., place] != start[place]).any((1, 2))
                varied[name][band] = differs
                if differs.any():
                    planes[name][band] = samples[..., place]

        by_rows(formed, rows, columns * self.lanes)
        for name, differs in varied.items():
            if differs.any():
                planes[name][~differs] = start[places[name]]
        return MaterialMaps(self.listing, {name: planes[name] if varied[name].any() else start[place][None, None] for name, place in places.items()}, shape)


class Formed(msgspec.Struct, frozen=True, kw_only=True):
    """A window of a surface its evaluator forms at any place and pitch, so an area of it holds the texels the whole would."""

    evaluator: Evaluator
    window: Window

    @property
    def texels(self) -> int:
        """Side of the window in texels."""
        return self.window.texels

    @property
    def covered(self) -> tuple[float, float]:
        """The whole window, as a surface formed anywhere has no end."""
        return self.window.across, self.window.across

    def baked(self, area: Box, properties: tuple[str, ...], /) -> MaterialMaps:
        """Evaluates an area on the texel grid of the window."""
        (left, top, right, bottom), pitch = area, self.window.across / self.window.texels
        x, y = self.window.origin
        return self.evaluator.baked((x + left * pitch, y + top * pitch), pitch, (bottom - top, right - left), properties)

    @staticmethod
    def shaded(maps: MaterialMaps, layer: str, extent: Extent, /, *, heights: Plane | None = None) -> Laid:
        """Builds the shader of evaluated planes."""
        shader = SurfaceFields.from_maps(msgspec.structs.replace(maps, uv_map=layer), name=layer).outputs(1.0)
        scattered = maps["subsurface_color"][..., 3].max() > 0.0
        return Laid(
            surface=shader["surface"],
            displacement=shader["displacement"],
            thickness=shader.get("thickness"),
            extent=extent,
            ranges={name: numpy.stack((plane.min((0, 1)), plane.max((0, 1)))) for name, plane in maps.values.items()},
            reflectance=float(maps["color"][..., :3].mean()),
            heights=heights,
            reach=0.0 if heights is None else 2.0 * (float(numpy.ptp(heights)) + float(maps["subsurface_radius_scale"][..., :3].max()) * scattered),
        )

    @property
    def shading(self) -> tuple[str, ...]:
        """Properties a shader is built from, with the color a texel shows."""
        return *self.evaluator.listing.stored, "color"

    def laid(self, area: Box, layer: str, /) -> Laid:
        """Shades an area of the window at its own texels."""
        (left, top, right, bottom), pitch = area, self.window.across / self.window.texels
        return self.shaded(self.baked(area, self.shading), layer, (left * pitch, top * pitch, right * pitch, bottom * pitch))

    def coarse(self, layer: str, /) -> Laid:
        """Shades the whole window at one texel a vertex, its heights those the full texels give each vertex."""
        cell, (x, y) = self.window.across / CELLS, self.window.origin
        maps = self.evaluator.baked((x - 0.5 * cell, y - 0.5 * cell), cell, (CELLS + 1, CELLS + 1), self.shading)
        heights = self.rested()
        laid = {"height": heights[..., None], "coat_height": heights[..., None] + maps["coat_height"] - maps["height"]}
        edge = self.window.across + 0.5 * cell
        return self.shaded(MaterialMaps(maps.listing, {**maps.values, **laid}, maps.shape), layer, (-0.5 * cell, -0.5 * cell, edge, edge), heights=heights)

    def rested(self) -> Plane:
        """Heights a renderer reads for each vertex between the full texels around it, formed a few rows at a time."""
        side = self.window.texels
        at = numpy.clip(numpy.arange(CELLS + 1) * side / CELLS - 0.5, 0.0, side - 1.0)
        first = numpy.minimum(at.astype(numpy.intp), side - 2)
        share = (at - first).astype(numpy.float32)

        def between(rows: tuple[int, ...], /) -> Plane:
            low, high = int(first[rows[0]]), int(first[rows[-1]]) + 2
            plane = numpy.broadcast_to(self.baked((0, low, side, high), ("height",))["height"][..., 0], (high - low, side))
            across = plane[:, first] * (1.0 - share) + plane[:, first + 1] * share
            held, weight = first[list(rows)] - low, share[list(rows), None]
            return across[held] * (1.0 - weight) + across[held + 1] * weight

        return numpy.concatenate(tuple(map(between, batched(range(CELLS + 1), RINGS))))

    def planes(self) -> dict[Channel, Plane]:
        """Color, roughness and height in meters over the window."""
        side = self.window.texels
        maps = self.baked((0, 0, side, side), ("color", "resolved_roughness", "coat_height"))
        lanes = {Channel.COLOR: maps["color"], Channel.ROUGHNESS: maps["resolved_roughness"][..., 0], Channel.HEIGHT: maps["coat_height"][..., 0]}
        return {channel: numpy.broadcast_to(plane, (side, side, *plane.shape[2:])) for channel, plane in lanes.items()}

    def moved(self) -> dict[str, float]:
        """Measures what a closing camera changes: the mean color of one area between texels of 0.25, 1 and 4 mm, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""
        (x, y), pitch = self.window.origin, self.window.across / self.window.texels
        means = numpy.array([self.evaluator.baked((x, y), 0.064 / side, (side, side), ("color",))["color"][..., :3].mean((0, 1)) for side in (256, 64, 16)])
        shifted = [xyz_to_oklab(self.evaluator.baked((x + shift * pitch / 16.0, y), pitch, (SMALLEST, SMALLEST), ("color",))["color"][..., :3] @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}


class Mapped(msgspec.Struct, frozen=True, kw_only=True):
    """A window of a map set, whose files Blender reads whole as they hold no more texels than were photographed."""

    texture: Textured
    relief: Relief
    covered: tuple[float, float]

    @property
    def texels(self) -> int:
        """No part of a map set is laid alone."""
        return 0

    def laid(self, _: Box, layer: str, /) -> Laid:
        """Shades the window with its maps."""
        displacement = DisplacementMap(scale=self.relief.meters, midlevel=self.relief.datum) if self.relief.meters > 0.0 else None
        surface, displaced = msgspec.structs.replace(self.texture, displacement=displacement, uv_map=layer).shader()
        return Laid(surface=surface, displacement=displaced, extent=(0.0, 0.0, *self.covered))

    def coarse(self, layer: str, /) -> Laid:
        """Shades the window with its maps."""
        return self.laid((0, 0, 0, 0), layer)

    def planes(self) -> dict[Channel, Plane]:
        """Color, roughness and height in meters the maps hold."""
        wanted = {MapKind.BASE_COLOR, MapKind.ROUGHNESS, MapKind.GLOSS, MapKind.DISPLACEMENT}

        def loaded(kind: MapKind, path: str, /) -> Plane:
            image = OpenImageIO.ImageBuf(path)
            plane = numpy.asarray(image.get_pixels(OpenImageIO.FLOAT), numpy.float32)
            encoded = kind is MapKind.BASE_COLOR and image.spec().format.basetype in {OpenImageIO.UINT8, OpenImageIO.UINT16}
            return srgb_eotf(plane).astype(numpy.float32) if encoded else plane

        images = {kind: loaded(kind, path) for kind, path in self.texture.maps.items() if kind in wanted or wanted.intersection(kind.lanes.values())}
        held = {role: image[..., index : index + 1] for kind, image in images.items() for index, role in kind.lanes.items() if role in wanted} | images
        return {
            channel: read(held[kind])
            for channel, kind, read in (
                (Channel.COLOR, MapKind.BASE_COLOR, lambda plane: plane[..., :3] if plane.shape[-1] > 2 else numpy.repeat(plane[..., :1], 3, -1)),
                (Channel.ROUGHNESS, MapKind.GLOSS, lambda plane: 1.0 - plane[..., 0]),
                (Channel.ROUGHNESS, MapKind.ROUGHNESS, lambda plane: plane[..., 0]),
                (Channel.HEIGHT, MapKind.DISPLACEMENT, lambda plane: self.relief.meters * (plane[..., 0] - self.relief.datum)),
            )
            if kind in held
        }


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
    def inner(self) -> tuple[slice, slice]:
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

    def slotted(self, box: Box | None, /) -> None:
        """Gives the cells of a box the fine material and the rest the coarse one, or all of them the fine one."""
        rows, columns = len(self.down) - 1, len(self.across) - 1
        slots = numpy.full((rows, columns), Slot.FINE if box is None else Slot.COARSE, numpy.int32)
        match box:
            case (left, top, right, bottom):
                slots[self.start + top : self.start + bottom, self.start + left : self.start + right] = Slot.FINE
            case None:
                pass
        self.mesh.polygons.foreach_set("material_index", memoryview(numpy.concatenate((slots.ravel(), numpy.full(self.closed, Slot.BACK, numpy.int32)))))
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


def panel(across: float, covered: tuple[float, float], thickness: float | None, /, *, around: float, tiled: bool) -> Body:
    """Lays a window on a flat sheet, or on a slab of a thickness in meters.

    Seen square on, the sheet goes on past the picture by `around` meters on every side, in cells that grow and on
    the window mirrored at its edges, so relief there still shades the picture and light inside a slab leaves it as
    from a wide one.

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

    spans = (across, across) if tiled else tuple(across if math.isclose(held, across, rel_tol=1e-6) else held for held in covered)
    x, y = map(steps, spans)
    points = numpy.dstack((*numpy.meshgrid(x - 0.5 * across, 0.5 * across - y), numpy.zeros((len(y), len(x)))))
    if thickness is not None:
        points[[0, -1], :, 2] = points[:, [0, -1], 2] = -thickness
    return Body.of(points, read(x, spans[0]), read(y, spans[1]), closed=thickness is not None)


def solid(across: float, depth: float, /) -> Body:
    """Lays a window around a closed slab half as wide, the surface running over its rounded rim and down sides a break left uneven."""
    steps = numpy.linspace(0.0, across, CELLS + 1)
    plane, half, radius = numpy.stack(numpy.meshgrid(steps - 0.5 * across, 0.5 * across - steps), -1), 0.25 * across, 0.02 * across
    waves, turns = numpy.arange(1, 25), numpy.random.default_rng(1).uniform(0.0, math.tau, (2, 2, 24))

    def broken(axis: int, /) -> NDArray[numpy.float64]:
        along, side = plane[..., 1 - axis] / half, (plane[..., axis] > 0.0).astype(int)
        return numpy.asarray(half * (1.0 - 0.015 * numpy.abs(numpy.sin(numpy.multiply.outer(along, waves) + turns[axis, side]) / waves**0.8).sum(-1)), dtype=numpy.float64)

    edge = numpy.stack((broken(0), broken(1)), -1)
    past = numpy.maximum(numpy.abs(plane) - (edge - radius), 0.0)
    bend = numpy.minimum(past / radius, math.pi / 2.0)
    down = radius * (1.0 - numpy.cos(bend)) + numpy.maximum(past - radius * math.pi / 2.0, 0.0)
    flat = numpy.sign(plane) * (numpy.minimum(numpy.abs(plane), edge - radius) + radius * numpy.sin(bend))
    return Body.of(numpy.dstack((flat, -numpy.minimum(down.max(-1), depth))), steps, steps, closed=True)


# --- [PARTS]


def parts(camera: Camera, points: NDArray[numpy.float64], faced: NDArray[numpy.bool], texels: int, reach: float, cell: float, /) -> Iterator[tuple[Box, Box]]:
    """Divides a picture until the surface each part sees fits in memory at full texels.

    Each part comes with the cells of the window laid at full texels for it: those lying open to the camera that its pixels
    see, raised as they are, and as many around them as light and relief reach over and memory allows.

    Yields:
        Left, top, right and bottom of a part in pixels, and of its cells.
    """
    x, y = camera.seen(points)
    low_x, low_y, high_x, high_y = (
        reach_of.reduce((held[:-1, :-1], held[1:, :-1], held[:-1, 1:], held[1:, 1:])) for reach_of, held in ((numpy.minimum, x), (numpy.minimum, y), (numpy.maximum, x), (numpy.maximum, y))
    )
    most = TEXELS * (CELLS / texels) ** 2

    def cells(part: Box, /) -> Box:
        left, top, right, bottom = part
        seen = faced & (high_x >= left - 1) & (low_x <= right + 1) & (high_y >= top - 1) & (low_y <= bottom + 1)
        rows, columns = numpy.flatnonzero(seen.any(1)), numpy.flatnonzero(seen.any(0))
        return (int(columns[0]), int(rows[0]), int(columns[-1]) + 1, int(rows[-1]) + 1) if rows.size else (0, 0, 1, 1)

    def size(box: Box, /) -> int:
        return (box[2] - box[0]) * (box[3] - box[1])

    def grown(box: Box, /) -> Box:
        around = box[2] - box[0] + box[3] - box[1]
        room = (math.sqrt(around**2 + 4.0 * max(most - size(box), 0.0)) - around) / 4.0
        margin = min(math.ceil(reach / cell), int(room))
        return max(box[0] - margin, 0), max(box[1] - margin, 0), min(box[2] + margin, CELLS), min(box[3] + margin, CELLS)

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


def installed(surface: Term, displacement: Term | None, thickness: Term = None, /) -> bpy.types.Material:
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


def square(name: str, side: float, surface: Term, /) -> bpy.types.Mesh:
    """Makes a flat square around the origin, facing up, with a material of its own."""
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata([(-side, -side, 0.0), (side, -side, 0.0), (side, side, 0.0), (-side, side, 0.0)], (), [(0, 1, 2, 3)])
    mesh.materials.append(installed(surface, None))
    return mesh


def lit(scene: bpy.types.Scene, rig: Rig, span: float, gain: tuple[float, float, float], /) -> None:
    """Replaces the lamps of a scene by a rig that puts the same light on a card facing its lamps whichever they are, times a gain for each primary.

    Lamps are suns of the angle each spans, which light the whole window alike. A flag shows in what the thing
    reflects and never to the camera.

    Raises:
        TypeError: Blender made another kind of lamp.
    """
    previous = tuple(held for held in scene.objects if held.name.startswith("lit"))
    bpy.data.batch_remove(ids=(*previous, *(held.data for held in previous if held.data is not None)))
    world = scene.world or required(emptied(bpy.data.worlds.new("sky")))
    color, level = terms.vector("MULTIPLY", Expr.of(bpy.types.ShaderNodeBlackbody, rig.kelvin), gain), max(gain) or 1.0
    sky = lower_expressions(bpy.types.ShaderNodeTree, Expr.of(bpy.types.ShaderNodeOutputWorld, Expr.of(bpy.types.ShaderNodeBackground, color, rig.sky)))
    required(combined(sky, tree_of(world)).bind(lambda nodes, tree: reconcile_tree(nodes, tree, NAMESPACE)))
    scene.world = world
    for lamp in rig.lamps:
        toward = Vector(lamp.direction)
        match bpy.data.lights.new("lit", "SUN"):
            case bpy.types.SunLight() as sun:
                sun.energy, sun.angle, sun.use_temperature, sun.temperature = level * lamp.share * math.pi / max(abs(toward.z), 0.05), math.radians(lamp.width), True, lamp.kelvin
                sun.color = tuple(share / level for share in gain)
                placed(scene, "lit", sun).rotation_euler = toward.to_track_quat("Z", "Y").to_euler()
            case refused:
                raise TypeError(refused)
    if rig.flag is not None:
        facing = Vector(rig.flag.direction)
        card = placed(scene, "lit", square("lit", 2.0 * span * math.tan(math.radians(rig.flag.width) / 2.0), None))
        card.location, card.rotation_euler, card.visible_camera = 2.0 * span * facing, facing.to_track_quat("Z", "Y").to_euler(), False


def ruled(scene: bpy.types.Scene, span: float, depth: float, /) -> None:
    """Hangs a sheet ruled every centimeter behind a surface, which passes the light from behind it."""
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    lines = tuple(terms.math("LESS_THAN", terms.math("PINGPONG", place[axis], 0.5 * RULING), 0.015 * RULING) for axis in ("X", "Y"))
    paper = terms.math("SUBTRACT", 1.0, terms.math("MAXIMUM", *lines))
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
    render.filepath = str(scratch / f"part{render.file_extension}")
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
    bpy.data.batch_remove(ids=(scene,))
    return red, green, blue


def written(path: Path, codes: NDArray[numpy.uint8], /) -> None:
    """Writes display codes as a picture that tells nothing of its maker."""
    image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes))
    if not image.write(str(path)):
        raise RefusedError(image.geterror())


def plotted(channel: Channel, plane: Plane, /) -> NDArray[numpy.uint8]:
    """Shows one plane as a picture: color through the sRGB curve, roughness as it is and height from its lowest to its highest."""
    low, high = numpy.percentile(plane, (0.5, 99.5)) if channel is Channel.HEIGHT else (0.0, 1.0)
    shown = numpy.clip((plane - low) / max(float(high - low), 1e-12), 0.0, 1.0)
    return numpy.rint(255.0 * (srgb_oetf(shown) if channel is Channel.COLOR else numpy.repeat(shown[..., None], 3, -1))).astype(numpy.uint8)


def body_of(surface: Surface, window: Window, /) -> Body:
    """Lays a window on what its pictures show: a body, or a panel as thick as they state, going on past those taken square on."""
    first, across = window.frames[0], window.across
    whole = first.view.shot.whole if first.view is not None else 0
    square_on = first.elevation is None or first.elevation >= 90.0
    match first:
        case Frame(form=Form.OBJECT):
            return solid(across, first.thickness or 0.2 * across)
        case _:
            around = max(0.25 * across, 4.0 * (first.thickness or 0.0)) if square_on and not whole else 0.0
            return panel(across, surface.covered, first.thickness, around=around, tiled=isinstance(surface, Mapped) and whole > 1)


def pictured(surface: Surface, window: Window, out: Path, /) -> Report:
    """Draws every lit picture of a window through its camera, in parts where the window holds more texels than fit."""
    scene, body, side = staged(NAMESPACE), body_of(surface, window), surface.texels
    slots = placed(scene, NAMESPACE, body.mesh).material_slots
    match window.frames[0]:
        case Frame(backdrop=float(behind), thickness=thickness):
            ruled(scene, window.across, behind + (thickness or 0.0))
        case _:
            pass
    parted = side**2 > TEXELS
    ranges, reflectances, counts = dict[str, Plane](), list[float](), list[int]()
    readings, whites = dict[object, tuple[float, float, float]](), dict[str, tuple[float, float, float]]()

    def surfaced(laid: Laid, slot: Slot, layer: str, /) -> tuple[bpy.types.ID, ...]:
        """Installs a shader for some faces of the body and returns what that added to the file."""
        before = frozenset((*bpy.data.materials, *bpy.data.images))
        body.charted(layer, laid.extent)
        slots[slot].material = installed(laid.surface, laid.displacement, laid.thickness)
        if body.closed and (slot is Slot.COARSE or not parted):
            slots[Slot.BACK].material = installed(laid.surface, None, laid.thickness)
        reflectances.append(laid.reflectance)
        for name, held in laid.ranges.items():
            prior = ranges.get(name, held)
            ranges[name] = numpy.stack((numpy.minimum(prior[0], held[0]), numpy.maximum(prior[1], held[1])))
        return tuple(held for held in (*bpy.data.materials, *bpy.data.images) if held not in before)

    def texels(box: Box | None, /) -> Box:
        """Texels of some cells, with one more on every side for the pixels between two of them."""
        match box:
            case (left, top, right, bottom):
                return max(left * side // CELLS - 1, 0), max(top * side // CELLS - 1, 0), min(-(-right * side // CELLS) + 1, side), min(-(-bottom * side // CELLS) + 1, side)
            case None:
                return 0, 0, side, side

    def roughed() -> tuple[NDArray[numpy.float64], float]:
        """Covers the whole window at one texel a vertex, and returns its points as they rise and the meters a detail reaches."""
        laid = surface.coarse("rough")
        surfaced(laid, Slot.COARSE, "rough")
        return body.raised(laid.heights) if laid.heights is not None else body.points, laid.reach

    def pictures(camera: Camera, frames: tuple[Frame, ...], divisions: tuple[tuple[Box, Box | None], ...], scratch: Path, /) -> None:
        """Draws the pictures of one camera part by part, each written once its last part is in."""
        camera.placed(scene)
        scene.render.use_persistent_data = len(frames) > 1
        canvases = dict[str, NDArray[numpy.uint8]]()
        for part, box in divisions:
            added = surfaced(surface.laid(texels(box), "fine"), Slot.FINE, "fine")
            body.slotted(box)
            left, top, right, bottom = part
            for frame, rig in ((frame, frame.lighting) for frame in frames):
                if rig is None:
                    continue
                reading = readings[frame.light, frame.rig]
                white = frame.white or reading
                gain = white[0] / max(reading[0], 1e-6), white[1] / max(reading[1], 1e-6), white[2] / max(reading[2], 1e-6)
                whites[frame.file] = white
                lit(scene, rig, max(camera.width, camera.width * frame.rows / frame.columns), gain)
                canvas = canvases.setdefault(frame.file, numpy.empty((frame.rows, frame.columns, 3), numpy.uint8))
                canvas[top:bottom, left:right] = traced(scene, part, scratch)
                if part is divisions[-1][0]:
                    written(out / frame.file, canvases.pop(frame.file))
            bpy.data.batch_remove(ids=added)

    points, reach = roughed() if parted else (body.points, 0.0)
    with tempfile.TemporaryDirectory() as folder:
        scratch = Path(folder)
        for frame in window.frames:
            if frame.lighting is not None and (frame.light, frame.rig) not in readings:
                readings[frame.light, frame.rig] = carded(frame.lighting, scratch)
        for camera, frames in grouped((Camera.of(frame, window), frame) for frame in window.frames if frame.lighting is not None).items():
            divisions = tuple(parts(camera, points, camera.faced(body.points[body.inner]), side, reach, window.across / CELLS)) if parted else (((0, 0, *camera.size), None),)
            counts.append(len(divisions))
            pictures(camera, frames, divisions, scratch)
    return Report(
        faults=faults(surface.evaluator.listing, ranges, reflectances[0]) if isinstance(surface, Formed) else (),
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
    window, unused = job.window, tuple[Path, ...]()
    match job:
        case Job(relief=Relief() as relief, covered=(_, _) as covered):
            texture, unused = required(Textured.from_paths(sorted((folder / "maps").iterdir())))
            surface: Surface = Mapped(texture=texture, relief=relief, covered=covered)
        case _:
            surface = Formed(evaluator=Evaluator.open(folder.parents[1]), window=window)
    shown = tuple(frame for frame in window.frames if frame.channel is not None)
    planes = surface.planes() if shown or window.frames[0].crop else {}
    for channel, plane in planes.items():
        numpy.save(out / f"{channel}.npy", plane, allow_pickle=False)
    for frame in shown:
        if frame.channel in planes:
            written(out / frame.file, plotted(frame.channel, planes[frame.channel]))
    report = pictured(surface, window, out) if len(shown) < len(window.frames) else Report()
    return msgspec.structs.replace(report, omitted=tuple(f"unused map {file.name}" for file in unused), renderer=f"Blender {bpy.app.version_string} {bpy.app.build_hash.decode()} CYCLES")


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def entered(folder: Path, out: Path, /) -> None:
    """Writes the report of a job beside its pictures, or what refused it."""
    try:
        report = drawn(folder, out)
    except RefusedError as refused:
        report = Report(refused=tuple(filter(None, map(str, refused.args))) or ("refused without a reason",))
    (out / "report.json").write_bytes(msgspec.json.encode(report))


entered(*map(Path, sys.argv[-2:]))
