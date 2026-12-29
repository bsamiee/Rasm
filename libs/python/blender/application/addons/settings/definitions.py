"""Properties a class states in its annotations, and the property groups an add-on registers from them, with the callbacks they run."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager
from functools import cache
import graphlib
from inspect import get_annotations
from types import FunctionType, MappingProxyType, prepare_class
from typing import Final, get_args, Literal, Never, ReadOnly, TypedDict, TypeGuard, TypeIs

import bpy
from expression import Option, option, Some
import numpy

from rasm.addons.addon import Addon
from rasm.datablocks.ids.references import embedding_id, IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items, EnumItem, items_or_none
from rasm.datablocks.rna.structs import BpyStruct, property_at
from rasm.records.faults import Outcome
from rasm.records.iterables import reachable

# --- [TYPES] ----------------------------------------------------------------------------

type EnumRow = tuple[str, str, str] | tuple[str, str, str, int] | EnumItem | EnumItem[int] | None
type UpdateCallback = Callable[[BpyStruct, bpy.types.Context], None]
type ChoiceRow = tuple[str, str, str, int | Callable[[], int], int]


class PropertyCallbacks[T: BpyStruct = BpyStruct](TypedDict, total=False):
    """Callbacks of one property over owners of `T`, as `bpy.props` takes them. `items` also takes the rows themselves."""

    items: ReadOnly[tuple[EnumRow, ...] | Callable[[T, bpy.types.Context | None], Iterable[EnumRow]]]
    get: ReadOnly[Callable[[T], object]]
    set: ReadOnly[Callable[[T, Never], None]]
    get_transform: ReadOnly[Callable[[T, Never, bool], object]]
    set_transform: ReadOnly[Callable[[T, Never, Never, bool], object]]
    poll: ReadOnly[Callable[[T, Never], bool]]
    update: ReadOnly[Callable[[T, bpy.types.Context], None]]
    search: ReadOnly[Callable[[T, bpy.types.Context, str], Iterable[str | tuple[str, str]]]]


# --- [VALUES] ---------------------------------------------------------------------------

CALLBACK_ARITIES: Final[Mapping[str, Literal[1, 2, 3, 4]]] = MappingProxyType({"get": 1, "set": 2, "update": 2, "poll": 2, "get_transform": 3, "search": 3, "set_transform": 4, "items": 2})

TEXT_SUBTYPES: Final = frozenset({"FILE_PATH", "DIR_PATH", "FILE_NAME", "BYTE_STRING", "PASSWORD"})
ARRAY_SUBTYPES: Final = frozenset([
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
])
NUMBERS: Final[Mapping[type[bpy.types.Property], tuple[bpy.props._PropertyDeferred, bpy.props._PropertyDeferred]]] = MappingProxyType({
    bpy.types.FloatProperty: (bpy.props.FloatProperty(), bpy.props.FloatVectorProperty()),
    bpy.types.IntProperty: (bpy.props.IntProperty(), bpy.props.IntVectorProperty()),
    bpy.types.BoolProperty: (bpy.props.BoolProperty(), bpy.props.BoolVectorProperty()),
})
"""Definitions of a single number and of an array of them."""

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


def redeclared(prop: bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.BoolProperty | bpy.types.StringProperty | bpy.types.EnumProperty, /) -> bpy.props._PropertyDeferred:
    """Return the definition that repeats a property of Blender's own: its text, subtype, unit, limits, step, precision, default, shape and items."""
    text = {"name": prop.name, "description": prop.description, "translation_context": prop.translation_context}
    match prop:
        case bpy.types.FloatProperty() | bpy.types.IntProperty() | bpy.types.BoolProperty():
            shape = Descriptor.dimensions(prop)
            subtype = {"subtype": prop.subtype if bool(shape) == (prop.subtype in ARRAY_SUBTYPES) else "NONE"}
            default = {"size": shape, "default": numpy.resize(numpy.asarray(prop.default_array), shape).tolist()} if shape else {"default": prop.default}
            limits = {} if isinstance(prop, bpy.types.BoolProperty) else {"min": prop.hard_min, "max": prop.hard_max, "soft_min": prop.soft_min, "soft_max": prop.soft_max, "step": prop.step}
            unit = {"unit": prop.unit, "precision": prop.precision} if isinstance(prop, bpy.types.FloatProperty) else {}
            return replaced_keywords(NUMBERS[type(prop)][bool(shape)], text | subtype | default | limits | unit)
        case bpy.types.StringProperty():
            raw = property_at(prop, "default")
            held = raw.as_bytes() if prop.subtype == "BYTE_STRING" and isinstance(raw, bpy.types.bpy_prop) else prop.default
            return replaced_keywords(bpy.props.StringProperty(default=held, maxlen=prop.length_max), text | ({"subtype": prop.subtype} if prop.subtype in TEXT_SUBTYPES else {}))
        case bpy.types.EnumProperty():
            flags = {"default": set(prop.default_flag), "options": {"ENUM_FLAG"}} if prop.is_enum_flag else {"default": prop.default}
            return replaced_keywords(bpy.props.EnumProperty(items=enum_items(prop.enum_items)), text | flags)


def subclass[T](base: type[T], name: str, members: Mapping[str, object], /) -> type[T]:
    """Return a class of a name that derives from another one and has these members."""
    bases = (base,)
    factory, namespace, keywords = prepare_class(name, bases)
    namespace.update(members)
    derived: object = factory(name, bases, namespace, **keywords)
    if not isinstance(derived, type) or not issubclass(derived, base):
        raise TypeError(derived)
    return derived


def annotated_subclass[T](form: type[T], name: str, annotations: Mapping[str, object], /) -> type[T]:
    """Return a subclass with annotations of its own, in the module of the class it derives from."""
    return subclass(form, name, {"__module__": form.__module__, "__annotations__": dict(annotations)})


def group_target(definition: bpy.props._PropertyDeferred, /) -> type[bpy.types.PropertyGroup] | None:
    """Return the property group a pointer or collection holds."""
    match definition.function, definition.keywords.get("type"):
        case constructor, type() as target if constructor in {bpy.props.PointerProperty, bpy.props.CollectionProperty} and issubclass(target, bpy.types.PropertyGroup):
            return target
        case _:
            return None


def group_definitions(form: type[bpy.types.PropertyGroup], /) -> dict[type[bpy.types.PropertyGroup], dict[str, bpy.props._PropertyDeferred]]:
    """Read each group's properties once, in the order the form reaches them."""
    fields = cache(property_definitions)
    groups = reachable((form,), lambda group: (target for definition in fields(group).values() if (target := group_target(definition)) is not None))
    return {group: fields(group) for group in groups}


def hosted(
    definition: bpy.props._PropertyDeferred,
    /,
    *,
    remap: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = MappingProxyType({}),
    callbacks: PropertyCallbacks[Never] | None = None,
    update: UpdateCallback | None = None,
) -> bpy.props._PropertyDeferred:
    """Bind callbacks and resolve the registered targets of pointer and collection properties."""
    supplied = callbacks or {}
    keywords = definition.keywords.copy()
    keywords.update(supplied)
    target = group_target(definition)
    pointed = remap.get(target, target) if target is not None else None

    def notifying(notify: UpdateCallback, /) -> dict[str, object]:
        prior = keywords.get("update")

        def updated(owner: BpyStruct, context: bpy.types.Context) -> None:
            if callable(prior):
                prior(owner, context)
            notify(owner, context)

        return {"update": updated}

    def adapted(name: str, callback: Callable[[*tuple[object, ...]], object], /) -> object:
        match name, CALLBACK_ARITIES[name]:
            case "items", _:
                return kept_items(keywords[name])
            case _, 1:
                return lambda a, /: callback(a)
            case _, 2:
                return lambda a, b, /: callback(a, b)
            case _, 3:
                return lambda a, b, c, /: callback(a, b, c)
            case _, 4:
                return lambda a, b, c, d, /: callback(a, b, c, d)

    adapted_keywords = {name: adapted(name, callback) for name, callback in keywords.items() if _callback_needs_hosting(callback, name)}
    updates = notifying(update) if update is not None and target is None and definition.function is not bpy.props.CollectionProperty else {}
    overrides = {**supplied, **adapted_keywords, **updates, **({"type": pointed} if pointed is not target else {})}
    return replaced_keywords(definition, overrides) if overrides else definition


def kept_items(callback: Callable[[BpyStruct, bpy.types.Context | None], Iterable[EnumRow]], /) -> Callable[[BpyStruct, bpy.types.Context | None], tuple[tuple[object, ...] | None, ...]]:
    strings: dict[str, str] = {}

    def items(owner: BpyStruct, context: bpy.types.Context | None, /) -> tuple[tuple[object, ...] | None, ...]:
        return tuple(None if row is None else tuple(strings.setdefault(value, value) if isinstance(value, str) else value for value in row) for row in callback(owner, context))

    return items


def _callback_needs_hosting(callback: object, name: str, /) -> TypeGuard[Callable[[*tuple[object, ...]], object]]:
    """Whether Blender needs function adaptation or retained enum strings for this callback."""
    match CALLBACK_ARITIES.get(name), callback:
        case None, _:
            return False
        case arity, FunctionType() as function:
            return function.__code__.co_argcount != arity or (name == "items" and function.__code__ not in kept_items.__code__.co_consts)
        case _:
            return callable(callback)


def shown_choice[T: BpyStruct](rows: Callable[[T], Iterable[ChoiceRow]], current: Callable[[T], str | None], pick: Callable[[T, str], object], /) -> PropertyCallbacks[T]:
    """Return the callbacks of an enum over a choice kept elsewhere, both read and taken by the identifier of a row.

    A row is an enum item whose picture can be a function, called where the enum draws and not where it is read. `current` names the row shown, none where it answers `None`.
    `pick` runs while Blender sets the enum, so what a choice changes elsewhere goes through `scheduler.deferred`.
    """

    def items(owner: T, _context: bpy.types.Context | None) -> Iterable[EnumRow]:
        return items_or_none(tuple((name, title, about, icon if isinstance(icon, int) else icon(), number) for name, title, about, icon, number in rows(owner)))

    def shown(owner: T) -> int:
        name = current(owner)
        return next((number for held, *_, number in rows(owner) if held == name), 0)

    def picked(owner: T, value: int) -> None:
        for name in (held for held, *_, number in rows(owner) if number == value):
            pick(owner, name)

    return PropertyCallbacks[T](items=items, get=shown, set=picked)


def is_stated(callbacks: object, /) -> TypeIs[Mapping[str, PropertyCallbacks[Never]]]:
    """Whether callbacks are stated by name, in place of a function or a scope that gives them."""
    return isinstance(callbacks, Mapping)


def scoped_fields(
    addon: Addon, form: type[bpy.types.PropertyGroup], callbacks: Mapping[str, PropertyCallbacks[Never]], update: UpdateCallback | None = None, /, *, scope: str
) -> dict[str, bpy.props._PropertyDeferred]:
    """Derive the nested groups and the fields to install on an operator or attachment, leaving the source classes as they were."""
    fields = group_definitions(form)
    dependencies = {group: tuple(target for prop in props.values() if (target := group_target(prop)) is not None) for group, props in fields.items()}
    groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}

    def rebuilt(group: type[bpy.types.PropertyGroup], bindings: Mapping[str, PropertyCallbacks[Never]], /) -> dict[str, bpy.props._PropertyDeferred]:
        return {name: hosted(definition, remap=groups, callbacks=bindings.get(name), update=update) for name, definition in fields[group].items()}

    for group in tuple(graphlib.TopologicalSorter(dependencies).static_order())[:-1]:
        groups[group] = annotated_subclass(group, addon.name(bpy.types.PropertyGroup, f"{scope}_{group.__name__}"), rebuilt(group, {}))
    return rebuilt(form, callbacks)


def reconciling[T: bpy.types.ID](kind: type[T], write: Callable[[IdReference[T], Addon], Outcome[Option[str]]], /) -> Callable[[Addon], AbstractContextManager[UpdateCallback]]:
    """Return the update of settings on data-blocks of a kind that runs `write` once per changed block on the next pass of the main loop.

    The text it returns names the undo step.
    """

    @contextmanager
    def deferring(addon: Addon) -> Generator[UpdateCallback]:
        with addon.scheduler.deferred(write) as deferred:

            def updated(owner: BpyStruct, _context: bpy.types.Context) -> None:
                match option.of_optional(owner.id_data).bind(embedding_id):
                    case Some(found) if isinstance(found, kind):
                        deferred(IdReference.of(found), addon)
                    case _:
                        pass

            yield updated

    return deferring


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ChoiceRow", "PropertyCallbacks", "UpdateCallback", "property_definitions", "reconciling", "redeclared", "shown_choice"]
