"""Scoped insertion of a compositing group between native nodes and existing consumers."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import filterfalse
from types import MappingProxyType

import bpy
from expression import Ok, Option
from expression.collections import Block, seq
from expression.extra.result import traverse

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.blocks import retained, tracked
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.nodes.graphs.topology import NodeGroup
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.trees.editing import created, group_set, native
from rasm.nodes.trees.layout import arrange_tree, LOCATION
from rasm.nodes.trees.links import endpoints, linked_sockets, links_of, ordered
from rasm.nodes.trees.reconciliation import install_group, valued
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def inserted(
    tree: bpy.types.NodeTree, after: Option[bpy.types.Node], cursor: tuple[float, float], group: NodeGroup, identity: Identity, *, gap: float = 80.0, inputs: Mapping[Key, Value] = MappingProxyType({})
) -> Outcome[bpy.types.Node]:
    """Splices `group` after a node's first enabled output, routing each consumer link through `group`, arranging newly created group nodes during execution."""
    selected, active = tuple((node, node.select) for node in tree.nodes), tree.nodes.active
    resources = ExitStack()

    def reselected() -> None:
        seq.iter(lambda row: setattr(row[0], "select", row[1]))(selected)
        tree.nodes.active = active

    def linked_into(target: bpy.types.NodeSocket, incoming: tuple[bpy.types.NodeLink | tuple[bpy.types.NodeSocket, bool], ...]) -> Outcome[None]:
        current = links_of(target)
        original = tuple((endpoints(link)[1], link.is_valid, link.is_muted) for link in current)
        hidden = tuple((socket, socket.hide) for socket in (target, *(source for source, _, _ in original), *(each[0] for each in incoming if isinstance(each, tuple))))

        def relinked() -> None:
            def restored(entry: tuple[bpy.types.NodeSocket, bool, bool]) -> None:
                source, valid, muted = entry
                match tree.links.new(source, target, verify_limits=False):
                    case bpy.types.NodeLink() as link:
                        link.is_valid, link.is_muted = valid, muted
                    case None:
                        pass

            seq.iter(tree.links.remove)(links_of(target))
            seq.iter(restored)(reversed(original))
            seq.iter(lambda row: setattr(row[0], "hide", row[1]))(hidden)

        def linked(each: bpy.types.NodeLink | tuple[bpy.types.NodeSocket, bool]) -> Outcome[bpy.types.NodeLink]:
            match each:
                case bpy.types.NodeLink() as kept:
                    return Ok(kept)
                case source, muted:
                    return linked_sockets(tree, source, target, verify_limits=False, handle_dynamic_sockets=True).bind(lambda link: written(link, ("is_muted",), muted).map(lambda _: link))

        resources.callback(relinked)
        seq.iter(tree.links.remove)(filterfalse(incoming.__contains__, current))
        return traverse(linked, Block.of_seq(incoming)).bind(lambda links: ordered(tuple(links)))

    def spliced(owned_tree: bpy.types.NodeTree, node: bpy.types.Node) -> Outcome[bpy.types.Node]:
        at = after.map(lambda lead: (lead.location_absolute.x + lead.width + gap, lead.location_absolute.y)).default_value(cursor)

        def rerouted(source: bpy.types.NodeSocket) -> Outcome[None]:
            def socket(sockets: Iterable[bpy.types.NodeSocket]) -> Outcome[bpy.types.NodeSocket]:
                return Block.of_seq(sockets).filter(lambda each: each.enabled and each.type == source.type).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=source.type))

            links = tuple(link for link in links_of(source) if link.is_valid)
            targets = dict.fromkeys(endpoints(link)[3] for link in links)
            return joined(
                lambda input_socket, output_socket: linked_into(input_socket, ((source, False),)).bind(
                    lambda _: accumulated(linked_into(target, tuple((output_socket, link.is_muted) if link in links else link for link in links_of(target))) for target in targets).map(lambda _: None)
                ),
                socket(node.inputs),
                socket(node.outputs),
            )

        def activated(_: object) -> bpy.types.Node:
            tree.nodes.active = node
            return node

        return (
            arrange_tree(owned_tree, identity.manifest.id)
            .bind(lambda _: group_set(node, owned_tree))
            .bind(lambda _: valued(node.inputs, inputs, InterfaceKeys.of(owned_tree, identity.manifest.id).sockets))
            .bind(lambda _: after.bind(lambda lead: Block.of_seq(lead.outputs).filter(lambda each: each.enabled).try_head()).map(rerouted).default_value(Ok(None)))
            .bind(lambda _: LOCATION.write(node, at))
            .bind(lambda _: accumulated(written(each, ("select",), each == node) for each in tree.nodes))
            .map(activated)
        )

    with resources:
        resources.callback(reselected)
        return retained(
            native(type(tree), bpy.types.ShaderNodeGroup).bind(
                lambda kind: install_group(group, identity.manifest.id).bind(lambda owned_tree: tracked(resources, tree.nodes.remove, created(tree, kind)).bind(partial(spliced, owned_tree)))
            ),
            resources,
        )


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["inserted"]
