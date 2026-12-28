"""Which objects a light reaches and which block its shadows, by Blender's light linking collections."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, Some

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.objects.collections import collection_entries, created, relinked
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.writes import edited
from rasm.records.faults import completed, Outcome
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

LINK_STATE: Final = Descriptor.of(bpy.types.CollectionLightLinking, ("link_state",), bpy.types.EnumProperty)
RECEIVERS: Final = Descriptor(root=bpy.types.ObjectLightLinking, prop=bpy.types.ObjectLightLinking.bl_rna.properties["receiver_collection"])
BLOCKERS: Final = Descriptor(root=bpy.types.ObjectLightLinking, prop=bpy.types.ObjectLightLinking.bl_rna.properties["blocker_collection"])
LINK_SETS: Final[Mapping[Descriptor, Ownership[bpy.types.Collection]]] = MappingProxyType({
    link: Ownership(kind=bpy.types.Collection, key=link.prop.identifier, persistence=Persistence.USED) for link in (RECEIVERS, BLOCKERS)
})

# --- [TYPES] ----------------------------------------------------------------------------

type Linked = bpy.types.Object | bpy.types.Collection

# --- [OPERATIONS] -----------------------------------------------------------------------


def link_light(
    light: bpy.types.Object,
    link: Descriptor,
    members: Iterable[Linked] | Mapping[Linked, str],
    owner: bpy.types.Object,
    namespace: str,
    /,
    *,
    replace: bool = False,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Collection]:
    """Limits a light, or its shadows, to some objects.

    Args:
        light: Object that emits, a lamp or a mesh.
        link: `RECEIVERS` for what it lights, `BLOCKERS` for what casts its shadows.
        members: Objects and collections, included unless each states `INCLUDE` or `EXCLUDE` for itself.
        owner: Object the collection is made for. Lights of one owner share it.
        namespace: Name the collection is stored under.
        replace: Whether members of the owner's collection that are not named leave it.
        scope: Takes the change back when it closes.

    Returns:
        Collection the light holds, the one it already had included.
    """
    slot, ownership, source = light.light_linking, LINK_SETS[link], Some(owner)
    states = dict(members) if isinstance(members, Mapping) else dict.fromkeys(members, LINK_STATE.prop.default)

    def fill(collection: bpy.types.Collection) -> Outcome[bpy.types.Collection]:
        mine = ownership.tag(namespace, collection).filter(lambda tag: tag.source == source).is_some()
        stale = tuple(item for item in collection_entries(collection) if item not in states) if replace and mine else ()

        def set_states() -> Outcome[tuple[None, ...]]:
            entries = collection_entries(collection)
            return completed(edited(rollback, entries[item].light_linking, {LINK_STATE.prop.identifier: state}) for item, state in states.items())

        return (
            relinked(collection, stale, linked=False, scope=Some(rollback))
            .bind(lambda _: relinked(collection, tuple(states), linked=True, scope=Some(rollback)))
            .bind(lambda _: set_states())
            .bind(lambda _: edited(rollback, slot, {link.prop.identifier: collection}))
            .map(lambda _: collection)
        )

    with ExitStack() as rollback:
        collection = (
            struct_at(slot, link.path, bpy.types.Collection)
            .map(Ok)
            .default_with(lambda: ownership.acquire(namespace, lambda: created(NOTHING, f"{owner.name} {link.prop.name}"), source=source, scope=Some(rollback)))
        )
        return commit(collection.bind(fill), rollback, scope)


def unlink_light(light: bpy.types.Object, link: Descriptor, owner: bpy.types.Object, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Lets a light reach everything again where the owner's collection limits it. A collection a person chose stays."""
    slot = light.light_linking
    mine = struct_at(slot, link.path, bpy.types.Collection).bind(lambda held: LINK_SETS[link].tag(namespace, held)).filter(lambda tag: tag.source == Some(owner))
    with ExitStack() as rollback:
        return commit(edited(rollback, slot, {link.prop.identifier: None}) if mine.is_some() else Ok(None), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BLOCKERS", "LINK_SETS", "LINK_STATE", "RECEIVERS", "link_light", "unlink_light"]
