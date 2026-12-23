"""Install Geometry Nodes modifiers and run tools."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import NOTHING, Option
from expression.extra.result import catch

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.operators import called
from rasm.datablocks.rna.values import Scalar, Value
from rasm.datablocks.rna.writes import written
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.runtime import runtime_socket
from rasm.nodes.interfaces.stock import StockInput, StockSpec
from rasm.nodes.trees.reconciliation import install_group
from rasm.records.faults import completed, Fault, Outcome, typed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [OPERATIONS] -----------------------------------------------------------------------


def attach_modifier(
    group: NodeGroup | bpy.types.GeometryNodeTree,
    owner: bpy.types.Object,
    namespace: str,
    inputs: Mapping[Key, Value | bpy.types.ID] = MappingProxyType({}),
    /,
    *,
    name: str | None = None,
    scope: Option[ExitStack] = NOTHING,
    stocks: dict[StockInput, StockSpec] | None = None,
) -> Outcome[bpy.types.NodesModifier]:
    """Attach a Geometry Nodes modifier with values by group input key."""

    def attached(tree: bpy.types.GeometryNodeTree, values: tuple[tuple[str, Value | bpy.types.ID], ...], resources: ExitStack, /) -> Outcome[bpy.types.NodesModifier]:
        def bound(modifier: bpy.types.NodesModifier, /) -> Outcome[bpy.types.NodesModifier]:
            resources.callback(owner.modifiers.remove, modifier)
            return (
                written(modifier, ("node_group",), tree)
                .bind(lambda _: completed(runtime_socket(modifier, key).bind(lambda socket: written(socket, ("value",), value)) for key, value in values))
                .map(lambda _: modifier)
            )

        created = catch(owner.modifiers.new, exception=RuntimeError)(name or group.name, "NODES").map_error(partial(Fault.of, HostReason.REFUSED, owner))
        return created.bind(partial(typed, bpy.types.NodesModifier, owner)).bind(bound)

    def use(tree: bpy.types.NodeTree, resources: ExitStack, /) -> Outcome[bpy.types.NodesModifier]:
        return typed(bpy.types.GeometryNodeTree, group.name, tree).bind(
            lambda geometry: InterfaceKeys.of(geometry, namespace).inputs(inputs).bind(lambda values: attached(geometry, values, resources))
        )

    match group:
        case bpy.types.GeometryNodeTree():
            with ExitStack() as resources:
                return retained(use(group, resources), resources, scope)
        case _:
            return install_group(group, namespace, use=use, scope=scope, stocks=stocks)


def execute_tool(
    tree: bpy.types.GeometryNodeTree, namespace: str, inputs: Mapping[Key, Scalar | tuple[Scalar, ...] | bpy.types.ID], /, *, override: Option[bpy.types.ContextTempOverride] = NOTHING
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Executes a native Geometry Nodes tool using its declared or native input identifiers."""
    identifier = tree.node_tool_idname
    register = catch(bpy.types.WindowManager.register_node_group_operators, exception=RuntimeError)
    return (
        InterfaceKeys
        .of(tree, namespace)
        .inputs(inputs)
        .bind(
            lambda values: (
                register()
                .map_error(partial(Fault.of, HostReason.REFUSED, tree, member=identifier))
                .bind(lambda _: called(identifier, {"inputs": {key: {"value": value.name if isinstance(value, bpy.types.ID) else value} for key, value in values}}, override=override))
            )
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["attach_modifier", "execute_tool"]
