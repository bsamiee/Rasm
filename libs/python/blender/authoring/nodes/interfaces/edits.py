"""Apply ordered native node tree interfaces."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import groupby

import bpy
from expression import Error, Ok

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna_definition, RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, written
from rasm.nodes.interfaces.declarations import DesiredItem, Interface, InterfacePanel
from rasm.nodes.interfaces.keys import InterfaceItem, InterfaceKeys
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import interface_of
from rasm.nodes.trees.writes import applied_changes, written_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_SHAPE: tuple[RnaPath, ...] = (("dimensions",), ("subtype",), ("structure_type",), ("closure_type",))

# --- [TYPES] ----------------------------------------------------------------------------


class InterfaceEdit:
    """Matches interface items by key and delays removal until graph writes succeed."""

    def __init__(self, keys: InterfaceKeys, desired: Interface, rollback: ExitStack, watch_users: Callable[[], None], /) -> None:
        """Resolve retained ports against the existing interface before editing it."""
        self.keys = keys
        self.interface = interface_of(keys.tree)
        self.rows = tuple((key, entry, parent.to_optional()) for key, entry, parent, _ in desired.addressed())
        self.items = keys.kept({key: entry for key, entry, _ in self.rows})
        self.obsolete = set(keys.resolved.values()) - set(self.items.values())
        self.rollback = rollback
        self.watch_users = watch_users

    @property
    def retiring(self) -> set[InterfaceItem]:
        """All items to remove, including toggles of retired panels."""
        return self.obsolete | {toggle for item in self.obsolete for toggle in InterfaceKeys.toggle(item).to_list()}

    def prepare(self) -> Outcome[bool]:
        """Reconciles the ports before any node sockets are addressed."""

        def realized() -> Iterator[Outcome[bool]]:
            for key, entry, parent_key in self.rows:
                parent = self._parent(parent_key)
                if key not in self.items:
                    self.items[key] = self._add(entry, parent)
                    yield Ok(True)
                item = self.items[key]
                if item.parent != parent:
                    yield Ok(self._move(item, parent, len(parent.interface_items)))
                yield self._refine(item, entry)

            def parent_key(row: tuple[Key, DesiredItem, Key | None]) -> str:
                return row[2] or ""

            for _, rows in groupby(sorted(self.rows, key=parent_key), key=parent_key):
                entries = tuple(rows)
                parent = self._parent(entries[0][2])
                desired = tuple(self.items[key] for key, _, _ in entries)
                kept = frozenset(desired)
                current = tuple(item for item in parent.interface_items if item not in kept)
                for position, item in enumerate(sorted((*desired, *current), key=_rank)):
                    if item in kept:
                        yield Ok(self._move(item, parent, position))

            stored = {key: item.identifier for key, item in self.items.items()}
            if stored != self.keys.stored:
                has_slot = self.keys.tree.get(self.keys.slot) is not None
                restore = partial(self.keys.store, self.keys.stored) if has_slot else partial(self.keys.tree.__delitem__, self.keys.slot)
                self.keys.store(stored)
                self.rollback.callback(restore)
                yield Ok(True)

        try:
            return applied_changes(realized())
        except (RuntimeError, TypeError, ValueError, ReferenceError) as error:
            return Error(Fault.of(HostReason.REFUSED, self.interface, error))

    def _add(self, entry: DesiredItem, parent: bpy.types.NodeTreeInterfacePanel, /) -> InterfaceItem:
        match entry:
            case InterfacePanel():
                item = self.interface.new_panel(entry.title, description=entry.description, default_closed=entry.closed)
            case socket, side:
                item = self.interface.new_socket(socket.title, description=socket.description, in_out=side, parent=parent)
        self.rollback.callback(self.interface.remove, item)
        return item

    def _parent(self, key: Key | None, /) -> bpy.types.NodeTreeInterfacePanel:
        item = self.items.get(key) if key is not None else None
        return item if isinstance(item, bpy.types.NodeTreeInterfacePanel) else self.interface.root_panel

    def _refine(self, item: InterfaceItem, entry: DesiredItem, /) -> Outcome[bool]:
        match entry, item:
            case InterfacePanel(toggle=toggle), bpy.types.NodeTreeInterfacePanel():
                live = InterfaceKeys.toggle(item).to_optional()
                match toggle.is_some(), live:
                    case True, None:
                        socket = self.interface.new_socket(item.name, parent=item)
                        self.rollback.callback(self.interface.remove, socket)
                        return self._write(socket, {("socket_type",): rna_definition(bpy.types.NodeSocketBool).identifier, ("is_panel_toggle",): True})
                    case False, bpy.types.NodeTreeInterfaceSocket():
                        self.obsolete.add(live)
                        return self._write(live, {("is_panel_toggle",): False})
                    case _:
                        return Ok(False)
            case (Socket() as socket, _), bpy.types.NodeTreeInterfaceSocket():
                members = socket.members
                return self._shape(item, {("socket_type",): rna_definition(socket.base).identifier, **{path: members[path] for path in _SHAPE if path in members}})
            case _:
                return Error(Fault.of(Reason.INVALID, item.name, member="interface item kind"))

    def _shape(self, item: InterfaceItem, members: Mapping[RnaPath, Value], /) -> Outcome[bool]:
        live = item.type_recast()
        if not differing(live, members):
            return Ok(False)
        if item.identifier in self.keys.stored.values():
            self.watch_users()
        paths = (*_SHAPE, ("min_value",), ("max_value",), ("default_input",), ("default_value",))
        previous = {path: descriptor.live(owner) for path in paths for owner, descriptor in Descriptor.located(live, path).to_option().to_list()}

        self.rollback.callback(lambda: accumulated(written(item.type_recast(), path, value) for path, value in previous.items()))
        return self._write(item, members)

    def _write(self, item: InterfaceItem, members: Mapping[RnaPath, Value], /) -> Outcome[bool]:
        return applied_changes(written_member(self.rollback, lambda: Ok(item.type_recast()), path, value) for path, value in members.items())

    def _move(self, item: bpy.types.NodeTreeInterfaceItem, parent: bpy.types.NodeTreeInterfacePanel, position: int, /) -> bool:
        previous = (item.parent, item.position)
        if previous == (parent, position):
            return False
        self._place(item, parent, position)
        self.rollback.callback(self._place, item, *previous)
        return (item.parent, item.position) != previous

    def _place(self, item: bpy.types.NodeTreeInterfaceItem, parent: bpy.types.NodeTreeInterfacePanel | None, position: int, /) -> None:
        self.interface.move_to_parent(item, parent, position + int(item.parent == parent and item.position < position))

    def restate(self) -> Outcome[bool]:
        """Sets controls after links establish any menu choices."""

        def members(key: Key, entry: DesiredItem, /) -> Iterator[Outcome[bool]]:
            held = self.items[key]
            match entry:
                case InterfacePanel():
                    yield self._write(held, {("name",): entry.title, ("description",): entry.description, ("default_closed",): entry.closed})
                    for value in entry.toggle.to_list():
                        for socket in InterfaceKeys.toggle(held).to_list():
                            yield self._write(socket, {("default_value",): value})
                case socket, _:
                    yield self._write(held, {("name",): socket.title, ("description",): socket.description, **{path: value for path, value in socket.members.items() if path not in _SHAPE}})

        return applied_changes(step for key, entry, _ in self.rows for step in members(key, entry))

    def prune(self) -> None:
        """Removes obsolete ports before their panels."""
        for item in sorted(self.retiring, key=lambda item: item.index, reverse=True):
            self.interface.remove(item)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _rank(item: bpy.types.NodeTreeInterfaceItem, /) -> int:
    if isinstance(item, bpy.types.NodeTreeInterfaceSocket):
        return (1 + int(item.in_out == "INPUT")) * int(not item.is_panel_toggle)
    return 3


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
