"""Deferred Blender property definitions and their target types."""

from collections.abc import Iterator, Mapping
from inspect import get_annotations
from types import prepare_class
from typing import get_args

import bpy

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


def subclass[T](form: type[T], name: str, annotations: Mapping[str, object], /) -> type[T]:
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["annotated", "group_target", "group_targets", "replaced_keywords", "subclass"]
