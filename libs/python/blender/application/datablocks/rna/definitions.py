"""`bpy.props` definitions read from annotations, changed by keyword, and copied from native properties."""

from collections.abc import Iterator, Mapping
from inspect import get_annotations
from types import MappingProxyType, prepare_class
from typing import Final, get_args

import bpy
import numpy

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.limits import PATH_SUBTYPES
from rasm.datablocks.rna.structs import resolve_path

# --- [VALUES] ---------------------------------------------------------------------------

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


def annotated(form: type) -> dict[str, bpy.props._PropertyDeferred]:
    """Reads deferred property definitions from annotations without resolving nested typing references."""
    hints: dict[str, object] = {name: hint for base in reversed(form.__mro__) for name, hint in get_annotations(base, eval_str=True).items()}
    return {name: definition for name, hint in hints.items() for definition in (hint, *get_args(hint)) if isinstance(definition, bpy.props._PropertyDeferred)}


def replaced_keywords(definition: bpy.props._PropertyDeferred, keywords: Mapping[str, object], /) -> bpy.props._PropertyDeferred:
    """Copy the property definition with the supplied keyword overrides."""
    match definition.function(**{**definition.keywords, **keywords}):
        case bpy.props._PropertyDeferred() as fresh:
            return fresh
        case other:
            raise TypeError(other)


def annotated_subclass[T](form: type[T], name: str, annotations: Mapping[str, object], /) -> type[T]:
    """Build a subclass with its own RNA annotations in the form's module."""
    bases = (form,)
    factory, namespace, keywords = prepare_class(name, bases)
    namespace.update(__module__=form.__module__, __annotations__=dict(annotations))
    derived: object = factory(name, bases, namespace, **keywords)
    match derived:
        case type() if issubclass(derived, form):
            return derived
        case _:
            raise TypeError(derived)


def group_target(definition: bpy.props._PropertyDeferred, /) -> type[bpy.types.PropertyGroup] | None:
    """Returns the property group held by a pointer or collection property."""
    match definition.function, definition.keywords.get("type"):
        case constructor, type() as target if constructor in {bpy.props.PointerProperty, bpy.props.CollectionProperty} and issubclass(target, bpy.types.PropertyGroup):
            return target
        case _:
            return None


def group_targets(group: type[bpy.types.PropertyGroup], /) -> Iterator[type[bpy.types.PropertyGroup]]:
    """Follows pointer and collection definitions on the actual, possibly scoped, form."""
    return (target for definition in annotated(group).values() if (target := group_target(definition)) is not None)


def redeclared(prop: bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.BoolProperty | bpy.types.StringProperty | bpy.types.EnumProperty, /) -> bpy.props._PropertyDeferred:
    """Returns the `bpy.props` definition matching a host property's text, subtype, unit, bounds, step, precision, default, array shape, and items."""
    text = {"name": prop.name, "description": prop.description, "translation_context": prop.translation_context}
    match prop:
        case bpy.types.FloatProperty() | bpy.types.IntProperty() | bpy.types.BoolProperty():
            shape, arrayed = Descriptor.dimensions(prop), prop.subtype in ARRAYED
            return replaced_keywords(
                NUMBERS[type(prop), bool(shape)],
                {
                    **text,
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
            subtype = {"subtype": prop.subtype} if prop.subtype in PATH_SUBTYPES | {"BYTE_STRING", "PASSWORD"} else {}
            return replaced_keywords(bpy.props.StringProperty(default=default, maxlen=prop.length_max), text | subtype)
        case bpy.types.EnumProperty():
            flags = {"default": set(prop.default_flag), "options": {"ENUM_FLAG"}} if prop.is_enum_flag else {"default": prop.default}
            return replaced_keywords(bpy.props.EnumProperty(items=enum_items(prop.enum_items)), text | flags)


def byte_default(prop: bpy.types.StringProperty, /) -> bytes:
    """Reads a `BYTE_STRING` default without UTF-8 loss via `as_bytes()`."""
    match resolve_path(prop, ("default",)):
        case bpy.types.bpy_prop() as raw:
            return raw.as_bytes()
        case bytes(raw_bytes):
            return raw_bytes
        case _:
            return prop.default.encode("utf-8")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["annotated", "annotated_subclass", "group_target", "group_targets", "redeclared", "replaced_keywords"]
