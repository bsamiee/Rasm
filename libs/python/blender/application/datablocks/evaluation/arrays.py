"""Blender collections and matrices copied as arrays and rows, and the transform between two frames."""

import bpy
from expression import Error, Ok
from mathutils import Matrix
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import DTYPES
from rasm.records.faults import Fault, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def member_values[T: numpy.generic[object]](owner: BpyStruct, collection: str, member: str, dtype: type[T], /) -> NDArray[T]:
    """Copies one numeric member of every item in a struct's collection at once, `(vertices, 3)` floats for `mesh, "vertices", "co"`, a matrix with its rows first."""
    held = rna_definition(owner).properties[collection]
    item = held.fixed_type if isinstance(held, bpy.types.CollectionProperty) else None
    prop = item.properties[member] if item is not None else held
    if not isinstance(prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty):
        raise TypeError(owner, collection, member)
    items, shape = getattr(owner, collection), tuple(filter(None, prop.array_dimensions))
    values = numpy.empty((len(items), *shape), dtype=DTYPES[type(prop)])
    flat = values.reshape(-1)
    items.foreach_get(member, flat.view(numpy.uint32) if isinstance(prop, bpy.types.IntProperty) and prop.subtype == "UNSIGNED" else flat)
    return (values.swapaxes(-1, -2) if len(shape) == 2 else values).astype(dtype, copy=False)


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

__all__ = ["frame_delta", "matrix_rows", "member_values"]
