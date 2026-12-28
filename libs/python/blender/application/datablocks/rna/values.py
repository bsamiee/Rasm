"""Scalar, array, ID reference, and custom property values stored by Blender."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Ok, Result
from idprop.types import IDPropertyGroup
import numpy

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct, rna_definition

# --- [VALUES] ---------------------------------------------------------------------------

DTYPES: Final[Mapping[type[bpy.types.Property], type[numpy.bool | numpy.int32 | numpy.float32]]] = MappingProxyType({
    bpy.types.BoolProperty: numpy.bool,
    bpy.types.IntProperty: numpy.int32,
    bpy.types.FloatProperty: numpy.float32,
    bpy.types.EnumProperty: numpy.int32,
})

# --- [TYPES] ----------------------------------------------------------------------------

type Scalar = bool | int | float | str
type Value = Scalar | tuple[Scalar, ...] | IdName | None

# --- [OPERATIONS] -----------------------------------------------------------------------


def custom_read(struct: BpyStruct, name: str) -> Result[object, TypeError | ReferenceError]:
    """Returns an existing custom value or None, preserving native lookup failures."""
    try:
        return Ok(struct.get(name))
    except (TypeError, ReferenceError) as error:
        return Error(error)


def is_stored(struct: BpyStruct, name: str) -> bool:
    """Report whether a script-defined pointer retained a value after assignment."""

    def present(current: object, /) -> bool:
        match current:
            case bpy.types.PropertyGroup() as group:
                return any(map(present, group.values())) or any(is_stored(group, prop.identifier) for prop in rna_definition(group).properties if prop.is_runtime)
            case IDPropertyGroup():
                return any(map(present, current.values()))
            case list() | bpy.types.bpy_prop_collection():
                return bool(current)
            case None:
                return False
            case _:
                return True

    return struct.is_property_set(name, ghost=False) and present(getattr(struct, name))


def scalar_value(value: object, /) -> Scalar:
    """Narrows a host member read to its scalar, raising `TypeError` for non-scalar host values."""
    match value:
        case bool() | int() | float() | str() as scalar:
            return scalar
        case other:
            raise TypeError(other)


def assign(owner: object, name: str, value: object) -> Result[None, AttributeError | TypeError | ValueError | ReferenceError]:
    """Assigns a native member, preserving its lookup, value, and lifetime failures."""
    try:
        setattr(owner, name, value)
    except (AttributeError, TypeError, ValueError, ReferenceError) as error:
        return Error(error)
    return Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DTYPES", "Scalar", "Value", "assign", "custom_read", "is_stored"]
