"""Edits that bring a live tree to a declaration in one scope, keeping what a person added or changed."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from dataclasses import dataclass, field
from enum import StrEnum
from functools import cache, cached_property, partial
from itertools import chain, product, starmap
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.blocks import remove_ids
from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import owning_id
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.graphs import digest, Graph, GroupDefinition, Link, Node
from rasm.nodes.interfaces.items import DeclaredItems, is_zone
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.contents import NodeContent, NodeSettings
from rasm.nodes.trees.declarations import applied_changes, DeclaredNode, DeclaredTree, matched_items, member_changes, native_defaults, read_declaration, Wire, write_declaration
from rasm.nodes.trees.editing import copy_tree, group_tree, new_group, new_node, set_group_tree, tree_of
from rasm.nodes.trees.interfaces import edited_interface, InterfaceEdit
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.layout import arrange_tree
from rasm.nodes.trees.links import endpoints, LinkRow, links_of, predecessors, preserve_links, reconcile_links, rerouted, SocketAddress, successors, top_first
from rasm.records import transactions
from rasm.records.faults import accumulated, combined, Fault, Faults, Outcome, present, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import ContentHash
from rasm.records.iterables import grouped, reachable
from rasm.records.transactions import remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

CONVERTIBLE: Final = frozenset({"BOOLEAN", "INT", "RGBA", "VALUE", "VECTOR"})
PLACEMENT: Final = frozenset({"location", "location_absolute"})

# --- [TYPES] ----------------------------------------------------------------------------


class NodeReason(StrEnum):
    """Failures of an edit that has already been committed."""

    RETIREMENT_FAILED = "{subject} remains after a committed node tree edit"


class Wires(msgspec.Struct, frozen=True, kw_only=True):
    """Links between the owned nodes of a tree by key and socket identifier: those the last edit declared, those that run through nodes a person placed between, and those a person took away."""

    by_node: Mapping[bpy.types.Node, Identifier]
    rows: tuple[Wire, ...]
    severed: frozenset[Wire]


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
        tagged = OwnershipTag.local(bpy.data, self.namespace, bpy.types.NodeTree)
        return {(type(tree), mark): tree for tree, mark in sorted(tagged, key=lambda row: row[0].session_uid, reverse=True) if tree.library is None and tree.override_library is None}

    def watch(self, tree: bpy.types.NodeTree, /) -> None:
        """Keeps the links of a tree for a rollback, once."""
        if tree not in self.watched:
            self.watched.add(tree)
            preserve_links(tree, self.links)

    # --- [DEFINITIONS]

    def define(self, desired: Graph | GroupDefinition, tree: bpy.types.NodeTree, adopt: Mapping[Identifier, bpy.types.Node] = MappingProxyType({}), /) -> Outcome[bool]:
        """Brings a tree to a declaration once per group. An unchanged declaration keeps manual edits, restoring only missing nodes and content."""
        match desired:
            case GroupDefinition(graph=graph, interface=interface):
                current = self.updated.get(tree)
                if current is not None:
                    return Ok(False) if current is desired or current.digest_form == desired.digest_form else Error(Fault.of(Reason.INVALID, tree, desired.key, member="shared group definition"))
                self.updated[tree] = desired
            case Graph() as graph:
                interface = None
        keys, stated = KeyedTree.of(tree, self.namespace), digest(Graph, graph.digest_form, interface)
        same = not adopt and keys.declared.digest == stated and graph.nodes.keys() <= keys.nodes.keys()
        lacking = applied_changes(self.fill(keys.nodes[key], content) for key, content in graph.contents.items()) if same else Ok(True)

        def edited(ports: Interface | None) -> Outcome[bool]:
            changes = TreeEdit(edit=self, graph=graph, keys=keys, interface=ports, digest=stated, adopt=adopt).changes()
            return applied_changes(changes).map(lambda changed: changed or same)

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
                    outdated = (read_declaration(held, self.namespace, DeclaredTree) or DeclaredTree()).digest != digest(Graph, group.graph.digest_form, group.interface)
                    return self.make(group, name=f".{group.name}").bind(attach) if outdated and not group.versioned else Ok(False)
                if source is not None or group.versioned:
                    return Ok(False)
                if group.single or (slot is not None and held.users == 1 + int(held.use_fake_user)):
                    return self.define(group, held)
                return copy_tree(held).bind(lambda copy: self._new(group, copy)).bind(lambda copy: attach((copy, True)))
            case _:
                return self.make(group, name=f".{group.name}").bind(attach)

    def finish(self) -> Outcome[None]:
        """Removes what the committed edit left behind."""

        def retired(fault: Fault) -> Fault:
            return msgspec.structs.replace(fault, reason=NodeReason.RETIREMENT_FAILED)

        def discard(candidates: set[bpy.types.NodeTree]) -> Outcome[None]:
            unused = {
                tree for tree in candidates if tree.users == 0 for mark in OwnershipTag.read(self.namespace, tree).to_list() if mark.slot is not None and self.groups.get((type(tree), mark)) == tree
            }
            children = {child for tree in unused for node in tree.nodes for child in group_tree(node).to_list()} - unused
            return remove_ids(tuple(unused)).bind(lambda _: discard(children)) if unused else Ok(None)

        return accumulated(bpy_call(self.namespace, retire) for retire in self.retired).bind(lambda _: discard(self.detached)).map_error(lambda faults: (retired(faults[0]), *map(retired, faults[1:])))


@dataclass(kw_only=True, eq=False)
class TreeEdit:
    """One tree brought to one graph, every step that is still there on the node it had.

    What the last edit declared stays in the tree. A value, member, frame or link a person changed
    since holds until the graph states another one for it. A node handed over by `adopt` starts
    without such a record, so the graph decides everything it states of that node.
    """

    edit: Reconciliation
    graph: Graph
    keys: KeyedTree
    """The tree as the last edit left it."""
    interface: Interface | None
    digest: ContentHash
    adopt: Mapping[Identifier, bpy.types.Node]
    placed: dict[Identifier, bpy.types.Node] = field(default_factory=dict, init=False)
    """Live node of every step."""
    changed: dict[Identifier, frozenset[tuple[str, bool]]] = field(default_factory=dict, init=False)
    """Sockets a person gave another value, by identifier and side, of every step whose declaration changed."""

    # --- [BEFORE]

    @cached_property
    def original(self) -> Mapping[Identifier, bpy.types.Node]:
        """Owned nodes by the keys they had, those handed over under their new ones."""
        adopted = frozenset(self.adopt.values())
        return {**{key: node for key, node in self.keys.nodes.items() if node not in adopted}, **self.adopt}

    @cached_property
    def wires(self) -> Wires:
        """Links before any write, including live links to unrecorded inputs. Adopted nodes have no history of cut links."""
        original, recorded, tree = self.original, self.keys.declared.links or (), self.keys.tree
        keys, traced = {node: key for key, node in original.items()}, rerouted(tree)
        said = tuple(row for row in recorded if row[0] in original and row[2] in original)
        incoming = grouped((link.to_node, link) for link in top_first(tree.links))
        entering = tuple((link, traced(link)[0], node, endpoints(link)[3]) for node in keys for link in incoming.get(node, ()))
        joined = frozenset((keys[source], outlet.identifier, keys[node], inlet.identifier) for _, outlet, node, inlet in entering if (source := outlet.node) is not None and source in keys)
        single = frozenset((keys[node], inlet.identifier) for _, _, node, inlet in entering if not inlet.is_multi_input)

        def upstream(link: bpy.types.NodeLink) -> Iterator[bpy.types.NodeLink]:
            """Links that leave the nearest owned nodes above a link, past nodes a person placed."""
            walked = reachable((link,), lambda each: () if each.from_node in keys else (above for above in incoming.get(each.from_node, ()) if above.is_valid))
            return (each for each in walked if each.from_node in keys)

        told = frozenset((target, inlet) for _, _, target, inlet in recorded)
        live = (
            (keys[source], outlet.identifier, keys[node], inlet.identifier)
            for link, _, node, inlet in entering
            if link.is_valid and (keys[node], inlet.identifier) not in told
            for source, outlet, _, _ in map(endpoints, upstream(link))
        )
        gone = (row for row in said if row not in joined and row[2:] not in single)
        return Wires(by_node=keys, rows=(*said, *live), severed=frozenset(row for row in gone if row[0] not in self.adopt and row[2] not in self.adopt))

    def scope(self, node: bpy.types.Node, /) -> ExitStack | None:
        """Undo steps for writes on a node, none for one a rollback removes."""
        return self.edit.rollback if node in self.wires.by_node else None

    # --- [EDITS]

    def changes(self) -> Iterator[Outcome[bool]]:
        """Apply changes in dependency order, stopping the edit at its first fault."""
        edit, graph, tree, rollback = self.edit, self.graph, self.keys.tree, self.edit.rollback
        edit.watch(tree)
        for node in tree.nodes:
            if getattr(node, "is_active_output", False):
                rollback.callback(write, node, {"is_active_output": True})
        steps, wires, said = self._steps(), self.wires, self.keys.declared.members
        yield from (self._tagged(node, OwnershipTag(key=key)) for key, node in self.adopt.items())
        renamed = ((key, self.original[old]) for key, old in steps.items() if key != old)
        yield from (self._tagged(node, msgspec.structs.replace(mark, key=key)) for key, node in renamed for mark in OwnershipTag.read(edit.namespace, node).to_list())
        stated, dropped = member_changes(tree, said, graph.members)
        yield write(tree, {**native_defaults(tree, dropped), **stated}, scope=rollback).map(bool)

        ports: Outcome[InterfaceEdit | None] = Ok(None) if self.interface is None else edited_interface(self.keys, self.interface, rollback, cache(self._watch_users))
        yield ports.map(lambda held: held is not None and held.changed)
        edited = ports.default_value(None)
        if edited is not None and edited.retiring:
            edit.excluded[tree] = frozenset(item.identifier for item in edited.retiring if isinstance(item, bpy.types.NodeTreeInterfaceSocket))
            edit.retired.append(edited.prune)

        self.placed.update({key: self.original[steps[key]] for key in graph.nodes if key in steps})
        yield from (self._add(key) for key in graph.nodes if key not in self.placed)
        given = None if edited is None else msgspec.structs.replace(self.keys.declared, items=edited.items)
        snapshot = partial(KeyedTree, tree=tree, namespace=edit.namespace, given=given, placed=self.placed, contents=graph.contents, excluded=edit.excluded)
        sockets = snapshot()
        yield from (_pair(sockets, rollback, *pair) for pair in graph.zones.items())
        before = {key: read_declaration(self.placed[key], edit.namespace, DeclaredNode) for key, old in steps.items() if old not in self.adopt}
        revisions = tuple((key, spec, prior) for key, spec in graph.nodes.items() if (prior := before.get(key) or DeclaredNode()).digest != graph.steps[key])
        yield from starmap(self._members, revisions)
        yield from (edit.fill(self.placed[key], content) for key, content in graph.contents.items())

        joined = self._links(sockets, wires)
        yield joined.map(lambda held: held[2])
        sockets = snapshot()
        yield from (self._values(key, spec, prior, sockets) for key, spec, prior in revisions)
        if edited is not None:
            yield from (apply() for apply in edited.waiting)
        additions = tuple(node for key, node in self.placed.items() if key not in steps and PLACEMENT.isdisjoint(graph.nodes[key].members))
        yield arrange_tree(tree, edit.namespace, nodes=additions) if additions and not tree.is_runtime_data else Ok(False)
        yield joined.map(lambda held: self._retire(held[0]))
        copies = frozenset(tree.nodes).difference(wires.by_node, self.placed.values())
        edit.retired.extend(partial(node.__delitem__, edit.namespace) for node in copies if OwnershipTag.read(edit.namespace, node).is_some())
        told = DeclaredTree(digest=self.digest, members=dict(graph.members), items=() if edited is None else edited.items)
        yield joined.bind(lambda held: write_declaration(tree, edit.namespace, msgspec.structs.replace(told, links=held[1]), rollback))

    def _watch_users(self) -> None:
        tree = self.keys.tree
        for owner in bpy.data.user_map(subset=(tree,)).get(tree, ()) if tree.users else ():
            for parent in tree_of(owner).to_option().to_list():
                self.edit.watch(parent)

    # --- [NODES]

    def _add(self, key: Identifier, /) -> Outcome[bool]:
        def include(node: bpy.types.Node) -> Outcome[bool]:
            self.placed[key] = node
            return OwnershipTag(key=key).write(self.edit.namespace, node).map(lambda _: True)

        return remove_on_exit(self.edit.rollback, self.keys.tree.nodes.remove, new_node(self.keys.tree, self.graph.nodes[key].kind)).bind(include)

    def _tagged(self, node: bpy.types.Node, mark: OwnershipTag, /) -> Outcome[bool]:
        """Puts a live node under another tag, which a rollback takes back."""
        namespace, prior = self.edit.namespace, OwnershipTag.read(self.edit.namespace, node).to_optional()
        if prior == mark:
            return Ok(False)
        self.edit.rollback.callback(lambda: node.pop(namespace, None) if prior is None else prior.write(namespace, node))
        return mark.write(namespace, node).map(lambda _: True)

    def _members(self, key: Identifier, spec: Node, said: DeclaredNode, /) -> Outcome[bool]:
        """Writes the members and frame of a step whose declaration changed, noting first which of its sockets a person gave another value."""
        node = self.placed[key]
        sides = ((node.inputs, said.inputs, False), (node.outputs, said.outputs, True))
        self.changed[key] = frozenset(
            (socket.identifier, output)
            for sockets, values, output in sides
            if values
            for socket in sockets
            if socket.identifier in values and differing(socket, {"default_value": values[socket.identifier]})
        )
        stated, removed = member_changes(node, said.members, spec.members)
        dropped = tuple(path for path in removed if path not in PLACEMENT)
        written = write(node, stated, scope=self.scope(node)).map(bool)
        framed = node.parent in self.wires.by_node or said.parent != spec.parent
        frame = Ok(None) if spec.parent is None else present(self.keys.tree.nodes, spec.parent, self.placed.get(spec.parent))
        moved = frame.bind(lambda parent: write(node, {"parent": parent}, scope=self.scope(node)).map(bool)) if framed else Ok(False)
        return applied_changes((written, self._opened(node, spec, members=dropped), moved))

    def _values(self, key: Identifier, spec: Node, said: DeclaredNode, sockets: KeyedTree, /) -> Outcome[bool]:
        """Writes the socket values of a step whose declaration changed, and records what it was told so a later edit knows what it no longer says."""
        node, scope = self.placed[key], self.scope(self.placed[key])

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
            return write_declaration(node, self.edit.namespace, record, scope).map(lambda _: inputs[1] or outputs[1])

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

            return remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(type(self.keys.tree), ".defaults")).bind(reference).bind(restored)

    # --- [STEPS]

    def _steps(self) -> dict[Identifier, Identifier]:
        """Keep each step on its live node, matching outputs first and treating each zone pair as a link.

        Returns:
            Live keys by declared key, matching steps on the same socket or sources, including past
            inserted or removed steps. Prefer matches by mode, then those whose sources line up,
            then those of the same kind alone.
        """
        graph, original, namespace = self.graph, self.original, self.edit.namespace

        @cache
        def kindred(key: Identifier, live: Identifier, /) -> bool:
            return isinstance(original[live], graph.nodes[key].kind)

        known = {key: key for key in graph.nodes if key in original and kindred(key, key)}
        pending = dict.fromkeys(key for key, node in graph.nodes.items() if node.derived and key not in known)
        spare = dict.fromkeys(key for key, node in original.items() if key not in known and (read_declaration(node, namespace, DeclaredNode) or DeclaredNode()).derived)
        if not pending or not spare:
            return known

        order = list(known.items())
        feeding = grouped((link.target.node, link) for link in graph.links)
        entries = grouped((output, entry) for entry, output in graph.zones.items())
        sources = {key: (*(link.source.node for link in feeding.get(key, ())), *entries.get(key, ())) for key in graph.nodes}
        consumers = grouped((source, step) for step, found in sources.items() for source in found)
        zones = ((self.wires.by_node.get(node.paired_output), (None, key)) for key, node in original.items() if is_zone(node) and node.paired_output is not None)
        held: dict[Identifier, tuple[tuple[str | None, Identifier], ...]] = grouped(
            chain(((target, (inlet, source)) for source, _, target, inlet in self.wires.rows), ((key, entry) for key, entry in zones if key is not None))
        )
        users = grouped((source, (socket, node)) for node in original for socket, source in held.get(node, ()))
        beneath = {node: tuple(source for _, source in rows) for node, rows in held.items()}

        @cache
        def alike(key: Identifier, live: Identifier, /) -> bool:
            node, spec = original[live], graph.nodes[key]
            modes = {path: value for path, value in spec.members.items() if isinstance(value, str)}
            return kindred(key, live) and not differing(node, modes) and (not isinstance(spec.content, GroupDefinition) or spec.content.holds(node, namespace).default_value(value=False))

        @cache
        def feeds(key: Identifier, live: Identifier, /) -> tuple[tuple[str | None, Identifier], ...]:
            sockets = KeyedTree(tree=self.keys.tree, namespace=namespace, given=self.keys.declared, placed={key: original[live]}, contents=graph.contents)
            links = ((socket.identifier, link.source.node) for link in feeding.get(key, ()) for socket in sockets.socket(key, link.target.socket, output=False).to_option().to_list())
            return (*links, *((None, entry) for entry in entries.get(key, ())))

        def in_place(step: Identifier, node: Identifier, /) -> bool:
            new, old = sources.get(step, ()), beneath.get(node, ())
            return kindred(step, node) and len(new) == len(old) and all(map(kindred, new, old))

        def ends() -> Iterator[tuple[Identifier, Identifier]]:
            return product((step for step in pending if step not in consumers), (node for node in spare if node not in users))

        def up() -> Iterator[tuple[Identifier, Identifier]]:
            pairs = ((step, above, user, socket) for step, node in order for above in consumers.get(step, ()) for socket, user in users.get(node, ()))
            return ((above, user) for step, above, user, socket in pairs if above in pending and user in spare and (socket, step) in feeds(above, user))

        def down(*, past: bool = False) -> Iterator[tuple[Identifier, Identifier]]:
            """Compare sources on each socket, looking beyond inserted and removed steps on the last pass."""
            for step, node in order:
                live = grouped(held.get(node, ()))
                for socket, new in grouped(feeds(step, node)).items():
                    old = live.get(socket, ())
                    if past:
                        further = reachable(filter(pending.__contains__, new), lambda key: filter(pending.__contains__, sources.get(key, ())))
                        yield from ((found, prior) for prior in old for found in further)
                        old = tuple(reachable(filter(spare.__contains__, old), lambda key: filter(spare.__contains__, beneath.get(key, ()))))
                    yield from product(new, old)

        def settle(search: Callable[[], Iterator[tuple[Identifier, Identifier]]], match: Callable[[Identifier, Identifier], bool], /) -> bool:
            before = len(order)
            for step, node in search():
                if step in pending and node in spare and match(step, node):
                    del pending[step], spare[node]
                    order.append((step, node))
            return len(order) > before

        directions, past = (ends, down, up), partial(down, past=True)
        stages = ((alike, directions), (in_place, (down, up)), (alike, (past,)), (kindred, (*directions, past)))
        while pending and spare and any(settle(search, match) for match, searches in stages for search in searches):
            pass
        return dict(order)

    # --- [LINKS]

    def _links(self, sockets: KeyedTree, wires: Wires, /) -> Outcome[tuple[frozenset[bpy.types.Node], tuple[Wire, ...], bool]]:
        """Joins the declared sockets, moves a person's links off retired nodes, and answers which nodes their links still reach.

        A link belongs to this namespace when it recorded it last time or when it touches a node being
        adopted, and one through reroutes goes by the sockets at its two ends. A person's link into a
        declared input stays in place of the declared one, and a link they took away stays away.

        Returns:
            Nodes a person's links reach, the links as declared, and whether any link changed.
        """
        tree, adopted = self.keys.tree, frozenset(self.adopt.values())
        selected = {node: key for key, node in self.placed.items()}
        traced = rerouted(tree)
        ends = ((link, *traced(link), *endpoints(link)[2:]) for link in top_first(tree.links))
        ours = {link: (outlet, inlet, passed) for link, outlet, passed, target, inlet in ends if target in wires.by_node and outlet.node in wires.by_node}

        def wire(source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, keys: Mapping[bpy.types.Node, Identifier], /) -> Wire | None:
            origin, reader = source.node, target.node
            return (keys[origin], source.identifier, keys[reader], target.identifier) if origin is not None and reader is not None and origin in keys and reader in keys else None

        before = self.keys.declared.links
        recorded = ours if before is None else matched_items(((wire(outlet, inlet, wires.by_node), link) for link, (outlet, inlet, _) in ours.items()), before)
        claim = frozenset((*(link for link in recorded if link is not None), *(link for link, (outlet, _, _) in ours.items() if link.to_node in adopted or outlet.node in adopted)))
        carried = frozenset(reroute for link, (_, _, passed) in ours.items() if link in claim for reroute in passed)

        def resolve(link: Link) -> Outcome[tuple[LinkRow, ...]]:
            ends = combined(self._found(sockets, link.source.node, link.source.socket, output=True), self._found(sockets, link.target.node, link.target.socket, output=False))
            return ends.map(lambda sources, targets: tuple((source, target, link.muted) for source, target in zip(sources, targets)))

        def apply(held: tuple[tuple[LinkRow, ...], ...]) -> Outcome[tuple[frozenset[bpy.types.Node], tuple[Wire, ...], bool]]:
            rows = tuple(chain.from_iterable(held))
            stated = grouped((SocketAddress.of(target), SocketAddress.of(source)) for source, target, _ in rows)
            taken = {link.to_socket for link in tree.links if link not in claim and link.to_node not in carried}
            singles = {target: index for index, (_, target, _) in enumerate(rows) if not target.is_multi_input}
            free = (row for index, row in enumerate(rows) for _, target, _ in (row,) if target.is_multi_input or (target not in taken and singles[target] == index))
            wanted = tuple(row for row in free if not wires.severed or wire(row[0], row[1], wires.by_node) not in wires.severed)
            record = tuple(ends for source, target, _ in rows if source.enabled and target.enabled for ends in (wire(source, target, selected),) if ends is not None)
            edit = reconcile_links(tree, wanted, tuple(link for link in ours if link in claim), lambda link: link.to_node in selected)
            if isinstance(edit, Error):
                return edit
            connected, changed = edit.ok
            if carried:
                self.edit.retired.append(partial(_drop_loose, tree, carried))
            mine = claim.union(connected)

            def artist() -> Iterator[bpy.types.NodeLink]:
                return (link for link in tree.links if link not in mine and link.to_node not in carried)

            def touched() -> frozenset[bpy.types.Node]:
                trace = rerouted(tree)
                ends = ((link.to_node, *trace(link)) for link in artist())
                return frozenset(node for target, origin, passed in ends for node in (target, *passed, origin.node) if node is not None)

            return self._moved(tuple(artist()), stated).map(lambda relinked: (touched(), record, changed or relinked))

        return accumulated(map(resolve, self.graph.links)).bind(apply)

    def _moved(self, artist: tuple[bpy.types.NodeLink, ...], stated: Mapping[SocketAddress, tuple[SocketAddress, ...]], /) -> Outcome[bool]:
        """Moves a person's links that leave retired nodes to what took the place of each, where Blender converts its value to the one they read and it reads nothing of theirs."""
        original, wires, selected, onward = self.original, self.wires, frozenset(self.placed.values()), successors(self.keys.tree)
        outgoing = grouped((row[0], row) for row in wires.rows)
        incoming = grouped(((target, inlet), original[source]) for source, _, target, inlet in wires.rows)

        @cache
        def successor(key: Identifier, outlet: str, /) -> SocketAddress | None:
            """Output that now feeds what an output of a retired node fed, its namesake on the new node where another output did."""
            leaving = sorted(outgoing.get(key, ()), key=lambda row: row[1] != outlet)
            found = next((place for _, _, target, inlet in leaving for place in feeding(target, inlet)), None)
            if found is None or any(row[1] == outlet for row in leaving):
                return found
            namesake = next((socket for socket in found.node.outputs if socket.enabled and socket.identifier == outlet), None)
            return None if namesake is None else SocketAddress.of(namesake)

        def feeding(target: Identifier, inlet: str, /) -> tuple[SocketAddress, ...]:
            """Output declared for an input now, or what took the place of the input's own node."""
            node = original[target]
            if node not in selected:
                return tuple(place for row in outgoing.get(target, ())[:1] if (place := successor(target, row[1])) is not None)
            before = incoming.get((target, inlet), ())
            places = stated.get(SocketAddress(node=node, identifier=inlet, output=False), ())
            return places if len(places) == 1 else tuple(place for place in places if place.node not in before)[:1]

        def replacing(link: bpy.types.NodeLink) -> bpy.types.NodeSocket | None:
            source, outlet, reader, _ = endpoints(link)
            place = None if source in selected or source not in wires.by_node else successor(wires.by_node[source], outlet.identifier)
            found = None if place is None or place.node in reachable((reader,), onward.__getitem__) else place.socket().to_option().to_optional()
            return found if found is not None and found.enabled and (found.type == outlet.type or {found.type, outlet.type} <= CONVERTIBLE) else None

        places = {link: found for link in artist if (found := replacing(link)) is not None}

        def relinked(target: bpy.types.NodeSocket) -> Outcome[bool]:
            held = links_of(target)
            wanted = tuple((places.get(link) or endpoints(link)[1], target, link.is_muted) for link in held)
            return reconcile_links(self.keys.tree, wanted, held, restore=True).map(lambda _: True)

        return applied_changes(map(relinked, dict.fromkeys(endpoints(link)[3] for link in places)))

    def _retire(self, artist: frozenset[bpy.types.Node], /) -> bool:
        """Has the nodes no step stands on removed once the edit commits, those a person's links or frames still use staying as theirs."""
        tree, edit = self.keys.tree, self.edit
        retiring = self.wires.by_node.keys() - self.placed.values()
        if not retiring:
            return False
        incoming, held = predecessors(tree), self.wires.by_node.keys() | self.placed.values()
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
        graph = Ok(desired) if isinstance(desired, Graph | GroupDefinition) else Graph.of(type(tree), *((desired,) if isinstance(desired, Expr) else desired))
        return graph.bind(lambda declaration: in_edit(namespace, lambda edit: edit.define(declaration, tree, adopt), scope))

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
        return bpy_call(source.name, source.pair_with_output, target).filter_with(bool, lambda _: Fault.of(Reason.INVALID, source.name, target.name, member="paired output"))

    return combined(keyed.node(entry), keyed.node(output)).bind(connect)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodeReason", "reconcile_tree"]
