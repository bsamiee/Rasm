"""New nodes, groups and group nodes, and the tree a data-block or group node holds."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import Final, overload

import bpy
from expression import Error, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.datablocks.animation import copy_animation
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id, copy_id
from rasm.datablocks.ids.references import embedded_ids
from rasm.datablocks.rna.structs import owning_id, rna_definition, struct_at
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, Fault, Outcome, present, Reason, typed
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

BUILT_TREES: Final = (bpy.types.ShaderNodeTree, bpy.types.GeometryNodeTree, bpy.types.CompositorNodeTree)
COUNTERPARTS: Final = (
    (bpy.types.ShaderNodeSeparateColor, bpy.types.FunctionNodeSeparateColor, bpy.types.CompositorNodeSeparateColor),
    (bpy.types.ShaderNodeCombineColor, bpy.types.FunctionNodeCombineColor, bpy.types.CompositorNodeCombineColor),
    (bpy.types.ShaderNodeGroup, bpy.types.GeometryNodeGroup, bpy.types.CompositorNodeGroup),
    (bpy.types.ShaderNodeTexImage, bpy.types.GeometryNodeImageTexture, bpy.types.CompositorNodeImage),
)
"""Nodes that have a class of their own in each of those trees, in their order. Every other node one tree shares with another has one class for both."""

TREES: Final[Mapping[type[bpy.types.Node], type[bpy.types.NodeTree]]] = MappingProxyType({
    bpy.types.CompositorNode: bpy.types.CompositorNodeTree,
    bpy.types.ShaderNode: bpy.types.ShaderNodeTree,
    bpy.types.TextureNode: bpy.types.TextureNodeTree,
})

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]


def tree_class(kind: type[bpy.types.Node]) -> type[bpy.types.NodeTree]:
    """Returns a tree class that takes a node class, geometry trees taking function nodes and those of no tree of their own."""
    return next((tree for base, tree in TREES.items() if issubclass(kind, base)), bpy.types.GeometryNodeTree)


def node_class(tree: type[bpy.types.NodeTree], kind: type[bpy.types.Node]) -> Outcome[type[bpy.types.Node]]:
    """Returns the class a tree builds for a node class of any of them, a fault for a tree expressions have no nodes for."""
    if tree not in BUILT_TREES:
        return Error(Fault.of(Reason.OUTSIDE, "tree", tree.__name__, member=", ".join(each.__name__ for each in BUILT_TREES)))
    return Ok(next((kinds[BUILT_TREES.index(tree)] for kinds in COUNTERPARTS if kind in kinds), kind))


def new_node[N: bpy.types.Node](tree: bpy.types.NodeTree, kind: type[N]) -> Outcome[N]:
    """Adds a node of a class, `refused` fault for one the tree or the build lacks."""
    identifier = rna_definition(kind).identifier

    def narrowed(built: bpy.types.Node) -> Outcome[N]:
        match built:
            case kind():
                return Ok(built)
            case _:
                replaced = built.bl_idname
                tree.nodes.remove(built)
                return Error(Fault.of(Reason.OUTSIDE, tree.nodes, replaced, member=identifier))

    return catch(tree.nodes.new, exception=RuntimeError)(identifier).map_error(partial(Fault.of, BlenderReason.REFUSED, tree.nodes)).bind(narrowed)


def remove_item(tree: bpy.types.NodeTree, item: bpy.types.Node | bpy.types.NodeLink, /) -> Outcome[None]:
    """Removes a node or link through its owning collection."""
    remove = partial(tree.links.remove, item) if isinstance(item, bpy.types.NodeLink) else partial(tree.nodes.remove, item)
    return catch(remove, exception=RuntimeError)().map_error(partial(Fault.of, BlenderReason.REFUSED, tree))


def new_group_node(tree: bpy.types.NodeTree, group: bpy.types.NodeTree, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Node]:
    """Adds a group node of the class a tree builds, using a definition."""
    with ExitStack() as rollback:
        made = remove_on_exit(rollback, tree.nodes.remove, node_class(type(tree), bpy.types.ShaderNodeGroup).bind(partial(new_node, tree)))
        return commit(made.bind(lambda node: set_group_tree(node, group).map(lambda _: node)), rollback, scope)


def set_group_tree(node: bpy.types.Node, group: bpy.types.NodeTree) -> Outcome[None]:
    """Points a group node at a definition, keeping its prior one when Blender refuses."""
    previous = group_tree(node)

    def attached(_: object, /) -> Outcome[None]:
        actual = group_tree(node)
        if actual == Some(group):
            return Ok(None)
        refused = Error(Fault.of(BlenderReason.REFUSED, node, member=("node_tree", group.name)))
        return refused if actual == previous else accumulated((refused, write(node, {"node_tree": previous.to_optional()}))).map(lambda _: None)

    return write(node, {"node_tree": group}).bind(attached)


def group_tree(node: bpy.types.Node, /) -> Option[bpy.types.NodeTree]:
    """Returns the tree a group node points at, Nothing for any other node or an empty group node."""
    return struct_at(node, "node_tree", bpy.types.NodeTree)


def active_output(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeGroupOutput]:
    """Returns active Group Output node."""
    return present(tree.nodes, bpy.types.NodeGroupOutput, next((node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput) and node.is_active_output), None))


def select_node(node: bpy.types.Node, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Node]:
    """Selects a node alone and makes it the active one, as adding it by hand does."""

    def chosen(tree: bpy.types.NodeTree, /) -> bpy.types.Node:
        prior, active = tuple((other, other.select) for other in tree.nodes), tree.nodes.active

        def restore() -> None:
            seq.iter(lambda row: setattr(row[0], "select", row[1]))(prior)
            tree.nodes.active = active

        if scope is not None:
            scope.callback(restore)
        seq.iter(lambda row: setattr(row[0], "select", row[0] == node))(prior)
        tree.nodes.active = node
        return node

    return present(node, bpy.types.NodeTree, owning_id(node, bpy.types.NodeTree).map(chosen))


# --- [TREES]


@overload
def tree_of(holder: bpy.types.Material | bpy.types.World | bpy.types.Light) -> Outcome[bpy.types.ShaderNodeTree]: ...


@overload
def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]: ...


def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]:
    """Returns group itself or embedded tree, `absent` fault for holder without one."""
    return present(holder, bpy.types.NodeTree, holder if isinstance(holder, bpy.types.NodeTree) else next(embedded_ids(holder, bpy.types.NodeTree), None))


def emptied[T: bpy.types.ID](holder: T) -> Outcome[T]:
    """Removes every node of holder tree, returning holder."""
    return tree_of(holder).map(lambda tree: tree.nodes.clear()).map(lambda _: holder)


def new_group[T: bpy.types.NodeTree](kind: type[T], name: str, /) -> Outcome[T]:
    """Creates an empty node group of a built-in or registered tree class, `refused` fault for a class Blender does not know."""
    made = catch(bpy.data.node_groups.new, exception=TypeError)(name, rna_definition(kind).identifier)  # ty: ignore[invalid-argument-type]
    return made.map_error(partial(Fault.of, BlenderReason.REFUSED, bpy.data.node_groups)).bind(partial(typed, kind, name))


def copy_tree[T: bpy.types.NodeTree](tree: T, /, *, scope: ExitStack | None = None) -> Outcome[T]:
    """Copies a node tree with keyframes and drivers of its own. Blender leaves a copy on the action of the first tree, and a node removed from either takes its keyframes from both."""
    return build_id(copy_id(tree), lambda copy: copy_animation(tree, copy).map(lambda _: copy), scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["active_output", "copy_tree", "emptied", "group_tree", "new_group", "new_group_node", "new_node", "remove_item", "select_node", "set_group_tree", "tree_of"]
