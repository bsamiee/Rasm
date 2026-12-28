"""Links of live trees: making them, their order on a socket, the reroutes they run through, and their reconciliation."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from functools import cache, partial, reduce
from itertools import groupby

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.interfaces.items import matched_items
from rasm.nodes.trees.editing import remove_item
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.transactions import commit, unwrap

# --- [TYPES] ----------------------------------------------------------------------------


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

    def write(self, value: Value, scope: ExitStack, /) -> Outcome[bool]:
        """Write the socket's default value, put back when the scope closes, and answer whether it changed."""
        return self.socket().bind(lambda socket: write(socket, {"default_value": value}, scope=scope)).map(bool)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [LINKS]


def links_of(socket: bpy.types.NodeSocket) -> tuple[bpy.types.NodeLink, ...]:
    """Returns the links of one socket, an input's links top first."""
    links = tuple(option.of_optional(socket.links).default_value(()))
    return tuple(sorted(links, key=lambda link: link.multi_input_sort_id, reverse=True)) if socket.is_multi_input else links


def new_link(tree: bpy.types.NodeTree, source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, *, verify_limits: bool = True, handle_dynamic_sockets: bool = False) -> Outcome[bpy.types.NodeLink]:
    """Create a native link. Dynamic insertion may replace its endpoint sockets."""
    ports = (source.identifier, target.identifier)

    def answered(link: bpy.types.NodeLink | None) -> Outcome[bpy.types.NodeLink]:
        match link:
            case bpy.types.NodeLink(is_valid=True):
                return Ok(link)
            case bpy.types.NodeLink():
                tree.links.remove(link)
                return Error(Fault.of(BlenderReason.REFUSED, tree.links, ValueError(f"Invalid link between {ports[0]!r} and {ports[1]!r}")))
            case None:
                return Error(Fault.of(Reason.ABSENT, tree.links, member=ports))

    linked: Outcome[bpy.types.NodeLink | None] = catch(tree.links.new, exception=RuntimeError)(source, target, verify_limits=verify_limits, handle_dynamic_sockets=handle_dynamic_sockets).map_error(
        partial(Fault.of, BlenderReason.REFUSED, tree.links)
    )
    return linked.bind(answered)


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
    before = tuple((SocketAddress.of(source), SocketAddress.of(target), link.is_muted) for link in top_first(tree) for _, source, _, target in (endpoints(link),))

    @rollback.callback
    def restore() -> None:
        socket = cache(SocketAddress.socket)
        rows = completed(combined(socket(out), socket(inlet), Ok(muted)).outcome for out, inlet, muted in before)
        unwrap(rows.bind(lambda links: reconcile_links(tree, links, top_first(tree), lambda _: True, restore=True)))


def reconcile_links(
    tree: bpy.types.NodeTree,
    wanted: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...],
    candidates: tuple[bpy.types.NodeLink, ...],
    prune: Callable[[bpy.types.NodeLink], bool],
    /,
    *,
    restore: bool = False,
    handle_dynamic_sockets: bool = False,
) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
    """Matches links by the sockets they join, a link through reroutes by the socket the first starts at, and reorders only those this edit owns."""
    traced = rerouted(tree)
    direct = tuple(((link.from_socket, link.to_socket), link) for link in candidates)
    ends = direct if restore else tuple(((traced(link)[0], link.to_socket), link) for link in candidates)
    matched = matched_items(ends, ((source, target) for source, target, _ in wanted))
    rows = tuple(
        (SocketAddress.of(source), SocketAddress.of(target), muted, link)
        for (source, target, muted), link in zip(wanted, matched, strict=True)
        if link is not None or restore or (source.enabled and target.enabled)
    )
    kept = frozenset(link for *_, link in rows)
    obsolete = tuple(link for link in candidates if link not in kept and prune(link))

    def connect(row: tuple[SocketAddress, SocketAddress, bool | None, bpy.types.NodeLink | None], /) -> Outcome[tuple[bpy.types.NodeLink, bool]]:
        source, target, muted, held = row
        wire = combined(source.socket(), target.socket()).bind(partial(new_link, tree, verify_limits=False, handle_dynamic_sockets=handle_dynamic_sockets)) if held is None else Ok(held)
        return wire.bind(lambda link: write(link, {"is_muted": muted}).map(lambda prior: (link, held is None or bool(prior))) if muted is not None else Ok((link, held is None)))

    def sort(additions: tuple[tuple[bpy.types.NodeLink, bool], ...], /) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
        def socket_key(link: bpy.types.NodeLink) -> int:
            _, _, _, socket = endpoints(link)
            return socket.as_pointer()

        connected = tuple(link for link, _ in reversed(additions))
        multi = (link for link in connected if link.to_socket is not None and link.to_socket.is_multi_input)
        groups = (tuple(items) for _, items in groupby(sorted(multi, key=socket_key), key=socket_key))
        moved = completed(ordered(group) for group in groups if group != tuple(sorted(group, key=lambda link: link.multi_input_sort_id, reverse=True)))
        return moved.map(lambda changed: (connected, bool(obsolete or changed) or any(wrote for _, wrote in additions)))

    return completed(remove_item(tree, link) for link in obsolete).bind(lambda _: completed(map(connect, reversed(rows)))).bind(sort)


def set_links(tree: bpy.types.NodeTree, rows: Iterable[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Gives a tree exactly these links, leaving each that is already there as it is.

    Args:
        tree: Tree whose links are set.
        rows: Output, input and mute flag of every link, `None` keeping the flag it has. Those into one multi-input socket come top first, as `links_of` reads them.
        scope: Puts every link back in its place when it unwinds.

    Returns:
        Whether any link changed.
    """
    with ExitStack() as rollback:
        preserve_links(tree, rollback)
        edit = reconcile_links(tree, tuple(rows), top_first(tree), lambda _: True, restore=True, handle_dynamic_sockets=True)
        return commit(edit.map(lambda done: done[1]), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SocketAddress", "endpoints", "links_of", "new_link", "set_links", "top_first"]
