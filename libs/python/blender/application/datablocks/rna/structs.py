"""Live RNA structs and collections: what the context holds, what a path reaches, and what holds them."""

from collections.abc import Iterable, Iterator
from functools import cache, partial
from typing import overload, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch

from rasm.datablocks.rna.paths import parsed_path, rna, RnaPath, Step
from rasm.records.faults import Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type BpyStruct = bpy.types.bpy_struct[object]
type PropertyCollection[T] = bpy.types.bpy_prop_collection_idprop[T]
type RnaOwner = BpyStruct | bpy.types.bpy_prop_collection[BpyStruct]
type NativeOwner = tuple[RnaOwner, RnaPath]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CONTEXT]


def context_member[K: RnaOwner](context: bpy.types.Context, kind: type[K], /) -> Outcome[K]:
    """Returns what the context holds of a kind: itself, an add-on's preferences by their `bl_idname`, else the first member typed to hold it."""
    if issubclass(kind, bpy.types.AddonPreferences):
        return addon_preferences(context, kind.bl_idname, kind)
    candidates: Iterable[object] = (context,) if kind is bpy.types.Context else (getattr(context, member) for member in context_members(kind))
    found = next((value for value in candidates if isinstance(value, kind)), None)
    return option.of_optional(found).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member=next(iter(context_members(kind)), kind.__name__)))


@cache
def context_members[K: RnaOwner](kind: type[K]) -> tuple[str, ...]:
    """Returns the context pointers able to hold a kind, read from the context's static definition once per type."""
    return tuple(
        prop.identifier for prop in bpy.types.Context.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and (target := target_type(prop)) is not None and issubclass(kind, target)
    )


def addon_preferences[P: bpy.types.AddonPreferences](context: bpy.types.Context, package: str, kind: type[P], /) -> Outcome[P]:
    """Returns the preferences of an enabled add-on or extension package as kind."""
    return context_member(context, bpy.types.Preferences).bind(
        lambda preferences: (
            option
            .of_optional(preferences.addons.get(package))
            .bind(lambda addon: option.of_optional(try_downcast(kind, addon.preferences)))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, preferences, member=package))
        )
    )


# --- [STRUCTS]


def resolve_path(owner: BpyStruct, path: RnaPath, /, *, coerce: bool = False) -> object:
    """Resolves RNA path steps to the native member or its converted Python value."""
    return owner.path_resolve(rna(path), coerce)


@overload
def struct_at(root: RnaOwner, path: RnaPath) -> Option[RnaOwner]: ...
@overload
def struct_at[K](root: RnaOwner, path: RnaPath, kind: type[K]) -> Option[K]: ...
def struct_at(root: RnaOwner, path: RnaPath, kind: type[object] = object) -> Option[object]:
    """Returns the struct or collection at relative path, narrowed to kind when given, Nothing for a value, a removed struct, or another kind.

    Collection root resolves through its holder and the collection member holding it.
    """

    def resolved(holder: BpyStruct, prefix: RnaPath) -> Option[object]:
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


def collection_items(owner: RnaOwner, prop: bpy.types.CollectionProperty, /, *, indexed: bool = False) -> tuple[tuple[Step, BpyStruct], ...]:
    """Reads collection rows with unique native keys or their live indices."""
    items: tuple[tuple[int, BpyStruct], ...] = tuple((index, item) for index, item in enumerate(getattr(owner, prop.identifier)) if isinstance(item, bpy.types.bpy_struct))
    name = prop.fixed_type.name_property if prop.fixed_type is not None and not indexed else None
    keys = tuple(getattr(item, name.identifier) for _, item in items) if name is not None else ()
    return tuple(((key,), item) for key, (_, item) in zip(keys, items)) if keys and all(keys) and len(set(keys)) == len(keys) else items


def is_collection(owner: RnaOwner | None, /) -> "TypeIs[bpy.types.bpy_prop_collection[BpyStruct]]":
    """Distinguishes a live RNA collection from a struct without losing the item type."""
    return isinstance(owner, bpy.types.bpy_prop_collection)


# --- [HOLDERS]


def path_from_id(struct: RnaOwner) -> Option[RnaPath]:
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


def held_path(struct: BpyStruct, parent: BpyStruct) -> Option[RnaPath]:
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
            return path_from_id(parent).map(lambda base: (*base, *path))


def path_from_context(owner: RnaOwner, name: str = "", /) -> Option[str]:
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


def owning_id[K: bpy.types.ID](struct: BpyStruct, kind: type[K], /) -> Option[K]:
    """Returns the ID holding a struct, the struct itself for an ID, Nothing where that ID is of another kind."""
    return Some(owner) if isinstance(owner := struct.id_data, kind) else NOTHING


def referenced(owner: RnaOwner, struct: RnaOwner, path: RnaPath) -> NativeOwner:
    """Returns struct as its ID and path, a collection through owner's ID path, else struct itself under an empty path."""
    source, suffix = (owner, path) if is_collection(struct) else (struct, ())
    match source:
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
            return path_from_id(source).map(lambda at: (block, (*at, *suffix))).default_value((struct, ()))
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


def target_type(prop: bpy.types.CollectionProperty | bpy.types.PointerProperty, /) -> type[BpyStruct] | None:
    """Returns the Python class Blender uses for a declared pointer target or collection item."""
    fixed = prop.fixed_type
    return type(fixed) if fixed is not None else None


def bpy_type[T: BpyStruct](base: type[T], identifier: str) -> Outcome[type[T]]:
    """Returns the `base` subclass `bpy.types` names by identifier, building a native class on first read."""
    match getattr(bpy.types, identifier, None):
        case type() as kind if issubclass(kind, base) and kind is not base:
            return Ok(kind)
        case _:
            return Error(Fault.of(Reason.ABSENT, f"bpy.types.{base.__name__}", member=identifier))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BpyStruct",
    "PropertyCollection",
    "RnaOwner",
    "addon_preferences",
    "bpy_type",
    "collection_items",
    "context_member",
    "definition_at",
    "is_collection",
    "owning_id",
    "path_from_context",
    "path_from_id",
    "resolve_path",
    "rna_definition",
    "struct_at",
]
