"""Edits that bring a live tree to a declaration in one scope, keeping what a person added."""

from collections.abc import Callable, Hashable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, partial
from itertools import chain, starmap
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import copy_id, remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag, property_identifier
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import owning_id
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.nodes.errors import NodeReason
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.graphs import Graph, GroupDefinition, Link, Node, ZonePair
from rasm.nodes.interfaces.items import DeclaredItems, is_zone, matched_items
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.contents import NodeContent, NodeSettings
from rasm.nodes.trees.editing import group_tree, new_group, new_node, set_group_tree, tree_of
from rasm.nodes.trees.interfaces import edited_interface
from rasm.nodes.trees.keys import KeyedTree, NodeSockets
from rasm.nodes.trees.layout import arrange_tree
from rasm.nodes.trees.links import endpoints, links_of, preserve_links, reconcile_links, rerouted, SocketAddress, top_first
from rasm.nodes.trees.traversal import predecessors, successors
from rasm.nodes.trees.writes import applied_changes, recalled, remembered
from rasm.records import transactions
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.iterables import grouped, reachable
from rasm.records.transactions import remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

CONVERTIBLE: Final = frozenset({"BOOLEAN", "INT", "RGBA", "VALUE", "VECTOR"})
PLACEMENT: Final = frozenset({"location", "location_absolute"})

# --- [TYPES] ----------------------------------------------------------------------------


class Stated(msgspec.Struct, frozen=True, array_like=True):
    """Members and socket values the last declaration gave a node, and whether its key came from them."""

    members: tuple[str, ...] = ()
    sockets: tuple[tuple[str, bool], ...] = ()
    derived: bool = True

    @staticmethod
    def slot(namespace: str, /) -> str:
        """Custom property of a node holding the record."""
        return property_identifier(namespace, "stated")

    @staticmethod
    def read(node: bpy.types.Node, namespace: str, /) -> "Stated":
        """Reads what a node was last told, nothing for a node no edit has recorded."""
        return recalled(node, Stated.slot(namespace), Stated) or Stated()


class Wires(msgspec.Struct, frozen=True, kw_only=True):
    """Links between the owned nodes of a tree by key and socket identifier, as the last edit declared them and as they run through nodes a person placed between."""

    keys: Mapping[bpy.types.Node, Identifier]
    recorded: tuple[tuple[Identifier, str, Identifier, str], ...] | None
    rows: tuple[tuple[Identifier, str, Identifier, str], ...]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, namespace: str, original: Mapping[Identifier, bpy.types.Node], /) -> "Wires":
        """Reads the recorded links, and the live ones into every input nothing was recorded for."""
        keys = {node: key for key, node in original.items()}
        recorded = recalled(tree, property_identifier(namespace, "node_links"), tuple[tuple[Identifier, str, Identifier, str], ...])
        incoming = grouped((link.to_node, link) for link in top_first(tree) if link.is_valid)

        def upstream(link: bpy.types.NodeLink) -> Iterator[bpy.types.NodeLink]:
            """Links that leave the nearest owned nodes above a link, past nodes a person placed."""
            walked = reachable((link,), lambda each: () if each.from_node in keys else incoming.get(each.from_node, ()))
            return (each for each in walked if each.from_node in keys)

        told = frozenset((target, inlet) for _, _, target, inlet in recorded or ())
        live = (
            (keys[source], outlet.identifier, keys[node], inlet.identifier)
            for node in keys
            for link in incoming.get(node, ())
            for _, _, _, inlet in (endpoints(link),)
            if (keys[node], inlet.identifier) not in told
            for source, outlet, _, _ in map(endpoints, upstream(link))
        )
        return cls(keys=keys, recorded=recorded, rows=(*(row for row in recorded or () if row[0] in original and row[2] in original), *live))


class Successors(msgspec.Struct, frozen=True, kw_only=True):
    """What took the place of retired nodes in the declared graph."""

    original: Mapping[Identifier, bpy.types.Node]
    selected: frozenset[bpy.types.Node]
    wires: Wires
    stated: Mapping[SocketAddress, tuple[SocketAddress, ...]]

    def of(self, key: Identifier, outlet: str, /) -> SocketAddress | None:
        """Output that now feeds what an output of a retired node fed, its namesake on the new node where another output did."""
        leaving = sorted((row for row in self.wires.rows if row[0] == key), key=lambda row: row[1] != outlet)
        found = next((place for _, _, target, inlet in leaving for place in self._feeding(target, inlet)), None)
        if found is None or any(row[1] == outlet for row in leaving):
            return found
        namesake = next((socket for socket in found.node.outputs if socket.enabled and socket.identifier == outlet), None)
        return None if namesake is None else SocketAddress.of(namesake)

    def _feeding(self, target: Identifier, inlet: str, /) -> tuple[SocketAddress, ...]:
        """Output declared for an input now, or what took the place of the input's own node."""
        node = self.original[target]
        if node not in self.selected:
            onward = next((row[1] for row in self.wires.rows if row[0] == target), None)
            return () if onward is None else tuple(filter(None, (self.of(target, onward),)))
        before = frozenset(self.original[source] for source, _, fed, socket in self.wires.rows if (fed, socket) == (target, inlet))
        places = self.stated.get(SocketAddress(node=node, identifier=inlet, output=False), ())
        return places if len(places) == 1 else tuple(place for place in places if place.node not in before)[:1]

    def moved(self, tree: bpy.types.NodeTree, artist: tuple[bpy.types.NodeLink, ...], /) -> Outcome[bool]:
        """Moves a person's links that leave retired nodes to what took the place of each, where Blender converts its value to the one they read and it reads nothing of theirs."""
        onward = successors(tree)

        def successor(link: bpy.types.NodeLink) -> bpy.types.NodeSocket | None:
            source, outlet, reader, _ = endpoints(link)
            place = None if source in self.selected or source not in self.wires.keys else self.of(self.wires.keys[source], outlet.identifier)
            found = None if place is None or place.node in reachable((reader,), onward.__getitem__) else place.socket().to_option().to_optional()
            return found if found is not None and found.enabled and (found.type == outlet.type or {found.type, outlet.type} <= CONVERTIBLE) else None

        places = {link: found for link in artist if (found := successor(link)) is not None}

        def relinked(target: bpy.types.NodeSocket) -> Outcome[bool]:
            held = links_of(target)
            wanted = tuple((places.get(link) or endpoints(link)[1], target, link.is_muted) for link in held)
            return reconcile_links(tree, wanted, held, lambda _: True, restore=True).map(lambda _: True)

        return applied_changes(map(relinked, dict.fromkeys(endpoints(link)[3] for link in places)))


class Reconciliation:
    """One edit of any number of trees, whose link snapshots and undo steps run back together and whose removals wait until every write succeeded."""

    def __init__(self, namespace: str, resources: ExitStack, links: ExitStack, rollback: ExitStack, /) -> None:
        self.namespace = namespace
        self.resources = resources
        self.links = links
        self.rollback = rollback
        self.updated: dict[bpy.types.NodeTree, GroupDefinition] = {}
        self.watched: set[bpy.types.NodeTree] = set()
        self.retired: list[Callable[[], object]] = []
        self.detached: set[bpy.types.NodeTree] = set()
        self.excluded: dict[bpy.types.NodeTree, frozenset[str]] = {}
        self.carried: dict[bpy.types.NodeTree, frozenset[bpy.types.NodeReroute]] = {}

    @cached_property
    def groups(self) -> dict[tuple[type[bpy.types.NodeTree], OwnershipTag], bpy.types.NodeTree]:
        return {
            (type(tree), mark): tree
            for tree in sorted(bpy.data.node_groups, key=lambda tree: tree.session_uid, reverse=True)
            if tree.library is None and tree.override_library is None
            for mark in OwnershipTag.read(self.namespace, tree).to_list()
        }

    # --- [DEFINITIONS]

    def define(self, group: GroupDefinition, tree: bpy.types.NodeTree, adopt: Mapping[Identifier, bpy.types.Node] = MappingProxyType({}), /) -> Outcome[bool]:
        """Brings a tree to a definition, once for every group node that uses it."""
        match self.updated.get(tree):
            case None:
                self.updated[tree] = group
                return group.interface.resolved().bind(lambda interface: self.graph(group.graph, tree, interface, adopt=adopt))
            case current if current is group or current.digest_form == group.digest_form:
                return Ok(False)
            case _:
                return Error(Fault.of(Reason.INVALID, tree, group.key, member="shared group definition"))

    def make(self, group: GroupDefinition, /, *, of: Option[bpy.types.ID] = NOTHING, name: str | None = None) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        """Finds the shared tree of a definition and brings it up to date, one of a version staying as it stands, or makes one."""
        canonical = self.groups.get((group.graph.kind, OwnershipTag(key=group.key, source=of.to_optional()))) if group.single else None
        return (
            (Ok(False) if group.versioned else self.define(group, canonical)).map(lambda changed: (canonical, changed))
            if canonical is not None
            else new_group(group.graph.kind, name or group.name).bind(lambda tree: self._new(group, tree, of)).map(lambda tree: (tree, True))
        )

    def _new(self, group: GroupDefinition, tree: bpy.types.NodeTree, of: Option[bpy.types.ID], /) -> Outcome[bpy.types.NodeTree]:
        slot = None if group.single else tree.session_uid

        def fill(live: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            self.groups[type(live), OwnershipTag(key=group.key, source=of.to_optional(), slot=slot)] = live
            return self.define(group, live).map(lambda _: live)

        return group.ownership.adopt(self.namespace, tree, source=of.to_optional(), slot=slot, scope=self.resources).bind(fill)

    def place(self, group: GroupDefinition, node: bpy.types.Node, /) -> Outcome[bool]:
        """Gives a group node its definition, leaving one a person attached."""
        attached = group_tree(node).to_optional()
        origin = OwnershipTag.read(self.namespace, attached).to_optional() if attached is not None else None
        compatible = origin is not None and origin.key == group.key and isinstance(attached, group.graph.kind)

        def attach(native: tuple[bpy.types.NodeTree, bool]) -> Outcome[bool]:
            tree, changed = native
            if tree == attached:
                return Ok(changed)
            for host in owning_id(node, bpy.types.NodeTree).to_list():
                self._watch(host)
            self.rollback.callback(write, node, {"node_tree": attached})
            self.detached.update(option.of_optional(attached).to_list())
            return set_group_tree(node, tree).map(lambda _: True)

        if attached is not None and (origin is None or (compatible and (origin.source is not None or attached != self.groups.get((type(attached), origin))))):
            return Ok(False)
        if attached is not None and origin is not None and compatible and not group.single:
            return (
                self.define(group, attached)
                if origin.slot is not None and attached.users == 1 + int(attached.use_fake_user)
                else copy_id(attached).bind(lambda copy: self._new(group, copy, NOTHING)).bind(lambda copy: attach((copy, True)))
            )
        return self.make(group, name=f".{group.name}").bind(attach)

    def finish(self) -> Outcome[None]:
        """Removes what the committed edit left behind."""

        def discard(candidates: set[bpy.types.NodeTree]) -> Outcome[None]:
            unused = {
                tree for tree in candidates if tree.users == 0 for mark in OwnershipTag.read(self.namespace, tree).to_list() if mark.slot is not None and self.groups.get((type(tree), mark)) == tree
            }
            children = {child for tree in unused for node in tree.nodes for child in group_tree(node).to_list()} - unused
            return remove_ids(tuple(unused)).bind(lambda _: discard(children)) if unused else Ok(None)

        return (
            accumulated(bpy_call(self.namespace, retire) for retire in (*self.retired, *starmap(partial(partial, _drop_loose), self.carried.items())))
            .bind(lambda _: discard(self.detached))
            .map_error(
                lambda faults: (msgspec.structs.replace(faults[0], reason=NodeReason.RETIREMENT_FAILED), *(msgspec.structs.replace(fault, reason=NodeReason.RETIREMENT_FAILED) for fault in faults[1:]))
            )
        )

    def _watch(self, tree: bpy.types.NodeTree, /) -> None:
        if tree not in self.watched:
            self.watched.add(tree)
            preserve_links(tree, self.links)

    # --- [GRAPHS]

    def graph(self, graph: Graph, tree: bpy.types.NodeTree, interface: Interface | None = None, /, *, adopt: Mapping[Identifier, bpy.types.Node] = MappingProxyType({})) -> Outcome[bool]:
        """Brings the nodes, links, zones and interface of a tree to a declaration, every step that is still there on the node it had."""
        self._watch(tree)
        adopted = frozenset(adopt.values())
        held = {key: node for key, node in KeyedTree.of(tree, self.namespace).nodes.items() if node not in adopted}
        original = {**held, **adopt}
        managed = adopted.union(held.values())
        wires = Wires.of(tree, self.namespace, original)
        steps = self._steps(graph, KeyedTree.of(tree, self.namespace), original, wires)
        selected = {key: original[steps[key]] for key in graph.nodes if key in steps}
        contents = graph.contents
        active = "is_active_output"

        @cache
        def watch_users() -> None:
            for owner in bpy.data.user_map(subset=(tree,)).get(tree, ()) if tree.users else ():
                for parent in tree_of(owner).to_option().to_list():
                    self._watch(parent)

        def keyed() -> NodeSockets:
            return NodeSockets(keyed=KeyedTree.of(tree, self.namespace), nodes=selected, contents=contents, excluded=self.excluded)

        def add(key: Identifier, /) -> Outcome[bool]:
            def include(node: bpy.types.Node) -> Outcome[bool]:
                selected[key] = node
                return OwnershipTag(key=key).write(self.namespace, node).map(lambda _: True)

            return remove_on_exit(self.rollback, tree.nodes.remove, new_node(tree, graph.nodes[key].kind)).bind(include)

        def changes() -> Iterator[Outcome[bool]]:
            yield from (self._marked(node, OwnershipTag(key=key)) for key, node in adopt.items())
            yield from (
                self._marked(original[old], msgspec.structs.replace(mark, key=key)) for key, old in steps.items() if key != old for mark in OwnershipTag.read(self.namespace, original[old]).to_list()
            )
            yield write(tree, graph.members, scope=self.rollback).map(bool)
            ports = tuple(edited_interface(KeyedTree.of(tree, self.namespace), wanted, self.rollback, watch_users) for wanted in (() if interface is None else (interface,)))
            yield from (port.map(lambda edit: edit.changed) for port in ports)
            edits = tuple(port.ok for port in ports if isinstance(port, Ok))
            for edit in edits:
                if edit.retiring:
                    self.excluded[tree] = frozenset(item.identifier for item in edit.retiring if isinstance(item, bpy.types.NodeTreeInterfaceSocket))
                    self.retired.append(edit.prune)
            yield from (add(key) for key in graph.nodes if key not in selected)
            live = keyed()
            yield from (_pair(pair, live, self.rollback) for pair in graph.zones)
            for key, spec in graph.nodes.items():
                node = selected[key]
                yield write(node, spec.members, scope=self.rollback).map(bool)
                yield self._unstated(node, spec, members=tuple(path for path in Stated.read(node, self.namespace).members if path not in spec.members and path not in PLACEMENT))
                if spec.parent is not None or node.parent in managed:
                    parent = live.node(spec.parent) if spec.parent is not None else Ok(None)
                    yield parent.bind(lambda frame: write(node, {"parent": frame}, scope=self.rollback).map(bool))
            for key, content in contents.items():
                node = selected[key]
                filled = self._filled(node, content)
                yield filled
                if isinstance(content, DeclaredItems) and filled.default_value(value=False):
                    self.retired.extend(native.prune for native, _ in content.collections(node, self.namespace).default_value(()))

            joined = self._links(graph.links, keyed(), original, wires, adopted)
            yield joined.map(lambda result: result[1])
            yield self._values(graph, keyed())
            yield from (edit.restate() for edit in edits)
            additions = tuple(node for key, node in selected.items() if node not in managed and PLACEMENT.isdisjoint(graph.nodes[key].members))
            if additions and not tree.is_runtime_data:
                yield arrange_tree(tree, self.namespace, nodes=additions)
            yield joined.map(lambda result: self._retire(tree, managed, frozenset(selected.values()), result[0]))
            copies = frozenset(tree.nodes) - managed.union(selected.values())
            self.retired.extend(partial(node.__delitem__, self.namespace) for node in copies if OwnershipTag.read(self.namespace, node).is_some())

        for node in tree.nodes:
            if getattr(node, active, False):
                self.rollback.callback(write, node, {active: True})
        return applied_changes(changes())

    def _filled(self, node: bpy.types.Node, content: NodeContent, /) -> Outcome[bool]:
        """Gives a node what it is declared to hold."""
        match content:
            case GroupDefinition():
                return self.place(content, node)
            case NodeSettings():
                return content.reconcile(node, self.namespace, scope=self.resources, rollback=self.rollback)
            case _:
                return Error(Fault.of(Reason.INVALID, node, type(content), member="node content"))

    def _marked(self, node: bpy.types.Node, mark: OwnershipTag, /) -> Outcome[bool]:
        """Puts a live node under another mark, which a rollback takes back."""
        prior = OwnershipTag.read(self.namespace, node)
        if prior == Some(mark):
            return Ok(False)

        def restore() -> None:
            match prior:
                case Some(held):
                    held.write(self.namespace, node)
                case _:
                    node.pop(self.namespace, None)

        self.rollback.callback(restore)
        return mark.write(self.namespace, node).map(lambda _: True)

    def _steps(self, graph: Graph, keyed: KeyedTree, original: Mapping[Identifier, bpy.types.Node], wires: Wires, /) -> dict[Identifier, Identifier]:
        """Live key of every declared node that has one: its own, else that of the node standing where it stands."""
        feeding = grouped((link.target.node, link) for link in graph.links)
        fed = grouped((target, (inlet, source)) for source, _, target, inlet in wires.rows)

        @cache
        def kindred(key: Identifier, live: Identifier, /) -> bool:
            return isinstance(original[live], graph.nodes[key].kind)

        @cache
        def alike(key: Identifier, live: Identifier, /) -> bool:
            node, spec = original[live], graph.nodes[key]
            groups = (content for content in spec.content.to_list() if not isinstance(content, NodeSettings))
            modes = {path: value for path, value in spec.members.items() if isinstance(value, str)}
            return kindred(key, live) and not differing(node, modes) and all(group.holds(node, self.namespace).default_value(value=False) for group in groups)

        @cache
        def feeds(key: Identifier, live: Identifier, /) -> tuple[tuple[str, Identifier], ...]:
            sockets = NodeSockets(keyed=keyed, nodes={key: original[live]}, contents=graph.contents)
            return tuple((socket.identifier, link.source.node) for link in feeding.get(key, ()) for socket in sockets.socket(key, link.target.socket, output=False).to_option().to_list())

        known = {key: key for key in graph.nodes if key in original and kindred(key, key)}
        fresh = tuple(key for key, node in graph.nodes.items() if node.derived and key not in known)
        idle = tuple(key for key, node in original.items() if key not in known and Stated.read(node, self.namespace).derived)
        sources = {key: tuple(link.source.node for link in feeding.get(key, ())) for key in graph.nodes}
        return known | (same_steps(fresh, sources, feeds, idle, {key: fed.get(key, ()) for key in original}, known, alike=alike, kindred=kindred) if fresh and idle else {})

    def _unstated(self, node: bpy.types.Node, spec: Node, *, members: tuple[str, ...] = (), sockets: tuple[tuple[str, bool], ...] = ()) -> Outcome[bool]:
        """Gives a node its own value back for what an earlier declaration stated and this one leaves to it, as a new node of its class holds it."""
        if not (members or sockets):
            return Ok(False)

        def restored(fresh: bpy.types.Node) -> Outcome[bool]:
            values = {path: descriptor.read(owner) for path in members for owner, descriptor in Descriptor.located(fresh, path).to_option().to_list()}
            defaults = (
                SocketAddress(node=node, identifier=name, output=output).write(descriptor.read(owner), self.rollback)
                for name, output in sockets
                if any(socket.identifier == name for socket in (node.outputs if output else node.inputs))
                for socket in SocketAddress(node=fresh, identifier=name, output=output).socket().to_option().to_list()
                for owner, descriptor in Descriptor.located(socket, "default_value").to_option().to_list()
            )
            return applied_changes(chain((write(node, values, scope=self.rollback).map(bool),), defaults))

        with ExitStack() as scratch:

            def reference(group: bpy.types.NodeTree) -> Outcome[bpy.types.Node]:
                attached = group_tree(node).to_list()
                return new_node(group, spec.kind).bind(
                    lambda fresh: accumulated((write(fresh, spec.members), *(set_group_tree(fresh, tree).map(lambda _: True) for tree in attached))).map(lambda _: fresh)
                )

            def blank(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                return remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(type(tree), ".defaults"))

            owner = owning_id(node, bpy.types.NodeTree).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
            return owner.bind(blank).bind(reference).bind(restored)

    def _values(self, graph: Graph, keyed: NodeSockets, /) -> Outcome[bool]:
        """Writes the declared socket values, and records what each node was told so a later edit knows what it no longer says."""

        def settled(key: Identifier, spec: Node, rows: tuple[tuple[SocketAddress, Value], ...], /) -> Outcome[bool]:
            node = keyed.nodes[key]
            stated = Stated(members=tuple(spec.members), sockets=tuple((address.identifier, address.output) for address, _ in rows), derived=spec.derived)
            dropped = tuple(socket for socket in Stated.read(node, self.namespace).sockets if socket not in stated.sockets)
            return applied_changes((
                self._unstated(node, spec, sockets=dropped),
                *(address.write(value, self.rollback) for address, value in rows),
                remembered(node, Stated.slot(self.namespace), stated, self.rollback),
            ))

        def addressed(key: Identifier, spec: Node, /) -> Outcome[tuple[tuple[SocketAddress, Value], ...]]:
            sides = ((False, spec.inputs), (True, spec.outputs))
            return accumulated(keyed.socket(key, address, output=output).map(lambda socket: (SocketAddress.of(socket), value)) for output, values in sides for address, value in values.items())

        return applied_changes(addressed(key, spec).bind(partial(settled, key, spec)) for key, spec in graph.nodes.items())

    def _retire(self, tree: bpy.types.NodeTree, original: frozenset[bpy.types.Node], selected: frozenset[bpy.types.Node], artist: frozenset[bpy.types.Node], /) -> bool:
        retiring = original - selected
        if not retiring:
            return False
        incoming = predecessors(tree)
        frames = {parent for node in tree.nodes if node not in original and node not in selected and (parent := node.parent) is not None and parent in retiring}
        preserved = frozenset(reachable((retiring & artist) | frames, lambda node: tuple(source for source in (*incoming[node], node.parent) if source is not None and source in retiring)))
        gone = retiring - preserved
        self.detached.update(child for node in gone for child in group_tree(node).to_list())
        self.retired.extend(partial(node.__delitem__, self.namespace) for node in tree.nodes if node in preserved)
        self.retired.extend(partial(tree.nodes.remove, node) for node in tree.nodes if node in gone)
        return True

    def _links(
        self, links: tuple[Link, ...], keyed: NodeSockets, original: Mapping[Identifier, bpy.types.Node], wires: Wires, adopted: frozenset[bpy.types.Node], /
    ) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
        """Joins the declared sockets, moves a person's links off retired nodes, and answers which nodes their links still reach.

        A link belongs to this namespace when it recorded it last time or when it touches a node being
        adopted, and one through reroutes goes by the sockets at its two ends. A person's link into a
        declared input stays in place of the declared one.

        Returns:
            Nodes a person's links reach, and whether any link changed.
        """
        tree, slot = keyed.keyed.tree, property_identifier(self.namespace, "node_links")
        selected = {node: key for key, node in keyed.nodes.items()}
        traced = rerouted(tree)
        ours = {link: ends for link in top_first(tree) for ends in (traced(link),) if link.to_node in wires.keys and ends[0].node in wires.keys}

        def address(link: bpy.types.NodeLink) -> tuple[Identifier, str, Identifier, str]:
            source, (_, _, target, inlet) = SocketAddress.of(ours[link][0]), endpoints(link)
            return wires.keys[source.node], source.identifier, wires.keys[target], inlet.identifier

        recorded = ours if wires.recorded is None else matched_items(((address(link), link) for link in ours), wires.recorded)
        claim = frozenset((*(link for link in recorded if link is not None), *(link for link, (origin, _) in ours.items() if link.to_node in adopted or origin.node in adopted)))
        carried = frozenset(reroute for link in ours if link in claim for reroute in ours[link][1])

        def resolve(link: Link) -> Outcome[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]]:
            ends = combined(keyed.socket(link.source.node, link.source.socket, output=True), keyed.socket(link.target.node, link.target.socket, output=False))
            return ends.map(lambda source, target: (source, target, link.muted))

        def apply(rows: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...]) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
            stated = tuple((SocketAddress.of(source), SocketAddress.of(target)) for source, target, _ in rows)
            artist_inputs = {link.to_socket for link in tree.links if link not in claim and link.to_node not in carried}
            singles = {target: index for index, (_, target, _) in enumerate(rows) if not target.is_multi_input}
            wanted = tuple(row for index, row in enumerate(rows) for _, target, _ in (row,) if target.is_multi_input or (target not in artist_inputs and singles[target] == index))
            edit = reconcile_links(tree, wanted, tuple(link for link in ours if link in claim), lambda link: link.to_node in selected)
            return edit.bind(partial(settle, stated))

        def settle(stated: tuple[tuple[SocketAddress, SocketAddress], ...], edit: tuple[tuple[bpy.types.NodeLink, ...], bool], /) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
            connected, changed = edit
            self.carried.update({tree: carried} if carried else {})
            record = tuple((selected[source.node], source.identifier, selected[target.node], target.identifier) for source, target in stated)
            mine = claim.union(connected)
            follow = Successors(original=original, selected=frozenset(selected), wires=wires, stated=grouped((target, source) for source, target in stated))
            moved = follow.moved(tree, tuple(link for link in tree.links if link not in mine and link.to_node not in carried))
            return combined(moved, remembered(tree, slot, record, self.rollback)).map(lambda relinked, stored: (touched(mine), any((changed, relinked, stored))))

        def touched(mine: frozenset[bpy.types.NodeLink], /) -> frozenset[bpy.types.Node]:
            trace = rerouted(tree)
            ends = ((link.to_node, *trace(link)) for link in tree.links if link not in mine and link.to_node not in carried)
            return frozenset(node for target, origin, passed in ends for node in (target, *passed, origin.node) if node is not None)

        return accumulated(map(resolve, links)).bind(apply)


# --- [OPERATIONS] -----------------------------------------------------------------------


def reconcile_tree(
    desired: Graph | GroupDefinition | Expr | tuple[Expr, ...],
    holder: bpy.types.ID,
    namespace: str,
    /,
    *,
    adopt: Mapping[Identifier, bpy.types.Node] = MappingProxyType({}),
    scope: ExitStack | None = None,
) -> Outcome[bool]:
    """Brings the tree of a data-block to a declaration in place, keeping the nodes, links and values a person added.

    Args:
        desired: Graph, group definition, or the expressions of the tree's output nodes.
        holder: Node group, or material, world or light with a tree of its own.
        namespace: Name the tree's owned nodes, sockets and links are stored under.
        adopt: Live nodes this call takes over by key, with every link that joins one to an owned node.
        scope: Holds the undo steps of the edit when given.

    Returns:
        Whether anything changed.
    """

    def edited(tree: bpy.types.NodeTree, /) -> Outcome[bool]:
        def run(edit: Reconciliation, /) -> Outcome[bool]:
            match desired:
                case GroupDefinition():
                    return edit.define(desired, tree, adopt)
                case Graph():
                    return edit.graph(desired, tree, adopt=adopt)
                case _:
                    return Graph.of(type(tree), *((desired,) if isinstance(desired, Expr) else desired)).bind(lambda graph: edit.graph(graph, tree, adopt=adopt))

        return in_edit(namespace, run, scope)

    return tree_of(holder).bind(edited)


def in_edit[T](namespace: str, run: Callable[[Reconciliation], Outcome[T]], scope: ExitStack | None, /) -> Outcome[T]:
    """Runs one edit, undoing all of it on a fault and removing what it left behind on success."""
    with ExitStack() as resources, ExitStack() as links, ExitStack() as rollback:
        edit = Reconciliation(namespace, resources, links, rollback)

        def commit(value: T) -> Outcome[T]:
            rollback.pop_all()
            links.pop_all()
            return transactions.commit(Ok(value), resources, scope).bind(lambda published: edit.finish().map(lambda _: published))

        return run(edit).bind(commit)


def _drop_loose(tree: bpy.types.NodeTree, reroutes: frozenset[bpy.types.NodeReroute], /) -> None:
    """Removes the reroutes that no longer lead to a node."""
    leading = grouped((source, target) for source, _, target, _ in map(endpoints, tree.links) if isinstance(source, bpy.types.NodeReroute))
    for node in tuple(node for node in reroutes if all(isinstance(end, bpy.types.NodeReroute) for end in reachable((node,), lambda end: leading.get(end, ())))):
        tree.nodes.remove(node)


def _pair(pair: ZonePair, keyed: NodeSockets, rollback: ExitStack, /) -> Outcome[bool]:
    def connect(source: bpy.types.Node, target: bpy.types.Node) -> Outcome[bool]:
        if not is_zone(source) or not isinstance(target, bpy.types.NodeInternal):
            return Error(Fault.of(Reason.INVALID, source.name, target.name, member="zone endpoints"))
        prior = source.paired_output
        if prior == target:
            return Ok(False)
        if isinstance(prior, bpy.types.NodeInternal):
            rollback.callback(source.pair_with_output, prior)
        refused = partial(Fault.of, BlenderReason.REFUSED, pair)
        return catch(source.pair_with_output, exception=RuntimeError)(target).map_error(refused).filter_with(bool, lambda _: Fault.of(Reason.INVALID, pair, member="paired output"))

    return combined(keyed.node(pair.input_key), keyed.node(pair.output_key)).bind(connect)


# --- [MATCHING]


def same_steps[D: Hashable, L: Hashable](
    fresh: Iterable[D],
    sources: Mapping[D, tuple[D, ...]],
    feeds: Callable[[D, L], Iterable[tuple[str, D]]],
    idle: Iterable[L],
    held: Mapping[L, tuple[tuple[str, L], ...]],
    known: Mapping[D, L],
    *,
    alike: Callable[[D, L], bool],
    kindred: Callable[[D, L], bool],
) -> dict[D, L]:
    """Finds the live node of every new step that stands where a live one stood, from the outputs down.

    A step stays the same node while it feeds the same socket of the same consumer, reads the same
    sources, or lies next to them past steps an edit inserted or removed. Steps that agree in mode go
    first, then those whose sources line up, then those of one kind alone.

    Args:
        fresh: New steps without a live node, in the order they are matched.
        sources: Nodes feeding every node of the new graph, in input order.
        feeds: Inputs of a new step as the sockets of a live node, each with the node feeding it.
        idle: Live nodes no new step has claimed.
        held: Inputs of every live node by socket, each with the node feeding it.
        known: Live nodes of the steps already settled.
        alike: Whether a step and a live node agree in kind and mode.
        kindred: Whether they agree in kind.

    Returns:
        Live node of each step matched here.
    """
    pending, spare, order = dict.fromkeys(fresh), dict.fromkeys(idle), list(known.items())
    consumers = grouped((source, step) for step, found in sources.items() for source in found)
    users = grouped((source, (socket, node)) for node, rows in held.items() for socket, source in rows)
    beneath = {node: tuple(source for _, source in rows) for node, rows in held.items()}

    def sides(step: D, node: L, /) -> Iterator[tuple[tuple[D, ...], tuple[L, ...]]]:
        """What feeds each socket of a settled pair, in the new graph and in the live tree."""
        live = grouped(held.get(node, ()))
        return ((found, live.get(socket, ())) for socket, found in grouped(feeds(step, node)).items())

    def in_place(step: D, node: L, /) -> bool:
        """Whether only the mode of a step changed, its sources being of the same kinds."""
        new, old = sources.get(step, ()), beneath.get(node, ())
        return kindred(step, node) and len(new) == len(old) and all(map(kindred, new, old))

    def paired(steps: Iterable[D], nodes: Iterable[L], test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        """First free live node each free step passes a test with."""
        nodes = tuple(nodes)
        return ((step, node) for step in steps if step in pending for node in [next((node for node in nodes if node in spare and test(step, node)), None)] if node is not None)

    def ends(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        return paired(filter(lambda step: step not in consumers, tuple(pending)), filter(lambda node: node not in users, tuple(spare)), test)

    def down(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        return (pair for step, node in order for new, old in sides(step, node) for pair in paired(new, old, test))

    def up(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        rows = ((step, node, above, users.get(node, ())) for step, node in order for above in consumers.get(step, ()) if above in pending)
        return (pair for step, _, above, live in rows for pair in paired((above,), (user for socket, user in live if user in spare and (socket, step) in feeds(above, user)), test))

    def past(test: Callable[[D, L], bool], /) -> Iterator[tuple[D, L]]:
        """Looks beyond the steps an edit inserted or removed on each socket."""
        for step, node in order:
            for new, old in sides(step, node):
                further = tuple(reachable(filter(pending.__contains__, new), lambda each: filter(pending.__contains__, sources.get(each, ()))))
                yield from ((found, live) for live in old if live in spare for found in [next((each for each in further if each in pending and test(each, live)), None)] if found is not None)
                deeper = tuple(reachable(filter(spare.__contains__, old), lambda each: filter(spare.__contains__, beneath.get(each, ()))))
                yield from paired(new, deeper, test)

    def settled(rows: Iterator[tuple[D, L]], /) -> bool:
        before = len(order)
        for step, node in rows:
            if step in pending and node in spare:
                del pending[step], spare[node]
                order.append((step, node))
        return len(order) > before

    stages = tuple(starmap(partial, ((ends, alike), (down, alike), (up, alike), (down, in_place), (up, in_place), (past, alike), (ends, kindred), (down, kindred), (up, kindred), (past, kindred))))
    while pending and spare and any(settled(stage()) for stage in stages):
        pass
    return dict(order[len(known) :])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["reconcile_tree"]
