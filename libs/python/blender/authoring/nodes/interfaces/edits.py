"""Apply ordered native node tree interfaces."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
from types import MappingProxyType

import bpy
from expression import Error, Ok, Some
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, written
from rasm.nodes.graphs.content import Edited
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.keys import Address, InterfaceItem, InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import interface_of
from rasm.nodes.trees.writes import applied_changes, remembered, writable_members
from rasm.records.faults import accumulated, completed, Fault, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.mappings import grouped
from rasm.records.transactions import commit, remove_on_exit

# --- [TYPES] ----------------------------------------------------------------------------


class InterfaceRow(msgspec.Struct, frozen=True, kw_only=True):
    """Native members one declared panel, port or panel toggle takes, those needing the tree's links kept apart."""

    address: Address
    parent: Identifier | None
    members: Mapping[RnaPath, Value]
    linked: Mapping[RnaPath, Value] = MappingProxyType({})
    control: Edited | None = None

    @classmethod
    def of(cls, desired: Interface, /) -> Iterator["InterfaceRow"]:
        """Reads an interface in Blender order, a panel's toggle as a port within it."""
        for address, entry, parent in desired.addressed():
            match entry:
                case InterfacePanel(key=key, title=title, toggle=toggle):
                    yield cls(address=address, parent=parent, members={("name",): title, ("description",): entry.description, ("default_closed",): entry.closed})
                    gates = (Socket(key=key, kind=bpy.types.NodeSocketBool, name=title, default_value=value, is_panel_toggle=True) for value in toggle.to_list())
                    yield from (cls.port(("TOGGLE", key), key, gate) for gate in gates)
                case socket, _:
                    yield cls.port(address, parent, socket)

    @classmethod
    def port(cls, address: Address, parent: Identifier | None, socket: Socket, /) -> "InterfaceRow":
        """States a socket. A menu takes its default once links give it choices, a toggle its place once its panel holds no draft of it."""
        late = {("is_panel_toggle",), *((("default_value",),) if socket.base is bpy.types.NodeSocketMenu else ())}
        held = {("socket_type",): rna_definition(socket.base).identifier, ("name",): socket.title, ("description",): socket.description, **socket.members}
        members, linked = ({path: value for path, value in held.items() if (path in late) is waits} for waits in (False, True))
        return cls(address=address, parent=parent, members=members, linked=linked, control=socket.control)


class InterfaceEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Edited interface, with the writes its links allow and the items to remove once every graph write succeeded."""

    interface: bpy.types.NodeTreeInterface
    waiting: tuple[Callable[[], Outcome[bool]], ...]
    retiring: frozenset[InterfaceItem]
    changed: bool

    def restate(self) -> Outcome[bool]:
        """Writes the members that waited for links."""
        return applied_changes(write() for write in self.waiting)

    def prune(self) -> None:
        """Removes retired ports before their panels."""
        for item in sorted(self.retiring, key=lambda item: item.index, reverse=True):
            self.interface.remove(item)


# --- [OPERATIONS] -----------------------------------------------------------------------


def edited_interface(keys: InterfaceKeys, desired: Interface, rollback: ExitStack, watch_users: Callable[[], None], /) -> Outcome[InterfaceEdit]:
    """Keeps, adds, states and orders the declared items beside a user's own, before any node socket is addressed."""
    interface, held, rows = interface_of(keys.tree), keys.resolved, tuple(InterfaceRow.of(desired))
    ports = tuple(row for row in rows if row.address[0] != "PANEL")
    wanted = frozenset(row.address for row in rows)
    foreign = frozenset(address for address in held if address not in keys.stored and ("PANEL", address[1]) in wanted)
    retiring = frozenset(held[address] for address in held.keys() - wanted - foreign)
    state = partial(_stated, rollback, watch_users)

    def panel(row: InterfaceRow, /) -> bpy.types.NodeTreeInterfacePanel:
        match held.get(row.address):
            case bpy.types.NodeTreeInterfacePanel() as live:
                return live
            case _:
                added = interface.new_panel(str(row.members["name",]))
                rollback.callback(interface.remove, added)
                return added

    def edit(panels: Mapping[Identifier | None, bpy.types.NodeTreeInterfacePanel], sockets: tuple[InterfaceItem, ...], /) -> Outcome[InterfaceEdit]:
        items: dict[Address, InterfaceItem] = {row.address: panels[row.address[1]] for row in rows if row.address[0] == "PANEL"} | dict(zip((row.address for row in ports), sockets, strict=True))

        def steps() -> Iterator[Outcome[bool]]:
            yield from (state(items[row.address], row.members) for row in rows)
            for row in ports:
                live, control = items[row.address], row.control
                if control is not None and row.address in held and keys.drawn.get(live.identifier) != control.stamp:
                    yield control.drawn(partial(Ok, live.type_recast()), rollback)
            for name, ours in grouped((row.parent, items[row.address]) for row in rows).items():
                order = sorted((*ours, *(item for item in panels[name].interface_items if item not in ours)), key=_rank)
                yield from (Ok(_moved(interface, item, panels[name], position, rollback)) for position, item in enumerate(order) if item in ours)
            stored = tuple((row.address, items[row.address].identifier, None if row.control is None else row.control.stamp) for row in rows)
            yield remembered(keys.tree, keys.slot, stored, rollback)
            yield Ok(bool(retiring))

        waiting = tuple(partial(state, items[row.address], row.linked) for row in ports if row.linked)
        return applied_changes(steps()).map(lambda changed: InterfaceEdit(interface=interface, waiting=waiting, retiring=retiring, changed=changed))

    try:
        panels: dict[Identifier | None, bpy.types.NodeTreeInterfacePanel] = {None: interface.root_panel, **{row.address[1]: panel(row) for row in rows if row.address[0] == "PANEL"}}
        return completed(Ok(held[row.address]) if row.address in held else _entered(keys.tree, row, panels[row.parent], rollback) for row in ports).bind(partial(edit, panels))
    except (RuntimeError, TypeError, ValueError, ReferenceError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, interface, error))


def _entered(tree: bpy.types.NodeTree, row: InterfaceRow, parent: bpy.types.NodeTreeInterfacePanel, rollback: ExitStack, /) -> Outcome[InterfaceItem]:
    """Adds a socket, a tree in use getting a copy of a finished draft, as every group node and modifier copies the first native form once."""
    interface = interface_of(tree)
    with ExitStack() as scope:
        draft = interface.new_socket(str(row.members["name",]), in_out="OUTPUT" if row.address[0] == "OUTPUT" else "INPUT", parent=parent)
        scope.callback(interface.remove, draft)
        finished = _written(draft, row.members).bind(lambda _: Ok(None) if row.control is None else row.control.drawn(partial(Ok, draft.type_recast()), scope).map(lambda _: None))
        return (
            remove_on_exit(rollback, interface.remove, finished.bind(lambda _: typed(bpy.types.NodeTreeInterfaceSocket, tree, interface.copy(draft))))
            if tree.users
            else commit(finished.map(lambda _: draft), scope, Some(rollback))
        )


def _stated(rollback: ExitStack, watch_users: Callable[[], None], live: InterfaceItem, members: Mapping[RnaPath, Value], /) -> Outcome[bool]:
    """Writes members that differ. A rollback puts back every member, as a new socket type resets them."""
    native = live.type_recast()
    if not differing(native, members):
        return Ok(False)
    watch_users()
    rollback.callback(_written, live, {("name",): live.name, **writable_members(native)})
    return _written(live, members)


def _written(live: InterfaceItem, members: Mapping[RnaPath, Value], /) -> Outcome[bool]:
    """Writes members in order through the class each write leaves the item with, a refused one leaving the rest to follow."""
    return accumulated(written(live.type_recast(), path, value) for path, value in members.items()).map(lambda priors: any(prior.is_some() for prior in priors))


def _moved(interface: bpy.types.NodeTreeInterface, item: bpy.types.NodeTreeInterfaceItem, parent: bpy.types.NodeTreeInterfacePanel, position: int, rollback: ExitStack, /) -> bool:
    previous = (item.parent, item.position)

    def place(target: bpy.types.NodeTreeInterfacePanel | None, at: int, /) -> None:
        interface.move_to_parent(item, target, at + int(item.parent == target and item.position < at))

    if previous == (parent, position):
        return False
    place(parent, position)
    rollback.callback(place, *previous)
    return (item.parent, item.position) != previous


def _rank(item: bpy.types.NodeTreeInterfaceItem, /) -> int:
    match item:
        case bpy.types.NodeTreeInterfaceSocket(is_panel_toggle=True):
            return 0
        case bpy.types.NodeTreeInterfaceSocket(in_out=side):
            return 1 if side == "OUTPUT" else 2
        case _:
            return 3


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
