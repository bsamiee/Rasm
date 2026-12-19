"""Node tree reconciliation with single O(M) ownership indexing per call, Blender 5.4 zone pairing, and tree query primitives."""

from collections import defaultdict
from collections.abc import Callable, Hashable, Iterable, Mapping
from functools import cache, partial, reduce
from graphlib import CycleError, TopologicalSorter
from itertools import accumulate, chain, groupby
from operator import sub
from types import MappingProxyType
from typing import Final, overload, override, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, Fault, joined, Outcome, paired, reached, Reason

from ..data.ids.ids import embedded_tree
from ..data.ids.ownership import kept_block, Mark, Ownership, Saved
from ..data.lifecycle.identity import Identity, Key
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.descriptors import Descriptor, differing, Value, written
from ..data.rna.paths import id_data, rna_definition, RnaPath, root_in, struct_at
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .graph import End, Graph, Link, Node, ZoneItems, ZonePair
from .interface import (
    Content,
    Declared,
    DesiredItem,
    Interface,
    InterfaceKeys,
    InterfacePanel,
    ItemContent,
    matched_items,
    new_group,
    owned,
    OwnedNodes,
    Placed,
    Restated,
    Socket,
    socket_at,
    Withdrawn,
)

# --- [TYPES] ----------------------------------------------------------------------------

type Holder = bpy.types.NodeTree | bpy.types.Material | bpy.types.World | bpy.types.Light
type ZoneInputNode = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput
type ChangeRow = Configured | Withdrawn | Declared | Removed | Added | Placed | Paired | Altered | Connected | Reordered | Valued | Restated
type Changes = tuple[tuple[ChangeRow, ...], ...]

# --- [CONSTANTS] ------------------------------------------------------------------------

NATIVE_NODES: Final[Mapping[type[bpy.types.NodeTree], Mapping[type[bpy.types.Node], type[bpy.types.Node]]]] = MappingProxyType({
    bpy.types.ShaderNodeTree: MappingProxyType(dict[type[bpy.types.Node], type[bpy.types.Node]]()),
    bpy.types.CompositorNodeTree: MappingProxyType({
        bpy.types.ShaderNodeSeparateColor: bpy.types.CompositorNodeSeparateColor,
        bpy.types.ShaderNodeCombineColor: bpy.types.CompositorNodeCombineColor,
        bpy.types.ShaderNodeGroup: bpy.types.CompositorNodeGroup,
    }),
    bpy.types.GeometryNodeTree: MappingProxyType({
        bpy.types.ShaderNodeSeparateColor: bpy.types.FunctionNodeSeparateColor,
        bpy.types.ShaderNodeCombineColor: bpy.types.FunctionNodeCombineColor,
        bpy.types.ShaderNodeGroup: bpy.types.GeometryNodeGroup,
    }),
})
GROUP_NODES: Final[tuple[type[bpy.types.Node], ...]] = tuple(dict.fromkeys(table.get(bpy.types.ShaderNodeGroup, bpy.types.ShaderNodeGroup) for table in NATIVE_NODES.values()))
OUTPUT_NODES: Final[tuple[type[bpy.types.Node], ...]] = (bpy.types.ShaderNodeOutputMaterial, bpy.types.ShaderNodeOutputWorld, bpy.types.ShaderNodeOutputLight, bpy.types.NodeGroupOutput)
ZONE_INPUT_TYPES: Final = (bpy.types.GeometryNodeRepeatInput, bpy.types.NodeClosureInput, bpy.types.GeometryNodeSimulationInput, bpy.types.GeometryNodeForeachGeometryElementInput)
LOCATION: Final = Descriptor(root=bpy.types.Node, prop=bpy.types.Node.bl_rna.properties["location_absolute"])
DEFAULT_NODE_WIDTH: Final[float] = 140.0
DEFAULT_HEADER_HEIGHT: Final[float] = 40.0
DEFAULT_SOCKET_ROW: Final[float] = 22.0

# --- [MODELS] ---------------------------------------------------------------------------

# --- [INDEX]


class OwnershipIndex(msgspec.Struct, frozen=True, kw_only=True):
    """Single O(M) ownership index over `bpy.data.node_groups` built once per `made()`, `changes()`, or `reconciled()` call."""

    entries: dict[tuple[type[bpy.types.NodeTree], Key, Option[bpy.types.ID]], bpy.types.NodeTree]

    @classmethod
    def of(cls, identity: Identity, /) -> Self:
        """Scans `bpy.data.node_groups` once, retaining the first owned group per `(tree_kind, key, owner)`."""
        found = tuple(((type(tree), mark.key, mark.of), tree) for tree in bpy.data.node_groups for mark in Mark.read(identity, tree).to_list())
        return cls(entries=dict(reversed(found)))

    def lookup(self, kind: type[bpy.types.NodeTree], key: Key, /, *, of: Option[bpy.types.ID] = NOTHING) -> Option[bpy.types.NodeTree]:
        """O(1) lookup for an owned node group matching `(kind, key, of)`."""
        return option.of_optional(self.entries.get((kind, key, of)))

    def record(self, tree: bpy.types.NodeTree, key: Key, /, *, of: Option[bpy.types.ID] = NOTHING) -> None:
        """Records a newly created node group in O(1) for nested lookups in the same reconcile pass."""
        self.entries.setdefault((type(tree), key, of), tree)


# --- [GROUPS]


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

    def holds_indexed(self, live: bpy.types.Node, identity: Identity, index: OwnershipIndex, /) -> Outcome[bool]:
        """Checks whether `live` already points at a current tree matching this group, reusing `index` in O(1)."""
        return (
            group_tree(live)
            .filter(lambda tree: Mark.read(identity, tree) == Some(Mark(key=self.key)))
            .map(lambda tree: changes(self, tree, identity, index=index).map(lambda rows: not any(rows)))
            .default_value(Ok(False))
        )

    def write_indexed(self, live: bpy.types.Node, identity: Identity, index: OwnershipIndex, /) -> Outcome[None]:
        """Reconciles or creates this hidden nested group using `index` in O(1) and assigns it to `live`."""
        return made(msgspec.structs.replace(self, name=f".{self.name}"), identity, index=index).bind(lambda tree: group_set(live, tree))

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        return self.holds_indexed(live, identity, OwnershipIndex.of(identity))

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        return self.write_indexed(live, identity, OwnershipIndex.of(identity))

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return group_tree(live).map(lambda tree: InterfaceKeys.of(tree, identity).retained(self.interface)).default_value(dict[str, str]())


# --- [CHANGE_ROWS]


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
            if isinstance(content, NodeGroup) and index is not None:
                return content.write_indexed(live, identity, index)
            return content.write(live, identity)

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
            keyed.node(self.key).bind(lambda live: paired(valued(live.inputs, self.inputs, keyed.sockets[self.key]), valued(live.outputs, self.outputs, keyed.sockets[self.key]))).map(lambda _: None)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TREES]


def ownership_index(identity: Identity, /) -> OwnershipIndex:
    """Builds one O(M) ownership index over `bpy.data.node_groups`."""
    return OwnershipIndex.of(identity)


def native(tree: type[bpy.types.NodeTree], kind: type[bpy.types.Node]) -> Outcome[type[bpy.types.Node]]:
    """Returns the class a `tree` builds for a shader-tree node class, refusal fault for an unsupported tree."""
    return (
        option
        .of_optional(NATIVE_NODES.get(tree))
        .map(lambda table: table.get(kind, kind))
        .to_result_with(lambda: Fault.of(Reason.OUTSIDE, "tree", tree.__name__, member=", ".join(each.__name__ for each in NATIVE_NODES)))
    )


def links_of(socket: bpy.types.NodeSocket) -> tuple[bpy.types.NodeLink, ...]:
    """Returns the links of one socket, an input's links top first."""
    return tuple(option.of_optional(socket.links).default_value(()))


@overload
def tree_of(holder: bpy.types.Material | bpy.types.World | bpy.types.Light) -> Outcome[bpy.types.ShaderNodeTree]: ...
@overload
def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]: ...
def tree_of(holder: bpy.types.ID) -> Outcome[bpy.types.NodeTree]:
    """Returns group itself or embedded tree, `absent` fault for holder without one."""
    return (Some(holder) if isinstance(holder, bpy.types.NodeTree) else embedded_tree(holder)).to_result_with(lambda: Fault.of(Reason.ABSENT, holder, member=bpy.types.NodeTree))


def emptied[T: bpy.types.ID](holder: T) -> Outcome[T]:
    """Removes every node of holder tree, returning holder."""
    return tree_of(holder).map(lambda tree: tree.nodes.clear()).map(lambda _: holder)


def created[N: bpy.types.Node](tree: bpy.types.NodeTree, kind: type[N]) -> Outcome[N]:
    """Adds node by its registered RNA identifier."""
    identifier = rna_definition(kind).identifier

    def narrowed(built: bpy.types.Node) -> Outcome[N]:
        match built:
            case kind():
                return Ok(built)
            case _:
                replaced = built.bl_idname
                tree.nodes.remove(built)
                return Error(Fault.of(Reason.OUTSIDE, tree.nodes, replaced, member=identifier))

    return catch(tree.nodes.new, exception=RuntimeError)(identifier).map_error(partial(Fault.of, HostReason.REFUSED, tree.nodes)).bind(narrowed)


def group_set(node: bpy.types.Node, group: bpy.types.NodeTree) -> Outcome[None]:
    """Points group node at group, `refused` fault for group containing node's tree."""
    match id_data(bpy.types.NodeTree, node).filter(group.contains_tree):
        case Some(host):
            return Error(Fault.of(HostReason.REFUSED, f"{node!r}.node_tree", ValueError(f"{group.name} contains {host.name}")))
        case _:
            return written(node, ("node_tree",), group).map(lambda _: None)


def linked_sockets(
    tree: bpy.types.NodeTree, source: bpy.types.NodeSocket, target: bpy.types.NodeSocket, *, verify_limits: bool = True, handle_dynamic_sockets: bool = False
) -> Outcome[bpy.types.NodeLink]:
    """Links output socket to input socket."""

    def answered(link: bpy.types.NodeLink | None) -> Outcome[bpy.types.NodeLink]:
        match link:
            case bpy.types.NodeLink(is_valid=True):
                return Ok(link)
            case bpy.types.NodeLink():
                tree.links.remove(link)
                return Error(Fault.of(HostReason.REFUSED, tree.links, ValueError(f"Link from {source!r} to {target!r} is invalid")))
            case None:
                return Error(Fault.of(Reason.ABSENT, tree.links, member=(source, target)))

    linked: Outcome[bpy.types.NodeLink | None] = catch(tree.links.new, exception=RuntimeError)(source, target, verify_limits=verify_limits, handle_dynamic_sockets=handle_dynamic_sockets).map_error(
        partial(Fault.of, HostReason.REFUSED, tree.links)
    )
    return linked.bind(answered)


def ordered(socket: bpy.types.NodeSocket, desired: tuple[bpy.types.NodeLink, ...]) -> Outcome[None]:
    """Orders multi-input links top to bottom within their slots by sort ID swaps."""
    selected = frozenset(desired)
    live = [link for link in links_of(socket) if link in selected]
    positions = {link: index for index, link in enumerate(live)}

    def swap(index: int, wanted: bpy.types.NodeLink, /) -> tuple[bpy.types.NodeLink, bpy.types.NodeLink]:
        held, position = live[index], positions[wanted]
        live[index], live[position] = wanted, held
        positions[held], positions[wanted] = position, index
        return held, wanted

    swaps = tuple(swap(index, wanted) for index, wanted in enumerate(desired) if live[index] != wanted)
    return reduce(
        lambda done, pair: done.bind(lambda _: catch(pair[0].swap_multi_input_sort_id, exception=RuntimeError)(pair[1]).map_error(partial(Fault.of, HostReason.REFUSED, pair[0]))), swaps, Ok(None)
    )


def endpoints(link: bpy.types.NodeLink, /) -> tuple[bpy.types.Node, bpy.types.NodeSocket, bpy.types.Node, bpy.types.NodeSocket]:
    """Returns the nodes and sockets at both ends of a link, source node and socket first."""
    match link:
        case bpy.types.NodeLink(from_node=bpy.types.Node() as source, from_socket=bpy.types.NodeSocket() as output, to_node=bpy.types.Node() as target, to_socket=bpy.types.NodeSocket() as entry):
            return source, output, target, entry
        case _:
            raise TypeError(link)


def group_tree(node: bpy.types.Node, /) -> Option[bpy.types.NodeTree]:
    """Returns the tree a group node points at, Nothing for any other node or an empty group node."""
    return struct_at(node, ("node_tree",), bpy.types.NodeTree) if isinstance(node, GROUP_NODES) else NOTHING


def active_output(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeGroupOutput]:
    """Returns active Group Output node."""
    return option.of_optional(next((node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput) and node.is_active_output), None)).to_result_with(
        partial(Fault.of, Reason.ABSENT, tree.nodes, member=bpy.types.NodeGroupOutput)
    )


def nested[T: bpy.types.NodeTree](roots: Iterable[T], *, muted: bool = True) -> tuple[T, ...]:
    """Returns roots and every group tree their group nodes reach, each once at its first reach."""
    return tuple(reached(tuple(roots), lambda tree: tuple(child for node in tree.nodes if muted or not node.mute for child in group_tree(node).to_list() if isinstance(child, type(tree)))))


def feeds(trees: Iterable[bpy.types.NodeTree], /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
    """Returns the source node and socket of each valid unmuted link into each input socket, one pass over the links."""
    fed: defaultdict[bpy.types.NodeSocket, list[tuple[bpy.types.Node, bpy.types.NodeSocket]]] = defaultdict(list)
    seq.iter(lambda end: fed[end[3]].append((end[0], end[1])))(endpoints(link) for tree in trees for link in tree.links if link.is_valid and not link.is_muted)
    return MappingProxyType({inlet: tuple(sources) for inlet, sources in fed.items()})


# --- [RECONCILE]


def changes(desired: Graph | NodeGroup, tree: bpy.types.NodeTree, identity: Identity, *, index: OwnershipIndex | None = None) -> Outcome[Changes]:
    """Reads tree against desired graph using one shared O(M) ownership index, warming stock inputs strictly on this path."""
    graph, interface = (desired.graph, desired.interface) if isinstance(desired, NodeGroup) else (desired, Interface())
    warmed = interface.warm()
    if warmed.is_error():
        return warmed.map(lambda _: ())
    resolved_index = index if index is not None else OwnershipIndex.of(identity)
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
                    description=changed(item.description, socket.declared.description),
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
        return content.holds_indexed(live, identity, resolved_index) if isinstance(content, NodeGroup) else content.holds(live, identity)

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

    def zone_pairs_needed() -> tuple[Paired, ...]:
        def needs_pair(zone: ZonePair) -> bool:
            if zone.input_key not in held or zone.output_key not in held:
                return True
            live_in = held[zone.input_key]
            live_out = held[zone.output_key]
            return getattr(live_in, "paired_output", None) != live_out

        return tuple(Paired(pair=zone) for zone in graph.zones if needs_pair(zone))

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
        paired_zones = zone_pairs_needed()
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
        if isinstance(row, Altered):
            return row.applied(keyed, identity, index=resolved_index)
        return row.applied(keyed, identity)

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
            return (
                group.ownership
                .owned(identity, tree, of=of)
                .map(lambda owned_tree: (resolved_index.record(owned_tree, group.key, of=of), owned_tree)[1])
                .bind(lambda owned_tree: reconciled(group, owned_tree, identity, index=resolved_index).map(lambda _: owned_tree))
            )

        return kept_block(new_group(group.graph.kind, group.name), initialize)

    return existing.map(lambda tree: reconciled(group, tree, identity, index=resolved_index).map(lambda _: tree)).default_with(create_new)


def valued(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, values: Mapping[str, Value] | Mapping[str | int, Value], keyed: Mapping[str, str]) -> Outcome[None]:
    """Writes socket defaults by identifier, enabled position, or keyed alias."""
    return accumulated(socket_at(sockets, address, keyed).bind(lambda socket: written(socket, ("default_value",), value)) for address, value in values.items()).map(lambda _: None)


# --- [LAYOUT]


def placeable_nodes(tree: bpy.types.NodeTree, identity: Identity) -> dict[str, bpy.types.Node]:
    """Owned nodes a layout places, leaving frames to wrap their members, keyed by node name."""
    return {node.name: node for node in owned(tree, identity).values() if not isinstance(node, bpy.types.NodeFrame)}


def node_size(node: bpy.types.Node, scale: float) -> tuple[float, float]:
    """Measured node box in UI units, falling back to native width/height estimates before first draw."""
    width = node.dimensions.x / scale if node.dimensions.x > 0.0 else max(node.width, node.bl_width_default, DEFAULT_NODE_WIDTH)
    fallback_height = max(node.height, node.bl_height_default, DEFAULT_HEADER_HEIGHT + DEFAULT_SOCKET_ROW * max(len(node.inputs), len(node.outputs), 1))
    height = node.dimensions.y / scale if node.dimensions.y > 0.0 else fallback_height
    return width, height


def arranged_positions[K: Hashable](
    sizes: Mapping[K, tuple[float, float]],
    links: Iterable[tuple[K, int, K]],
    banded: Callable[[K], Hashable],
    origin: Callable[[K], tuple[float, ...]],
    *,
    across: float = 80.0,
    down: float = 20.0,
    band: float = 60.0,
) -> dict[K, tuple[float, float]]:
    """Computes layered top-left positions for boxes over acyclic `(source, slot, target)` links, growing right and down from the first box's origin."""
    if not sizes:
        return {}
    order = {key: index for index, key in enumerate(sizes)}
    feeds = {target: tuple((source, slot) for source, slot, _ in incoming) for target, incoming in groupby(sorted(links, key=lambda link: order[link[2]]), key=lambda link: link[2])}
    sorter: TopologicalSorter[K] = TopologicalSorter({key: (source for source, _ in feeds.get(key, ())) for key in sizes})
    try:
        sorter.prepare()
    except CycleError:
        return {}

    def settled() -> tuple[K, ...]:
        ready = sorter.get_ready()
        sorter.done(*ready)
        return ready

    columns = tuple(iter(settled, ()))
    if not columns:
        return {}
    position = {key: index for index, key in enumerate(chain.from_iterable(columns))}
    left, top = origin(columns[0][0])[:2]
    advances = accumulate((max(sizes[key][0] for key in column) + across for column in columns), initial=left)
    entries = tuple((banded(key), x, key) for x, column in zip(advances, columns) for key in column)
    bands = {group: index for index, group in enumerate(dict.fromkeys(group for group, _, _ in entries))}
    positions = {place: index for index, place in enumerate(dict.fromkeys((group, x) for group, x, _ in entries))}
    stacks = tuple(
        tuple((x, tuple(key for _, _, key in placed)) for x, placed in groupby(members, key=lambda row: row[1]))
        for _, members in groupby(sorted(entries, key=lambda row: (bands[row[0]], positions[row[:2]])), key=lambda row: row[0])
    )
    tops = accumulate((max(sum(sizes[key][1] for key in keys) + down * (len(keys) - 1) for _, keys in stack) + band for stack in stacks), sub, initial=top)
    return {
        key: (x, y)
        for stack, start in zip(stacks, tops)
        for x, keys in stack
        for rows in (sorted(keys, key=lambda row: min(((position[source], slot) for source, slot in feeds.get(row, ())), default=(0, 0))),)
        for key, y in zip(rows, accumulate((sizes[row][1] + down for row in rows), sub, initial=start))
    }


def node_moves(tree: bpy.types.NodeTree, identity: Identity, *, across: float = 80.0, down: float = 20.0, band: float = 60.0) -> tuple[tuple[str, tuple[float, float]], ...]:
    """Computes changed owned node locations during reconcile or command execution, never inside draw callbacks."""
    marked = placeable_nodes(tree, identity)
    if not marked:
        return ()
    scale = root_in(bpy.types.Preferences, bpy.context).map(lambda preferences: preferences.system.ui_scale).default_value(1.0)
    sizes = {name: node_size(node, scale) for name, node in marked.items()}
    slots = {socket: slot for node in marked.values() for slot, socket in enumerate(node.outputs)}
    links = (
        (source.name, slots[outlet], target.name)
        for link in tree.links
        if link.is_valid
        for source, outlet, target, _ in (endpoints(link),)
        if source != target and outlet in slots and target.name in marked
    )
    arranged = arranged_positions(sizes, links, lambda name: marked[name].parent, lambda name: marked[name].location_absolute.to_tuple(), across=across, down=down, band=band)
    return tuple((name, at) for name, at in arranged.items() if not LOCATION.equal(LOCATION.read(marked[name]), at))


def arrange_tree(tree: bpy.types.NodeTree, identity: Identity, *, across: float = 80.0, down: float = 20.0, band: float = 60.0) -> Outcome[bool]:
    """Applies layered positions to owned nodes inside `tree` directly during reconcile or command execution."""
    marked = placeable_nodes(tree, identity)
    moves = node_moves(tree, identity, across=across, down=down, band=band)
    return accumulated(LOCATION.write(marked[name], at) for name, at in moves if name in marked).map(lambda written_rows: any(row.is_some() for row in written_rows))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "LOCATION",
    "OUTPUT_NODES",
    "Added",
    "Altered",
    "ChangeRow",
    "Changes",
    "Configured",
    "Connected",
    "Holder",
    "NodeGroup",
    "OwnershipIndex",
    "Paired",
    "Removed",
    "Reordered",
    "Valued",
    "active_output",
    "arrange_tree",
    "arranged_positions",
    "changes",
    "created",
    "emptied",
    "endpoints",
    "feeds",
    "group_set",
    "group_tree",
    "linked_sockets",
    "links_of",
    "made",
    "native",
    "nested",
    "node_moves",
    "ordered",
    "ownership_index",
    "reconciled",
    "tree_of",
    "valued",
]
