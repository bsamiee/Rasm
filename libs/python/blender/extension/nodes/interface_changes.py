"""Native edits to the managed items of a node tree interface."""

from collections import Counter
from collections.abc import Iterable
from contextlib import ExitStack
from functools import partial
from typing import Literal

import bpy
from expression import Error, Ok

from rasm.records.faults import Fault, Outcome

from ..data.lifecycle.identity import Key
from ..data.rna.descriptors import Value, written
from ..data.rna.paths import rna_definition, RnaPath, Struct
from ..errors import HostReason
from .addressing import InterfaceItem, InterfaceKeys
from .interface import DesiredItem, Interface, InterfacePanel, Socket
from .sockets import interface_of


class InterfaceEdit:
    """Native interface items retained by key, with removals deferred until the graph is ready."""

    def __init__(self, keys: InterfaceKeys, desired: Interface | None, rollback: ExitStack, /) -> None:
        """Keep compatible items and their stable identifiers through a tree edit."""
        self.keys = keys
        self.interface = interface_of(keys.tree)
        self.rows = tuple(desired.walked()) if desired is not None else ()
        self.items = keys.kept({key: entry for key, entry, _, _ in self.rows}) if desired is not None else keys.resolved
        self.rollback = rollback
        retained = frozenset(self.items.values())
        self.obsolete = [item for item in reversed(tuple(keys.resolved.values())) if item not in retained]
        self.refused = partial(Fault.of, HostReason.REFUSED, self.interface)

    def _socket(
        self, name: str, kind: type[bpy.types.NodeSocket], /, *, description: str = "", side: Literal["INPUT", "OUTPUT"] = "INPUT", parent: bpy.types.NodeTreeInterfacePanel | None = None
    ) -> bpy.types.NodeTreeInterfaceSocket:
        socket = self.interface.new_socket(name, description=description, in_out=side, socket_type=rna_definition(kind).identifier, parent=parent)  # ty: ignore[invalid-argument-type]
        self.rollback.callback(self.interface.remove, socket)
        return socket

    def _added(self, entry: DesiredItem, parent: bpy.types.NodeTreeInterfacePanel, /) -> InterfaceItem:
        match entry:
            case InterfacePanel():
                panel = self.interface.new_panel(entry.title, description=entry.description, default_closed=entry.closed)
                self.rollback.callback(self.interface.remove, panel)
                return panel
            case socket, side:
                return self._socket(socket.title, socket.base, description=socket.description, side=side, parent=parent)

    def _parent(self, key: Key | None, /) -> bpy.types.NodeTreeInterfacePanel:
        match self.items.get(key) if key is not None else None:
            case bpy.types.NodeTreeInterfacePanel() as panel:
                return panel
            case _:
                return self.interface.root_panel

    def _move(self, item: InterfaceItem, parent: bpy.types.NodeTreeInterfacePanel, position: int, /) -> bool:
        previous, index = item.parent, item.position
        if (previous, index) == (parent, position):
            return False
        self.interface.move_to_parent(item, parent, position)
        self.rollback.callback(self.interface.move_to_parent, item, previous, index)
        return True

    def _write(self, item: InterfaceItem, path: RnaPath, /, *, value: Value) -> Outcome[bool]:
        def hold(prior: Value | Struct) -> None:
            self.rollback.callback(lambda: written(item.type_recast(), path, prior))

        return written(item.type_recast(), path, value).map(lambda prior: prior.map(hold).is_some())

    def _refine(self, key: Key, item: InterfaceItem, entry: DesiredItem, /) -> Outcome[bool]:
        match entry, item:
            case InterfacePanel(toggle=toggle), bpy.types.NodeTreeInterfacePanel() as panel:
                existing = InterfaceKeys.toggle(panel)
                match toggle.is_some(), existing.to_optional():
                    case True, None:
                        declared_toggle = self._socket(panel.name, bpy.types.NodeSocketBool, parent=panel)
                        return self._write(declared_toggle, ("is_panel_toggle",), value=True)
                    case False, bpy.types.NodeTreeInterfaceSocket() as old_toggle:
                        self.obsolete.insert(0, old_toggle)
                        return Ok(False)
                    case _:
                        return Ok(False)
            case (Socket() as socket, _), bpy.types.NodeTreeInterfaceSocket() as held:
                dimensions = socket.members
                return self._write_members(
                    held, ((("socket_type",), rna_definition(socket.base).identifier), *((path, dimensions[path]) for path in (("dimensions",), ("subtype",)) if path in dimensions))
                )
            case _:
                raise TypeError(key, entry, item)

    def prepare(self) -> Outcome[bool]:
        """Creates and places needed items before nodes resolve their ports."""
        original = self.keys.stored
        changed = False
        try:
            for key, entry, parent_key, _ in self.rows:
                parent = self._parent(parent_key.to_optional())
                if key not in self.items:
                    self.items[key] = self._added(entry, parent)
                    changed = True
                item = self.items[key]
                if item.parent != parent:
                    changed |= self._move(item, parent, len(parent.interface_items))
                match self._refine(key, item, entry):
                    case Ok(wrote):
                        changed |= wrote
                    case Error(faults):
                        return Error(faults)

            counts = {panel: Counter(map(_rank, panel.interface_items)) for panel in dict.fromkeys(self._parent(parent.to_optional()) for _, _, parent, _ in self.rows)}
            positions: Counter[tuple[bpy.types.NodeTreeInterfacePanel, int]] = Counter()
            for key, _, parent_key, _ in self.rows:
                item = self.items[key]
                parent = self._parent(parent_key.to_optional())
                rank = _rank(item)
                position = sum(count for band, count in counts[parent].items() if band < rank) + positions[parent, rank]
                changed |= self._move(item, parent, position)
                positions[parent, rank] += 1

            stored = {key: item.identifier for key, item in self.items.items()}
            if stored != original:
                self.rollback.callback(self.keys.store, original)
                self.keys.store(stored)
                changed = True
        except (RuntimeError, TypeError, ValueError, ReferenceError) as error:
            return Error(self.refused(error))
        return Ok(changed)

    def _write_members(self, item: InterfaceItem, members: Iterable[tuple[RnaPath, Value]], /) -> Outcome[bool]:
        changed = False
        for path, value in members:
            match self._write(item, path, value=value):
                case Ok(wrote):
                    changed |= wrote
                case Error(faults):
                    return Error(faults)
        return Ok(changed)

    def restate(self) -> Outcome[bool]:
        """Sets editor controls after links supply the possible choices of menu sockets."""
        changed = False
        for key, entry, _, _ in self.rows:
            held = self.items[key]
            match entry:
                case InterfacePanel():
                    members: dict[RnaPath, Value] = {("name",): entry.title, ("description",): entry.description, ("default_closed",): entry.closed}
                    toggle = ((socket, value) for value in entry.toggle.to_list() for socket in InterfaceKeys.toggle(held).to_list())
                case socket, _:
                    members = {("name",): socket.title, ("description",): socket.description, **{path: value for path, value in socket.members.items() if path not in {("dimensions",), ("subtype",)}}}
                    toggle = ()
            match self._write_members(held, members.items()):
                case Ok(wrote):
                    changed |= wrote
                case Error(faults):
                    return Error(faults)
            for socket, value in toggle:
                match self._write(socket, ("default_value",), value=value):
                    case Ok(wrote):
                        changed |= wrote
                    case Error(faults):
                        return Error(faults)
        return Ok(changed)

    def prune(self) -> None:
        """Retires managed items after all fallible graph changes finish."""
        for item in self.obsolete:
            for toggle in InterfaceKeys.toggle(item).to_list():
                self.interface.remove(toggle)
            self.interface.remove(item)


def _rank(item: bpy.types.NodeTreeInterfaceItem, /) -> int:
    match item:
        case bpy.types.NodeTreeInterfaceSocket(is_panel_toggle=True):
            return 0
        case bpy.types.NodeTreeInterfaceSocket(in_out="OUTPUT"):
            return 1
        case bpy.types.NodeTreeInterfaceSocket():
            return 2
        case _:
            return 3


__all__ = ["InterfaceEdit"]
