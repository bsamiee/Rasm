"""Bodies a window is laid on: a flat sheet or slab, and an object with a rounded rim and sides a break left uneven."""

from functools import cached_property
import math
from typing import Final

import bpy
import msgspec
import numpy
from numpy.typing import NDArray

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
    """A grid of points a window is laid on, rows from the top, `CELLS` cells a side under the window itself, with a flat back where it is some meters deep.

    `places` are the meters from the corner of the window at which its columns, and its rows, read the surface.
    """

    points: NDArray[numpy.float64]
    places: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]
    depth: float = 0.0

    @cached_property
    def numbers(self) -> NDArray[numpy.intp]:
        """Number of each point."""
        return numpy.arange(self.points.size // 3).reshape(self.points.shape[:2])

    @cached_property
    def quads(self) -> NDArray[numpy.intp]:
        """Points around each cell, row by row."""
        index = self.numbers
        return numpy.stack((index[:-1, :-1], index[1:, :-1], index[1:, 1:], index[:-1, 1:]), -1).reshape(-1, 4)

    @cached_property
    def rim(self) -> NDArray[numpy.intp]:
        """Points around the back in the order it takes them, none without one."""
        index = self.numbers
        around = numpy.concatenate((index[0, :-1], index[:-1, -1], index[-1, :0:-1], index[:0:-1, 0]))
        return around[: around.size * (self.depth > 0.0)]

    @cached_property
    def mesh(self) -> bpy.types.Mesh:
        """The smooth mesh of it, the back on vertices of its own."""
        points, mesh = self.points.reshape(-1, 3), bpy.data.meshes.new("body")
        vertices = numpy.concatenate((points, points[self.rim]))
        unwrap(write_mesh(mesh, vertices, tuple(filter(len, (*self.quads.tolist(), range(len(points), len(vertices)))))))
        mesh.shade_smooth()
        return mesh

    @property
    def inner(self) -> tuple["slice[int, int, None]", "slice[int, int, None]"]:
        """Rows and columns of the window itself."""
        start = (len(self.points) - CELLS - 1) // 2
        held = slice(start, start + CELLS + 1)
        return held, held

    def raised(self, heights: Plane, /) -> NDArray[numpy.float64]:
        """Points of the window itself, raised along their normals."""
        normals = member_values(self.mesh, "vertex_normals", "vector", numpy.float32)[: self.numbers.size].reshape(self.points.shape)
        return self.points[self.inner] + normals[self.inner] * heights[..., None]

    def charted(self, name: str, extent: Extent, /) -> None:
        """Lays a picture of some meters across and down over all but the back, in a chart of its own."""
        across, down = ((places - low) / (high - low) for places, (low, high) in zip(self.places, extent, strict=True))
        chart = numpy.stack(numpy.meshgrid(across, 1.0 - down), -1).reshape(-1, 2)[self.quads.ravel()]
        layers = self.mesh.uv_layers
        layer = unwrap(present(self.mesh, name, layers.get(name) or layers.new(name=name)))
        layer.uv.foreach_set("vector", numpy.concatenate((chart, numpy.zeros((self.rim.size, 2)))).astype(numpy.float32).ravel())

    def marked(self, name: str, cells: NDArray[numpy.bool], /, *, back: bool = False) -> None:
        """States which cells, and whether the back, a layer of the surface covers."""
        covered = numpy.append(numpy.broadcast_to(cells, len(self.quads)), back)[: len(self.mesh.polygons)].astype(numpy.float32)
        layers = self.mesh.attributes
        layer = layers.get(name) or layers.new(name, "FLOAT", "FACE")
        unwrap(present(self.mesh, name, struct_at(layer, "data", bpy.types.bpy_prop_collection))).foreach_set("value", covered)
        self.mesh.update()

    def reading(self, box: Box, /) -> NDArray[numpy.bool]:
        """Tells the cells that read the surface under a box, those past the edge of the window included."""

        def within(places: NDArray[numpy.float64], ends: tuple[int, int], /) -> NDArray[numpy.bool]:
            low, high = places[self.inner[0]][list(ends)]
            held = numpy.abs(places - 0.5 * (low + high)) <= (0.5 + 1e-6) * (high - low)
            return numpy.asarray(held[:-1] & held[1:], numpy.bool)

        columns, rows = map(within, self.places, box)
        return numpy.logical_and.outer(rows, columns).ravel()


# --- [OPERATIONS] -----------------------------------------------------------------------


def sheet(across: tuple[float, float], spans: tuple[float, float], around: float, depth: float, /) -> Body:
    """Lays a window on a flat sheet, its corner on that of a picture `across` meters wide and high, with sides and a back below one some meters deep. It goes on `around` the window in growing cells that mirror it, as from a wide sheet shades and lights it."""
    rings = numpy.arange(1, 65 if around else 1)

    def steps(span: float, /) -> NDArray[numpy.float64]:
        outer = rings * span / CELLS + max(around - 64 * span / CELLS, 0.0) * (rings / 64) ** 3
        return numpy.pad(numpy.concatenate((-outer[::-1], numpy.linspace(0.0, span, CELLS + 1), span + outer)), int(depth > 0.0), mode="edge")

    def read(places: NDArray[numpy.float64], span: float, /) -> NDArray[numpy.float64]:
        return numpy.asarray(span * (1.0 - numpy.abs(1.0 - numpy.mod(places / span, 2.0))), numpy.float64)

    x, y = map(steps, spans)
    points = numpy.dstack((*numpy.meshgrid(x - 0.5 * across[0], 0.5 * across[1] - y), numpy.zeros((y.size, x.size))))
    points[[0, -1], :, 2] = points[:, [0, -1], 2] = -depth
    return Body(points=points, places=(read(x, spans[0]), read(y, spans[1])), depth=depth)


def solid(across: float, depth: float, /) -> Body:
    """Lays a window around a slab half as wide, over its rounded rim and down sides a break left uneven."""
    steps = numpy.linspace(0.0, across, CELLS + 1)
    plane, half, radius = numpy.stack(numpy.meshgrid(steps - 0.5 * across, 0.5 * across - steps), -1), 0.25 * across, 0.02 * across
    waves, turns = numpy.arange(1, 25), numpy.random.default_rng(1).uniform(0.0, math.tau, (2, 2, 24))

    def broken(axis: int, /) -> NDArray[numpy.float64]:
        along, side = numpy.clip(plane[..., 1 - axis] / half, -1.0, 1.0), (plane[..., axis] > 0.0).astype(int)
        return numpy.asarray(half * (1.0 - 0.015 * numpy.abs(numpy.sin(numpy.multiply.outer(along, waves) + turns[axis, side]) / waves**0.8).sum(-1)), numpy.float64)

    edge = numpy.stack((broken(0), broken(1)), -1)
    past = numpy.maximum(numpy.abs(plane) - (edge - radius), 0.0)
    bend = numpy.minimum(past / radius, math.pi / 2.0)
    down = radius * (1.0 - numpy.cos(bend)) + numpy.maximum(past - radius * math.pi / 2.0, 0.0)
    flat = numpy.sign(plane) * (numpy.minimum(numpy.abs(plane), edge - radius) + radius * numpy.sin(bend))
    return Body(points=numpy.dstack((flat, -numpy.minimum(down.max(-1), depth))), places=(steps, steps), depth=depth)
