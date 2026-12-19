"""Light and shadow linking sets over native Blender 5.4 `UILayout.template_light_linking_collection`."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import reduce
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import Outcome

from ...commands.operators import Answer, Call, Done, Operator, Unchanged
from ...commands.placements import Placement
from ...data.ids.ownership import Ownership, retained, Saved
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.descriptors import Descriptor
from ...data.rna.enums import choices
from ...data.rna.paths import root_in, rooted, struct_at
from ...ui.layout.members import Member
from ...ui.layout.rows import OperatorButton, realized, RowDraw
from ...ui.layout.widgets import LightLinking
from ..collections import collection_entries, created, relinked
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
) -> Outcome[bpy.types.Collection]:
    """Writes object or collection link states without requiring an editor or selection."""
    slot = emitter.light_linking
    ownership = LightLinks.sets[link]

    def configured(collection: bpy.types.Collection) -> Outcome[bpy.types.Collection]:
        wanted = frozenset(members)
        managed = ownership.marked(identity, collection).filter(lambda mark: mark.of == Some(owner))
        stale = tuple(item for item in collection_entries(collection) if item not in wanted) if replace and managed.is_some() else ()
        with ExitStack() as rollback:

            def set_states() -> Outcome[None]:
                entries = collection_entries(collection)
                settings = tuple(entries[item].light_linking for item in dict.fromkeys(members))

                def write(settings: bpy.types.CollectionLightLinking) -> Outcome[None]:
                    return (
                        LINK_STATE
                        .write(settings, state)
                        .map(lambda previous: previous.map(lambda before: rollback.callback(setattr, settings, LINK_STATE.prop.identifier, before)))
                        .map(lambda _: None)
                    )

                return reduce(lambda done, settings: done.bind(lambda _: write(settings)), settings, Ok(None))

            return retained(
                relinked(collection, stale, linked=False, scope=Some(rollback))
                .bind(lambda _: relinked(collection, members, linked=True, scope=Some(rollback)))
                .bind(lambda _: set_states())
                .bind(lambda _: link.write(slot, collection))
                .map(lambda _: collection),
                rollback,
            )

    return (
        struct_at(slot, link.path, bpy.types.Collection)
        .map(configured)
        .default_with(lambda: ownership.made(identity, lambda: created(NOTHING, f"{owner.name} {link.prop.name}"), of=Some(owner), filled=configured))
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
