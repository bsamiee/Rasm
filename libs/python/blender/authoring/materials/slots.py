"""Object and data-linked material slots on Blender geometry, and materials its modifiers put there."""

from collections.abc import Iterable
from contextlib import ExitStack
from typing import Annotated

import bpy
from expression import Error, Ok

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.groups.definitions import node_group
from rasm.records.faults import completed, Fault, Outcome, present, Reason
from rasm.records.transactions import unwrap

# --- [OPERATIONS] -----------------------------------------------------------------------


def active_material(context: bpy.types.Context, /) -> Outcome[bpy.types.Material]:
    """The material shown in the editor or worn by the active object."""
    shown, item = getattr(context, "material", None), context.active_object
    return present(context, "active material", shown if isinstance(shown, bpy.types.Material) else None if item is None else item.active_material)


def assign_material(scope: ExitStack, receiver: bpy.types.Object, material: bpy.types.Material, /, *, slots: Iterable[int] | None = None) -> Outcome[None]:
    """Puts a material in the active slot of one object, or in those chosen. An object without a slot gets one, on a copy of geometry that another file holds."""

    def opened(data: bpy.types.ID, /) -> Outcome[None]:
        def added(owner: bpy.types.ID, collection: Descriptor[bpy.types.CollectionProperty], /) -> None:
            unwrap(write(receiver, {"data": owner}, scope=scope))
            held: bpy.types.IDMaterials = getattr(owner, collection.prop.identifier)
            held.append(None)
            scope.callback(held.pop)

        found = Descriptor.resolve(data, "materials", bpy.types.CollectionProperty)
        return found.bind(lambda collection: (Ok(data) if data.library is None else build_id(copy_id(data), Ok, scope)).bind(lambda owner: bpy_call(receiver, added, owner, collection)))

    def placed(_: None, /) -> Outcome[None]:
        data, chosen = receiver.data, (receiver.active_material_index or 0,) if slots is None else slots
        shared = data is not None and (data.users > 1 or data.library is not None)
        worn = (receiver.material_slots[index] for index in chosen)
        return completed(write(slot, {"link": "OBJECT" if shared else slot.link, "material": material}, scope=scope) for slot in worn if slot.material != material).map(lambda _: None)

    return wearer(receiver).bind(lambda _: Ok(None) if receiver.material_slots else present(receiver, "material_slots", receiver.data).bind(opened)).bind(placed)


def wearer(receiver: bpy.types.Object, /) -> Outcome[bpy.types.Object]:
    """An object that keeps the material it is given, or a fault for one linked from a file, which Blender reads from there again."""
    return Ok(receiver) if receiver.library is None else Error(Fault.of(Reason.UNMET, receiver, "What it wears stands in the file it is linked from", member="a library override"))


@node_group(bpy.types.GeometryNodeTree, members={"is_modifier": True})
def _exchanged(
    geometry: Annotated[Expr, bpy.types.NodeSocketGeometry], old: Annotated[Expr, bpy.types.NodeSocketMaterial], new: Annotated[Expr, bpy.types.NodeSocketMaterial]
) -> Annotated[Expr, bpy.types.NodeSocketGeometry]:
    return Expr.of(bpy.types.GeometryNodeReplaceMaterial, geometry, old, new, socket_type=bpy.types.NodeSocketGeometry)


def replace_material(scope: ExitStack, receiver: bpy.types.Object, old: bpy.types.Material, new: bpy.types.Material, namespace: str, /) -> Outcome[None]:
    """Shows a material in place of one that a modifier puts on an object, which has no slot for it, through a modifier behind that one."""
    return attach_modifier(_exchanged.group, receiver, namespace, {"old": old, "new": new}, name=new.name, scope=scope).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["assign_material"]
