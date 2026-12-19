"""`bpy.props` definitions, static positional-only callback adapters, enum choices, and immutable form derivation."""

from base64 import b32encode
from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
import enum
from functools import partial, reduce
import graphlib
import inspect
from types import MappingProxyType, prepare_class
from typing import Final, get_args, get_type_hints, Literal, Never, overload, Protocol, ReadOnly, runtime_checkable, TypeAliasType, TypedDict
from uuid import NAMESPACE_URL, uuid5
import zlib

import bpy
from expression import Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import numpy

from rasm.records import Fault, label, Outcome, reached

from ...errors import HostReason
from ..ids.ids import Handle, holder
from ..lifecycle.identity import Identity
from .descriptors import Descriptor
from .paths import rna_definition, Struct

# --- [TYPES] ----------------------------------------------------------------------------

type EnumItem = tuple[str, str, str, str, int]
type IconedItem = tuple[str, str, str, int, int]
type EnumRow = tuple[str, str, str] | tuple[str, str, str, int] | EnumItem | IconedItem | None
type Changed = Callable[[Struct, bpy.types.Context], None]
type Arity = Literal[1, 2, 3, 4]


@runtime_checkable
class BytesProperty(Protocol):
    """Blender 5.4 `bpy_prop` exposing raw `BYTE_STRING` bytes via `as_bytes()`."""

    def as_bytes(self) -> bytes:
        """Returns raw bytes without UTF-8 decoding."""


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
CALLBACK_ARITIES: Final[Mapping[str, Arity]] = MappingProxyType({"get": 1, "set": 2, "update": 2, "poll": 2, "get_transform": 3, "search": 3, "set_transform": 4})
MAX_STRUCT_NAME_BYTES: Final = 63

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [UNITS]


def length_scale(units: bpy.types.UnitSettings, /) -> float:
    """Returns meters per Blender unit, using the host's unscaled default for a unitless scene."""
    return 1.0 if units.system == bpy.utils.units.systems.NONE else units.scale_length


# --- [DEFINITIONS]


@overload
def choices(rows: Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem]) -> tuple[EnumItem, ...]: ...
@overload
def choices(rows: Iterable[IconedItem]) -> tuple[IconedItem, ...]: ...
@overload
def choices(rows: Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem]) -> tuple[EnumItem | IconedItem, ...]: ...
def choices(rows: Iterable[bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem]) -> tuple[EnumItem | IconedItem, ...]:
    """Returns `EnumProperty` items, each value fixed per identifier within exact float32 integers.

    Args:
        rows: Host enum items, generated `(identifier, name, description)` rows, or full native items.

    Returns:
        Five-part items in row order.
    """
    mask = (1 << (numpy.finfo(numpy.float32).nmant + 1)) - 1

    def hashed(identifier: str) -> int:
        return zlib.crc32(identifier.encode()) & mask

    def item(row: bpy.types.EnumPropertyItem | tuple[str, str, str | None] | EnumItem | IconedItem) -> tuple[EnumItem | IconedItem, bool]:
        match row:
            case bpy.types.EnumPropertyItem() as host:
                fixed = any(host.identifier in prop.enum_items_static for prop in host.rna_ancestors() if isinstance(prop, bpy.types.EnumProperty))
                return (host.identifier, host.name, host.description, host.icon, host.value if fixed else hashed(host.identifier)), not fixed
            case (identifier, name, None):
                return (identifier, name, "", "NONE", hashed(identifier)), True
            case (identifier, name, str(description)):
                return (identifier, name, description, "NONE", hashed(identifier)), True
            case _:
                return row, False

    seen: dict[int | str, tuple[int | str, bool]] = {}
    aliases: dict[int | str, int | str] = {}

    def reserve(key: int | str, target: int | str, /, *, generated: bool) -> None:
        prior, prior_generated = seen.get(key, (target, False))
        prefix = () if isinstance(key, int) else (key,)
        match target != prior, generated or prior_generated:
            case True, True:
                raise ValueError((*prefix, prior, target))
            case _ if generated and key in aliases:
                raise ValueError((*prefix, target, aliases[key]))
            case True, False:
                aliases[key] = target
            case _:
                pass
        seen[key] = (prior, prior_generated or generated)

    def reserved(entry: tuple[EnumItem | IconedItem, bool], /) -> EnumItem | IconedItem:
        current, generated = entry
        identifier, value = current[0], current[4]
        reserve(value, identifier, generated=generated)
        reserve(identifier, value, generated=generated)
        return current

    return tuple(map(reserved, map(item, rows)))


def offered[R: EnumItem | IconedItem](rows: tuple[R, ...], /) -> tuple[R | EnumItem, *tuple[R | EnumItem, ...]]:
    """Returns a dynamic enum's rows, falling back to the host's `NONE` item at value 0 when empty."""
    match rows:
        case (first, *rest):
            return (first, *rest)
        case _:
            return (("NONE", "None", "", "NONE", 0),)


def flagged[F: enum.Flag](kind: type[F], names: Iterable[str]) -> F:
    """Returns the flag an `ENUM_FLAG` property's identifier set holds, iterating members in declaration order."""
    return reduce(kind.__or__, (kind[name] for name in names), kind(0))


def titled(kind: type, /) -> str:
    """Returns a class name split into title-cased words with acronym runs kept whole (`CDL`, `HDRTone` as `HDR Tone`)."""
    return label(kind.__name__)


def case_choices(union: TypeAliasType) -> tuple[EnumItem, ...]:
    """Returns `choices` over a tagged union alias's cases: tag text as identifier, class name in `titled` words as name, docstring as description."""
    return choices((str(case.__struct_config__.tag), titled(case), inspect.getdoc(case) or "") for case in get_args(union.__value__))


def enum_choices(kind: type[enum.Enum], /) -> tuple[EnumItem, ...]:
    """Returns `EnumProperty` items of an `Enum` type, preserving acronym-friendly labels and `Flag` bit values."""
    rows = tuple((member.name, label(member.name.lower()), "") for member in kind)
    return tuple((*row, "NONE", member.value) for row, member in zip(rows, kind)) if issubclass(kind, enum.Flag) else choices(rows)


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


# --- [DECLARATIONS]


def annotated(form: type) -> dict[str, bpy.props._PropertyDeferred]:
    """Property definitions a form class and its bases declare, bases first, read from `Annotated` hints or bare definitions."""
    return {name: definition for name, hint in get_type_hints(form, include_extras=True).items() for definition in (hint, *get_args(hint)) if isinstance(definition, bpy.props._PropertyDeferred)}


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


def byte_default(prop: bpy.types.StringProperty, /) -> bytes:
    """Reads a `BYTE_STRING` default without UTF-8 loss via Blender 5.4 `as_bytes()`."""
    match prop.path_resolve("default", False):  # ruff: ignore[boolean-positional-value-in-call]
        case BytesProperty() as raw:
            return raw.as_bytes()
        case bytes() as raw_bytes:
            return raw_bytes
        case _:
            return prop.default.encode("utf-8")


def arity_1(fn: Callable[..., object], /) -> Callable[[object], object]:
    def wrapped(a0: object, /) -> object:
        return fn(a0)

    return wrapped


def arity_2(fn: Callable[..., object], /) -> Callable[[object, object], object]:
    def wrapped(a0: object, a1: object, /) -> object:
        return fn(a0, a1)

    return wrapped


def arity_3(fn: Callable[..., object], /) -> Callable[[object, object, object], object]:
    def wrapped(a0: object, a1: object, a2: object, /) -> object:
        return fn(a0, a1, a2)

    return wrapped


def arity_4(fn: Callable[..., object], /) -> Callable[[object, object, object, object], object]:
    def wrapped(a0: object, a1: object, a2: object, a3: object, /) -> object:
        return fn(a0, a1, a2, a3)

    return wrapped


def hosted(definition: bpy.props._PropertyDeferred, /) -> bpy.props._PropertyDeferred:
    """Wraps property callbacks in static positional-only closures and interns dynamic enum strings for the property's registration lifetime."""
    strings: dict[str, str] = {}

    def items(owner: Struct, context: bpy.types.Context | None) -> tuple[tuple[object, ...] | None, ...]:
        return tuple(None if row is None else tuple(strings.setdefault(value, value) if isinstance(value, str) else value for value in row) for row in definition.keywords["items"](owner, context))

    def adapted(name: str, callback: Callable[..., object], /) -> object:
        if name == "items":
            return items
        match CALLBACK_ARITIES[name]:
            case 1:
                return arity_1(callback)
            case 2:
                return arity_2(callback)
            case 3:
                return arity_3(callback)
            case 4:
                return arity_4(callback)

    wrapped = {name: adapted(name, callback) for name, callback in definition.keywords.items() if (name == "items" or name in CALLBACK_ARITIES) and callable(callback)}
    return replaced_keywords(definition, wrapped) if wrapped else definition


def hosted_annotations(form: type, /, *, remap: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]] = MappingProxyType({})) -> dict[str, bpy.props._PropertyDeferred]:
    """Returns fresh hosted property definitions for `form`, remapping pointer/collection targets without mutating `form.__annotations__`."""

    def rewritten(definition: bpy.props._PropertyDeferred, /) -> bpy.props._PropertyDeferred:
        if definition.function in {bpy.props.PointerProperty, bpy.props.CollectionProperty}:
            target = definition.keywords.get("type")
            if isinstance(target, type) and issubclass(target, bpy.types.PropertyGroup) and target in remap:
                definition = replaced_keywords(definition, {"type": remap[target]})
        return hosted(definition)

    return {name: rewritten(definition) for name, definition in annotated(form).items()}


def needs_hosting(form: type, /) -> bool:
    """Whether any property on `form` declares a callable host callback needing static positional-only adaptation."""
    return any((name == "items" or name in CALLBACK_ARITIES) and callable(callback) for definition in annotated(form).values() for name, callback in definition.keywords.items())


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
    derived = factory(name, bases, namespace, **keywords)
    if isinstance(derived, type) and issubclass(derived, form):
        return derived
    raise TypeError(derived)


def rebound[T: Struct](form: type[T], /, **callbacks: Callbacks | Callbacks[T]) -> type[T]:
    """Returns a same-named subclass of form declaring each named property with its callbacks, never mutating `form`."""
    held = annotated(form)
    return subclass(form, form.__name__, {name: replaced_keywords(held[name], bound) for name, bound in callbacks.items()})


def nested(form: type[bpy.types.PropertyGroup]) -> tuple[type[bpy.types.PropertyGroup], ...]:
    """Property group classes a form's pointer and collection properties reach, each once."""

    def targets(group: type) -> tuple[type, ...]:
        return tuple(
            target
            for definition in annotated(group).values()
            if definition.function in {bpy.props.PointerProperty, bpy.props.CollectionProperty}
            for target in (definition.keywords["type"],)
            if isinstance(target, type)
        )

    return tuple(group for group in reached(targets(form), targets) if issubclass(group, bpy.types.PropertyGroup) and group is not form)


def updated_definition(definition: bpy.props._PropertyDeferred, change: Changed) -> bpy.props._PropertyDeferred:
    """Returns a fresh definition of a value property running the change callback after its declared update."""
    valued = definition.function is not bpy.props.CollectionProperty and not issubclass(definition.keywords.get("type", bpy.types.ID), bpy.types.PropertyGroup)
    prior = definition.keywords.get("update")

    def changed(owner: Struct, context: bpy.types.Context) -> None:
        seq.iter(lambda update: update(owner, context))(option.of_optional(prior).to_list())
        change(owner, context)

    return replaced_keywords(definition, Callbacks(update=changed)) if valued else definition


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
    all_groups: tuple[type[bpy.types.PropertyGroup], ...] = (*nested(form), form)
    group_set = frozenset(all_groups)
    deps: dict[type[bpy.types.PropertyGroup], set[type[bpy.types.PropertyGroup]]] = {
        group: {
            target
            for definition in annotated(group).values()
            if definition.function in {bpy.props.PointerProperty, bpy.props.CollectionProperty}
            for target in (definition.keywords.get("type"),)
            if isinstance(target, type) and issubclass(target, bpy.types.PropertyGroup) and target in group_set
        }
        for group in all_groups
    }
    ordered = tuple(graphlib.TopologicalSorter(deps).static_order())

    def derived_definition(
        group: type[bpy.types.PropertyGroup], built: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], name: str, definition: bpy.props._PropertyDeferred
    ) -> bpy.props._PropertyDeferred:
        bound = replaced_keywords(definition, callbacks[name]) if group is form and name in callbacks else definition
        target = bound.keywords.get("type") if bound.function in {bpy.props.PointerProperty, bpy.props.CollectionProperty} else None
        remapped = replaced_keywords(bound, {"type": built[target]}) if isinstance(target, type) and target in built else bound
        return hosted(change.map(partial(updated_definition, remapped)).default_value(remapped))

    def step(
        built: Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]], group: type[bpy.types.PropertyGroup]
    ) -> Mapping[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]]:
        fresh = {name: derived_definition(group, built, name, definition) for name, definition in annotated(group).items()}
        return {**built, group: subclass(group, scoped_group_name(identity, group, scope=scope), fresh)}

    rebuilt = reduce(step, ordered, MappingProxyType[type[bpy.types.PropertyGroup], type[bpy.types.PropertyGroup]]({}))
    derived_form = rebuilt[form]
    if not issubclass(derived_form, form):
        raise TypeError(derived_form)
    return tuple(rebuilt[group] for group in ordered), derived_form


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
    "EnumItem",
    "EnumRow",
    "IconedItem",
    "annotated",
    "case_choices",
    "choices",
    "declaring",
    "enum_choices",
    "flagged",
    "hosted_annotations",
    "length_scale",
    "needs_hosting",
    "nested",
    "offered",
    "pointed",
    "rebound",
    "reconciling",
    "redeclared",
    "replaced_keywords",
    "scoped_group_name",
    "subclass",
    "titled",
]
