"""Meshes in a box of smoke, as the solver takes them: the way to their surface from every cell beside it."""

import ctypes
from functools import cached_property
from math import prod
from threading import Lock
from typing import Final, override

from cachetools import cached, LRUCache
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.metal import Queue, Volume
from rasm.bindings.values import Records
from rasm.physics.grids import mesh_distances
from rasm.records.faults import combined
from rasm.records.hashes import ContentHash
from rasm.records.transactions import unwrap
from rasm.solvers.simulations import SolverLibrary

# --- [VALUES] ---------------------------------------------------------------------------

_ROOM: Final = 1 << 30

# --- [TYPES] ----------------------------------------------------------------------------


class Surface(msgspec.Struct, frozen=True, eq=False):
    """Triangles of a mesh in the object's own axes. Two of equal content are equal."""

    points: NDArray[numpy.float32]
    triangles: NDArray[numpy.uint32]
    mark: ContentHash

    @override
    def __eq__(self, other: object) -> bool:
        return isinstance(other, Surface) and self.mark == other.mark

    @override
    def __hash__(self) -> int:
        return hash(self.mark)


class MeshField(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Mesh in the place of a field of the solver, compared by what it shows and measured once the solver takes it.

    - `placement`: Rows of the matrix from the axes of the mesh to those of the box, in meters
    - `growth`: Distance the surface is moved out by, which gives an open mesh a body
    - `low`, `high`: Corners of the part of the box it is measured in
    - `cell`: Meters from one measured place to the next
    """

    surface: Surface
    placement: tuple[float, ...]
    growth: float
    low: tuple[float, float, float]
    high: tuple[float, float, float]
    cell: float

    @property
    def shape(self) -> dict[str, object]:
        """Shape of the solver that is cut out of its bounds by this field."""
        low, high = numpy.asarray(self.low), numpy.asarray(self.high)
        return {"field": self, "lane": "x", "measure": "distance", "center": tuple(((low + high) / 2.0).tolist()), "extent": tuple(((high - low) / 2.0).tolist())}

    @property
    def mark(self) -> tuple[object, ...]:
        """What decides the field, without its triangles."""
        return self.surface.mark, self.placement, self.growth, self.low, self.high, self.cell

    @cached_property
    def volume(self) -> Volume:
        """The measured field on the GPU, for as long as this lives. A GPU without room for it raises, as the solver asks for it amid its own work."""
        return _measured(self)

    @property
    def native(self) -> ctypes.Structure:
        """Record of the field, as the solver takes it."""
        return self.volume.native


# --- [OPERATIONS] -----------------------------------------------------------------------


@cached(LRUCache(_ROOM, getsizeof=lambda volume: prod(volume.texture.shape) * numpy.float32().itemsize), lock=Lock())
def _measured(field: MeshField, /) -> Volume:
    """Measures the way to a surface and hands it to the GPU, where a gigabyte of those used last is kept for the steps after."""
    matrix, low = numpy.asarray(field.placement, dtype=numpy.float64).reshape(4, 4), numpy.asarray(field.low, dtype=numpy.float64)
    points = field.surface.points @ matrix[:3, :3].T + matrix[:3, 3]
    columns, rows, slices = numpy.maximum(numpy.ceil((numpy.asarray(field.high) - low) / field.cell), 1.0).astype(int).tolist()
    distances = mesh_distances(points, field.surface.triangles, low, (columns, rows, slices), field.cell, growth=field.growth)
    queue, records = unwrap(combined(Queue.shared(), Records.read(SolverLibrary.shipped)).outcome)
    texture = unwrap(queue.upload(distances[..., None]))
    placed = {
        "picture": {"texture": texture, "form": "volume", "content": "data"},
        "place": {"basis": "site", "origin": field.low},
        "extent": (columns * field.cell, rows * field.cell, slices * field.cell),
        "sides": ("clamp",) * 3,
        "sampling": "linear",
    }
    return Volume(texture=texture, native=unwrap(records.record("field_picture", placed)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MeshField", "Surface"]
