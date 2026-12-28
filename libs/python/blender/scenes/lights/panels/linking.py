"""Light linking of the active object in panels, with Blender's own collection editor."""

from functools import partial
from types import MappingProxyType
from typing import Annotated, Final

import bpy
from expression import Ok, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Draw, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.objects.collections import relinked
from rasm.datablocks.objects.selection import active_object
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.datablocks.rna.structs import BpyStruct, context_member, struct_at
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.items import Layout
from rasm.lights.linking import BLOCKERS, LINK_SETS, LINK_STATE, RECEIVERS
from rasm.records.faults import Outcome

# --- [VALUES] ---------------------------------------------------------------------------

LINKERS: Final = MappingProxyType({RECEIVERS: bpy.ops.object.light_linking_receivers_link, BLOCKERS: bpy.ops.object.light_linking_blockers_link})

# --- [TYPES] ----------------------------------------------------------------------------


class Unlinking(bpy.types.PropertyGroup):
    """Linking set the selected objects leave."""

    collection: Annotated[
        str, bpy.props.EnumProperty(name="Set", description="Light or shadow linking set", items=enum_items((link.prop.identifier, link.prop.name, link.prop.description) for link in LINKERS))
    ]


class LightLinks(msgspec.Struct, frozen=True, kw_only=True):
    """Receiver and blocker sets of the active object, each with buttons that link and unlink the selected ones."""

    sets: tuple[Descriptor, ...] = (RECEIVERS, BLOCKERS)

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns set ownerships and the unlink operator."""
        return *(LINK_SETS[link] for link in self.sets), light_linking_unlink

    def drawn(self, addon: Addon, /) -> Outcome[Draw[BpyStruct]]:
        """Returns the draw of every set, one under the other."""
        return Layout(*(partial(self._draw_set, link) for link in self.sets)).drawn(addon)

    @staticmethod
    def _draw_set(link: Descriptor, layout: bpy.types.UILayout, context: bpy.types.Context, _data: BpyStruct, addon: Addon) -> None:
        """Draws the collection of a set on the active object beside the buttons that link and unlink the selected ones."""
        for emitter in context_member(context, bpy.types.ViewLayer).to_option().bind(lambda layer: option.of_optional(layer.objects.active)).to_list():
            row = layout.row()
            row.column().template_light_linking_collection(row, emitter.light_linking, link.prop.identifier)
            buttons = row.column(align=True)
            Button(OperatorCall(LINKERS[link], {LINK_STATE.prop.identifier: LINK_STATE.prop.default}), text="", icon="ADD").draw(buttons, context, addon)
            Button(bpy.ops.object.light_linking_unlink_from_collection, text="", icon="REMOVE").draw(buttons, context, addon)
            Button(OperatorCall(light_linking_unlink, {"collection": link.prop.identifier})).draw(buttons, context, addon)


# --- [OPERATIONS] -----------------------------------------------------------------------


@Operator.of(Unlinking)
def light_linking_unlink(call: Call[Unlinking]) -> Outcome[OperatorResult]:
    """Unlinks selected objects other than the active emitter from its light or shadow linking set."""

    def unlink(layer: bpy.types.ViewLayer, emitter: bpy.types.Object) -> Outcome[OperatorResult]:
        link = next(link for link in LINK_SETS if link.prop.identifier == call.properties.collection)
        return (
            struct_at(emitter.light_linking, link.path, bpy.types.Collection)
            .map(lambda collection: relinked(collection, selected, linked=False).map(lambda changes: Finished() if changes else Cancelled(reason=f"No selected object is in {collection.name}")))
            .default_value(Ok(Cancelled(reason=f"{emitter.name} holds no {link.prop.name}")))
            if (selected := tuple(item for item in layer.objects.selected if item != emitter))
            else Ok(Cancelled(reason="No object besides emitter is selected"))
        )

    return context_member(call.context, bpy.types.ViewLayer).bind(lambda layer: active_object(layer).bind(lambda emitter: unlink(layer, emitter)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightLinks"]
