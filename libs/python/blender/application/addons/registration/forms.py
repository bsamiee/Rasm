"""Extension-scoped RNA forms and their native property callbacks."""

from base64 import b32encode
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
import graphlib
from types import FunctionType, MappingProxyType
from typing import Final, Literal, Never, ReadOnly, TypedDict, TypeGuard
from uuid import NAMESPACE_URL, uuid5

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import embedding_id, IdReference
from rasm.datablocks.rna.definitions import annotated, annotated_subclass, group_target, group_targets, replaced_keywords
from rasm.datablocks.rna.enums import EnumRow
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.records.faults import Fault, Outcome
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

CALLBACK_ARITIES: Final[Mapping[str, Literal[1, 2, 3, 4]]] = MappingProxyType({"get": 1, "set": 2, "update": 2, "poll": 2, "get_transform": 3, "search": 3, "set_transform": 4, "items": 2})
MAX_STRUCT_NAME_BYTES: Final = 63

# --- [TYPES] ----------------------------------------------------------------------------

type Changed = Callable[[BpyStruct, bpy.types.Context], None]


class Callbacks[T: BpyStruct = BpyStruct](TypedDict, total=False):
    """Host callbacks of one property definition over owners of `T`, as `bpy.props` takes them, `items` also taking its static item rows."""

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
    callbacks: Callbacks[Never] | None = None,
    change: Option[Changed] = NOTHING,
) -> bpy.props._PropertyDeferred:
    """Bind callbacks and resolve the registered targets of pointer and collection properties."""
    supplied = callbacks or {}
    keywords = definition.keywords.copy()
    keywords.update(supplied)
    target = group_target(definition)
    pointed = remap.get(target, target) if target is not None else None

    def changed(notify: Changed, /) -> dict[str, object]:
        prior = keywords.get("update")

        def update(owner: BpyStruct, context: bpy.types.Context) -> None:
            if callable(prior):
                prior(owner, context)
            notify(owner, context)

        return {"update": update}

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
    updates = change.filter(lambda _: definition.function is not bpy.props.CollectionProperty and target is None).map(changed).default_value({})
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
        declared.get(name) is not definition or any(_callback_needs_hosting(callback, keyword) for keyword, callback in definition.keywords.items()) for name, definition in annotated(form).items()
    )


def hosted_annotations(form: type, /, *, remap: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = MappingProxyType({})) -> dict[str, bpy.props._PropertyDeferred]:
    """Returns fresh hosted property definitions for `form`, remapping pointer/collection targets without mutating `form.__annotations__`."""
    return {name: hosted(definition, remap=remap) for name, definition in annotated(form).items()}


def rebound[T: BpyStruct](form: type[T], /, **callbacks: Callbacks | Callbacks[T]) -> type[T]:
    """Returns a same-named subclass of form declaring each named property with its callbacks, never mutating `form`."""
    held = annotated(form)
    return annotated_subclass(form, form.__name__, {name: replaced_keywords(held[name], bound) for name, bound in callbacks.items()})


def scoped_group_name(identity: Identity, cls: type[bpy.types.PropertyGroup], /, *, scope: str = "") -> str:
    """Returns a collision-free Blender RNA class name for a property group under `identity`, staying within 63 bytes."""
    stem = f"{scope}_{cls.__name__}" if scope else cls.__name__
    candidate = identity.name(bpy.types.PropertyGroup, stem)
    if len(candidate.encode("utf-8")) <= MAX_STRUCT_NAME_BYTES:
        return candidate
    digest = b32encode(uuid5(NAMESPACE_URL, f"{identity.manifest.id}/{stem}").bytes).decode("ascii").rstrip("=")
    return f"{identity.manifest.id.upper()}_{digest}"[:MAX_STRUCT_NAME_BYTES]


def declaring[G: bpy.types.PropertyGroup](
    identity: Identity, form: type[G], callbacks: Mapping[str, Callbacks[Never]], change: Option[Changed], /, *, scope: str = ""
) -> tuple[tuple[type[bpy.types.PropertyGroup], ...], type[G]]:
    """Create the form and nested property groups for one registration without mutating their source classes."""
    dependencies = {group: tuple(group_targets(group)) for group in reachable((form,), group_targets)}
    groups: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = {}

    def rebuilt[P: bpy.types.PropertyGroup](group: type[P], bindings: Mapping[str, Callbacks[Never]], /) -> type[P]:
        fresh = {name: hosted(definition, remap=groups, callbacks=bindings.get(name), change=change) for name, definition in annotated(group).items()}
        return annotated_subclass(group, scoped_group_name(identity, group, scope=scope), fresh)

    ordered = tuple(graphlib.TopologicalSorter(dependencies).static_order())
    for group in ordered[:-1]:
        groups[group] = rebuilt(group, {})
    derived = rebuilt(form, callbacks)
    return (*groups.values(), derived), derived


@contextmanager
def pointed(owner: type[BpyStruct], name: str, definition: bpy.props._PropertyDeferred) -> Generator[Outcome[None]]:
    """Registers property under a free name for scope duration, the host refusing a name past its byte limit."""
    request = f"{owner.__name__}.{name}"
    rna = rna_definition(owner)
    with ExitStack() as stack:
        yield (
            Ok(None)
            .filter_with(lambda _: not (name in rna.properties or name in rna.functions or hasattr(owner, name)), lambda _: Fault.of(BlenderReason.TAKEN, request, member=owner))
            .bind(lambda _: catch(setattr, exception=ValueError)(owner, name, hosted(definition)).map_error(partial(Fault.of, BlenderReason.REFUSED, request)))
            .map(lambda _: stack.callback(delattr, owner, name))
            .map(lambda _: None)
        )


@contextmanager
def reconciling[T: bpy.types.ID](kind: type[T], write: Callable[[IdReference[T], Identity], Outcome[Option[str]]], identity: Identity) -> Generator[Changed]:
    """Yields the update callback deferring one reconcile per changed holder of kind on `identity.scheduler`."""
    with identity.scheduler.deferred(write) as deferred:

        def changed(owner: BpyStruct, _context: bpy.types.Context) -> None:
            match option.of_optional(owner.id_data).bind(embedding_id):
                case Some(found) if isinstance(found, kind):
                    deferred(IdReference.of(found), identity)
                case _:
                    pass

        yield changed


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Callbacks", "Changed", "declaring", "needs_hosting", "pointed", "rebound", "reconciling"]
