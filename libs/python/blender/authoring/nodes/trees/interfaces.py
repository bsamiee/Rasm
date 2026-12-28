"""Edits that bring the interface of a live tree to a declaration, with a user's own items beside it."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
from typing import Final

import bpy
from expression import Error, Ok
import msgspec

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.declarations import applied_changes, DeclaredItem, native_defaults, restated, Side, withdrawn, writable_members
from rasm.nodes.trees.keys import InterfaceItem, KeyedTree
from rasm.nodes.trees.links import interface_of
from rasm.records.faults import accumulated, completed, Fault, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.iterables import grouped
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

RESET_BY_TYPE: Final = frozenset({"default_value", "dimensions", "max_value", "min_value", "subtype"})

# --- [TYPES] ----------------------------------------------------------------------------


class InterfaceEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Edited interface: its items as declared, the writes its links allow, and the items to remove once every graph write succeeded."""

    interface: bpy.types.NodeTreeInterface
    items: tuple[DeclaredItem, ...]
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


def edited_interface(keys: KeyedTree, desired: Interface, rollback: ExitStack, watch_users: Callable[[], None], /) -> Outcome[InterfaceEdit]:
    """Keeps, adds and states the declared items beside a user's own, before any node socket is addressed, and orders them where the declaration orders them another way. A key that is the identifier of a live item takes that item over."""
    interface, before = interface_of(keys.tree), {item.address: item for item in keys.declared.items}
    rows = tuple(_items(desired))
    wanted = frozenset(item.address for item, _ in rows)
    held = {address: item for address, item in keys.standing.items() if address in wanted} | keys.resolved
    foreign = frozenset(address for address in held if address not in before and ("PANEL", address[1]) in wanted)
    retiring = frozenset(held[address] for address in held.keys() - wanted - foreign)
    adding = not wanted <= held.keys()
    ordered = not adding and [(item.address, item.parent) for item, _ in rows] == [(item.address, item.parent) for item in keys.declared.items]

    def panel(item: DeclaredItem, /) -> bpy.types.NodeTreeInterfacePanel:
        match held.get(item.address):
            case bpy.types.NodeTreeInterfacePanel() as live:
                return live
            case _:
                added = interface.new_panel(str(item.members["name"]))
                rollback.callback(interface.remove, added)
                return added

    def edit(panels: Mapping[Identifier | None, bpy.types.NodeTreeInterfacePanel], sockets: tuple[InterfaceItem, ...], /) -> Outcome[InterfaceEdit]:
        ports = iter(sockets)
        live = tuple((item, control, panels[item.key] if item.side == "PANEL" else next(ports)) for item, control in rows)
        pending = tuple((native, _pending(native, before.get(item.address), item) if item.address in held else item.members, item) for item, _, native in live)

        def steps() -> Iterator[Outcome[bool]]:
            for native, members, item in pending:
                if item.address in held or item.side == "PANEL":
                    yield _stated(rollback, watch_users, native, {path: value for path, value in members.items() if not _waits(item, path)})
            for item, control, native in live:
                if control is not None and item.address in held and (item.address not in before or before[item.address].drawn != item.drawn):
                    yield _drawn(control, native, rollback)
            for parent, ours in grouped((item.parent, native) for item, _, native in (() if ordered else live)).items():
                order = sorted((*ours, *(item for item in panels[parent].interface_items if item not in ours)), key=_rank)
                yield from (Ok(_moved(interface, item, panels[parent], position, rollback)) for position, item in enumerate(order) if item in ours)

        late = ((native, {path: value for path, value in members.items() if _waits(item, path)}) for native, members, item in pending)
        waiting = tuple(partial(_stated, rollback, watch_users, native, members) for native, members in late if members)
        items = tuple(msgspec.structs.replace(item, identifier=native.identifier) for item, _, native in live)
        return applied_changes(steps()).map(lambda changed: InterfaceEdit(interface=interface, items=items, waiting=waiting, retiring=retiring, changed=changed or adding or bool(retiring)))

    try:
        if adding:
            watch_users()
        panels: dict[Identifier | None, bpy.types.NodeTreeInterfacePanel] = {None: interface.root_panel, **{item.key: panel(item) for item, _ in rows if item.side == "PANEL"}}
        ports = ((item, control) for item, control in rows if item.side != "PANEL")
        sockets = (Ok(held[item.address]) if item.address in held else _entered(keys.tree, item, control, panels[item.parent], rollback) for item, control in ports)
        return completed(sockets).bind(partial(edit, panels))
    except (RuntimeError, TypeError, ValueError, ReferenceError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, interface, error))


def _items(desired: Interface, /) -> Iterator[tuple[DeclaredItem, EditorSettings | None]]:
    """Reads an interface in Blender order, a panel's checkbox as a port within it, each beside the curve or ramp it holds."""

    def port(side: Side, key: Identifier, parent: Identifier | None, socket: Socket, /) -> tuple[DeclaredItem, EditorSettings | None]:
        members: dict[str, Value] = {"socket_type": rna_definition(socket.base).identifier, "name": socket.title, "description": socket.description, **socket.members}
        return DeclaredItem(side=side, key=key, parent=parent, members=members, drawn=None if socket.control is None else socket.control.stamp), socket.control

    for key, entry, parent in desired.walked():
        match entry:
            case InterfacePanel(title=title, checkbox=checkbox) as panel:
                yield DeclaredItem(side="PANEL", key=key, parent=parent, members={"name": title, "description": panel.description, "default_closed": panel.closed}), None
                yield from (port("TOGGLE", key, key, gate) for gate in (checkbox,) if gate is not None)
            case socket, side:
                yield port(side, key, parent, socket)


def _waits(item: DeclaredItem, path: str, /) -> bool:
    """Whether a member waits for the links of the tree: a menu has no choices before them, and a checkbox takes its place once its panel holds no draft of it."""
    return path == "is_panel_toggle" or (path == "default_value" and item.members["socket_type"] == bpy.types.NodeSocketMenu.__name__)


def _entered(tree: bpy.types.NodeTree, item: DeclaredItem, control: EditorSettings | None, parent: bpy.types.NodeTreeInterfacePanel, rollback: ExitStack, /) -> Outcome[InterfaceItem]:
    """Adds a socket, a tree in use getting a copy of a finished draft, as every group node and modifier copies the first native form once."""
    interface = interface_of(tree)
    with ExitStack() as scope:
        draft = interface.new_socket(str(item.members["name"]), in_out="OUTPUT" if item.side == "OUTPUT" else "INPUT", parent=parent)
        scope.callback(interface.remove, draft)
        written = _written(draft, {path: value for path, value in item.members.items() if not _waits(item, path)})
        finished = written.bind(lambda _: Ok(None) if control is None else _drawn(control, draft, scope).map(lambda _: None))
        return (
            remove_on_exit(rollback, interface.remove, finished.bind(lambda _: typed(bpy.types.NodeTreeInterfaceSocket, tree, interface.copy(draft))))
            if tree.users
            else commit(finished.map(lambda _: draft), scope, rollback)
        )


def _drawn(control: EditorSettings, live: InterfaceItem, rollback: ExitStack, /) -> Outcome[bool]:
    """Draws a curve or ramp in a socket and writes its description again, as Blender copies what a new user starts from when a socket changes, and points drawn in one are no such change."""
    native = live.type_recast()
    return control.drawn(partial(Ok, native), rollback).bind(lambda changed: bpy_call(native, setattr, native, "description", native.description).map(lambda _: changed))


def _pending(live: InterfaceItem, before: DeclaredItem | None, item: DeclaredItem, /) -> Mapping[str, Value]:
    """Members to write: what a declaration changes, and Blender's default of what it no longer states. The socket type goes first where it changes, or where a value or limit goes back, as it resets them all."""
    native, said, members = live.type_recast(), {} if before is None else before.members, item.members
    dropped, kind = withdrawn(native, said, members), members.get("socket_type")
    defaults = native_defaults(native, (path for path in dropped if path not in RESET_BY_TYPE))
    if kind is not None and (kind != said.get("socket_type", getattr(native, "socket_type", None)) or not RESET_BY_TYPE.isdisjoint(dropped)):
        return {"socket_type": kind, **defaults, **members}
    return {**defaults, **{path: value for path, value in restated(native, said, members).items() if path != "socket_type"}}


def _stated(rollback: ExitStack, watch_users: Callable[[], None], live: InterfaceItem, members: Mapping[str, Value], /) -> Outcome[bool]:
    """Writes members where any differs. A rollback puts back every member, as a new socket type resets them."""
    native = live.type_recast()
    if "socket_type" not in members and not differing(native, members):
        return Ok(False)
    watch_users()
    held = writable_members(native)
    rollback.callback(_written, live, {**{path: held[path] for path in ("socket_type",) if path in held}, "name": live.name, **held})
    return _written(live, members)


def _written(live: InterfaceItem, members: Mapping[str, Value], /) -> Outcome[bool]:
    """Writes members in order through the class each write leaves the item with, a socket type even where it is the same, a refused one leaving the rest to follow."""
    return accumulated(bpy_call(live, setattr, live, path, value).map(bool) if path == "socket_type" else write(live.type_recast(), {path: value}).map(bool) for path, value in members.items()).map(
        any
    )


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
