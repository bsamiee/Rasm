"""Apply owned node declarations to native Blender trees."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
from typing import override, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.trees import reached

from ..data.ids.ownership import copied_block, Mark, Ownership, released, retained, Saved
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import Descriptor, sequenced, Value, written
from ..data.rna.paths import Native, RnaPath, Struct
from ..errors import HostReason
from .addressing import InterfaceKeys, owned, OwnedNodes
from .content import ItemContent
from .graph import Graph, Link
from .interface import Interface
from .interface_changes import InterfaceEdit
from .items import matched_items
from .layout import arrange_tree
from .sockets import new_group, SocketIndex
from .stock import STOCK_INPUTS
from .trees import created, endpoints, group_set, group_tree, linked_sockets, ordered, removed
from .zones import ZONE_INPUTS, ZoneInput, ZonePair


class NodeGroup(ItemContent, frozen=True, kw_only=True):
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

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return group_tree(live).map(lambda tree: InterfaceKeys.of(tree, identity).sockets).default_with(dict)

    @override
    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        return group_tree(live).map(lambda tree: InterfaceKeys.of(tree, identity)).map(lambda keys: {False: keys.input_sockets, True: keys.output_sockets}).default_value({False: {}, True: {}})


def reconciled(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
    """Edits a native graph in place, retaining its existing node and interface identities."""
    return _edited(identity, lambda edit: edit.define(desired, tree) if isinstance(desired, NodeGroup) else edit.graph(desired, tree), scope)


def made(group: NodeGroup, identity: Identity, *, of: Option[bpy.types.ID] = NOTHING, scope: Option[ExitStack] = NOTHING) -> Outcome[bpy.types.NodeTree]:
    """Updates the canonical shared group or creates an independent group."""
    return _edited(identity, lambda edit: edit.make(group, of=of), scope).map(lambda result: result[0])


def valued(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes defaults by identifier, declaration key, label, or enabled position."""
    index = SocketIndex.of(sockets)
    addressed = accumulated(
        option.of_optional(index.get(address, keyed)).to_result_with(partial(Fault.of, Reason.ABSENT, sockets, member=address)).map(lambda socket: (socket, value)) for address, value in values.items()
    )

    def write(entries: tuple[tuple[bpy.types.NodeSocket, Value], ...]) -> Outcome[None]:
        with ExitStack() as rollback:
            result = _perform(partial(_write, socket, ("default_value",), value, rollback) for socket, value in entries)
            return retained(result, rollback).map(lambda _: None)

    return addressed.bind(write)


def _perform(changes: Iterable[Callable[[], Outcome[bool]]], /) -> Outcome[bool]:
    changed = False
    for apply in changes:
        match apply():
            case Ok(wrote):
                changed |= wrote
            case Error(faults):
                return Error(faults)
    return Ok(changed)


def _write(holder: Struct, path: RnaPath, value: Value | Struct, rollback: ExitStack, /) -> Outcome[bool]:
    return _capture(written(holder, path, value), holder, path, rollback)


def _capture(result: Outcome[Option[Value | Struct]], holder: Struct, path: RnaPath, rollback: ExitStack, /) -> Outcome[bool]:
    return result.map(lambda previous: previous.map(partial(rollback.callback, written, holder, path)).is_some())


def _assign(holder: Struct, wanted: Mapping[RnaPath, Value], rollback: ExitStack, /) -> Outcome[bool]:
    def write(owner: Native, descriptor: Descriptor, path: RnaPath, value: Value, /) -> Outcome[bool]:
        return _capture(descriptor.write(owner, value), holder, path, rollback)

    def apply(pending: Mapping[RnaPath, Value]) -> Outcome[bool]:
        resolved = {path: Descriptor.located(holder, path) for path in pending}
        ordered = sequenced((descriptor.owner, owner, descriptor, path) for path, result in resolved.items() for owner, descriptor in result.to_option().to_list())
        match ordered:
            case ():
                return accumulated(resolved.values()).map(lambda _: False)
            case _:
                changed = _perform(partial(write, owner, descriptor, path, pending[path]) for _, owner, descriptor, path in ordered)
                missed = {path: pending[path] for path, result in resolved.items() if result.is_error()}
                return changed.bind(lambda wrote: apply(missed).map(lambda more: wrote | more)) if missed else changed

    return apply(wanted)


def _edited[T](identity: Identity, run: Callable[["_Reconciliation"], Outcome[T]], scope: Option[ExitStack], /) -> Outcome[T]:
    with ExitStack() as resources, ExitStack() as rollback:
        edit = _Reconciliation(identity, resources, rollback)

        def commit(value: T) -> Outcome[T]:
            rollback.pop_all()
            return retained(edit.finish().map(lambda _: value), resources, scope)

        return run(edit).bind(commit)


class _Reconciliation:
    def __init__(self, identity: Identity, resources: ExitStack, rollback: ExitStack, /) -> None:
        self.identity = identity
        self.resources = resources
        self.rollback = rollback
        self.updated: dict[bpy.types.NodeTree, NodeGroup] = {}
        self.retired: list[Callable[[], object]] = []
        self.detached: set[bpy.types.NodeTree] = set()
        self.artist_nodes: dict[bpy.types.NodeTree, frozenset[bpy.types.Node]] = {}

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
                return self.graph(group, tree)
            case current if current is group or current.digest_form == group.digest_form:
                return Ok(False)
            case _:
                return Error(Fault.of(Reason.INVALID, tree, group.key, member="shared group definition"))

    def make(self, group: NodeGroup, /, *, of: Option[bpy.types.ID] = NOTHING, name: str | None = None) -> Outcome[tuple[bpy.types.NodeTree, bool]]:
        mark = Mark(key=group.key, of=of)
        canonical = self.groups.get((group.graph.kind, mark)) if group.single else None
        match canonical:
            case bpy.types.NodeTree():
                return self.define(group, canonical).map(lambda changed: (canonical, changed))
            case _:
                return new_group(group.graph.kind, name or group.name).bind(lambda tree: self._new(group, tree, of)).map(lambda tree: (tree, True))

    def _new(self, group: NodeGroup, tree: bpy.types.NodeTree, of: Option[bpy.types.ID], /) -> Outcome[bpy.types.NodeTree]:
        slot = NOTHING if group.single else Some(tree.session_uid)

        def fill(live: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            self.groups[type(live), Mark(key=group.key, of=of, slot=slot)] = live
            return self.define(group, live).map(lambda _: live)

        return group.ownership.owned(self.identity, tree, of=of, slot=slot, scope=Some(self.resources)).bind(fill)

    def place(self, group: NodeGroup, node: bpy.types.Node, /) -> Outcome[bool]:
        attached = group_tree(node).to_optional()
        mark = group.ownership.marked(self.identity, attached).to_optional() if isinstance(attached, group.graph.kind) else None

        def bind(native: tuple[bpy.types.NodeTree, bool]) -> Outcome[bool]:
            tree, changed = native
            if tree == attached:
                return Ok(changed)

            def kept(_: None) -> bool:
                self.rollback.callback(written, node, ("node_tree",), attached)
                if attached is not None:
                    self.detached.add(attached)
                return True

            return group_set(node, tree).map(kept)

        match attached, mark:
            case bpy.types.NodeTree() as tree, Mark() as origin if origin.of.is_some() or tree != self.groups.get((type(tree), origin)):
                return Ok(False)
            case bpy.types.NodeTree() as tree, None if Mark.read(self.identity, tree).is_none():
                return Ok(False)
            case bpy.types.NodeTree() as tree, Mark(slot=Some()) if not group.single and tree.users == 1 + int(tree.use_fake_user):
                return self.define(group, tree)
            case bpy.types.NodeTree() as tree, Mark() if not group.single:
                return copied_block(tree).bind(lambda copy: self._new(group, copy, NOTHING)).bind(lambda copy: bind((copy, True)))
            case _:
                return self.make(group, name=f".{group.name}").bind(bind)

    def finish(self) -> Outcome[None]:
        for retire in self.retired:
            retire()

        def unused(trees: Iterable[bpy.types.NodeTree]) -> tuple[bpy.types.NodeTree, ...]:
            return tuple(
                tree for tree in dict.fromkeys(trees) if tree.users == 0 for mark in Mark.read(self.identity, tree).to_list() if mark.slot.is_some() if self.groups.get((type(tree), mark)) == tree
            )

        def discard(trees: tuple[bpy.types.NodeTree, ...]) -> Outcome[None]:
            nested = tuple(child for tree in trees for node in tree.nodes for child in group_tree(node).to_list() if child not in trees)
            return released(trees).bind(lambda _: discard(next_trees) if (next_trees := unused(nested)) else Ok(None))

        return discard(unused(self.detached))

    def graph(self, desired: Graph | NodeGroup, tree: bpy.types.NodeTree, /) -> Outcome[bool]:
        match desired:
            case NodeGroup(graph=graph, interface=interface):
                return interface.resolved(stocks=STOCK_INPUTS.get(self.identity).default_value(None)).bind(lambda resolved: self._graph(graph, resolved, tree))
            case Graph():
                return self._graph(desired, None, tree)

    def _graph(self, graph: Graph, interface: Interface | None, tree: bpy.types.NodeTree, /) -> Outcome[bool]:
        original = owned(tree, self.identity)
        selected = {key: node for key, node in original.items() if key in graph.nodes and isinstance(node, graph.nodes[key].kind)}
        contents = graph.contents
        ports = InterfaceEdit(InterfaceKeys.of(tree, self.identity), interface, self.rollback)

        def add(key: Key) -> Outcome[bool]:
            def included(node: bpy.types.Node) -> Outcome[bool]:
                self.rollback.callback(tree.nodes.remove, node)
                selected[key] = node
                return Mark(key=key).write(self.identity, node).map(lambda _: True)

            return created(tree, graph.nodes[key].kind).bind(included)

        def configure(keyed: OwnedNodes) -> Iterable[Callable[[], Outcome[bool]]]:
            def set_parent(live: bpy.types.Node, parent: Outcome[bpy.types.Node | None], /) -> Outcome[bool]:
                return parent.bind(lambda frame: _write(live, ("parent",), frame, self.rollback))

            def set_members(live: bpy.types.Node, paths: Mapping[RnaPath, Value], /) -> Outcome[bool]:
                active = ("is_active_output",)
                if paths.get(active) is True and not getattr(live, active[0], False):
                    for prior in tree.nodes:
                        if getattr(prior, active[0], False):
                            self.rollback.callback(written, prior, active, value=True)
                return _assign(live, paths, self.rollback)

            for pair in graph.zones:
                yield partial(_pair, pair, keyed, self.rollback)
            for key, spec in graph.nodes.items():
                live = keyed.nodes[key]
                yield partial(set_members, live, spec.paths)
                if spec.parent is not None or live.parent in original.values():
                    parent = keyed.node(spec.parent) if spec.parent is not None else Ok(None)
                    yield partial(set_parent, live, parent)
            for key, content in contents.items():
                live = keyed.nodes[key]
                yield partial(self.place, content, live) if isinstance(content, NodeGroup) else partial(content.reconcile, live, self.identity, scope=Some(self.resources), rollback=self.rollback)

        def settle() -> Outcome[bool]:
            keyed = OwnedNodes(interface=InterfaceKeys.of(tree, self.identity), nodes=selected, identity=self.identity, contents=contents)
            return _perform(configure(keyed)).bind(lambda changed: finish_nodes(keyed).map(lambda revised: changed | revised))

        def finish_nodes(keyed: OwnedNodes) -> Outcome[bool]:
            def defaults() -> Outcome[bool]:
                def set_default(value: Value, socket: bpy.types.NodeSocket, /) -> Callable[[], Outcome[bool]]:
                    return partial(_write, socket, ("default_value",), value, self.rollback)

                addressed = accumulated(
                    keyed.socket(key, address, output=output).map(partial(set_default, value))
                    for key, node in graph.nodes.items()
                    for output, values in ((False, node.inputs), (True, node.outputs))
                    for address, value in values.items()
                )
                return addressed.bind(_perform)

            def layout() -> Outcome[bool]:
                additions = tuple(node for key, node in selected.items() if original.get(key) != node and all(path[0] not in {"location", "location_absolute"} for path in graph.nodes[key].paths))
                return arrange_tree(tree, self.identity, nodes=additions) if additions and not tree.is_runtime_data else Ok(False)

            result = _perform((partial(self._links, graph.links, keyed, original), defaults, ports.restate, layout))
            return result.map(lambda changed: self._retire(tree, original, selected, ports) | changed)

        return _perform((partial(_assign, tree, graph.paths, self.rollback), ports.prepare, *(partial(add, key) for key in graph.nodes if key not in selected), settle))

    def _retire(self, tree: bpy.types.NodeTree, original: Mapping[Key, bpy.types.Node], selected: Mapping[Key, bpy.types.Node], ports: InterfaceEdit, /) -> bool:
        retiring = tuple(node for key, node in original.items() if selected.get(key) != node)
        if ports.obsolete:
            self.retired.append(ports.prune)
        if not retiring:
            return bool(ports.obsolete)

        managed = frozenset(original.values()) | frozenset(selected.values())
        retiring_set = frozenset(retiring)
        links = tuple((link.from_node, link.to_node) for link in tree.links)
        upstream: defaultdict[bpy.types.Node, list[bpy.types.Node]] = defaultdict(list)
        for source, target in links:
            if source is not None and target is not None and source in retiring_set and target in retiring_set:
                upstream[target].append(source)
        artist = retiring_set & self.artist_nodes.get(tree, frozenset())
        frames = tuple(parent for node in tree.nodes if node not in managed and (parent := node.parent) is not None and parent in retiring_set)
        preserved = frozenset(reached((*artist, *frames), lambda node: (*upstream[node], *(parent for parent in option.of_optional(node.parent).to_list() if parent in retiring_set))))

        for node in retiring:
            if node in preserved:
                self.retired.append(partial(node.__delitem__, self.identity.manifest.id))
            else:
                self.detached.update(group_tree(node).to_list())
                self.retired.append(partial(tree.nodes.remove, node))
        return True

    def _links(self, links: tuple[Link, ...], keyed: OwnedNodes, original: Mapping[Key, bpy.types.Node], /) -> Outcome[bool]:
        tree = keyed.interface.tree
        managed = frozenset(keyed.nodes.values()) | frozenset(original.values())

        def resolve(link: Link) -> Outcome[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None]]:
            return combined(
                lambda source, target: (source, target, link.muted), keyed.socket(link.source.node, link.source.socket, output=True), keyed.socket(link.target.node, link.target.socket, output=False)
            )

        def apply(rows: tuple[tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], ...]) -> Outcome[bool]:
            live = tuple(tree.links)
            targets = frozenset(keyed.nodes.values())
            candidates = tuple(sorted((link for link in live if link.from_node in managed and link.to_node in managed), key=lambda link: link.multi_input_sort_id, reverse=True))
            keys = {node: key for inventory in (original, keyed.nodes) for key, node in inventory.items()}
            slot = self.identity.identifier("node_links")
            prior = tree.get(slot)

            def address(link: bpy.types.NodeLink) -> tuple[Key, str, Key, str]:
                source, output, target, inlet = endpoints(link)
                return (keys[source], output.identifier, keys[target], inlet.identifier)

            owned_links = (
                candidates
                if prior is None
                else tuple(link for link in matched_items(((address(link), link) for link in candidates), msgspec.json.decode(prior, type=tuple[tuple[Key, str, Key, str], ...])) if link is not None)
            )
            claimed = frozenset(owned_links)
            artist_links = tuple(link for link in live if link not in claimed)
            artist_inputs = frozenset(link.to_socket for link in artist_links)
            self.artist_nodes[tree] = frozenset(node for link in artist_links for node in (link.from_node, link.to_node) if node is not None)
            singles = {target: index for index, (_, target, _) in enumerate(rows) if not target.is_multi_input}
            active = tuple(row for index, row in enumerate(rows) for source, target, _ in (row,) if target.is_multi_input or (target not in artist_inputs and singles[target] == index))
            matched = matched_items((((link.from_socket, link.to_socket), link) for link in owned_links), ((source, target) for source, target, _ in active))
            wanted = tuple((row, link) for row, link in zip(active, matched, strict=True) if link is not None or (row[0].enabled and row[1].enabled))
            kept = frozenset(link for _, link in wanted)
            obsolete = tuple(link for link in owned_links if link not in kept and link.to_node in targets)
            touched = frozenset(link.to_socket for link in obsolete)
            orders: defaultdict[bpy.types.NodeSocket, list[tuple[bpy.types.NodeSocket, bool]]] = defaultdict(list)
            for old in sorted((link for link in live if link.to_socket in touched), key=lambda link: link.multi_input_sort_id, reverse=True):
                if old.from_socket is not None and old.to_socket is not None and old.to_socket.is_multi_input:
                    orders[old.to_socket].append((old.from_socket, old.is_muted))

            def restore_order() -> Outcome[None]:
                def restore(target: bpy.types.NodeSocket, old: list[tuple[bpy.types.NodeSocket, bool]], /) -> Outcome[bool]:
                    existing = sorted((link for link in tree.links if link.to_socket == target), key=lambda link: link.multi_input_sort_id, reverse=True)
                    assigned_links = matched_items((((link.from_socket, link.is_muted), link) for link in existing), old)
                    return ordered(tuple(link for link in assigned_links if link is not None)).map(lambda _: True)

                return _perform(partial(restore, target, old) for target, old in orders.items()).map(lambda _: None)

            def disconnect(link: bpy.types.NodeLink) -> Outcome[bool]:
                source, target, muted = link.from_socket, link.to_socket, link.is_muted

                def restore() -> Outcome[None]:
                    if source is not None and target is not None:
                        return linked_sockets(tree, source, target, verify_limits=False).bind(lambda native: written(native, ("is_muted",), muted)).map(lambda _: None)
                    return Ok(None)

                def retired(_: None) -> bool:
                    self.rollback.callback(restore)
                    return True

                return removed(tree, link).map(retired)

            connected: defaultdict[bpy.types.NodeSocket, list[bpy.types.NodeLink]] = defaultdict(list)

            def connect(row: tuple[bpy.types.NodeSocket, bpy.types.NodeSocket, bool | None], link: bpy.types.NodeLink | None) -> Outcome[bool]:
                source, target, muted = row

                def added(native: bpy.types.NodeLink) -> bpy.types.NodeLink:
                    self.rollback.callback(tree.links.remove, native)
                    return native

                def changed(native: bpy.types.NodeLink) -> Outcome[bool]:
                    connected[target].append(native)
                    return _write(native, ("is_muted",), muted, self.rollback).map(lambda wrote: wrote | (link is None)) if muted is not None else Ok(link is None)

                return (linked_sockets(tree, source, target, verify_limits=False).map(added) if link is None else Ok(link)).bind(changed)

            def reorder() -> Outcome[bool]:
                def placed(wanted: tuple[bpy.types.NodeLink, ...], /) -> Outcome[bool]:
                    prior = tuple(sorted(wanted, key=lambda link: link.multi_input_sort_id, reverse=True))
                    if wanted == prior:
                        return Ok(False)
                    self.rollback.callback(ordered, prior)
                    return ordered(wanted).map(lambda _: True)

                return _perform(partial(placed, tuple(reversed(entries))) for target, entries in connected.items() if target.is_multi_input)

            def remember() -> Outcome[bool]:
                value = msgspec.json.encode(tuple(sorted(address(link) for entries in connected.values() for link in entries)))
                if value == prior:
                    return Ok(False)

                def restore() -> None:
                    if prior is None:
                        del tree[slot]
                    else:
                        tree[slot] = prior

                try:
                    tree[slot] = value
                except (TypeError, RuntimeError) as error:
                    return Error(Fault.of(HostReason.REFUSED, tree, error, member=slot))
                self.rollback.callback(restore)
                return Ok(True)

            if orders:
                self.rollback.callback(restore_order)
            return _perform((*(partial(disconnect, link) for link in obsolete), *(partial(connect, row, link) for row, link in reversed(wanted)), reorder, remember))

        return accumulated(map(resolve, links)).bind(apply)


def _pair(pair: ZonePair, keyed: OwnedNodes, rollback: ExitStack, /) -> Outcome[bool]:
    def is_zone(node: bpy.types.Node) -> TypeIs[ZoneInput]:
        return isinstance(node, ZONE_INPUTS)

    def connect(source: bpy.types.Node, target: bpy.types.Node) -> Outcome[bool]:
        if is_zone(source) and isinstance(target, bpy.types.NodeInternal):
            prior = source.paired_output
            if prior == target:
                return Ok(False)

            def paired() -> Outcome[bool]:
                if source.paired_output != target:
                    return Error(Fault.of(Reason.INVALID, pair, member="paired output"))
                if isinstance(prior, bpy.types.NodeInternal):
                    rollback.callback(source.pair_with_output, prior)
                return Ok(True)

            return catch(source.pair_with_output, exception=RuntimeError)(target).map_error(partial(Fault.of, HostReason.REFUSED, pair)).bind(lambda _: paired())
        return Error(Fault.of(Reason.INVALID, source, target, member="zone endpoints"))

    return joined(connect, keyed.node(pair.input_key), keyed.node(pair.output_key))


__all__ = ["NodeGroup", "made", "reconciled", "valued"]
