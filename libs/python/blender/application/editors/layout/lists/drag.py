"""Reorder visible native list items while preserving selection."""

from collections.abc import Callable
from dataclasses import dataclass
from functools import partial

import bpy
from expression import Error, Nothing, Ok, Option, option, Some, try_downcast
from rasm.editors.resources.theme import Metrics

from rasm.addons.input.gestures import Travel
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import BpyStruct
from rasm.editors.layout.lists.filtering import filter_flags, item_name, Predicate
from rasm.editors.layout.lists.selection import Index, read_index, region_index, write_index
from rasm.editors.layout.members import At, ResolvedMember
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type Move = Callable[[bpy.types.Context, int, int], Outcome[None]]


@dataclass(slots=True, kw_only=True)
class Drag:
    """Native list, visible slots and current item position during one gesture."""

    origin: int
    current: int
    pitch: float
    rows: tuple[int, ...]
    size: int
    items: At
    selection: Index

    def place(self, move: Option[Move], context: bpy.types.Context, target: int) -> Outcome[None]:
        try:
            members = getattr(*self.items)
            match self.current == target, len(members) == self.size:
                case _, False:
                    return Error(Fault.of(Reason.ABSENT, self.items[0], member=self.items[1]))
                case True, _:
                    return Ok(None)
                case _:
                    edit = move.map(lambda reorder: reorder(context, self.current, target)).default_with(lambda: Ok(members.move(self.current, target)))
                    return edit.bind(lambda _: self.selected(target))
        except (ReferenceError, TypeError, IndexError, RuntimeError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, self.items[0], error, member=self.items[1]))

    def selected(self, target: int) -> Outcome[None]:
        self.current = target
        return write_index(self.selection, target)


# --- [OPERATIONS] -----------------------------------------------------------------------


def supports_dragging(move: Option[Move], collection: ResolvedMember[bpy.types.CollectionProperty]) -> bool:
    """Whether the list reorders by drag: a stated move or a `bpy.props` collection."""
    return move.is_some() or collection.descriptor.prop.is_runtime


def active_key(name: str, /) -> str:
    """Context member the grip row publishes the selection owner under."""
    return f"{name}_active"


def drag_began[O: BpyStruct](where: Option[Predicate[O]], name: str, collection: bpy.types.CollectionProperty, active_prop: Option[str], context: bpy.types.Context, _travel: Travel) -> Outcome[Drag]:
    """Captures the selected item and displayed row order for a drag."""

    def pointer(member: str) -> Outcome[BpyStruct]:
        found: Option[BpyStruct] = option.of_optional(try_downcast(bpy.types.bpy_struct, getattr(context, member, None)))
        return found.to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=member))

    def resolve_selection(ui: bpy.types.UIList) -> Outcome[Index]:
        match active_prop:
            case Some(index_name):
                return pointer(active_key(name)).map(lambda chosen: (chosen, index_name))
            case Nothing():
                return region_index(context, name, ui.list_id).to_result_with(lambda: Fault.of(Reason.ABSENT, "bpy.context", member="region"))

    def state(ui: bpy.types.UIList, data: BpyStruct) -> Outcome[Drag]:
        items = collection.identifier
        members: bpy.types.bpy_prop_collection[O] = getattr(data, items)
        mask = accumulated(filter_flags(where, item_name(collection), context, ui, members))

        def built(selection: Index, flags: tuple[int, ...]) -> Outcome[Drag]:
            rows = tuple(index for index, flag in enumerate(flags) if flag & ui.bitflag_filter_item) if flags else tuple(range(len(members)))
            displayed = rows[::-1] if ui.use_filter_sort_reverse else rows
            current = read_index(selection)
            return (
                Ok(displayed)
                .filter_with(lambda slots: current in slots, lambda _: Fault.of(Reason.ABSENT, items, member=current))
                .map(
                    lambda slots: Drag(origin=slots.index(current), current=current, pitch=-float(Metrics.read(context).unit), rows=slots, size=len(members), items=(data, items), selection=selection)
                )
            )

        return combined(resolve_selection(ui), mask).bind(built)

    return combined(option.of_optional(context.ui_list).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member="ui_list")), pointer(name)).bind(state)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Move"]
