"""Layered node positions and application to live Blender trees."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from graphlib import CycleError, TopologicalSorter
from itertools import accumulate, chain, groupby, starmap
from operator import sub
from typing import Final

import bpy

from rasm.records.faults import accumulated, Outcome

from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import Descriptor
from ..data.rna.paths import root_in
from .addressing import owned
from .trees import endpoints

# --- [CONSTANTS] ----------------------------------------------------------------------------

LOCATION: Final = Descriptor(root=bpy.types.Node, prop=bpy.types.Node.bl_rna.properties["location_absolute"])

# --- [OPERATIONS] ---------------------------------------------------------------------------


def placeable_nodes(tree: bpy.types.NodeTree, identity: Identity) -> dict[str, bpy.types.Node]:
    """Owned nodes a layout places, leaving frames to wrap their members, keyed by node name."""
    return {node.name: node for node in owned(tree, identity).values() if not isinstance(node, bpy.types.NodeFrame)}


def node_size(node: bpy.types.Node, scale: float) -> tuple[float, float]:
    """Measured node box in UI units, falling back to native width/height estimates before first draw."""
    measured = node.dimensions
    width, height = measured.x, measured.y
    rows = sum(socket.enabled and not socket.hide for socket in chain(node.inputs, node.outputs)) if height == 0.0 and not node.hide else 0
    return (width / scale if width > 0.0 else max(node.width, node.bl_width_default), height / scale if height > 0.0 else max(node.height, node.bl_height_default, 40.0 + 22.0 * rows))


def arranged_positions[K: Hashable](
    sizes: Mapping[K, tuple[float, float]],
    links: Iterable[tuple[K, int, K]],
    banded: Callable[[K], Hashable],
    origin: Callable[[K], tuple[float, ...]],
    *,
    across: float = 80.0,
    down: float = 20.0,
    band: float = 60.0,
) -> dict[K, tuple[float, float]]:
    """Computes layered top-left positions for boxes over acyclic `(source, slot, target)` links, growing right and down from the first box's origin."""
    if not sizes:
        return {}
    order = {key: index for index, key in enumerate(sizes)}
    feeds = {target: tuple((source, slot) for source, slot, _ in incoming) for target, incoming in groupby(sorted(links, key=lambda link: order[link[2]]), key=lambda link: link[2])}
    sorter: TopologicalSorter[K] = TopologicalSorter({key: (source for source, _ in feeds.get(key, ())) for key in sizes})
    try:
        sorter.prepare()
    except CycleError:
        return {}

    def settled() -> tuple[K, ...]:
        ready = sorter.get_ready()
        sorter.done(*ready)
        return ready

    columns = tuple(iter(settled, ()))
    ordered = tuple(chain.from_iterable(columns))
    position = {key: index for index, key in enumerate(ordered)}
    left, top = origin(ordered[0])[:2] if ordered else (0.0, 0.0)
    advances = accumulate((max(sizes[key][0] for key in column) + across for column in columns), initial=left)
    entries = tuple((banded(key), x, key) for x, column in zip(advances, columns) for key in column)
    bands = {group: index for index, group in enumerate(dict.fromkeys(group for group, _, _ in entries))}
    positions = {place: index for index, place in enumerate(dict.fromkeys((group, x) for group, x, _ in entries))}
    stacks = tuple(
        tuple((x, tuple(key for _, _, key in placed)) for x, placed in groupby(members, key=lambda row: row[1]))
        for _, members in groupby(sorted(entries, key=lambda row: (bands[row[0]], positions[row[:2]])), key=lambda row: row[0])
    )
    tops = accumulate((max(sum(sizes[key][1] for key in keys) + down * (len(keys) - 1) for _, keys in stack) + band for stack in stacks), sub, initial=top)
    return {
        key: (x, y)
        for stack, start in zip(stacks, tops)
        for x, keys in stack
        for rows in (sorted(keys, key=lambda row: min(((position[source], slot) for source, slot in feeds.get(row, ())), default=(0, 0))),)
        for key, y in zip(rows, accumulate((sizes[row][1] + down for row in rows), sub, initial=start))
    }


def compute_moves(
    tree: bpy.types.NodeTree, marked: Mapping[str, bpy.types.Node], /, *, across: float, down: float, band: float, beside: Iterable[bpy.types.Node] = ()
) -> Iterable[tuple[bpy.types.Node, tuple[float, float]]]:
    scale = root_in(bpy.types.Preferences, bpy.context).map(lambda preferences: preferences.system.ui_scale).default_value(1.0)
    sizes = {name: node_size(node, scale) for name, node in marked.items()}
    slots = {socket: slot for node in marked.values() for slot, socket in enumerate(node.outputs)}
    links = (
        (source.name, slots[outlet], target.name)
        for link in tree.links
        if link.is_valid
        for source, outlet, target, _ in (endpoints(link),)
        if source != target and outlet in slots and target.name in marked
    )
    boundary = max((node.location_absolute.x + node_size(node, scale)[0] + across for node in beside), default=None)

    def origin(name: str) -> tuple[float, float]:
        at = marked[name].location_absolute
        return (at.x if boundary is None else max(at.x, boundary), at.y)

    arranged = arranged_positions(sizes, links, lambda name: marked[name].parent, origin, across=across, down=down, band=band)
    return ((marked[name], at) for name, at in arranged.items() if not LOCATION.equal(LOCATION.read(marked[name]), at))


def node_moves(tree: bpy.types.NodeTree, identity: Identity, *, across: float = 80.0, down: float = 20.0, band: float = 60.0) -> tuple[tuple[str, tuple[float, float]], ...]:
    """Changed positions by node name."""
    return tuple((node.name, at) for node, at in compute_moves(tree, placeable_nodes(tree, identity), across=across, down=down, band=band))


def arrange_tree(tree: bpy.types.NodeTree, identity: Identity, *, across: float = 80.0, down: float = 20.0, band: float = 60.0, nodes: Iterable[bpy.types.Node] | None = None) -> Outcome[bool]:
    """Arranges owned nodes, or places the supplied nodes beside the rest of the tree."""
    moving = placeable_nodes(tree, identity) if nodes is None else {node.name: node for node in nodes if not isinstance(node, bpy.types.NodeFrame)}
    parents = {node.parent for node in moving.values()}
    beside = () if nodes is None else (node for node in tree.nodes if node.name not in moving and node not in parents)
    moves = compute_moves(tree, moving, across=across, down=down, band=band, beside=beside)
    return accumulated(starmap(LOCATION.write, moves)).map(lambda rows: any(row.is_some() for row in rows))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["LOCATION", "arrange_tree", "arranged_positions", "node_moves"]
