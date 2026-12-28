"""Filter and rank native collection items in displayed order."""

from collections.abc import Callable

import bpy
from expression import Ok, Option, option, Some

from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Predicate[O: BpyStruct] = Condition | Callable[[bpy.types.Context, bpy.types.UIList, O], Outcome[bool]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def item_name(collection: bpy.types.CollectionProperty, /) -> Option[str]:
    """Returns the declared display name property of native collection items."""
    return option.of_optional(collection.fixed_type).bind(lambda schema: option.of_optional(schema.name_property)).map(lambda prop: prop.identifier)


def filter_flags[O: BpyStruct](
    where: Option[Predicate[O]], label: Option[str], context: bpy.types.Context, ui: bpy.types.UIList, items: "bpy.types.bpy_prop_collection[O]"
) -> tuple[Outcome[int], ...]:
    """Computes the same original-index mask for the template and the drag."""
    flag = ui.bitflag_filter_item
    named = label.map(lambda member: bpy.types.UI_UL_list.filter_items_by_name(ui.filter_name, flag, items, member, reverse=ui.use_filter_invert)).default_value([]) or []
    match where:
        case Some(predicate):
            accepted = named or [flag] * len(items)
            hidden = ui.bitflag_item_never_show
            return tuple(eval_predicate(predicate, context, ui, item).map(lambda show: flag if show else hidden) if kept else Ok(hidden) for kept, item in zip(accepted, items, strict=True))
        case _:
            return tuple(map(Ok, named))


def eval_predicate[O: BpyStruct](predicate: Predicate[O], context: bpy.types.Context, ui: bpy.types.UIList, item: O) -> Outcome[bool]:
    """Answers a predicate over one item."""
    match predicate:
        case Condition():
            return Ok(predicate.holds(context, Some(item)))
        case _:
            return predicate(context, ui, item)


def ranked_item(prop: bpy.types.Property, item: BpyStruct) -> tuple[bool, object]:
    """Sort key of an item's member value, absent values last and enum identifiers at their item position."""
    value = option.of_optional(getattr(item, prop.identifier, None))
    position = value.map(lambda held: prop.enum_items.find(held) if isinstance(prop, bpy.types.EnumProperty) and isinstance(held, str) else held)
    return position.is_none(), position.default_value(0)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Predicate"]
