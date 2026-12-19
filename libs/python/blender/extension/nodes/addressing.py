"""Native nodes and sockets indexed by their stored keys."""

from collections.abc import Callable, Iterator, Mapping
from functools import cache, cached_property, partial
from types import MappingProxyType
from typing import Literal, Self

import bpy
from expression import Option, option, Some, try_downcast
import msgspec.structs

from rasm.records.faults import Fault, Outcome, Reason

from ..data.ids.ownership import Mark
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Descriptor, Value
from ..data.rna.paths import RnaPath, Struct, struct_at
from .content import Content, ItemContent
from .interface import address, DesiredItem, InterfacePanel, logical
from .sockets import interface_of, socket_at, socket_index
from .trees import group_tree
from .zones import ZONE_INPUTS, ZoneItems

# --- [TYPES] --------------------------------------------------------------------------------

type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel
type RuntimeNodeOwner = bpy.types.NodesModifier | bpy.types.SceneCompositorEffect | bpy.types.SequencerCompositorModifierData | bpy.types.CompositorStrip

# --- [MODELS] -------------------------------------------------------------------------------


class InterfaceKeys(msgspec.Struct, frozen=True, kw_only=True, dict=True):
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

    @classmethod
    def of_owner(cls, owner: RuntimeNodeOwner, identity: Identity, /) -> Outcome[Self]:
        """Reads the group interface used by a modifier, effect, or compositor strip."""
        return option.of_optional(owner.node_group).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member="node_group")).map(lambda tree: cls.of(tree, identity))

    @classmethod
    def of_node(cls, node: bpy.types.Node, identity: Identity, /) -> Outcome[Self]:
        """Reads the interface of the definition a group node uses."""
        return group_tree(node).to_result_with(partial(Fault.of, Reason.ABSENT, node, member="node_tree")).map(lambda tree: cls.of(tree, identity))

    @cached_property
    def resolved(self) -> dict[Key, InterfaceItem]:
        """Live items by stored key, removed items left out."""
        return {key: self.live[identifier] for key, identifier in self.stored.items() if identifier in self.live}

    @cached_property
    def keys(self) -> dict[str | int, Key]:
        """Stored keys by item identifier."""
        return {identifier: logical(key) for key, identifier in self.stored.items()}

    @cached_property
    def sockets(self) -> dict[Key, str]:
        """Live socket identifiers by stored key, panel keys mapping to their toggle sockets."""
        return {**self.directed_sockets[True], **self.directed_sockets[False]}

    @cached_property
    def directed_sockets(self) -> Mapping[bool, Mapping[str, str]]:
        """Native socket identifiers by direction and declaration key."""
        items = self.resolved.items()
        sides = {side: {logical(key): item.identifier for key, item in items if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side} for side in ("INPUT", "OUTPUT")}
        toggles = {logical(key): socket.identifier for key, item in items for socket in self.toggle(item).to_list()}
        return {False: toggles | sides["INPUT"], True: sides["OUTPUT"]}

    @staticmethod
    def toggle(item: bpy.types.NodeTreeInterfaceItem | None) -> Option[bpy.types.NodeTreeInterfaceSocket]:
        """Panel toggle socket, `Nothing` for items without one."""
        children = item.interface_items if isinstance(item, bpy.types.NodeTreeInterfacePanel) else ()
        return option.of_optional(next((child for child in children if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle), None))

    def kept(self, entries: Mapping[Key, DesiredItem], /) -> dict[Key, InterfaceItem]:
        """Live items matching the requested key, direction and item kind."""
        live = {(logical(key), item.in_out if isinstance(item, bpy.types.NodeTreeInterfaceSocket) else "PANEL"): item for key, item in self.resolved.items()}
        return {key: live[addressed] for key, entry in entries.items() if (addressed := (logical(key), "PANEL" if isinstance(entry, InterfacePanel) else entry[1])) in live}

    def item[T: bpy.types.NodeTreeInterfaceItem](self, key: Key, kind: type[T], /) -> Outcome[T]:
        """Live item at stored key as `kind`, `absent` fault naming the key otherwise."""
        return option.of_optional(
            next((item for label in (key, address("PANEL", key), address("OUTPUT", key)) if (item := try_downcast(kind, self.resolved.get(label))) is not None), None)
        ).to_result_with(lambda: Fault.of(Reason.ABSENT, interface_of(self.tree), member=key))

    def socket(self, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        """Resolves a declared key, panel toggle, or native identifier on the requested side."""
        identifier = self.directed_sockets[side == "OUTPUT"].get(key, self.stored.get(key, key))
        return self._socket(self.live.get(identifier)).filter(lambda found: found.in_out == side).to_result_with(partial(Fault.of, Reason.ABSENT, self.tree, member=key))

    @staticmethod
    def _socket(item: InterfaceItem | None, /) -> Option[bpy.types.NodeTreeInterfaceSocket]:
        return Some(item) if isinstance(item, bpy.types.NodeTreeInterfaceSocket) else InterfaceKeys.toggle(item)

    def node_socket(self, node: bpy.types.Node, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeSocket]:
        """Resolves a group node's live socket by declared key or native interface identifier."""
        return self.socket(key, side=side).bind(lambda socket: socket_at(node.inputs if side == "INPUT" else node.outputs, socket.identifier))

    def bound(self, owner: RuntimeNodeOwner, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[Struct]:
        """Resolves the current generated property for the owner from which this interface was read."""
        return self.socket(key, side=side).bind(lambda socket: runtime_socket(owner, socket.identifier, side=side))

    def store(self, items: Mapping[Key, str | int], /) -> None:
        """Writes item identifiers by key as the tree's stored list."""
        self.tree[self.slot] = [{"key": key, "identifier": identifier} for key, identifier in items.items()]


class OwnedNodes(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Owned nodes and socket lookups scoped to one native topology."""

    interface: InterfaceKeys
    nodes: Mapping[Key, bpy.types.Node]
    identity: Identity
    contents: Mapping[Key, Content]
    excluded: Mapping[bpy.types.NodeTree, frozenset[str]] = MappingProxyType({})

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, identity: Identity, contents: Mapping[Key, Content] = MappingProxyType({}), /) -> Self:
        """Reads `owned` nodes of tree and their direction-split socket identifiers, by item key on Group Input and Output, by the addressing of the content each node holds otherwise."""
        return cls(interface=InterfaceKeys.of(tree, identity), nodes=owned(tree, identity), identity=identity, contents=contents)

    @cached_property
    def _aliases(self) -> Callable[[Key, bpy.types.Node], Mapping[bool, Mapping[str, str]]]:
        interface, nodes, contents, identity = self.interface, self.nodes, self.contents, self.identity
        zones = {nodes[key]: content for key, content in contents.items() if key in nodes and isinstance(content, ZoneItems)}

        @cache
        def group_sockets(tree: bpy.types.NodeTree) -> Mapping[bool, Mapping[str, str]]:
            return InterfaceKeys.of(tree, identity).directed_sockets

        @cache
        def addressed(key: Key, node: bpy.types.Node) -> Mapping[bool, Mapping[str, str]]:
            match node, contents.get(key):
                case bpy.types.NodeGroupInput(), _:
                    return {False: {}, True: interface.directed_sockets[False]}
                case bpy.types.NodeGroupOutput(), _:
                    return {False: interface.directed_sockets[True], True: {}}
                case bpy.types.ShaderNodeGroup() | bpy.types.GeometryNodeGroup() | bpy.types.CompositorNodeGroup(), _:
                    return group_tree(node).map(group_sockets).default_value({False: {}, True: {}})
                case (_, ItemContent() as content):
                    return content.directed_sockets(node, identity)
                case _, _ if isinstance(node, ZONE_INPUTS) and (holder := node.paired_output) is not None and holder in zones:
                    return zones[holder].directed_sockets(node, identity)
                case _:
                    return {False: {}, True: {}}

        return addressed

    @property
    def sockets(self) -> Mapping[Key, Mapping[str, str]]:
        """Aliases shared for both sides, with ambiguous keys favoring inputs."""
        return {key: {**sides[True], **sides[False]} for key, node in self.nodes.items() for sides in (self._aliases(key, node),)}

    def node(self, key: Key) -> Outcome[bpy.types.Node]:
        """Owned node at key, `absent` fault naming key when no node holds it."""
        return option.of_optional(self.nodes.get(key)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.interface.tree.nodes, member=key))

    @cached_property
    def _index(self) -> Callable[[tuple[Key, bpy.types.Node, bool]], Mapping[str | int, bpy.types.NodeSocket]]:
        @cache
        def indexed(side: tuple[Key, bpy.types.Node, bool], /) -> Mapping[str | int, bpy.types.NodeSocket]:
            key, node, output = side
            tree = self.interface.tree if isinstance(node, bpy.types.NodeGroupInput | bpy.types.NodeGroupOutput) else group_tree(node).to_optional()
            excluded = self.excluded.get(tree, frozenset()) if tree is not None else frozenset()
            return socket_index((socket for socket in (node.outputs if output else node.inputs) if socket.identifier not in excluded), self._aliases(key, node)[output])

        return indexed

    def socket(self, key: Key, address: str | int, *, output: bool) -> Outcome[bpy.types.NodeSocket]:
        """Live socket of the node at key, addressed by item key, item name, identifier, or enabled position."""
        return self.node(key).bind(lambda live: option.of_optional(self._index((key, live, output)).get(address)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member=address)))


# --- [OPERATIONS] ---------------------------------------------------------------------------


def owned(tree: bpy.types.NodeTree, identity: Identity) -> dict[Key, bpy.types.Node]:
    """Marked nodes by key, first in tree order over later user copies."""
    marked = [(mark.key, node) for node in tree.nodes for mark in Mark.read(identity, node).to_list()]
    first = dict(reversed(marked))
    return {key: first[key] for key, _ in marked}


def grouped_value(identity: Identity, tree: bpy.types.NodeTree, node: bpy.types.Node, key: Key) -> Outcome[Value]:
    """Reads a group node input value by its group's interface item key."""
    return InterfaceKeys.of(tree, identity).node_socket(node, key).bind(lambda held: Descriptor.resolve(held, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))


def interface_sockets(tree: bpy.types.NodeTree, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Iterator[bpy.types.NodeTreeInterfaceSocket]:
    """Reads live interface sockets of one native side in tree order, including panel toggles."""
    return (item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side)


def runtime_properties(owner: RuntimeNodeOwner, branch: Literal["inputs", "outputs", "panels"], /) -> Outcome[Struct]:
    """Reads a generated property group from the current native owner."""
    return runtime_at(owner, (branch,))


def runtime_socket(owner: RuntimeNodeOwner, identifier: str, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[Struct]:
    """Reads a live input or output property by the interface socket's native identifier."""
    return runtime_at(owner, ("inputs" if side == "INPUT" else "outputs", identifier))


def runtime_at(owner: RuntimeNodeOwner, path: RnaPath, /) -> Outcome[Struct]:
    return struct_at(owner, ("properties", *path), bpy.types.bpy_struct).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member=path[-1]))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["InterfaceItem", "InterfaceKeys", "OwnedNodes", "RuntimeNodeOwner", "grouped_value", "interface_sockets", "owned", "runtime_properties", "runtime_socket"]
