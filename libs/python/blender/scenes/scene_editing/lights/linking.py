"""Choose light receivers and shadow blockers with Blender's native collection editor."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import reduce
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import choices
from rasm.datablocks.rna.paths import root_in, rooted, struct_at
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import realized, RowDraw
from rasm.editors.layout.widgets import LightLinking
from rasm.records.faults import Outcome
from rasm.scene_editing.objects.collections import collection_entries, created, relinked
from rasm.scene_editing.objects.selection import active_object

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
    """Receiver and blocker sets using native `LightLinking` rows, stock link operators, and one unlink operator."""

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

        return realized(
            tuple(
                LightLinking(
                    target=Member(root=bpy.types.ObjectLightLinking, path=link.path, reach=Some(reach)),
                    controls=(
                        OperatorButton(target=Placement(LINKERS[link], {LINK_STATE.prop.identifier: LINK_STATE.prop.default}), keywords={"icon": "ADD", "text": ""}),
                        OperatorButton(target=Placement(bpy.ops.object.light_linking_unlink_from_collection), keywords={"icon": "REMOVE", "text": ""}),
                        OperatorButton(target=Placement(light_linking_unlink, {"collection": link.prop.identifier})),
                    ),
                )
                for link in self.sets
            ),
            identity,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def linked(
    emitter: bpy.types.Object,
    link: Descriptor,
    members: tuple[bpy.types.Object | bpy.types.Collection, ...],
    owner: bpy.types.Object,
    identity: Identity,
    /,
    *,
    state: str = LINK_STATE.prop.default,
    replace: bool = False,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Collection]:
    """Writes object or collection link states without requiring an editor or selection."""
    slot, ownership = emitter.light_linking, LightLinks.sets[link]
    origin, wanted = Some(owner), dict.fromkeys(members)

    def write(descriptor: Descriptor, target: bpy.types.ObjectLightLinking | bpy.types.CollectionLightLinking, value: str | bpy.types.Collection, /) -> Outcome[None]:
        return descriptor.write(target, value).map(lambda prior: prior.map(lambda before: rollback.callback(setattr, target, descriptor.prop.identifier, before))).map(lambda _: None)

    def configured(collection: bpy.types.Collection) -> Outcome[bpy.types.Collection]:
        replace_owned = replace and ownership.marked(identity.manifest.id, collection).filter(lambda mark: mark.of == origin).is_some()
        stale = tuple(item for item in collection_entries(collection) if item not in wanted) if replace_owned else ()

        def set_states(_: tuple[bpy.types.Object | bpy.types.Collection, ...]) -> Outcome[None]:
            entries = collection_entries(collection)
            return reduce(lambda done, item: done.bind(lambda _: write(LINK_STATE, entries[item].light_linking, state)), wanted, Ok(None))

        return (
            relinked(collection, stale, linked=False, scope=Some(rollback))
            .bind(lambda _: relinked(collection, tuple(wanted), linked=True, scope=Some(rollback)))
            .bind(set_states)
            .bind(lambda _: write(link, slot, collection))
            .map(lambda _: collection)
        )

    with ExitStack() as rollback:
        collection = (
            struct_at(slot, link.path, bpy.types.Collection)
            .map(Ok)
            .default_with(lambda: ownership.made(identity.manifest.id, lambda: created(NOTHING, f"{owner.name} {link.prop.name}"), of=origin, scope=Some(rollback)))
        )
        return retained(collection.bind(configured), rollback, scope)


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
