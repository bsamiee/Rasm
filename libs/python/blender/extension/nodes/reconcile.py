"""Apply owned node declarations to native Blender trees."""

from collections import defaultdict
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, partial
from itertools import chain, groupby
from typing import override, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, completed, Fault, joined, Outcome, Reason
from rasm.records.trees import reached

from ..data.ids.ownership import copied_block, Mark, Ownership, released, retained, Saved, tracked
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import Descriptor, sequenced, Value, written
from ..data.rna.paths import id_data, RnaPath, Struct
from ..errors import attempt, HostReason
from .addressing import InterfaceKeys, owned, OwnedNodes
from .content import applied_changes, Content, written_member
from .graph import Graph, Link
from .interface import Interface
from .interface_changes import InterfaceEdit
from .items import matched_items
from .layout import arrange_tree
from .sockets import new_group, socket_at, socket_index
from .stock import STOCK_INPUTS
from .trees import created, endpoints, group_set, group_tree, linked_sockets, ordered, removed, tree_of
from .zones import ZONE_INPUTS, ZoneInput, ZonePair


class NodeGroup(Content, frozen=True, kw_only=True):
    """A generated group definition with shared or per-placement ownership."""

    key: Key
    name: str
    graph: Graph
    interface: Interface = Interface()
    saved: Saved = Saved.USED
    single: bool = True
    reuse_imports: bool = False

    @property
    def ownership(self) -> Ownership[bpy.types.NodeTree]:
        """Native ownership of the generated definition."""
        return Ownership(kind=self.graph.kind, key=self.key, saved=self.saved, single=self.single)

    @property
    @override
    def digest_form(self) -> object:
        return (self.key, self.saved, self.single, self.graph.digest_form, self.interface)

    def acquisitions(self, identity: Identity, /) -> Acquisitions:
        """Registers import reuse for generated dependencies that opt into merging."""
        own = (self.ownership,) if self.reuse_imports else ()
        return tuple(dict.fromkeys((*own, *(row for group in self.graph.contents.values() if isinstance(group, NodeGroup) for row in group.acquisitions(identity)))))

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        return Ok(group_tree(live).bind(lambda tree: self.ownership.marked(identity, tree)).is_some())

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        return _edited(identity, lambda edit: edit.place(self, live), scope).map(lambda _: None)


def reconciled(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
    """Edits a native graph in place, retaining its existing node and interface identities."""
    return _edited(identity, lambda edit: edit.define(desired, tree) if isinstance(desired, NodeGroup) else edit.graph(desired, tree), scope)


def made(group: NodeGroup, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.NodeTree]:
    """Updates the canonical shared group or creates an independent group."""
    return _edited(identity, lambda edit: edit.make(group, of=of), scope).map(lambda result: result[0])


def valued(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes defaults by identifier, declaration key, label, or enabled position."""
    index = socket_index(sockets, keyed)
    addressed = accumulated(
        option.of_optional(index.get(address)).to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=address)).map(lambda socket: (socket.identifier, value))
        for address, value in values.items()
    )
    with ExitStack() as rollback:
        return retained(
            addressed.bind(lambda rows: applied_changes(written_member(rollback, partial(socket_at, sockets, address), ("default_value",), value) for address, value in rows)), rollback
        ).map(lambda _: None)


def _write(holder: Struct, path: RnaPath, value: Value | Struct, rollback: ExitStack, /) -> Outcome[bool]:
    return written_member(rollback, partial(Ok, holder), path, value)


def _assign(holder: Struct, wanted: Mapping[RnaPath, Value], rollback: ExitStack, /) -> Outcome[bool]:
    resolved = {path: Descriptor.located(holder, path) for path in wanted}
    order = sequenced((descriptor.owner, owner, descriptor, path) for path, result in resolved.items() for owner, descriptor in result.to_option().to_list())
    if not order:
        return accumulated(resolved.values()).map(lambda _: False)
    remaining = {path: wanted[path] for path, result in resolved.items() if result.is_error()}
    return applied_changes(chain((_write(holder, path, wanted[path], rollback) for _, _, _, path in order), (_assign(holder, pending, rollback) for pending in (remaining,) if pending)))


def _edited[T](identity: Identity, run: Callable[["_Reconciliation"], Outcome[T]], scope: Option[ExitStack], /) -> Outcome[T]:
    with ExitStack() as resources, ExitStack() as links, ExitStack() as rollback:
        edit = _Reconciliation(identity, resources, links, rollback)

        def commit(value: T) -> Outcome[T]:
            rollback.pop_all()
            links.pop_all()
            return retained(edit.finish().map(lambda _: value), resources, scope)

        return run(edit).bind(commit)


class _Reconciliation:
    def __init__(self, identity: Identity, resources: ExitStack, links: ExitStack, rollback: ExitStack, /) -> None:
        self.identity = identity
        self.resources = resources
        self.links = links
        self.rollback = rollback
        self.updated: dict[bpy.types.NodeTree, NodeGroup] = {}
        self.watched: set[bpy.types.NodeTree] = set()
        self.retired: list[Callable[[], object]] = []
        self.detached: set[bpy.types.NodeTree] = set()
        self.excluded: dict[bpy.types.NodeTree, frozenset[str]] = {}

    @cached_property
    def groups(self) -> dict[tuple[type[bpy.types.NodeTree], Mark], bpy.types.NodeTree]:
        return {
            (type(tree), mark): tree
            for tree in sorted(bpy.data.node_groups, key=lambda tree: tree.session_uid, reverse=True)
            if tree.library is None and tree.override_library is None
            for mark in Mark.read(self.identity, tree).to_list()
        }

    def define(self, group: NodeGroup, tree: bpy.types.NodeTree, /) -> Outcome[bool]:
        match self.updated.get(tree):
            case None:
                self.updated[tree] = group
                return group.interface.resolved(stocks=STOCK_INPUTS.get(self.identity).default_value(None)).bind(lambda interface: self.graph(group.graph, tree, interface))
            case current if current is group or current.digest_form == group.digest_form:
                return Ok(False)
            case _:
                return Error(Fault.of(Reason.INVALID, tree, group.key, member="shared group definition"))

    def make(self, group: NodeGroup, /, *, of: Option[bpy.types.ID] = NOTHING, name: str | None = None) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        canonical = self.groups.get((group.graph.kind, Mark(key=group.key, of=of))) if group.single else None
        return (
            self.define(group, canonical).map(lambda changed: (canonical, changed))
            if canonical is not None
            else new_group(group.graph.kind, name or group.name).bind(lambda tree: self._new(group, tree, of)).map(lambda tree: (tree, True))
        )

    def _new(self, group: NodeGroup, tree: bpy.types.NodeTree, of: Option[bpy.types.ID], /) -> Outcome[bpy.types.NodeTree]:
        slot = NOTHING if group.single else Some(tree.session_uid)

        def fill(live: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            self.groups[type(live), Mark(key=group.key, of=of, slot=slot)] = live
            return self.define(group, live).map(lambda _: live)

        return group.ownership.owned(self.identity, tree, of=of, slot=slot, scope=Some(self.resources)).bind(fill)

    def place(self, group: NodeGroup, node: bpy.types.Node, /) -> Outcome[bool]:
        attached = group_tree(node).to_optional()
        origin = Mark.read(self.identity, attached).to_optional() if attached is not None else None
        compatible = origin is not None and origin.key == group.key and isinstance(attached, group.graph.kind)

        def attach(native: tuple[bpy.types.NodeTree, bool]) -> Outcome[bool]:
            tree, changed = native
            if tree == attached:
                return Ok(changed)
            for host in id_data(bpy.types.NodeTree, node).to_list():
                self._watch(host)
            self.rollback.callback(written, node, ("node_tree",), attached)
            self.detached.update(option.of_optional(attached).to_list())
            return group_set(node, tree).map(lambda _: True)

        if attached is not None and (origin is None or (compatible and (origin.of.is_some() or attached != self.groups.get((type(attached), origin))))):
            return Ok(False)
        if attached is not None and origin is not None and compatible and not group.single:
            return (
                self.define(group, attached)
                if origin.slot.is_some() and attached.users == 1 + int(attached.use_fake_user)
                else copied_block(attached).bind(lambda copy: self._new(group, copy, NOTHING)).bind(lambda copy: attach((copy, True)))
            )
        return self.make(group, name=f".{group.name}").bind(attach)

    def finish(self) -> Outcome[None]:
        for retire in self.retired:
            retire()

        def discard(candidates: set[bpy.types.NodeTree]) -> Outcome[None]:
            unused = {tree for tree in candidates if tree.users == 0 for mark in Mark.read(self.identity, tree).to_list() if mark.slot.is_some() and self.groups.get((type(tree), mark)) == tree}
            children = {child for tree in unused for node in tree.nodes for child in group_tree(node).to_list()} - unused
            return released(tuple(unused)).bind(lambda _: discard(children)) if unused else Ok(None)

        return discard(self.detached)

    def _watch(self, tree: bpy.types.NodeTree, /) -> None:
        if tree not in self.watched:
            self.watched.add(tree)
            before = tuple((_Port.of(source), _Port.of(target), link.is_muted) for link in _top_first(tree) for _, source, _, target in (endpoints(link),))
            self.links.callback(_restore_links, tree, before)

    def graph(self, graph: Graph, tree: bpy.types.NodeTree, interface: Interface | None = None, /) -> Outcome[bool]:
        self._watch(tree)
        original = owned(tree, self.identity)
        selected = {key: original[key] for key, node in graph.nodes.items() if key in original and isinstance(original[key], node.kind)}
        managed = frozenset(original.values())
        contents = graph.contents
        active = ("is_active_output",)

        @cache
        def watch_users() -> None:
            for owner in bpy.data.user_map(subset=(tree,)).get(tree, ()):
                for parent in tree_of(owner).to_option().to_list():
                    self._watch(parent)

        ports = option.of_optional(interface).map(lambda desired: InterfaceEdit(InterfaceKeys.of(tree, self.identity), desired, self.rollback, watch_users)).to_list()

        def keyed() -> OwnedNodes:
            return OwnedNodes(interface=InterfaceKeys.of(tree, self.identity), nodes=selected, identity=self.identity, contents=contents, excluded=self.excluded)

        def add(key: Key, /) -> Outcome[bool]:
            def include(node: bpy.types.Node) -> Outcome[bool]:
                selected[key] = node
                return Mark(key=key).write(self.identity, node).map(lambda _: True)

            return tracked(self.rollback, tree.nodes.remove, created(tree, graph.nodes[key].kind)).bind(include)

        def changes() -> Iterator[Outcome[bool]]:
            yield _assign(tree, graph.paths, self.rollback)
            for edit in ports:
                yield edit.prepare()
                if edit.obsolete:
                    self.excluded[tree] = frozenset(item.identifier for item in edit.retiring if isinstance(item, bpy.types.NodeTreeInterfaceSocket))
                    self.retired.append(edit.prune)
                    yield Ok(True)
            yield from (add(key) for key in graph.nodes if key not in selected)
            live = keyed()
            yield from (_pair(pair, live, self.rollback) for pair in graph.zones)
            for key, spec in graph.nodes.items():
                node = selected[key]
                yield _assign(node, spec.paths, self.rollback)
                if spec.parent is not None or node.parent in managed:
                    parent = live.node(spec.parent) if spec.parent is not None else Ok(None)
                    yield parent.bind(lambda frame: _write(node, ("parent",), frame, self.rollback))
            for key, content in contents.items():
                node = selected[key]
                yield self.place(content, node) if isinstance(content, NodeGroup) else content.reconcile(node, self.identity, scope=Some(self.resources), rollback=self.rollback)

            wires = self._links(graph.links, keyed(), original)
            yield wires.map(lambda result: result[1])
            yield _defaults(graph, keyed(), self.rollback)
            yield from (edit.restate() for edit in ports)
            additions = tuple(node for key, node in selected.items() if original.get(key) != node and all(path[0] not in {"location", "location_absolute"} for path in graph.nodes[key].paths))
            if additions and not tree.is_runtime_data:
                yield arrange_tree(tree, self.identity, nodes=additions)
            yield wires.map(lambda result: self._retire(tree, managed, frozenset(selected.values()), result[0]))

        for node in tree.nodes:
            if getattr(node, active[0], False):
                self.rollback.callback(written, node, active, value=True)
        return applied_changes(changes())

    def _retire(self, tree: bpy.types.NodeTree, original: frozenset[bpy.types.Node], selected: frozenset[bpy.types.Node], artist: frozenset[bpy.types.Node], /) -> bool:
        retiring = original - selected
        if not retiring:
            return False
        roots = retiring & artist
        frames = {node.parent for node in tree.nodes if node not in original and node not in selected and node.parent in retiring}
        parents: defaultdict[bpy.types.Node, list[bpy.types.Node]] = defaultdict(list)
        for link in tree.links:
            if (source := link.from_node) in retiring and (target := link.to_node) in retiring:
                parents[target].append(source)

        def needed(node: bpy.types.Node) -> tuple[bpy.types.Node, ...]:
            return (*parents[node], *(parent for parent in option.of_optional(node.parent).to_list() if parent in retiring))

        preserved = frozenset(reached(roots | frames, needed))
        gone = retiring - preserved
        self.detached.update(child for node in gone for child in group_tree(node).to_list())
        self.retired.extend(partial(node.__delitem__, self.identity.manifest.id) for node in tree.nodes if node in preserved)
        self.retired.extend(partial(tree.nodes.remove, node) for node in tree.nodes if node in gone)
        return True

    def _links(self, links: tuple[Link, ...], keyed: OwnedNodes, original: Mapping[Key, bpy.types.Node], /) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
        tree = keyed.interface.tree
        inventory = {node: key for entries in (original, keyed.nodes) for key, node in entries.items()}
        targets = frozenset(keyed.nodes.values())
        slot = self.identity.identifier("node_links")
        prior = tree.get(slot)

        def address(link: bpy.types.NodeLink) -> tuple[Key, str, Key, str]:
            source, outlet, target, inlet = endpoints(link)
            return inventory[source], outlet.identifier, inventory[target], inlet.identifier

        def resolve(link: Link) -> Outcome[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]]:
            return combined(
                lambda source, target: (source, target, link.muted), keyed.socket(link.source.node, link.source.socket, output=True), keyed.socket(link.target.node, link.target.socket, output=False)
            )

        def apply(rows: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...]) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
            candidates = tuple(link for link in _top_first(tree) if link.from_node in inventory and link.to_node in inventory)
            claimed = (
                candidates
                if prior is None
                else tuple(link for link in matched_items(((address(link), link) for link in candidates), msgspec.json.decode(prior, type=tuple[tuple[Key, str, Key, str], ...])) if link is not None)
            )
            claim = frozenset(claimed)
            artist = tuple(link for link in tree.links if link not in claim)
            artist_inputs = {link.to_socket for link in artist}
            artist_nodes = frozenset(node for link in artist for node in (link.from_node, link.to_node) if node is not None)
            singles = {target: index for index, (_, target, _) in enumerate(rows) if not target.is_multi_input}
            wanted = tuple(row for index, row in enumerate(rows) for _, target, _ in (row,) if target.is_multi_input or (target not in artist_inputs and singles[target] == index))
            return _rewire(tree, wanted, claimed, lambda link: link.to_node in targets).bind(remember).map(lambda changed: (artist_nodes, changed))

        def remember(edit: tuple[tuple[bpy.types.NodeLink, ...], bool]) -> Outcome[bool]:
            connected, changed = edit
            stamp = msgspec.json.encode(tuple(sorted(address(link) for link in connected)))
            if stamp == prior:
                return Ok(changed)

            def restore(_: None) -> bool:
                self.rollback.callback(tree.pop if prior is None else tree.__setitem__, slot, prior)
                return True

            return attempt(slot, tree.__setitem__, slot, stamp).map(restore)

        return accumulated(map(resolve, links)).bind(apply)


class _Port(msgspec.Struct, frozen=True, kw_only=True):
    node: bpy.types.Node
    identifier: str
    output: bool

    @classmethod
    def of(cls, socket: bpy.types.NodeSocket, /) -> "_Port":
        if (node := socket.node) is None:
            raise ReferenceError(socket.identifier)
        return cls(node=node, identifier=socket.identifier, output=socket.is_output)

    def socket(self) -> Outcome[bpy.types.NodeSocket]:
        sockets = self.node.outputs if self.output else self.node.inputs
        return option.of_optional(next((socket for socket in sockets if socket.identifier == self.identifier), None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, self.node, member=self.identifier)
        )


def _top_first(tree: bpy.types.NodeTree, /) -> tuple[bpy.types.NodeLink, ...]:
    return tuple(sorted(tree.links, key=lambda link: link.multi_input_sort_id, reverse=True))


def _restore_links(tree: bpy.types.NodeTree, before: tuple[tuple[_Port, _Port, bool], ...], /) -> Outcome[None]:
    @cache
    def socket(port: _Port, /) -> Option[bpy.types.NodeSocket]:
        return port.socket().to_option()

    rows = tuple((source, target, muted) for out, inlet, muted in before for source in socket(out).to_list() for target in socket(inlet).to_list())
    return _rewire(tree, rows, _top_first(tree), lambda _: True, restore=True).map(lambda _: None)


def _rewire(
    tree: bpy.types.NodeTree,
    wanted: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...],
    candidates: tuple[bpy.types.NodeLink, ...],
    prune: Callable[[bpy.types.NodeLink], bool],
    /,
    *,
    restore: bool = False,
) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
    matched = matched_items((((link.from_socket, link.to_socket), link) for link in candidates), ((source, target) for source, target, _ in wanted))
    rows = tuple(
        (_Port.of(source), _Port.of(target), muted, link) for (source, target, muted), link in zip(wanted, matched, strict=True) if link is not None or restore or (source.enabled and target.enabled)
    )
    kept = frozenset(link for *_, link in rows)
    obsolete = tuple(link for link in candidates if link not in kept and prune(link))

    def connect(row: tuple[_Port, _Port, bool | None, bpy.types.NodeLink | None], /) -> Outcome[tuple[bpy.types.NodeLink, bool]]:
        source, target, muted, held = row
        wire = joined(partial(linked_sockets, tree, verify_limits=False), source.socket(), target.socket()) if held is None else Ok(held)
        return wire.bind(lambda link: written(link, ("is_muted",), muted).map(lambda prior: (link, held is None or prior.is_some())) if muted is not None else Ok((link, held is None)))

    def sort(additions: tuple[tuple[bpy.types.NodeLink, bool], ...], /) -> Outcome[tuple[tuple[bpy.types.NodeLink, ...], bool]]:
        def socket_key(link: bpy.types.NodeLink) -> int:
            _, _, _, socket = endpoints(link)
            return socket.as_pointer()

        connected = tuple(link for link, _ in reversed(additions))
        multi = (link for link in connected if link.to_socket is not None and link.to_socket.is_multi_input)
        groups = (tuple(items) for _, items in groupby(sorted(multi, key=socket_key), key=socket_key))
        moved = completed(ordered(group) for group in groups if group != tuple(sorted(group, key=lambda link: link.multi_input_sort_id, reverse=True)))
        return moved.map(lambda changed: (connected, bool(obsolete or changed) or any(wrote for _, wrote in additions)))

    return completed(removed(tree, link) for link in obsolete).bind(lambda _: completed(map(connect, reversed(rows)))).bind(sort)


def _defaults(graph: Graph, keyed: OwnedNodes, rollback: ExitStack, /) -> Outcome[bool]:
    addressed = accumulated(
        keyed.socket(key, address, output=output).map(lambda socket: (_Port.of(socket), value))
        for key, node in graph.nodes.items()
        for output, values in ((False, node.inputs), (True, node.outputs))
        for address, value in values.items()
    )
    return addressed.bind(lambda rows: applied_changes(written_member(rollback, socket.socket, ("default_value",), value) for socket, value in rows))


def _pair(pair: ZonePair, keyed: OwnedNodes, rollback: ExitStack, /) -> Outcome[bool]:
    def is_zone(node: bpy.types.Node) -> TypeIs[ZoneInput]:
        return isinstance(node, ZONE_INPUTS)

    def connect(source: bpy.types.Node, target: bpy.types.Node) -> Outcome[bool]:
        if not is_zone(source) or not isinstance(target, bpy.types.NodeInternal):
            return Error(Fault.of(Reason.INVALID, source.name, target.name, member="zone endpoints"))
        prior = source.paired_output
        if prior == target:
            return Ok(False)
        if isinstance(prior, bpy.types.NodeInternal):
            rollback.callback(source.pair_with_output, prior)
        refused = partial(Fault.of, HostReason.REFUSED, pair)
        return catch(source.pair_with_output, exception=RuntimeError)(target).map_error(refused).filter_with(bool, lambda _: Fault.of(Reason.INVALID, pair, member="paired output"))

    return joined(connect, keyed.node(pair.input_key), keyed.node(pair.output_key))


__all__ = ["NodeGroup", "made", "reconciled", "valued"]
