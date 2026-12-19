"""Reconcile owned Blender node trees in native mutation order."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import groupby, pairwise
from typing import override, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason

from ..data.ids.ownership import copied_block, Mark, Ownership, released, retained, Saved
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import differing, Value, written
from ..data.rna.paths import rna_definition, RnaPath
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .addressing import InterfaceKeys, OwnedNodes
from .content import Content, ItemContent
from .graph import Graph, Link, Node
from .interface import DesiredItem, Interface, InterfacePanel
from .interface_changes import declared, positioned, restated, withdrawn
from .items import matched_items
from .layout import arrange_tree
from .sockets import new_group, SocketIndex
from .stock import STOCK_INPUTS
from .trees import created, group_set, group_tree, linked_sockets, ordered, removed
from .zones import ZONE_INPUTS, ZoneInput, ZonePair

# --- [TYPES] --------------------------------------------------------------------------------

type Write = Callable[[], Outcome[None]]
type GroupIndex = dict[tuple[type[bpy.types.NodeTree], Mark], bpy.types.NodeTree]

# --- [MODELS] -------------------------------------------------------------------------------


class NodeGroup(ItemContent, frozen=True, kw_only=True):
    """Owned graph and interface, shared by key or kept separate for each group node."""

    key: Key
    name: str
    graph: Graph
    interface: Interface = Interface()
    saved: Saved = Saved.USED
    single: bool = True

    @property
    def ownership(self) -> Ownership[bpy.types.NodeTree]:
        """Native data-block ownership of this declaration."""
        return Ownership(kind=self.graph.kind, key=self.key, saved=self.saved, single=self.single)

    @property
    @override
    def digest_form(self) -> object:
        return (self.key, self.name)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Registers ownership of this group and its declared subgroups."""
        return tuple(dict.fromkeys((self.ownership, *(row for group in self.graph.contents.values() if isinstance(group, NodeGroup) for row in group.acquisitions(identity)))))

    def _attached(self, live: bpy.types.Node, identity: Identity, /) -> Option[tuple[bpy.types.NodeTree, Mark]]:
        return (
            group_tree(live)
            .filter(lambda tree: tree.library is None)
            .filter(lambda tree: type(tree) is self.graph.kind)
            .bind(lambda tree: Mark.read(identity, tree).filter(lambda mark: mark == Mark(key=self.key, slot=mark.slot)).map(lambda mark: (tree, mark)))
        )

    def _reusable(self, tree: bpy.types.NodeTree, mark: Mark, /) -> bool:
        return mark.slot.is_none() if self.single else mark.slot.is_some() and tree.users == 1 + int(tree.use_fake_user)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /, *, groups: Callable[[], GroupIndex] | None = None) -> Outcome[bool]:
        with ExitStack() as scope:
            return (
                self
                ._attached(live, identity)
                .filter(lambda pair: self._reusable(*pair))
                .map(lambda pair: _reconcile(self, pair[0], identity, groups or cache(partial(_groups, identity)), scope, apply=False).map(lambda changed: not changed))
                .default_value(Ok(False))
            )

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING, groups: Callable[[], GroupIndex] | None = None) -> Outcome[None]:
        indexed = groups or cache(partial(_groups, identity))
        with ExitStack() as rollback:
            group = msgspec.structs.replace(self, name=f".{self.name}")
            match self._attached(live, identity):
                case _ if self.single:
                    result = _make(group, identity, indexed, rollback, NOTHING).bind(lambda tree: group_set(live, tree))
                case Some((tree, mark)) if self._reusable(tree, mark):
                    result = _reconcile(self, tree, identity, indexed, rollback, apply=True).map(lambda _: None)
                case attached:
                    built = attached.map(lambda pair: copied_block(pair[0])).default_with(lambda: new_group(self.graph.kind, group.name))

                    def fill(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                        return _reconcile(self, tree, identity, indexed, rollback, apply=True).map(lambda _: tree)

                    def install(tree: bpy.types.NodeTree) -> Outcome[None]:
                        return group_set(live, tree).map(lambda _: attached.map(lambda pair: rollback.callback(group_set, live, pair[0]))).map(lambda _: None)

                    result = built.bind(lambda tree: self.ownership.owned(identity, tree, slot=Some(tree.session_uid), scope=Some(rollback), filled=fill)).bind(install)
            return retained(result, rollback, scope)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return group_tree(live).map(lambda tree: InterfaceKeys.of(tree, identity).sockets).default_with(dict[str, str])


# --- [OPERATIONS] ---------------------------------------------------------------------------


def reconciled(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
    """Reconciles the tree in place and reports host writes."""
    with ExitStack() as rollback:
        return retained(_reconcile(desired, tree, identity, cache(partial(_groups, identity)), rollback, apply=True), rollback, scope)


def made(group: NodeGroup, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.NodeTree]:
    """Reconciles a reusable group or fills a new group owned by the supplied scope."""
    with ExitStack() as rollback:
        return retained(_make(group, identity, cache(partial(_groups, identity)), rollback, of), rollback, scope)


def valued(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes socket defaults by identifier, enabled position, or keyed alias."""
    index = SocketIndex.of(sockets)
    return accumulated(
        option.of_optional(index.get(address, keyed)).to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=address)).bind(lambda socket: written(socket, ("default_value",), value))
        for address, value in values.items()
    ).map(lambda _: None)


def _groups(identity: Identity, /) -> GroupIndex:
    return {
        (type(tree), mark): tree
        for tree in sorted(bpy.data.node_groups, key=lambda tree: -tree.session_uid)
        if tree.library is None
        for mark in Mark.read(identity, tree).filter(lambda held: held.slot.is_none()).to_list()
    }


def _make(group: NodeGroup, identity: Identity, groups: Callable[[], GroupIndex], scope: ExitStack, of: Option[bpy.types.ID], /) -> Outcome[bpy.types.NodeTree]:
    ownership = group.ownership
    address = (ownership.kind, Mark(key=ownership.key, of=of))

    def fill(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
        return _reconcile(group, tree, identity, groups, scope, apply=True).map(lambda _: tree)

    def index(tree: bpy.types.NodeTree) -> bpy.types.NodeTree:
        held = groups()
        held[address] = tree
        scope.callback(held.pop, address, None)
        return tree

    return (
        option
        .of_optional(groups().get(address) if ownership.single else None)
        .map(fill)
        .default_with(
            lambda: (
                new_group(ownership.kind, group.name)
                .bind(lambda tree: ownership.owned(identity, tree, of=of, scope=Some(scope), filled=fill))
                .map(lambda tree: index(tree) if ownership.single else tree)
            )
        )
    )


def _reconcile(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, groups: Callable[[], GroupIndex], scope: ExitStack, /, *, apply: bool) -> Outcome[bool]:
    graph, interface = (desired.graph, desired.interface) if isinstance(desired, NodeGroup) else (desired, Interface())

    def settle(resolved: Interface) -> Outcome[bool]:
        phases = _changes(graph, resolved, tree, identity, groups, scope)

        def advance(*, changed: bool = False) -> Outcome[bool]:
            match next(phases, None):
                case None:
                    return Ok(changed)
                case Error(faults):
                    return Error(faults)
                case Ok(()):
                    return advance(changed=changed)
                case Ok(writes) if apply:
                    return accumulated(write() for write in writes).bind(lambda _: advance(changed=True))
                case _:
                    return Ok(True)

        return advance()

    return interface.resolved(stocks=STOCK_INPUTS.get(identity).default_value(None)).bind(settle)


def _changes(graph: Graph, interface: Interface, tree: bpy.types.NodeTree, identity: Identity, groups: Callable[[], GroupIndex], scope: ExitStack, /) -> Iterator[Outcome[tuple[Write, ...]]]:
    contents = graph.contents
    keyed = OwnedNodes.of(tree, identity, contents)
    initial = not keyed.nodes and not tree.is_runtime_data
    items = keyed.interface
    walked = tuple(interface.walked())
    kept = items.kept(interface)
    keys = items.keys
    retained_nodes = frozenset(key for key, node in keyed.nodes.items() if key in graph.nodes and isinstance(node, graph.nodes[key].kind))

    detached = frozenset(group for key, live in keyed.nodes.items() if key not in retained_nodes or isinstance(contents.get(key), NodeGroup) for group in group_tree(live).to_list())

    def add(key: Key, node: Node, /) -> Outcome[None]:
        return created(tree, node.kind).bind(lambda live: Mark(key=key).write(identity, live))

    yield Ok((
        *(partial(assigned, tree, members) for members in (graph.paths,) if differing(tree, members)),
        *(partial(withdrawn, identity, key, tree) for identifier in reversed(tuple(items.live)) for key in (keys.get(identifier),) if key is not None and key not in kept),
        *(partial(declared, identity, key, entry, tree) for key, entry, _, _ in walked if key not in kept),
        *(partial(removed, tree, node) for key, node in keyed.nodes.items() if key not in retained_nodes),
        *(partial(add, key, node) for key, node in graph.nodes.items() if key not in retained_nodes),
    ))

    items = InterfaceKeys.of(tree, identity)
    placed = items.resolved
    parents = items.keys
    moves = frozenset(
        parent
        for key, _, parent, position in walked
        if (item := placed.get(key)) is not None and ((parents.get(item.parent.identifier) if item.parent is not None else None), item.position) != (parent.to_optional(), position)
    )
    ancestry = {key: parent for key, _, parent, _ in walked}

    def depth(key: Key) -> int:
        return ancestry[key].map(lambda parent: depth(parent) + 1).default_value(0)

    yield Ok(
        tuple(
            partial(positioned, identity, key, kind, place, tree)
            for key, entry, parent, position in sorted(walked, key=lambda row: -depth(row[0]))
            for item in (placed.get(key),)
            for kind in (
                Some(entry[0].base)
                if not isinstance(entry, InterfacePanel) and isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.socket_type != rna_definition(entry[0].base).identifier
                else NOTHING,
            )
            for place in (Some((parent, position)) if parent in moves else NOTHING,)
            if kind.is_some() or place.is_some()
        )
    )

    keyed = OwnedNodes.of(tree, identity, contents)
    yield Ok(
        tuple(
            partial(_pair, pair, keyed)
            for pair in graph.zones
            if pair.input_key not in keyed.nodes or pair.output_key not in keyed.nodes or getattr(keyed.nodes[pair.input_key], "paired_output", None) != keyed.nodes[pair.output_key]
        )
    )

    def set_parent(live: bpy.types.Node, parent: Outcome[bpy.types.Node | None], /) -> Outcome[None]:
        return parent.bind(lambda frame: written(live, ("parent",), frame)).map(lambda _: None)

    yield Ok((
        *(partial(assigned, live, members) for key, node in graph.nodes.items() for live in (keyed.nodes[key],) for members in (node.paths,) if differing(live, members)),
        *(
            partial(set_parent, live, parent)
            for key, node in graph.nodes.items()
            for live in (keyed.nodes[key],)
            for parent in (keyed.node(node.parent) if node.parent is not None else Ok(None),)
            if parent != Ok(live.parent)
        ),
    ))

    def content_write(live: bpy.types.Node, content: Content, /) -> Outcome[tuple[Write, ...]]:
        held = content.holds(live, identity, groups=groups) if isinstance(content, NodeGroup) else content.holds(live, identity)
        write = partial(content.write, live, identity, scope=Some(scope), groups=groups) if isinstance(content, NodeGroup) else partial(content.write, live, identity, scope=Some(scope))
        return held.map(lambda holds: () if holds else (write,))

    yield accumulated(content_write(keyed.nodes[key], content) for key, content in contents.items()).map(lambda rows: tuple(write for row in rows for write in row))

    yield _link_writes(graph.links, keyed)

    def default_write(socket: bpy.types.NodeSocket, /, *, value: Value) -> tuple[Write, ...]:
        values: dict[RnaPath, Value] = {("default_value",): value}
        members = differing(socket, values)
        return (partial(assigned, socket, members),) if members else ()

    yield accumulated(
        keyed.socket(key, address, output=output).map(partial(default_write, value=value))
        for key, node in graph.nodes.items()
        for output, values in ((False, node.inputs), (True, node.outputs))
        for address, value in values.items()
    ).map(lambda rows: tuple(write for row in rows for write in row))

    items = InterfaceKeys.of(tree, identity)
    placed = items.resolved

    def interface_writes(key: Key, entry: DesiredItem, /) -> tuple[Write, ...]:
        item = placed[key]
        values: dict[RnaPath, Value]
        match entry:
            case InterfacePanel():
                values = {("name",): entry.title, ("description",): entry.description, ("default_closed",): entry.closed}
                toggle = entry.toggle.filter(lambda value: any(differing(socket, {("default_value",): value}) for socket in items.toggle(item).to_list()))
            case socket, _:
                values = {("name",): socket.title, ("description",): socket.description, **socket.members}
                toggle = NOTHING
        return (partial(restated, identity, key, values, toggle, tree),) if differing(item, values) or toggle.is_some() else ()

    yield Ok(tuple(write for key, entry, _, _ in walked for write in interface_writes(key, entry)))

    def layout() -> Outcome[None]:
        nodes = (keyed.nodes[key] for key, node in graph.nodes.items() if all(path[0] not in {"location", "location_absolute"} for path in node.paths))
        return arrange_tree(tree, identity, nodes=nodes).map(lambda _: None)

    if initial and keyed.nodes:
        yield Ok((layout,))

    def unused(groups: Iterable[bpy.types.NodeTree], /) -> tuple[bpy.types.NodeTree, ...]:
        return tuple(group for group in dict.fromkeys(groups) if group.users == 0 and group.library is None and Mark.read(identity, group).bind(lambda mark: mark.slot).is_some())

    def discard(groups: tuple[bpy.types.NodeTree, ...], /) -> Outcome[None]:
        nested = tuple(child for group in groups for node in group.nodes for child in group_tree(node).to_list() if child not in groups)
        return released(groups).bind(lambda _: discard(children) if (children := unused(nested)) else Ok(None))

    if unreferenced := unused(detached):
        yield Ok((partial(discard, unreferenced),))


def _pair(pair: ZonePair, keyed: OwnedNodes, /) -> Outcome[None]:
    def is_zone(node: bpy.types.Node) -> TypeIs[ZoneInput]:
        return isinstance(node, ZONE_INPUTS)

    def connect(source: bpy.types.Node, target: bpy.types.Node) -> Outcome[None]:
        match source, target:
            case source, bpy.types.NodeInternal() if is_zone(source):
                return (
                    catch(source.pair_with_output, exception=RuntimeError)(target)
                    .map_error(partial(Fault.of, HostReason.REFUSED, pair))
                    .bind(lambda paired: Ok(None) if paired else Error(Fault.of(Reason.INVALID, pair, member="paired output")))
                )
            case _:
                return Error(Fault.of(Reason.INVALID, source, target, member="zone endpoints"))

    return joined(connect, keyed.node(pair.input_key), keyed.node(pair.output_key))


def _link_writes(links: tuple[Link, ...], keyed: OwnedNodes, /) -> Outcome[tuple[Write, ...]]:
    tree = keyed.interface.tree
    nodes = frozenset(keyed.nodes.values())
    existing = tuple(sorted((link for link in tree.links if link.from_node in nodes and link.to_node in nodes), key=lambda link: link.multi_input_sort_id, reverse=True))

    def resolve(link: Link) -> Outcome[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]]:
        return combined(
            lambda source, target: (source, target, link.muted), keyed.socket(link.source.node, link.source.socket, output=True), keyed.socket(link.target.node, link.target.socket, output=False)
        )

    def compare(rows: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...]) -> tuple[Write, ...]:
        candidates = matched_items((((link.from_socket, link.to_socket), link) for link in existing), ((source, target) for source, target, _ in rows))
        active = tuple((row, link) for row, link in zip(rows, candidates, strict=True) if link is not None or (row[0].enabled and row[1].enabled))
        kept = frozenset(link for _, link in active)
        obsolete = tuple(link for link in existing if link not in kept)
        positions = {link: index for index, link in enumerate(existing)}

        def by_input[T](rows: Iterable[tuple[bpy.types.NodeSocket, T]]) -> Iterator[tuple[bpy.types.NodeSocket, tuple[T, ...]]]:
            return ((target, tuple(link for _, link in parts)) for target, parts in groupby(sorted(rows, key=lambda row: row[0].as_pointer()), key=lambda row: row[0]))

        reordered = frozenset(
            target
            for target, entries in by_input((target, link) for (_, target, _), link in active if target.is_multi_input)
            if any(left is None or right is None or positions[left] > positions[right] for left, right in pairwise(entries))
        )

        def connect(source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, link: bpy.types.NodeLink | None, /, *, muted: bool | None) -> Outcome[bpy.types.NodeLink]:
            return (Ok(link) if link is not None else linked_sockets(tree, source, target, verify_limits=False)).bind(
                lambda live: assigned(live, {("is_muted",): muted}).map(lambda _: live) if muted is not None and live.is_muted != muted else Ok(live)
            )

        def edit() -> Outcome[None]:
            def order_links(native: tuple[bpy.types.NodeLink, ...]) -> Outcome[None]:
                entries = by_input((target, link) for ((_, target, _), _), link in zip(active, reversed(native), strict=True) if target in reordered)
                return accumulated(ordered(links) for _, links in entries).map(lambda _: None)

            return (
                accumulated(removed(tree, link) for link in obsolete)
                .bind(lambda _: accumulated(connect(source, target, link, muted=muted) for (source, target, muted), link in reversed(active)))
                .bind(order_links)
            )

        return (edit,) if obsolete or reordered or any(link is None or (muted is not None and link.is_muted != muted) for (_, _, muted), link in active) else ()

    return accumulated(map(resolve, links)).map(compare)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["NodeGroup", "made", "reconciled", "valued"]
