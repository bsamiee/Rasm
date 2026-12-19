"""Ordered changes that reconcile live Blender node trees with desired graphs."""

from collections import defaultdict
from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache, partial, reduce
from types import MappingProxyType
from typing import Final, override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason

from ..data.ids.ownership import Mark, Ownership, retained, Saved
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import differing, Value, written
from ..data.rna.paths import rna_definition, RnaPath
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .addressing import InterfaceKeys, OwnedNodes
from .content import Content, ItemContent
from .graph import End, Graph, Link, Node
from .interface import DesiredItem, Interface, InterfacePanel, Socket
from .interface_changes import declared, positioned, restated, withdrawn
from .items import matched_items
from .sockets import new_group, SocketIndex
from .stock import STOCK_INPUTS
from .trees import created, endpoints, group_set, group_tree, linked_sockets, links_of, ordered, removed
from .zones import ZoneItems, ZonePair

# --- [TYPES] --------------------------------------------------------------------------------

type Write = Callable[[OwnedNodes], Outcome[None]]
type Plan = tuple[tuple[Write, ...], ...]

# --- [CONSTANTS] ----------------------------------------------------------------------------

ZONE_INPUT_TYPES: Final = (bpy.types.GeometryNodeRepeatInput, bpy.types.NodeClosureInput, bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeForeachGeometryElementInput)

# --- [MODELS] -------------------------------------------------------------------------------


class OwnershipIndex:
    """Owned node groups indexed once for an entire graph reconciliation."""

    __slots__ = ("_entries",)

    def __init__(self, entries: dict[tuple[type[bpy.types.NodeTree], Key, Option[bpy.types.ID]], bpy.types.NodeTree], /) -> None:
        """Holds the group index for the current reconciliation."""
        self._entries = entries

    @classmethod
    def of(cls, identity: Identity, /) -> Self:
        """Scans `bpy.data.node_groups` once, retaining the first owned group per `(tree_kind, key, owner)`."""
        found = (
            ((type(tree), mark.key, mark.of), tree)
            for tree in bpy.data.node_groups
            if tree.library is None
            for mark in Mark.read(identity, tree).to_list()
            if mark.content.is_none() and mark.slot.is_none()
        )
        return cls(dict(sorted(found, key=lambda row: row[1].session_uid, reverse=True)))

    def lookup(self, kind: type[bpy.types.NodeTree], key: Key, /, *, of: Option[bpy.types.ID] = NOTHING) -> Option[bpy.types.NodeTree]:
        """O(1) lookup for an owned node group matching `(kind, key, of)`."""
        return option.of_optional(self._entries.get((kind, key, of)))

    def record[T: bpy.types.NodeTree](self, tree: T, key: Key, scope: ExitStack, /, *, of: Option[bpy.types.ID] = NOTHING) -> T:
        """Records a newly created node group in O(1) for nested lookups in the same reconcile pass."""
        address = (type(tree), key, of)
        self._entries[address] = tree
        scope.callback(self._entries.pop, address, None)
        return tree


class NodeGroup(ItemContent, frozen=True, kw_only=True):
    """Owned node group of a graph, interface, and saved state, and the content of each group node pointing at it."""

    key: Key
    name: str
    graph: Graph
    interface: Interface = Interface()
    saved: Saved = Saved.USED
    single: bool = True

    @property
    def ownership(self) -> Ownership[bpy.types.NodeTree]:
        """Group tree ownership row."""
        return Ownership(kind=self.graph.kind, key=self.key, saved=self.saved, single=self.single)

    @property
    @override
    def digest_form(self) -> object:
        """Group key and name."""
        return (self.key, self.name)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Group ownership row, then the rows of every group its nodes point at in nesting order, each row once."""
        return tuple(dict.fromkeys((self.ownership, *(row for group in self.graph.contents.values() if isinstance(group, NodeGroup) for row in group.acquisitions(identity)))))

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /, *, index: OwnershipIndex | None = None) -> Outcome[bool]:
        def owned(tree: bpy.types.NodeTree) -> bool:
            return type(tree) is self.graph.kind and tree.library is None and Mark.read(identity, tree) == Some(Mark(key=self.key))

        with ExitStack() as scope:
            return group_tree(live).filter(owned).map(lambda tree: planned(self, tree, identity, scope, index=index).map(lambda phases: not any(phases))).default_value(Ok(False))

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, index: OwnershipIndex | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        with ExitStack() as rollback:
            return retained(made(msgspec.structs.replace(self, name=f".{self.name}"), identity, index=index, scope=Some(rollback)).bind(lambda tree: group_set(live, tree)), rollback, scope)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return group_tree(live).map(lambda tree: InterfaceKeys.of(tree, identity).retained(self.interface)).default_value(dict[str, str]())


class NodeUpdate(msgspec.Struct, frozen=True, kw_only=True):
    """Differences between a retained or new native node and its declaration."""

    members: Mapping[RnaPath, Value] = MappingProxyType({})
    content: Option[Content] = NOTHING
    parent: Option[Option[Key]] = NOTHING

    def apply(self, live: bpy.types.Node, keyed: OwnedNodes, identity: Identity, index: OwnershipIndex, scope: ExitStack, /) -> Outcome[None]:
        """Writes graph content, RNA members, and the owning frame in host order."""

        def write_content(content: Content) -> Outcome[None]:
            return content.write(live, identity, index=index, scope=Some(scope)) if isinstance(content, NodeGroup) else content.write(live, identity)

        return (
            self.content
            .map(write_content)
            .default_value(Ok(None))
            .bind(lambda _: assigned(live, self.members))
            .bind(
                lambda _: self.parent.map(lambda parent: parent.map(keyed.node).default_value(Ok(None)).bind(lambda frame: written(live, ("parent",), frame)).map(lambda _: None)).default_value(
                    Ok(None)
                )
            )
        )


# --- [OPERATIONS] ---------------------------------------------------------------------------


def pair_zone(pair: ZonePair, keyed: OwnedNodes, /) -> Outcome[None]:
    """Pairs a live zone input with its declared output."""

    def connect(source: bpy.types.Node, target: bpy.types.Node) -> Outcome[None]:
        match source, target:
            case source, bpy.types.NodeInternal() if isinstance(source, ZONE_INPUT_TYPES):
                return (
                    catch(source.pair_with_output, exception=RuntimeError)(target)
                    .map_error(partial(Fault.of, HostReason.REFUSED, pair))
                    .bind(lambda paired: Ok(None) if paired else Error(Fault.of(Reason.INVALID, pair, member="paired output")))
                )
            case _:
                return Error(Fault.of(Reason.INVALID, source, target, member="zone endpoints"))

    return joined(connect, keyed.node(pair.input_key), keyed.node(pair.output_key))


def mute_link(link: bpy.types.NodeLink, /, *, muted: bool | None) -> Outcome[None]:
    return written(link, ("is_muted",), muted).map(lambda _: None) if muted is not None else Ok(None)


def rewire(disconnected: tuple[bpy.types.NodeLink, ...], connected: tuple[Link, ...], muted: tuple[tuple[bpy.types.NodeLink, bool], ...], keyed: OwnedNodes, /) -> Outcome[None]:
    """Resolves the configured endpoints before removing any surviving links."""
    tree = keyed.interface.tree

    def resolve(link: Link) -> Outcome[tuple[Link, bpy.types.NodeSocket, bpy.types.NodeSocket]]:
        return joined(
            lambda source, target: Ok((link, source, target)), keyed.socket(link.source.node, link.source.socket, output=True), keyed.socket(link.target.node, link.target.socket, output=False)
        )

    def modify(rows: tuple[tuple[Link, bpy.types.NodeSocket, bpy.types.NodeSocket], ...]) -> Outcome[None]:
        live = frozenset(tree.links) if disconnected or muted else frozenset()
        return accumulated(removed(tree, link) for link in disconnected if link in live).bind(
            lambda _: accumulated((
                *(mute_link(link, muted=value) for link, value in muted if link in live),
                *(linked_sockets(tree, source, target, verify_limits=False).bind(partial(mute_link, muted=row.muted)) for row, source, target in rows if source.enabled and target.enabled),
            )).map(lambda _: None)
        )

    return accumulated(map(resolve, connected)).bind(modify)


def reorder_links(identity: Identity, target: End, sources: tuple[End, ...], keyed: OwnedNodes, /) -> Outcome[None]:
    """Orders links at an input by their declared sources."""

    def reposition(inlet: bpy.types.NodeSocket, outlets: tuple[bpy.types.NodeSocket, ...]) -> Outcome[None]:
        matched = matched_items(((outlet, link) for link in links_of(inlet) for source, outlet, _, _ in (endpoints(link),) if Mark.read(identity, source).is_some()), outlets)
        return accumulated(Ok(link) if link is not None else Error(Fault.of(Reason.ABSENT, inlet, member=outlet)) for outlet, link in zip(outlets, matched, strict=True)).bind(partial(ordered, inlet))

    return joined(reposition, keyed.socket(target.node, target.socket, output=False), accumulated(keyed.socket(source.node, source.socket, output=True) for source in sources))


def value_node(key: Key, inputs: Mapping[str | int, Value], outputs: Mapping[str | int, Value], keyed: OwnedNodes, /) -> Outcome[None]:
    """Writes socket defaults on both sides of a node."""
    sides = keyed.directed[key]
    return keyed.node(key).bind(lambda live: paired(valued(live.inputs, inputs, sides[False]), valued(live.outputs, outputs, sides[True]))).map(lambda _: None)


def planned(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, scope: ExitStack, /, *, index: OwnershipIndex | None = None) -> Outcome[Plan]:
    """Reads an owned tree against its desired graph and resolved interface."""
    graph, interface = (desired.graph, desired.interface) if isinstance(desired, NodeGroup) else (desired, Interface())
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
    return interface.resolved(stocks=STOCK_INPUTS.get(identity).default_value(None)).bind(lambda resolved: plan(graph, tree, identity, resolved, resolved_index, scope))


def plan(graph: Graph, tree: bpy.types.NodeTree, identity: Identity, interface: Interface, resolved_index: OwnershipIndex, scope: ExitStack, /) -> Outcome[Plan]:
    """Plans changes in native write order against the resolved interface."""
    keyed = OwnedNodes.of(tree, identity, graph.contents)
    addressed, marked = keyed.interface, keyed.nodes
    tree = addressed.tree
    placed = graph.placed
    held = {key: node for key, node in marked.items() if key in placed and isinstance(node, placed[key][0].kind)}
    owners = {node: key for key, node in held.items()}
    sockets = keyed.sockets
    directed = {key: keyed.directed[key] for key in held}
    walked = tuple(interface.walked())
    inverse, items = addressed.keys, addressed.kept(interface)
    wanted = frozenset(key for key, *_ in walked)
    fresh = wanted - items.keys()
    located = {key: (option.of_optional(item.parent).bind(lambda panel: option.of_optional(inverse.get(panel.identifier))), item.position) for key, item in items.items()}
    shifted = frozenset(parent for key, _, parent, position in walked if key in fresh or located.get(key) != (parent, position) or any(frame in fresh for frame in parent.to_list()))
    parents = {key: parent for key, _, parent, _ in walked}

    @cache
    def depth(key: Key) -> int:
        return parents[key].map(lambda panel: depth(panel) + 1).default_value(0)

    def changed[T](now: T, target: T) -> Option[T]:
        return NOTHING if now == target else Some(target)

    def kind(key: Key, entry: DesiredItem) -> Option[type[bpy.types.NodeSocket]]:
        match entry, items.get(key):
            case (Socket() as socket, _), bpy.types.NodeTreeInterfaceSocket() as item:
                return changed(item.socket_type, rna_definition(socket.base).identifier).map(lambda _: socket.refined)
            case _:
                return NOTHING

    def interface_write(key: Key, entry: DesiredItem) -> tuple[Write, ...]:
        members: Mapping[RnaPath, Value]
        match entry, items.get(key):
            case (Socket() as socket, _), bpy.types.NodeTreeInterfaceSocket() as item:
                labels: Mapping[RnaPath, Value] = {("name",): socket.title, ("description",): socket.description}
                members = {**differing(item, labels), **kind(key, entry).map(lambda _: socket.members).default_with(lambda: differing(item, socket.members))}
                toggle = NOTHING
            case InterfacePanel() as panel, bpy.types.NodeTreeInterfacePanel() as item:
                members = differing(item, {("name",): panel.title, ("description",): panel.description, ("default_closed",): panel.closed})
                toggle = panel.toggle.filter(lambda value: all(differing(toggle, {("default_value",): value}) for toggle in addressed.toggle(item).to_list()))
            case (Socket() as socket, _), _:
                members, toggle = socket.members, NOTHING
            case _:
                members, toggle = {}, NOTHING
        return (partial(restated, identity, key, members, toggle),) if members or toggle.is_some() else ()

    def stale(
        node_sockets: SocketIndex, values: Mapping[str | int, Value], node_aliases: Mapping[str, str], future_interface: Option[Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]]
    ) -> dict[str | int, Value]:
        future_keys = future_interface.map(lambda future: {address: entry for key, entry in future.items() for address in (key, entry[0])})

        def held_value(address: str | int, value: Value) -> bool:
            match node_sockets.get(address, node_aliases), future_keys:
                case bpy.types.NodeSocket() as socket, Some(future):
                    found = future.get(address) if isinstance(address, str) else None
                    return found is not None and found[0] == socket.identifier and isinstance(socket, found[1]) and not differing(socket, {("default_value",): value})
                case bpy.types.NodeSocket() as socket, _:
                    return not differing(socket, {("default_value",): value})
                case _:
                    return False

        return {address: value for address, value in values.items() if not held_value(address, value)}

    def check_content(content: Content, live: bpy.types.Node) -> Outcome[bool]:
        return content.holds(live, identity, index=resolved_index) if isinstance(content, NodeGroup) else content.holds(live, identity)

    def altered(key: Key, node: Node, parent: Option[Key]) -> Outcome[tuple[Key, NodeUpdate]]:
        def compared(live: bpy.types.Node) -> Outcome[NodeUpdate]:
            framed = parent.map(lambda frame: held.get(frame) == live.parent and frame in held).default_with(lambda: live.parent is None)
            return (
                node.content
                .map(lambda target: check_content(target, live).map(lambda now: NOTHING if now else Some(target)))
                .default_value(Ok(NOTHING))
                .map(lambda content: NodeUpdate(members=differing(live, node.paths), content=content, parent=NOTHING if framed else Some(parent)))
            )

        update = compared(held[key]) if key in held else Ok(NodeUpdate(members=node.paths, content=node.content, parent=parent.map(Some)))
        return update.map(lambda patch: (key, patch))

    paired_zones = tuple(zone for zone in graph.zones if zone.output_key not in held or getattr(held.get(zone.input_key), "paired_output", None) != held[zone.output_key])

    def linked(
        alterations: Mapping[Key, NodeUpdate], rewritten: frozenset[Key], surviving: Mapping[Key, tuple[str, type[bpy.types.NodeSocket]]], positions: Mapping[Key, Mapping[bool, Mapping[int, str]]]
    ) -> tuple[tuple[Write, ...], tuple[Write, ...], dict[Key, Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]]]:
        future_ids = {key: {output: frozenset(by_position.values()) for output, by_position in sides.items()} for key, sides in positions.items()}

        @cache
        def addressed_end(endpoint: End, *, output: bool) -> End:
            match endpoint.socket:
                case int(position) if endpoint.node in positions:
                    identifier = positions[endpoint.node][output].get(position)
                    return msgspec.structs.replace(endpoint, socket=identifier) if identifier is not None else endpoint
                case int() if endpoint.node in rewritten:
                    return endpoint
                case _ if endpoint.node in held:
                    socket = keyed.indices[endpoint.node][output].get(endpoint.socket, directed[endpoint.node][output])
                    return msgspec.structs.replace(endpoint, socket=socket.identifier) if socket is not None else endpoint
                case _:
                    return endpoint

        def unavailable(link: Link) -> bool:
            return any(
                endpoint.node in held
                and endpoint.node not in rewritten
                and (socket := keyed.indices[endpoint.node][output].get(endpoint.socket, directed[endpoint.node][output])) is not None
                and not socket.enabled
                for endpoint, output in ((link.source, True), (link.target, False))
            )

        own = {key: surviving for key, live in held.items() if isinstance(live, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput)}
        pointed = {
            key: {
                item: (identifier, bpy.types.NodeSocket)
                for found_tree in resolved_index.lookup(group.graph.kind, group.key).to_list()
                for item, identifier in InterfaceKeys.of(found_tree, identity).retained(group.interface).items()
            }
            for key, change in alterations.items()
            if key in held
            for group in change.content.to_list()
            if isinstance(group, NodeGroup)
        }
        interfaces: dict[Key, Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]] = {**own, **pointed}
        keys_by_id = {node: {identifier: key for key, identifier in sockets[node].items()} for node in interfaces}

        def retained(end: End, *, output: bool) -> bool:
            match future_ids.get(end.node), end.socket:
                case found, _ if found is not None:
                    return end.socket in found[output]
                case _, str(socket) if end.node in interfaces:
                    return any(identifier == socket and keys_by_id[end.node].get(socket, socket) in {key, identifier} for key, (identifier, _) in interfaces[end.node].items())
                case _:
                    return end.node not in interfaces

        wanted_links = tuple(link for link in graph.links if not unavailable(link))
        ends = {socket: End(node=key, socket=socket.identifier) for key, live in held.items() for socket in (*live.inputs, *live.outputs)}
        joined_ends = {link: (ends[outlet], ends[inlet]) for link in tree.links for source, outlet, target, inlet in (endpoints(link),) if source in owners and target in owners}
        existing = tuple(sorted(joined_ends, key=lambda link: link.multi_input_sort_id, reverse=True))
        present: defaultdict[End, list[End]] = defaultdict(list)
        seq.iter(lambda pair: present[pair[1]].append(pair[0]))(map(joined_ends.__getitem__, existing))
        matched = matched_items(
            (((source, target), link) for link in existing for source, target in (joined_ends[link],) if retained(source, output=True) and retained(target, output=False)),
            ((addressed_end(link.source, output=True), addressed_end(link.target, output=False)) for link in wanted_links),
        )
        kept_links = frozenset(matched)
        disconnected = tuple(link for link in existing if link not in kept_links)
        connected = tuple(link for link, found in zip(reversed(wanted_links), reversed(matched), strict=True) if found is None)
        muted = tuple((found, declared.muted) for declared, found in zip(wanted_links, matched, strict=True) if found is not None and declared.muted is not None and found.is_muted != declared.muted)
        desired_links: defaultdict[End, list[End]] = defaultdict(list)
        seq.iter(lambda declared: desired_links[declared.target].append(declared.source))(wanted_links)
        return (
            (partial(rewire, disconnected, connected, muted),) if disconnected or connected or muted else (),
            tuple(
                partial(reorder_links, identity, target, tuple(sources))
                for target, sources in desired_links.items()
                if len(sources) > 1 and tuple(present.get(addressed_end(target, output=False), ())) != tuple(addressed_end(source, output=True) for source in sources)
            ),
            interfaces,
        )

    def assembled(rows: tuple[tuple[Key, NodeUpdate], ...]) -> Plan:
        alterations = {key: patch for key, patch in rows if patch.members or patch.content.is_some() or patch.parent.is_some()}
        altered_contents = {
            key: content for key, patch in alterations.items() if key in held for content in patch.content.to_list() if isinstance(content, ItemContent) and not isinstance(content, NodeGroup)
        }
        own_positions = {key: content.positions(held[key], identity) for key, content in altered_contents.items()}
        paired_input_positions = {
            zone.input_key: {output: content.addressed(holder, inlet, output=output)[1] for output in (False, True)}
            for zone in graph.zones
            if zone.input_key not in own_positions
            and isinstance(content := altered_contents.get(zone.output_key), ZoneItems)
            and (inlet := held.get(zone.input_key)) is not None
            and (holder := held.get(zone.output_key)) is not None
            and getattr(inlet, "paired_output", None) == holder
        }
        newly_paired_inputs = {
            row.input_key: {False: dict[int, str](), True: dict[int, str]()}
            for row in paired_zones
            if row.input_key in held and row.input_key not in own_positions and row.input_key not in paired_input_positions
        }
        positions = {**own_positions, **paired_input_positions, **newly_paired_inputs}
        zone_touched = frozenset(key for row in paired_zones for key in (row.input_key, row.output_key))
        rewritten = frozenset(key for key, row in alterations.items() if row.members or row.content.is_some()) | zone_touched
        entries = {key: entry for key, entry, _, _ in walked}
        surviving = {key: (address, bpy.types.NodeSocketBool if isinstance(entry := entries[key], InterfacePanel) else entry[0].refined) for key, address in addressed.retained(interface).items()}
        rewired, reordered, interfaces = linked(alterations, rewritten, surviving, positions)

        def defaults(key: Key, node: Node) -> tuple[Mapping[str | int, Value], Mapping[str | int, Value]]:
            match held.get(key):
                case bpy.types.Node() if key not in rewritten:
                    future = option.of_optional(interfaces.get(key))
                    return stale(keyed.indices[key][False], node.inputs, directed[key][False], future), stale(keyed.indices[key][True], node.outputs, directed[key][True], future)
                case _:
                    return node.inputs, node.outputs

        def configure(members: Mapping[RnaPath, Value], _keyed: OwnedNodes, /) -> Outcome[None]:
            return assigned(tree, members)

        def add(key: Key, node: Node, _keyed: OwnedNodes, /) -> Outcome[None]:
            return created(tree, node.kind).bind(lambda live: Mark(key=key).write(identity, live))

        def modify(key: Key, patch: NodeUpdate, current: OwnedNodes, /) -> Outcome[None]:
            return current.node(key).bind(lambda live: patch.apply(live, current, identity, resolved_index, scope))

        return (
            (
                *(partial(configure, members) for members in (differing(tree, graph.paths),) if members),
                *(
                    partial(withdrawn, identity, key)
                    for identifier in reversed(tuple(addressed.live))
                    for key in option.of_optional(inverse.get(identifier)).to_list()
                    if key not in wanted or key in fresh
                ),
                *(partial(declared, identity, key, entry) for key, entry, _, _ in walked if key in fresh),
                *(partial(remove_item, node) for node in marked.values() if node not in owners),
                *(partial(add, key, node) for key, (node, _) in placed.items() if key not in held),
            ),
            tuple(
                partial(positioned, identity, key, socket_type, place)
                for key, entry, parent, position in sorted(walked, key=lambda row: -depth(row[0]))
                for socket_type, place in ((kind(key, entry), Some((parent, position)) if parent in shifted else NOTHING),)
                if socket_type.is_some() or place.is_some()
            ),
            tuple(partial(pair_zone, pair) for pair in paired_zones),
            tuple(partial(modify, key, patch) for key, patch in alterations.items()),
            rewired,
            reordered,
            tuple(partial(value_node, key, inputs, outputs) for key, (node, _) in placed.items() for inputs, outputs in (defaults(key, node),) if inputs or outputs),
            tuple(write for key, entry, _, _ in walked for write in interface_write(key, entry)),
        )

    return accumulated(altered(key, node, parent) for key, (node, parent) in placed.items()).map(assembled)


def remove_item(item: bpy.types.Node | bpy.types.NodeLink, keyed: OwnedNodes, /) -> Outcome[None]:
    return removed(keyed.interface.tree, item)


def reconciled(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, /, *, index: OwnershipIndex | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
    """Reconciles owned nodes in place and returns whether the native tree changed."""
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
    contents = (desired.graph if isinstance(desired, NodeGroup) else desired).contents

    def wrote(phase: tuple[Write, ...]) -> Outcome[None]:
        keyed = OwnedNodes.of(tree, identity, contents)
        return accumulated(write(keyed) for write in phase).map(lambda _: None)

    with ExitStack() as rollback:
        result = planned(desired, tree, identity, rollback, index=resolved_index).bind(
            lambda phases: reduce(lambda done, phase: done.bind(lambda _: wrote(phase)), filter(None, phases), Ok(None)).map(lambda _: any(phases))
        )
        return retained(result, rollback, scope)


def made(group: NodeGroup, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING, index: OwnershipIndex | None = None, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.NodeTree]:
    """Reconciles a reused or newly created group tree using one O(M) ownership index per call."""
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
    existing = resolved_index.lookup(group.graph.kind, group.key, of=of) if group.single else NOTHING

    with ExitStack() as rollback:

        def fill(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            return reconciled(group, tree, identity, index=resolved_index, scope=Some(rollback)).map(lambda _: tree)

        def create_new() -> Outcome[bpy.types.NodeTree]:
            return (
                new_group(group.graph.kind, group.name)
                .bind(lambda tree: group.ownership.owned(identity, tree, of=of, scope=Some(rollback), filled=fill))
                .map(lambda tree: resolved_index.record(tree, group.key, rollback, of=of) if group.single else tree)
            )

        return retained(existing.map(fill).default_with(create_new), rollback, scope)


def valued(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes socket defaults by identifier, enabled position, or keyed alias."""
    index = SocketIndex.of(sockets)
    return accumulated(
        option.of_optional(index.get(address, keyed)).to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=address)).bind(lambda socket: written(socket, ("default_value",), value))
        for address, value in values.items()
    ).map(lambda _: None)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["NodeGroup", "made", "reconciled", "valued"]
