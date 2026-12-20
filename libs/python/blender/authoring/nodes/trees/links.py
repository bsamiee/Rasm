"""Live node links, native sibling order, and reversible socket addresses."""

from collections.abc import Callable
from functools import cache, partial, reduce
from itertools import groupby

import bpy
from expression import Error, Ok, Option, option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.writes import written
from rasm.nodes.interfaces.collections import matched_items
from rasm.nodes.trees.editing import removed
from rasm.records.faults import completed, Fault, joined, Outcome, Reason


def links_of(socket: bpy.types.NodeSocket) -> tuple[bpy.types.NodeLink, ...]:
    """Returns the links of one socket, an input's links top first."""
    return tuple(option.of_optional(socket.links).default_value(()))


def linked_sockets(
    tree: bpy.types.NodeTree, source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, *, verify_limits: bool = True, handle_dynamic_sockets: bool = False
) -> Outcome[bpy.types.NodeLink]:
    """Create a native link. Dynamic insertion may replace its endpoint sockets."""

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


def top_first(tree: bpy.types.NodeTree, /) -> tuple[bpy.types.NodeLink, ...]:
    """Read links in descending native sibling order."""
    return tuple(sorted(tree.links, key=lambda link: link.multi_input_sort_id, reverse=True))


def restore_links(tree: bpy.types.NodeTree, before: tuple[tuple[SocketAddress, SocketAddress, bool], ...], /) -> Outcome[None]:
    """Restore link occurrences and mute values after the sockets have been restored."""

    @cache
    def socket(port: SocketAddress, /) -> Option[bpy.types.NodeSocket]:
        """Find the live socket again after the interface changes."""
        return port.socket().to_option()

    rows = tuple((source, target, muted) for out, inlet, muted in before for source in socket(out).to_list() for target in socket(inlet).to_list())
    return reconcile_links(tree, rows, top_first(tree), lambda _: True, restore=True).map(lambda _: None)


def reconcile_links(
    tree: bpy.types.NodeTree,
    wanted: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...],
    candidates: tuple[bpy.types.NodeLink, ...],
    prune: Callable[[bpy.types.NodeLink], bool],
    /,
    *,
    restore: bool = False,
) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
    """Match by endpoint occurrence and reorder only the links owned by this edit."""
    matched = matched_items((((link.from_socket, link.to_socket), link) for link in candidates), ((source, target) for source, target, _ in wanted))
    rows = tuple(
        (SocketAddress.of(source), SocketAddress.of(target), muted, link)
        for (source, target, muted), link in zip(wanted, matched, strict=True)
        if link is not None or restore or (source.enabled and target.enabled)
    )
    kept = frozenset(link for *_, link in rows)
    obsolete = tuple(link for link in candidates if link not in kept and prune(link))

    def connect(row: tuple[SocketAddress, SocketAddress, bool | None, bpy.types.NodeLink | None], /) -> Outcome[tuple[bpy.types.NodeLink, bool]]:
        source, target, muted, held = row
        wire = joined(partial(linked_sockets, tree, verify_limits=False), source.socket(), target.socket()) if held is None else Ok(held)
        return wire.bind(lambda link: written(link, ("is_muted",), muted).map(lambda prior: (link, held is None or prior.is_some())) if muted is not None else Ok((link, held is None)))

    def sort(additions: tuple[tuple[bpy.types.NodeLink, bool], ...], /) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
        def socket_key(link: bpy.types.NodeLink) -> int:
            _, _, _, socket = endpoints(link)
            return socket.as_pointer()

        connected = tuple(link for link, _ in reversed(additions))
        multi = (link for link in connected if link.to_socket is not None and link.to_socket.is_multi_input)
        groups = (tuple(items) for _, items in groupby(sorted(multi, key=socket_key), key=socket_key))
        moved = completed(ordered(group) for group in groups if group != tuple(sorted(group, key=lambda link: link.multi_input_sort_id, reverse=True)))
        return moved.map(lambda changed: (connected, bool(obsolete or changed) or any(wrote for _, wrote in additions)))

    return completed(removed(tree, link) for link in obsolete).bind(lambda _: completed(map(connect, reversed(rows)))).bind(sort)


__all__ = ["SocketAddress", "endpoints", "linked_sockets", "links_of", "ordered", "reconcile_links", "restore_links", "top_first"]
