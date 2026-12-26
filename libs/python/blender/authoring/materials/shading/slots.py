"""Object and data-linked material slots on Blender geometry."""

from contextlib import ExitStack
from typing import Final

import bpy
from expression import Error, Ok, Some

from rasm.datablocks.errors import attempt
from rasm.datablocks.ids.blocks import copied_block, kept_block
from rasm.datablocks.rna.conditions import Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.snapshots.restoration import temporary
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_OBJECT: Final = Present(descriptor=Descriptor.of(bpy.types.ViewLayer, ("objects", "active"), bpy.types.PointerProperty))

# --- [OPERATIONS] -----------------------------------------------------------------------


def assign_material(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, /) -> Outcome[None]:
    """Replaces the active slot on one object, copying shared geometry only to create its first slot."""
    data = receiver.data
    if receiver.active_material == material:
        return Ok(None)
    if data is None:
        return Error(Fault.of(Reason.ABSENT, receiver, member="material_slots"))
    shared = data.users > 1 or data.library is not None
    if receiver.material_slots and (index := receiver.active_material_index) is not None:
        slot = receiver.material_slots[index]
        return attempt(receiver, temporary, scope, slot, link="OBJECT" if shared else slot.link, material=material)

    def opened(collection: Descriptor[bpy.types.CollectionProperty], /) -> Outcome[None]:
        def added(owner: bpy.types.ID, /) -> None:
            temporary(scope, receiver, data=owner)
            slots: bpy.types.IDMaterials = getattr(owner, collection.prop.identifier)
            slots.append(material)
            scope.callback(slots.pop)

        source = kept_block(copied_block(data), Ok, Some(scope)) if shared else Ok(data)
        return source.bind(lambda owner: attempt(receiver, added, owner))

    return Descriptor.resolve(data, ("materials",), bpy.types.CollectionProperty).bind(opened)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACTIVE_OBJECT", "assign_material"]
