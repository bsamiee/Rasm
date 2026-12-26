"""Principal curvatures of an indexed mesh in physical units."""

import ctypes
from pathlib import Path
from typing import Final

import numpy
from numpy.typing import NDArray

from rasm.textures.materials.listing import SHIPPED

# --- [VALUES] ---------------------------------------------------------------------------

_MESHES: Final = SHIPPED.with_name("libmeshes.dylib")

# --- [OPERATIONS] -----------------------------------------------------------------------


def principal_curvatures(positions: NDArray[numpy.float32], normals: NDArray[numpy.float32], edges: NDArray[numpy.uint32], /, *, library: Path = _MESHES) -> NDArray[numpy.float32]:
    """Fit the greatest and least convexity in 1/m to each vertex from its incident edges.

    Positions in meters and outward normals share vertex order. Each edge joins two vertex indices.

    Returns:
        Two columns in vertex order, greatest convexity first and least convexity second.

    Raises:
        ValueError: The arrays do not fit the mesh layout or native curvature estimation failed.
    """
    points = numpy.require(positions, dtype=numpy.float32, requirements=("C", "A")).reshape(-1, 3)
    directions = numpy.require(normals, dtype=numpy.float32, requirements=("C", "A")).reshape(points.shape)
    links = numpy.require(edges, dtype=numpy.uint32, requirements=("C", "A")).reshape(-1, 2)
    values = numpy.empty((len(points), 2), numpy.float32)
    estimate = ctypes.CDLL(library).mesh_principal_curvatures_estimate
    estimate.argtypes = (ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p)
    estimate.restype = ctypes.c_uint32
    match estimate(points.ctypes, directions.ctypes, len(points), links.ctypes, len(links), values.ctypes):
        case 0:
            return values
        case status:
            raise ValueError(f"Mesh curvature estimation failed with status {status}")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["principal_curvatures"]
