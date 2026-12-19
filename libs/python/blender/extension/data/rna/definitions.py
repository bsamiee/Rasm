"""Property definitions derived from native RNA metadata."""

from collections.abc import Mapping
from functools import partial
from types import MappingProxyType
from typing import Final, Protocol, runtime_checkable

import bpy
import numpy

from .descriptors import Descriptor
from .enums import choices
from .properties import replaced_keywords

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class BytesProperty(Protocol):
    """Blender 5.4 `bpy_prop` exposing raw `BYTE_STRING` bytes via `as_bytes()`."""

    def as_bytes(self) -> bytes:
        """Returns raw bytes without UTF-8 decoding."""


# --- [CONSTANTS] ------------------------------------------------------------------------

ARRAYED: Final = frozenset({
    "COLOR",
    "TRANSLATION",
    "DIRECTION",
    "VELOCITY",
    "ACCELERATION",
    "MATRIX",
    "EULER",
    "QUATERNION",
    "AXISANGLE",
    "XYZ",
    "XYZ_LENGTH",
    "COLOR_GAMMA",
    "COORDINATES",
    "LAYER",
    "LAYER_MEMBER",
})
NUMBERS: Final[Mapping[tuple[type[bpy.types.Property], bool], bpy.props._PropertyDeferred]] = MappingProxyType({
    (bpy.types.FloatProperty, False): bpy.props.FloatProperty(),
    (bpy.types.FloatProperty, True): bpy.props.FloatVectorProperty(),
    (bpy.types.IntProperty, False): bpy.props.IntProperty(),
    (bpy.types.IntProperty, True): bpy.props.IntVectorProperty(),
    (bpy.types.BoolProperty, False): bpy.props.BoolProperty(),
    (bpy.types.BoolProperty, True): bpy.props.BoolVectorProperty(),
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def redeclared(prop: bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.BoolProperty | bpy.types.StringProperty | bpy.types.EnumProperty, /) -> bpy.props._PropertyDeferred:
    """Returns the `bpy.props` definition matching a host property's text, subtype, unit, bounds, step, precision, default, array shape, and items."""
    match prop:
        case bpy.types.FloatProperty() | bpy.types.IntProperty() | bpy.types.BoolProperty():
            shape, arrayed = Descriptor.dimensions(prop), prop.subtype in ARRAYED
            return replaced_keywords(
                NUMBERS[type(prop), bool(shape)],
                {
                    "name": prop.name,
                    "description": prop.description,
                    "translation_context": prop.translation_context,
                    **(
                        {"size": shape, "default": numpy.resize(numpy.asarray(prop.default_array), shape).tolist(), "subtype": prop.subtype if arrayed else "NONE"}
                        if shape
                        else {"default": prop.default, "subtype": "NONE" if arrayed else prop.subtype}
                    ),
                    **({} if isinstance(prop, bpy.types.BoolProperty) else {"min": prop.hard_min, "max": prop.hard_max, "soft_min": prop.soft_min, "soft_max": prop.soft_max, "step": prop.step}),
                    **({"unit": prop.unit, "precision": prop.precision} if isinstance(prop, bpy.types.FloatProperty) else {}),
                },
            )
        case bpy.types.StringProperty():
            default: str | bytes = byte_default(prop) if prop.subtype == "BYTE_STRING" else prop.default
            text = partial(bpy.props.StringProperty, name=prop.name, description=prop.description, translation_context=prop.translation_context, default=default, maxlen=prop.length_max)
            match prop.subtype:
                case "FILE_PATH" | "DIR_PATH" | "FILE_NAME" | "BYTE_STRING" | "PASSWORD" as subtype:
                    return text(subtype=subtype)
                case _:
                    return text()
        case bpy.types.EnumProperty():
            definition = partial(bpy.props.EnumProperty, name=prop.name, description=prop.description, translation_context=prop.translation_context, items=choices(prop.enum_items))
            return definition(default=set(prop.default_flag), options={"ENUM_FLAG"}) if prop.is_enum_flag else definition(default=prop.default)


def byte_default(prop: bpy.types.StringProperty, /) -> bytes:
    """Reads a `BYTE_STRING` default without UTF-8 loss via Blender 5.4 `as_bytes()`."""
    match prop.path_resolve("default", False):  # ruff: ignore[boolean-positional-value-in-call]
        case BytesProperty() as raw:
            return raw.as_bytes()
        case bytes(raw_bytes):
            return raw_bytes
        case _:
            return prop.default.encode("utf-8")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["redeclared"]
