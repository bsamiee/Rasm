"""Points, lines and triangles kept as arrays until a canvas first draws them."""

from functools import cache
from typing import Literal, Self
from weakref import WeakKeyDictionary

import gpu
from gpu_extras.batch import batch_for_shader
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.editors.drawing.state import Blend
from rasm.editors.theme import Color

# --- [TYPES] ----------------------------------------------------------------------------


class Geometry(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """Points, lines or triangles in a plane or in space. The GPU copy is made at the first draw and released with the geometry or with the drawings that use it."""

    primitive: Literal["POINTS", "LINES", "LINE_STRIP", "TRIS"]
    positions: NDArray[numpy.float32]
    colors: NDArray[numpy.float32]
    indices: NDArray[numpy.uint32] | None
    width: float
    blend: Blend

    @classmethod
    def of(
        cls,
        primitive: Literal["POINTS", "LINES", "LINE_STRIP", "TRIS"],
        positions: ArrayLike,
        color: Color | NDArray[numpy.float32] = (1.0, 1.0, 1.0, 1.0),
        *,
        indices: ArrayLike | None = None,
        width: float = 1.0,
        blend: Blend = "ALPHA",
    ) -> Self:
        """Copies vertex positions of two or three numbers, a display color for all of them or one each, and a line or point width in interface pixels."""
        points = numpy.array(positions, dtype=numpy.float32, order="C")
        points = points.reshape(-1, points.shape[-1] if points.ndim > 1 else 2)
        colors = numpy.array(color, dtype=numpy.float32, order="C").reshape(-1, 4)
        elements = None if indices is None else numpy.array(indices, dtype=numpy.uint32, order="C")
        if len(colors) not in {1, len(points)}:
            raise ValueError(f"{len(colors)} colors for {len(points)} points")
        for held in (points, colors, *(() if elements is None else (elements,))):
            held.setflags(write=False)
        return cls(primitive=primitive, positions=points, colors=colors, indices=elements, width=width, blend=blend)

    @property
    def color(self) -> Color | None:
        """The color every vertex shares, absent when each has its own."""
        if len(self.colors) != 1:
            return None
        red, green, blue, alpha = map(float, self.colors[0])
        return red, green, blue, alpha

    @property
    def vertices(self) -> NDArray[numpy.uint32]:
        """Position indices in drawing order."""
        return numpy.arange(len(self.positions), dtype=numpy.uint32) if self.indices is None else self.indices.ravel()


class DrawnGeometry(msgspec.Struct, frozen=True, eq=False):
    """GPU copy of a geometry, with the edge vectors its coverage is judged by when it lies in a plane."""

    data: gpu.types.GPUBatch | gpu.types.GPUStorageBuf
    count: int
    edges: NDArray[numpy.float32] | None


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def uploads() -> WeakKeyDictionary[Geometry, DrawnGeometry]:
    """Returns the GPU copies of the geometry still in use."""
    return WeakKeyDictionary()


def on_gpu(geometry: Geometry, /) -> DrawnGeometry | None:
    """Returns the GPU copy of a geometry, making it once, and nothing for one without vertices."""
    copies = uploads()
    if (held := copies.get(geometry)) is not None:
        return held
    order = geometry.vertices
    return copies.setdefault(geometry, _uploaded(geometry, order)) if order.size else None


def _uploaded(geometry: Geometry, order: NDArray[numpy.uint32], /) -> DrawnGeometry:
    primitive, points = geometry.primitive, geometry.positions
    colors = numpy.broadcast_to(geometry.colors, (len(points), 4))
    corners = points[order]
    if primitive == "POINTS":
        records = numpy.zeros((order.size, 8), dtype=numpy.float32)
        records[:, : points.shape[1]], records[:, 4:] = corners, colors[order]
        return DrawnGeometry(gpu.types.GPUStorageBuf(_buffer(records)), order.size, None)

    indexed = geometry.indices is not None and primitive != "LINE_STRIP"
    values = {"pos": points if indexed else corners} | ({} if geometry.color is not None else {"color": colors if indexed else colors[order]})
    names = ("UNIFORM_COLOR", "FLAT_COLOR") if primitive == "TRIS" else ("POLYLINE_UNIFORM_COLOR", "POLYLINE_FLAT_COLOR")
    batch = batch_for_shader(
        gpu.shader.from_builtin(names[geometry.color is None]),
        primitive,
        {name: _buffer(numpy.ascontiguousarray(held)) for name, held in values.items()},
        indices=memoryview(geometry.indices) if indexed else None,
    )
    planar = points.shape[1] == 2
    edges = numpy.diff(corners.reshape(-1, 3, 2), axis=1) if planar and primitive == "TRIS" else numpy.diff(corners, axis=0)[:: 1 if primitive == "LINE_STRIP" else 2] if planar else None
    return DrawnGeometry(batch, order.size, edges)


def _buffer(values: NDArray[numpy.float32], /) -> gpu.types.Buffer:
    return gpu.types.Buffer("FLOAT", values.shape, memoryview(values))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Geometry"]
