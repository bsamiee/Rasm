"""Cameras over a window: where each stands, the pixels in which it sees a place, and the parts its picture is drawn in."""

from collections.abc import Iterator
from itertools import chain
import math
from typing import Final, Self

import bpy
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.objects import create_object
from rasm.mahak.rendering.bodies import Box
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.windows import Window
from rasm.records.transactions import unwrap

# --- [VALUES] ---------------------------------------------------------------------------

SMALLEST: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------


class Camera(msgspec.Struct, frozen=True, kw_only=True):
    """A camera by its columns and rows, the meters its columns span where it looks, its height in radians and that place from the middle of the window.

    It stands `away` meters from there. `nearness` is one over those meters, by which things grow toward it, and 0 for
    rays without perspective.
    """

    size: tuple[int, int]
    width: float
    elevation: float
    target: tuple[float, float]
    away: float
    nearness: float

    @classmethod
    def of(cls, frame: Frame, window: Window, /) -> Self:
        """Takes the camera of a picture, without perspective where it states no distance."""
        (wide, high), (right, down) = window.across, window.target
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
        """Unit vector from the place it looks at toward the camera."""
        return 0.0, -math.cos(self.elevation), math.sin(self.elevation)

    def placed(self, scene: bpy.types.Scene, /) -> None:
        """Films a scene through the camera."""
        data, toward = bpy.data.cameras.new("camera"), Vector(self.direction)
        data.type, data.sensor_fit = "PERSP" if self.nearness else "ORTHO", "HORIZONTAL"
        data.ortho_scale, data.angle = self.width, 2.0 * math.atan(0.5 * self.width / self.away)
        data.clip_start, data.clip_end = 0.01 * self.away, 100.0 * self.away
        held = unwrap(create_object("camera", data, scene.collection))
        held.location, held.rotation_euler = Vector((*self.target, 0.0)) + self.away * toward, toward.to_track_quat("Z", "Y").to_euler()
        scene.camera, (scene.render.resolution_x, scene.render.resolution_y) = held, self.size

    # --- [PARTS]

    def seen(self, points: NDArray[numpy.float64], /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Pixels from the left and from the top at which points of the scene appear."""
        across, along, up = points[..., 0] - self.target[0], points[..., 1] - self.target[1], points[..., 2]
        sine, cosine = math.sin(self.elevation), math.cos(self.elevation)
        scale = self.size[0] / self.width / (1.0 - self.nearness * (up * sine - along * cosine))
        return 0.5 * self.size[0] + across * scale, 0.5 * self.size[1] - (along * sine + up * cosine) * scale

    def faced(self, points: NDArray[numpy.float64], /) -> NDArray[numpy.bool]:
        """Tells the cells of a grid that lie open to the camera, before relief tilts them, from those turned away or folded into a corner of a body."""
        normal = numpy.cross(points[1:, 1:] - points[:-1, :-1], points[:-1, 1:] - points[1:, :-1])
        sight = numpy.add(self.direction, self.nearness * numpy.subtract((*self.target, 0.0), points[1:, 1:]))
        size = numpy.linalg.vector_norm(normal, axis=-1)
        return numpy.asarray(((normal * sight).sum(-1) > 0.0) & (size > 0.02 * size.max()), numpy.bool)

    def parts(self, faced: NDArray[numpy.bool], points: NDArray[numpy.float64], most: float, margin: tuple[int, int], /) -> Iterator[tuple[Box, Box]]:
        """Divides the picture until each part sees at most half of `most` cells of the window, or is `SMALLEST` pixels wide and high.

        Each part comes with the cells laid at full texels for it: those `faced` that its pixels see at `points`, and
        around them up to a `margin` across and down, which light and relief reach over, as far as `most` allows.

        Yields:
            Columns and rows of a part in pixels, and of its cells.
        """
        corners = numpy.stack(self.seen(points))
        around = numpy.stack((corners[:, :-1, :-1], corners[:, 1:, :-1], corners[:, :-1, 1:], corners[:, 1:, 1:]))
        lows, highs = around.min(0), around.max(0)

        def cells(part: Box, /) -> Box:
            inside = ((high >= first - 1) & (low <= last + 1) for (first, last), low, high in zip(part, lows, highs, strict=True))
            shown = numpy.logical_and.reduce((faced, *inside))
            columns, rows = (numpy.flatnonzero(shown.any(axis)).tolist() or [0] for axis in (0, 1))
            return (columns[0], columns[-1] + 1), (rows[0], rows[-1] + 1)

        def count(box: Box, /) -> int:
            return math.prod(last - first for first, last in box)

        def grown(box: Box, /) -> Box:
            (wide, high), room = (last - first for first, last in box), max(most - count(box), 0.0)
            beside = wide * margin[1] + high * margin[0]
            share = min(1.0, room / max(beside + math.sqrt(beside**2 + 4.0 * math.prod(margin) * room), 1.0))
            columns, rows = ((max(first - int(share * reach), 0), min(last + int(share * reach), end)) for (first, last), reach, end in zip(box, margin, reversed(faced.shape), strict=True))
            return columns, rows

        def halves(part: Box, /) -> Iterator[tuple[Box, Box]]:
            (left, right), (top, bottom) = part
            x, y = (left + right) // 2, (top + bottom) // 2
            if right - left > SMALLEST:
                yield ((left, x), (top, bottom)), ((x, right), (top, bottom))
            if bottom - top > SMALLEST:
                yield ((left, right), (top, y)), ((left, right), (y, bottom))

        def divided(part: Box, /) -> Iterator[tuple[Box, Box]]:
            box = cells(part)
            if pairs := tuple(halves(part)) if count(box) > 0.5 * most else ():
                yield from chain.from_iterable(map(divided, min(pairs, key=lambda pair: sum(count(cells(half)) for half in pair))))
            else:
                yield part, grown(box)

        yield from divided(((0, self.size[0]), (0, self.size[1])))
