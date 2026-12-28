"""Resolve the active UI list item through RNA or a region."""

from functools import partial
from hashlib import blake2s

import bpy
from expression import Error, Ok, Option, option, Some

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner, struct_at
from rasm.datablocks.rna.values import assign
from rasm.editors.layout.members import At, owner_key, ResolvedMember
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Index = At | tuple[bpy.types.Region, str, str]

# --- [OPERATIONS] -----------------------------------------------------------------------


def picked_item(
    name: str, collection: ResolvedMember[bpy.types.CollectionProperty], active: Option[ResolvedMember[bpy.types.IntProperty]], holder: BpyStruct, context: bpy.types.Context, /
) -> tuple[BpyStruct, ...]:
    """Reads the selected collection item through its RNA or regional index."""

    def selected(owner: RnaOwner, member: str) -> tuple[BpyStruct, ...]:
        size = len(getattr(owner, member))
        slot = active.map(lambda index: index.at(holder, context).map(read_index).default_value(-1)).default_with(
            lambda: region_index(context, name, list_instance(owner, member)).map(lambda held: min(max(read_index(held), 0), size - 1)).default_value(-1)
        )
        return tuple(struct_at(owner, (member, slot), bpy.types.bpy_struct).to_list()) if 0 <= slot < size else ()

    return collection.at(holder, context).starmap(selected).default_value(())


def list_instance(owner: RnaOwner, member: str, /) -> str:
    """Returns a compact ID for a collection binding within a registered list type."""
    return blake2s(repr((owner_key(owner), member)).encode(), digest_size=16).hexdigest()


def selected_index(collection: ResolvedMember[bpy.types.CollectionProperty], active: ResolvedMember, owner: BpyStruct) -> int:
    """Index of the item the active pointer holds, -1 for none."""
    items = collection.at(owner, bpy.context).starmap(getattr)
    pointer = active.at(owner, bpy.context).starmap(getattr)
    return next((index for members in items.to_list() for held in pointer.to_list() for index, item in enumerate(members) if item == held), -1)


def write_selected(collection: ResolvedMember[bpy.types.CollectionProperty], active: ResolvedMember, owner: BpyStruct, index: int) -> None:
    """Points the active pointer at the item at index, clearing it for a negative index."""
    members = collection.at(owner, bpy.context).starmap(getattr)
    if isinstance(members, Some) and index < len(members.value) and isinstance(address := active.at(owner, bpy.context), Some):
        holder, key = address.value
        setattr(holder, key, members.value[index] if index >= 0 else None)


def region_index(context: bpy.types.Context, name: str, list_id: str) -> Option[Index]:
    """Binds regional selection to Blender's opening region, including in a popup."""
    return option.of_optional(context.region).map(lambda region: (region, name, list_id))


def read_index(selection: Index) -> int:
    """Reads the index from its RNA property or region."""
    match selection:
        case (region, listtype_name, list_id):
            return region.active_item_index_get(listtype_name, list_id)
        case (owner, member):
            return int(getattr(owner, member))


def write_index(selection: Index, row: int) -> Outcome[None]:
    """Writes the index to its RNA property or region."""
    match selection:
        case (region, listtype_name, list_id):
            try:
                region.active_item_index_set(listtype_name, list_id, row)
            except (RuntimeError, ReferenceError, TypeError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, "Region.active_item_index_set", error))
            return Ok(None)
        case (owner, member):
            return assign(owner, member, row).map_error(partial(Fault.of, BlenderReason.REFUSED, member)).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["selected_index", "write_selected"]
