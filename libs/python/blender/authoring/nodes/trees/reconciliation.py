"""Edits that bring a live tree to a declaration in one scope, keeping what a person added or changed."""

from collections.abc import Callable, Collection, Hashable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from enum import StrEnum
from functools import cache, cached_property, partial
from itertools import chain, starmap
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import copy_id, remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import owning_id
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.graphs import digest, Graph, GroupDefinition, Link, Node
from rasm.nodes.interfaces.items import DeclaredItems, is_zone, matched_items
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.contents import NodeContent, NodeSettings
from rasm.nodes.trees.declarations import applied_changes, DeclaredNode, DeclaredTree, native_defaults, recalled, remembered, restated, Wire, withdrawn
from rasm.nodes.trees.editing import group_tree, new_group, new_node, set_group_tree, tree_of
from rasm.nodes.trees.interfaces import edited_interface, InterfaceEdit
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.layout import arrange_tree
from rasm.nodes.trees.links import endpoints, links_of, preserve_links, reconcile_links, rerouted, SocketAddress, top_first
from rasm.nodes.trees.traversal import predecessors, successors
from rasm.records import transactions
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import ContentHash
from rasm.records.iterables import grouped, reachable
from rasm.records.transactions import remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

CONVERTIBLE: Final = frozenset({"BOOLEAN", "INT", "RGBA", "VALUE", "VECTOR"})
PAIRED: Final = "paired"
"""Stands in for a socket where a zone is matched from its output to its input."""
PLACEMENT: Final = frozenset({"location", "location_absolute"})

# --- [TYPES] ----------------------------------------------------------------------------


class NodeReason(StrEnum):
    """Failures of an edit that has already been committed."""

    RETIREMENT_FAILED = "{subject} remains after a committed node tree edit"


class Wires(msgspec.Struct, frozen=True, kw_only=True):
    """Links between the owned nodes of a tree by key and socket identifier: those the last edit declared, those that run through nodes a person placed between, and those a person took away."""

    keys: Mapping[bpy.types.Node, Identifier]
    recorded: tuple[Wire, ...] | None
    rows: tuple[Wire, ...]
    severed: frozenset[Wire]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, recorded: tuple[Wire, ...] | None, original: Mapping[Identifier, bpy.types.Node], adopted: Collection[Identifier], /) -> "Wires":
        """Reads the recorded links, and the live ones into every input nothing was recorded for. Nodes handed over keep no word of a link a person took away."""
        keys, traced = {node: key for key, node in original.items()}, rerouted(tree)
        said = tuple(row for row in recorded or () if row[0] in original and row[2] in original)
        incoming = grouped((link.to_node, link) for link in top_first(tree))
        entering = tuple((traced(link)[0], node, inlet) for node in keys for link in incoming.get(node, ()) for _, _, _, inlet in (endpoints(link),))
        joined = frozenset((keys[source], outlet.identifier, keys[node], inlet.identifier) for outlet, node, inlet in entering for source in (outlet.node,) if source is not None and source in keys)
        single = frozenset((keys[node], inlet.identifier) for _, node, inlet in entering if not inlet.is_multi_input)

        def upstream(link: bpy.types.NodeLink) -> Iterator[bpy.types.NodeLink]:
            """Links that leave the nearest owned nodes above a link, past nodes a person placed."""
            walked = reachable((link,), lambda each: () if each.from_node in keys else (above for above in incoming.get(each.from_node, ()) if above.is_valid))
            return (each for each in walked if each.from_node in keys)

        told = frozenset((target, inlet) for _, _, target, inlet in recorded or ())
        live = (
            (keys[source], outlet.identifier, keys[node], inlet.identifier)
            for node in keys
            for link in incoming.get(node, ())
            for _, _, _, inlet in (endpoints(link),)
            if link.is_valid and (keys[node], inlet.identifier) not in told
            for source, outlet, _, _ in map(endpoints, upstream(link))
        )
        gone = (row for row in said if row not in joined and row[2:] not in single)
        return cls(keys=keys, recorded=recorded, rows=(*said, *live), severed=frozenset(row for row in gone if row[0] not in adopted and row[2] not in adopted))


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

    @cached_property
    def groups(self) -> dict[tuple[type[bpy.types.NodeTree], OwnershipTag], bpy.types.NodeTree]:
        """Local group trees by kind and tag, the first one made where copies share a tag."""
        return {
            (type(tree), mark): tree
            for tree in sorted(bpy.data.node_groups, key=lambda tree: tree.session_uid, reverse=True)
            if tree.library is None and tree.override_library is None
            for mark in OwnershipTag.read(self.namespace, tree).to_list()
        }

    def watch(self, tree: bpy.types.NodeTree, /) -> None:
        """Keeps the links of a tree for a rollback, once."""
        if tree not in self.watched:
            self.watched.add(tree)
            preserve_links(tree, self.links)

    # --- [DEFINITIONS]

    def define(self, group: GroupDefinition, tree: bpy.types.NodeTree, adopt: Mapping[Identifier, bpy.types.Node] = MappingProxyType({}), /) -> Outcome[bool]:
        """Brings a tree to a definition, once for every group node that uses it."""
        match self.updated.get(tree):
            case None:
                self.updated[tree] = group
                return self.graph(group.graph, tree, group.interface, adopt=adopt)
            case current if current is group or current.digest_form == group.digest_form:
                return Ok(False)
            case _:
                return Error(Fault.of(Reason.INVALID, tree, group.key, member="shared group definition"))

    def graph(self, graph: Graph, tree: bpy.types.NodeTree, interface: Interface | None = None, /, *, adopt: Mapping[Identifier, bpy.types.Node] = MappingProxyType({})) -> Outcome[bool]:
        """Brings a tree to a declaration. One the last edit declared alike keeps what stands in it, apart from a node someone deleted and content the file no longer holds."""
        keys, stated = KeyedTree.of(tree, self.namespace), digest(Graph, graph.digest_form, interface)
        same = not adopt and keys.declared.digest == stated and graph.nodes.keys() <= keys.nodes.keys()
        lacking = applied_changes(self.fill(keys.nodes[key], content) for key, content in graph.contents.items()) if same else Ok(True)

        def edited(ports: Interface | None) -> Outcome[bool]:
            return TreeEdit(edit=self, graph=graph, tree=tree, interface=ports, digest=stated, adopt=adopt).run().map(lambda changed: changed or same)

        return lacking.bind(lambda found: (Ok(None) if interface is None else interface.resolved()).bind(edited) if found else Ok(False))

    def fill(self, node: bpy.types.Node, content: NodeContent, /) -> Outcome[bool]:
        """Gives a node what it is declared to hold."""
        match content:
            case GroupDefinition():
                return self.place(content, node)
            case NodeSettings():
                filled = content.reconcile(node, self.namespace, scope=self.resources, rollback=self.rollback)
                if isinstance(content, DeclaredItems) and filled.default_value(value=False):
                    self.retired.extend(native.prune for native, _ in content.collections(node, self.namespace).default_value(()))
                return filled
            case _:
                return Error(Fault.of(Reason.INVALID, node, type(content), member="node content"))

    def make(self, group: GroupDefinition, /, *, source: bpy.types.ID | None = None, name: str | None = None) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        """Finds the shared tree of a definition and brings it up to date, one of a version staying as it stands, or makes one."""
        canonical = self.groups.get((group.graph.kind, OwnershipTag(key=group.key, source=source))) if group.single else None
        return (
            (Ok(False) if group.versioned else self.define(group, canonical)).map(lambda changed: (canonical, changed))
            if canonical is not None
            else new_group(group.graph.kind, name or group.name).bind(lambda tree: self._new(group, tree, source)).map(lambda tree: (tree, True))
        )

    def _new(self, group: GroupDefinition, tree: bpy.types.NodeTree, source: bpy.types.ID | None = None, /) -> Outcome[bpy.types.NodeTree]:
        slot = None if group.single else tree.session_uid

        def fill(live: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            self.groups[type(live), OwnershipTag(key=group.key, source=source, slot=slot)] = live
            return self.define(group, live).map(lambda _: live)

        return group.ownership.adopt(self.namespace, tree, source=source, slot=slot, scope=self.resources).bind(fill)

    def place(self, group: GroupDefinition, node: bpy.types.Node, /) -> Outcome[bool]:
        """Gives a group node its definition: a person's own copy of it is brought up to date where it is, another tree they attached stays, and an older one from a library gives way to a local one, as this file cannot edit it."""

        def attach(native: tuple[bpy.types.NodeTree, bool]) -> Outcome[bool]:
            tree, changed = native
            if tree == attached:
                return Ok(changed)
            for host in owning_id(node, bpy.types.NodeTree).to_list():
                self.watch(host)
            self.rollback.callback(write, node, {"node_tree": attached})
            self.detached.update(option.of_optional(attached).to_list())
            return set_group_tree(node, tree).map(lambda _: True)

        attached = group_tree(node).to_optional()
        tag = None if attached is None else OwnershipTag.read(self.namespace, attached).to_optional()
        match attached, tag:
            case bpy.types.NodeTree(), None:
                return Ok(False)
            case bpy.types.NodeTree() as held, OwnershipTag(key=group.key, source=source, slot=slot) if isinstance(held, group.graph.kind):
                if held.library is not None or held.override_library is not None:
                    outdated = (recalled(held, self.namespace, DeclaredTree) or DeclaredTree()).digest != digest(Graph, group.graph.digest_form, group.interface)
                    return self.make(group, name=f".{group.name}").bind(attach) if outdated and not group.versioned else Ok(False)
                if source is not None or group.versioned:
                    return Ok(False)
                if group.single or (slot is not None and held.users == 1 + int(held.use_fake_user)):
                    return self.define(group, held)
                return copy_id(held).bind(lambda copy: self._new(group, copy)).bind(lambda copy: attach((copy, True)))
            case _:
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
            accumulated(bpy_call(self.namespace, retire) for retire in self.retired)
            .bind(lambda _: discard(self.detached))
            .map_error(
                lambda faults: (msgspec.structs.replace(faults[0], reason=NodeReason.RETIREMENT_FAILED), *(msgspec.structs.replace(fault, reason=NodeReason.RETIREMENT_FAILED) for fault in faults[1:]))
            )
        )


class TreeEdit(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """One tree brought to one graph, every step that is still there on the node it had.

    What the last edit declared stays in the tree. A value, member, frame or link a person changed
    since holds until the graph states another one for it. A node handed over by `adopt` starts
    without such a record, so the graph decides everything it states of that node.
    """

    edit: Reconciliation
    graph: Graph
    tree: bpy.types.NodeTree
    interface: Interface | None
    digest: ContentHash
    adopt: Mapping[Identifier, bpy.types.Node]
    placed: dict[Identifier, bpy.types.Node] = {}
    """Live node of every step."""
    made: set[bpy.types.Node] = msgspec.field(default_factory=set)
    """Nodes this edit added, which a rollback removes whole."""
    changed: dict[Identifier, frozenset[tuple[str, bool]]] = {}
    """Sockets a person gave another value, by identifier and side, of every step whose declaration changed."""

    # --- [BEFORE]

    @cached_property
    def said(self) -> DeclaredTree:
        """What the last edit declared of the tree."""
        return recalled(self.tree, self.edit.namespace, DeclaredTree) or DeclaredTree()

    @cached_property
    def original(self) -> Mapping[Identifier, bpy.types.Node]:
        """Owned nodes by the keys they had, those handed over under their new ones."""
        adopted = frozenset(self.adopt.values())
        return {**{key: node for key, node in KeyedTree.of(self.tree, self.edit.namespace).nodes.items() if node not in adopted}, **self.adopt}

    @cached_property
    def managed(self) -> frozenset[bpy.types.Node]:
        """Nodes that were owned or are handed over."""
        return frozenset(self.original.values())

    @cached_property
    def wires(self) -> Wires:
        """Links between the owned nodes before any write."""
        return Wires.of(self.tree, self.said.links, self.original, self.adopt.keys())

    @cached_property
    def before(self) -> Mapping[Identifier, DeclaredNode]:
        """What the last edit declared of the node each step stands on, nothing for a new or handed over one."""
        fresh = self.made.union(self.adopt.values())
        return {key: (None if node in fresh else recalled(node, self.edit.namespace, DeclaredNode)) or DeclaredNode() for key, node in self.placed.items()}

    def scope(self, node: bpy.types.Node, /) -> ExitStack | None:
        """Undo steps for writes on a node, none for one a rollback removes."""
        return None if node in self.made else self.edit.rollback

    # --- [EDITS]

    def run(self) -> Outcome[bool]:
        """Makes every change, answering whether there was one."""
        self.edit.watch(self.tree)
        for node in self.tree.nodes:
            if getattr(node, "is_active_output", False):
                self.edit.rollback.callback(write, node, {"is_active_output": True})
        return applied_changes(self._changes())

    def _changes(self) -> Iterator[Outcome[bool]]:
        edit, graph, tree, rollback = self.edit, self.graph, self.tree, self.edit.rollback
        steps, wires = self._steps(), self.wires
        yield from (self._tagged(node, OwnershipTag(key=key)) for key, node in self.adopt.items())
        renamed = ((key, self.original[old]) for key, old in steps.items() if key != old)
        yield from (self._tagged(node, msgspec.structs.replace(mark, key=key)) for key, node in renamed for mark in OwnershipTag.read(edit.namespace, node).to_list())
        yield write(tree, {**native_defaults(tree, withdrawn(tree, self.said.members, graph.members)), **restated(tree, self.said.members, graph.members)}, scope=rollback).map(bool)

        ports = Ok(None) if self.interface is None else edited_interface(KeyedTree.of(tree, edit.namespace), self.interface, rollback, self._watch_users)
        yield ports.map(lambda held: held is not None and held.changed)
        edited = ports.default_value(None)
        if edited is not None and edited.retiring:
            edit.excluded[tree] = frozenset(item.identifier for item in edited.retiring if isinstance(item, bpy.types.NodeTreeInterfaceSocket))
            edit.retired.append(edited.prune)

        self.placed.update({key: self.original[steps[key]] for key in graph.nodes if key in steps})
        yield from (self._add(key) for key in graph.nodes if key not in self.placed)
        yield from (_pair(self._sockets(edited), rollback, *pair) for pair in graph.zones.items())
        yield from starmap(self._members, graph.nodes.items())
        yield from (edit.fill(self.placed[key], content) for key, content in graph.contents.items())

        joined = self._links(self._sockets(edited), wires)
        yield joined.map(lambda held: held[2])
        sockets = self._sockets(edited)
        yield from (self._values(key, spec, sockets) for key, spec in graph.nodes.items())
        yield Ok(False) if edited is None else edited.restate()
        additions = tuple(node for key, node in self.placed.items() if node in self.made and PLACEMENT.isdisjoint(graph.nodes[key].members))
        yield arrange_tree(tree, edit.namespace, nodes=additions) if additions and not tree.is_runtime_data else Ok(False)
        yield joined.map(lambda held: self._retire(held[0]))
        copies = frozenset(tree.nodes) - self.managed.union(self.placed.values())
        edit.retired.extend(partial(node.__delitem__, edit.namespace) for node in copies if OwnershipTag.read(edit.namespace, node).is_some())
        told = DeclaredTree(digest=self.digest, members=dict(graph.members), items=() if edited is None else edited.items)
        yield joined.bind(lambda held: remembered(tree, edit.namespace, msgspec.structs.replace(told, links=held[1]), rollback))

    def _sockets(self, edited: InterfaceEdit | None, /) -> KeyedTree:
        given = None if edited is None else msgspec.structs.replace(self.said, items=edited.items)
        return KeyedTree(tree=self.tree, namespace=self.edit.namespace, given=given, placed=self.placed, contents=self.graph.contents, excluded=self.edit.excluded)

    @cached_property
    def _watch_users(self) -> Callable[[], None]:
        @cache
        def watch() -> None:
            for owner in bpy.data.user_map(subset=(self.tree,)).get(self.tree, ()) if self.tree.users else ():
                for parent in tree_of(owner).to_option().to_list():
                    self.edit.watch(parent)

        return watch

    # --- [NODES]

    def _add(self, key: Identifier, /) -> Outcome[bool]:
        def include(node: bpy.types.Node) -> Outcome[bool]:
            self.placed[key] = node
            self.made.add(node)
            return OwnershipTag(key=key).write(self.edit.namespace, node).map(lambda _: True)

        return remove_on_exit(self.edit.rollback, self.tree.nodes.remove, new_node(self.tree, self.graph.nodes[key].kind)).bind(include)

    def _tagged(self, node: bpy.types.Node, mark: OwnershipTag, /) -> Outcome[bool]:
        """Puts a live node under another tag, which a rollback takes back."""
        namespace, prior = self.edit.namespace, OwnershipTag.read(self.edit.namespace, node).to_optional()
        if prior == mark:
            return Ok(False)
        self.edit.rollback.callback(lambda: node.pop(namespace, None) if prior is None else prior.write(namespace, node))
        return mark.write(namespace, node).map(lambda _: True)

    def _members(self, key: Identifier, spec: Node, /) -> Outcome[bool]:
        """Writes the members and frame of a step whose declaration changed, noting first which of its sockets a person gave another value."""
        node, said = self.placed[key], self.before[key]
        if said.digest == self.graph.steps[key]:
            return Ok(False)
        sides = ((node.inputs, said.inputs, False), (node.outputs, said.outputs, True))
        self.changed[key] = frozenset(
            (socket.identifier, output)
            for sockets, values, output in sides
            if values
            for socket in sockets
            if socket.identifier in values and differing(socket, {"default_value": values[socket.identifier]})
        )
        dropped = tuple(path for path in withdrawn(node, said.members, spec.members) if path not in PLACEMENT)
        written = write(node, restated(node, said.members, spec.members), scope=self.scope(node)).map(bool)
        framed = node.parent in self.managed or said.parent != spec.parent
        frame = Ok(None) if spec.parent is None else option.of_optional(self.placed.get(spec.parent)).to_result_with(partial(Fault.of, Reason.ABSENT, self.tree.nodes, member=spec.parent))
        moved = frame.bind(lambda parent: write(node, {"parent": parent}, scope=self.scope(node)).map(bool)) if framed else Ok(False)
        return applied_changes((written, self._opened(node, spec, members=dropped), moved))

    def _values(self, key: Identifier, spec: Node, sockets: KeyedTree, /) -> Outcome[bool]:
        """Writes the socket values of a step whose declaration changed, and records what it was told so a later edit knows what it no longer says."""
        node, said, scope = self.placed[key], self.before[key], self.scope(self.placed[key])
        if said.digest == self.graph.steps[key]:
            return Ok(False)

        def side(values: Mapping[str | int, Value], held: Mapping[str, Value], /, *, output: bool) -> Outcome[tuple[dict[str, Value], bool]]:
            found = ((self._found(sockets, key, address, output=output), value) for address, value in values.items())
            rows = accumulated(socket.map(lambda live, value=value: tuple((each, value) for each in live)) for socket, value in found).map(lambda held: tuple(chain.from_iterable(held)))

            def settled(given: tuple[tuple[bpy.types.NodeSocket, Value], ...]) -> Outcome[tuple[dict[str, Value], bool]]:
                now = {socket.identifier: value for socket, value in given}
                kept = frozenset(name for name in held if (name, output) in self.changed[key])
                writes = (write(socket, {"default_value": value}, scope=scope).map(bool) for socket, value in given if socket.identifier not in kept or held[socket.identifier] != value)
                dropped = tuple((name, output) for name in held if name not in now and name not in kept)
                return applied_changes((*writes, self._opened(node, spec, sockets=dropped))).map(lambda changed: (now, changed))

            return rows.bind(settled)

        def told(inputs: tuple[dict[str, Value], bool], outputs: tuple[dict[str, Value], bool]) -> Outcome[bool]:
            record = DeclaredNode(digest=self.graph.steps[key], derived=spec.derived, parent=spec.parent, members=dict(spec.members), inputs=inputs[0], outputs=outputs[0])
            return remembered(node, self.edit.namespace, record, scope).map(lambda _: inputs[1] or outputs[1])

        return combined(side(spec.inputs, said.inputs, output=False), side(spec.outputs, said.outputs, output=True)).bind(told)

    def _found(self, sockets: KeyedTree, key: Identifier, address: str | int, /, *, output: bool) -> Outcome[tuple[bpy.types.NodeSocket, ...]]:
        """Finds a socket of a step, none where a person gave its group node a tree of their own that lacks it."""

        def lacking(faults: Faults, /) -> Outcome[tuple[bpy.types.NodeSocket, ...]]:
            content = self.graph.contents.get(key)
            return Error(faults) if not isinstance(content, GroupDefinition) or content.holds(self.placed[key], self.edit.namespace).default_value(value=True) else Ok(())

        return sockets.socket(key, address, output=output).map(lambda socket: (socket,)).or_else_with(lacking)

    def _opened(self, node: bpy.types.Node, spec: Node, /, *, members: tuple[str, ...] = (), sockets: tuple[tuple[str, bool], ...] = ()) -> Outcome[bool]:
        """Gives a node its own value back for what an earlier declaration stated and this one leaves to it, as a new node of its class holds it."""
        if not (members or sockets):
            return Ok(False)

        def restored(fresh: bpy.types.Node) -> Outcome[bool]:
            values = {path: descriptor.read(owner) for path in members for owner, descriptor in Descriptor.located(fresh, path).to_option().to_list()}
            defaults = (
                SocketAddress(node=node, identifier=name, output=output).write(descriptor.read(owner), self.scope(node))
                for name, output in sockets
                if any(socket.identifier == name for socket in (node.outputs if output else node.inputs))
                for socket in SocketAddress(node=fresh, identifier=name, output=output).socket().to_option().to_list()
                for owner, descriptor in Descriptor.located(socket, "default_value").to_option().to_list()
            )
            return applied_changes(chain((write(node, values, scope=self.scope(node)).map(bool),), defaults))

        with ExitStack() as scratch:

            def reference(group: bpy.types.NodeTree) -> Outcome[bpy.types.Node]:
                attached = group_tree(node).to_list()
                return new_node(group, spec.kind).bind(
                    lambda fresh: accumulated((write(fresh, spec.members), *(set_group_tree(fresh, tree).map(lambda _: True) for tree in attached))).map(lambda _: fresh)
                )

            return remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(type(self.tree), ".defaults")).bind(reference).bind(restored)

    # --- [STEPS]

    def _steps(self) -> dict[Identifier, Identifier]:
        """Live key of every declared node that has one: its own, else that of the node standing where it stands. A zone is followed from its output to its input like a link."""
        graph, original, namespace = self.graph, self.original, self.edit.namespace
        feeding = grouped((link.target.node, link) for link in graph.links)
        entries = grouped((output, entry) for entry, output in graph.zones.items())
        zones = ((self.wires.keys.get(node.paired_output), (PAIRED, key)) for key, node in original.items() if is_zone(node) and node.paired_output is not None)
        fed = grouped(chain(((target, (inlet, source)) for source, _, target, inlet in self.wires.rows), ((key, entry) for key, entry in zones if key is not None)))

        @cache
        def kindred(key: Identifier, live: Identifier, /) -> bool:
            return isinstance(original[live], graph.nodes[key].kind)

        @cache
        def alike(key: Identifier, live: Identifier, /) -> bool:
            node, spec = original[live], graph.nodes[key]
            modes = {path: value for path, value in spec.members.items() if isinstance(value, str)}
            return kindred(key, live) and not differing(node, modes) and (not isinstance(spec.content, GroupDefinition) or spec.content.holds(node, namespace).default_value(value=False))

        @cache
        def feeds(key: Identifier, live: Identifier, /) -> tuple[tuple[str, Identifier], ...]:
            sockets = KeyedTree(tree=self.tree, namespace=namespace, given=self.said, placed={key: original[live]}, contents=graph.contents)
            links = ((socket.identifier, link.source.node) for link in feeding.get(key, ()) for socket in sockets.socket(key, link.target.socket, output=False).to_option().to_list())
            return (*links, *((PAIRED, entry) for entry in entries.get(key, ())))

        known = {key: key for key in graph.nodes if key in original and kindred(key, key)}
        fresh = tuple(key for key, node in graph.nodes.items() if node.derived and key not in known)
        idle = tuple(key for key, node in original.items() if key not in known and (recalled(node, namespace, DeclaredNode) or DeclaredNode()).derived)
        sources = {key: (*(link.source.node for link in feeding.get(key, ())), *entries.get(key, ())) for key in graph.nodes}
        return known | (same_steps(fresh, sources, feeds, idle, {key: fed.get(key, ()) for key in original}, known, alike=alike, kindred=kindred) if fresh and idle else {})

    # --- [LINKS]

    def _links(self, sockets: KeyedTree, wires: Wires, /) -> Outcome[tuple[frozenset[bpy.types.Node], tuple[Wire, ...], bool]]:
        """Joins the declared sockets, moves a person's links off retired nodes, and answers which nodes their links still reach.

        A link belongs to this namespace when it recorded it last time or when it touches a node being
        adopted, and one through reroutes goes by the sockets at its two ends. A person's link into a
        declared input stays in place of the declared one, and a link they took away stays away.

        Returns:
            Nodes a person's links reach, the links as declared, and whether any link changed.
        """
        tree, adopted = self.tree, frozenset(self.adopt.values())
        selected = {node: key for key, node in self.placed.items()}
        traced = rerouted(tree)
        ends = ((link, *traced(link), *endpoints(link)[2:]) for link in top_first(tree))
        ours = {link: (outlet, inlet, passed) for link, outlet, passed, target, inlet in ends if target in wires.keys and outlet.node in wires.keys}

        def wire(source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, keys: Mapping[bpy.types.Node, Identifier], /) -> Wire | None:
            match source.node, target.node:
                case bpy.types.Node() as origin, bpy.types.Node() as reader if origin in keys and reader in keys:
                    return keys[origin], source.identifier, keys[reader], target.identifier
                case _:
                    return None

        recorded = ours if wires.recorded is None else matched_items(((wire(outlet, inlet, wires.keys), link) for link, (outlet, inlet, _) in ours.items()), wires.recorded)
        claim = frozenset((*(link for link in recorded if link is not None), *(link for link, (outlet, _, _) in ours.items() if link.to_node in adopted or outlet.node in adopted)))
        carried = frozenset(reroute for link, (_, _, passed) in ours.items() if link in claim for reroute in passed)

        def resolve(link: Link) -> Outcome[tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...]]:
            ends = combined(self._found(sockets, link.source.node, link.source.socket, output=True), self._found(sockets, link.target.node, link.target.socket, output=False))
            return ends.map(lambda sources, targets: tuple((source, target, link.muted) for source, target in zip(sources, targets)))

        def apply(held: tuple[tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...], ...]) -> Outcome[tuple[frozenset[bpy.types.Node], tuple[Wire, ...], bool]]:
            rows = tuple(chain.from_iterable(held))
            stated = tuple((SocketAddress.of(source), SocketAddress.of(target)) for source, target, _ in rows)
            taken = {link.to_socket for link in tree.links if link not in claim and link.to_node not in carried}
            singles = {target: index for index, (_, target, _) in enumerate(rows) if not target.is_multi_input}
            free = (row for index, row in enumerate(rows) for _, target, _ in (row,) if target.is_multi_input or (target not in taken and singles[target] == index))
            wanted = tuple(row for row in free if not wires.severed or wire(row[0], row[1], wires.keys) not in wires.severed)
            record = tuple(ends for source, target, _ in rows if source.enabled and target.enabled for ends in (wire(source, target, selected),) if ends is not None)
            edit = reconcile_links(tree, wanted, tuple(link for link in ours if link in claim), lambda link: link.to_node in selected)
            return edit.bind(partial(settle, stated, record))

        def settle(
            stated: tuple[tuple[SocketAddress, SocketAddress], ...], record: tuple[Wire, ...], edit: tuple[tuple[bpy.types.NodeLink, ...], bool], /
        ) -> Outcome[tuple[frozenset[bpy.types.Node], tuple[Wire, ...], bool]]:
            connected, changed = edit
            if carried:
                self.edit.retired.append(partial(_drop_loose, tree, carried))
            mine = claim.union(connected)
            follow = Successors(original=self.original, selected=frozenset(selected), wires=wires, stated=grouped((target, source) for source, target in stated))
            moved = follow.moved(tree, tuple(link for link in tree.links if link not in mine and link.to_node not in carried))
            return moved.map(lambda relinked: (touched(mine), record, changed or relinked))

        def touched(mine: frozenset[bpy.types.NodeLink], /) -> frozenset[bpy.types.Node]:
            trace = rerouted(tree)
            ends = ((link.to_node, *trace(link)) for link in tree.links if link not in mine and link.to_node not in carried)
            return frozenset(node for target, origin, passed in ends for node in (target, *passed, origin.node) if node is not None)

        return accumulated(map(resolve, self.graph.links)).bind(apply)

    def _retire(self, artist: frozenset[bpy.types.Node], /) -> bool:
        """Has the nodes no step stands on removed once the edit commits, those a person's links or frames still use staying as theirs."""
        tree, edit = self.tree, self.edit
        retiring = self.managed.difference(self.placed.values())
        if not retiring:
            return False
        incoming, held = predecessors(tree), self.managed.union(self.placed.values())
        frames = {parent for node in tree.nodes if node not in held and (parent := node.parent) is not None and parent in retiring}
        preserved = frozenset(reachable((retiring & artist) | frames, lambda node: tuple(source for source in (*incoming[node], node.parent) if source is not None and source in retiring)))
        gone = retiring - preserved
        edit.detached.update(child for node in gone for child in group_tree(node).to_list())
        edit.retired.extend(partial(node.__delitem__, edit.namespace) for node in tree.nodes if node in preserved)
        edit.retired.extend(partial(tree.nodes.remove, node) for node in tree.nodes if node in gone)
        return True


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
    """Brings the tree of a data-block to a declaration in place, keeping what a person added, and what they changed until the declaration changes the same thing.

    Args:
        desired: Graph, group definition, or the expressions of the tree's output nodes.
        holder: Node group, or material, world or light with a tree of its own.
        namespace: Name the tree's owned nodes, sockets and links are stored under.
        adopt: Live nodes this call takes over by key, with every link that joins one to an owned node. An interface item is taken over by a key that is its own identifier, as `NodeGroup.read` gives it.
        scope: Removes the data-blocks the edit made when it unwinds. What it changed in a tree that was there stays.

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


def _pair(keyed: KeyedTree, rollback: ExitStack, entry: Identifier, output: Identifier, /) -> Outcome[bool]:
    def connect(source: bpy.types.Node, target: bpy.types.Node) -> Outcome[bool]:
        if not is_zone(source) or not isinstance(target, bpy.types.NodeInternal):
            return Error(Fault.of(Reason.INVALID, source.name, target.name, member="zone endpoints"))
        prior = source.paired_output
        if prior == target:
            return Ok(False)
        if isinstance(prior, bpy.types.NodeInternal):
            rollback.callback(source.pair_with_output, prior)
        refused = partial(Fault.of, BlenderReason.REFUSED, source.name)
        return catch(source.pair_with_output, exception=RuntimeError)(target).map_error(refused).filter_with(bool, lambda _: Fault.of(Reason.INVALID, source.name, target.name, member="paired output"))

    return combined(keyed.node(entry), keyed.node(output)).bind(connect)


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

__all__ = ["NodeReason", "reconcile_tree"]
