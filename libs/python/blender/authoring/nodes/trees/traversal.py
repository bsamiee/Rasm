"""Traverse sockets through live links, reroutes, and group instances."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from functools import cache
from types import MappingProxyType

import bpy
from expression.collections import seq
from msgspec import Struct

from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import active_output, group_tree
from rasm.nodes.trees.links import endpoints
from rasm.records.trees import reached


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


def nested[T: bpy.types.NodeTree](roots: Iterable[T], *, muted: bool = True) -> tuple[T, ...]:
    """Returns roots and every group tree their group nodes reach, each once at its first reach."""
    return tuple(reached(tuple(roots), lambda tree: tuple(child for node in tree.nodes if muted or not node.mute for child in group_tree(node).to_list() if isinstance(child, type(tree)))))


def feeds(trees: Iterable[bpy.types.NodeTree], /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
    """Returns the source node and socket of each valid unmuted link into each input socket, one pass over the links."""
    fed: defaultdict[bpy.types.NodeSocket, list[tuple[bpy.types.Node, bpy.types.NodeSocket]]] = defaultdict(list)
    seq.iter(lambda end: fed[end[3]].append((end[0], end[1])))(endpoints(link) for tree in trees for link in tree.links if link.is_valid and not link.is_muted)
    return MappingProxyType({inlet: tuple(sources) for inlet, sources in fed.items()})


def upstream() -> Callable[[SocketOccurrence], tuple[SocketOccurrence, ...] | None]:
    """Follows links, reroutes, mute bypasses and group instances, stopping at operation outputs or unlinked values."""
    group_output = cache(active_output)

    @cache
    def incoming(owner: bpy.types.ID | None, /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
        return feeds((owner,)) if isinstance(owner, bpy.types.NodeTree) else {}

    @cache
    def followed(occurrence: SocketOccurrence, /) -> tuple[SocketOccurrence, ...] | None:
        socket, groups = occurrence.socket, occurrence.groups
        node = occurrence.node
        match socket.is_output, node:
            case False, _:
                return tuple(SocketOccurrence(outlet, groups) for _, outlet in incoming(socket.id_data).get(socket, ()))
            case _, bpy.types.NodeReroute():
                return occurrence.inputs()
            case _, bpy.types.Node(mute=True):
                return tuple(SocketOccurrence(link.from_socket, groups) for link in node.internal_links if link.to_socket == socket and link.from_socket is not None)
            case _, bpy.types.NodeGroupInput() if groups:
                return tuple(SocketOccurrence(inlet, groups[:-1]) for inlet in socket_at(groups[-1].inputs, socket.identifier).to_option().to_list())
            case _:
                return (
                    group_tree(node)
                    .map(
                        lambda child: tuple(
                            SocketOccurrence(inlet, (*groups, node)) for inlet in group_output(child).bind(lambda output: socket_at(output.inputs, socket.identifier)).to_option().to_list()
                        )
                    )
                    .to_optional()
                )

    return followed


def _adjacent(tree: bpy.types.NodeTree, edges: Iterable[tuple[bpy.types.Node, bpy.types.Node]], /) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    indexed: dict[bpy.types.Node, dict[bpy.types.Node, None]] = {node: {} for node in tree.nodes}
    seq.iter(lambda pair: indexed[pair[0]].setdefault(pair[1], None))(edges)
    return MappingProxyType({node: tuple(neighbors) for node, neighbors in indexed.items()})


def predecessors(tree: bpy.types.NodeTree, /) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    """Index distinct incoming nodes in native link order, including muted and invalid links."""
    return _adjacent(tree, ((target, source) for source, _, target, _ in map(endpoints, tree.links)))


def successors(tree: bpy.types.NodeTree, /, *, accepts: Callable[[bpy.types.NodeLink], bool] = lambda _link: True) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    """Index distinct outgoing nodes in native order for links accepted by the caller."""
    return _adjacent(tree, ((source, target) for source, _, target, _ in map(endpoints, filter(accepts, tree.links))))


def dependent_trees[T: bpy.types.NodeTree](changed: Iterable[bpy.types.ID], kind: type[T], /) -> tuple[T, ...]:
    """Find changed trees and the node trees that use the changed IDs, directly or through groups."""
    roots = tuple(dict.fromkeys(changed))
    users = bpy.data.user_map(key_types={"NODETREE", *(block.id_type for block in roots)}, value_types={"NODETREE"}) if roots else {}
    return tuple(tree for tree in reached(roots, lambda block: users.get(block, ())) if isinstance(tree, kind))


__all__ = ["SocketOccurrence", "dependent_trees", "feeds", "nested", "predecessors", "successors", "upstream"]
