"""Values an RNA property holds: their types, what it can store of one, and lengths in the units of a scene."""

from collections.abc import Mapping
from functools import partial
import os
from types import MappingProxyType
from typing import Annotated, Final, overload

import bpy
from expression import Ok
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.structs import BpyStruct, rna_definition, RnaOwner
from rasm.records.faults import converted_value, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

DTYPES: Final[Mapping[type[bpy.types.Property], type[numpy.bool | numpy.int32 | numpy.float32]]] = MappingProxyType({
    bpy.types.BoolProperty: numpy.bool,
    bpy.types.IntProperty: numpy.int32,
    bpy.types.FloatProperty: numpy.float32,
    bpy.types.EnumProperty: numpy.int32,
})

PATH_SUBTYPES: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME"})

# --- [TYPES] ----------------------------------------------------------------------------

type Scalar = bool | int | float | str
type Value = Scalar | tuple[Scalar, ...] | IdName | None
type Assignable = Value | bytes | BpyStruct

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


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
            case _:
                return current is not None

    return struct.is_property_set(name, ghost=False) and present(getattr(struct, name))


def scalar_value(value: object, /) -> Scalar:
    """Narrows a host member read to its scalar, raising `TypeError` for non-scalar host values."""
    match value:
        case bool() | int() | float() | str() as scalar:
            return scalar
        case other:
            raise TypeError(other)


def snapshot_value(value: Value | BpyStruct, /) -> Value:
    """Replaces a data-block with its `IdName` and any other RNA struct with its type identifier. Other values pass through unchanged."""
    match value:
        case bpy.types.ID() as block:
            return IdName.of(block)
        case bpy.types.bpy_struct() as pointed:
            return rna_definition(pointed).identifier
        case held:
            return held


# --- [STORAGE]


def float_bounds(owner: RnaOwner, prop: bpy.types.FloatProperty, /) -> tuple[float, float]:
    """Uses socket storage limits for standard inputs and declared bounds for group inputs."""
    match owner, prop.identifier:
        case bpy.types.NodeSocketStandard(type="VALUE"), "default_value":
            full = float(numpy.finfo(numpy.float32).max)
            return (0.0 if prop.subtype == "UNSIGNED" else -full, full)
        case bpy.types.NodeTreeInterfaceSocket(), "default_value":
            return getattr(owner, "min_value", prop.hard_min), getattr(owner, "max_value", prop.hard_max)
        case _:
            return prop.hard_min, prop.hard_max


@overload
def storable(prop: bpy.types.IntProperty, value: object) -> Outcome[int | tuple[int, ...]]: ...
@overload
def storable(prop: bpy.types.FloatProperty, value: object, *, limits: tuple[float, float] | None = None) -> Outcome[NDArray[numpy.float32]]: ...
@overload
def storable[T: str | bytes](prop: bpy.types.StringProperty, value: T) -> Outcome[T]: ...
def storable(prop: bpy.types.IntProperty | bpy.types.FloatProperty | bpy.types.StringProperty, value: object, *, limits: tuple[float, float] | None = None) -> Outcome[object]:
    """Returns a number, an array or a text as Blender stores it, a fault for one it would clip or cut.

    Numbers hold within the hard range of the property, or for floats within `limits`. Text has no NUL and fits the length Blender keeps.
    """
    match prop:
        case bpy.types.IntProperty():
            bounded = Annotated[int, msgspec.Meta(ge=prop.hard_min, le=prop.hard_max)]
            return converted_value(bounded | tuple[bounded, ...], prop, value)
        case bpy.types.FloatProperty():
            low, high = limits or (prop.hard_min, prop.hard_max)
            numbers: Outcome[object] = Ok(value) if isinstance(value, numpy.ndarray) else converted_value(float | tuple[float, ...], prop, value)
            with numpy.errstate(over="ignore"):
                return numbers.map(lambda held: numpy.asarray(held, numpy.float32)).filter_with(
                    lambda held: bool(numpy.all((held >= low) & (held <= high))), lambda _: Fault.of(Reason.OUTSIDE, prop, value, member=f"values within hard range [{low}, {high}]")
                )
        case bpy.types.StringProperty():
            raw, path, most = prop.subtype == "BYTE_STRING", prop.subtype in PATH_SUBTYPES, prop.length_max
            encoded = value if isinstance(value, bytes) else os.fsencode(str(value)) if path else str(value).encode()
            return (
                Ok(value)
                .filter_with(lambda _: raw or path or isinstance(value, str), lambda _: Fault.of(Reason.OUTSIDE, prop, type(value), member=str))
                .filter_with(lambda _: raw or b"\x00" not in encoded, lambda _: Fault.of(Reason.OUTSIDE, prop, value, member="text without NUL"))
                .filter_with(lambda _: not most or len(encoded) < most, lambda _: Fault.of(Reason.OUTSIDE, prop, f"{len(encoded)} bytes", member=f"at most {most - 1} bytes"))
            )


# --- [LENGTHS]


def length_scale(scene: bpy.types.Scene | None, /) -> float:
    """Returns meters per Blender unit, one in a scene without units and where there is no scene."""
    return 1.0 if scene is None or scene.unit_settings.system == bpy.utils.units.systems.NONE else scene.unit_settings.scale_length


def parse_length(scene: bpy.types.Scene, source: str) -> Outcome[float]:
    """Parses a length in the scene's unit system and returns Blender units."""
    units = scene.unit_settings
    return (
        catch(bpy.utils.units.to_value, exception=ValueError)(units.system, bpy.utils.units.categories.LENGTH, source.strip(), str_ref_unit=f"1 {units.length_unit}")
        .map(lambda value: value / length_scale(scene))
        .map_error(partial(Fault.of, Reason.UNREADABLE, source))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DTYPES", "Assignable", "Scalar", "Value", "is_stored", "length_scale", "parse_length", "snapshot_value", "storable"]
