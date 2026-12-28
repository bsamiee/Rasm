"""Bodies a window is laid on: a flat sheet, a slab, and an object with a rounded rim and sides a break left uneven."""

from functools import cached_property
import math
from typing import Final

import bpy
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.rna.descriptors import member_values
from rasm.records.faults import present
from rasm.records.transactions import unwrap
from rasm.textures.materials.listing import Plane

# --- [VALUES] ---------------------------------------------------------------------------

CELLS: Final = 960
RINGS: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------

type Box = tuple[tuple[int, int], tuple[int, int]]
type Extent = tuple[tuple[float, float], tuple[float, float]]


class Body(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A grid of points a window is laid on, rows from the top, `CELLS` cells a side under the window itself.

    `places` are the meters from the corner of the window at which its columns, and its rows, read the surface, `backs`
    the points around each flat back that closes it and `depth` the meters down to them.
    """

    points: NDArray[numpy.float64]
    places: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]
    backs: tuple[NDArray[numpy.intp], ...] = ()
    depth: float = 0.0

    @cached_property
    def quads(self) -> NDArray[numpy.intp]:
        """Points around each cell, row by row."""
        index = numbered(self.points)
        return numpy.stack((index[:-1, :-1], index[1:, :-1], index[1:, 1:], index[:-1, 1:]), -1).reshape(-1, 4)

    @cached_property
    def mesh(self) -> bpy.types.Mesh:
        """The mesh Blender holds of it, smooth, each back on vertices of its own."""
        points, mesh = self.points.reshape(-1, 3), bpy.data.meshes.new("body")
        vertices = numpy.concatenate((points, *(points[rim] for rim in self.backs)))
        unwrap(write_mesh(mesh, vertices, (*self.quads.tolist(), *(range(len(points), len(vertices)) for _ in self.backs))))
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
        normals = member_values(self.mesh, "vertex_normals", "vector", numpy.float32)[: self.points.size // 3].reshape(self.points.shape)
        return self.points[self.inner] + normals[self.inner] * heights[..., None]

    def charted(self, name: str, extent: Extent, /) -> None:
        """Lays the picture of some meters across and down over the mesh in a chart of its own, which a back takes no part in."""
        across, down = ((places - low) / (high - low) for places, (low, high) in zip(self.places, extent, strict=True))
        chart = numpy.stack(numpy.meshgrid(across, 1.0 - down), -1).reshape(-1, 2)[self.quads.ravel()]
        layers, backs = self.mesh.uv_layers, numpy.zeros((sum(map(len, self.backs)), 2))
        unwrap(present(self.mesh, name, layers.get(name) or layers.new(name=name))).uv.foreach_set("vector", numpy.concatenate((chart, backs)).astype(numpy.float32).ravel())

    def marked(self, name: str, cells: NDArray[numpy.bool], /, *, backs: bool = False) -> None:
        """States as 0 or 1 which cells, and whether the backs, a layer of the surface covers."""
        covered = numpy.append(numpy.broadcast_to(cells, len(self.quads)), [backs for _ in self.backs]).astype(numpy.float32)
        held = self.mesh.attributes
        unwrap(present(self.mesh, name, held.get(name) or held.new(name, "FLOAT", "FACE"))).data.foreach_set("value", covered)
        self.mesh.update()

    def reading(self, box: Box, /) -> NDArray[numpy.bool]:
        """Tells the cells that read the surface under a box of them, those past the edge of the window included."""

        def within(places: NDArray[numpy.float64], ends: tuple[int, int], /) -> NDArray[numpy.bool]:
            low, high = places[self.inner[0]][list(ends)]
            held = (places >= low - 1e-6 * (high - low)) & (places <= high + 1e-6 * (high - low))
            return numpy.asarray(held[:-1] & held[1:], numpy.bool)

        columns, rows = map(within, self.places, box)
        return numpy.logical_and.outer(rows, columns).ravel()


# --- [OPERATIONS] -----------------------------------------------------------------------


def numbered(points: NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
    """Numbers the points of a grid."""
    rows, columns = points.shape[:2]
    return numpy.arange(rows * columns).reshape(rows, columns)


def rim(points: NDArray[numpy.float64], /) -> NDArray[numpy.intp]:
    """Points around a grid, in the order a face below it takes them."""
    index = numbered(points)
    return numpy.concatenate((index[0, :-1], index[:-1, -1], index[-1, :0:-1], index[:0:-1, 0]))


def sheet(across: tuple[float, float], spans: tuple[float, float], around: float, /) -> Body:
    """Lays a window on a flat sheet, its corner on that of the picture, which spans `across` meters each way, for a camera to look along and light to cross.

    It goes on past the `spans` of the window by `around` meters on every side, in cells that grow and on the window
    mirrored at its edges, so relief there still shades the picture, a camera looking along it sees no end of it and
    light inside a slab leaves it as from a wide one.

    Returns:
        The sheet, open below.
    """
    rings = numpy.arange(1, RINGS + 1 if around else 1)

    def steps(span: float, /) -> NDArray[numpy.float64]:
        outer = rings * span / CELLS + max(around - RINGS * span / CELLS, 0.0) * (rings / RINGS) ** 3
        return numpy.concatenate((-outer[::-1], numpy.linspace(0.0, span, CELLS + 1), span + outer))

    def read(places: NDArray[numpy.float64], span: float, /) -> NDArray[numpy.float64]:
        return numpy.asarray(span * (1.0 - numpy.abs(1.0 - numpy.mod(places / span, 2.0))), numpy.float64)

    x, y = map(steps, spans)
    points = numpy.dstack((*numpy.meshgrid(x - 0.5 * across[0], 0.5 * across[1] - y), numpy.zeros((len(y), len(x)))))
    return Body(points=points, places=(read(x, spans[0]), read(y, spans[1])))


def slab(face: Body, depth: float, /) -> Body:
    """Gives a sheet sides some meters deep and a flat back."""
    points = numpy.pad(face.points, ((1, 1), (1, 1), (0, 0)), mode="edge")
    points[[0, -1], :, 2] = points[:, [0, -1], 2] = -depth
    columns, rows = (numpy.pad(places, 1, mode="edge") for places in face.places)
    return Body(points=points, places=(columns, rows), backs=(rim(points),), depth=depth)


def solid(across: float, depth: float, /) -> Body:
    """Lays a window around a closed slab half as wide, the surface running over its rounded rim and down sides a break left uneven."""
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
    points = numpy.dstack((flat, -numpy.minimum(down.max(-1), depth)))
    return Body(points=points, places=(steps, steps), backs=(rim(points),), depth=depth)
