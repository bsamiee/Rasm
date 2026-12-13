"""Node editor edits: owned group insertion into an edited tree under rollback of links and selection, node-space measurement, and deferred layered placement of owned nodes."""

from collections import deque
from collections.abc import Callable, Generator, Hashable, Iterable, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial
from graphlib import TopologicalSorter
from itertools import accumulate, chain, filterfalse, groupby
from operator import sub
from types import MappingProxyType
from typing import ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option
from expression.collections import Block
from expression.extra.result import traverse
import msgspec

from rasm.records import accumulated, Fault, Outcome, paired, Reason

from ...data._ids.ownership import retained, tracked
from ...data._ids.store import Handle, holder
from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions, Tier
from ...data._rna.descriptors import Descriptor, Value, written
from ...data._rna.paths import root_in
from ...nodes._addressing import InterfaceKeys, owned
from ...nodes._trees import created, endpoints, group_set, linked_sockets, links_of, native, ordered, tree_of
from ...nodes.changes import made, NodeGroup, valued
from ...ui._drawing.handlers import draw_handler

# --- [CONSTANTS] ------------------------------------------------------------------------

LOCATION: Final = Descriptor(root=bpy.types.Node, prop=bpy.types.Node.bl_rna.properties["location_absolute"])

# --- [MODELS] ---------------------------------------------------------------------------


class Arranger(msgspec.Struct, frozen=True, kw_only=True):
    """Registration row arranging owned nodes on each editor draw, under gaps between columns, between rows, and between bands."""

    across: ClassVar[float] = 80.0
    down: ClassVar[float] = 20.0
    band: ClassVar[float] = 60.0

    def arranged[K: Hashable](
        self, sizes: Mapping[K, tuple[float, float]], links: Iterable[tuple[K, int, K]], banded: Callable[[K], Hashable], origin: Callable[[K], tuple[float, ...]]
    ) -> dict[K, tuple[float, float]]:
        """Returns the top left corner per box of `(width, height)` size, at least one, columns by depth over acyclic (source, slot, target) links, rows by source slot order, one band's boxes stacked together, growing right and down from the first box's origin."""
        order = {key: index for index, key in enumerate(sizes)}
        feeds = {target: tuple((source, slot) for source, slot, _ in incoming) for target, incoming in groupby(sorted(links, key=lambda link: order[link[2]]), key=lambda link: link[2])}
        sorter = TopologicalSorter({key: (source for source, _ in feeds.get(key, ())) for key in sizes})
        sorter.prepare()

        def settled() -> tuple[K, ...]:
            ready = sorter.get_ready()
            sorter.done(*ready)
            return ready

        columns = tuple(iter(settled, ()))
        position = {key: index for index, key in enumerate(chain.from_iterable(columns))}
        left, top = origin(columns[0][0])
        advances = accumulate((max(sizes[key][0] for key in column) + self.across for column in columns), initial=left)
        entries = tuple((banded(key), x, key) for x, column in zip(advances, columns) for key in column)
        bands = {band: index for index, band in enumerate(dict.fromkeys(band for band, _, _ in entries))}
        positions = {place: index for index, place in enumerate(dict.fromkeys((band, x) for band, x, _ in entries))}
        stacks = tuple(
            tuple((x, tuple(key for _, _, key in placed)) for x, placed in groupby(members, key=lambda row: row[1]))
            for _, members in groupby(sorted(entries, key=lambda row: (bands[row[0]], positions[row[:2]])), key=lambda row: row[0])
        )
        tops = accumulate((max(sum(sizes[key][1] for key in keys) + self.down * (len(keys) - 1) for _, keys in stack) + self.band for stack in stacks), sub, initial=top)
        return {
            key: (x, y)
            for stack, start in zip(stacks, tops)
            for x, keys in stack
            for rows in (sorted(keys, key=lambda row: min(((position[source], slot) for source, slot in feeds.get(row, ())), default=(0, 0))),)
            for key, y in zip(rows, accumulate((sizes[row][1] + self.down for row in rows), sub, initial=start))
        }

    def moves(self, tree: bpy.types.NodeTree, identity: Identity) -> tuple[tuple[str, tuple[float, float]], ...]:
        """Returns changed owned node positions once every owned node draws."""
        marked = _placeable(tree, identity)
        slots = {socket: slot for node in marked.values() for slot, socket in enumerate(node.outputs)}
        links = (
            (source.name, slots[outlet], target.name)
            for link in tree.links
            if link.is_valid
            for source, outlet, target, _ in (endpoints(link),)
            if source != target and outlet in slots and target.name in marked
        )
        return tuple(
            (name, at)
            for preferences in root_in(bpy.types.Preferences, bpy.context).to_list()
            for scale in (preferences.system.ui_scale,)
            for sizes in ({name: (node.dimensions.x / scale, node.dimensions.y / scale) for name, node in marked.items()},)
            if min((side for size in sizes.values() for side in size), default=0.0) > 0.0
            for name, at in self.arranged(sizes, links, lambda name: marked[name].parent, lambda name: marked[name].location_absolute.to_tuple()).items()
            if not LOCATION.equal(LOCATION.read(marked[name]), at)
        )

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Registers the node editor draw hook queueing owned node positions."""

        def moved(held: Handle[bpy.types.ID], places: tuple[tuple[str, tuple[float, float]], ...]) -> Outcome[Option[str]]:
            return (
                held
                .resolve()
                .bind(tree_of)
                .bind(lambda tree: accumulated(LOCATION.write(nodes[name], at) for nodes in (_placeable(tree, identity),) for name, at in places if name in nodes))
                .map(lambda _: NOTHING)
            )

        @contextmanager
        def drawn() -> Generator[Outcome[None]]:
            with identity.reports.deferred(moved) as later:

                def drew() -> None:
                    context = bpy.context
                    match context.space_data, context.window:
                        case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree(is_editable=True) as tree), bpy.types.Window() as window if not window.modal_operators and (
                            places := self.moves(tree, identity)
                        ):
                            holder(tree).map(lambda found: later(Handle.of(found), places))

                with draw_handler(bpy.types.SpaceNodeEditor, drew, "WINDOW", "POST_VIEW") as added:
                    yield added

        return ((Tier.DRAW_HANDLERS, drawn()),)


# --- [OPERATIONS] -----------------------------------------------------------------------


def inserted(
    tree: bpy.types.NodeTree, after: Option[bpy.types.Node], cursor: tuple[float, float], group: NodeGroup, identity: Identity, *, inputs: Mapping[Key, Value] = MappingProxyType({})
) -> Outcome[bpy.types.Node]:
    """Splices group after a node's first enabled output, routing each consumer link through group, at the cursor when no node leads.

    Args:
        tree: Edited tree (a node editor's `edit_tree`).
        after: Node the group follows (the selected active node).
        cursor: Canvas position the group takes when no node leads.
        group: Owned group to make and place.
        identity: Extension owning the group.
        inputs: Group node input values by interface item key.

    Returns:
        Placed group node, selected and active. `Error` of make, link, or write faults, every edit rolled back.
    """
    selected, active = tuple((node, node.select) for node in tree.nodes), tree.nodes.active
    resources = ExitStack()

    def reselected() -> None:
        deque((setattr(node, "select", state) for node, state in selected), maxlen=0)
        tree.nodes.active = active

    def linked_into(target: bpy.types.NodeSocket, incoming: tuple[bpy.types.NodeLink | tuple[bpy.types.NodeSocket, bool], ...]) -> Outcome[None]:
        current = links_of(target)
        original = tuple((endpoints(link)[1], link.is_valid, link.is_muted) for link in current)
        hidden = tuple((socket, socket.hide) for socket in (target, *(source for source, _, _ in original), *(each[0] for each in incoming if isinstance(each, tuple))))

        def relinked() -> None:
            def restored(entry: tuple[bpy.types.NodeSocket, bool, bool]) -> None:
                source, valid, muted = entry
                match tree.links.new(source, target, verify_limits=False):
                    case bpy.types.NodeLink() as link:
                        link.is_valid, link.is_muted = valid, muted
                    case None:
                        pass

            deque(map(tree.links.remove, links_of(target)), maxlen=0)
            deque(map(restored, reversed(original)), maxlen=0)
            deque((setattr(socket, "hide", state) for socket, state in hidden), maxlen=0)

        def linked(each: bpy.types.NodeLink | tuple[bpy.types.NodeSocket, bool]) -> Outcome[bpy.types.NodeLink]:
            match each:
                case bpy.types.NodeLink() as kept:
                    return Ok(kept)
                case source, muted:
                    return linked_sockets(tree, source, target, verify_limits=False, handle_dynamic_sockets=True).bind(lambda link: written(link, ("is_muted",), muted).map(lambda _: link))

        resources.callback(relinked)
        deque(map(tree.links.remove, filterfalse(incoming.__contains__, current)), maxlen=0)
        return traverse(linked, Block.of_seq(incoming)).bind(lambda links: ordered(endpoints(links.head())[3], tuple(links)))

    def spliced(owned: bpy.types.NodeTree, node: bpy.types.Node) -> Outcome[bpy.types.Node]:
        at = after.map(lambda lead: (lead.location_absolute.x + lead.width + Arranger.across, lead.location_absolute.y)).default_value(cursor)

        def rerouted(source: bpy.types.NodeSocket) -> Outcome[None]:
            def socket(sockets: Iterable[bpy.types.NodeSocket]) -> Outcome[bpy.types.NodeSocket]:
                return Block.of_seq(sockets).filter(lambda each: each.enabled and each.type == source.type).try_head().to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=source.type))

            links = tuple(link for link in links_of(source) if link.is_valid)
            targets = dict.fromkeys(endpoints(link)[3] for link in links)
            return paired(socket(node.inputs), socket(node.outputs)).bind(
                lambda pair: linked_into(pair[0], ((source, False),)).bind(
                    lambda _: accumulated(linked_into(target, tuple((pair[1], link.is_muted) if link in links else link for link in links_of(target))) for target in targets).map(lambda _: None)
                )
            )

        def activated(_: object) -> bpy.types.Node:
            tree.nodes.active = node
            return node

        return (
            group_set(node, owned)
            .bind(lambda _: valued(node.inputs, inputs, InterfaceKeys.of(owned, identity).sockets))
            .bind(lambda _: after.bind(lambda lead: Block.of_seq(lead.outputs).filter(lambda each: each.enabled).try_head()).map(rerouted).default_value(Ok(None)))
            .bind(lambda _: LOCATION.write(node, at))
            .bind(lambda _: accumulated(written(each, ("select",), each == node) for each in tree.nodes))
            .map(activated)
        )

    with resources:
        resources.callback(reselected)
        return retained(
            native(type(tree), bpy.types.ShaderNodeGroup).bind(
                lambda kind: made(group, identity).bind(lambda owned: tracked(resources, tree.nodes.remove, created(tree, kind)).bind(partial(spliced, owned)))
            ),
            resources,
        )


def _placeable(tree: bpy.types.NodeTree, identity: Identity) -> dict[str, bpy.types.Node]:
    """Owned nodes a layout places, frames left to wrap their members, by node name."""
    return {node.name: node for node in owned(tree, identity).values() if not isinstance(node, bpy.types.NodeFrame)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Arranger", "inserted"]
