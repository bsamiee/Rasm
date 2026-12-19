"""RNA path steps, cached regex path parsing, host text formatting, and context root resolution."""

import ast
from collections.abc import Callable, Iterable, Iterator
from functools import cache, lru_cache
from itertools import starmap
import re
from typing import Final, overload, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block
from expression.extra.result import catch

from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Struct = bpy.types.bpy_struct[object]
type PropertyRows[T] = bpy.types.bpy_prop_collection_idprop[T]
type Native = Struct | bpy.types.bpy_prop_collection[Struct]
type Step = str | int | tuple[str]
type RnaPath = tuple[Step, ...]
type NativeOwner = tuple[Native, RnaPath]

# --- [CONSTANTS] ------------------------------------------------------------------------

FIRST_TOKEN: Final = re.compile(r"""(?P<attr>[^\W\d]\w*)|\[(?P<index>[0-9]+)\]|\[(?P<quote>['"])(?P<key>(?:\\.|(?!(?P=quote))[^\\])*)(?P=quote)\]""")
NEXT_TOKEN: Final = re.compile(r"""\.(?P<attr>[^\W\d]\w*)|\[(?P<index>[0-9]+)\]|\[(?P<quote>['"])(?P<key>(?:\\.|(?!(?P=quote))[^\\])*)(?P=quote)\]""")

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
    """Reads host path text (`rna_path`, `path_from_id`) as a path via a cached compiled regex parser.

    Args:
        text: Host path text.

    Returns:
        Parsed RNA path steps, or an `UNREADABLE` fault for text outside the host's path grammar.
    """
    length = len(text)

    def decoded_key(quote: str, raw_key: str) -> Outcome[Step]:
        if "\\" not in raw_key:
            return Ok((raw_key,))
        try:
            unescaped: object = ast.literal_eval(f"{quote}{raw_key}{quote}")
        except (SyntaxError, ValueError):
            return Error(Fault.of(Reason.UNREADABLE, text))
        return Ok((unescaped,)) if isinstance(unescaped, str) else Error(Fault.of(Reason.UNREADABLE, text))

    def token_step(matched: re.Match[str]) -> Outcome[Step]:
        match matched.group("attr"), matched.group("index"):
            case str(attr), _:
                return Ok(attr)
            case None, str(index):
                return Ok(int(index))
            case _:
                return decoded_key(matched.group("quote"), matched.group("key"))

    def scan(position: int, acc: RnaPath) -> Outcome[RnaPath]:
        if position == length:
            return Ok(acc)
        matched = (FIRST_TOKEN if position == 0 else NEXT_TOKEN).match(text, position)
        return Error(Fault.of(Reason.UNREADABLE, text)) if matched is None else token_step(matched).bind(lambda step: scan(matched.end(), (*acc, step)))

    return scan(0, ())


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
            return (
                catch(struct.path_from_id, exception=ValueError)()
                .to_option()
                .bind(lambda text: parsed_path(text).to_option())
                .or_else_with(lambda: Block.of_seq(reversed(struct.rna_ancestors())).try_head().bind(lambda parent: held_path(struct, parent)))
            )


def id_data[K: bpy.types.ID](kind: type[K], struct: Struct, /) -> Option[K]:
    """Returns the ID holding a struct as kind, the struct itself for an ID of kind, Nothing for a struct an ID of another kind holds."""
    return Some(owner) if isinstance(owner := struct.id_data, kind) else NOTHING


def is_collection(owner: Native | None, /) -> "TypeIs[bpy.types.bpy_prop_collection[Struct]]":
    """Distinguishes a live RNA collection from a struct without losing the item type."""
    return isinstance(owner, bpy.types.bpy_prop_collection)


def context_path(owner: Native, name: str = "", /) -> Option[str]:
    """Returns the context data path of an owner, or of its member under name, through `blend_data` or preferences, Nothing for other data or a partial host path."""
    return (
        NOTHING
        if is_collection(owner)
        else catch(owner.path_from_module, exception=ValueError)(name)
        .to_option()
        .filter(lambda path: " ... " not in path)
        .filter(lambda path: path.startswith(("bpy.data.", "bpy.context.")))
        .map(lambda path: f"blend_data.{path.removeprefix('bpy.data.')}" if path.startswith("bpy.data.") else path.removeprefix("bpy.context."))
    )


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
            value: object = holder.path_resolve(rna((*prefix, *path)), False)  # ruff: ignore[boolean-positional-value-in-call]
        except (ValueError, ReferenceError):
            return NOTHING
        return option.of_optional(try_downcast(kind, value)).filter(lambda held: isinstance(held, bpy.types.bpy_struct | bpy.types.bpy_prop_collection))

    def addressed() -> Option[object]:
        starts = (
            (
                (holder, (prop.identifier,))
                for holder in option.of_optional(root.data).to_list()
                for prop in rna_definition(holder).properties
                if isinstance(prop, bpy.types.CollectionProperty) and getattr(holder, prop.identifier) == root
            )
            if is_collection(root)
            else ((root, ()),)
        )
        return next(starmap(resolved, starts), NOTHING)

    return addressed() if path else option.of_optional(try_downcast(kind, root))


def definition_at(definition: bpy.types.Struct, steps: RnaPath) -> Option[bpy.types.Struct]:
    """Returns the definition a path reaches through pointers, collection elements, and a collection's own definition, Nothing past a value."""

    def reached(held: bpy.types.Struct, at: int, /) -> Option[bpy.types.Struct]:
        match steps[at : at + 2]:
            case ():
                return Some(held)
            case (str(name), *following):
                match catch(held.properties.__getitem__, exception=KeyError)(name).to_option(), following:
                    case Some(bpy.types.CollectionProperty(fixed_type=target)), [int() | tuple()]:
                        return option.of_optional(target).bind(lambda child: reached(child, at + 2))
                    case Some(bpy.types.CollectionProperty(srna=target) | bpy.types.PointerProperty(fixed_type=target)), _:
                        return option.of_optional(target).bind(lambda child: reached(child, at + 1))
                    case _:
                        return NOTHING
            case _:
                return NOTHING

    return reached(definition, 0)


# --- [CONTEXT]


def subclass[T: Struct](base: type[T], identifier: str) -> Outcome[type[T]]:
    """Returns the `base` subclass `bpy.types` names by identifier, building a native class on first read."""
    match getattr(bpy.types, identifier, None):
        case type() as kind if issubclass(kind, base) and kind is not base:
            return Ok(kind)
        case _:
            return Error(Fault.of(Reason.ABSENT, f"bpy.types.{base.__name__}", member=identifier))


def addon_preferences(preferences: bpy.types.Preferences, package: str) -> Option[bpy.types.AddonPreferences]:
    """Returns the preferences of the enabled add-on or extension package, Nothing when disabled or holding none."""
    return option.of_optional(preferences.addons.get(package)).bind(lambda addon: option.of_optional(addon.preferences))


def preferred[T](preferences: bpy.types.Preferences, package: str, write: Callable[[bpy.types.AddonPreferences], Outcome[T]]) -> Outcome[T]:
    """Writes the package's add-on preferences and marks them dirty on success, absent fault for a package holding none."""
    answer = addon_preferences(preferences, package).to_result_with(lambda: Fault.of(Reason.ABSENT, preferences, member=package)).bind(write)
    preferences.is_dirty = preferences.is_dirty or answer.is_ok()
    return answer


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
    return root_in(root, context).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member=Block.of_seq(context_members(root)).try_head().default_value(root.__name__)))


# --- [READS]


def held_path(struct: Struct, parent: Struct) -> Option[RnaPath]:
    """Returns path of the pointer member or collection element of parent holding struct, the first holding member read alone."""
    steps: Iterator[RnaPath] = (
        (prop.identifier,) if isinstance(prop, bpy.types.PointerProperty) else (prop.identifier, index)
        for prop in rna_definition(parent).properties
        if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty) and isinstance(struct, type(prop.fixed_type))
        for index, item in (((0, getattr(parent, prop.identifier)),) if isinstance(prop, bpy.types.PointerProperty) else enumerate(getattr(parent, prop.identifier)))
        if item == struct
    )
    return option.of_optional(next(steps, None)).bind(lambda found: id_path(parent).map(lambda base: (*base, *found)))


@cache
def context_members[K: Native](root: type[K]) -> tuple[str, ...]:
    """Returns context pointers able to hold root type, read from the context's static definition once per type."""
    return tuple(prop.identifier for prop in bpy.types.Context.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and issubclass(root, type(prop.fixed_type)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Native",
    "NativeOwner",
    "PropertyRows",
    "RnaPath",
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
    "rna",
    "rna_definition",
    "root_in",
    "rooted",
    "struct_at",
    "subclass",
]
