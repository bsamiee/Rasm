"""RNA float bounds, storage precision and text length limits."""

import os
from typing import Annotated, Final

import bpy
from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.paths import Native
from rasm.datablocks.rna.values import converted_value
from rasm.records.faults import Fault, Outcome, Reason

# --- [CONSTANTS] -----------------------------------------------------------------------

PATH_SUBTYPES: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME"})


# --- [OPERATIONS] ----------------------------------------------------------------------


def float_bounds(owner: Native, prop: bpy.types.FloatProperty, /) -> tuple[float, float]:
    """Uses socket storage limits for standard inputs and declared bounds for group inputs."""
    match owner, prop.identifier:
        case bpy.types.NodeSocketStandard(type="VALUE"), "default_value":
            full = float(numpy.finfo(numpy.float32).max)
            return (0.0 if prop.subtype == "UNSIGNED" else -full, full)
        case bpy.types.NodeTreeInterfaceSocket(), "default_value":
            return getattr(owner, "min_value", prop.hard_min), getattr(owner, "max_value", prop.hard_max)
        case _:
            return prop.hard_min, prop.hard_max


@numpy.errstate(over="ignore")
def quantized_floats(prop: bpy.types.FloatProperty, value: float | tuple[float, ...] | NDArray[numpy.float64], *, limits: tuple[float, float] | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Returns float32 storage, with a fault outside the supplied or declared bounds."""
    low, high = (prop.hard_min, prop.hard_max) if limits is None else limits
    return Ok(numpy.asarray(value, dtype=numpy.float32)).filter_with(
        lambda target: not numpy.any((target < low) | (target > high)), lambda _: Fault.of(Reason.OUTSIDE, prop, value, member=f"values within hard range [{low}, {high}]")
    )


def storable_text[T: str | bytes](prop: bpy.types.StringProperty, value: T) -> Outcome[T]:
    """Returns storable value, outside fault for NUL or text past the host's length."""
    path = prop.subtype in PATH_SUBTYPES
    encoded = (os.fsencode(value) if path else value.encode()) if isinstance(value, str) else value
    text = Ok(value) if prop.subtype == "BYTE_STRING" else converted_value(os.fsdecode(value) if path else value, Annotated[str, msgspec.Meta(pattern=r"^[^\x00]*$")], prop)
    return text.bind(lambda _: converted_value(encoded, Annotated[bytes, msgspec.Meta(max_length=prop.length_max - 1)], prop) if prop.length_max else Ok(encoded)).map(lambda _: value)


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["PATH_SUBTYPES", "float_bounds", "quantized_floats", "storable_text"]
