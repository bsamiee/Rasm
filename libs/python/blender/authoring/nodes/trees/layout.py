"""Layered node positions and application to live Blender trees."""

from collections.abc import Callable, Hashable, Iterable, Mapping
from graphlib import CycleError, TopologicalSorter
from itertools import accumulate, chain, groupby
from operator import sub
from typing import Final

import bpy
from expression.extra.result import catch

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import root_in
from rasm.nodes.trees.links import endpoints
from rasm.nodes.trees.ownership import owned
from rasm.records.faults import accumulated, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

LOCATION: Final = Descriptor(root=bpy.types.Node, prop=bpy.types.Node.bl_rna.properties["location_absolute"])

# --- [OPERATIONS] -----------------------------------------------------------------------


@catch(exception=CycleError)
def generations[K: Hashable](feeding: Mapping[K, Iterable[K]], /) -> tuple[tuple[K, ...], ...]:
    """Columns of keys whose sources all sit in earlier columns."""
    sorter = TopologicalSorter(feeding)
    sorter.prepare()

    def ready() -> tuple[K, ...]:
        keys = sorter.get_ready()
        sorter.done(*keys)
        return keys

    return tuple(iter(ready, ()))


def arranged_positions[K: Hashable](
    sizes: Mapping[K, tuple[float, float]],
    links: Iterable[tuple[K, int, K]],
    banded: Callable[[K], Hashable],
    origin: Callable[[K], tuple[float, float]],
    *,
    across: float = 80.0,
    down: float = 20.0,
    band: float = 60.0,
) -> dict[K, tuple[float, float]]:
    """Computes layered top-left positions for boxes over `(source, slot, target)` links, growing right and down from the first box's origin, none for a cycle."""
    order = {key: index for index, key in enumerate(sizes)}
    feeds = {target: tuple((source, slot) for source, slot, _ in incoming) for target, incoming in groupby(sorted(links, key=lambda link: order[link[2]]), key=lambda link: link[2])}
    columns = generations({key: tuple(source for source, _ in feeds.get(key, ())) for key in sizes}).default_value(())
    ordered = tuple(chain.from_iterable(columns))
    if not ordered:
        return {}
    rank = {key: index for index, key in enumerate(ordered)}
    groups = {key: banded(key) for key in ordered}
    left, top = origin(ordered[0])
    placed = tuple(
        (x, sorted(column, key=lambda key: min(((rank[source], slot) for source, slot in feeds.get(key, ())), default=(0, 0))))
        for x, column in zip(accumulate((max(sizes[key][0] for key in column) + across for column in columns), initial=left), columns)
    )
    stacks = tuple(tuple((x, rows) for x, column in placed if (rows := tuple(key for key in column if groups[key] == group))) for group in dict.fromkeys(groups.values()))
    heights = (max(sum(sizes[key][1] + down for key in rows) for _, rows in stack) - down + band for stack in stacks)
    return {
        key: (x, y)
        for stack, start in zip(stacks, accumulate(heights, sub, initial=top))
        for x, rows in stack
        for key, y in zip(rows, accumulate((sizes[key][1] + down for key in rows), sub, initial=start))
    }


def node_size(node: bpy.types.Node, scale: float, /) -> tuple[float, float]:
    """Measured node box in UI units, falling back to native width/height estimates before first draw."""
    width, height = node.dimensions
    rows = 0 if node.hide else sum(socket.enabled and not socket.hide for socket in chain(node.inputs, node.outputs))
    return (width / scale if width > 0.0 else max(node.width, node.bl_width_default), height / scale if height > 0.0 else max(node.height, node.bl_height_default, 40.0 + 22.0 * rows))


def arrange_tree(tree: bpy.types.NodeTree, namespace: str, *, across: float = 80.0, down: float = 20.0, band: float = 60.0, nodes: Iterable[bpy.types.Node] | None = None) -> Outcome[bool]:
    """Arranges owned nodes, or places the supplied nodes beside the rest of the tree, frames wrapping their members."""
    moving = {node.name: node for node in (owned(tree, namespace).values() if nodes is None else nodes) if not isinstance(node, bpy.types.NodeFrame)}
    parents = {node.parent for node in moving.values()}
    beside = () if nodes is None else (node for node in tree.nodes if node.name not in moving and node not in parents)
    scale = root_in(bpy.types.Preferences, bpy.context).map(lambda preferences: preferences.system.ui_scale).default_value(1.0)
    boundary = max((node.location_absolute.x + node_size(node, scale)[0] + across for node in beside), default=None)
    slots = {socket: slot for node in moving.values() for slot, socket in enumerate(node.outputs)}
    links = (
        (source.name, slots[outlet], target.name)
        for link in tree.links
        if link.is_valid
        for source, outlet, target, _ in (endpoints(link),)
        if source != target and outlet in slots and target.name in moving
    )

    def origin(name: str) -> tuple[float, float]:
        at = moving[name].location_absolute
        return (at.x if boundary is None else max(at.x, boundary), at.y)

    positions = arranged_positions({name: node_size(node, scale) for name, node in moving.items()}, links, lambda name: moving[name].parent, origin, across=across, down=down, band=band)
    return accumulated(LOCATION.write(moving[name], at) for name, at in positions.items()).map(lambda rows: any(row.is_some() for row in rows))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LOCATION", "arrange_tree", "arranged_positions"]
