"""Native nodes and sockets indexed by their stored keys."""

from collections.abc import Iterator, Mapping
from functools import partial
from types import MappingProxyType
from typing import Literal, Self

import bpy
from expression import NOTHING, Option, option, Some
import msgspec.structs

from rasm.records.faults import Fault, Outcome, Reason

from ..data.ids.ownership import Mark
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Descriptor, Value
from .content import Content, ItemContent
from .interface import DesiredItem, Interface, InterfacePanel, Socket
from .sockets import interface_of, node_side_sockets, socket_at

# --- [TYPES] --------------------------------------------------------------------------------

type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel

# --- [MODELS] -------------------------------------------------------------------------------


class InterfaceKeys(msgspec.Struct, frozen=True, kw_only=True):
    """Stored item keys of one group, under the ID property name the extension holds them in, read once against its live interface items."""

    tree: bpy.types.NodeTree
    slot: str
    stored: Mapping[Key, str | int]
    live: Mapping[str | int, InterfaceItem]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, identity: Identity, /) -> Self:
        """Reads item identifiers by stored key and live sockets and panels."""
        slot = identity.identifier("interface")
        return cls(
            tree=tree,
            slot=slot,
            stored={row["key"]: row["identifier"] for row in tree.get(slot, ())},
            live={item.identifier: item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel)},
        )

    @property
    def resolved(self) -> dict[Key, InterfaceItem]:
        """Live items by stored key, removed items left out."""
        return {key: self.live[identifier] for key, identifier in self.stored.items() if identifier in self.live}

    @property
    def keys(self) -> dict[str | int, Key]:
        """Stored keys by item identifier."""
        return {identifier: key for key, identifier in self.stored.items()}

    @property
    def sockets(self) -> dict[Key, str]:
        """Live socket identifiers by stored key, panel keys mapping to their toggle sockets."""
        return {key: socket.identifier for key, item in self.resolved.items() for socket in (Some(item) if isinstance(item, bpy.types.NodeTreeInterfaceSocket) else self.toggle(item)).to_list()}

    @staticmethod
    def toggle(item: bpy.types.NodeTreeInterfaceItem) -> Option[bpy.types.NodeTreeInterfaceSocket]:
        """Panel toggle socket, `Nothing` for items without one."""
        match item:
            case bpy.types.NodeTreeInterfacePanel():
                return option.of_optional(next((child for child in item.interface_items if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle), None))
            case _:
                return NOTHING

    def kept(self, interface: Interface) -> dict[Key, InterfaceItem]:
        """Live items matching item key, side, and toggle presence of `interface`."""
        resolved = self.resolved

        def matched(entry: DesiredItem, item: InterfaceItem) -> bool:
            match entry, item:
                case (Socket(), side), bpy.types.NodeTreeInterfaceSocket():
                    return item.in_out == side
                case InterfacePanel(toggle=toggle), bpy.types.NodeTreeInterfacePanel():
                    return toggle.is_some() == self.toggle(item).is_some()
                case _:
                    return False

        return {key: item for key, entry, _, _ in interface.walked() for item in (resolved.get(key),) if item is not None and matched(entry, item)}

    def retained(self, interface: Interface, /) -> dict[Key, str]:
        """Live socket identifiers by stored key of the items `kept` matches against `interface`."""
        kept = self.kept(interface)
        return {key: identifier for key, identifier in self.sockets.items() if key in kept}

    def item[T: bpy.types.NodeTreeInterfaceItem](self, key: Key, kind: type[T], /) -> Outcome[T]:
        """Live item at stored key as `kind`, `absent` fault naming the key otherwise."""
        return (
            option
            .of_optional(self.stored.get(key))
            .bind(lambda identifier: option.of_optional(self.live.get(identifier)))
            .bind(lambda each: Some(each) if isinstance(each, kind) else NOTHING)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, interface_of(self.tree), member=key))
        )

    def store(self, items: Mapping[Key, str | int], /) -> None:
        """Writes item identifiers by key as the tree's stored list."""
        self.tree[self.slot] = [{"key": key, "identifier": identifier} for key, identifier in items.items()]


class OwnedNodes(msgspec.Struct, frozen=True, kw_only=True):
    """Owned nodes, their interface, and direction-split socket identifiers by item key or name, read once per write phase."""

    interface: InterfaceKeys
    nodes: Mapping[Key, bpy.types.Node]
    directed: Mapping[Key, Mapping[bool, Mapping[str, str]]]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, identity: Identity, contents: Mapping[Key, Content] = MappingProxyType({}), /) -> Self:
        """Reads `owned` nodes of tree and their direction-split socket identifiers, by item key on Group Input and Output, by the addressing of the content each node holds otherwise."""
        nodes = owned(tree, identity)
        interface = InterfaceKeys.of(tree, identity)
        own = interface.sockets

        def addressed_directed(key: Key, node: bpy.types.Node) -> Mapping[bool, Mapping[str, str]]:
            match node, contents.get(key):
                case (bpy.types.NodeGroupInput() | bpy.types.NodeGroupOutput(), _):
                    return {False: own, True: own}
                case (_, ItemContent() as content):
                    return content.directed_sockets(node, identity)
                case (bpy.types.GeometryNodeRepeatInput() | bpy.types.NodeClosureInput() | bpy.types.GeometryNodeSimulationInput() | bpy.types.GeometryNodeForeachGeometryElementInput(), _):
                    return {False: node_side_sockets(node.inputs), True: node_side_sockets(node.outputs)}
                case _:
                    return {False: dict[str, str](), True: dict[str, str]()}

        return cls(interface=interface, nodes=nodes, directed={key: addressed_directed(key, node) for key, node in nodes.items()})

    @property
    def sockets(self) -> Mapping[Key, Mapping[str, str]]:
        """Aliases shared for both sides, with ambiguous keys favoring inputs."""
        return {key: {**sides[True], **sides[False]} for key, sides in self.directed.items()}

    def node(self, key: Key) -> Outcome[bpy.types.Node]:
        """Owned node at key, `absent` fault naming key when no node holds it."""
        return option.of_optional(self.nodes.get(key)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.interface.tree.nodes, member=key))

    def socket(self, key: Key, address: str | int, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at key, addressed by item key, item name, identifier, or enabled position."""
        return self.node(key).bind(lambda live: socket_at(live.outputs if output else live.inputs, address, self.directed[key][output]))


# --- [OPERATIONS] ---------------------------------------------------------------------------


def owned(tree: bpy.types.NodeTree, identity: Identity) -> dict[Key, bpy.types.Node]:
    """Marked nodes by key, first in tree order over later user copies."""
    marked = [(mark.key, node) for node in tree.nodes for mark in Mark.read(identity, node).to_list()]
    first = dict(reversed(marked))
    return {key: first[key] for key, _ in marked}


def grouped_value(identity: Identity, tree: bpy.types.NodeTree, node: bpy.types.Node, key: Key) -> Outcome[Value]:
    """Reads a group node input value by its group's interface item key."""
    return (
        option
        .of_optional(InterfaceKeys.of(tree, identity).sockets.get(key))
        .to_result_with(partial(Fault.of, Reason.ABSENT, tree, member=key))
        .bind(lambda found: socket_at(node.inputs, found))
        .bind(lambda held: Descriptor.resolve(held, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))
    )


def interface_sockets(tree: bpy.types.NodeTree, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Iterator[bpy.types.NodeTreeInterfaceSocket]:
    """Reads live interface sockets of one native side in tree order, including panel toggles."""
    return (item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["InterfaceItem", "InterfaceKeys", "OwnedNodes", "grouped_value", "interface_sockets", "owned"]
