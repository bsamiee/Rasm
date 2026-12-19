"""Light and shadow linking sets over native Blender 5.4 `UILayout.template_light_linking_collection`."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import Outcome

from ...commands.native import called
from ...commands.operators import Answer, Call, Done, Operator, Unchanged
from ...commands.placements import Placement
from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.descriptors import Descriptor
from ...data.rna.enums import choices
from ...data.rna.paths import root_in, rooted, Struct, struct_at
from ...ui.layout.rows import operator_button, OperatorButton, realized, RowDraw
from ..collections import created, relinked
from ..objects import active_object

# --- [CONSTANTS] ------------------------------------------------------------------------

LINK_STATE: Final = Descriptor.of(bpy.types.CollectionLightLinking, ("link_state",), bpy.types.EnumProperty)
RECEIVERS: Final = Descriptor(root=bpy.types.ObjectLightLinking, prop=bpy.types.ObjectLightLinking.bl_rna.properties["receiver_collection"])
LINKERS: Final = MappingProxyType({
    RECEIVERS: bpy.ops.object.light_linking_receivers_link,
    Descriptor(root=bpy.types.ObjectLightLinking, prop=bpy.types.ObjectLightLinking.bl_rna.properties["blocker_collection"]): bpy.ops.object.light_linking_blockers_link,
})
NAMED: Final = MappingProxyType({link.prop.identifier: link for link in LINKERS})

# --- [MODELS] ---------------------------------------------------------------------------


class Unlinking(bpy.types.PropertyGroup):
    """Linking set the selected objects leave."""

    collection: Annotated[
        str, bpy.props.EnumProperty(name="Set", description="Light or shadow linking set", items=choices((link.prop.identifier, link.prop.name, link.prop.description) for link in LINKERS))
    ]


class LightLinks(msgspec.Struct, frozen=True, kw_only=True):
    """Receiver and blocker sets using native Blender 5.4 `LightLinking` rows, stock link operators, and one unlink operator."""

    sets: ClassVar[Mapping[Descriptor, Ownership[bpy.types.Collection]]] = MappingProxyType({
        link: Ownership(kind=bpy.types.Collection, key=link.prop.identifier, saved=Saved.USED) for link in LINKERS
    })

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns set ownerships and the unlink operator."""
        return *self.sets.values(), light_linking_unlink

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Returns each set's native 5.4 linking collection widget inside a shared row with its stock link and unlink buttons."""

        def reach(context: bpy.types.Context) -> Option[bpy.types.ObjectLightLinking]:
            return root_in(bpy.types.ViewLayer, context).bind(lambda layer: option.of_optional(layer.objects.active)).map(lambda item: item.light_linking)

        def linking(link: Descriptor) -> RowDraw:
            link_btn = Placement(LINKERS[link], {LINK_STATE.prop.identifier: "INCLUDE"})
            unlink_btn = Placement(bpy.ops.object.light_linking_unlink_from_collection)

            def draw_set(layout: bpy.types.UILayout, _holder: Struct, context: bpy.types.Context) -> None:
                match reach(context):
                    case Some(light_linking):
                        row = layout.row()
                        row.column().template_light_linking_collection(row, light_linking, link.prop.identifier)
                        controls = row.column(align=True)
                        identity.telemetry.faulted(operator_button(controls, identity, link_btn, {"icon": "ADD", "text": ""}))
                        identity.telemetry.faulted(operator_button(controls, identity, unlink_btn, {"icon": "REMOVE", "text": ""}))
                    case _:
                        return

            return draw_set

        unlinks = tuple(OperatorButton(target=Placement(light_linking_unlink, {"collection": link.prop.identifier})) for link in self.sets)
        return realized((*(linking(link) for link in self.sets), *unlinks), identity)


# --- [OPERATIONS] -----------------------------------------------------------------------


def linked(
    emitter: bpy.types.Object, link: Descriptor, members: tuple[bpy.types.Object, ...], state: str, owner: bpy.types.Object, context: bpy.types.Context, identity: Identity
) -> Outcome[bpy.types.Collection]:
    """Links objects into an emitter set at a state through the set's stock link operator.

    The set is the collection in the emitter's link slot, an owned one created for an empty slot.

    Args:
        emitter: Object with set receiving members.
        link: Receiver or blocker member of `ObjectLightLinking`.
        members: Objects to link.
        state: `link_state` identifier.
        owner: Object an owned collection serves, emitter or rig target.
        context: Context the stock operator runs under with the emitter active and the objects selected.
        identity: Identity marking an owned collection.

    Returns:
        Set collection, or faults of the slot collection and the operator call.
    """
    return (
        struct_at(emitter.light_linking, link.path, bpy.types.Collection)
        .map(Ok)
        .default_with(
            lambda: LightLinks.sets[link].made(
                identity, lambda: created(NOTHING, f"{owner.name} {link.prop.name}"), of=Some(owner), filled=lambda held: link.write(emitter.light_linking, held).map(lambda _: held)
            )
        )
        .bind(lambda held: called(LINKERS[link], {LINK_STATE.prop.identifier: state}, override=Some(context.temp_override(active_object=emitter, selected_objects=list(members)))).map(lambda _: held))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Unlinking)
def light_linking_unlink(call: Call[Unlinking]) -> Outcome[Answer]:
    """Unlinks selected objects other than the active emitter from its light or shadow linking set."""

    def unlinked(layer: bpy.types.ViewLayer, emitter: bpy.types.Object) -> Outcome[Answer]:
        link = NAMED[call.properties.collection]
        return (
            struct_at(emitter.light_linking, link.path, bpy.types.Collection)
            .map(lambda collection: relinked(collection, selected, linked=False).map(lambda changes: Done() if changes else Unchanged(reason=f"No selected object is in {collection.name}")))
            .default_value(Ok(Unchanged(reason=f"{emitter.name} holds no {link.prop.name}")))
            if (selected := tuple(item for item in layer.objects.selected if item != emitter))
            else Ok(Unchanged(reason="No object besides emitter is selected"))
        )

    return rooted(bpy.types.ViewLayer, call.context).bind(lambda layer: active_object(layer).bind(lambda emitter: unlinked(layer, emitter)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LINK_STATE", "RECEIVERS", "LightLinks", "Unlinking", "light_linking_unlink", "linked"]
