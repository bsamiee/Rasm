"""Scoped insertion of a compositing group between native nodes and existing consumers."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType

import bpy
from expression import Ok, Option
from expression.collections import Block, seq

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import created, group_set, native
from rasm.nodes.trees.layout import LOCATION
from rasm.nodes.trees.links import endpoints, links_of, preserve_links, reconcile_links, SocketAddress
from rasm.nodes.trees.reconciliation import install_group, valued
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit

# --- [OPERATIONS] -----------------------------------------------------------------------


def inserted(
    tree: bpy.types.NodeTree,
    after: Option[bpy.types.Node],
    cursor: tuple[float, float],
    group: NodeGroup,
    identity: Identity,
    *,
    gap: float = 80.0,
    inputs: Mapping[Identifier, Value] = MappingProxyType({}),
    source_output: str | int | None = None,
    group_input: str | int | None = None,
    group_output: str | int | None = None,
) -> Outcome[bpy.types.Node]:
    """Splice a group into an output's consumer links, using compatible ports when omitted."""
    selected, active = tuple((node, node.select) for node in tree.nodes), tree.nodes.active
    namespace = identity.manifest.id

    def reselected() -> None:
        seq.iter(lambda row: setattr(row[0], "select", row[1]))(selected)
        tree.nodes.active = active

    def spliced(owned_tree: bpy.types.NodeTree, rollback: ExitStack, node: bpy.types.Node) -> Outcome[bpy.types.Node]:
        at = after.map(lambda lead: (lead.location_absolute.x + lead.width + gap, lead.location_absolute.y)).default_value(cursor)
        keys = InterfaceKeys.of(owned_tree, namespace).sockets

        def rerouted(source: bpy.types.NodeSocket) -> Outcome[None]:
            def socket(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, address: str | int | None, named: Mapping[str, str]) -> Outcome[bpy.types.NodeSocket]:
                if address is None:
                    return Block.of_seq(sockets).filter(lambda each: each.enabled and each.type == source.type).try_head().to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=source.type))
                return socket_at(sockets, address, named)

            def rewire(inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket) -> Outcome[None]:
                targets = dict.fromkeys(endpoints(link)[3] for link in links_of(source) if link.is_valid)
                current = tuple(link for target in targets for link in links_of(target))
                consumers = tuple((outlet if origin == source and link.is_valid else origin, target, link.is_muted) for link in current for _, origin, _, target in (endpoints(link),))
                if source.hide:
                    address = SocketAddress.of(source)
                    rollback.callback(lambda: address.socket().bind(lambda socket: written(socket, ("hide",), value=True)))
                preserve_links(tree, rollback)
                return reconcile_links(tree, ((source, inlet, False), *consumers), current, lambda _: True, restore=True, handle_dynamic_sockets=True).map(lambda _: None)

            return combined(socket(node.inputs, group_input, keys.inputs), socket(node.outputs, group_output, keys.outputs)).bind(rewire)

        def output(lead: bpy.types.Node) -> Outcome[None]:
            if source_output is None:
                return Block.of_seq(lead.outputs).filter(lambda each: each.enabled).try_head().map(rerouted).default_value(Ok(None))
            return socket_at(lead.outputs, source_output).bind(rerouted)

        def activated(_: object) -> bpy.types.Node:
            tree.nodes.active = node
            return node

        return (
            group_set(node, owned_tree)
            .bind(lambda _: valued(node.inputs, inputs, keys.inputs))
            .bind(lambda _: after.map(output).default_value(Ok(None)))
            .bind(lambda _: LOCATION.write(node, at))
            .bind(lambda _: accumulated(written(each, ("select",), each == node) for each in tree.nodes))
            .map(activated)
        )

    def install(kind: type[bpy.types.Node]) -> Outcome[bpy.types.Node]:
        def attach(owned: bpy.types.NodeTree, rollback: ExitStack) -> Outcome[bpy.types.Node]:
            rollback.callback(reselected)
            return remove_on_exit(rollback, tree.nodes.remove, created(tree, kind)).bind(partial(spliced, owned, rollback))

        return install_group(group, namespace, use=attach)

    return native(type(tree), bpy.types.ShaderNodeGroup).bind(install)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["inserted"]
