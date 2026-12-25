"""Apply ordered native node tree interfaces."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import reduce
from itertools import groupby
from typing import Literal

import bpy
from expression import Error, Nothing, Ok, option, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.blocks import retained, tracked
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna_definition, RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, written
from rasm.nodes.graphs.content import Edited
from rasm.nodes.interfaces.declarations import DesiredItem, Interface, InterfacePanel, Side
from rasm.nodes.interfaces.keys import InterfaceItem, InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import interface_of
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import accumulated, completed, Fault, Outcome, typed

# --- [VALUES] ---------------------------------------------------------------------------

_SHAPE: tuple[RnaPath, ...] = (("dimensions",), ("subtype",), ("structure_type",), ("closure_type",))

# --- [TYPES] ----------------------------------------------------------------------------


class InterfaceEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Live items beside their declarations, and the items to remove once every graph write succeeded."""

    keys: InterfaceKeys
    rows: tuple[tuple[DesiredItem, InterfaceItem], ...]
    retiring: frozenset[InterfaceItem]
    rollback: ExitStack
    changed: bool

    def restate(self) -> Outcome[bool]:
        """Sets controls after links establish any menu choices."""

        def steps(entry: DesiredItem, live: InterfaceItem, /) -> Iterator[Outcome[bool]]:
            match entry:
                case InterfacePanel():
                    yield _stated(live, {("name",): entry.title, ("description",): entry.description, ("default_closed",): entry.closed}, self.rollback)
                    yield from (_stated(toggle, {("default_value",): value}, self.rollback) for value in entry.toggle.to_list() for toggle in InterfaceKeys.toggle(live).to_list())
                case socket, _:
                    yield _stated(live, {("name",): socket.title, ("description",): socket.description, **{path: value for path, value in socket.members.items() if path not in _SHAPE}}, self.rollback)
                    yield from (self._drawn(live, control) for control in option.of_optional(socket.control).to_list())

        return applied_changes(step for entry, live in self.rows for step in steps(entry, live))

    def _drawn(self, live: InterfaceItem, control: Edited, /) -> Outcome[bool]:
        """Draws a curve or ramp whose declaration changed since it was last drawn."""
        tree, slot, identifier = self.keys.tree, f"{self.keys.slot}_controls", str(live.identifier)
        held = dict(tree.get(slot, {}))
        if held.get(identifier) == control.stamp:
            return Ok(False)

        def remember(_: None) -> bool:
            self.rollback.callback(tree.__setitem__, slot, held)
            tree[slot] = {**held, identifier: control.stamp}
            return True

        return control.drawn(live.type_recast(), self.rollback).map(remember)

    def prune(self) -> None:
        """Removes retired ports before their panels."""
        seq.iter(interface_of(self.keys.tree).remove)(sorted(self.retiring, key=lambda item: item.index, reverse=True))


# --- [OPERATIONS] -----------------------------------------------------------------------


def edited_interface(keys: InterfaceKeys, desired: Interface, rollback: ExitStack, watch_users: Callable[[], None], /) -> Outcome[InterfaceEdit]:
    """Keeps, adds and orders the declared items beside a user's own, before any node socket is addressed."""
    interface, rows, held = interface_of(keys.tree), tuple(desired.addressed()), keys.resolved
    wanted = {address: entry for address, entry, _ in rows}
    gated = {address for address, entry in wanted.items() if isinstance(entry, InterfacePanel) and entry.toggle.is_some()}
    dropped = (toggle for address, item in held.items() if address not in gated for toggle in InterfaceKeys.toggle(item).to_list())
    retiring = frozenset((*(item for address, item in held.items() if address not in wanted), *dropped))

    def within(items: Mapping[tuple[Side, Key], InterfaceItem], parent: Key | None, /) -> bpy.types.NodeTreeInterfacePanel:
        panel = None if parent is None else items.get(("PANEL", parent))
        return panel if isinstance(panel, bpy.types.NodeTreeInterfacePanel) else interface.root_panel

    def placed(items: Outcome[dict[tuple[Side, Key], InterfaceItem]], row: tuple[tuple[Side, Key], DesiredItem, Key | None], /) -> Outcome[dict[tuple[Side, Key], InterfaceItem]]:
        address, entry, parent = row

        def added(present: Mapping[tuple[Side, Key], InterfaceItem], /) -> Outcome[InterfaceItem]:
            match entry:
                case _ if address in held:
                    return Ok(held[address])
                case InterfacePanel():
                    return tracked(rollback, interface.remove, Ok(interface.new_panel(entry.title, description=entry.description, default_closed=entry.closed)))
                case socket, side:
                    return _entered(keys.tree, socket, side, within(present, parent), rollback)

        return items.bind(lambda present: added(present).map(lambda item: {**present, address: item}))

    def steps(items: Mapping[tuple[Side, Key], InterfaceItem], /) -> Iterator[Outcome[bool]]:
        yield from (_refined(keys.tree, items[address], entry, rollback, watch_users) for address, entry in wanted.items())
        for name, members in groupby(sorted(rows, key=lambda row: row[2] or ""), key=lambda row: row[2]):
            parent, ours = within(items, name), tuple(items[address] for address, _, _ in members)
            order = sorted((*ours, *(item for item in parent.interface_items if item not in ours)), key=_rank)
            yield from (Ok(_moved(interface, item, parent, position, rollback)) for position, item in enumerate(order) if item in ours)
        stored = {address: item.identifier for address, item in items.items()}
        if stored != keys.stored:
            rollback.callback(keys.store, keys.stored)
            keys.store(stored)
            yield Ok(True)

    def edit(items: Mapping[tuple[Side, Key], InterfaceItem], /) -> Outcome[InterfaceEdit]:
        pairs = tuple((entry, items[address]) for address, entry in wanted.items())
        return applied_changes(steps(items)).map(lambda changed: InterfaceEdit(keys=keys, rows=pairs, retiring=retiring, rollback=rollback, changed=changed or bool(retiring)))

    try:
        return reduce(placed, rows, Ok({})).bind(edit)
    except (RuntimeError, TypeError, ValueError, ReferenceError) as error:
        return Error(Fault.of(HostReason.REFUSED, interface, error))


def _shape(socket: Socket, /) -> dict[RnaPath, Value]:
    members = socket.members
    return {("socket_type",): rna_definition(socket.base).identifier, **{path: members[path] for path in _SHAPE if path in members}}


def _entered(tree: bpy.types.NodeTree, socket: Socket, side: Literal["INPUT", "OUTPUT"], parent: bpy.types.NodeTreeInterfacePanel, rollback: ExitStack, /) -> Outcome[bpy.types.NodeTreeInterfaceSocket]:
    """Adds a socket whose first native form already holds its default, as every group node and modifier copies that form once.

    A tree in use gets a copy of a finished draft. Menus take their default after their links.
    """
    interface = interface_of(tree)
    unlinked = {("default_value",)} if socket.base is bpy.types.NodeSocketMenu else set()
    members = {path: value for path, value in {**_shape(socket), **socket.members}.items() if path not in unlinked}
    with ExitStack() as scope:
        draft = interface.new_socket(socket.title, description=socket.description, in_out=side, parent=parent)
        scope.callback(interface.remove, draft)
        finished = completed(written(draft.type_recast(), path, value) for path, value in members.items()).bind(
            lambda _: accumulated(control.drawn(draft.type_recast(), scope) for control in option.of_optional(socket.control).to_list())
        )
        return (
            tracked(rollback, interface.remove, finished.bind(lambda _: typed(bpy.types.NodeTreeInterfaceSocket, tree, interface.copy(draft))))
            if tree.users
            else retained(finished.map(lambda _: draft), scope, Some(rollback))
        )


def _refined(tree: bpy.types.NodeTree, live: InterfaceItem, entry: DesiredItem, rollback: ExitStack, watch_users: Callable[[], None], /) -> Outcome[bool]:
    """Gives a kept panel its toggle and a kept socket its native type."""
    match entry:
        case InterfacePanel(toggle=toggle):
            match toggle, InterfaceKeys.toggle(live):
                case Some(some=value), Nothing() if isinstance(live, bpy.types.NodeTreeInterfacePanel):
                    gate = Socket(key=entry.key, kind=bpy.types.NodeSocketBool, name=live.name, default_value=value)
                    return _entered(tree, gate, "INPUT", live, rollback).bind(lambda socket: _stated(socket, {("is_panel_toggle",): True}, rollback))
                case Nothing(), Some(some=gate):
                    return _stated(gate, {("is_panel_toggle",): False}, rollback)
                case _:
                    return Ok(False)
        case socket, _:
            members, native = _shape(socket), live.type_recast()
            if not differing(native, members):
                return Ok(False)
            watch_users()
            paths = (*_SHAPE, ("min_value",), ("max_value",), ("default_input",), ("default_value",))
            previous = {path: descriptor.live(owner) for path in paths for owner, descriptor in Descriptor.located(native, path).to_option().to_list()}
            rollback.callback(lambda: accumulated(written(live.type_recast(), path, value) for path, value in previous.items()))
            return _stated(live, members, rollback)


def _stated(live: InterfaceItem, members: Mapping[RnaPath, Value], rollback: ExitStack, /) -> Outcome[bool]:
    """Writes members through the class each write leaves the item with."""
    return applied_changes(written_member(rollback, lambda: Ok(live.type_recast()), path, value) for path, value in members.items())


def _moved(interface: bpy.types.NodeTreeInterface, item: InterfaceItem, parent: bpy.types.NodeTreeInterfacePanel, position: int, rollback: ExitStack, /) -> bool:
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
