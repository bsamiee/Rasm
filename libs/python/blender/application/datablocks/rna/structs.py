"""Live RNA structs and collections: what the context holds, what a path reaches, and what holds them."""

from collections.abc import Callable, Iterable, Iterator
from functools import cache, partial
from itertools import pairwise
from typing import Final, overload, TypeIs

import bpy
from expression import NOTHING, Option, option, Some, try_downcast
from expression.extra.result import catch

from rasm.datablocks.rna.paths import item, joined, steps
from rasm.records.faults import Outcome, present

# --- [TYPES] ----------------------------------------------------------------------------

type BpyStruct = bpy.types.bpy_struct[object]
type PropertyArray[T: bool | int | float] = bpy.types.bpy_prop_array[T]
type PropertyCollection[T] = bpy.types.bpy_prop_collection_idprop[T]
type RnaCollection[T: BpyStruct] = bpy.types.bpy_prop_collection[T]
type RnaOwner = BpyStruct | RnaCollection[BpyStruct]

# --- [VALUES] ---------------------------------------------------------------------------

GATED: Final[tuple[tuple[type, bpy.types.Property, bpy.types.Property, frozenset[object]], ...]] = tuple(
    (kind, properties[member], properties[governor], frozenset(values))
    for kind, governor, values, members in (
        (bpy.types.ImageFormatSettings, "color_management", ("OVERRIDE",), ("linear_colorspace_settings", "view_settings", "display_settings")),
        (bpy.types.ImageFormatSettings, "has_linear_colorspace", (True,), ("linear_colorspace_settings",)),
        (bpy.types.CompositorNodeImage, "has_layers", (True,), ("layer",)),
        (bpy.types.CompositorNodeImage, "has_views", (True,), ("view",)),
        *(
            (socket, "closure_type", shown, (editor,))
            for socket in (bpy.types.NodeSocketClosure, bpy.types.NodeTreeInterfaceSocketClosure)
            for shown, editor in ((("FLOAT_CURVE", "VECTOR_CURVES", "RGB_CURVES"), "curve_mapping"), (("COLOR_RAMP",), "color_ramp"))
        ),
    )
    for properties in (kind.bl_rna.properties,)
    for member in members
)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CONTEXT]


def context_member[K: RnaOwner](context: bpy.types.Context, kind: type[K], /) -> Outcome[K]:
    """Returns what the context holds of a kind: itself, an add-on's preferences by their `bl_idname`, else the first member typed to hold it."""
    if issubclass(kind, bpy.types.AddonPreferences):
        path = f"addons{item(kind.bl_idname)}.preferences"
        return context_member(context, bpy.types.Preferences).bind(lambda held: present(held, path, struct_at(held, path, kind)))
    members = context_members(kind)
    candidates: Iterable[object] = (context,) if kind is bpy.types.Context else (getattr(context, member) for member in members)
    return present("bpy.context", next(iter(members), kind), next((value for value in candidates if isinstance(value, kind)), None))


@cache
def context_members[K: RnaOwner](kind: type[K]) -> tuple[str, ...]:
    """Returns the context pointers able to hold a kind, read from the context's static definition once per type."""
    return tuple(
        prop.identifier for prop in bpy.types.Context.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and (target := target_type(prop)) is not None and issubclass(kind, target)
    )


# --- [STRUCTS]


def property_at(struct: BpyStruct, path: str, /, *, coerce: bool = False) -> object:
    """Returns the member itself at a data path, a `bpy_prop` with its own `update` and `as_bytes`, or with `coerce` the value it holds."""
    return struct.path_resolve(path, coerce)


@overload
def struct_at(root: RnaOwner, path: str) -> Option[RnaOwner]: ...


@overload
def struct_at[K](root: RnaOwner, path: str, kind: type[K]) -> Option[K]: ...


def struct_at(root: RnaOwner, path: str, kind: type[object] = object) -> Option[object]:
    """Returns the struct or collection at a data path, narrowed to kind when given, Nothing for a value, a removed struct, or another kind.

    A collection resolves the path through the struct holding it.
    """

    def resolved(holder: BpyStruct, at: str) -> Option[object]:
        try:
            value: object = property_at(holder, at)
        except (ValueError, ReferenceError):
            return NOTHING
        return option.of_optional(try_downcast(kind, value)).filter(lambda held: isinstance(held, bpy.types.bpy_struct | bpy.types.bpy_prop_collection))

    if not path:
        return option.of_optional(try_downcast(kind, root))
    if not is_collection(root):
        return resolved(root, path)
    return next(
        (
            resolved(holder, joined(prop.identifier, path))
            for holder in option.of_optional(root.data).to_list()
            for prop in rna_definition(holder).properties
            if isinstance(prop, bpy.types.CollectionProperty) and getattr(holder, prop.identifier) == root
        ),
        NOTHING,
    )


def collection_items(owner: RnaOwner, prop: bpy.types.CollectionProperty, /, *, indexed: bool = False) -> tuple[tuple[str, BpyStruct], ...]:
    """Returns each item with its path from the collection, by name where every item holds its own, else by index."""
    held: dict[int, BpyStruct] = {index: entry for index, entry in enumerate(getattr(owner, prop.identifier)) if isinstance(entry, bpy.types.bpy_struct)}
    name = None if indexed or prop.fixed_type is None else prop.fixed_type.name_property
    names: tuple[str, ...] = () if name is None else tuple(getattr(entry, name.identifier) for entry in held.values())
    return tuple((item(key), entry) for key, entry in zip(names if all(names) and len(set(names)) == len(held) else held, held.values(), strict=True))


def is_collection(owner: RnaOwner | None, /) -> TypeIs[RnaCollection[BpyStruct]]:
    """Distinguishes a live RNA collection from a struct without losing the item type."""
    return isinstance(owner, bpy.types.bpy_prop_collection)


def recast(owner: RnaOwner, /) -> RnaOwner:
    """Returns a struct under the class it has now, as a light or a socket gets another when its type is written.

    A struct whose own class says more keeps it. Blender answers every property group with the bare base class, which has none of its members.
    """
    if is_collection(owner):
        return owner
    found = owner.type_recast()
    return owner if isinstance(owner, type(found)) else found


# --- [HOLDERS]


def path_from_id(struct: RnaOwner) -> Option[str]:
    """Returns the data path from an ID to a struct, empty for the ID itself.

    A struct whose type builds no path (`CurveMapping`, `Stereo3dFormat`) takes the path of the ancestor it was reached from.
    """
    match struct:
        case bpy.types.ID():
            return Some("")
        case bpy.types.bpy_prop_collection():
            return NOTHING
        case _:

            def parent_path() -> Option[str]:
                return option.of_optional(next(reversed(struct.rna_ancestors()), None)).bind(partial(held_path, struct))

            return catch(struct.path_from_id, exception=ValueError)().to_option().filter(lambda path: steps(path).is_ok()).or_else_with(parent_path)


def held_path(struct: BpyStruct, parent: BpyStruct) -> Option[str]:
    """Returns path of the pointer member or collection element of parent holding struct, the first holding member read alone."""

    def paths(prop: bpy.types.PointerProperty | bpy.types.CollectionProperty) -> Iterator[str]:
        items = getattr(parent, prop.identifier)
        match prop:
            case bpy.types.PointerProperty():
                return (prop.identifier for held in (items,) if held == struct)
            case bpy.types.CollectionProperty():
                return (joined(prop.identifier, item(index)) for index, held in enumerate(items) if held == struct)

    found = (
        path
        for prop in rna_definition(parent).properties
        if isinstance(prop, bpy.types.PointerProperty | bpy.types.CollectionProperty) and (kind := target_type(prop)) is not None and isinstance(struct, kind)
        for path in paths(prop)
    )
    return option.of_optional(next(found, None)).bind(lambda path: path_from_id(parent).map(lambda base: joined(base, path)))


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


def definition_at(struct: object, path: str) -> Option[bpy.types.Struct]:
    """Returns the definition a data path reaches from a struct or struct type through pointers, collection items, and a collection's own definition, Nothing past a value."""
    held_steps = steps(path).to_option().to_optional()
    if held_steps is None:
        return NOTHING

    def reached(held: bpy.types.Struct, at: int, /) -> Option[bpy.types.Struct]:
        if at == len(held_steps):
            return Some(held)
        (_, name), *following = held_steps[at : at + 2]
        if not isinstance(name, str):
            return NOTHING
        match catch(held.properties.__getitem__, exception=KeyError)(name).to_option(), following:
            case Some(bpy.types.CollectionProperty(fixed_type=target)), [(_, int() | tuple())]:
                stride = 2
            case Some(bpy.types.CollectionProperty(srna=target) | bpy.types.PointerProperty(fixed_type=target)), _:
                stride = 1
            case _:
                return NOTHING
        return reached(target, at + stride) if target is not None else NOTHING

    return defined(struct).bind(lambda definition: reached(definition, 0))


def target_type(prop: bpy.types.CollectionProperty | bpy.types.PointerProperty, /) -> type[BpyStruct] | None:
    """Returns the Python class Blender uses for a declared pointer target or collection item."""
    fixed = prop.fixed_type
    return type(fixed) if fixed is not None else None


def bpy_type[T: BpyStruct](base: type[T], identifier: str) -> Outcome[type[T]]:
    """Finds a native class by name or a registered Python subclass by its RNA identifier."""
    kind: object = getattr(bpy.types, identifier, None)
    if kind is None:
        lookup: Callable[[str], type | None] | None = getattr(base, "bl_rna_get_subclass_py", None)
        kind = None if lookup is None else lookup(identifier)
    return present(f"bpy.types.{base.__name__}", identifier, kind if isinstance(kind, type) and issubclass(kind, base) and kind is not base else None)


def disabled(struct: BpyStruct, /) -> Iterator[bpy.types.Property]:
    """Identify properties disabled by the current values of their controlling settings."""
    return (member for owner, member, governor, values in GATED if isinstance(struct, owner) and getattr(struct, governor.identifier) not in values)


def effective(struct: RnaOwner) -> bool:
    """Whether host reads struct values, false under a gated member its governor disables."""
    return not any(
        getattr(parent, member.identifier) == child
        for parent, child in pairwise((*struct.rna_ancestors(), struct) if not is_collection(struct) else ())
        for member in disabled(parent)
        if isinstance(member, bpy.types.PointerProperty)
    )


def find_struct[K: BpyStruct](holder: BpyStruct, kind: type[K], /) -> Outcome[K]:
    """Returns the holder itself when it is of kind, else the first struct of kind its pointers hold, one its settings disable left out."""
    hidden = tuple(disabled(holder))
    members = (
        prop.identifier
        for prop in rna_definition(holder).properties
        if isinstance(prop, bpy.types.PointerProperty) and prop not in hidden and (target := target_type(prop)) is not None and issubclass(target, kind)
    )
    return present(holder, kind, next((struct for path in ("", *members) for struct in struct_at(holder, path, kind).to_list()), None))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BpyStruct",
    "PropertyArray",
    "PropertyCollection",
    "RnaCollection",
    "RnaOwner",
    "bpy_type",
    "collection_items",
    "context_member",
    "definition_at",
    "find_struct",
    "is_collection",
    "owning_id",
    "path_from_context",
    "path_from_id",
    "property_at",
    "recast",
    "rna_definition",
    "struct_at",
]
