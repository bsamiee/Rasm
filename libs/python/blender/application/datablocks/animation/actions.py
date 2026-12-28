"""Native action slots and channelbag acquisition for a Blender ID."""

from contextlib import ExitStack

import bpy
from bpy_extras import anim_utils

from rasm.datablocks.rna.structs import struct_at

# --- [OPERATIONS] -----------------------------------------------------------------------


def held_curves(owner: bpy.types.ID, slot: bpy.types.ActionSlot | None = None, /) -> bpy.types.ActionChannelbagFCurves | None:
    """Returns the F-curves of a slot, or of the one the data-block uses, without making either."""
    if slot is not None:
        bag = anim_utils.action_get_channelbag_for_slot(slot_action(owner, slot), slot)
    else:
        data = getattr(owner, "animation_data", None)
        bag = anim_utils.animdata_get_channelbag_for_assigned_slot(data) if isinstance(data, bpy.types.AnimData) else None
    return None if bag is None else bag.fcurves


def held_drivers(owner: bpy.types.ID, /) -> bpy.types.AnimDataDrivers | None:
    """Returns the drivers of a data-block that has animation data."""
    data = getattr(owner, "animation_data", None)
    return data.drivers if isinstance(data, bpy.types.AnimData) else None


def editable[T: bpy.types.ID](block: T, /) -> T:
    """Returns a data-block this file owns, raising for a linked one, as Blender keeps an edit of linked animation until its library loads again and drops it then."""
    if block.is_editable:
        return block
    raise RuntimeError(f"{block.name_full} is linked from a library")


def animation_data(owner: bpy.types.ID, rollback: ExitStack, /) -> bpy.types.AnimData:
    """Get or create animation data and arrange to remove new data on rollback."""
    if (data := struct_at(owner, ("animation_data",), bpy.types.AnimData).to_optional()) is not None:
        return data
    if (data := owner.animation_data_create()) is None:
        raise TypeError(owner)
    rollback.callback(owner.animation_data_clear)
    return data


def slot_action(owner: bpy.types.ID, slot: bpy.types.ActionSlot, /) -> bpy.types.Action:
    """Resolve the action only when the slot can animate this data-block."""
    if isinstance(action := slot.id_data, bpy.types.Action) and slot.target_id_type in {owner.id_type, "UNSPECIFIED"}:
        return action
    raise TypeError(slot, owner)


def key_curves(rollback: ExitStack, owner: bpy.types.ID, path: str, index: int, slot: bpy.types.ActionSlot | None, /) -> tuple[bpy.types.ActionChannelbagFCurves, bool]:
    """Return the slot's curves and whether assigning the slot created the requested curve."""
    if slot is not None:
        return _slot_curves(rollback, owner, slot), False
    data = animation_data(owner, rollback)
    initialized = data.action_slot is None and _assigned_curve(rollback, owner, data, path, index)
    if (slot := data.action_slot) is None:
        raise TypeError(data)
    return _slot_curves(rollback, owner, slot), initialized


def _slot_curves(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot, /) -> bpy.types.ActionChannelbagFCurves:
    action = slot_action(owner, slot)
    if (bag := anim_utils.action_get_channelbag_for_slot(action, slot)) is not None:
        return bag.fcurves
    layer, strip = _first_strip(action)
    bag = anim_utils.action_ensure_channelbag_for_slot(action, slot)
    _remove_new_bag(rollback, action, layer, strip, bag)
    return bag.fcurves


def _first_strip(action: bpy.types.Action, /) -> tuple[bpy.types.ActionLayer | None, bpy.types.ActionStrip | None]:
    layer = next(iter(action.layers), None)
    return layer, None if layer is None else next(iter(layer.strips), None)


def _remove_new_bag(rollback: ExitStack, action: bpy.types.Action, layer: bpy.types.ActionLayer | None, strip: bpy.types.ActionStrip | None, bag: bpy.types.ActionChannelbag, /) -> None:
    match layer, strip:
        case None, _:
            rollback.callback(action.layers.remove, action.layers[0])
        case _, bpy.types.ActionKeyframeStrip():
            rollback.callback(strip.channelbags.remove, bag)
        case bpy.types.ActionLayer(), _:
            rollback.callback(layer.strips.remove, layer.strips[0])


def _assigned_curve(rollback: ExitStack, owner: bpy.types.ID, data: bpy.types.AnimData, path: str, index: int, /) -> bool:
    action = _assigned_action(owner, data, rollback)
    layer, strip = _first_strip(action)
    existing = {bag.slot_handle: bag.fcurves.find(path, index=index) for bag in strip.channelbags} if isinstance(strip, bpy.types.ActionKeyframeStrip) else {}
    curve = action.fcurve_ensure_for_datablock(owner, path, index=index)
    match anim_utils.animdata_get_channelbag_for_assigned_slot(data):
        case bpy.types.ActionChannelbag() as bag if bag.slot_handle not in existing:
            _remove_new_bag(rollback, action, layer, strip, bag)
        case bpy.types.ActionChannelbag() as bag if existing[bag.slot_handle] is None:
            rollback.callback(bag.fcurves.remove, curve)
        case _:
            pass
    return existing.get(data.action_slot_handle) is None


def _assigned_action(owner: bpy.types.ID, data: bpy.types.AnimData, rollback: ExitStack, /) -> bpy.types.Action:
    match data.action:
        case bpy.types.Action() as action:
            previous_identifier = data.last_slot_identifier
            prior_slots = frozenset(slot.handle for slot in action.slots)

            def restore_slot() -> None:
                data.action_slot = None
                data.last_slot_identifier = previous_identifier
                for slot in tuple(slot for slot in action.slots if slot.handle not in prior_slots):
                    action.slots.remove(slot)

            rollback.callback(restore_slot)
            return action
        case _:
            action = bpy.data.actions.new(f"{owner.name}Action")
            rollback.callback(setattr, data, "last_slot_identifier", data.last_slot_identifier)
            rollback.callback(bpy.data.actions.remove, action)
            data.action = action
            return action


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["animation_data", "editable", "held_curves", "held_drivers", "key_curves", "slot_action"]
