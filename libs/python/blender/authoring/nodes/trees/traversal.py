"""Traverse sockets through live links, reroutes, and group instances."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from types import MappingProxyType

import bpy
from expression.collections import seq
from msgspec import Struct

from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import active_output, group_tree
from rasm.nodes.trees.links import endpoints, links_of
from rasm.records.trees import reached

# --- [TYPES] ----------------------------------------------------------------------------


class SocketOccurrence(Struct, frozen=True):
    """A native socket reached through a particular stack of group instances."""

    socket: bpy.types.NodeSocket
    groups: tuple[bpy.types.Node, ...] = ()

    @property
    def node(self) -> bpy.types.Node:
        """The live owner of this socket."""
        owner = self.socket.node
        if owner is None:
            raise ReferenceError(self.socket)
        return owner

    def inputs(self) -> tuple["SocketOccurrence", ...]:
        """Returns the enabled inputs of the operation at this occurrence."""
        return tuple(SocketOccurrence(inlet, self.groups) for inlet in self.node.inputs if inlet.enabled and not inlet.is_unavailable)


# --- [OPERATIONS] -----------------------------------------------------------------------


def nested[T: bpy.types.NodeTree](roots: Iterable[T], *, muted: bool = True) -> tuple[T, ...]:
    """Returns roots and every group tree their group nodes reach, each once at its first reach."""
    return tuple(reached(tuple(roots), lambda tree: tuple(child for node in tree.nodes if muted or not node.mute for child in group_tree(node).to_list() if isinstance(child, type(tree)))))


def feeds(trees: Iterable[bpy.types.NodeTree], /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
    """Index sources of valid, unmuted links in native sibling order for a fixed topology."""
    fed: defaultdict[bpy.types.NodeSocket, list[bpy.types.NodeLink]] = defaultdict(list)
    seq.iter(lambda pair: fed[pair[0]].append(pair[1]))((target, link) for tree in trees for link in tree.links if link.is_valid and not link.is_muted and (target := link.to_socket) is not None)
    return MappingProxyType({
        target: tuple(
            (node, socket)
            for link in (sorted(links, key=lambda link: link.multi_input_sort_id, reverse=True) if target.is_multi_input else links)
            if (node := link.from_node) is not None and (socket := link.from_socket) is not None
        )
        for target, links in fed.items()
    })


def upstream(inputs: Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]] | None = None, /) -> Callable[[SocketOccurrence], tuple[SocketOccurrence, ...] | None]:
    """Follow current links, reroutes, mute bypasses, and group instances. An optional feeds index serves a fixed topology."""

    def followed(occurrence: SocketOccurrence, /) -> tuple[SocketOccurrence, ...] | None:
        socket, groups = occurrence.socket, occurrence.groups
        if not socket.is_output:
            sources = (
                (outlet for link in links_of(socket) if link.is_valid and not link.is_muted and (outlet := link.from_socket) is not None)
                if inputs is None
                else (outlet for _, outlet in inputs.get(socket, ()))
            )
            return tuple(SocketOccurrence(outlet, groups) for outlet in sources)

        node = occurrence.node
        match node:
            case bpy.types.NodeReroute():
                return occurrence.inputs()
            case bpy.types.Node(mute=True):
                return tuple(SocketOccurrence(link.from_socket, groups) for link in node.internal_links if link.to_socket == socket and link.from_socket is not None)
            case bpy.types.NodeGroupInput() if groups:
                return tuple(SocketOccurrence(inlet, groups[:-1]) for inlet in socket_at(groups[-1].inputs, socket.identifier).to_option().to_list())
            case _:
                return (
                    group_tree(node)
                    .map(
                        lambda child: tuple(
                            SocketOccurrence(inlet, (*groups, node)) for inlet in active_output(child).bind(lambda output: socket_at(output.inputs, socket.identifier)).to_option().to_list()
                        )
                    )
                    .to_optional()
                )

    return followed


def predecessors(tree: bpy.types.NodeTree, /) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    """Index distinct incoming nodes in native link order, including muted and invalid links."""
    return _adjacent(tree, ((target, source) for source, _, target, _ in map(endpoints, tree.links)))


def _adjacent(tree: bpy.types.NodeTree, edges: Iterable[tuple[bpy.types.Node, bpy.types.Node]], /) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    indexed: dict[bpy.types.Node, dict[bpy.types.Node, None]] = {node: {} for node in tree.nodes}
    seq.iter(lambda pair: indexed[pair[0]].setdefault(pair[1], None))(edges)
    return MappingProxyType({node: tuple(neighbors) for node, neighbors in indexed.items()})


def successors(tree: bpy.types.NodeTree, /, *, accepts: Callable[[bpy.types.NodeLink], bool] = lambda _link: True) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    """Index distinct outgoing nodes in native order for links accepted by the caller."""
    return _adjacent(tree, ((source, target) for source, _, target, _ in map(endpoints, filter(accepts, tree.links))))


def dependent_trees[T: bpy.types.NodeTree](changed: Iterable[bpy.types.ID], kind: type[T], /) -> tuple[T, ...]:
    """Find changed trees and the node trees that use the changed IDs, directly or through groups."""
    roots = tuple(dict.fromkeys(changed))
    users = bpy.data.user_map(key_types={"NODETREE", *(block.id_type for block in roots)}, value_types={"NODETREE"}) if roots else {}
    return tuple(tree for tree in reached(roots, lambda block: users.get(block, ())) if isinstance(tree, kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SocketOccurrence", "dependent_trees", "feeds", "nested", "predecessors", "successors", "upstream"]
