"""Native Blender node-tree operations and link traversal."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from functools import cache, partial, reduce
from types import MappingProxyType
from typing import Final, overload

import bpy
from expression import Error, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
from msgspec import Struct

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.trees import reached

from ..data.ids.references import embedded_tree
from ..data.rna.descriptors import written
from ..data.rna.paths import id_data, rna_definition, struct_at
from ..errors import HostReason
from .sockets import socket_at

# --- [TYPES] --------------------------------------------------------------------------------

type Holder = bpy.types.NodeTree | bpy.types.Material | bpy.types.World | bpy.types.Light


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


# --- [CONSTANTS] ----------------------------------------------------------------------------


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

# --- [OPERATIONS] ---------------------------------------------------------------------------


def native(tree: type[bpy.types.NodeTree], kind: type[bpy.types.Node]) -> Outcome[type[bpy.types.Node]]:
    """Returns the class a `tree` builds for a shader-tree node class, refusal fault for an unsupported tree."""
    return (
        option
        .of_optional(NATIVE_NODES.get(tree))
        .map(lambda table: table.get(kind, kind))
        .to_result_with(lambda: Fault.of(Reason.OUTSIDE, "tree", tree.__name__, member=", ".join(each.__name__ for each in NATIVE_NODES)))
    )


def links_of(socket: bpy.types.NodeSocket) -> tuple[bpy.types.NodeLink, ...]:
    """Returns the links of one socket, an input's links top first."""
    return tuple(option.of_optional(socket.links).default_value(()))


@overload
def tree_of(holder: bpy.types.Material | bpy.types.World | bpy.types.Light) -> Outcome[bpy.types.ShaderNodeTree]: ...


@overload
def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]: ...


def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]:
    """Returns group itself or embedded tree, `absent` fault for holder without one."""
    return (Some(holder) if isinstance(holder, bpy.types.NodeTree) else embedded_tree(holder)).to_result_with(lambda: Fault.of(Reason.ABSENT, holder, member=bpy.types.NodeTree))


def emptied[T: bpy.types.ID](holder: T) -> Outcome[T]:
    """Removes every node of holder tree, returning holder."""
    return tree_of(holder).map(lambda tree: tree.nodes.clear()).map(lambda _: holder)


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

    return catch(tree.nodes.new, exception=RuntimeError)(identifier).map_error(partial(Fault.of, HostReason.REFUSED, tree.nodes)).bind(narrowed)


def removed(tree: bpy.types.NodeTree, item: bpy.types.Node | bpy.types.NodeLink, /) -> Outcome[None]:
    """Removes a node or link through its owning collection."""
    match item:
        case bpy.types.NodeLink():
            result = catch(tree.links.remove, exception=RuntimeError)(item)
        case _:
            result = catch(tree.nodes.remove, exception=RuntimeError)(item)
    return result.map_error(partial(Fault.of, HostReason.REFUSED, tree))


def group_set(node: bpy.types.Node, group: bpy.types.NodeTree) -> Outcome[None]:
    """Points group node at group, `refused` fault for group containing node's tree."""
    match id_data(bpy.types.NodeTree, node).filter(group.contains_tree):
        case Some(host):
            return Error(Fault.of(HostReason.REFUSED, f"{node!r}.node_tree", ValueError(f"{group.name} contains {host.name}")))
        case _:
            return written(node, ("node_tree",), group).map(lambda _: None)


def linked_sockets(
    tree: bpy.types.NodeTree, source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, *, verify_limits: bool = True, handle_dynamic_sockets: bool = False
) -> Outcome[bpy.types.NodeLink]:
    """Links output socket to input socket."""

    def answered(link: bpy.types.NodeLink | None) -> Outcome[bpy.types.NodeLink]:
        match link:
            case bpy.types.NodeLink(is_valid=True):
                return Ok(link)
            case bpy.types.NodeLink():
                tree.links.remove(link)
                return Error(Fault.of(HostReason.REFUSED, tree.links, ValueError(f"Link from {source!r} to {target!r} is invalid")))
            case None:
                return Error(Fault.of(Reason.ABSENT, tree.links, member=(source, target)))

    linked: Outcome[bpy.types.NodeLink | None] = catch(tree.links.new, exception=RuntimeError)(source, target, verify_limits=verify_limits, handle_dynamic_sockets=handle_dynamic_sockets).map_error(
        partial(Fault.of, HostReason.REFUSED, tree.links)
    )
    return linked.bind(answered)


def ordered(desired: tuple[bpy.types.NodeLink, ...]) -> Outcome[None]:
    """Orders multi-input links top to bottom within their slots by sort ID swaps."""
    live = sorted(desired, key=lambda link: link.multi_input_sort_id, reverse=True)
    positions = {link: index for index, link in enumerate(live)}

    def swap(index: int, wanted: bpy.types.NodeLink, /) -> tuple[bpy.types.NodeLink, bpy.types.NodeLink]:
        held, position = live[index], positions[wanted]
        live[index], live[position] = wanted, held
        positions[held], positions[wanted] = position, index
        return held, wanted

    swaps = tuple(swap(index, wanted) for index, wanted in enumerate(desired) if live[index] != wanted)
    return reduce(
        lambda done, pair: done.bind(lambda _: catch(pair[0].swap_multi_input_sort_id, exception=RuntimeError)(pair[1]).map_error(partial(Fault.of, HostReason.REFUSED, pair[0]))), swaps, Ok(None)
    )


def endpoints(link: bpy.types.NodeLink, /) -> tuple[bpy.types.Node, bpy.types.NodeSocket, bpy.types.Node, bpy.types.NodeSocket]:
    """Returns the nodes and sockets at both ends of a link, source node and socket first."""
    match link:
        case bpy.types.NodeLink(from_node=bpy.types.Node() as source, from_socket=bpy.types.NodeSocket() as output, to_node=bpy.types.Node() as target, to_socket=bpy.types.NodeSocket() as entry):
            return source, output, target, entry
        case _:
            raise TypeError(link)


def group_tree(node: bpy.types.Node, /) -> Option[bpy.types.NodeTree]:
    """Returns the tree a group node points at, Nothing for any other node or an empty group node."""
    return struct_at(node, ("node_tree",), bpy.types.NodeTree)


def active_output(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeGroupOutput]:
    """Returns active Group Output node."""
    return option.of_optional(next((node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput) and node.is_active_output), None)).to_result_with(
        partial(Fault.of, Reason.ABSENT, tree.nodes, member=bpy.types.NodeGroupOutput)
    )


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


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = [
    "OUTPUT_NODES",
    "Holder",
    "SocketOccurrence",
    "active_output",
    "created",
    "emptied",
    "endpoints",
    "feeds",
    "group_set",
    "group_tree",
    "linked_sockets",
    "links_of",
    "native",
    "nested",
    "ordered",
    "removed",
    "tree_of",
    "upstream",
]
