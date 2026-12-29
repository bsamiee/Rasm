"""Meshes in a box of smoke, as the solver takes them: the way to their surface from every cell beside it."""

import ctypes
from functools import cache, cached_property
from math import prod
from threading import Lock
from typing import override

from cachetools import cached, LRUCache
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.metal import Queue, Texture
from rasm.physics.grids import mesh_distances
from rasm.records.faults import Outcome
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.structs import ArrayRecord
from rasm.records.transactions import unwrap
from rasm.solvers.simulations import SolverLibrary

# --- [TYPES] ----------------------------------------------------------------------------


class Surface(ArrayRecord, frozen=True, kw_only=True, eq=False, dict=True):
    """Triangles of a mesh in the object's own axes. Two of equal content are equal."""

    points: NDArray[numpy.float32]
    triangles: NDArray[numpy.uint32]

    @cached_property
    def mark(self) -> ContentHash:
        """Content shared by every placement of this surface."""
        return content_hash(Surface, arrays=(self.points, self.triangles))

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
    @cached(LRUCache(1 << 30, getsizeof=lambda texture: prod(texture.shape) * numpy.float32().itemsize), lock=Lock())
    def texture(self) -> Texture:
        """Measures the surface on first use, retaining the texture for this field and a gigabyte of recent measurements for later steps."""
        matrix, low = numpy.asarray(self.placement, dtype=numpy.float64).reshape(4, 4), numpy.asarray(self.low, dtype=numpy.float64)
        points = self.surface.points @ matrix[:3, :3].T + matrix[:3, 3]
        columns, rows, slices = numpy.maximum(numpy.ceil((numpy.asarray(self.high) - low) / self.cell), 1.0).astype(int).tolist()
        distances = mesh_distances(points, self.surface.triangles, low, (columns, rows, slices), self.cell, growth=self.growth)
        return unwrap(solver_library().bind(lambda library: library.queue.upload(distances[..., None])))

    @cached_property
    def native(self) -> ctypes.Structure:
        """Places the measured texture in the solver's box."""
        placed = {
            "picture": {"texture": self.texture, "form": "volume", "content": "data"},
            "place": {"basis": "site", "origin": self.low},
            "extent": tuple(count * self.cell for count in self.texture.shape[-2::-1]),
            "sides": ("clamp",) * 3,
            "sampling": "linear",
        }
        return unwrap(solver_library().bind(lambda library: library.records.record("field_picture", placed)))


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def solver_library() -> Outcome[SolverLibrary]:
    """Opens the native library once for the session, sharing its compiled pipelines and record types."""
    return Queue.shared().bind(SolverLibrary.open)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MeshField", "Surface", "solver_library"]
