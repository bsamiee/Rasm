"""Members of every item in a Blender collection, read as one array."""

import bpy
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import DTYPES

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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["member_values"]
