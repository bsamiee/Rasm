"""Compose native reference frames and copy Blender matrix values."""

from expression import Error, Ok
from mathutils import Matrix

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def matrix_rows(matrix: Matrix, /) -> tuple[tuple[float, ...], ...]:
    """Copies a matrix as immutable rows."""
    return tuple(row.to_tuple() for row in matrix[:])


def frame_delta(source: Matrix, destination: Matrix, /) -> Outcome[Matrix]:
    """Returns the transform carrying the source frame onto the destination in their shared space.

    Source and destination usually carry basis vectors as columns and a homogeneous origin.
    Left-compose the result with a pose or apply it to a point in the shared space.
    A singular source or incompatible matrix dimensions return Blender's refusal.
    """
    try:
        inverse: Matrix = source.inverted()
        return Ok(destination @ inverse)
    except ValueError as error:
        return Error(Fault.of(BlenderReason.REFUSED, Matrix.inverted, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["frame_delta", "matrix_rows"]
