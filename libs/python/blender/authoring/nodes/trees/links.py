"""Sockets and links of live trees: finding and joining sockets, following them through reroutes and groups, and bringing the links of a tree to those stated."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, partial, reduce
from types import MappingProxyType
from typing import Literal

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.declarations import matched_items
from rasm.nodes.trees.editing import active_output, group_tree, remove_item
from rasm.records.faults import accumulated, combined, completed, Fault, Faults, Outcome, Reason
from rasm.records.iterables import grouped, reachable
from rasm.records.transactions import commit, unwrap

# --- [TYPES] ----------------------------------------------------------------------------

type LinkRow = tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]
"""Output, input and mute flag of a link, `None` keeping the flag it has."""


class SocketAddress(msgspec.Struct, frozen=True, kw_only=True):
    """Socket identifier and direction scoped to a live node."""

    node: bpy.types.Node
    identifier: str
    output: bool

    @classmethod
    def of(cls, socket: bpy.types.NodeSocket, /) -> "SocketAddress":
        """Capture a socket by its owning node, direction and identifier."""
        if (node := socket.node) is None:
            raise ReferenceError(socket.identifier)
        return cls(node=node, identifier=socket.identifier, output=socket.is_output)

    def socket(self) -> Outcome[bpy.types.NodeSocket]:
        """Find the live socket again after the interface changes."""
        sockets = self.node.outputs if self.output else self.node.inputs
        return option.of_optional(next((socket for socket in sockets if socket.identifier == self.identifier), None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, self.node, member=self.identifier)
        )

    def write(self, value: Value, scope: ExitStack | None = None, /) -> Outcome[bool]:
        """Write the socket's default value, put back when a scope closes, and answer whether it changed."""
        return self.socket().bind(lambda socket: write(socket, {"default_value": value}, scope=scope)).map(bool)


class SocketOccurrence(msgspec.Struct, frozen=True):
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

# --- [LINKS]


def links_of(socket: bpy.types.NodeSocket) -> tuple[bpy.types.NodeLink, ...]:
    """Returns the links of one socket, an input's links top first."""
    links = tuple(option.of_optional(socket.links).default_value(()))
    return tuple(sorted(links, key=lambda link: link.multi_input_sort_id, reverse=True)) if socket.is_multi_input else links


def new_link(tree: bpy.types.NodeTree, source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, *, verify_limits: bool = True, handle_dynamic_sockets: bool = False) -> Outcome[bpy.types.NodeLink]:
    """Create a native link, a fault for one Blender marks invalid. Dynamic insertion may replace its endpoint sockets."""

    def judged(link: bpy.types.NodeLink) -> Outcome[bpy.types.NodeLink]:
        refused = next(_invalid(tree, (link,)), None)
        if refused is None:
            return Ok(link)
        tree.links.remove(link)
        return Error(refused)

    return _joined(tree, source, target, verify_limits=verify_limits, handle_dynamic_sockets=handle_dynamic_sockets).bind(judged)


def _joined(tree: bpy.types.NodeTree, source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, /, *, verify_limits: bool, handle_dynamic_sockets: bool) -> Outcome[bpy.types.NodeLink]:
    """Creates a link whatever Blender makes of it, a fault for sockets it cannot join."""
    ports = (source.identifier, target.identifier)
    made: Outcome[bpy.types.NodeLink | None] = catch(tree.links.new, exception=RuntimeError)(source, target, verify_limits=verify_limits, handle_dynamic_sockets=handle_dynamic_sockets).map_error(
        partial(Fault.of, BlenderReason.REFUSED, tree.links)
    )
    return made.bind(lambda link: option.of_optional(link).to_result_with(partial(Fault.of, Reason.ABSENT, tree.links, member=ports)))


def _invalid(tree: bpy.types.NodeTree, links: Iterable[bpy.types.NodeLink], /) -> Iterator[Faults]:
    """Faults of the links Blender marks invalid in the tree as it stands."""
    ends = (endpoints(link) for link in links if not link.is_valid)
    return (Fault.of(BlenderReason.REFUSED, tree.links, ValueError(f"Invalid link from {source.name} {outlet.name!r} to {target.name} {inlet.name!r}")) for source, outlet, target, inlet in ends)


def endpoints(link: bpy.types.NodeLink, /) -> tuple[bpy.types.Node, bpy.types.NodeSocket, bpy.types.Node, bpy.types.NodeSocket]:
    """Returns the nodes and sockets at both ends of a link, source node and socket first."""
    match link:
        case bpy.types.NodeLink(from_node=bpy.types.Node() as source, from_socket=bpy.types.NodeSocket() as output, to_node=bpy.types.Node() as target, to_socket=bpy.types.NodeSocket() as entry):
            return source, output, target, entry
        case _:
            raise TypeError(link)


def top_first(tree: bpy.types.NodeTree, /) -> tuple[bpy.types.NodeLink, ...]:
    """Read links in descending native sibling order."""
    return tuple(sorted(tree.links, key=lambda link: link.multi_input_sort_id, reverse=True))


def link_rows(tree: bpy.types.NodeTree, /) -> tuple[LinkRow, ...]:
    """Read every link as `set_links` takes it, those into one multi-input socket top first."""
    return tuple((source, target, link.is_muted) for link in top_first(tree) for _, source, _, target in (endpoints(link),))


def rerouted(tree: bpy.types.NodeTree, /) -> Callable[[bpy.types.NodeLink], tuple[bpy.types.NodeSocket, tuple[bpy.types.NodeReroute, ...]]]:
    """Follows links back through reroutes to the socket they start at, with the reroutes passed, nearest the link first, over the tree as it stands."""
    feeding = {link.to_node: link for link in tree.links if isinstance(link.to_node, bpy.types.NodeReroute)}

    def traced(link: bpy.types.NodeLink, passed: tuple[bpy.types.NodeReroute, ...] = (), /) -> tuple[bpy.types.NodeSocket, tuple[bpy.types.NodeReroute, ...]]:
        source, outlet, _, _ = endpoints(link)
        match source, feeding.get(source):
            case bpy.types.NodeReroute(), bpy.types.NodeLink() as before if source not in passed:
                return traced(before, (*passed, source))
            case _:
                return outlet, passed

    return traced


# --- [RECONCILIATION]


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
        lambda done, pair: done.bind(lambda _: catch(pair[0].swap_multi_input_sort_id, exception=RuntimeError)(pair[1]).map_error(partial(Fault.of, BlenderReason.REFUSED, pair[0]))), swaps, Ok(None)
    )


def preserve_links(tree: bpy.types.NodeTree, rollback: ExitStack, /) -> None:
    """Keep socket identities, mute flags and sibling order until a graph edit commits."""
    before = tuple((SocketAddress.of(source), SocketAddress.of(target), muted) for source, target, muted in link_rows(tree))

    @rollback.callback
    def restore() -> None:
        socket = cache(SocketAddress.socket)
        rows = completed(combined(socket(out), socket(inlet), Ok(muted)).outcome for out, inlet, muted in before)
        unwrap(rows.bind(lambda links: reconcile_links(tree, links, top_first(tree), restore=True)))


def reconcile_links(
    tree: bpy.types.NodeTree,
    wanted: tuple[LinkRow, ...],
    candidates: tuple[bpy.types.NodeLink, ...],
    prune: Callable[[bpy.types.NodeLink], bool] = lambda _: True,
    /,
    *,
    direct: bool = False,
    restore: bool = False,
    handle_dynamic_sockets: bool = False,
) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
    """Matches links by the sockets they join, one through reroutes by the socket the first starts at unless all are direct, and reorders only those this edit owns.

    New links are judged once all of them are in place, as what a socket carries (a field, a grid, a
    menu) follows from the links above it. A restore takes links back as they were, valid or not.

    Returns:
        The wanted links that stand in the tree, and whether any changed.
    """
    traced, exact = rerouted(tree), direct or restore
    held = (((link.from_socket if exact else traced(link)[0], link.to_socket), link) for link in candidates)
    rows = tuple(
        (SocketAddress.of(source), SocketAddress.of(target), muted, link)
        for (source, target, muted), link in zip(wanted, matched_items(held, ((source, target) for source, target, _ in wanted)), strict=True)
        if link is not None or exact or (source.enabled and target.enabled)
    )
    kept = frozenset(link for *_, link in rows)
    obsolete = tuple(link for link in candidates if link not in kept and prune(link))

    def connect(row: tuple[SocketAddress, SocketAddress, bool | None, bpy.types.NodeLink | None], /) -> Outcome[tuple[bpy.types.NodeLink, bool, bool]]:
        source, target, muted, live = row
        joined = partial(_joined, tree, verify_limits=False, handle_dynamic_sockets=handle_dynamic_sockets)
        wire = combined(source.socket(), target.socket()).bind(joined) if live is None else Ok(live)
        return wire.bind(lambda link: write(link, {} if muted is None else {"is_muted": muted}).map(lambda prior: (link, live is None, live is None or bool(prior))))

    def sort(joined: tuple[tuple[bpy.types.NodeLink, bool, bool], ...], /) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
        connected = tuple(link for link, _, _ in reversed(joined))
        siblings = grouped((inlet.as_pointer(), link) for link in connected for _, _, _, inlet in (endpoints(link),) if inlet.is_multi_input)
        moved = completed(ordered(links) for links in siblings.values() if links != tuple(sorted(links, key=lambda link: link.multi_input_sort_id, reverse=True)))
        refused = moved.bind(lambda _: accumulated(Error(faults) for faults in (() if restore else _invalid(tree, (link for link, made, _ in joined if made)))))
        return combined(moved, refused).map(lambda changed, _: (connected, bool(obsolete or changed) or any(wrote for _, _, wrote in joined)))

    return completed(remove_item(tree, link) for link in obsolete).bind(lambda _: completed(map(connect, reversed(rows)))).bind(sort)


def set_links(tree: bpy.types.NodeTree, rows: Iterable[LinkRow], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Gives a tree exactly these links, leaving each that is already there as it is.

    Args:
        tree: Tree whose links are set.
        rows: Every link, those into one multi-input socket top first, as `link_rows` reads them.
        scope: Puts every link back in its place when it unwinds.

    Returns:
        Whether any link changed.
    """
    with ExitStack() as rollback:
        preserve_links(tree, rollback)
        edit = reconcile_links(tree, tuple(rows), top_first(tree), direct=True, handle_dynamic_sockets=True)
        return commit(edit.map(lambda done: done[1]), rollback, scope)


# --- [SOCKETS]


def socket_at(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, identifier: str | int, aliases: Mapping[str, str] = MappingProxyType({}), /) -> Outcome[bpy.types.NodeSocket]:
    """Finds socket by identifier, alias, or enabled position."""
    return option.of_optional(socket_index(sockets, aliases).get(identifier)).to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=identifier))


def socket_index(sockets: Iterable[bpy.types.NodeSocket], aliases: Mapping[str, str] = MappingProxyType({}), /) -> dict[str | int, bpy.types.NodeSocket]:
    """Index a live side by declared key, native ID, preferred label and enabled position, the first that has an address deciding."""
    entries = tuple(sockets)
    named = tuple(socket for socket in entries if not isinstance(socket, bpy.types.NodeSocketVirtual))
    enabled = tuple(socket for socket in named if socket.enabled)
    identifiers = {socket.identifier: socket for socket in entries}
    return {
        **dict(enumerate(enabled)),
        **{socket.name: socket for socket in (*reversed(named), *reversed(enabled))},
        **identifiers,
        **{key: identifiers[value] for key, value in aliases.items() if value in identifiers},
    }


# --- [INTERFACES]


def interface_of(tree: bpy.types.NodeTree, /) -> bpy.types.NodeTreeInterface:
    """Returns tree interface, raising `TypeError` for a tree built without one."""
    match tree.interface:
        case bpy.types.NodeTreeInterface() as interface:
            return interface
        case _:
            raise TypeError(tree)


def interface_sockets(tree: bpy.types.NodeTree, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Iterator[bpy.types.NodeTreeInterfaceSocket]:
    """Reads live interface sockets of one native side in tree order, including panel toggles."""
    return (item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side)


# --- [TRAVERSAL]


def nested[T: bpy.types.NodeTree](roots: Iterable[T], *, muted: bool = True) -> tuple[T, ...]:
    """Returns roots and every group tree their group nodes reach, each once at its first reach."""

    def groups(tree: T, /) -> Iterable[T]:
        return (child for node in tree.nodes if muted or not node.mute for child in group_tree(node).to_list() if isinstance(child, type(tree)))

    return tuple(reachable(roots, groups))


def feeds(trees: Iterable[bpy.types.NodeTree], /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
    """Index sources of valid, unmuted links in native sibling order for a fixed topology."""
    live = (link for tree in trees for link in tree.links if link.is_valid and not link.is_muted)
    ordered = sorted(live, key=lambda link: link.multi_input_sort_id, reverse=True)
    return MappingProxyType(grouped((target, (source, outlet)) for source, outlet, _, target in map(endpoints, ordered)))


def upstream(inputs: Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]] | None = None, /) -> Callable[[SocketOccurrence], tuple[SocketOccurrence, ...] | None]:
    """Follow current links, reroutes, mute bypasses, and group instances. An optional feeds index serves a fixed topology."""

    def fed(socket: bpy.types.NodeSocket, /) -> Iterable[bpy.types.NodeSocket]:
        if inputs is None:
            return (endpoints(link)[1] for link in links_of(socket) if link.is_valid and not link.is_muted)
        return (outlet for _, outlet in inputs.get(socket, ()))

    def followed(occurrence: SocketOccurrence, /) -> tuple[SocketOccurrence, ...] | None:
        socket, groups, node = occurrence.socket, occurrence.groups, occurrence.node
        sources: Iterable[bpy.types.NodeSocket]
        match node:
            case _ if not socket.is_output:
                sources = fed(socket)
            case bpy.types.NodeReroute():
                return occurrence.inputs()
            case bpy.types.Node(mute=True):
                sources = (link.from_socket for link in node.internal_links if link.to_socket == socket and link.from_socket is not None)
            case bpy.types.NodeGroupInput() if groups:
                sources, groups = socket_at(groups[-1].inputs, socket.identifier).to_option().to_list(), groups[:-1]
            case _ if (child := group_tree(node).to_optional()) is not None:
                sources, groups = active_output(child).bind(lambda output: socket_at(output.inputs, socket.identifier)).to_option().to_list(), (*groups, node)
            case _:
                return None
        return tuple(SocketOccurrence(source, groups) for source in sources)

    return followed


def predecessors(tree: bpy.types.NodeTree, /) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    """Index distinct incoming nodes in native link order, including muted and invalid links."""
    return _adjacent(tree, ((target, source) for source, _, target, _ in map(endpoints, tree.links)))


def _adjacent(tree: bpy.types.NodeTree, edges: Iterable[tuple[bpy.types.Node, bpy.types.Node]], /) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    return MappingProxyType({**dict.fromkeys(tree.nodes, ()), **grouped(dict.fromkeys(edges))})


def successors(tree: bpy.types.NodeTree, /, *, accepts: Callable[[bpy.types.NodeLink], bool] = lambda _link: True) -> Mapping[bpy.types.Node, tuple[bpy.types.Node, ...]]:
    """Index distinct outgoing nodes in native order for links accepted by the caller."""
    return _adjacent(tree, ((source, target) for source, _, target, _ in map(endpoints, filter(accepts, tree.links))))


def dependent_trees[T: bpy.types.NodeTree](changed: Iterable[bpy.types.ID], kind: type[T], /) -> tuple[T, ...]:
    """Find changed trees and the node trees that use the changed IDs, directly or through groups."""
    roots = tuple(dict.fromkeys(changed))
    users = bpy.data.user_map(key_types={"NODETREE", *(block.id_type for block in roots)}, value_types={"NODETREE"}) if roots else {}
    return tuple(tree for tree in reachable(roots, lambda block: users.get(block, ())) if isinstance(tree, kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "SocketAddress",
    "SocketOccurrence",
    "dependent_trees",
    "endpoints",
    "feeds",
    "interface_sockets",
    "link_rows",
    "links_of",
    "nested",
    "new_link",
    "predecessors",
    "set_links",
    "socket_at",
    "socket_index",
    "successors",
    "top_first",
    "upstream",
]
