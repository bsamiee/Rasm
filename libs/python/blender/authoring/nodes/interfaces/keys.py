"""Live group interface items indexed by declared side and key."""

from collections.abc import Mapping
from functools import cached_property, partial
from typing import get_args, Literal, Self

import bpy
from expression import Option, option, try_downcast
import msgspec

from rasm.datablocks.ids.marks import identifier, Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath, Struct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import SocketMap
from rasm.nodes.interfaces.declarations import Side
from rasm.nodes.interfaces.sockets import interface_of
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.links import SocketAddress
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type InterfaceItem = bpy.types.NodeTreeInterfaceSocket | bpy.types.NodeTreeInterfacePanel
type RuntimeNodeOwner = bpy.types.NodesModifier | bpy.types.SceneCompositorEffect | bpy.types.SequencerCompositorModifierData | bpy.types.CompositorStrip


class InterfaceKeys(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Stored item identifiers by side and key, resolved against the current native interface."""

    tree: bpy.types.NodeTree
    slot: str
    stored: Mapping[tuple[Side, Key], str | int]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, namespace: str, /) -> Self:
        """Reads the identifiers a tree stores under a namespace."""
        slot = identifier(namespace, "interface")
        return cls(tree=tree, slot=slot, stored={(row["side"], row["key"]): row["identifier"] for row in tree.get(slot, ())})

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
    def resolved(self) -> dict[tuple[Side, Key], InterfaceItem]:
        """Live items by side and key, removed items left out."""
        live = self.live
        return {address: live[identifier] for address, identifier in self.stored.items() if identifier in live}

    @cached_property
    def sockets(self) -> SocketMap:
        """Socket identifiers a user of the tree shows on each side, a panel's key naming its toggle where no input takes it."""
        items = self.resolved.items()
        sides = {side: {key: str(item.identifier) for (held, key), item in items if held == side} for side in ("INPUT", "OUTPUT")}
        toggles = {key: socket.identifier for (_, key), item in items for socket in self.toggle(item).to_list()}
        return SocketMap(inputs=toggles | sides["INPUT"], outputs=sides["OUTPUT"])

    @staticmethod
    def toggle(item: bpy.types.NodeTreeInterfaceItem | None) -> Option[bpy.types.NodeTreeInterfaceSocket]:
        """Panel toggle socket, `Nothing` for items without one."""
        children = item.interface_items if isinstance(item, bpy.types.NodeTreeInterfacePanel) else ()
        return option.of_optional(next((child for child in children if isinstance(child, bpy.types.NodeTreeInterfaceSocket) and child.is_panel_toggle), None))

    def item[T: bpy.types.NodeTreeInterfaceItem](self, key: Key, kind: type[T], /) -> Outcome[T]:
        """Live item of a kind at a key, input before output, `absent` fault naming the key otherwise."""
        resolved = self.resolved
        held = (item for side in get_args(Side.__value__) if (item := try_downcast(kind, resolved.get((side, key)))) is not None)
        return option.of_optional(next(held, None)).to_result_with(partial(Fault.of, Reason.ABSENT, interface_of(self.tree), member=key))

    def socket(self, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        """Resolves a declared key, panel toggle, or native identifier on the requested side."""
        native = self.sockets.side(output=side == "OUTPUT").get(key, key)
        return (
            option
            .of_optional(try_downcast(bpy.types.NodeTreeInterfaceSocket, self.live.get(native)))
            .filter(lambda socket: socket.in_out == side)
            .to_result_with(partial(Fault.of, Reason.ABSENT, self.tree, member=key))
        )

    def inputs[V](self, values: Mapping[Key, V], /) -> Outcome[tuple[tuple[str, V], ...]]:
        """Bind input values to current identifiers without retaining generated RNA wrappers."""
        return accumulated(self.socket(key).map(lambda socket: (socket.identifier, value)) for key, value in values.items())

    def node_socket(self, node: bpy.types.Node, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeSocket]:
        """Resolves a group node's live socket by declared key or native interface identifier."""
        return self.socket(key, side=side).bind(lambda socket: SocketAddress(node=node, identifier=socket.identifier, output=side == "OUTPUT").socket())

    def bound(self, owner: RuntimeNodeOwner, key: Key, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[Struct]:
        """Resolves the current generated property for the owner from which this interface was read."""
        return self.socket(key, side=side).bind(lambda socket: runtime_socket(owner, socket.identifier, side=side))

    def store(self, items: Mapping[tuple[Side, Key], str | int], /) -> None:
        """Writes item identifiers by side and key as the tree's stored list."""
        self.tree[self.slot] = [{"side": side, "key": key, "identifier": identifier} for (side, key), identifier in items.items()]


# --- [OPERATIONS] -----------------------------------------------------------------------


def grouped_value(namespace: str, tree: bpy.types.NodeTree, node: bpy.types.Node, key: Key) -> Outcome[Value]:
    """Reads a group node input value by its group's interface item key."""
    return InterfaceKeys.of(tree, namespace).node_socket(node, key).bind(lambda held: Descriptor.resolve(held, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))


def runtime_properties(owner: RuntimeNodeOwner, /, *path: str) -> Outcome[Struct]:
    """Reads the generated properties of a node group user at a path of native names."""
    steps: RnaPath = ("properties", *path)
    return struct_at(owner, steps, bpy.types.bpy_struct).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member=steps[-1]))


def runtime_socket(owner: RuntimeNodeOwner, identifier: str, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[Struct]:
    """Reads a live input or output property by the interface socket's native identifier."""
    return runtime_properties(owner, "inputs" if side == "INPUT" else "outputs", identifier)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["InterfaceItem", "InterfaceKeys", "RuntimeNodeOwner", "grouped_value", "runtime_properties", "runtime_socket"]
