"""Live group interface items indexed by stored keys."""

from collections.abc import Mapping
from functools import cached_property, partial
from typing import Literal, Self

import bpy
from expression import Option, option, Some, try_downcast
import msgspec

from rasm.datablocks.ids.marks import identifier, Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import Struct
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.declarations import address, DesiredItem, InterfacePanel, logical
from rasm.nodes.interfaces.runtime import runtime_socket, RuntimeNodeOwner
from rasm.nodes.interfaces.sockets import interface_of
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.links import SocketAddress
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel


class InterfaceKeys(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Stored item identifiers that resolve against the current native interface."""

    tree: bpy.types.NodeTree
    slot: str
    stored: Mapping[Key, str | int]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, namespace: str, /) -> Self:
        """Reads item identifiers by stored key and live sockets and panels."""
        slot = identifier(namespace, "interface")
        return cls(tree=tree, slot=slot, stored={row["key"]: row["identifier"] for row in tree.get(slot, ())})

    @classmethod
    def of_owner(cls, owner: RuntimeNodeOwner, namespace: str, /) -> Outcome[Self]:
        """Reads the group interface used by a modifier, effect, or compositor strip."""
        return option.of_optional(owner.node_group).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member="node_group")).map(lambda tree: cls.of(tree, namespace))

    @classmethod
    def of_node(cls, node: bpy.types.Node, namespace: str, /) -> Outcome[Self]:
        """Reads the interface of the definition a group node uses."""
        return group_tree(node).to_result_with(partial(Fault.of, Reason.ABSENT, node, member="node_tree")).map(lambda tree: cls.of(tree, namespace))

    @property
    def live(self) -> dict[str | int, InterfaceItem]:
        """Index current sockets and panels by their native identifiers."""
        return {item.identifier: item for item in interface_of(self.tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel)}

    @property
    def resolved(self) -> dict[Key, InterfaceItem]:
        """Live items by stored key, removed items left out."""
        live = self.live
        return {key: live[identifier] for key, identifier in self.stored.items() if identifier in live}

    @cached_property
    def keys(self) -> dict[str | int, Key]:
        """Stored keys by item identifier."""
        return {identifier: logical(key) for key, identifier in self.stored.items()}

    @property
    def sockets(self) -> dict[Key, str]:
        """Live socket identifiers by stored key, panel keys mapping to their toggle sockets."""
        sides = self.directed_sockets
        return {**sides[True], **sides[False]}

    @property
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
        resolved = self.resolved
        return option.of_optional(next((item for label in (key, address("PANEL", key), address("OUTPUT", key)) if (item := try_downcast(kind, resolved.get(label))) is not None), None)).to_result_with(
            lambda: Fault.of(Reason.ABSENT, interface_of(self.tree), member=key)
        )

    def socket(self, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        """Resolves a declared key, panel toggle, or native identifier on the requested side."""
        return self._socket(key, side, self.live)

    def _socket(self, key: Key, side: Literal["INPUT", "OUTPUT"], live: Mapping[str | int, InterfaceItem], /) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        labels = (address(side, key), key, address("PANEL", key)) if side == "INPUT" else (address(side, key), key)
        entries = (live.get(self.stored.get(label, label)) for label in labels)
        sockets = (socket for item in entries for socket in (Some(item) if isinstance(item, bpy.types.NodeTreeInterfaceSocket) else self.toggle(item)).to_list() if socket.in_out == side)
        return option.of_optional(next(sockets, None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.tree, member=key))

    def inputs[V](self, values: Mapping[Key, V], /) -> Outcome[tuple[tuple[str, V], ...]]:
        """Bind input values to current identifiers without retaining generated RNA wrappers."""
        live = self.live
        return accumulated(self._socket(key, "INPUT", live).map(lambda socket: (socket.identifier, value)) for key, value in values.items())

    def node_socket(self, node: bpy.types.Node, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeSocket]:
        """Resolves a group node's live socket by declared key or native interface identifier."""
        return self.socket(key, side=side).bind(lambda socket: SocketAddress(node=node, identifier=socket.identifier, output=side == "OUTPUT").socket())

    def bound(self, owner: RuntimeNodeOwner, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[Struct]:
        """Resolves the current generated property for the owner from which this interface was read."""
        return self.socket(key, side=side).bind(lambda socket: runtime_socket(owner, socket.identifier, side=side))

    def store(self, items: Mapping[Key, str | int], /) -> None:
        """Writes item identifiers by key as the tree's stored list."""
        self.tree[self.slot] = [{"key": key, "identifier": identifier} for key, identifier in items.items()]


# --- [OPERATIONS] -----------------------------------------------------------------------


def grouped_value(namespace: str, tree: bpy.types.NodeTree, node: bpy.types.Node, key: Key) -> Outcome[Value]:
    """Reads a group node input value by its group's interface item key."""
    return InterfaceKeys.of(tree, namespace).node_socket(node, key).bind(lambda held: Descriptor.resolve(held, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["InterfaceItem", "InterfaceKeys", "grouped_value"]
