"""Object and data-linked material slots on Blender geometry."""

from collections.abc import Iterable
from contextlib import ExitStack
from typing import Final

import bpy
from expression import Error, Ok

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.conditions import Present
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import write
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.transactions import unwrap

# --- [VALUES] ---------------------------------------------------------------------------

ACTIVE_OBJECT: Final = Present(descriptor=Descriptor.of(bpy.types.ViewLayer, "objects.active", bpy.types.PointerProperty))

# --- [OPERATIONS] -----------------------------------------------------------------------


def assign_material(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, /, *, slots: Iterable[int] | None = None) -> Outcome[None]:
    """Puts a material in the active slot of one object, or in those chosen, copying shared geometry only to create its first slot."""
    data = receiver.data
    if data is None:
        return Error(Fault.of(Reason.ABSENT, receiver, member="material_slots"))
    shared = data.users > 1 or data.library is not None
    if receiver.material_slots:
        chosen = tuple(receiver.material_slots[index] for index in ((receiver.active_material_index or 0,) if slots is None else slots))
        placed = (write(slot, {"link": "OBJECT" if shared else slot.link, "material": material}, scope=scope).map(lambda _: None) for slot in chosen if slot.material != material)
        return completed(placed).map(lambda _: None)

    def opened(collection: Descriptor[bpy.types.CollectionProperty], /) -> Outcome[None]:
        def added(owner: bpy.types.ID, /) -> None:
            unwrap(write(receiver, {"data": owner}, scope=scope))
            held: bpy.types.IDMaterials = getattr(owner, collection.prop.identifier)
            held.append(material)
            scope.callback(held.pop)

        source = build_id(copy_id(data), Ok, scope) if shared else Ok(data)
        return source.bind(lambda owner: bpy_call(receiver, added, owner))

    return Descriptor.resolve(data, "materials", bpy.types.CollectionProperty).bind(opened)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ACTIVE_OBJECT", "assign_material"]
