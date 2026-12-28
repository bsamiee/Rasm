"""One surface shown on an object through a material of its own, for cards and lights made of a mesh."""

from contextlib import ExitStack
from functools import partial

import bpy
from expression import NOTHING, Option, Some
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Ownership
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.objects.state import ObjectState
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.groups.graphs import Graph
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import combined, Fault, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def show_surface(item: bpy.types.Object, surface: Input, ownership: Ownership[bpy.types.Material], namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Material]:
    """Shows one surface on an object, in the material a namespace owns for that object.

    Args:
        item: Object with room for materials, such as a mesh.
        surface: Shader the material ends in.
        ownership: Purpose the material is found by again.
        namespace: Name the material and its nodes are stored under.
        scope: Takes the change back when it closes.

    Returns:
        Material the object now shows.
    """
    output = Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", surface),), members={"is_active_output": True})

    def new_material() -> Outcome[bpy.types.Material]:
        return build_id(catch(bpy.data.materials.new, exception=RuntimeError)(item.name).map_error(partial(Fault.of, BlenderReason.REFUSED, item.name)), emptied)

    def paint(material: bpy.types.Material) -> Outcome[bpy.types.Material]:
        return combined(Graph.of(bpy.types.ShaderNodeTree, output), tree_of(material)).bind(lambda graph, tree: reconcile_tree(graph, tree, namespace, scope=scope)).map(lambda _: material)

    return ownership.acquire(namespace, new_material, source=Some(item), filled=paint, scope=scope).bind(
        lambda material: ObjectState(material_slots=Some((Snapshot.of(bpy.types.MaterialSlot, {("material",): IdName.of(material)}),))).apply(item).map(lambda _: material)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["show_surface"]
