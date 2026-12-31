"""Layered node positions and application to live Blender trees."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from graphlib import CycleError, TopologicalSorter
from itertools import accumulate, chain
import math
from operator import sub
from typing import Final

import bpy
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import endpoints
from rasm.records.faults import accumulated, Outcome
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

LOCATION: Final = Descriptor(root=bpy.types.Node, prop=bpy.types.Node.bl_rna.properties["location_absolute"])

# --- [TYPES] ----------------------------------------------------------------------------


class Spacing(msgspec.Struct, frozen=True, kw_only=True):
    """Gaps between columns, boxes of a column and bands, with the header and socket rows a node takes before its first draw, in UI units."""

    across: float = 80.0
    down: float = 20.0
    band: float = 60.0
    header: float = 40.0
    row: float = 22.0


SPACING: Final = Spacing()

# --- [OPERATIONS] -----------------------------------------------------------------------


def arrange_tree(tree: bpy.types.NodeTree, namespace: str, *, spacing: Spacing = SPACING, nodes: Iterable[bpy.types.Node] | None = None) -> Outcome[bool]:
    """Arranges owned nodes, frames wrapping their members, or places supplied nodes above the first of the rest that reads them, right of the tree where none does."""
    scale = context_member(bpy.context, bpy.types.Preferences).to_option().map(lambda preferences: preferences.system.ui_scale).default_value(1.0)
    chosen = tuple(KeyedTree.of(tree, namespace).nodes.values() if nodes is None else nodes)
    enclosed = frozenset(reachable(chosen, lambda node: () if node.parent is None else (node.parent,)))
    rest = tuple(node for node in tree.nodes if nodes is not None and node not in enclosed)
    sizes = {node: node_size(node, scale, spacing) for node in chosen if not isinstance(node, bpy.types.NodeFrame)}
    slots = {socket: slot for node in sizes for slot, socket in enumerate(node.outputs)}
    wires = tuple(endpoints(link) for link in tree.links if link.is_valid)
    links = ((source, slots[outlet], target) for source, outlet, target, _ in wires if source != target and outlet in slots and target in sizes)
    positions = arranged_positions(sizes, links, lambda node: node.parent, lambda node: node.location_absolute.to_tuple(), spacing=spacing)

    def offset() -> tuple[float, float]:
        """Moves the supplied nodes as one block clear of the rest."""
        reader = min((target.location_absolute.to_tuple() for source, _, target, _ in wires if source in sizes and target in rest), default=None)
        if reader is None:
            edge = max((node.location_absolute.x + node_size(node, scale, spacing)[0] + spacing.across for node in rest), default=-math.inf)
            return max(edge - min(x for x, _ in positions.values()), 0.0), 0.0
        right, bottom = max(x + sizes[node][0] for node, (x, _) in positions.items()), min(y - sizes[node][1] for node, (_, y) in positions.items())
        return reader[0] - spacing.across - right, reader[1] + spacing.band - bottom

    across, up = offset() if positions and rest else (0.0, 0.0)
    return accumulated(LOCATION.write(node, (x + across, y + up)) for node, (x, y) in positions.items()).map(any)


def arranged_positions[K: Hashable](
    sizes: Mapping[K, tuple[float, float]], links: Iterable[tuple[K, int, K]], banded: Callable[[K], Hashable], origin: Callable[[K], tuple[float, float]], *, spacing: Spacing = SPACING
) -> dict[K, tuple[float, float]]:
    """Computes layered top-left positions for boxes over `(source, slot, target)` links, growing right and down from the first box's origin, none for a cycle."""
    feeds = grouped((target, (source, slot)) for source, slot, target in links)
    sorter = TopologicalSorter({key: tuple(source for source, _ in feeds.get(key, ())) for key in sizes})

    def column() -> tuple[K, ...]:
        """Boxes whose sources all sit in earlier columns."""
        ready = sorter.get_ready()
        sorter.done(*ready)
        return ready

    try:
        sorter.prepare()
    except CycleError:
        return {}
    columns = tuple(iter(column, ()))
    rank = {key: index for index, key in enumerate(chain.from_iterable(columns))}

    def first_feed(key: K) -> tuple[int, int]:
        return min(((rank[source], slot) for source, slot in feeds.get(key, ())), default=(0, 0))

    left, top = next(map(origin, rank), (0.0, 0.0))
    lefts = accumulate((max(sizes[key][0] for key in keys) + spacing.across for keys in columns), initial=left)
    bands = grouped((banded(key), (x, key)) for x, keys in zip(lefts, columns) for key in sorted(keys, key=first_feed))
    stacks = tuple(map(grouped, bands.values()))
    heights = (max(sum(sizes[key][1] + spacing.down for key in keys) for keys in stack.values()) - spacing.down + spacing.band for stack in stacks)
    return {
        key: (x, y)
        for stack, start in zip(stacks, accumulate(heights, sub, initial=top))
        for x, keys in stack.items()
        for key, y in zip(keys, accumulate((sizes[key][1] + spacing.down for key in keys), sub, initial=start))
    }


def node_size(node: bpy.types.Node, scale: float, spacing: Spacing, /) -> tuple[float, float]:
    """Drawn node box in UI units, or an estimate over its socket rows before the first draw."""
    width, height = node.dimensions.to_tuple()
    if height > 0.0:
        return width / scale, height / scale
    rows = 0 if node.hide else sum(socket.enabled and not socket.hide for socket in chain(node.inputs, node.outputs))
    return max(node.width, node.bl_width_default), max(node.height, node.bl_height_default, spacing.header + spacing.row * rows)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Spacing", "arrange_tree"]
