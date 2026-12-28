"""Install Geometry Nodes modifiers and run tools."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Option, Some
from expression.extra.result import catch
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.keys import KeyedTree

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.values import Scalar, Value
from rasm.datablocks.rna.writes import written
from rasm.records.faults import Fault, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------


def attach_modifier(
    group: NodeGroup | bpy.types.GeometryNodeTree,
    owner: bpy.types.Object,
    namespace: str,
    inputs: Mapping[Identifier, Value | bpy.types.ID | EditorSettings] = MappingProxyType({}),
    /,
    *,
    name: str | None = None,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.NodesModifier]:
    """Attach a Geometry Nodes modifier with values by group input key."""

    def attached(resources: ExitStack, tree: bpy.types.GeometryNodeTree, /) -> Outcome[bpy.types.NodesModifier]:
        def bound(modifier: bpy.types.NodesModifier, /) -> Outcome[bpy.types.NodesModifier]:
            resources.callback(owner.modifiers.remove, modifier)
            return written(modifier, ("node_group",), tree).bind(lambda _: KeyedTree.of(tree, namespace).write(modifier, inputs, scope=Some(resources))).map(lambda _: modifier)

        created = catch(owner.modifiers.new, exception=RuntimeError)(name or group.name, "NODES").map_error(partial(Fault.of, BlenderReason.REFUSED, owner))
        return created.bind(partial(typed, bpy.types.NodesModifier, owner)).bind(bound)

    def use(tree: bpy.types.NodeTree, resources: ExitStack, /) -> Outcome[bpy.types.NodesModifier]:
        return typed(bpy.types.GeometryNodeTree, group.name, tree).bind(partial(attached, resources))

    match group:
        case bpy.types.GeometryNodeTree():
            with ExitStack() as resources:
                return commit(use(group, resources), resources, scope)
        case _:
            return group.install(namespace, use=use, scope=scope)


def run_node_tool(
    tree: bpy.types.GeometryNodeTree, namespace: str, inputs: Mapping[Identifier, Scalar | tuple[Scalar, ...] | bpy.types.ID], /, *, override: Option[bpy.types.ContextTempOverride] = NOTHING
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Executes a native Geometry Nodes tool using its declared or native input identifiers."""
    identifier = tree.node_tool_idname
    register = catch(bpy.types.WindowManager.register_node_group_operators, exception=RuntimeError)
    return (
        KeyedTree
        .of(tree, namespace)
        .inputs(inputs)
        .bind(
            lambda values: (
                register()
                .map_error(partial(Fault.of, BlenderReason.REFUSED, tree, member=identifier))
                .bind(lambda _: call_operator(identifier, {"inputs": {key: {"value": value.name if isinstance(value, bpy.types.ID) else value} for key, value in values}}, override=override))
            )
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["attach_modifier", "run_node_tool"]
