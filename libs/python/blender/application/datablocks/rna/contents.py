"""What a struct holds by data path: all of it, what a write to it replaces, and what Blender can reset beside that."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache
from itertools import chain
from types import MappingProxyType
from typing import Final, final

import bpy
from expression import Option, Some
from expression.extra.result import catch
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor, member_at
from rasm.datablocks.rna.paths import beneath, joined
from rasm.datablocks.rna.structs import BpyStruct, collection_items, effective, has_linear_space, is_collection, LINEAR_SPACE, path_from_id, rna_definition, RnaOwner, struct_at, target_type
from rasm.datablocks.rna.values import Assignable, Value

# --- [VALUES] ---------------------------------------------------------------------------

RESETS: Final[Mapping[bpy.types.Property, tuple[tuple[str, ...], tuple[str, ...]]]] = MappingProxyType({
    struct.bl_rna.properties[name]: (within, beside)
    for struct, name, within, beside in (
        (bpy.types.ImageFormatSettings, "media_type", (LINEAR_SPACE,), ("ffmpeg",)),
        (bpy.types.ImageFormatSettings, "file_format", (LINEAR_SPACE,), ("ffmpeg",)),
        (bpy.types.ImageFormatSettings, "color_management", ("display_settings", "view_settings", LINEAR_SPACE), ()),
        (bpy.types.FFmpegSettings, "codec", (), ("image_settings",)),
        (bpy.types.ColorManagedDisplaySettings, "display_device", (), ("view_settings",)),
        (bpy.types.LayerCollection, "exclude", ("children",), ()),
        (bpy.types.Object, "data", ("material_slots",), ()),
        (bpy.types.Scene, "use_preview_range", ("frame_preview_start", "frame_preview_end"), ()),
        (bpy.types.HookModifier, "object", ("matrix_inverse",), ()),
    )
})
"""Members a setting resets outside its own struct, in what that struct holds and in what holds it."""

# --- [TYPES] ----------------------------------------------------------------------------

type Held = Assignable | Items
type Address = tuple[RnaOwner, str]


@final
class Items(msgspec.Struct, frozen=True):
    """What a collection holds, by path from the collection, its own length under the empty path."""

    values: Mapping[str, Assignable]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READING]


def contents(
    source: RnaOwner, selection: tuple[Descriptor, ...] | None = None, /, *, owned: Callable[[str], bool] = lambda _: False, inactive: bool = False, indexed: bool = False
) -> dict[str, Value | BpyStruct]:
    """Reads a struct and all it holds, or the selected members alone.

    `indexed` reaches items by position and reads their names, for a collection whose items a write makes again.

    Returns:
        Each value by data path, and each collection by its length, without a struct reached a second time or a collection whose items hold nothing.
    """
    entered: set[tuple[int, str]] = set()

    def struct(holder: RnaOwner, path: str, /) -> Iterator[tuple[str, Value | BpyStruct]]:
        definition = rna_definition(holder)
        address = holder.as_pointer() if isinstance(holder, bpy.types.bpy_struct) else id(holder), definition.identifier
        if address not in entered:
            entered.add(address)
            name = definition.name_property if indexed else None
            named = () if name is None or name.is_readonly else (Descriptor[bpy.types.Property](root=type(holder), prop=name),)
            for descriptor in (*named, *Descriptor.saved(holder, owned=owned, inactive=inactive)):
                yield from member(descriptor, holder, path)

    def member(descriptor: Descriptor, holder: RnaOwner, path: str, /, *, selected: bool = False) -> Iterator[tuple[str, Value | BpyStruct]]:
        prop, at = descriptor.prop, joined(path, descriptor.name)
        match prop:
            case bpy.types.CollectionProperty() if descriptor.compound:
                items = collection_items(holder, prop, indexed=indexed)
                held = tuple(chain.from_iterable(struct(item, joined(at, step)) for step, item in items))
                if held or selected or not items:
                    yield at, len(items)
                    yield from held
            case bpy.types.PointerProperty(is_readonly=True):
                child, kind = getattr(holder, prop.identifier), target_type(prop)
                if child is not None and (kind is None or not issubclass(kind, bpy.types.ID)) and (inactive or effective(child)):
                    yield from struct(child, at)
            case _ if descriptor.valued() and isinstance(found := descriptor.restorable(holder), Some):
                yield at, found.value
            case _:
                pass

    if selection is None:
        return dict(struct(source, ""))
    return dict(row for descriptor in selection for holder in descriptor.owner_of(source, inactive=inactive).to_list() for row in member(descriptor, holder, descriptor.owner, selected=True))


def held_at(owner: RnaOwner, path: str, /) -> Option[Held]:
    """Reads what a write to a path would replace, a collection with all that its items hold."""
    match member_at(owner, path):
        case Some((_, Descriptor(prop=bpy.types.CollectionProperty()) as items)):
            return Some(Items({at.removeprefix(path): value for at, value in contents(owner, (items,), inactive=True, indexed=True).items()}))
        case found:
            return found.bind(lambda at: at[1].restorable(at[0]))


def replaced(owner: RnaOwner, paths: Iterable[str], /) -> dict[Address, Held]:
    """Reads what a write to the paths replaces, by data-block and path, a collection with all that its items hold."""
    root, prefix = anchor(owner)
    found = {path: held for path in paths for held in held_at(owner, path).to_list()}
    whole = tuple(path for path, held in found.items() if isinstance(held, Items))
    return {(root, joined(prefix, path)): held for path, held in found.items() if not within(path, whole)}


# --- [SURROUNDINGS]


def surroundings(root: RnaOwner, paths: Iterable[str], /) -> dict[str, Held]:
    """Reads what writes to the paths can move beside them, so that what they did move is what reads otherwise after them.

    Blender declares no such link. A setting can move anything in its struct, a number the numbers of its type.

    Returns:
        Values by path from the root.
    """
    structs: dict[tuple[str, type[bpy.types.Property]], None] = {}
    members: dict[str, None] = {}
    for path in paths:
        for owner, descriptor in Descriptor.located(root, path).to_option().to_list():
            structs[descriptor.owner, type(descriptor.prop)] = None
            inside, beside = RESETS.get(descriptor.prop, ((), ()))
            if LINEAR_SPACE in inside and isinstance(owner, bpy.types.ImageFormatSettings) and not has_linear_space(owner):
                inside = tuple(name for name in inside if name != LINEAR_SPACE)
            for place in (*(joined(descriptor.owner, name) for name in inside), *(joined(descriptor.owner.rpartition(".")[0], name) for name in beside)):
                if struct_at(root, place, bpy.types.bpy_struct).is_some():
                    structs[place, bpy.types.EnumProperty] = None
                else:
                    members[place] = None
    return {
        joined(place, sibling.member): held
        for place, kind in structs
        for struct in struct_at(root, place, bpy.types.bpy_struct).to_list()
        for sibling in movable(type(struct), kind)
        for held in sibling.restorable(struct).to_list()
    } | {place: held for place in members for held in held_at(root, place).to_list()}


@cache
def movable(kind: type[BpyStruct], prop: type[bpy.types.Property], /) -> tuple[Descriptor, ...]:
    """Returns the members a write to a property of this type can move, without what Blender computes from others or grows: float arrays no keyframe can hold, and arrays of no set length."""

    def moves(descriptor: Descriptor) -> bool:
        match prop, descriptor.prop:
            case bpy.types.EnumProperty, bpy.types.FloatProperty(is_array=True, is_animatable=animatable) as array:
                return animatable and bool(Descriptor.dimensions(array))
            case bpy.types.EnumProperty, _:
                return True
            case _, bpy.types.IntProperty(is_array=False) | bpy.types.FloatProperty(is_array=False) as number:
                return type(number) is prop
            case _:
                return False

    return tuple(descriptor for descriptor in Descriptor.saved(kind, inactive=True) if descriptor.valued() and moves(descriptor))


# --- [PLACES]


def within(path: str, roots: Iterable[str], /) -> bool:
    """Whether a path reaches through one of the roots."""
    return any(path != root and beneath(path, root) for root in roots)


def anchor(owner: RnaOwner, /) -> Address:
    """Returns the data-block holding a struct and the path between them, as an edit can move a struct in memory, or the struct itself where none holds it."""
    match owner.id_data, catch(owner.path_from_id, exception=ValueError)().to_option() if is_collection(owner) else path_from_id(owner):
        case bpy.types.ID() as block, Some(path):
            return block, path
        case _:
            return owner, ""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
