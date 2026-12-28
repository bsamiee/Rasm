"""RNA float bounds, storage precision and text length limits."""

import os
from typing import Final

import bpy
from expression import Ok
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.structs import RnaOwner
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

PATH_SUBTYPES: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME"})
LIMITS: Final = ("min_value", "max_value")

# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["float_bounds", "storable_floats", "storable_text"]
