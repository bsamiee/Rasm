"""Blender property declarations, callback adaptation, and scoped form derivation."""

from base64 import b32encode
from collections.abc import Callable, Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache, partial, reduce
import graphlib
from inspect import get_annotations
from types import FunctionType, MappingProxyType, prepare_class
from typing import Final, get_args, Literal, Never, ReadOnly, TypedDict, TypeGuard
from uuid import NAMESPACE_URL, uuid5

import bpy
from expression import Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome
from rasm.records.trees import reached

from ...errors import HostReason
from ..ids.references import Handle, holder
from ..lifecycle.identity import Identity
from .enums import EnumRow
from .paths import rna_definition, Struct

# --- [TYPES] ----------------------------------------------------------------------------

type Changed = Callable[[Struct, bpy.types.Context], None]


class Callbacks[T: Struct = Struct](TypedDict, total=False):
    """Host callbacks of one property definition over owners of `T`, as `bpy.props` takes them, `items` also taking its static item rows."""

    items: ReadOnly[tuple[EnumRow, ...] | Callable[[T, bpy.types.Context | None], Iterable[EnumRow]]]
    get: ReadOnly[Callable[[T], object]]
    set: ReadOnly[Callable[[T, Never], None]]
    get_transform: ReadOnly[Callable[[T, Never, bool], object]]
    set_transform: ReadOnly[Callable[[T, Never, Never, bool], object]]
    poll: ReadOnly[Callable[[T, Never], bool]]
    update: ReadOnly[Callable[[T, bpy.types.Context], None]]
    search: ReadOnly[Callable[[T, bpy.types.Context, str], Iterable[str | tuple[str, str]]]]


# --- [CONSTANTS] ------------------------------------------------------------------------

CALLBACK_ARITIES: Final[Mapping[str, Literal[1, 2, 3, 4]]] = MappingProxyType({"get": 1, "set": 2, "update": 2, "poll": 2, "get_transform": 3, "search": 3, "set_transform": 4, "items": 2})
MAX_STRUCT_NAME_BYTES: Final = 63

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [UNITS]


def length_scale(units: bpy.types.UnitSettings, /) -> float:
    """Returns meters per Blender unit, using the host's unscaled default for a unitless scene."""
    return 1.0 if units.system == bpy.utils.units.systems.NONE else units.scale_length


# --- [DECLARATIONS]


def annotated(form: type) -> dict[str, bpy.props._PropertyDeferred]:
    """Reads deferred property definitions from annotations without resolving nested typing references."""
    hints: dict[str, object] = {name: hint for base in reversed(form.__mro__) for name, hint in get_annotations(base, eval_str=True).items()}
    return {name: definition for name, hint in hints.items() for definition in (hint, *get_args(hint)) if isinstance(definition, bpy.props._PropertyDeferred)}


def replaced_keywords(definition: bpy.props._PropertyDeferred, keywords: Mapping[str, object], /) -> bpy.props._PropertyDeferred:
    """Returns a fresh definition with keywords replacing their declared values.

    Args:
        definition: Property definition the keywords extend.
        keywords: Values per `bpy.props` keyword, callbacks among them.

    Returns:
        Definition retaining every other keyword.

    Raises:
        TypeError: The definition's function returned no definition.
    """
    match definition.function(**{**definition.keywords, **keywords}):
        case bpy.props._PropertyDeferred() as fresh:
            return fresh
        case other:
            raise TypeError(other)


def kept_items(callback: Callable[[Struct, bpy.types.Context | None], Iterable[EnumRow]], /) -> Callable[[Struct, bpy.types.Context | None], tuple[tuple[object, ...] | None, ...]]:
    strings: dict[str, str] = {}

    def items(owner: Struct, context: bpy.types.Context | None, /) -> tuple[tuple[object, ...] | None, ...]:
        return tuple(None if row is None else tuple(strings.setdefault(value, value) if isinstance(value, str) else value for value in row) for row in callback(owner, context))

    return items


def hosted(definition: bpy.props._PropertyDeferred, /) -> bpy.props._PropertyDeferred:
    """Adapts callbacks to Blender's positional arity and retains dynamic enum strings for the registration lifetime."""

    def adapted(name: str, callback: Callable[[*tuple[object, ...]], object], /) -> object:
        match name, CALLBACK_ARITIES[name]:
            case "items", _:
                return kept_items(definition.keywords[name])
            case _, 1:
                return lambda a, /: callback(a)
            case _, 2:
                return lambda a, b, /: callback(a, b)
            case _, 3:
                return lambda a, b, c, /: callback(a, b, c)
            case _, 4:
                return lambda a, b, c, d, /: callback(a, b, c, d)

    wrapped = {name: adapted(name, callback) for name, callback in definition.keywords.items() if _callback_needs_hosting(callback, name)}
    return replaced_keywords(definition, wrapped) if wrapped else definition


def _callback_needs_hosting(callback: object, name: str, /) -> TypeGuard[Callable[[*tuple[object, ...]], object]]:
    """Whether Blender needs function adaptation or retained enum strings for this callback."""
    match CALLBACK_ARITIES.get(name), callback:
        case None, _:
            return False
        case arity, FunctionType() as function:
            return name == "items" or function.__code__.co_argcount != arity
        case _:
            return callable(callback)


def hosted_annotations(form: type, /, *, remap: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = MappingProxyType({})) -> dict[str, bpy.props._PropertyDeferred]:
    """Returns fresh hosted property definitions for `form`, remapping pointer/collection targets without mutating `form.__annotations__`."""
    return {name: hosted(remapped(remap, definition)) for name, definition in annotated(form).items()}


def needs_hosting(form: type, /) -> bool:
    """Whether a class already exposes the property definitions and callbacks Blender can register directly."""
    declared = vars(form).get("__annotations__", {})
    return any(
        declared.get(name) is not definition or any(_callback_needs_hosting(callback, keyword) for keyword, callback in definition.keywords.items()) for name, definition in annotated(form).items()
    )


def subclass[T](form: type[T], name: str, annotations: Mapping[str, object], /) -> type[T]:
    """Builds a native subclass in the form's module with its own RNA annotations.

    Returns:
        The subclass built by the same metaclass as the declared form.

    Raises:
        TypeError: The native metaclass did not create a subclass of the form.
    """
    bases = (form,)
    factory, namespace, keywords = prepare_class(name, bases)
    namespace.update(__module__=form.__module__, __annotations__=dict(annotations))
    derived: object = factory(name, bases, namespace, **keywords)
    match derived:
        case type() if issubclass(derived, form):
            return derived
        case _:
            raise TypeError(derived)


def rebound[T: Struct](form: type[T], /, **callbacks: Callbacks | Callbacks[T]) -> type[T]:
    """Returns a same-named subclass of form declaring each named property with its callbacks, never mutating `form`."""
    held = annotated(form)
    return subclass(form, form.__name__, {name: replaced_keywords(held[name], bound) for name, bound in callbacks.items()})


def group_target(definition: bpy.props._PropertyDeferred, /) -> type[bpy.types.PropertyGroup] | None:
    """Returns the property group held by a pointer or collection property."""
    match definition.function, definition.keywords.get("type"):
        case constructor, type() as target if constructor in {bpy.props.PointerProperty, bpy.props.CollectionProperty} and issubclass(target, bpy.types.PropertyGroup):
            return target
        case _:
            return None


def remapped(groups: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], definition: bpy.props._PropertyDeferred, /) -> bpy.props._PropertyDeferred:
    match group_target(definition):
        case type() as target if (replacement := groups.get(target, target)) is not target:
            return replaced_keywords(definition, {"type": replacement})
        case _:
            return definition


def updated_definition(definition: bpy.props._PropertyDeferred, change: Changed) -> bpy.props._PropertyDeferred:
    """Returns a fresh definition of a value property running the change callback after its declared update."""
    valued = definition.function is not bpy.props.CollectionProperty and group_target(definition) is None
    prior = definition.keywords.get("update")

    def changed(owner: Struct, context: bpy.types.Context) -> None:
        seq.iter(lambda update: update(owner, context))(option.of_optional(prior).to_list())
        change(owner, context)

    return replaced_keywords(definition, Callbacks(update=changed)) if valued else definition


def scoped_group_name(identity: Identity, cls: type[bpy.types.PropertyGroup], /, *, scope: str = "") -> str:
    """Returns a collision-free Blender RNA class name for a property group under `identity`, staying within 63 bytes."""
    stem = f"{scope}_{cls.__name__}" if scope else cls.__name__
    candidate = identity.name(bpy.types.PropertyGroup, stem)
    match len(candidate.encode("utf-8")) <= MAX_STRUCT_NAME_BYTES:
        case True:
            return candidate
        case False:
            digest = b32encode(uuid5(NAMESPACE_URL, f"{identity.manifest.id}/{stem}").bytes).decode("ascii").rstrip("=")
            return f"{identity.manifest.id.upper()}_{digest}"[:MAX_STRUCT_NAME_BYTES]


def declaring[G: bpy.types.PropertyGroup](
    identity: Identity, form: type[G], callbacks: Mapping[str, Callbacks[Never]], change: Option[Changed], /, *, scope: str = ""
) -> tuple[tuple[type[bpy.types.PropertyGroup], ...], type[G]]:
    """Derives clean scoped `PropertyGroup` subclasses for `form` and its nested groups without mutating any class in place.

    Args:
        identity: Extension owning the derived RNA struct names.
        form: Root property group class.
        callbacks: Callbacks per property name on `form`.
        change: Optional change callback chained after every value property's update.
        scope: Optional scope key differentiating subclasses of shared forms and nested groups.

    Returns:
        Ordered tuple of all derived group subclasses (dependencies first) paired with the derived subclass of `form`.

    Raises:
        TypeError: The host's metaclass produced a class outside its property group hierarchy.
    """
    definitions = cache(annotated)

    def targets(group: type[bpy.types.PropertyGroup], /) -> Iterator[type[bpy.types.PropertyGroup]]:
        return (target for definition in definitions(group).values() if (target := group_target(definition)) is not None)

    ordered = graphlib.TopologicalSorter({group: tuple(targets(group)) for group in reached((form,), targets)}).static_order()

    def derived_definition(
        group: type[bpy.types.PropertyGroup], built: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], name: str, definition: bpy.props._PropertyDeferred
    ) -> bpy.props._PropertyDeferred:
        bound = replaced_keywords(definition, callbacks[name]) if group is form and name in callbacks else definition
        pointed = remapped(built, bound)
        return hosted(change.map(partial(updated_definition, pointed)).default_value(pointed))

    def step(built: dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], group: type[bpy.types.PropertyGroup]) -> dict[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]]:
        fresh = {name: derived_definition(group, built, name, definition) for name, definition in definitions(group).items()}
        return built | {group: subclass(group, scoped_group_name(identity, group, scope=scope), fresh)}

    rebuilt = reduce(step, ordered, {})
    match rebuilt[form]:
        case type() as derived_form if issubclass(derived_form, form):
            return tuple(rebuilt.values()), derived_form
        case other:
            raise TypeError(other)


@contextmanager
def pointed(owner: type[Struct], name: str, definition: bpy.props._PropertyDeferred) -> Generator[Outcome[None]]:
    """Registers property under a free name for scope duration, the host refusing a name past its byte limit."""
    request = f"{owner.__name__}.{name}"
    rna = rna_definition(owner)
    with ExitStack() as stack:
        yield (
            Ok(None)
            .filter_with(lambda _: not (name in rna.properties or name in rna.functions or hasattr(owner, name)), lambda _: Fault.of(HostReason.TAKEN, request, member=owner))
            .bind(lambda _: catch(setattr, exception=ValueError)(owner, name, hosted(definition)).map_error(partial(Fault.of, HostReason.REFUSED, request)))
            .map(lambda _: stack.callback(delattr, owner, name))
            .map(lambda _: None)
        )


@contextmanager
def reconciling[T: bpy.types.ID](kind: type[T], write: Callable[[Handle[T], Identity], Outcome[Option[str]]], identity: Identity) -> Generator[Changed]:
    """Yields the update callback deferring one reconcile per changed holder of kind on `identity.scheduler`."""
    with identity.scheduler.deferred(write) as deferred:

        def changed(owner: Struct, _context: bpy.types.Context) -> None:
            match option.of_optional(owner.id_data).bind(holder):
                case Some(found) if isinstance(found, kind):
                    deferred(Handle.of(found), identity)
                case _:
                    pass

        yield changed


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Callbacks",
    "Changed",
    "annotated",
    "declaring",
    "group_target",
    "hosted_annotations",
    "length_scale",
    "needs_hosting",
    "pointed",
    "rebound",
    "reconciling",
    "replaced_keywords",
    "scoped_group_name",
    "subclass",
]
