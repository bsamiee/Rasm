"""Nodes a formed surface passes through, put in, moved and taken out by their links alone, so a node of any origin counts."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from itertools import chain
from typing import Final

import bpy
from expression import Error, Ok, Option, option
import msgspec

from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.editing import remove_item, tree_of
from rasm.nodes.trees.links import endpoints, set_links, top_first
from rasm.nodes.trees.traversal import predecessors
from rasm.records.faults import combined, completed, Fault, Outcome, Reason
from rasm.records.mappings import grouped
from rasm.records.transactions import commit
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

GAP: Final = 60.0

# --- [TYPES] ----------------------------------------------------------------------------


class _Wire(msgspec.Struct, frozen=True):
    """Link by the sockets it joins."""

    source: bpy.types.NodeSocket
    target: bpy.types.NodeSocket
    muted: bool = False


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CHAIN]


def surface_socket(node: bpy.types.Node, /, *, output: bool) -> Option[bpy.types.NodeSocket]:
    """Socket that takes a formed surface into a node, or hands it on: its first bundle."""
    sockets = node.outputs if output else node.inputs
    return option.of_optional(next((socket for socket in sockets if isinstance(socket, bpy.types.NodeSocketBundle) and socket.enabled), None))


def shading_node(tree: bpy.types.NodeTree, /) -> Option[bpy.types.Node]:
    """Node that shades a formed surface: the one the material output shows, else any in the tree."""
    output = tree.get_output_node("ALL") if isinstance(tree, bpy.types.ShaderNodeTree) else None
    shown = () if output is None else reachable((output,), predecessors(tree).__getitem__)
    shading = (node for node in (*shown, *tree.nodes) if surface_socket(node, output=False).is_some() and any(isinstance(socket, bpy.types.NodeSocketShader) for socket in node.outputs))
    return option.of_optional(next(shading, None))


def surface_nodes(holder: bpy.types.Material | bpy.types.NodeTree, /) -> Outcome[tuple[bpy.types.Node, ...]]:
    """Nodes the surface of a material passes through before it is shaded, first to last."""
    return tree_of(holder).map(carriers)


def carriers(tree: bpy.types.NodeTree, /) -> tuple[bpy.types.Node, ...]:
    """Nodes the surface of a tree passes through, first to last, along the first input of a node that takes several."""
    feeding = grouped((target, source) for source, _, _, target in map(endpoints, top_first(tree)))
    walked = reachable(shading_node(tree).to_list(), lambda node: surface_socket(node, output=False).map(lambda inlet: feeding.get(inlet, ())).default_value(()))
    return tuple(node for node in reversed(tuple(walked)[1:]) if not isinstance(node, bpy.types.NodeReroute))


# --- [EDITS]


def insert_node(
    node: bpy.types.Node, /, *, after: bpy.types.Node | None = None, before: bpy.types.Node | bpy.types.NodeSocket | None = None, scope: ExitStack | None = None
) -> Outcome[bpy.types.Node]:
    """Puts a node that takes a surface and hands it on into the chain of its material, or moves one that stands there.

    A process, a group an artist made and a stock bundle node are all such nodes. What followed a moved
    node follows the one before it. Nodes that only read a surface, such as Surface Properties, keep
    reading where they did.

    Args:
        node: Node of the material's tree.
        after: Node it follows, in front of everything that one led to.
        before: Node it leads to, or one input of it, as a branch of Blend Surfaces needs. With neither, the node goes last.
        scope: Holds the undo steps when given.

    Returns:
        The node, or a fault with every link as it was, as for a move that would close a circle.
    """

    def edited(tree: bpy.types.NodeTree, inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, /) -> Outcome[bpy.types.Node]:
        order = carriers(tree)
        with ExitStack() as rollback:
            placed = _inserted(tree, _released(_wires(tree), inlet, outlet, _passes), inlet, outlet, after, before).bind(
                lambda wires: set_links(tree, map(msgspec.structs.astuple, wires), scope=rollback).bind(
                    lambda _: _spaced(tree, order, node, next((wire.source.node for wire in wires if wire.target == inlet), None), rollback)
                )
            )
            return commit(placed.map(lambda _: node), rollback, scope)

    return Ok(node) if node in {after, before} else _ends(node).bind(lambda ends: edited(*ends))


def remove_node(node: bpy.types.Node, /) -> Outcome[None]:
    """Takes a node out of the chain of its material and deletes it, whatever read it then reading the node before it."""

    def parted(tree: bpy.types.NodeTree, inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, /) -> Outcome[None]:
        wires = _released(_wires(tree), inlet, outlet, lambda _: True)
        return set_links(tree, map(msgspec.structs.astuple, wires)).bind(lambda _: remove_item(tree, node))

    return _ends(node).bind(lambda ends: parted(*ends))


def _ends(node: bpy.types.Node, /) -> Outcome[tuple[bpy.types.NodeTree, bpy.types.NodeSocket, bpy.types.NodeSocket]]:
    """Tree of a node and the sockets a surface enters and leaves it by."""
    tree = node.id_data
    held = Ok(tree) if isinstance(tree, bpy.types.NodeTree) else Error(Fault.of(Reason.ABSENT, node, member=bpy.types.NodeTree))
    inlet = surface_socket(node, output=False).to_result_with(partial(Fault.of, Reason.ABSENT, node, member="surface input"))
    outlet = surface_socket(node, output=True).to_result_with(partial(Fault.of, Reason.ABSENT, node, member="surface output"))
    return combined(held, inlet, outlet).outcome


def _passes(socket: bpy.types.NodeSocket, /) -> bool:
    """Whether the node of a socket hands its surface on, shades it or takes it apart, in place of only reading it."""
    node = socket.node
    handed = () if node is None else (isinstance(outlet, bpy.types.NodeSocketBundle | bpy.types.NodeSocketShader) for outlet in node.outputs)
    return isinstance(node, bpy.types.NodeSeparateBundle) or any(handed)


def _wires(tree: bpy.types.NodeTree, /) -> tuple[_Wire, ...]:
    return tuple(_Wire(source, target, link.is_muted) for link in top_first(tree) for _, source, _, target in (endpoints(link),))


def _released(wires: tuple[_Wire, ...], inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, follows: Callable[[bpy.types.NodeSocket], bool], /) -> tuple[_Wire, ...]:
    """Links without a node, those of its readers that follow the chain starting at the node before it."""
    source = next((wire.source for wire in wires if wire.target == inlet), None)

    def passed(wire: _Wire, /) -> tuple[_Wire, ...]:
        if wire.target == inlet and wire.source == source:
            return ()
        if wire.source == outlet and follows(wire.target):
            return () if source is None else (msgspec.structs.replace(wire, source=source),)
        return (wire,)

    return tuple(chain.from_iterable(map(passed, wires)))


def _inserted(
    tree: bpy.types.NodeTree, wires: tuple[_Wire, ...], inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket, after: bpy.types.Node | None, before: bpy.types.Node | bpy.types.NodeSocket | None, /
) -> Outcome[tuple[_Wire, ...]]:
    """Links with a node between a source and what follows it."""
    follower = shading_node(tree).to_optional() if after is None and before is None else before
    target = surface_socket(follower, output=False).to_optional() if isinstance(follower, bpy.types.Node) else follower
    source = surface_socket(after, output=True).to_optional() if after is not None else next((wire.source for wire in wires if wire.target == target), None)
    if (after is not None and source is None) or (after is None and target is None):
        return Error(Fault.of(Reason.ABSENT, after or follower or tree, member="surface"))
    led = tuple(wire for wire in wires if wire.source == source and (_passes(wire.target) if target is None else wire.target == target))
    if after is not None and target is not None and not led:
        return Error(Fault.of(Reason.OUTSIDE, before, after, member="the surface of the node before it"))
    fed = () if source is None else (_Wire(source, inlet),)
    opened = () if led or target is None else (_Wire(outlet, target),)
    return Ok((*(msgspec.structs.replace(wire, source=outlet) if wire in led else wire for wire in wires), *fed, *opened))


def _spaced(tree: bpy.types.NodeTree, before: tuple[bpy.types.Node, ...], node: bpy.types.Node, lead: bpy.types.Node | None, rollback: ExitStack, /) -> Outcome[object]:
    """Gives nodes that changed places each other's positions, and a node that came in one beside its lead, what lies behind moving aside."""
    order = carriers(tree)
    if node in before and frozenset(before) == frozenset(order):
        places = tuple(tuple(held.location_absolute) for held in before)
        return completed(write(held, {"location_absolute": place}, scope=rollback).map(bool) for held, place, prior in zip(order, places, before, strict=True) if held != prior)
    if lead is None:
        return Ok(None)
    x, y = lead.location_absolute
    behind = tuple(other for other in tree.nodes if other not in {node, lead} and other.parent is None and other.location_absolute.x > x)
    aside = (write(other, {"location": (other.location.x + node.width + GAP, other.location.y)}, scope=rollback).map(bool) for other in behind)
    return completed((*aside, write(node, {"location_absolute": (x + lead.width + GAP, y)}, scope=rollback).map(bool)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["insert_node", "remove_node", "surface_nodes"]
