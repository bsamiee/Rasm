"""RNA path steps, cached regex path parsing, host text formatting, and context root resolution."""

from collections.abc import Callable, Iterable, Iterator
from functools import cache, lru_cache, partial
import re
from typing import Final, overload, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

TOKEN: Final = re.compile(r'(?:(?:\A|(?<=.)\.)(?P<attr>[^\W\d]\w*)|\[(?:(?P<index>[0-9]+)|"(?P<key>(?:\\.|[^"\\])*+)")\])')

# --- [TYPES] ----------------------------------------------------------------------------

type Struct = bpy.types.bpy_struct[object]
type PropertyRows[T] = bpy.types.bpy_prop_collection_idprop[T]
type Native = Struct | bpy.types.bpy_prop_collection[Struct]
type Step = str | int | tuple[str]
type RnaPath = tuple[Step, ...]
type NativeOwner = tuple[Native, RnaPath]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PATHS]


def rna(path: RnaPath) -> str:
    """Returns host path text."""

    def token(step: Step) -> str:
        match step:
            case str():
                return f".{step}"
            case int():
                return f"[{step:d}]"
            case (key,):
                return f'["{bpy.utils.escape_identifier(key)}"]'

    return "".join(map(token, path)).removeprefix(".")


@lru_cache(maxsize=2048)
def parsed_path(text: str) -> Outcome[RnaPath]:
    """Decodes a complete Blender RNA path into attribute, index, and key steps."""

    def step(found: re.Match[str]) -> Step:
        match found.group("attr", "index", "key"):
            case (str(attribute), _, _):
                return attribute
            case (_, str(index), _):
                return int(index)
            case _:
                return (bpy.utils.unescape_identifier(found.group("key")),)

    tokens = tuple(TOKEN.finditer(text))
    return (
        catch(tuple[Step, ...], exception=ValueError)(map(step, tokens)).map_error(partial(Fault.of, Reason.UNREADABLE, text))
        if sum(found.end() - found.start() for found in tokens) == len(text)
        else Error(Fault.of(Reason.UNREADABLE, text))
    )


def resolve_path(owner: Struct, path: RnaPath, /, *, coerce: bool = False) -> object:
    """Resolves RNA path steps to the native member or its converted Python value."""
    return owner.path_resolve(rna(path), coerce)


@overload
def struct_at(root: Native, path: RnaPath) -> Option[Native]: ...
@overload
def struct_at[K](root: Native, path: RnaPath, kind: type[K]) -> Option[K]: ...
def struct_at(root: Native, path: RnaPath, kind: type[object] = object) -> Option[object]:
    """Returns the struct or collection at relative path, narrowed to kind when given, Nothing for a value, a removed struct, or another kind.

    Collection root resolves through its holder and the collection member holding it.
    """

    def resolved(holder: Struct, prefix: RnaPath) -> Option[object]:
        try:
            value: object = resolve_path(holder, (*prefix, *path))
        except (ValueError, ReferenceError):
            return NOTHING
        return option.of_optional(try_downcast(kind, value)).filter(lambda held: isinstance(held, bpy.types.bpy_struct | bpy.types.bpy_prop_collection))

    if not path:
        return option.of_optional(try_downcast(kind, root))
    if not is_collection(root):
        return resolved(root, ())
    return next(
        (
            resolved(holder, (prop.identifier,))
            for holder in option.of_optional(root.data).to_list()
            for prop in rna_definition(holder).properties
            if isinstance(prop, bpy.types.CollectionProperty) and getattr(holder, prop.identifier) == root
        ),
        NOTHING,
    )


def id_path(struct: Native) -> Option[RnaPath]:
    """Returns path from ID to struct, empty for ID itself.

    Structs whose type builds no RNA path (`CurveMapping`, `Stereo3dFormat`) take their path through the ancestor they were reached from.
    """
    match struct:
        case bpy.types.ID():
            return Some(())
        case bpy.types.bpy_prop_collection():
            return NOTHING
        case _:

            def parent_path() -> Option[RnaPath]:
                return option.of_optional(next(reversed(struct.rna_ancestors()), None)).bind(partial(held_path, struct))

            return catch(struct.path_from_id, exception=ValueError)().to_option().bind(lambda text: parsed_path(text).to_option()).or_else_with(parent_path)


def held_path(struct: Struct, parent: Struct) -> Option[RnaPath]:
    """Returns path of the pointer member or collection element of parent holding struct, the first holding member read alone."""

    def paths(prop: bpy.types.PointerProperty | bpy.types.CollectionProperty) -> Iterator[RnaPath]:
        items = getattr(parent, prop.identifier)
        match prop:
            case bpy.types.PointerProperty():
                return ((prop.identifier,) for item in (items,) if item == struct)
            case bpy.types.CollectionProperty():
                return ((prop.identifier, index) for index, item in enumerate(items) if item == struct)

    steps = (
        path
        for prop in rna_definition(parent).properties
        if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty) and (kind := target_type(prop)) is not None and isinstance(struct, kind)
        for path in paths(prop)
    )
    match next(steps, None):
        case None:
            return NOTHING
        case path:
            return id_path(parent).map(lambda base: (*base, *path))


def id_data[K: bpy.types.ID](kind: type[K], struct: Struct, /) -> Option[K]:
    """Returns the ID holding a struct as kind, the struct itself for an ID of kind, Nothing for a struct an ID of another kind holds."""
    return Some(owner) if isinstance(owner := struct.id_data, kind) else NOTHING


def context_path(owner: Native, name: str = "", /) -> Option[str]:
    """Returns the context data path of an owner, or of its member under name, through `blend_data` or preferences, Nothing for other data or a partial host path."""
    return (
        NOTHING
        if is_collection(owner)
        else catch(owner.path_from_module, exception=ValueError)(name)
        .to_option()
        .filter(lambda path: " ... " not in path)
        .filter(lambda path: path.startswith(("bpy.data.", "bpy.context.")))
        .map(lambda path: path.removeprefix("bpy.context.") if path.startswith("bpy.context.") else f"blend_data.{path.removeprefix('bpy.data.')}")
    )


def referenced(owner: Native, struct: Native, path: RnaPath) -> NativeOwner:
    """Returns struct as its ID and path, a collection through owner's ID path, else struct itself under an empty path."""
    source, suffix = (owner, path) if is_collection(struct) else (struct, ())
    match source:
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
            return id_path(source).map(lambda at: (block, (*at, *suffix))).default_value((struct, ()))
        case _:
            return struct, ()


# --- [DEFINITIONS]


def defined(struct: object) -> Option[bpy.types.Struct]:
    """Returns the RNA definition a live struct, collection, or struct type holds, Nothing for a collection declaring no members (`CurveMapping.curves`)."""
    return option.of_optional(try_downcast(bpy.types.Struct, getattr(struct, "bl_rna", None)))


def rna_definition(struct: object) -> bpy.types.Struct:
    """Returns the RNA definition of a live struct, a collection holding its own definition, or a struct type, raising `TypeError` when absent."""
    match defined(struct):
        case Some(held):
            return held
        case _:
            raise TypeError(struct)


def definition_at(definition: bpy.types.Struct, steps: RnaPath) -> Option[bpy.types.Struct]:
    """Returns the definition a path reaches through pointers, collection elements, and a collection's own definition, Nothing past a value."""

    def reached(held: bpy.types.Struct, at: int, /) -> Option[bpy.types.Struct]:
        if at == len(steps):
            return Some(held)
        name, *following = steps[at : at + 2]
        if not isinstance(name, str):
            return NOTHING
        match catch(held.properties.__getitem__, exception=KeyError)(name).to_option(), following:
            case Some(bpy.types.CollectionProperty(fixed_type=target)), [int() | tuple()]:
                stride = 2
            case Some(bpy.types.CollectionProperty(srna=target) | bpy.types.PointerProperty(fixed_type=target)), _:
                stride = 1
            case _:
                return NOTHING
        return reached(target, at + stride) if target is not None else NOTHING

    return reached(definition, 0)


def target_type(prop: bpy.types.CollectionProperty | bpy.types.PointerProperty, /) -> type[Struct] | None:
    """Returns the Python class Blender uses for a declared pointer target or collection item."""
    fixed = prop.fixed_type
    return type(fixed) if fixed is not None else None


def subclass[T: Struct](base: type[T], identifier: str) -> Outcome[type[T]]:
    """Returns the `base` subclass `bpy.types` names by identifier, building a native class on first read."""
    match getattr(bpy.types, identifier, None):
        case type() as kind if issubclass(kind, base) and kind is not base:
            return Ok(kind)
        case _:
            return Error(Fault.of(Reason.ABSENT, f"bpy.types.{base.__name__}", member=identifier))


def is_collection(owner: Native | None, /) -> "TypeIs[bpy.types.bpy_prop_collection[Struct]]":
    """Distinguishes a live RNA collection from a struct without losing the item type."""
    return isinstance(owner, bpy.types.bpy_prop_collection)


# --- [CONTEXT]


def root_in[K: Native](root: type[K], context: bpy.types.Context) -> Option[K]:
    """Returns the root of type the context holds: the context, add-on preferences by `bl_idname`, else the first `Context` pointer typed to hold it."""
    candidates: Iterable[object] = (
        (context,)
        if root is bpy.types.Context
        else root_in(bpy.types.Preferences, context).bind(lambda preferences: addon_preferences(preferences, root.bl_idname)).to_list()
        if issubclass(root, bpy.types.AddonPreferences)
        else (getattr(context, member) for member in context_members(root))
    )
    return next((Some(value) for value in candidates if isinstance(value, root)), NOTHING)


def rooted[K: Native](root: type[K], context: bpy.types.Context) -> Outcome[K]:
    """Returns context-held root, absent fault naming first matching member."""
    return root_in(root, context).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member=next(iter(context_members(root)), root.__name__)))


@cache
def context_members[K: Native](root: type[K]) -> tuple[str, ...]:
    """Returns context pointers able to hold root type, read from the context's static definition once per type."""
    return tuple(prop.identifier for prop in bpy.types.Context.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and (kind := target_type(prop)) is not None and issubclass(root, kind))


def addon_preferences(preferences: bpy.types.Preferences, package: str) -> Option[bpy.types.AddonPreferences]:
    """Returns the preferences of the enabled add-on or extension package, Nothing when disabled or holding none."""
    return option.of_optional(preferences.addons.get(package)).bind(lambda addon: option.of_optional(addon.preferences))


def preferred[T](preferences: bpy.types.Preferences, package: str, write: Callable[[bpy.types.AddonPreferences], Outcome[T]]) -> Outcome[T]:
    """Writes the package's add-on preferences and marks them dirty on success, absent fault for a package holding none."""
    answer = addon_preferences(preferences, package).to_result_with(lambda: Fault.of(Reason.ABSENT, preferences, member=package)).bind(write)
    preferences.is_dirty = preferences.is_dirty or answer.is_ok()
    return answer


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Native",
    "NativeOwner",
    "PropertyRows",
    "RnaPath",
    "Step",
    "Struct",
    "addon_preferences",
    "context_path",
    "defined",
    "definition_at",
    "id_data",
    "id_path",
    "is_collection",
    "parsed_path",
    "preferred",
    "referenced",
    "resolve_path",
    "rna",
    "rna_definition",
    "root_in",
    "rooted",
    "struct_at",
    "subclass",
    "target_type",
]
