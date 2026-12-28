"""Native node and node-tree creation, ownership, and lookup."""

from collections.abc import Mapping
from functools import partial
from types import MappingProxyType
from typing import Final, Literal, overload

import bpy
from expression import Error, Ok, Option, option, Some
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import embedded_ids
from rasm.datablocks.rna.structs import rna_definition, struct_at
from rasm.datablocks.rna.writes import written
from rasm.records.faults import accumulated, converted_value, Fault, Outcome, Reason, typed

# --- [VALUES] ---------------------------------------------------------------------------

NATIVE_NODES: Final[Mapping[type[bpy.types.NodeTree], Mapping[type[bpy.types.Node], type[bpy.types.Node]]]] = MappingProxyType({
    bpy.types.ShaderNodeTree: MappingProxyType(dict[type[bpy.types.Node], type[bpy.types.Node]]()),
    bpy.types.CompositorNodeTree: MappingProxyType({
        bpy.types.ShaderNodeSeparateColor: bpy.types.CompositorNodeSeparateColor,
        bpy.types.ShaderNodeCombineColor: bpy.types.CompositorNodeCombineColor,
        bpy.types.ShaderNodeGroup: bpy.types.CompositorNodeGroup,
    }),
    bpy.types.GeometryNodeTree: MappingProxyType({
        bpy.types.ShaderNodeSeparateColor: bpy.types.FunctionNodeSeparateColor,
        bpy.types.ShaderNodeCombineColor: bpy.types.FunctionNodeCombineColor,
        bpy.types.ShaderNodeGroup: bpy.types.GeometryNodeGroup,
    }),
})

OUTPUT_NODES: Final[tuple[type[bpy.types.Node], ...]] = (bpy.types.ShaderNodeOutputMaterial, bpy.types.ShaderNodeOutputWorld, bpy.types.ShaderNodeOutputLight, bpy.types.NodeGroupOutput)

# --- [TYPES] ----------------------------------------------------------------------------

type Holder = bpy.types.NodeTree | bpy.types.Material | bpy.types.World | bpy.types.Light

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NODES]


def native(tree: type[bpy.types.NodeTree], kind: type[bpy.types.Node]) -> Outcome[type[bpy.types.Node]]:
    """Returns the class a `tree` builds for a shader-tree node class, refusal fault for an unsupported tree."""
    return (
        option
        .of_optional(NATIVE_NODES.get(tree))
        .map(lambda table: table.get(kind, kind))
        .to_result_with(lambda: Fault.of(Reason.OUTSIDE, "tree", tree.__name__, member=", ".join(each.__name__ for each in NATIVE_NODES)))
    )


def created[N: bpy.types.Node](tree: bpy.types.NodeTree, kind: type[N]) -> Outcome[N]:
    """Adds node by its registered RNA identifier."""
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


def removed(tree: bpy.types.NodeTree, item: bpy.types.Node | bpy.types.NodeLink, /) -> Outcome[None]:
    """Removes a node or link through its owning collection."""
    match item:
        case bpy.types.NodeLink():
            result = catch(tree.links.remove, exception=RuntimeError)(item)
        case _:
            result = catch(tree.nodes.remove, exception=RuntimeError)(item)
    return result.map_error(partial(Fault.of, BlenderReason.REFUSED, tree))


def group_set(node: bpy.types.Node, group: bpy.types.NodeTree) -> Outcome[None]:
    """Attach a native group definition and preserve any prior attachment on refusal."""
    previous = group_tree(node)

    def attached(_: object, /) -> Outcome[None]:
        actual = group_tree(node)
        if actual == Some(group):
            return Ok(None)
        refused = Error(Fault.of(BlenderReason.REFUSED, node, member=("node_tree", group.name)))
        return refused if actual == previous else accumulated((refused, written(node, ("node_tree",), previous.to_optional()))).map(lambda _: None)

    return written(node, ("node_tree",), group).bind(attached)


def group_tree(node: bpy.types.Node, /) -> Option[bpy.types.NodeTree]:
    """Returns the tree a group node points at, Nothing for any other node or an empty group node."""
    return struct_at(node, ("node_tree",), bpy.types.NodeTree)


def active_output(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeGroupOutput]:
    """Returns active Group Output node."""
    return option.of_optional(next((node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput) and node.is_active_output), None)).to_result_with(
        partial(Fault.of, Reason.ABSENT, tree.nodes, member=bpy.types.NodeGroupOutput)
    )


# --- [TREES]


@overload
def tree_of(holder: bpy.types.Material | bpy.types.World | bpy.types.Light) -> Outcome[bpy.types.ShaderNodeTree]: ...


@overload
def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]: ...


def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]:
    """Returns group itself or embedded tree, `absent` fault for holder without one."""
    return option.of_optional(holder if isinstance(holder, bpy.types.NodeTree) else next(embedded_ids(holder, bpy.types.NodeTree), None)).to_result_with(
        lambda: Fault.of(Reason.ABSENT, holder, member=bpy.types.NodeTree)
    )


def emptied[T: bpy.types.ID](holder: T) -> Outcome[T]:
    """Removes every node of holder tree, returning holder."""
    return tree_of(holder).map(lambda tree: tree.nodes.clear()).map(lambda _: holder)


def new_group[T: bpy.types.NodeTree](kind: type[T], name: str, /) -> Outcome[T]:
    """Creates empty node group of a tree class, `refused` fault for a class the host refuses."""
    refused = partial(Fault.of, BlenderReason.REFUSED, bpy.data.node_groups)
    identifier = rna_definition(kind).identifier
    return (
        converted_value(identifier, Literal["GeometryNodeTree", "CompositorNodeTree", "ShaderNodeTree", "TextureNodeTree"], bpy.data.node_groups)
        .map_error(lambda _: refused(identifier))
        .bind(lambda tree_type: catch(bpy.data.node_groups.new, exception=TypeError)(name, tree_type).map_error(refused))
        .bind(partial(typed, kind, name))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OUTPUT_NODES", "Holder", "active_output", "created", "emptied", "group_set", "group_tree", "native", "new_group", "removed", "tree_of"]
