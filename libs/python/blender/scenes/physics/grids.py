"""Volumes in OpenVDB files as Blender reads them, and the distance to a mesh over a grid, by the library Blender brings with its Python."""

from collections.abc import Mapping
from enum import auto
from itertools import starmap
from pathlib import Path
from typing import Final

from expression import Error, NOTHING, Ok, Option, option
import numpy
from numpy.typing import NDArray
import openvdb

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import atomic_write
from rasm.records.structs import ArrayRecord, FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

_MARK: Final = "solved_from"

# --- [TYPES] ----------------------------------------------------------------------------


class Quantity(FieldEnum):
    """Solver field and the name Blender reads from the volume."""

    SMOKE = auto(), "density"
    TEMPERATURE = auto(), "temperature"
    BURNING = auto(), "burning"
    COLOR = auto(), "color"
    MOTION = auto(), "velocity"

    grid: str


class Grid(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Values over the cells of a box, slices, rows and columns first as a solver gives them, with three lanes last for a color or a velocity.

    - `outside`: Value where nothing is stored
    - `tolerance`: Difference from it below which a cell is left out
    """

    values: NDArray[numpy.float32]
    outside: float = 0.0
    tolerance: float = 0.0


# --- [OPERATIONS] -----------------------------------------------------------------------


def write_grids(path: Path, grids: Mapping[str, Grid], origin: NDArray[numpy.float64], size: NDArray[numpy.float64], mark: str, /) -> Outcome[Path]:
    """Writes the grids of a frame whole or not at all, in half floats, with what they were solved from.

    Args:
        path: File to write.
        grids: Grids by the names a shader reads them by.
        origin: First corner of the box in the units of the object that shows it.
        size: Size of the box in the same units.
        mark: What the frame was solved from.

    Returns:
        Path of the file, or a fault for a drive that refuses it.
    """

    def placed(name: str, grid: Grid) -> object:
        cells = numpy.swapaxes(grid.values, 0, 2)
        step = size / cells.shape[:3]
        if cells.ndim == 4:
            made, kind, tolerance = openvdb.Vec3SGrid((grid.outside,) * 3), openvdb.GridClass.UNKNOWN, (grid.tolerance,) * 3
        else:
            made, kind, tolerance = openvdb.FloatGrid(grid.outside), openvdb.GridClass.FOG_VOLUME, grid.tolerance
        made.name, made.saveFloatAsHalf, made.gridClass = name, True, kind
        made.transform = openvdb.createLinearTransform(_placement(step, origin))
        made.copyFromArray(numpy.ascontiguousarray(cells, dtype=numpy.float32), tolerance=tolerance)
        return made

    def stored(stage: Path) -> Outcome[Path]:
        try:
            openvdb.write(str(stage), grids=list(starmap(placed, grids.items())), metadata={_MARK: mark})
        except (OSError, RuntimeError, ValueError) as error:
            return Error(Fault.of(Reason.UNWRITABLE, path, error))
        return Ok(stage)

    return atomic_write(path, stored)


def grid_mark(path: Path, /) -> Option[str]:
    """Reads what a frame was solved from, nothing for a file cut short or of somebody else."""
    try:
        held: Mapping[str, object] = openvdb.readMetadata(str(path))
    except (OSError, RuntimeError, ValueError):
        return NOTHING
    return option.of_optional(held.get(_MARK)).map(str)


def mesh_distances(
    points: NDArray[numpy.float64], triangles: NDArray[numpy.uint32], origin: NDArray[numpy.float64], shape: tuple[int, int, int], cell: float, /, *, growth: float = 0.0
) -> NDArray[numpy.float32]:
    """Meters from the middle of each cell to a surface, below 0 inside it, and no farther than a few cells.

    Args:
        points: Corners of the surface in meters.
        triangles: Corners of each triangle by their number.
        origin: First corner of the grid.
        shape: Cells along x, y and z.
        cell: Side of a cell.
        growth: Distance the surface is moved out by, which gives an open one a body.

    Returns:
        Slices, rows and columns.
    """
    transform = openvdb.createLinearTransform(_placement(numpy.full(3, cell), origin))
    surface = openvdb.FloatGrid.createLevelSetFromPolygons(points.astype(numpy.float32), triangles=triangles, transform=transform, halfWidth=3.0 + growth / cell)
    held = numpy.empty(shape, dtype=numpy.float32)
    surface.copyToArray(held)
    return numpy.ascontiguousarray(numpy.swapaxes(held, 0, 2)) - numpy.float32(growth)


def _placement(step: NDArray[numpy.float64], origin: NDArray[numpy.float64], /) -> list[list[float]]:
    """Rows of the matrix from cells to units, the place of the first cell last, as the library takes it."""
    matrix: numpy.ndarray[tuple[int, int], numpy.dtype[numpy.float64]] = numpy.diag((*step, 1.0))
    matrix[3, :3] = origin + step / 2.0
    return matrix.tolist()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Grid", "Quantity", "grid_mark", "mesh_distances", "write_grids"]
