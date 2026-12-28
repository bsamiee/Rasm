"""Points, lines and triangles kept as arrays until a canvas first draws them."""

from functools import cache
from typing import Self
from weakref import WeakKeyDictionary

import gpu
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.addons.drawing.shaders import floats, Primitive
from rasm.addons.drawing.state import Blend
from rasm.addons.theme import Color

# --- [TYPES] ----------------------------------------------------------------------------


class Geometry(msgspec.Struct, frozen=True, kw_only=True, eq=False, weakref=True):
    """Points, lines or triangles in a plane or in space. The GPU copy is made at the first draw and released with the geometry or with the drawings that use it."""

    primitive: Primitive
    positions: NDArray[numpy.float32]
    colors: NDArray[numpy.float32]
    indices: NDArray[numpy.uint32] | None
    width: float
    blend: Blend

    @classmethod
    def of(
        cls, primitive: Primitive, positions: ArrayLike, color: Color | NDArray[numpy.float32] = (1.0, 1.0, 1.0, 1.0), *, indices: ArrayLike | None = None, width: float = 1.0, blend: Blend = "ALPHA"
    ) -> Self:
        """Copies vertex positions of two or three numbers, a display color for all of them or one each, which lines and triangles fade between, and a line or point width in interface pixels."""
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
    def vertices(self) -> NDArray[numpy.uint32]:
        """Position indices in drawing order."""
        return numpy.arange(len(self.positions), dtype=numpy.uint32) if self.indices is None else self.indices.ravel()


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def uploads() -> WeakKeyDictionary[Geometry, tuple[gpu.types.GPUStorageBuf, int]]:
    """Returns the GPU copies of the geometry still in use, each with its number of points, lines or triangles."""
    return WeakKeyDictionary()


def on_gpu(geometry: Geometry, /) -> tuple[gpu.types.GPUStorageBuf, int] | None:
    """Returns the GPU copy of a geometry and how many shapes it holds, making it once, and nothing for one without a whole shape."""
    copies = uploads()
    if (held := copies.get(geometry)) is not None:
        return held

    order = geometry.vertices
    match geometry.primitive:
        case "POINTS":
            count = order.size
        case "LINES":
            count = order.size // 2
        case "LINE_STRIP":
            count = order.size - 1
        case "TRIS":
            count = order.size // 3
    if count < 1:
        return None

    points = geometry.positions
    records = numpy.zeros((order.size, 8), dtype=numpy.float32)
    records[:, : points.shape[1]], records[:, 4:] = points[order], numpy.broadcast_to(geometry.colors, (len(points), 4))[order]
    return copies.setdefault(geometry, (gpu.types.GPUStorageBuf(floats(records)), count))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Geometry"]
