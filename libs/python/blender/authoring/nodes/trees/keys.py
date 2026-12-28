"""A live tree read through the keys its nodes and sockets were declared under."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache, cached_property, partial
from types import MappingProxyType
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option
import msgspec
from rasm.nodes.interfaces.items import is_zone, SocketItems
from rasm.nodes.interfaces.panels import Side
from rasm.nodes.settings.contents import EditorSettings, ItemSettings, NodeContent, SocketMap
from rasm.nodes.settings.curves import CurvePoints
from rasm.nodes.settings.ramps import ColorRamp
from rasm.nodes.trees.sockets import interface_of, interface_sockets, socket_index

from rasm.datablocks.ids.ownership import OwnershipTag, property_identifier
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.links import SocketAddress
from rasm.nodes.trees.writes import recalled, written_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import ContentHash
from rasm.records.transactions import commit

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Address = tuple[Side | Literal["TOGGLE"], Identifier]
type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel
type GroupUser = bpy.types.NodesModifier | bpy.types.SceneCompositorEffect | bpy.types.SequencerCompositorModifierData | bpy.types.CompositorStrip


class KeyedTree(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Nodes, sockets and interface items of a tree by the keys a namespace declared them under, read once from the tree as it stands."""

    tree: bpy.types.NodeTree
    namespace: str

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

    @property
    def slot(self) -> str:
        """Custom property holding the interface items a namespace declared."""
        return property_identifier(self.namespace, "interface")

    @cached_property
    def _rows(self) -> tuple[tuple[Address, str | int, ContentHash | None], ...]:
        return recalled(self.tree, self.slot, tuple[tuple[tuple[Side | Literal["TOGGLE"], str], str | int, ContentHash | None], ...]) or ()

    @cached_property
    def stored(self) -> Mapping[Address, str | int]:
        """Identifier of each declared interface item by its side and key."""
        return {address: native for address, native, _ in self._rows}

    @cached_property
    def drawn(self) -> Mapping[str | int, ContentHash]:
        """Curve or ramp last written into each interface item, by identifier."""
        return {native: stamp for _, native, stamp in self._rows if stamp is not None}

    @property
    def live(self) -> dict[str | int, InterfaceItem]:
        """Sockets and panels of the interface by identifier."""
        return {item.identifier: item for item in interface_of(self.tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel)}

    @property
    def resolved(self) -> dict[Address, InterfaceItem]:
        """Live items by side and key, removed items left out, with the checkbox each panel holds whoever added it."""
        live = self.live
        held = {address: live[native] for address, native in self.stored.items() if native in live}
        toggles: dict[Address, InterfaceItem] = {
            ("TOGGLE", key): child
            for (_, key), item in held.items()
            if isinstance(item, bpy.types.NodeTreeInterfacePanel)
            for child in item.interface_items
            if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle
        }
        return toggles | held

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
        sides: tuple[Side | Literal["TOGGLE"], ...] = ("INPUT", "OUTPUT", "PANEL", "TOGGLE")
        held = (item for side in sides if isinstance(item := resolved.get((side, key)), kind))
        return option.of_optional(next(held, None)).to_result_with(partial(Fault.of, Reason.ABSENT, interface_of(self.tree), member=key))

    def native(self, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> str:
        """Identifier of the socket a declared key or a panel's checkbox names, an identifier naming itself."""
        return self.sockets.side(output=side == "OUTPUT").get(key, key)

    def interface_socket(self, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        """Socket of the interface at a declared key, panel or identifier."""
        native = self.native(key, side=side)
        held = (socket for socket in interface_sockets(self.tree, side) if socket.identifier == native)
        return option.of_optional(next(held, None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.tree, member=key))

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
                return runtime_properties(user, "inputs" if side == "INPUT" else "outputs", native)

    def value(self, user: GroupUser | bpy.types.Node, key: Identifier, /) -> Outcome[Value | EditorSettings]:
        """Reads the value a user of the tree gives a declared key, a curve or ramp as drawn in the user's own editor."""
        shown = self.closures.get(self.native(key))

        def read(held: BpyStruct) -> Outcome[Value | EditorSettings]:
            match next((editor for editor in (CurvePoints, ColorRamp) if shown in editor.closures), None):
                case None:
                    return Descriptor.resolve(held, _value_path(user), bpy.types.Property).map(lambda descriptor: descriptor.read(held))
                case editor:
                    return editor.read(held, shown)

        return self.bound(user, key).bind(read)

    def write(self, user: GroupUser | bpy.types.Node, values: Mapping[Identifier, Value | bpy.types.ID | EditorSettings], /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
        """Writes the values a user of the tree gives declared keys, a curve or ramp into the user's own editor, answering whether any changed. A fault puts every value back, as does the scope when given."""

        def entered(rollback: ExitStack, key: Identifier, value: Value | bpy.types.ID | EditorSettings) -> Outcome[bool]:
            holder = partial(self.bound, user, key)
            return value.drawn(holder, rollback) if isinstance(value, EditorSettings) else written_member(rollback, holder, _value_path(user), value)

        with ExitStack() as rollback:
            return commit(accumulated(entered(rollback, key, value) for key, value in values.items()).map(any), rollback, scope)


class NodeSockets(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Socket lookups over some nodes of a tree by key, addressed through the content each is declared to hold."""

    keyed: KeyedTree
    nodes: Mapping[Identifier, bpy.types.Node]
    contents: Mapping[Identifier, NodeContent] = MappingProxyType({})
    excluded: Mapping[bpy.types.NodeTree, frozenset[str]] = MappingProxyType({})

    @cached_property
    def _aliases(self) -> Callable[[Identifier, bpy.types.Node], SocketMap]:
        keyed, nodes, contents = self.keyed, self.nodes, self.contents
        zones = {nodes[key]: content for key, content in contents.items() if key in nodes and isinstance(content, SocketItems)}

        @cache
        def group_sockets(tree: bpy.types.NodeTree) -> SocketMap:
            return KeyedTree.of(tree, keyed.namespace).sockets

        @cache
        def addressed(key: Identifier, node: bpy.types.Node) -> SocketMap:
            match node, contents.get(key):
                case bpy.types.NodeGroupInput(), _:
                    return SocketMap(outputs=keyed.sockets.inputs)
                case bpy.types.NodeGroupOutput(), _:
                    return SocketMap(inputs=keyed.sockets.outputs)
                case bpy.types.ShaderNodeGroup() | bpy.types.GeometryNodeGroup() | bpy.types.CompositorNodeGroup(), _:
                    return group_tree(node).map(group_sockets).default_value(SocketMap())
                case (_, ItemSettings() as content):
                    return content.sockets(node, keyed.namespace)
                case _ if is_zone(node) and (holder := node.paired_output) is not None and holder in zones:
                    return zones[holder].sockets(node, keyed.namespace)
                case _:
                    return SocketMap()

        return addressed

    def node(self, key: Identifier, /) -> Outcome[bpy.types.Node]:
        """Owned node at key, `absent` fault naming key when no node holds it."""
        return option.of_optional(self.nodes.get(key)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.keyed.tree.nodes, member=key))

    def socket(self, key: Identifier, address: str | int, /, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at key, addressed by item key, item name, identifier, or enabled position."""
        return self.node(key).bind(lambda live: option.of_optional(self._index((key, live, output)).get(address)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member=address)))

    @cached_property
    def _index(self) -> Callable[[tuple[Identifier, bpy.types.Node, bool]], Mapping[str | int, bpy.types.NodeSocket]]:
        @cache
        def indexed(side: tuple[Identifier, bpy.types.Node, bool], /) -> Mapping[str | int, bpy.types.NodeSocket]:
            key, node, output = side
            tree = self.keyed.tree if isinstance(node, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) else group_tree(node).to_optional()
            excluded = self.excluded.get(tree, frozenset()) if tree is not None else frozenset()
            return socket_index((socket for socket in (node.outputs if output else node.inputs) if socket.identifier not in excluded), self._aliases(key, node).side(output=output))

        return indexed


# --- [OPERATIONS] -----------------------------------------------------------------------


def _value_path(user: GroupUser | bpy.types.Node, /) -> RnaPath:
    return ("default_value" if isinstance(user, bpy.types.Node) else "value",)


def runtime_properties(owner: GroupUser, /, *path: str) -> Outcome[BpyStruct]:
    """Reads the generated properties of a node group user at a path of native names."""
    steps: RnaPath = ("properties", *path)
    return struct_at(owner, steps, bpy.types.bpy_struct).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member=steps[-1]))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["GroupUser", "KeyedTree", "runtime_properties"]
