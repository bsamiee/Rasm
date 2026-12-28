"""The `bpy.props` definitions a class states in its annotations, read and changed without touching the class."""

from collections.abc import Iterator, Mapping
from inspect import get_annotations
from types import prepare_class
from typing import get_args

import bpy

# --- [OPERATIONS] -----------------------------------------------------------------------


def property_definitions(form: type, /) -> dict[str, bpy.props._PropertyDeferred]:
    """Return the definition of each property a class declares, those of its bases first."""
    hints: dict[str, object] = {name: hint for base in reversed(form.__mro__) for name, hint in get_annotations(base, eval_str=True).items()}
    return {name: definition for name, hint in hints.items() for definition in (hint, *get_args(hint)) if isinstance(definition, bpy.props._PropertyDeferred)}


def replaced_keywords(definition: bpy.props._PropertyDeferred, keywords: Mapping[str, object], /) -> bpy.props._PropertyDeferred:
    """Return a copy of a definition with some keywords changed."""
    match definition.function(**{**definition.keywords, **keywords}):
        case bpy.props._PropertyDeferred() as fresh:
            return fresh
        case other:
            raise TypeError(other)


def annotated_subclass[T](form: type[T], name: str, annotations: Mapping[str, object], /) -> type[T]:
    """Return a subclass with annotations of its own, in the module of the class it derives from."""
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
    """Return the property group a pointer or collection holds."""
    match definition.function, definition.keywords.get("type"):
        case constructor, type() as target if constructor in {bpy.props.PointerProperty, bpy.props.CollectionProperty} and issubclass(target, bpy.types.PropertyGroup):
            return target
        case _:
            return None


def group_targets(group: type[bpy.types.PropertyGroup], /) -> Iterator[type[bpy.types.PropertyGroup]]:
    """Return the property groups a group holds directly."""
    return (target for definition in property_definitions(group).values() if (target := group_target(definition)) is not None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["property_definitions"]
