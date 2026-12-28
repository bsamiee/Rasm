"""Values an RNA property holds: their types, the bounds and lengths it can store, and lengths in the units of a scene."""

from collections.abc import Mapping
from functools import partial
import os
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Ok, Result
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import numpy
from numpy.typing import NDArray

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct, rna_definition, RnaOwner
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

DTYPES: Final[Mapping[type[bpy.types.Property], type[numpy.bool | numpy.int32 | numpy.float32]]] = MappingProxyType({
    bpy.types.BoolProperty: numpy.bool,
    bpy.types.IntProperty: numpy.int32,
    bpy.types.FloatProperty: numpy.float32,
    bpy.types.EnumProperty: numpy.int32,
})

PATH_SUBTYPES: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME"})
LIMITS: Final = ("min_value", "max_value")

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


def is_limit(owner: RnaOwner, prop: bpy.types.Property, /) -> bool:
    """Whether a property bounds a sibling's value, as the limits of a node group input do its default."""
    return isinstance(owner, bpy.types.NodeTreeInterfaceSocket) and prop.identifier in LIMITS


def float_bounds(owner: RnaOwner, prop: bpy.types.FloatProperty, /) -> tuple[float, float]:
    """Uses socket storage limits for standard inputs and declared bounds for group inputs."""
    match owner, prop.identifier:
        case bpy.types.NodeSocketStandard(type="VALUE"), "default_value":
            full = float(numpy.finfo(numpy.float32).max)
            return (0.0 if prop.subtype == "UNSIGNED" else -full, full)
        case bpy.types.NodeTreeInterfaceSocket(), "default_value":
            low, high = LIMITS
            return getattr(owner, low, prop.hard_min), getattr(owner, high, prop.hard_max)
        case _:
            return prop.hard_min, prop.hard_max


@numpy.errstate(over="ignore")
def storable_floats(prop: bpy.types.FloatProperty, value: float | tuple[float, ...] | NDArray[numpy.float64], *, limits: tuple[float, float] | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Returns float32 storage, with a fault outside the supplied or declared bounds."""
    low, high = (prop.hard_min, prop.hard_max) if limits is None else limits
    return Ok(numpy.asarray(value, dtype=numpy.float32)).filter_with(
        lambda target: not numpy.any((target < low) | (target > high)), lambda _: Fault.of(Reason.OUTSIDE, prop, value, member=f"values within hard range [{low}, {high}]")
    )


def storable_text[T: str | bytes](prop: bpy.types.StringProperty, value: T) -> Outcome[T]:
    """Returns storable value, outside fault for NUL or text past the host's length."""
    path = prop.subtype in PATH_SUBTYPES
    encoded = (os.fsencode(value) if path else value.encode()) if isinstance(value, str) else value
    return (
        Ok(value)
        .filter_with(lambda _: prop.subtype == "BYTE_STRING" or path or isinstance(value, str), lambda _: Fault.of(Reason.OUTSIDE, prop, type(value), member=str))
        .filter_with(lambda _: prop.subtype == "BYTE_STRING" or b"\x00" not in encoded, lambda _: Fault.of(Reason.OUTSIDE, prop, value, member="text without NUL"))
        .filter_with(lambda _: not prop.length_max or len(encoded) < prop.length_max, lambda _: Fault.of(Reason.OUTSIDE, prop, f"{len(encoded)} bytes", member=f"at most {prop.length_max - 1} bytes"))
    )


def length_scale(units: bpy.types.UnitSettings, /) -> float:
    """Returns meters per Blender unit, using the host's unscaled default for a unitless scene."""
    return 1.0 if units.system == bpy.utils.units.systems.NONE else units.scale_length


def parse_length(scene: bpy.types.Scene, source: str) -> Outcome[float]:
    """Parses a length in the scene's unit system and returns Blender units."""
    units = scene.unit_settings
    return (
        catch(bpy.utils.units.to_value, exception=ValueError)(units.system, bpy.utils.units.categories.LENGTH, source.strip(), str_ref_unit=f"1 {units.length_unit}")
        .map(lambda value: value / length_scale(units))
        .map_error(partial(Fault.of, Reason.UNREADABLE, source))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DTYPES", "Scalar", "Value", "custom_read", "float_bounds", "is_stored", "length_scale", "parse_length", "storable_floats", "storable_text"]
