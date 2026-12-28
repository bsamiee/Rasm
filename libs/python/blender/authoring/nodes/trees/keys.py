"""A live tree read through the keys its nodes and sockets were declared under, and as the graph that would declare it as it stands."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, partial
from itertools import chain, starmap
from types import MappingProxyType
from typing import Final, Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.datablocks.ids.ownership import OwnershipTag
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.groups.graphs import End, Graph, GroupDefinition, Link, Node
from rasm.nodes.interfaces.items import is_zone, ItemCollection, SocketItem, SocketItems
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.contents import EditorSettings, ItemSettings, NodeContent, SocketMap
from rasm.nodes.settings.curves import EDITORS
from rasm.nodes.trees.declarations import DeclaredTree, last_declared, Side, writable_members
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.links import endpoints, interface_of, interface_sockets, links_of, rerouted, socket_index, SocketAddress, top_first
from rasm.records.faults import accumulated, combined, Fault, keyed, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

UNSTATED: Final = frozenset({"inputs", "internal_links", "location", "node_tree", "outputs", "paired_output", "parent", "select", *(section.value for section in ItemCollection)})
"""Members of a node its graph states another way, `location` by the absolute one that a frame leaves alone."""

TYPED_OUTPUTS: Final = (bpy.types.ShaderNodeValue, bpy.types.ShaderNodeRGB, bpy.types.ShaderNodeNormal, bpy.types.CompositorNodeRGB, bpy.types.CompositorNodeNormal)
"""Nodes whose output holds the value a person typed."""

# --- [TYPES] ----------------------------------------------------------------------------

type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel
type GroupUser = bpy.types.NodesModifier | bpy.types.SceneCompositorEffect | bpy.types.SequencerCompositorModifierData | bpy.types.CompositorStrip


class KeyedTree(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Nodes, sockets and interface items of a tree by the keys a namespace declared them under, read once from the tree as it stands."""

    tree: bpy.types.NodeTree
    namespace: str
    given: DeclaredTree | None = None
    """What an edit under way has declared so far, in place of what the tree holds."""

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, namespace: str, /) -> Self:
        """Reads a tree through the keys a namespace stores in it."""
        return cls(tree=tree, namespace=namespace)

    @classmethod
    def used_by(cls, user: GroupUser | bpy.types.Node, namespace: str, /) -> Outcome[Self]:
        """Reads the definition a group node, modifier, effect or compositor strip uses."""
        found, member = (group_tree(user), "node_tree") if isinstance(user, bpy.types.Node) else (option.of_optional(user.node_group), "node_group")
        return found.to_result_with(partial(Fault.of, Reason.ABSENT, user, member=member)).map(lambda tree: cls.of(tree, namespace))

    # --- [NODES]

    @cached_property
    def nodes(self) -> Mapping[Identifier, bpy.types.Node]:
        """Owned nodes by key, the first in tree order over later copies a user made."""
        marked = [(mark.key, node) for node in self.tree.nodes for mark in OwnershipTag.read(self.namespace, node).to_list()]
        first = dict(reversed(marked))
        return {key: first[key] for key, _ in marked}

    @cached_property
    def _lookup(self) -> "NodeSockets":
        return NodeSockets(keyed=self, nodes=self.nodes)

    def node(self, key: Identifier, /) -> Outcome[bpy.types.Node]:
        """Owned node at a key."""
        return self._lookup.node(key)

    def socket(self, key: Identifier, address: str | int, /, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at a key, addressed by item key, item name, identifier or enabled position."""
        return self._lookup.socket(key, address, output=output)

    # --- [INTERFACE]

    @cached_property
    def declared(self) -> DeclaredTree:
        """What the last edit declared of the tree."""
        return last_declared(self.tree, self.namespace, DeclaredTree) if self.given is None else self.given

    @property
    def standing(self) -> dict[tuple[Side, str], InterfaceItem]:
        """Sockets and panels of the interface by side and their own identifier, a checkbox by that of its panel."""

        def address(item: InterfaceItem, /) -> tuple[Side, str]:
            match item:
                case bpy.types.NodeTreeInterfaceSocket(is_panel_toggle=True, parent=bpy.types.NodeTreeInterfacePanel(identifier=panel)):
                    return "TOGGLE", str(panel)
                case bpy.types.NodeTreeInterfaceSocket(in_out=side, identifier=identifier):
                    return side, identifier
                case _:
                    return "PANEL", str(item.identifier)

        items = (item for item in interface_of(self.tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel))
        return {address(item): item for item in items}

    @property
    def resolved(self) -> dict[tuple[Side, Identifier], InterfaceItem]:
        """Live items by side and key, removed items left out, with the checkbox each panel holds whoever added it."""
        standing = self.standing
        live = {item.identifier: item for item in standing.values()}
        held: dict[tuple[Side, Identifier], InterfaceItem] = {item.address: live[item.identifier] for item in self.declared.items if item.identifier in live}
        toggles = {("TOGGLE", key): standing.get(("TOGGLE", str(item.identifier))) for (side, key), item in held.items() if side == "PANEL"}
        return {address: item for address, item in toggles.items() if item is not None} | held

    @cached_property
    def names(self) -> Mapping[str | int, Identifier]:
        """Key of every interface item by its identifier, that identifier as text where no edit declared the item."""
        return {item.identifier: key for (_, key), item in chain(self.standing.items(), self.resolved.items())}

    @cached_property
    def sockets(self) -> SocketMap:
        """Identifiers of the sockets a user of the tree shows on each side by declared key, a panel's key naming its checkbox where no input takes it."""
        items = self.resolved.items()
        toggles, inputs, outputs = ({key: str(item.identifier) for (held, key), item in items if held == side} for side in ("TOGGLE", "INPUT", "OUTPUT"))
        return SocketMap(inputs=toggles | inputs, outputs=outputs)

    @cached_property
    def closures(self) -> Mapping[str, "rna_enums.SocketClosureTypeItems"]:
        """Kind of curve or ramp each closure input shows, by identifier."""
        return {socket.identifier: socket.closure_type for socket in interface_sockets(self.tree) if isinstance(socket, bpy.types.NodeTreeInterfaceSocketClosure)}

    def item[T: bpy.types.NodeTreeInterfaceItem](self, key: Identifier, kind: type[T], /) -> Outcome[T]:
        """Live item of a kind at a key, input before output, `absent` fault naming the key otherwise."""
        resolved = self.resolved
        sides: tuple[Side, ...] = ("INPUT", "OUTPUT", "PANEL", "TOGGLE")
        held = (item for side in sides if isinstance(item := resolved.get((side, key)), kind))
        return option.of_optional(next(held, None)).to_result_with(partial(Fault.of, Reason.ABSENT, interface_of(self.tree), member=key))

    def native(self, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> str:
        """Identifier of the socket a declared key or a panel's checkbox names, an identifier naming itself."""
        return self.sockets.side(output=side == "OUTPUT").get(key, key)

    # --- [DECLARATIONS]

    @property
    def definition(self) -> Outcome[GroupDefinition]:
        """The group as it stands, under its key or its name."""
        key = OwnershipTag.read(self.namespace, self.tree).map(lambda mark: mark.key).default_value(self.tree.name)
        interface = Interface.read(interface_of(self.tree).root_panel, self.names)
        return combined(interface, self.graph).map(lambda interface, graph: GroupDefinition(key=key, name=self.tree.name, interface=interface, graph=graph))

    @property
    def graph(self) -> Outcome[Graph]:
        """The graph that declares the tree as it stands, a node by its key or its name and a link by the sockets at its two ends, as reroutes belong to the layout.

        A node of a class this Blender lacks is a plain `bpy.types.Node`, which holds its links and its
        place and which no other tree can take. A group inside stays as it stands wherever the graph is
        applied, as this one says nothing of who made it.
        """
        tree, keys, traced = self.tree, {node: key for key, node in self.nodes.items()}, rerouted(self.tree)
        named = {node: keys.get(node, node.name) for node in tree.nodes if not isinstance(node, bpy.types.NodeReroute)}
        linked = frozenset(link.to_socket for link in tree.links)
        opened = cache(lambda held: KeyedTree.of(held, self.namespace))

        def content(node: bpy.types.Node, /) -> Outcome[NodeContent | None]:
            sections = tuple(section for section in ItemCollection if section.value in node.bl_rna.properties)
            match group_tree(node).to_optional():
                case bpy.types.NodeTree() as inner:
                    return opened(inner).definition.map(lambda held: msgspec.structs.replace(held, versioned=True))
                case _ if isinstance(node, bpy.types.GeometryNodeMenuSwitch):
                    return Ok(MenuItems(items=tuple(MenuItem(name=item.name, description=item.description) for item in node.enum_items)))
                case _:
                    return Ok(SocketItems(sections=tuple((section, tuple(map(SocketItem.read, getattr(node, section.value)))) for section in sections)) if sections else None)

        @cache
        def valued(kind: type[bpy.types.NodeSocket], /) -> Descriptor | None:
            return Descriptor.resolve(kind, "default_value", bpy.types.Property).to_option().to_optional()

        def assembled(contents: dict[Identifier, NodeContent | None], /) -> Outcome[Graph]:
            sockets = NodeSockets(keyed=self, nodes={key: node for node, key in named.items()}, contents={key: held for key, held in contents.items() if held is not None})

            @cache
            def addresses(node: bpy.types.Node, /, *, output: bool) -> Mapping[str | int, str]:
                group = self if isinstance(node, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) else group_tree(node).map(opened).to_optional()
                return {identifier: address for address, identifier in sockets.aliases(named[node]).side(output=output).items()} if group is None else group.names

            def end(node: bpy.types.Node, socket: bpy.types.NodeSocket, /) -> End:
                return End(node=named[node], socket=addresses(node, output=socket.is_output).get(socket.identifier, socket.identifier))

            def values(node: bpy.types.Node, sockets: Iterable[bpy.types.NodeSocket], /) -> dict[str | int, Value]:
                rows = ((socket, valued(type(socket))) for socket in sockets if socket.enabled and socket not in linked)
                return {end(node, socket).socket: held.read(socket) for socket, held in rows if held is not None and held.restorable(socket).is_some()}

            def stated(node: bpy.types.Node, key: Identifier, /) -> Outcome[tuple[Identifier, Node]]:
                inputs, outputs = values(node, node.inputs), values(node, node.outputs) if isinstance(node, TYPED_OUTPUTS) else {}
                parent = None if node.parent is None else named[node.parent]
                members = Snapshot.capture(node, Descriptor.saved(node, lambda prop: prop.identifier not in UNSTATED))
                return members.map(lambda held: (key, Node(kind=type(node), members=held.values, inputs=inputs, outputs=outputs, content=contents[key], parent=parent)))

            def link(held: bpy.types.NodeLink, /) -> Iterable[Link]:
                (outlet, passed), (_, _, target, inlet) = traced(held), endpoints(held)
                above = any(feed.is_muted for reroute in passed for feed in links_of(reroute.inputs[0]))
                muted = held.is_muted or (None if above else False)
                return (Link(source=end(source, outlet), target=end(target, inlet), muted=muted) for source in (outlet.node,) if source is not None and source in named and target in named)

            zones = ((named[node], named[node.paired_output]) for node in named if is_zone(node) and node.paired_output is not None)
            links = chain.from_iterable(map(link, top_first(tree)))
            return accumulated(starmap(stated, named.items())).bind(lambda nodes: Graph.merged(type(tree), members=writable_members(tree), nodes=nodes, links=links, zones=zones))

        return keyed((key, content(node)) for node, key in named.items()).bind(assembled)

    # --- [USERS]

    def inputs[V](self, values: Mapping[Identifier, V], /) -> Outcome[tuple[tuple[str, V], ...]]:
        """Bind input values to current identifiers without retaining generated RNA wrappers."""
        held = frozenset(socket.identifier for socket in interface_sockets(self.tree))
        rows = ((key, self.native(key), value) for key, value in values.items())
        return accumulated(Ok((native, value)) if native in held else Error(Fault.of(Reason.ABSENT, self.tree, member=key)) for key, native, value in rows)

    def bound(self, user: GroupUser | bpy.types.Node, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[BpyStruct]:
        """Resolves what holds the value a user of the tree gives a declared key: a group node's socket, or the generated property of a modifier, effect or strip."""
        native = self.native(key, side=side)
        match user:
            case bpy.types.Node():
                return SocketAddress(node=user, identifier=native, output=side == "OUTPUT").socket()
            case _:
                return runtime_properties(user, f"{'inputs' if side == 'INPUT' else 'outputs'}.{native}")

    def value(self, user: GroupUser | bpy.types.Node, key: Identifier, /) -> Outcome[Value | EditorSettings]:
        """Reads the value a user of the tree gives a declared key, a curve or ramp as drawn in the user's own editor."""
        shown = self.closures.get(self.native(key))

        def read(held: BpyStruct) -> Outcome[Value | EditorSettings]:
            match EDITORS.get(shown):
                case None:
                    return Descriptor.resolve(held, _value_path(user), bpy.types.Property).map(lambda descriptor: descriptor.read(held))
                case editor:
                    return editor.read(held, shown)

        return self.bound(user, key).bind(read)

    def write(self, user: GroupUser | bpy.types.Node, values: Mapping[Identifier, Value | bpy.types.ID | EditorSettings], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Writes the values a user of the tree gives declared keys, a curve or ramp into the user's own editor, answering whether any changed. A fault puts every value back, as does the scope when given."""

        def entered(rollback: ExitStack, key: Identifier, value: Value | bpy.types.ID | EditorSettings) -> Outcome[bool]:
            if isinstance(value, EditorSettings):
                return value.drawn(partial(self.bound, user, key), rollback)
            return self.bound(user, key).bind(lambda live: write(live, {_value_path(user): value}, scope=rollback)).map(bool)

        with ExitStack() as rollback:
            return commit(accumulated(entered(rollback, key, value) for key, value in values.items()).map(any), rollback, scope)


class NodeSockets(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Socket lookups over some nodes of a tree by key, addressed through the content each is declared to hold."""

    keyed: KeyedTree
    nodes: Mapping[Identifier, bpy.types.Node]
    contents: Mapping[Identifier, NodeContent] = MappingProxyType({})
    excluded: Mapping[bpy.types.NodeTree, frozenset[str]] = MappingProxyType({})

    def node(self, key: Identifier, /) -> Outcome[bpy.types.Node]:
        """Owned node at key, `absent` fault naming key when no node holds it."""
        return option.of_optional(self.nodes.get(key)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.keyed.tree.nodes, member=key))

    def socket(self, key: Identifier, address: str | int, /, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at key, addressed by item key, item name, identifier, or enabled position."""
        return self.node(key).bind(lambda live: option.of_optional(self._index((key, output)).get(address)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member=address)))

    @cached_property
    def aliases(self) -> Callable[[Identifier], SocketMap]:
        """Identifiers of the sockets of a node by the addresses its group, its items or the zone it opens declare."""
        keyed, nodes, contents = self.keyed, self.nodes, self.contents
        zones = {nodes[key]: content for key, content in contents.items() if key in nodes and isinstance(content, SocketItems)}
        shared = cache(lambda tree: KeyedTree.of(tree, keyed.namespace).sockets)

        @cache
        def addressed(key: Identifier) -> SocketMap:
            match nodes[key], contents.get(key):
                case bpy.types.NodeGroupInput(), _:
                    return SocketMap(outputs=keyed.sockets.inputs)
                case bpy.types.NodeGroupOutput(), _:
                    return SocketMap(inputs=keyed.sockets.outputs)
                case bpy.types.Node() as node, ItemSettings() as content:
                    return content.sockets(node, keyed.namespace)
                case node, _ if is_zone(node) and (holder := node.paired_output) is not None and holder in zones:
                    return zones[holder].sockets(node, keyed.namespace)
                case node, _:
                    return group_tree(node).map(shared).default_with(SocketMap)

        return addressed

    @cached_property
    def _index(self) -> Callable[[tuple[Identifier, bool]], Mapping[str | int, bpy.types.NodeSocket]]:
        @cache
        def indexed(side: tuple[Identifier, bool], /) -> Mapping[str | int, bpy.types.NodeSocket]:
            key, output = side
            node = self.nodes[key]
            tree = self.keyed.tree if isinstance(node, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) else group_tree(node).to_optional()
            excluded = self.excluded.get(tree, frozenset()) if tree is not None else frozenset()
            return socket_index((socket for socket in (node.outputs if output else node.inputs) if socket.identifier not in excluded), self.aliases(key).side(output=output))

        return indexed


# --- [OPERATIONS] -----------------------------------------------------------------------


def _value_path(user: GroupUser | bpy.types.Node, /) -> str:
    return "default_value" if isinstance(user, bpy.types.Node) else "value"


def runtime_properties(owner: GroupUser, path: str, /) -> Outcome[BpyStruct]:
    """Reads the generated properties of a node group user at a data path beneath them."""
    return struct_at(owner, f"properties.{path}", bpy.types.bpy_struct).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member=path))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GroupUser", "KeyedTree", "runtime_properties"]
