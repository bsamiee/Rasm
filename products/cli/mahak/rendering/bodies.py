"""Bodies a window is laid on: a flat sheet or slab, and an object with a rounded rim and sides a break left uneven."""

from functools import cached_property
import math
from typing import Final

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import map_coordinates

from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.structs import struct_at
from rasm.records.faults import present
from rasm.records.transactions import unwrap
from rasm.textures.materials.listing import Plane

# --- [VALUES] ---------------------------------------------------------------------------

CELLS: Final = 960

# --- [TYPES] ----------------------------------------------------------------------------

type Box = tuple[tuple[int, int], tuple[int, int]]
type Extent = tuple[tuple[float, float], tuple[float, float]]


class Body(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A grid of points a window is laid on, rows from the top, with a margin past each side.

    `places` are the meters from the corner of the window at which its columns, and its rows, read the surface.
    A slab has a second grid behind it. Where the front wraps around to meet it, `bottom` gives its own points.
    """

    points: NDArray[numpy.float64]
    places: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]
    margin: int = 0
    depth: float = 0.0
    bottom: NDArray[numpy.float64] | None = None

    @cached_property
    def numbers(self) -> NDArray[numpy.int32]:
        """Number of each point."""
        return numpy.arange(self.points.size // 3, dtype=numpy.int32).reshape(self.points.shape[:2])

    @cached_property
    def quads(self) -> NDArray[numpy.int32]:
        """Points around each cell, row by row."""
        index = self.numbers
        return numpy.stack((index[:-1, :-1], index[1:, :-1], index[1:, 1:], index[:-1, 1:]), -1).reshape(-1, 4)

    @cached_property
    def walls(self) -> NDArray[numpy.int32]:
        """Quads that join the faces of a panel."""
        index = self.numbers
        around = numpy.concatenate((index[0, :-1], index[:-1, -1], index[-1, :0:-1], index[:0:-1, 0]))
        near = numpy.stack((around, numpy.roll(around, -1)), -1)
        return numpy.column_stack((near, near[:, ::-1] + index.size))[: len(near) * (self.depth > 0.0 and self.bottom is None)]

    @cached_property
    def mesh(self) -> bpy.types.Mesh:
        """The same connected mesh for measurement and drawing, with the rim shared by the two faces of an object."""
        points, mesh = self.points.reshape(-1, 3), bpy.data.meshes.new("body")
        match self.bottom:
            case None if not self.depth:
                vertices, faces = points, self.quads
            case None:
                vertices = numpy.vstack((points, points - (0.0, 0.0, self.depth)))
                faces = numpy.vstack((self.quads, self.quads[:, ::-1] + len(points), self.walls))
            case bottom:
                inside = bottom[1:-1, 1:-1]
                vertices, index = numpy.vstack((points, inside.reshape(-1, 3))), self.numbers.copy()
                index[1:-1, 1:-1] = numpy.arange(len(points), len(vertices)).reshape(inside.shape[:2])
                faces = numpy.vstack((self.quads, index.ravel()[self.quads[:, ::-1]]))
        unwrap(write_mesh(mesh, vertices, faces))
        mesh.shade_smooth()
        return mesh

    @property
    def inner(self) -> tuple["slice[int, int, None]", "slice[int, int, None]"]:
        """Rows and columns of the window itself."""
        rows, columns = self.points.shape[:2]
        return slice(self.margin, rows - self.margin), slice(self.margin, columns - self.margin)

    @property
    def normals(self) -> Plane:
        """Directions of displacement on the front, including a rim that turns down to the back."""
        return member_values(self.mesh, "vertex_normals", "vector", numpy.float32)[: self.numbers.size].reshape(self.points.shape)

    def raised(self, heights: Plane, /) -> NDArray[numpy.float64]:
        """Points of the window itself, raised along their normals by the heights Cycles reads there."""
        points = self.points[self.inner]
        rows, columns = points.shape[:2]
        if self.bottom is None:
            samples = numpy.pad(numpy.broadcast_to(heights[..., 0], (rows - 2, columns - 2)), 1, mode="edge")
        else:
            axes = (numpy.linspace(-0.5, count - 0.5, size) for count, size in zip(heights.shape[:2], (rows, columns), strict=True))
            samples = map_coordinates(heights[..., 0], numpy.meshgrid(*axes, indexing="ij"), order=1, mode="nearest")
        return points + self.normals[self.inner] * samples[..., None]

    def chart(self, extent: Extent, /) -> Plane:
        """UV coordinates of the grid over this window."""
        across, down = ((places - low) / (high - low) for places, (low, high) in zip(self.places, extent, strict=True))
        chart = numpy.empty((*self.points.shape[:2], 2), numpy.float32)
        chart[..., 0], chart[..., 1] = across, 1.0 - down[:, None]
        return chart

    def charted(self, name: str, extent: Extent, /, *, separate: bool = False) -> bpy.types.MeshUVLoopLayer:
        """Lays the window over both faces, the back on the next UV tile where it is measured separately."""
        chart = self.chart(extent).reshape(-1, 2)
        corners = chart[self.quads]
        if self.depth:
            back = corners[:, ::-1].copy()
            back[..., 0] += int(separate)
            corners = numpy.vstack((corners, back, chart[self.walls % len(chart)]))
        layers = self.mesh.uv_layers
        layer = unwrap(present(self.mesh, name, layers.get(name) or layers.new(name=name)))
        layer.uv.foreach_set("vector", corners.ravel())
        return layer

    def marked(self, name: str, cells: NDArray[numpy.bool], /, *, back: bool = False) -> None:
        """States which cells, and whether the back, a layer of the surface covers."""
        covered = numpy.full(len(self.mesh.polygons), back, numpy.float32)
        covered[: len(self.quads)] = cells
        if self.depth and self.bottom is None:
            covered[len(self.quads) : 2 * len(self.quads)] = cells
        layers = self.mesh.attributes
        layer = layers.get(name) or layers.new(name, "FLOAT", "FACE")
        unwrap(present(self.mesh, name, struct_at(layer, "data", bpy.types.bpy_prop_collection))).foreach_set("value", covered)
        self.mesh.update()

    def extent(self, box: Box, /) -> Extent:
        """Meters of the window under a box of cells, including the half cells at the edges of a sheet."""
        x, y = self.places
        rows, columns = self.inner
        (left, right), (top, bottom) = box
        return (float(x[columns][left]), float(x[columns][right])), (float(y[rows][top]), float(y[rows][bottom]))

    def reading(self, box: Extent, /) -> NDArray[numpy.bool]:
        """Tells the cells that read the surface under a box, those past the edge of the window included."""

        def within(places: NDArray[numpy.float64], ends: tuple[float, float], /) -> NDArray[numpy.bool]:
            low, high = ends
            held = numpy.abs(places - 0.5 * (low + high)) <= (0.5 + 1e-6) * (high - low)
            return numpy.asarray(held[:-1] & held[1:], numpy.bool)

        columns, rows = map(within, self.places, box)
        return numpy.logical_and.outer(rows, columns).ravel()


# --- [OPERATIONS] -----------------------------------------------------------------------


def sheet(across: tuple[float, float], spans: tuple[float, float], samples: tuple[int, int], around: float, depth: float, /) -> Body:
    """Lays a sheet on the centers of the height samples, with a half cell to each edge, then growing cells that mirror it. A sheet with depth has sides and a back."""
    rings = numpy.arange(1, 65 if around else 1)

    def steps(span: float, count: int, /) -> NDArray[numpy.float64]:
        pitch = span / count
        outer = rings * pitch + max(around - 64 * pitch, 0.0) * (rings / 64) ** 3
        return numpy.concatenate((-outer[::-1], (0.0,), (numpy.arange(count) + 0.5) * pitch, (span,), span + outer))

    def read(places: NDArray[numpy.float64], span: float, /) -> NDArray[numpy.float64]:
        return numpy.asarray(span * (1.0 - numpy.abs(1.0 - numpy.mod(places / span, 2.0))), numpy.float64)

    x, y = map(steps, spans, samples)
    points = numpy.empty((y.size, x.size, 3), numpy.float64)
    points[..., 0], points[..., 1], points[..., 2] = x - 0.5 * across[0], 0.5 * across[1] - y[:, None], 0.0
    return Body(points=points, places=(read(x, spans[0]), read(y, spans[1])), margin=len(rings), depth=depth)


def solid(across: float, thickness: float | None, /) -> Body:
    """Lays a window around a slab half as wide, a fifth as deep where nobody states its `thickness`, over its rounded rim and down sides a break left uneven."""
    depth = thickness or 0.2 * across
    steps = numpy.linspace(0.0, across, CELLS + 1)
    plane = numpy.stack(numpy.meshgrid(steps - 0.5 * across, 0.5 * across - steps), -1)
    reach, half, radius = numpy.abs(plane).max(-1), 0.25 * across, min(0.02 * across, 0.5 * depth)
    ray = plane / numpy.maximum(reach, across / CELLS)[..., None]
    waves, turns = numpy.arange(1, 25), numpy.random.default_rng(1).uniform(0.0, math.tau, (2, 2, 24))

    def broken(axis: int, /) -> NDArray[numpy.float64]:
        along, side = ray[..., 1 - axis], (plane[..., axis] > 0.0).astype(int)
        cuts = numpy.abs(numpy.sin(numpy.multiply.outer(along, waves) + turns[axis, side]) / waves**0.8).sum(-1)
        return numpy.asarray(half * (1.0 - 0.015 * (1.0 - along**8) * cuts), numpy.float64)

    edge = numpy.where(numpy.abs(ray[..., 0]) >= 1.0, broken(0), broken(1))
    start, arc = edge - radius, radius * math.pi / 2.0
    past = numpy.maximum(reach - start, 0.0) * (arc + depth - radius) / (0.5 * across - start)
    bend = numpy.minimum(past / radius, math.pi / 2.0)
    down = radius * (1.0 - numpy.cos(bend)) + numpy.maximum(past - arc, 0.0)
    flat = ray * (numpy.minimum(reach, start) + radius * numpy.sin(bend))[..., None]
    bottom = numpy.dstack((plane * (edge / (0.5 * across))[..., None], numpy.full_like(reach, -depth)))
    return Body(points=numpy.dstack((flat, -down)), places=(steps, steps), depth=depth, bottom=bottom)
