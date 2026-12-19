"""Changes to a live node tree's interface."""

from collections.abc import Mapping
from functools import partial, reduce
from types import MappingProxyType
from typing import Literal

import bpy
from expression import Error, NOTHING, Ok, Option
from expression.collections import seq
from expression.extra.result import catch
import msgspec.structs

from rasm.records.faults import accumulated, Fault, joined, Outcome

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Value, written
from ..data.rna.paths import rna_definition, RnaPath
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .addressing import InterfaceItem, InterfaceKeys, OwnedNodes
from .interface import DesiredItem, InterfacePanel
from .sockets import base_socket, interface_of

# --- [MODELS] -------------------------------------------------------------------------------


class Withdrawn(msgspec.Struct, frozen=True, kw_only=True):
    """Stored item interface drops or redeclares."""

    key: Key

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Removes the item and its panel toggle, then its stored key."""
        live = InterfaceKeys.of(keyed.interface.tree, identity)

        def withdrawn(held: bpy.types.NodeTreeInterfaceItem) -> None:
            interface = interface_of(live.tree)
            seq.iter(interface.remove)(live.toggle(held).to_list())
            interface.remove(held)
            live.store({name: identifier for name, identifier in live.stored.items() if name != self.key})

        return live.item(self.key, bpy.types.NodeTreeInterfaceItem).map(withdrawn)


class Declared(msgspec.Struct, frozen=True, kw_only=True):
    """Interface item to create."""

    key: Key
    entry: DesiredItem

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Creates the socket, or the panel with its toggle, and stores its key."""
        live = InterfaceKeys.of(keyed.interface.tree, identity)

        def created() -> Outcome[InterfaceItem]:
            interface = interface_of(live.tree)
            refused = partial(Fault.of, HostReason.REFUSED, interface)

            def make_socket(
                name: str, *, description: str = "", in_out: Literal["INPUT", "OUTPUT"] = "INPUT", socket_type: str = "DEFAULT", parent: bpy.types.NodeTreeInterfacePanel | None = None
            ) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
                try:
                    return Ok(interface.new_socket(name, description=description, in_out=in_out, socket_type=socket_type, parent=parent))  # ty: ignore[invalid-argument-type]
                except (TypeError, RuntimeError) as error:
                    return Error(refused(error))

            def toggled(panel: bpy.types.NodeTreeInterfacePanel, *, value: bool) -> Outcome[None]:
                return make_socket(panel.name, socket_type=rna_definition(bpy.types.NodeSocketBool).identifier, parent=panel).bind(
                    lambda socket: accumulated((written(socket, ("is_panel_toggle",), value=True), written(socket, ("default_value",), value))).map(lambda _: None)
                )

            match self.entry:
                case InterfacePanel() as panel:
                    return (
                        catch(interface.new_panel, exception=TypeError)(panel.title, description=panel.description, default_closed=panel.closed)
                        .map_error(refused)
                        .bind(lambda built: accumulated(toggled(built, value=value) for value in panel.toggle.to_list()).map(lambda _: built))
                    )
                case socket, side:
                    return make_socket(socket.title, description=socket.description, in_out=side, socket_type=rna_definition(socket.base).identifier)

        return created().map(lambda declared: live.store({**live.stored, self.key: declared.identifier}))


class Placed(msgspec.Struct, frozen=True, kw_only=True):
    """Socket type to write and place to move an item to, ahead of node writes reading the sockets they give."""

    key: Key
    kind: Option[type[bpy.types.NodeSocket]] = NOTHING
    place: Option[tuple[Option[Key], int]] = NOTHING

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Retypes the item, reading it again under its refined class, then moves it under its panel."""

        def moved(live: InterfaceKeys, parent: Option[Key], position: int) -> Outcome[None]:
            return joined(
                lambda item, panel: catch(interface_of(live.tree).move_to_parent, exception=TypeError)(item, panel, position).map_error(partial(Fault.of, HostReason.REFUSED, interface_of(live.tree))),
                live.item(self.key, bpy.types.NodeTreeInterfaceItem),
                parent.map(lambda key: live.item(key, bpy.types.NodeTreeInterfacePanel)).default_value(Ok(None)),
            )

        retyped = self.kind.map(
            lambda kind: (
                InterfaceKeys
                .of(keyed.interface.tree, identity)
                .item(self.key, bpy.types.NodeTreeInterfaceItem)
                .bind(lambda held: written(held, ("socket_type",), rna_definition(base_socket(kind)).identifier))
            )
        )
        return retyped.default_value(Ok(None)).bind(lambda _: self.place.map(lambda place: moved(InterfaceKeys.of(keyed.interface.tree, identity), *place)).default_value(Ok(None)))


class Restated(msgspec.Struct, frozen=True, kw_only=True):
    """Item parts to write once sockets hold their values."""

    key: Key
    name: Option[str] = NOTHING
    description: Option[str] = NOTHING
    closed: Option[bool] = NOTHING
    toggle: Option[bool] = NOTHING
    members: Mapping[RnaPath, Value] = MappingProxyType({})

    def applied(self, keyed: OwnedNodes, identity: Identity) -> Outcome[None]:
        """Writes name, description, panel state, toggle default, and socket members, re-reading after each RNA-refining property (`dimensions`, `subtype`, `min_value`, `max_value`)."""
        refinements: tuple[RnaPath, ...] = (("dimensions",), ("subtype",), ("min_value",), ("max_value",))
        members = {path: value for path, value in self.members.items() if path not in refinements}

        def item() -> Outcome[bpy.types.NodeTreeInterfaceItem]:
            return InterfaceKeys.of(keyed.interface.tree, identity).item(self.key, bpy.types.NodeTreeInterfaceItem)

        def rest(held: bpy.types.NodeTreeInterfaceItem) -> Outcome[None]:
            return accumulated((
                *(written(held, ("name",), name) for name in self.name.to_list()),
                *(written(held, ("description",), text) for text in self.description.to_list()),
                *(written(held, ("default_closed",), closed) for closed in self.closed.to_list()),
                *(written(toggle, ("default_value",), value) for value in self.toggle.to_list() for toggle in InterfaceKeys.toggle(held).to_list()),
                assigned(held, members),
            )).map(lambda _: None)

        return reduce(
            lambda ready, path: ready.bind(lambda _: item().bind(lambda held: written(held, path, self.members[path])).map(lambda _: None)),
            (path for path in refinements if path in self.members),
            Ok(None),
        ).bind(lambda _: item().bind(rest))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["Declared", "Placed", "Restated", "Withdrawn"]
