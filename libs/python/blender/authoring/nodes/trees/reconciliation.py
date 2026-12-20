"""Reconcile graphs and install groups in one native edit scope."""

from collections import defaultdict
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, partial
from itertools import chain
from typing import overload, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import attempt, HostReason
from rasm.datablocks.ids.blocks import copied_block, released, retained, tracked
from rasm.datablocks.ids.marks import identifier, Key, Mark
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import id_data, RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import sequenced, written
from rasm.nodes.errors import NodeReason
from rasm.nodes.graphs.topology import Graph, Link, NodeGroup, ZonePair
from rasm.nodes.interfaces.collections import matched_items
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.edits import InterfaceEdit
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.sockets import socket_at, socket_index
from rasm.nodes.interfaces.stock import StockInput, StockSpec
from rasm.nodes.interfaces.zones import ZONE_INPUTS, ZoneInput
from rasm.nodes.trees.editing import created, group_set, group_tree, new_group, tree_of
from rasm.nodes.trees.layout import arrange_tree
from rasm.nodes.trees.links import endpoints, reconcile_links, restore_links, SocketAddress, top_first
from rasm.nodes.trees.ownership import owned, OwnedNodes
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.trees import reached


def reconcile_tree(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, namespace: str, /, *, scope: Option[ExitStack] = NOTHING, stocks: dict[StockInput, StockSpec] | None = None) -> Outcome[bool]:
    """Apply a graph in place under its saved mark namespace. Keep retained nodes, ports, and link occurrences."""
    return _edited(namespace, lambda edit: edit.define(desired, tree) if isinstance(desired, NodeGroup) else edit.graph(desired, tree), scope, stocks)


@overload
def install_group(
    group: NodeGroup, namespace: str, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING, stocks: dict[StockInput, StockSpec] | None = None
) -> Outcome[bpy.types.NodeTree]: ...


@overload
def install_group[T](
    group: NodeGroup,
    namespace: str,
    *,
    use: Callable[[bpy.types.NodeTree, ExitStack], Outcome[T]],
    of: Option[bpy.types.ID] = NOTHING,
    scope: Option[ExitStack] = NOTHING,
    stocks: dict[StockInput, StockSpec] | None = None,
) -> Outcome[T]: ...


def install_group[T](
    group: NodeGroup,
    namespace: str,
    *,
    use: Callable[[bpy.types.NodeTree, ExitStack], Outcome[T]] | None = None,
    of: Option[bpy.types.ID] = NOTHING,
    scope: Option[ExitStack] = NOTHING,
    stocks: dict[StockInput, StockSpec] | None = None,
) -> Outcome[bpy.types.NodeTree | T]:
    """Install a group under its saved namespace, keeping any resources the consumer acquires in the same scope."""

    def install(edit: "_Reconciliation", /) -> Outcome[bpy.types.NodeTree | T]:
        made = edit.make(group, of=of)
        return made.map(lambda result: result[0]) if use is None else made.bind(lambda result: use(result[0], edit.resources))

    return _edited(namespace, install, scope, stocks)


def install_instance(group: NodeGroup, node: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack] = NOTHING, stocks: dict[StockInput, StockSpec] | None = None) -> Outcome[bool]:
    """Reconcile the definition attached to a live group node."""
    return _edited(namespace, lambda edit: edit.place(group, node), scope, stocks)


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


def _edited[T](namespace: str, run: Callable[["_Reconciliation"], Outcome[T]], scope: Option[ExitStack], stocks: dict[StockInput, StockSpec] | None, /) -> Outcome[T]:
    with ExitStack() as resources, ExitStack() as links, ExitStack() as rollback:
        edit = _Reconciliation(namespace, resources, links, rollback, {} if stocks is None else stocks)

        def commit(value: T) -> Outcome[T]:
            rollback.pop_all()
            links.pop_all()
            return retained(Ok(value), resources, scope).bind(lambda published: edit.finish().map(lambda _: published))

        return run(edit).bind(commit)


class _Reconciliation:
    def __init__(self, namespace: str, resources: ExitStack, links: ExitStack, rollback: ExitStack, stocks: dict[StockInput, StockSpec], /) -> None:
        self.namespace = namespace
        self.resources = resources
        self.stocks = stocks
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
            for mark in Mark.read(self.namespace, tree).to_list()
        }

    def define(self, group: NodeGroup, tree: bpy.types.NodeTree, /) -> Outcome[bool]:
        match self.updated.get(tree):
            case None:
                self.updated[tree] = group
                return group.interface.resolved(stocks=self.stocks).bind(lambda interface: self.graph(group.graph, tree, interface))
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

        return group.ownership.owned(self.namespace, tree, of=of, slot=slot, scope=Some(self.resources)).bind(fill)

    def place(self, group: NodeGroup, node: bpy.types.Node, /) -> Outcome[bool]:
        attached = group_tree(node).to_optional()
        origin = Mark.read(self.namespace, attached).to_optional() if attached is not None else None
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
        def discard(candidates: set[bpy.types.NodeTree]) -> Outcome[None]:
            unused = {tree for tree in candidates if tree.users == 0 for mark in Mark.read(self.namespace, tree).to_list() if mark.slot.is_some() and self.groups.get((type(tree), mark)) == tree}
            children = {child for tree in unused for node in tree.nodes for child in group_tree(node).to_list()} - unused
            return released(tuple(unused)).bind(lambda _: discard(children)) if unused else Ok(None)

        return (
            accumulated(attempt(self.namespace, retire) for retire in self.retired)
            .bind(lambda _: discard(self.detached))
            .map_error(
                lambda faults: (msgspec.structs.replace(faults[0], reason=NodeReason.RETIREMENT_FAILED), *(msgspec.structs.replace(fault, reason=NodeReason.RETIREMENT_FAILED) for fault in faults[1:]))
            )
        )

    def _watch(self, tree: bpy.types.NodeTree, /) -> None:
        if tree not in self.watched:
            self.watched.add(tree)
            before = tuple((SocketAddress.of(source), SocketAddress.of(target), link.is_muted) for link in top_first(tree) for _, source, _, target in (endpoints(link),))
            self.links.callback(restore_links, tree, before)

    def graph(self, graph: Graph, tree: bpy.types.NodeTree, interface: Interface | None = None, /) -> Outcome[bool]:
        self._watch(tree)
        original = owned(tree, self.namespace)
        selected = {key: original[key] for key, node in graph.nodes.items() if key in original and isinstance(original[key], node.kind)}
        managed = frozenset(original.values())
        contents = graph.contents
        active = ("is_active_output",)

        @cache
        def watch_users() -> None:
            for owner in bpy.data.user_map(subset=(tree,)).get(tree, ()):
                for parent in tree_of(owner).to_option().to_list():
                    self._watch(parent)

        ports = () if interface is None else (InterfaceEdit(InterfaceKeys.of(tree, self.namespace), interface, self.rollback, watch_users),)

        def keyed() -> OwnedNodes:
            return OwnedNodes(interface=InterfaceKeys.of(tree, self.namespace), nodes=selected, namespace=self.namespace, contents=contents, excluded=self.excluded)

        def add(key: Key, /) -> Outcome[bool]:
            def include(node: bpy.types.Node) -> Outcome[bool]:
                selected[key] = node
                return Mark(key=key).write(self.namespace, node).map(lambda _: True)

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
                yield self.place(content, node) if isinstance(content, NodeGroup) else content.reconcile(node, self.namespace, scope=Some(self.resources), rollback=self.rollback)

            wires = self._links(graph.links, keyed(), original)
            yield wires.map(lambda result: result[1])
            yield _defaults(graph, keyed(), self.rollback)
            yield from (edit.restate() for edit in ports)
            additions = tuple(node for key, node in selected.items() if original.get(key) != node and all(path[0] not in {"location", "location_absolute"} for path in graph.nodes[key].paths))
            if additions and not tree.is_runtime_data:
                yield arrange_tree(tree, self.namespace, nodes=additions)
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
        frames = {parent for node in tree.nodes if node not in original and node not in selected and (parent := node.parent) is not None and parent in retiring}
        parents: defaultdict[bpy.types.Node, list[bpy.types.Node]] = defaultdict(list)
        for link in tree.links:
            if (source := link.from_node) is not None and (target := link.to_node) is not None and source in retiring and target in retiring:
                parents[target].append(source)

        def needed(node: bpy.types.Node) -> tuple[bpy.types.Node, ...]:
            return (*parents[node], *(parent for parent in option.of_optional(node.parent).to_list() if parent in retiring))

        preserved = frozenset(reached(roots | frames, needed))
        gone = retiring - preserved
        self.detached.update(child for node in gone for child in group_tree(node).to_list())
        self.retired.extend(partial(node.__delitem__, self.namespace) for node in tree.nodes if node in preserved)
        self.retired.extend(partial(tree.nodes.remove, node) for node in tree.nodes if node in gone)
        return True

    def _links(self, links: tuple[Link, ...], keyed: OwnedNodes, original: Mapping[Key, bpy.types.Node], /) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
        tree = keyed.interface.tree
        inventory = {node: key for entries in (original, keyed.nodes) for key, node in entries.items()}
        targets = frozenset(keyed.nodes.values())
        slot = identifier(self.namespace, "node_links")
        prior = tree.get(slot)

        def address(link: bpy.types.NodeLink) -> tuple[Key, str, Key, str]:
            source, outlet, target, inlet = endpoints(link)
            return inventory[source], outlet.identifier, inventory[target], inlet.identifier

        def resolve(link: Link) -> Outcome[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]]:
            return combined(
                lambda source, target: (source, target, link.muted), keyed.socket(link.source.node, link.source.socket, output=True), keyed.socket(link.target.node, link.target.socket, output=False)
            )

        def apply(rows: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...]) -> Outcome[tuple[frozenset[bpy.types.Node], bool]]:
            candidates = tuple(link for link in top_first(tree) if link.from_node in inventory and link.to_node in inventory)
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
            return reconcile_links(tree, wanted, claimed, lambda link: link.to_node in targets).bind(remember).map(lambda changed: (artist_nodes, changed))

        def remember(edit: tuple[tuple[bpy.types.NodeLink, ...], bool]) -> Outcome[bool]:
            connected, changed = edit
            stamp = msgspec.json.encode(tuple(sorted(address(link) for link in connected)))
            if stamp == prior:
                return Ok(changed)

            def restore(_: None) -> bool:
                if prior is None:
                    self.rollback.callback(tree.pop, slot, None)
                else:
                    self.rollback.callback(tree.__setitem__, slot, prior)
                return True

            return attempt(slot, tree.__setitem__, slot, stamp).map(restore)

        return accumulated(map(resolve, links)).bind(apply)


def _defaults(graph: Graph, keyed: OwnedNodes, rollback: ExitStack, /) -> Outcome[bool]:
    addressed = accumulated(
        keyed.socket(key, address, output=output).map(lambda socket: (SocketAddress.of(socket), value))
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


__all__ = ["install_group", "install_instance", "reconcile_tree", "valued"]
