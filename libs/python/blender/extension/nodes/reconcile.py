"""Ordered changes that reconcile live Blender node trees with desired graphs."""

from collections import defaultdict
from collections.abc import Mapping
from functools import cache, partial, reduce
from types import MappingProxyType
from typing import Final, override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason

from ..data.ids.ownership import kept_block, Mark, Ownership, Saved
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
from .interface_changes import Declared, Placed, Restated, Withdrawn
from .items import matched_items
from .sockets import new_group, socket_at
from .stock import STOCK_INPUTS
from .trees import created, endpoints, group_set, group_tree, linked_sockets, links_of, ordered
from .zones import ZoneItems, ZonePair

# --- [TYPES] --------------------------------------------------------------------------------

type ChangeRow = Configured | Withdrawn | Declared | Removed | Added | Placed | Paired | Altered | Connected | Reordered | Valued | Restated


type Changes = tuple[tuple[ChangeRow, ...], ...]

# --- [CONSTANTS] ----------------------------------------------------------------------------

ZONE_INPUT_TYPES: Final = (bpy.types.GeometryNodeRepeatInput, bpy.types.NodeClosureInput, bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeForeachGeometryElementInput)

# --- [MODELS] -------------------------------------------------------------------------------


class OwnershipIndex:
    """Single O(M) ownership index over `bpy.data.node_groups` built once per `made()`, `changes()`, or `reconciled()` call."""

    __slots__ = ("_entries",)

    def __init__(self, entries: dict[tuple[type[bpy.types.NodeTree], Key, Option[bpy.types.ID]], bpy.types.NodeTree], /) -> None:
        """Holds the group index for the current reconciliation."""
        self._entries = entries

    @classmethod
    def of(cls, identity: Identity, /) -> Self:
        """Scans `bpy.data.node_groups` once, retaining the first owned group per `(tree_kind, key, owner)`."""
        found = tuple(((type(tree), mark.key, mark.of), tree) for tree in bpy.data.node_groups for mark in Mark.read(identity, tree).to_list())
        return cls(dict(reversed(found)))

    def lookup(self, kind: type[bpy.types.NodeTree], key: Key, /, *, of: Option[bpy.types.ID] = NOTHING) -> Option[bpy.types.NodeTree]:
        """O(1) lookup for an owned node group matching `(kind, key, of)`."""
        return option.of_optional(self._entries.get((kind, key, of)))

    def record[T: bpy.types.NodeTree](self, tree: T, key: Key, /, *, of: Option[bpy.types.ID] = NOTHING) -> T:
        """Records a newly created node group in O(1) for nested lookups in the same reconcile pass."""
        self._entries.setdefault((type(tree), key, of), tree)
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
        return (
            group_tree(live)
            .filter(lambda tree: Mark.read(identity, tree) == Some(Mark(key=self.key)))
            .map(lambda tree: changes(self, tree, identity, index=index).map(lambda rows: not any(rows)))
            .default_value(Ok(False))
        )

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, index: OwnershipIndex | None = None) -> Outcome[None]:
        return made(msgspec.structs.replace(self, name=f".{self.name}"), identity, index=index).bind(lambda tree: group_set(live, tree))

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return group_tree(live).map(lambda tree: InterfaceKeys.of(tree, identity).retained(self.interface)).default_value(dict[str, str]())


class Configured(msgspec.Struct, frozen=True, kw_only=True):
    """Graph members tree lacks."""

    members: Mapping[RnaPath, Value]

    def applied(self, keyed: OwnedNodes, _identity: Identity) -> Outcome[None]:
        """Writes the tree members."""
        return assigned(keyed.interface.tree, self.members)


class Removed(msgspec.Struct, frozen=True, kw_only=True):
    """Owned link or node graph lacks or declares as another class."""

    item: bpy.types.Node | bpy.types.NodeLink

    def applied(self, keyed: OwnedNodes, _identity: Identity) -> Outcome[None]:
        """Removes the link or node, the node with its links."""
        match self.item:
            case bpy.types.NodeLink() as link:
                answer = catch(keyed.interface.tree.links.remove, exception=RuntimeError)(link)
            case node:
                answer = catch(keyed.interface.tree.nodes.remove, exception=RuntimeError)(node)
        return answer.map_error(partial(Fault.of, HostReason.REFUSED, keyed.interface.tree))


class Added(msgspec.Struct, frozen=True, kw_only=True):
    """Node to create for a key."""

    key: Key
    kind: type[bpy.types.Node]

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Creates the node and marks it with its key."""
        return created(keyed.interface.tree, self.kind).bind(lambda built: Mark(key=self.key).write(identity, built))


class Paired(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 zone input/output pair to link via `pair_with_output`."""

    pair: ZonePair

    def applied(self, keyed: OwnedNodes, _identity: Identity) -> Outcome[None]:
        """Pairs the live zone input node with its target output node."""

        def bind_pair(zone_in: bpy.types.Node, zone_out: bpy.types.Node) -> Outcome[None]:
            if not isinstance(zone_in, ZONE_INPUT_TYPES) or not isinstance(zone_out, bpy.types.NodeInternal):
                return Error(Fault.of(HostReason.REFUSED, zone_in, TypeError(f"Cannot pair {type(zone_in).__name__} with {type(zone_out).__name__}")))
            return (
                Ok(None)
                if zone_in.pair_with_output(zone_out)
                else Error(Fault.of(HostReason.REFUSED, zone_in, RuntimeError(f"pair_with_output rejected {self.pair.input_key} -> {self.pair.output_key}")))
            )

        return joined(bind_pair, keyed.node(self.pair.input_key), keyed.node(self.pair.output_key))


class Altered(msgspec.Struct, frozen=True, kw_only=True):
    """Node parts live node lacks."""

    key: Key
    members: Mapping[RnaPath, Value] = MappingProxyType({})
    content: Option[Content] = NOTHING
    parent: Option[Option[Key]] = NOTHING

    def applied(self, keyed: OwnedNodes, identity: Identity, *, index: OwnershipIndex | None = None) -> Outcome[None]:
        """Writes content, then members, then the parent frame, threading `index` into nested `NodeGroup` writes."""

        def framed(live: bpy.types.Node, frame: Option[Key]) -> Outcome[None]:
            return frame.map(keyed.node).default_value(Ok(None)).bind(lambda found: written(live, ("parent",), found)).map(lambda _: None)

        def write_content(live: bpy.types.Node, content: Content) -> Outcome[None]:
            return content.write(live, identity, index=index) if isinstance(content, NodeGroup) else content.write(live, identity)

        return keyed.node(self.key).bind(
            lambda live: (
                self.content
                .map(lambda content: write_content(live, content))
                .default_value(Ok(None))
                .bind(lambda _: assigned(live, self.members))
                .bind(lambda _: self.parent.map(lambda frame: framed(live, frame)).default_value(Ok(None)))
            )
        )


class Connected(msgspec.Struct, frozen=True, kw_only=True):
    """Link tree lacks."""

    link: Link

    def applied(self, keyed: OwnedNodes, _identity: Identity) -> Outcome[None]:
        """Links the two ends, a target its node's members leave unavailable taking no link."""
        return joined(
            lambda source, target: linked_sockets(keyed.interface.tree, source, target, verify_limits=False).map(lambda _: None) if target.enabled else Ok(None),
            keyed.socket(self.link.source.node, self.link.source.socket, output=True),
            keyed.socket(self.link.target.node, self.link.target.socket, output=False),
        )


class Reordered(msgspec.Struct, frozen=True, kw_only=True):
    """Desired link order at one input, top to bottom."""

    target: End
    sources: tuple[End, ...]

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Orders the owned links into the target by the sources' order."""

        def reordered(target: bpy.types.NodeSocket, sources: tuple[bpy.types.NodeSocket, ...]) -> Outcome[None]:
            matched = matched_items(((outlet, link) for link in links_of(target) for source, outlet, _, _ in (endpoints(link),) if Mark.read(identity, source).is_some()), sources)
            return accumulated(Ok(link) if link is not None else Error(Fault.of(Reason.ABSENT, target, member=source)) for source, link in zip(sources, matched, strict=True)).bind(
                lambda desired: ordered(target, desired)
            )

        return joined(reordered, keyed.socket(self.target.node, self.target.socket, output=False), accumulated(keyed.socket(source.node, source.socket, output=True) for source in self.sources))


class Valued(msgspec.Struct, frozen=True, kw_only=True):
    """Socket values live node lacks, by address."""

    key: Key
    inputs: Mapping[str | int, Value] = MappingProxyType({})
    outputs: Mapping[str | int, Value] = MappingProxyType({})

    def applied(self, keyed: OwnedNodes, _identity: Identity) -> Outcome[None]:
        """Writes socket defaults."""
        return (
            keyed
            .node(self.key)
            .bind(lambda live: paired(valued(live.inputs, self.inputs, keyed.directed[self.key][False]), valued(live.outputs, self.outputs, keyed.directed[self.key][True])))
            .map(lambda _: None)
        )


# --- [OPERATIONS] ---------------------------------------------------------------------------


def changes(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, *, index: OwnershipIndex | None = None) -> Outcome[Changes]:
    """Reads an owned tree against its desired graph and resolved interface."""
    graph, interface = (desired.graph, desired.interface) if isinstance(desired, NodeGroup) else (desired, Interface())
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
    return interface.resolved(stocks=STOCK_INPUTS.get(identity).default_value(None)).bind(lambda resolved: planned_changes(graph, tree, identity, resolved, resolved_index))


def planned_changes(graph: Graph, tree: bpy.types.NodeTree, identity: Identity, interface: Interface, resolved_index: OwnershipIndex, /) -> Outcome[Changes]:
    """Plans changes in native write order against the resolved interface."""
    keyed = OwnedNodes.of(tree, identity, graph.contents)
    addressed, marked = keyed.interface, keyed.nodes
    tree = addressed.tree
    placed = graph.placed
    held = {key: node for key, node in marked.items() if key in placed and isinstance(node, placed[key][0].kind)}
    owners = {node: key for key, node in held.items()}
    sockets = {key: keyed.sockets[key] for key in held}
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

    def restated(key: Key, entry: DesiredItem) -> Option[Restated]:
        match entry, items.get(key):
            case (Socket() as socket, _), bpy.types.NodeTreeInterfaceSocket() as item:
                row = Restated(
                    key=key,
                    name=changed(item.name, socket.title),
                    description=changed(item.description, socket.description),
                    members=kind(key, entry).map(lambda _: socket.members).default_with(lambda: differing(item, socket.members)),
                )
            case InterfacePanel() as panel, bpy.types.NodeTreeInterfacePanel() as item:
                row = Restated(
                    key=key,
                    name=changed(item.name, panel.title),
                    description=changed(item.description, panel.description),
                    closed=changed(item.default_closed, panel.closed),
                    toggle=panel.toggle.filter(lambda value: all(differing(toggle, {("default_value",): value}) for toggle in addressed.toggle(item).to_list())),
                )
            case (Socket() as socket, _), _:
                row = Restated(key=key, members=socket.members)
            case _:
                row = Restated(key=key)
        return Some(row).filter(lambda differs: differs != Restated(key=key))

    def stale(
        node_sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs,
        values: Mapping[str | int, Value],
        node_aliases: Mapping[str, str],
        future_interface: Option[Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]],
    ) -> dict[str | int, Value]:
        return {
            address: value
            for address, value in values.items()
            if not any(
                not differing(socket, {("default_value",): value})
                and future_interface.map(
                    lambda future: any(isinstance(socket, sock_kind) for key, (identifier, sock_kind) in future.items() if identifier == socket.identifier if address in {key, identifier})
                ).default_value(value=True)
                for socket in socket_at(node_sockets, address, node_aliases).to_option().to_list()
            )
        }

    def check_content(content: Content, live: bpy.types.Node) -> Outcome[bool]:
        return content.holds(live, identity, index=resolved_index) if isinstance(content, NodeGroup) else content.holds(live, identity)

    def altered(key: Key, node: Node, parent: Option[Key]) -> Outcome[Option[Altered]]:
        def compared(live: bpy.types.Node) -> Outcome[Altered]:
            framed = parent.map(lambda frame: frame in held and held[frame] == live.parent).default_with(lambda: live.parent is None)
            return (
                node.content
                .map(lambda target: check_content(target, live).map(lambda now: NOTHING if now else Some(target)))
                .default_value(Ok(NOTHING))
                .map(lambda content: Altered(key=key, members=differing(live, node.paths), content=content, parent=NOTHING if framed else Some(parent)))
            )

        fresh_row = Altered(key=key, members=node.paths, content=node.content, parent=parent.map(Some))
        return (compared(held[key]) if key in held else Ok(fresh_row)).map(lambda row: Some(row).filter(lambda item: item != Altered(key=key)))

    paired_zones = tuple(Paired(pair=zone) for zone in graph.zones if zone.output_key not in held or getattr(held.get(zone.input_key), "paired_output", None) != held[zone.output_key])

    def linked(
        alterations: tuple[Altered, ...], rewritten: frozenset[Key], surviving: Mapping[Key, tuple[str, type[bpy.types.NodeSocket]]], positions: Mapping[Key, Mapping[bool, Mapping[int, str]]]
    ) -> tuple[tuple[Removed, ...], tuple[Connected, ...], tuple[Reordered, ...], dict[Key, Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]]]:
        future_ids = {key: {output: frozenset(by_position.values()) for output, by_position in sides.items()} for key, sides in positions.items()}

        @cache
        def addressed_end(endpoint: End, *, output: bool) -> End:
            match endpoint.socket:
                case int(position) if endpoint.node in positions:
                    identifier = positions[endpoint.node][output].get(position)
                    return msgspec.structs.replace(endpoint, socket=identifier) if identifier is not None else endpoint
                case int(position) if endpoint.node in held and endpoint.node not in rewritten:
                    live = held[endpoint.node]
                    return socket_at(live.outputs if output else live.inputs, position).map(lambda socket: msgspec.structs.replace(endpoint, socket=socket.identifier)).default_value(endpoint)
                case str(address) if endpoint.node in directed:
                    return msgspec.structs.replace(endpoint, socket=directed[endpoint.node][output].get(address, address))
                case _:
                    return endpoint

        def unavailable(link: Link) -> bool:
            end = addressed_end(link.target, output=False)
            return end.node in held and end.node not in rewritten and socket_at(held[end.node].inputs, end.socket).map(lambda socket: not socket.enabled).default_value(value=False)

        own = {key: surviving for key, live in held.items() if isinstance(live, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput)}
        pointed = {
            change.key: {
                item: (identifier, bpy.types.NodeSocket)
                for found_tree in resolved_index.lookup(group.graph.kind, group.key).to_list()
                for item, identifier in InterfaceKeys.of(found_tree, identity).retained(group.interface).items()
            }
            for change in alterations
            if change.key in held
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
        desired_links: defaultdict[End, list[End]] = defaultdict(list)
        seq.iter(lambda declared: desired_links[declared.target].append(declared.source))(wanted_links)
        return (
            tuple(Removed(item=link) for link in existing if link not in kept_links),
            tuple(Connected(link=link) for link, found in zip(reversed(wanted_links), reversed(matched), strict=True) if found is None),
            tuple(
                Reordered(target=target, sources=tuple(sources))
                for target, sources in desired_links.items()
                if len(sources) > 1 and tuple(present.get(addressed_end(target, output=False), ())) != tuple(addressed_end(source, output=True) for source in sources)
            ),
            interfaces,
        )

    def assembled(rows: tuple[Option[Altered], ...]) -> Changes:
        alterations = tuple(row for altered_opt in rows for row in altered_opt.to_list())
        altered_contents = {row.key: content for row in alterations if row.key in held for content in row.content.to_list() if isinstance(content, ItemContent) and not isinstance(content, NodeGroup)}
        own_positions = {key: content.positions(held[key], identity) for key, content in altered_contents.items()}
        paired_input_positions = {
            zone.input_key: content.paired_positions(held[zone.output_key], held[zone.input_key])
            for zone in graph.zones
            if zone.input_key in held and zone.input_key not in own_positions and isinstance(content := altered_contents.get(zone.output_key), ZoneItems)
        }
        newly_paired_inputs = {
            row.pair.input_key: {False: dict[int, str](), True: dict[int, str]()}
            for row in paired_zones
            if row.pair.input_key in held and row.pair.input_key not in own_positions and row.pair.input_key not in paired_input_positions
        }
        positions = {**own_positions, **paired_input_positions, **newly_paired_inputs}
        zone_touched = frozenset(key for row in paired_zones for key in (row.pair.input_key, row.pair.output_key))
        rewritten = frozenset(row.key for row in alterations if row.members or row.content.is_some()) | zone_touched
        entries = {key: entry for key, entry, _, _ in walked}
        surviving = {key: (address, bpy.types.NodeSocketBool if isinstance(entry := entries[key], InterfacePanel) else entry[0].refined) for key, address in addressed.retained(interface).items()}
        disconnected, connected, reordered, interfaces = linked(alterations, rewritten, surviving, positions)
        values = tuple(
            Valued(
                key=key,
                inputs=stale(held[key].inputs, node.inputs, directed[key][False], future := option.of_optional(interfaces.get(key))),
                outputs=stale(held[key].outputs, node.outputs, directed[key][True], future),
            )
            if key in held and key not in rewritten
            else Valued(key=key, inputs=node.inputs, outputs=node.outputs)
            for key, (node, _) in placed.items()
        )
        return (
            disconnected,
            (
                *(Configured(members=members) for members in (differing(tree, graph.paths),) if members),
                *(Withdrawn(key=key) for identifier in reversed(tuple(addressed.live)) for key in option.of_optional(inverse.get(identifier)).to_list() if key not in wanted or key in fresh),
                *(Declared(key=key, entry=entry) for key, entry, _, _ in walked if key in fresh),
                *(Removed(item=node) for node in marked.values() if node not in owners),
                *(Added(key=key, kind=node.kind) for key, (node, _) in placed.items() if key not in held),
            ),
            tuple(
                sorted(
                    (
                        row
                        for key, entry, parent, position in walked
                        for row in Some(Placed(key=key, kind=kind(key, entry), place=Some((parent, position)) if parent in shifted else NOTHING))
                        .filter(lambda row: row != Placed(key=row.key))
                        .to_list()
                    ),
                    key=lambda row: -depth(row.key),
                )
            ),
            paired_zones,
            alterations,
            connected,
            reordered,
            tuple(row for row in values if row.inputs or row.outputs),
            tuple(row for key, entry, _, _ in walked for row in restated(key, entry).to_list()),
        )

    return accumulated(altered(key, node, parent) for key, (node, parent) in placed.items()).map(assembled)


def reconciled(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, *, index: OwnershipIndex | None = None) -> Outcome[Changes]:
    """Writes `changes` rows phase by phase using one shared O(M) ownership index over `bpy.data.node_groups`."""
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
    contents = (desired.graph if isinstance(desired, NodeGroup) else desired).contents

    def apply_row(keyed: OwnedNodes, row: ChangeRow) -> Outcome[None]:
        return row.applied(keyed, identity, index=resolved_index) if isinstance(row, Altered) else row.applied(keyed, identity)

    def wrote(phase: tuple[ChangeRow, ...]) -> Outcome[None]:
        keyed = OwnedNodes.of(tree, identity, contents)
        return accumulated(apply_row(keyed, row) for row in phase).map(lambda _: None)

    return changes(desired, tree, identity, index=resolved_index).bind(lambda rows: reduce(lambda done, phase: done.bind(lambda _: wrote(phase)), filter(None, rows), Ok(None)).map(lambda _: rows))


def made(group: NodeGroup, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING, index: OwnershipIndex | None = None) -> Outcome[bpy.types.NodeTree]:
    """Reconciles a reused or newly created group tree using one O(M) ownership index per call."""
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
    existing = resolved_index.lookup(group.graph.kind, group.key, of=of) if group.single else NOTHING

    def create_new() -> Outcome[bpy.types.NodeTree]:
        def initialize(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            return group.ownership.owned(identity, tree, of=of).bind(
                lambda owned_tree: reconciled(group, owned_tree, identity, index=resolved_index).map(lambda _: resolved_index.record(owned_tree, group.key, of=of))
            )

        return kept_block(new_group(group.graph.kind, group.name), initialize)

    return existing.map(lambda tree: reconciled(group, tree, identity, index=resolved_index).map(lambda _: tree)).default_with(create_new)


def valued(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes socket defaults by identifier, enabled position, or keyed alias."""
    return accumulated(socket_at(sockets, address, keyed).bind(lambda socket: written(socket, ("default_value",), value)) for address, value in values.items()).map(lambda _: None)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["Added", "Altered", "ChangeRow", "Changes", "Configured", "Connected", "NodeGroup", "OwnershipIndex", "Paired", "Removed", "Reordered", "Valued", "changes", "made", "reconciled", "valued"]
