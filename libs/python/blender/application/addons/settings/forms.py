"""Property groups an add-on registers under its own names, and the callbacks of their properties."""

from base64 import b32encode
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import AbstractContextManager, contextmanager
import graphlib
from types import FunctionType, MappingProxyType
from typing import Final, Literal, Never, ReadOnly, TypedDict, TypeGuard
from uuid import NAMESPACE_URL, uuid5

import bpy
from expression import Option, option, Some

from rasm.addons.addon import Addon
from rasm.addons.settings.definitions import annotated_subclass, group_target, group_targets, property_definitions, replaced_keywords
from rasm.datablocks.ids.references import embedding_id, IdReference
from rasm.datablocks.rna.enums import EnumRow
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Outcome
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

CALLBACK_ARITIES: Final[Mapping[str, Literal[1, 2, 3, 4]]] = MappingProxyType({"get": 1, "set": 2, "update": 2, "poll": 2, "get_transform": 3, "search": 3, "set_transform": 4, "items": 2})
MAX_STRUCT_NAME_BYTES: Final = 63

# --- [TYPES] ----------------------------------------------------------------------------

type Update = Callable[[BpyStruct, bpy.types.Context], None]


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


# --- [OPERATIONS] -----------------------------------------------------------------------


def hosted(
    definition: bpy.props._PropertyDeferred,
    /,
    *,
    remap: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = MappingProxyType({}),
    callbacks: PropertyCallbacks[Never] | None = None,
    update: Update | None = None,
) -> bpy.props._PropertyDeferred:
    """Bind callbacks and resolve the registered targets of pointer and collection properties."""
    supplied = callbacks or {}
    keywords = definition.keywords.copy()
    keywords.update(supplied)
    target = group_target(definition)
    pointed = remap.get(target, target) if target is not None else None

    def notifying(notify: Update, /) -> dict[str, object]:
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


def needs_hosting(form: type, /) -> bool:
    """Whether a class already exposes the property definitions and callbacks Blender can register directly."""
    declared = vars(form).get("__annotations__", {})
    return any(
        declared.get(name) is not definition or any(_callback_needs_hosting(callback, keyword) for keyword, callback in definition.keywords.items())
        for name, definition in property_definitions(form).items()
    )


def hosted_annotations(form: type, /, *, remap: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = MappingProxyType({})) -> dict[str, bpy.props._PropertyDeferred]:
    """Returns fresh hosted property definitions for `form`, remapping pointer/collection targets without mutating `form.__annotations__`."""
    return {name: hosted(definition, remap=remap) for name, definition in property_definitions(form).items()}


def with_callbacks[T: BpyStruct](form: type[T], /, **callbacks: PropertyCallbacks | PropertyCallbacks[T]) -> type[T]:
    """Return a form whose named properties take the callbacks, leaving the class it derives from as it was."""
    held = property_definitions(form)
    return annotated_subclass(form, form.__name__, {name: replaced_keywords(held[name], bound) for name, bound in callbacks.items()})


def scoped_group_name(addon: Addon, cls: type[bpy.types.PropertyGroup], /, *, scope: str = "") -> str:
    """Return a property group's RNA class name under the add-on, free of collisions and within 63 bytes."""
    stem = f"{scope}_{cls.__name__}" if scope else cls.__name__
    candidate = addon.name(bpy.types.PropertyGroup, stem)
    if len(candidate.encode("utf-8")) <= MAX_STRUCT_NAME_BYTES:
        return candidate
    digest = b32encode(uuid5(NAMESPACE_URL, f"{addon.manifest.id}/{stem}").bytes).decode("ascii").rstrip("=")
    return f"{addon.manifest.id.upper()}_{digest}"[:MAX_STRUCT_NAME_BYTES]


def scoped_form[G: bpy.types.PropertyGroup](
    addon: Addon, form: type[G], callbacks: Mapping[str, PropertyCallbacks[Never]], update: Update | None = None, /, *, scope: str = ""
) -> tuple[tuple[type[bpy.types.PropertyGroup], ...], type[G]]:
    """Derive a form and its nested groups for one registration, the groups first and the form last, leaving their classes as they were."""
    dependencies = {group: tuple(group_targets(group)) for group in reachable((form,), group_targets)}
    groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}

    def rebuilt[P: bpy.types.PropertyGroup](group: type[P], bindings: Mapping[str, PropertyCallbacks[Never]], /) -> type[P]:
        fresh = {name: hosted(definition, remap=groups, callbacks=bindings.get(name), update=update) for name, definition in property_definitions(group).items()}
        return annotated_subclass(group, scoped_group_name(addon, group, scope=scope), fresh)

    ordered = tuple(graphlib.TopologicalSorter(dependencies).static_order())
    for group in ordered[:-1]:
        groups[group] = rebuilt(group, {})
    derived = rebuilt(form, callbacks)
    return (*groups.values(), derived), derived


def reconciling[T: bpy.types.ID](kind: type[T], write: Callable[[IdReference[T], Addon], Outcome[Option[str]]], /) -> Callable[[Addon], AbstractContextManager[Update]]:
    """Return the update of settings on data-blocks of a kind that runs `write` once per changed block on the next pass of the main loop.

    The text it returns names the undo step.
    """

    @contextmanager
    def deferring(addon: Addon) -> Generator[Update]:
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

__all__ = ["PropertyCallbacks", "Update", "reconciling", "with_callbacks"]
