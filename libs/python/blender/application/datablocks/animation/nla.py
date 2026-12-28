"""Nonlinear animation strips that play the action slots of several data-blocks together."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import cache
from itertools import starmap
from math import floor
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok

from rasm.datablocks.animation.curves import animation_data, slot_action
from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------


def place_nla_strips(bindings: Mapping[bpy.types.ID, bpy.types.ActionSlot], /, *, frame: float, action_range: tuple[float, float] | None = None) -> Outcome[tuple[bpy.types.NlaStrip, ...]]:
    """Places a strip for each data-block on a track of its own, all from one frame and over one range of their actions.

    A slot serves one type of data-block from its first use on. One that has served none yet plays from a copy of its action for each type here.

    Returns:
        The strips in the order of the data-blocks, over the whole of the actions when no range is given.
    """
    if not bindings:
        return Ok(())
    try:
        sources = tuple((owner, slot, slot_action(owner, slot)) for owner, slot in bindings.items())
        extents = tuple(action.frame_range[:] for action in dict.fromkeys(action for _, _, action in sources)) if action_range is None else (sorted(action_range),)
        starts, ends = zip(*extents, strict=True)
        start, end = min(starts), max(ends)

        with ExitStack() as rollback:

            @cache
            def copied(action: bpy.types.Action, _kind: "rna_enums.IdTypeItems") -> bpy.types.Action:
                return _copied_action(rollback, action)

            def resolved(owner: bpy.types.ID, slot: bpy.types.ActionSlot, action: bpy.types.Action, /) -> tuple[bpy.types.ID, bpy.types.ActionSlot, bpy.types.Action, str]:
                if slot.target_id_type != "UNSPECIFIED" or not action.is_editable or action.override_library is not None:
                    return owner, slot, action, action.name
                owned = copied(action, owner.id_type)
                selected = next(candidate for candidate in owned.slots if candidate.handle == slot.handle)
                if selected.target_id_type == "UNSPECIFIED":
                    selected.target_id_type = owner.id_type
                return owner, selected, owned, action.name

            targets = tuple(starmap(resolved, sources))
            end = start + 1 if start == end else end
            strips = tuple(_placed(rollback, *target, frame, start, end) for target in targets)
            return commit(Ok(strips), rollback)
    except (ReferenceError, RuntimeError, TypeError, ValueError, OverflowError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, tuple(bindings), error, member=bpy.types.NlaStrip.__name__))


def _copied_action(rollback: ExitStack, action: bpy.types.Action, /) -> bpy.types.Action:
    if not isinstance(owned := action.copy(), bpy.types.Action):
        raise TypeError(action)
    rollback.callback(bpy.data.actions.remove, owned)
    owned.use_fake_user = False
    return owned


def _placed(rollback: ExitStack, owner: bpy.types.ID, slot: bpy.types.ActionSlot, action: bpy.types.Action, name: str, frame: float, start: float, end: float, /) -> bpy.types.NlaStrip:
    tracks = animation_data(owner, rollback).nla_tracks
    rollback.callback(setattr, tracks, "active", tracks.active)
    track = tracks.new()
    rollback.callback(tracks.remove, track)
    track.name = name
    strip = track.strips.new(name, floor(frame), action)
    strip.action_slot = slot
    strip.use_sync_length = False
    strip.extrapolation = "NOTHING"
    strip.action_frame_end = max(end, strip.action_frame_start)
    strip.action_frame_start = start
    strip.action_frame_end = end
    strip.frame_start_ui = frame
    return strip


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["place_nla_strips"]
