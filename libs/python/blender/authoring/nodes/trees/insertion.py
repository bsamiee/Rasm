"""Group nodes placed in a tree a person edits, and nodes put between a socket and what reads it."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.keys import KeyedTree

from rasm.datablocks.rna.structs import owning_id
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.nodes.trees.editing import new_group_node
from rasm.nodes.trees.layout import LOCATION
from rasm.nodes.trees.links import endpoints, links_of, set_links, SocketAddress, top_first
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def insert_group(
    tree: bpy.types.NodeTree,
    group: NodeGroup,
    namespace: str,
    values: Mapping[Identifier, Value | bpy.types.ID | EditorSettings] = MappingProxyType({}),
    /,
    *,
    after: bpy.types.Node | None = None,
    location: tuple[float, float] = (0.0, 0.0),
    gap: float = 80.0,
    versioned: bool = False,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Node]:
    """Adds a node of a group definition, whose tree is installed as `NodeGroup.install` does.

    Args:
        tree: Tree that takes the node.
        group: Definition the node uses.
        namespace: Name the definition's tree is stored under.
        values: Input values by key, a curve or ramp among them.
        after: Node to place it beside.
        location: Canvas position without one.
        gap: Space between the two nodes.
        versioned: Whether the node keeps the definition it is given for good.
        scope: Removes the node, and a definition made for it, when it unwinds.

    Returns:
        The node, linked to nothing.
    """

    def placed(definition: bpy.types.NodeTree, resources: ExitStack, /) -> Outcome[bpy.types.Node]:
        def filled(node: bpy.types.Node, /) -> Outcome[bpy.types.Node]:
            node.width = definition.default_group_node_width
            beside = location if after is None else (after.location_absolute.x + after.width + gap, after.location_absolute.y)
            return LOCATION.write(node, beside).bind(lambda _: KeyedTree.of(definition, namespace).write(node, values)).map(lambda _: node)

        return new_group_node(tree, definition, scope=Some(resources)).bind(filled)

    return group.install(namespace, use=placed, versioned=versioned, scope=scope)


def insert_on_links(
    source: bpy.types.NodeSocket,
    node: bpy.types.Node,
    /,
    *,
    inlet: bpy.types.NodeSocket | None = None,
    outlet: bpy.types.NodeSocket | None = None,
    gap: float = 80.0,
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Node]:
    """Puts a node between an output and everything that reads it, as dropping it on those links does.

    Every link keeps its mute flag and its place on a multi-input socket, and unframed nodes behind the source move aside.

    Args:
        source: Output whose readers then read the node.
        node: Node to put there.
        inlet: Input that takes the output, the first enabled one of its type by default.
        outlet: Output the readers take, the first enabled one of that type by default.
        gap: Space left behind the node.
        scope: Puts links and positions back when it unwinds.

    Returns:
        The node.
    """

    def port(given: bpy.types.NodeSocket | None, sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, /) -> Outcome[bpy.types.NodeSocket]:
        fitting = (socket for socket in sockets if socket.enabled and socket.type == source.type)
        return option.of_optional(given or next(fitting, None)).to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=source.type))

    def rewire(tree: bpy.types.NodeTree, entry: bpy.types.NodeSocket, leaving: bpy.types.NodeSocket, rollback: ExitStack, /) -> Outcome[bool]:
        readers = tuple((leaving if origin == source and link.is_valid else origin, target, link.is_muted) for link in top_first(tree) for _, origin, _, target in (endpoints(link),))
        address, hidden = SocketAddress.of(source), source.hide
        rollback.callback(lambda: address.socket().bind(lambda socket: written(socket, ("hide",), hidden)))
        return set_links(tree, ((source, entry, False), *readers), scope=Some(rollback))

    def make_room(tree: bpy.types.NodeTree, rollback: ExitStack, /) -> Outcome[bool]:
        lead = source.node
        loose = () if lead is None or not links_of(source) else tuple(other for other in tree.nodes if other.parent is None and other not in {node, lead})
        behind = tuple(other for other in loose if lead is not None and other.location_absolute.x > lead.location_absolute.x)
        return applied_changes(written_member(rollback, partial(Ok, other), ("location",), (other.location.x + node.width + gap, other.location.y)) for other in behind)

    def inserted(rollback: ExitStack, tree: bpy.types.NodeTree, /) -> Outcome[bpy.types.Node]:
        return (
            combined(port(inlet, node.inputs), port(outlet, node.outputs))
            .bind(lambda entry, leaving: make_room(tree, rollback).bind(lambda _: rewire(tree, entry, leaving, rollback)))
            .map(lambda _: node)
        )

    with ExitStack() as rollback:
        held = owning_id(node, bpy.types.NodeTree).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
        return commit(held.bind(partial(inserted, rollback)), rollback, scope)


def select_node(node: bpy.types.Node, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.Node]:
    """Selects a node alone and makes it the active one, as adding it by hand does."""

    def chosen(tree: bpy.types.NodeTree, /) -> bpy.types.Node:
        prior, active = tuple((other, other.select) for other in tree.nodes), tree.nodes.active

        def restore() -> None:
            seq.iter(lambda row: setattr(row[0], "select", row[1]))(prior)
            tree.nodes.active = active

        seq.iter(lambda held: held.callback(restore))(scope.to_list())
        seq.iter(lambda row: setattr(row[0], "select", row[0] == node))(prior)
        tree.nodes.active = node
        return node

    return owning_id(node, bpy.types.NodeTree).map(chosen).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["insert_group", "insert_on_links", "select_node"]
