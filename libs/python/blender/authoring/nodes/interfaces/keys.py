"""Live group interface items indexed by declared side and key."""

from collections.abc import Mapping
from contextlib import ExitStack
from functools import cached_property, partial
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option
import msgspec

from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, struct_at
from rasm.datablocks.rna.values import Value
from rasm.nodes.controls.curves import CurvePoints
from rasm.nodes.controls.ramps import Ramp
from rasm.nodes.graphs.content import Edited, SocketMap
from rasm.nodes.interfaces.declarations import Side
from rasm.nodes.interfaces.sockets import interface_of, interface_sockets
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
type RuntimeNodeOwner = bpy.types.NodesModifier | bpy.types.SceneCompositorEffect | bpy.types.SequencerCompositorModifierData | bpy.types.CompositorStrip


class InterfaceKeys(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Stored item identifiers by side and key, resolved against the current native interface, and the curve or ramp last drawn in each."""

    tree: bpy.types.NodeTree
    slot: str
    stored: Mapping[Address, str | int]
    drawn: Mapping[str | int, ContentHash]

    @classmethod
    def of(cls, tree: bpy.types.NodeTree, namespace: str, /) -> Self:
        """Reads the identifiers a tree stores under a namespace."""
        slot = property_identifier(namespace, "interface")
        rows = recalled(tree, slot, tuple[tuple[tuple[Side | Literal["TOGGLE"], str], str | int, ContentHash | None], ...]) or ()
        return cls(tree=tree, slot=slot, stored={address: native for address, native, _ in rows}, drawn={native: stamp for _, native, stamp in rows if stamp is not None})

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
    def resolved(self) -> dict[Address, InterfaceItem]:
        """Live items by side and key, removed items left out, with the toggle each panel holds whoever added it."""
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
        """Socket identifiers a user of the tree shows on each side, a panel's key naming its toggle where no input takes it."""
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
        """Identifier of the socket a declared key or panel toggle names, a native identifier naming itself."""
        return self.sockets.side(output=side == "OUTPUT").get(key, key)

    def socket(self, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
        """Resolves a declared key, panel toggle, or native identifier on the requested side."""
        native = self.native(key, side=side)
        held = (socket for socket in interface_sockets(self.tree, side) if socket.identifier == native)
        return option.of_optional(next(held, None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.tree, member=key))

    def inputs[V](self, values: Mapping[Identifier, V], /) -> Outcome[tuple[tuple[str, V], ...]]:
        """Bind input values to current identifiers without retaining generated RNA wrappers."""
        held = frozenset(socket.identifier for socket in interface_sockets(self.tree))
        rows = ((key, self.native(key), value) for key, value in values.items())
        return accumulated(Ok((native, value)) if native in held else Error(Fault.of(Reason.ABSENT, self.tree, member=key)) for key, native, value in rows)

    def node_socket(self, node: bpy.types.Node, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[bpy.types.NodeSocket]:
        """Resolves a group node's live socket by declared key or native interface identifier."""
        return SocketAddress(node=node, identifier=self.native(key, side=side), output=side == "OUTPUT").socket()

    def bound(self, owner: RuntimeNodeOwner, key: Identifier, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[BpyStruct]:
        """Resolves the current generated property for the owner from which this interface was read."""
        return runtime_socket(owner, self.native(key, side=side), side=side)

    def value(self, owner: RuntimeNodeOwner, key: Identifier, /) -> Outcome[Value | Edited]:
        """Reads the input value the owner holds for a key, a curve or ramp as drawn in the owner's own editor."""
        shown = self.closures.get(self.native(key))

        def read(held: BpyStruct) -> Outcome[Value | Edited]:
            match next((editor for editor in (CurvePoints, Ramp) if shown in editor.closures), None):
                case None:
                    return Descriptor.resolve(held, ("value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held))
                case editor:
                    return editor.read(held, shown)

        return self.bound(owner, key).bind(read)

    def write(self, owner: RuntimeNodeOwner, values: Mapping[Identifier, Value | bpy.types.ID | Edited], /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[bool]:
        """Writes input values the owner holds by key, a curve or ramp into the owner's own editor, answering whether any changed. A fault puts every value back, as does the scope when given."""

        def entered(rollback: ExitStack, key: Identifier, value: Value | bpy.types.ID | Edited) -> Outcome[bool]:
            holder = partial(self.bound, owner, key)
            return value.drawn(holder, rollback) if isinstance(value, Edited) else written_member(rollback, holder, ("value",), value)

        with ExitStack() as rollback:
            return commit(accumulated(entered(rollback, key, value) for key, value in values.items()).map(any), rollback, scope)


# --- [OPERATIONS] -----------------------------------------------------------------------


def grouped_value(namespace: str, tree: bpy.types.NodeTree, node: bpy.types.Node, key: Identifier) -> Outcome[Value]:
    """Reads a group node input value by its group's interface item key."""
    return InterfaceKeys.of(tree, namespace).node_socket(node, key).bind(lambda held: Descriptor.resolve(held, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))


def runtime_properties(owner: RuntimeNodeOwner, /, *path: str) -> Outcome[BpyStruct]:
    """Reads the generated properties of a node group user at a path of native names."""
    steps: RnaPath = ("properties", *path)
    return struct_at(owner, steps, bpy.types.bpy_struct).to_result_with(partial(Fault.of, Reason.ABSENT, owner, member=steps[-1]))


def runtime_socket(owner: RuntimeNodeOwner, identifier: str, /, *, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Outcome[BpyStruct]:
    """Reads a live input or output property by the interface socket's native identifier."""
    return runtime_properties(owner, "inputs" if side == "INPUT" else "outputs", identifier)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["InterfaceItem", "InterfaceKeys", "RuntimeNodeOwner", "grouped_value", "runtime_properties", "runtime_socket"]
