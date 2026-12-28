"""Nodes a value passes through in turn, put in, moved and taken out by their links alone, so a node of any origin counts."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.datablocks.rna.structs import owning_id
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.editing import remove_item
from rasm.nodes.trees.links import endpoints, set_links, SocketAddress, top_first
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import grouped, reachable
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------

type Wire = tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool]


class Chain(msgspec.Struct, frozen=True, kw_only=True):
    """Kind of chain: a surface that processes form, a picture that filters change.

    A node takes the value in by its first input that `carries` it, and hands it on by its first such
    output. Further inputs join other chains to it. `end` finds the input a tree shows the value by.
    An input that `follows` the chain moves along with it, any other goes on reading the node it reads.
    """

    carries: Callable[[bpy.types.NodeSocket], bool]
    end: Callable[[bpy.types.NodeTree], bpy.types.NodeSocket | None] = lambda _tree: None
    follows: Callable[[bpy.types.NodeSocket], bool] = lambda _socket: True
    gap: float = 80.0

    # --- [READS]

    def socket(self, node: bpy.types.Node, /, *, output: bool = False) -> bpy.types.NodeSocket | None:
        """Socket a value enters a node by, or leaves it by."""
        return next((socket for socket in (node.outputs if output else node.inputs) if socket.enabled and self.carries(socket)), None)

    def nodes(self, tree: bpy.types.NodeTree, /) -> tuple[bpy.types.Node, ...]:
        """Nodes a value passes through before the end, first to last, along the first input of a node that takes several."""
        return self._upstream(tree, self.end(tree))

    def run(self, node: bpy.types.Node, /) -> tuple[bpy.types.Node, ...]:
        """Nodes of the chain a node stands in, up to the end or to the node that joins it to another chain."""
        tree = node.id_data
        shown = self.nodes(tree) if isinstance(tree, bpy.types.NodeTree) else ()
        if node in shown or not isinstance(tree, bpy.types.NodeTree):
            return shown or (node,)
        readers = grouped((source, target) for source, target, _ in _wires(tree))

        def onward(held: bpy.types.Node, /) -> tuple[bpy.types.Node, ...]:
            outlet = self.socket(held, output=True)
            led = (target for target in (() if outlet is None else readers.get(outlet, ())) if self.follows(target))
            joined = (target.node for target in led if target.node is not None and target == self.socket(target.node) and self.socket(target.node, output=True) is not None)
            return tuple(joined)[:1]

        return (*self._upstream(tree, self.socket(node)), *_visible(reachable((node,), onward)))

    def _upstream(self, tree: bpy.types.NodeTree, inlet: bpy.types.NodeSocket | None, /) -> tuple[bpy.types.Node, ...]:
        feeding = grouped((target, source.node) for source, target, _ in _wires(tree) if source.node is not None)

        def before(entry: bpy.types.NodeSocket | None, /) -> tuple[bpy.types.Node, ...]:
            return () if entry is None else feeding.get(entry, ())[:1]

        return _visible(reversed(tuple(reachable(before(inlet), lambda node: before(self.socket(node))))))

    # --- [EDITS]

    def insert(
        self, node: bpy.types.Node, /, *, after: bpy.types.Node | bpy.types.NodeSocket | None = None, before: bpy.types.Node | bpy.types.NodeSocket | None = None, scope: ExitStack | None = None
    ) -> Outcome[bpy.types.Node]:
        """Puts a node into a chain, or moves one that stands in it, what followed a moved node then following the one before it.

        Links keep their mute flags and their places on a multi-input socket. Nodes that changed places
        swap positions, and one that came in goes beside the node it follows, what lies behind moving aside.

        Args:
            node: Node with an input and an output that carry the value.
            after: Node it follows, or one output of it, in front of everything that one led to.
            before: Node it leads to, or one input of it, as a chain joined to another needs. With neither, the node goes last.
            scope: Holds the undo steps when given.

        Returns:
            The node, or a fault with every link as it was, as for a move that would close a circle.
        """

        def port(held: bpy.types.Node | bpy.types.NodeSocket | None, /, *, output: bool) -> bpy.types.NodeSocket | None:
            return self.socket(held, output=output) if isinstance(held, bpy.types.Node) else held

        def placed(tree: bpy.types.NodeTree, inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, /) -> Outcome[bpy.types.Node]:
            prior, rows = self.run(node), _without(_wires(tree), inlet, outlet, self.follows)
            target = self.end(tree) if after is None and before is None else port(before, output=False)
            source = port(after, output=True) if after is not None else next((out for out, entry, _ in rows if entry == target), None)
            if (target if after is None else source) is None:
                return Error(Fault.of(Reason.ABSENT, after or before or tree, member="a socket that carries the value"))
            led = frozenset(entry for out, entry, _ in rows if out == source and (self.follows(entry) if target is None else entry == target))
            if after is not None and target is not None and not led:
                return Error(Fault.of(Reason.OUTSIDE, before, after, member="the value of the node before it"))
            kept = ((outlet if out == source and entry in led else out, entry, muted) for out, entry, muted in rows)
            fed = () if source is None else ((source, inlet, False),)
            opened = () if led or target is None else ((outlet, target, False),)
            with ExitStack() as rollback:
                if source is not None:
                    address, hidden = SocketAddress.of(source), source.hide
                    rollback.callback(lambda: address.socket().bind(lambda socket: write(socket, {"hide": hidden})))
                linked = set_links(tree, (*kept, *fed, *opened), scope=rollback)
                arranged = linked.bind(lambda _: self._arranged(tree, node, prior, None if source is None else source.node, None if target is None else target.node, rollback, aside=bool(led)))
                return commit(arranged.map(lambda _: node), rollback, scope)

        return Ok(node) if node in {after, before} else self._ends(node).bind(lambda ends: placed(*ends))

    def move(self, node: bpy.types.Node, offset: int, /, *, scope: ExitStack | None = None) -> Outcome[bpy.types.Node]:
        """Moves a node by a number of places along its chain, as far as the chain goes."""
        run = self.run(node)
        others, at = tuple(held for held in run if held != node), run.index(node)
        match min(max(at + offset, 0), len(others)):
            case place if place < at:
                return self.insert(node, before=others[place], scope=scope)
            case place if place > at:
                return self.insert(node, after=others[place - 1], scope=scope)
            case _:
                return Ok(node)

    def remove(self, node: bpy.types.Node, /) -> Outcome[None]:
        """Takes a node out of its chain and deletes it, whatever read it then reading the node before it."""

        def parted(tree: bpy.types.NodeTree, inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, /) -> Outcome[None]:
            return set_links(tree, _without(_wires(tree), inlet, outlet, lambda _: True)).bind(lambda _: remove_item(tree, node))

        return self._ends(node).bind(lambda ends: parted(*ends))

    def _ends(self, node: bpy.types.Node, /) -> Outcome[tuple[bpy.types.NodeTree, bpy.types.NodeSocket, bpy.types.NodeSocket]]:
        """Tree of a node and the sockets a value enters and leaves it by."""
        tree = owning_id(node, bpy.types.NodeTree).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
        inlet, outlet = (
            option.of_optional(self.socket(node, output=output)).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=f"an {side} that carries the value"))
            for output, side in ((False, "input"), (True, "output"))
        )
        return combined(tree, inlet, outlet).outcome

    def _arranged(
        self, tree: bpy.types.NodeTree, node: bpy.types.Node, prior: tuple[bpy.types.Node, ...], lead: bpy.types.Node | None, follower: bpy.types.Node | None, rollback: ExitStack, /, *, aside: bool
    ) -> Outcome[object]:
        order = self.run(node)
        if len(prior) > 1 and frozenset(prior) == frozenset(order):
            places = tuple(held.location_absolute.to_tuple() for held in prior)
            return completed(write(held, {"location_absolute": place}, scope=rollback).map(bool) for held, place, former in zip(order, places, prior, strict=True) if held != former)
        beside, shift = lead or follower, node.width + self.gap
        if beside is None:
            return Ok(None)
        x, y = beside.location_absolute
        behind = (other for other in tree.nodes if aside and other.parent is None and other not in {node, lead} and other.location_absolute.x > x)
        moved = tuple(write(other, {"location": (other.location.x + shift, other.location.y)}, scope=rollback).map(bool) for other in tuple(behind))
        return completed((*moved, write(node, {"location_absolute": (x - shift if lead is None else x + beside.width + self.gap, y)}, scope=rollback).map(bool)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _wires(tree: bpy.types.NodeTree, /) -> tuple[Wire, ...]:
    """Links of a tree by the sockets they join, those into one multi-input socket top first."""
    return tuple((source, target, link.is_muted) for link in top_first(tree) for _, source, _, target in (endpoints(link),))


def _without(rows: tuple[Wire, ...], inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, follows: Callable[[bpy.types.NodeSocket], bool], /) -> tuple[Wire, ...]:
    """Links around a node, those of its readers that follow the chain starting at the node before it."""
    source = next((out for out, entry, _ in rows if entry == inlet), None)
    held = tuple(row for row in rows if row[0] != source or row[1] != inlet)
    if source is None:
        return tuple((out, entry, muted) for out, entry, muted in held if out != outlet or not follows(entry))
    return tuple((source if out == outlet and follows(entry) else out, entry, muted) for out, entry, muted in held)


def _visible(nodes: Iterable[bpy.types.Node], /) -> tuple[bpy.types.Node, ...]:
    return tuple(node for node in nodes if not isinstance(node, bpy.types.NodeReroute))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Chain"]
