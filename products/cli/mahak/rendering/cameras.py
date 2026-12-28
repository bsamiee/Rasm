"""Scene cameras, 3D-to-pixel projection, visibility culling, and tiled view partitioning."""

from collections.abc import Iterator
from functools import reduce
from itertools import chain
import math
from typing import Self

import bpy
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.objects import create_object
from rasm.mahak.rendering.meshes import Box
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.regions import SurfaceRegion
from rasm.records.transactions import unwrap

# --- [TYPES] ----------------------------------------------------------------------------


class SceneCamera(msgspec.Struct, frozen=True, kw_only=True):
    """Orthographic (`nearness == 0`) or perspective camera looking at a target on a surface region."""

    size: tuple[int, int]
    width: float
    elevation: float
    target: tuple[float, float]
    away: float
    nearness: float

    @classmethod
    def from_frame(cls, frame: Frame, region: SurfaceRegion, /) -> Self:
        """Constructs a camera matching `frame` over `region`."""
        (wide, high), (right, down) = region.size, region.target
        return cls(
            size=(frame.columns, frame.rows),
            width=frame.width,
            elevation=math.radians(frame.elevation),
            target=(right - 0.5 * wide, 0.5 * high - down),
            away=frame.distance or 3.0 * max(wide, high),
            nearness=0.0 if frame.distance is None else 1.0 / frame.distance,
        )

    @property
    def direction(self) -> tuple[float, float, float]:
        """Unit vector pointing from target toward the camera."""
        return 0.0, -math.cos(self.elevation), math.sin(self.elevation)

    def attach_to(self, scene: bpy.types.Scene, /) -> None:
        """Creates and assigns this camera as `scene.camera` and sets render resolution."""
        data = bpy.data.cameras.new("camera")
        data.type, data.sensor_fit = "PERSP" if self.nearness else "ORTHO", "HORIZONTAL"
        data.ortho_scale, data.angle = self.width, 2.0 * math.atan(0.5 * self.width / self.away)
        data.clip_start, data.clip_end = 0.01 * self.away, 100.0 * self.away
        held = unwrap(create_object("camera", data, scene.collection))
        held.location, held.rotation_euler = Vector((*self.target, 0.0)) + self.away * Vector(self.direction), (0.5 * math.pi - self.elevation, 0.0, 0.0)
        scene.camera, (scene.render.resolution_x, scene.render.resolution_y) = held, self.size

    # --- [TILING]

    def project(self, points: NDArray[numpy.float64], /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Projects 3D surface points into pixel coordinates `(x, y)` from top-left."""
        across, along, up = points[..., 0] - self.target[0], points[..., 1] - self.target[1], points[..., 2]
        sine, cosine = math.sin(self.elevation), math.cos(self.elevation)
        scale = self.size[0] / self.width / (1.0 - self.nearness * (up * sine - along * cosine))
        return 0.5 * self.size[0] + across * scale, 0.5 * self.size[1] - (along * sine + up * cosine) * scale

    def visible_cells(self, points: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
        """Boolean mask of grid quads facing toward the camera."""
        normal = numpy.cross(points[1:, 1:] - points[:-1, :-1], points[:-1, 1:] - points[1:, :-1])
        sight = numpy.add(self.direction, self.nearness * numpy.subtract((*self.target, 0.0), points[1:, 1:]))
        return numpy.asarray((normal * sight).sum(-1) > 0.0, numpy.bool)

    def partition_tiles(self, visible: NDArray[numpy.bool], points: NDArray[numpy.float64], max_cells: float, margin: tuple[int, int], /) -> Iterator[tuple[Box, Box]]:
        """Recursively splits the viewport into `(pixel_box, cell_box)` tiles bounded by `max_cells`."""
        corners = numpy.stack(self.project(points))
        around = corners[:, :-1, :-1], corners[:, 1:, :-1], corners[:, :-1, 1:], corners[:, 1:, 1:]
        lows, highs = reduce(numpy.minimum, around), reduce(numpy.maximum, around)

        def cell_bounds(part: Box, /) -> Box:
            inside = ((high >= first - 1) & (low <= last + 1) for (first, last), low, high in zip(part, lows, highs, strict=True))
            shown = numpy.logical_and.reduce((visible, *inside))
            columns, rows = (numpy.flatnonzero(shown.any(axis)).tolist() or [0] for axis in (0, 1))
            return (columns[0], columns[-1] + 1), (rows[0], rows[-1] + 1)

        def cell_count(box: Box, /) -> int:
            return math.prod(last - first for first, last in box)

        def expand_margin(box: Box, /) -> Box:
            (wide, high), room = (last - first for first, last in box), max(max_cells - cell_count(box), 0.0)
            beside = wide * margin[1] + high * margin[0]
            share = min(1.0, room / max(beside + math.sqrt(beside**2 + 4.0 * math.prod(margin) * room), 1.0))
            columns, rows = ((max(first - int(share * reach), 0), min(last + int(share * reach), end)) for (first, last), reach, end in zip(box, margin, reversed(visible.shape), strict=True))
            return columns, rows

        def split_halves(part: Box, /) -> Iterator[tuple[Box, Box]]:
            across, down = part
            (left, right), (upper, lower) = (((first, (first + last) // 2), ((first + last) // 2, last)) for first, last in part)
            sides = ((left, down), (right, down)), ((across, upper), (across, lower))
            return (pair for pair, (first, last) in zip(sides, part, strict=True) if last - first > 64)

        def subdivide(part: Box, /) -> Iterator[tuple[Box, Box]]:
            box = cell_bounds(part)
            match tuple(split_halves(part)) if cell_count(box) > 0.5 * max_cells else ():
                case ():
                    yield part, expand_margin(box)
                case pairs:
                    yield from chain.from_iterable(map(subdivide, min(pairs, key=lambda pair: sum(cell_count(cell_bounds(half)) for half in pair))))

        yield from subdivide(((0, self.size[0]), (0, self.size[1])))
