"""Unlinking the selected objects from a light, in the menus beside Blender's lists of what it lights and what casts its shadows."""

from typing import Annotated

from bl_ui.properties_object import OBJECT_MT_light_linking_context_menu, OBJECT_MT_shadow_linking_context_menu
import bpy
from expression import Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.ids.scopes import active_object
from rasm.datablocks.objects.collections import change_members
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import context_member, struct_at
from rasm.lights.linking import BLOCKERS, LINK_SETS, RECEIVERS
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Unlinking(bpy.types.PropertyGroup):
    """Linking set the selected objects leave."""

    collection: Annotated[
        str, bpy.props.EnumProperty(name="Set", description="Light or shadow linking set", items=enum_items((link.prop.identifier, link.prop.name, link.prop.description) for link in LINK_SETS))
    ]


class LightLinks(msgspec.Struct, frozen=True, kw_only=True):
    """Command that unlinks what is selected, in Blender's menu of each linking set."""

    @staticmethod
    def declarations(_addon: Addon) -> Declarations:
        """Returns set ownerships and the menu entries."""
        menus = ((RECEIVERS, OBJECT_MT_light_linking_context_menu), (BLOCKERS, OBJECT_MT_shadow_linking_context_menu))
        return (*LINK_SETS.values(), *(Append(target=menu, items=(Button(OperatorCall(light_linking_unlink, {"collection": link.prop.identifier}), text="Unlink Selected"),)) for link, menu in menus))


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Unlinking)
def light_linking_unlink(call: Call[Unlinking]) -> Outcome[OperatorResult]:
    """Unlinks selected objects other than the active emitter from its light or shadow linking set."""

    def unlink(layer: bpy.types.ViewLayer, emitter: bpy.types.Object) -> Outcome[OperatorResult]:
        link = next(link for link in LINK_SETS if link.prop.identifier == call.properties.collection)
        return (
            struct_at(emitter.light_linking, link.path, bpy.types.Collection)
            .map(lambda collection: change_members(collection, unlink=selected).map(lambda changes: Finished() if changes else Cancelled(reason=f"No selected object is in {collection.name}")))
            .default_value(Ok(Cancelled(reason=f"{emitter.name} holds no {link.prop.name}")))
            if (selected := tuple(item for item in layer.objects.selected if item != emitter))
            else Ok(Cancelled(reason="No object besides emitter is selected"))
        )

    return context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: active_object(layer).bind(lambda emitter: unlink(layer, emitter)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightLinks"]
