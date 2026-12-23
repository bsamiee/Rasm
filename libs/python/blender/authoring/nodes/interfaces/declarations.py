"""Group interface declarations with ordered sockets and panels."""

from collections import Counter
from collections.abc import Callable, Iterator, Mapping
import inspect
from typing import Literal, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec.structs

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key, nested_record, record_fields, Socketed
from rasm.nodes.interfaces.stock import resolve_stocks, StockInput, StockSpec
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type DesiredItem = tuple[Socket, Literal["INPUT", "OUTPUT"]] | InterfacePanel


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Group interface items in Blender order."""

    outputs: tuple[Socket, ...] = ()
    inputs: tuple[Socket, ...] = ()
    panels: tuple["InterfacePanel", ...] = ()

    @property
    def menu(self) -> MenuItems:
        """Menu items selecting one of the interface's panels, each under the panel's title and description."""
        return MenuItems(items=tuple(panel.item for panel in self.panels))

    def walked(self, parent: Option[Key] = NOTHING) -> Iterator[tuple[Key, DesiredItem, Option[Key], int]]:
        """Walks interface items in preorder, yielding key, item, parent key, and position after any panel toggle."""

        def rows(item: DesiredItem, position: int, /) -> Iterator[tuple[Key, DesiredItem, Option[Key], int]]:
            match item:
                case InterfacePanel(key=key):
                    yield key, item, parent, position
                    yield from item.walked(Some(key))
                case socket, _:
                    yield socket.key, item, parent, position

        items: tuple[DesiredItem, ...] = (*((socket, "OUTPUT") for socket in self.outputs), *((socket, "INPUT") for socket in self.inputs), *self.panels)
        first = int(self.toggle.is_some()) if isinstance(self, InterfacePanel) else 0
        yield from (row for position, item in enumerate(items, first) for row in rows(item, position))

    def addressed(self) -> Iterator[tuple[Key, DesiredItem, Option[Key], int]]:
        """Keep storage identities distinct for a panel, input and output sharing a display key."""
        rows = tuple(self.walked())
        repeated = {key for key, count in Counter(key for key, *_ in rows).items() if count > 1}
        panels = {key: address("PANEL", key) for key in repeated}

        def stored(key: Key, item: DesiredItem, /) -> Key:
            if key not in repeated:
                return key
            return panels[key] if isinstance(item, InterfacePanel) else address(item[1], key)

        return ((stored(key, item), item, parent.map(lambda panel: panels.get(panel, panel)), index) for key, item, parent, index in rows)

    def stocks(self) -> tuple[StockInput, ...]:
        """Collects every distinct `StockInput` declared at any depth in this interface."""
        return tuple(dict.fromkeys(stock for socket in self.socket_items() for stock in socket.stock.to_list()))

    def socket_items(self, side: Literal["INPUT", "OUTPUT"] | None = None, /) -> Iterator[Socket]:
        """Yields socket declarations in Blender order across nested panels."""
        return (entry[0] for _, entry, _, _ in self.walked() if not isinstance(entry, InterfacePanel) and (side is None or entry[1] == side))

    def resolved(self, *, stocks: dict[StockInput, StockSpec] | None = None) -> Outcome[Self]:
        """Resolves stock inputs at the host boundary with native defaults and bounds."""
        match self.stocks():
            case ():
                return Ok(self)
            case pending:
                return resolve_stocks(pending, stocks=stocks).map(lambda specs: mapped_interface(self, lambda socket: socket.resolved(specs), lambda panel: panel))

    def defaulted(self, values: Mapping[Key, Value], /) -> Self:
        """Returns the interface with the default of each socket at any depth `values` keys replaced."""
        return mapped_interface(self, lambda held: msgspec.structs.replace(held, default_value=values[held.key]) if held.key in values else held, lambda held: held)


class InterfacePanel(Interface, frozen=True, kw_only=True):
    """Interface panel with optional toggle, titled by its key unless named."""

    key: Key
    name: str | None = None
    description: str = ""
    closed: bool = False
    toggle: Option[bool] = NOTHING

    @classmethod
    def of(cls, key: Key, source: Interface | msgspec.Struct, /, *, name: str | None = None, description: str | None = None, closed: bool = False, toggle: Option[bool] = NOTHING) -> Self:
        """Builds the panel at `key` holding an interface's items or the interface derived from a record, prefixing every item key by `key`."""
        held, stated = (source, "") if isinstance(source, Interface) else (record_interface(source), option.of_optional(type(source).__doc__).map(inspect.cleandoc).default_value(""))
        prefixed = mapped_interface(
            held,
            lambda socket: msgspec.structs.replace(socket, key=item_key(key, socket.key), name=socket.title),
            lambda panel: msgspec.structs.replace(panel, key=item_key(key, panel.key), name=panel.title),
        )
        return cls(
            key=key, name=name, description=stated if description is None else description, closed=closed, toggle=toggle, outputs=prefixed.outputs, inputs=prefixed.inputs, panels=prefixed.panels
        )

    @property
    def title(self) -> str:
        """Stated name, else the key's display name."""
        return bpy.path.display_name(self.key) if self.name is None else self.name

    @property
    def item(self) -> MenuItem:
        """Menu item selecting the panel, under its title and description."""
        return MenuItem(name=self.title, description=self.description)

    def socket(self, *path: object) -> Socket:
        """Returns the socket at a key path under the panel, raising `LookupError` when absent."""
        match found_item(self, item_key(self.key, *path)):
            case Some((Socket() as found, _)):
                return found
            case _:
                raise LookupError(f"{item_key(self.key, *path)} names no socket under {self.key}")

    def panel(self, *path: object) -> "InterfacePanel":
        """Returns the panel at a key path under the panel, raising `LookupError` when absent."""
        match found_item(self, item_key(self.key, *path)):
            case Some(InterfacePanel() as found):
                return found
            case _:
                raise LookupError(f"{item_key(self.key, *path)} names no panel under {self.key}")


# --- [OPERATIONS] -----------------------------------------------------------------------


def record_interface(record: msgspec.Struct, /) -> Interface:
    """Builds sockets from record fields and panels from nested records."""

    def filled(owner: msgspec.Struct, path: tuple[str, ...], /) -> Interface:
        fields = record_fields(owner) if not isinstance(owner, Socketed) else ()
        nested = tuple((field.name, value, filled(value, (*path, field.name))) for field, value in fields if nested_record(value))
        sockets = (
            owner.sockets
            if isinstance(owner, Socketed)
            else tuple(socket for field, value in fields if not nested_record(value) for socket in Socket.of(field.name, field.type, getattr(owner, field.name)).to_list())
        )
        return Interface(
            inputs=tuple(msgspec.structs.replace(socket, key=item_key(*path, socket.key), name=socket.title) for socket in sockets) if path else sockets,
            panels=tuple(
                InterfacePanel(
                    key=item_key(*path, name), name=bpy.path.display_name(name) if path else None, description=inspect.cleandoc(type(value).__doc__ or ""), **msgspec.structs.asdict(interface)
                )
                for name, value, interface in nested
            ),
        )

    return filled(record, ())


def address(side: Literal["INPUT", "OUTPUT", "PANEL"], key: Key, /) -> Key:
    """Disambiguate panels and output sockets that share an input key."""
    return key if side == "INPUT" else f"{side}:{key}"


def logical(address: Key, /) -> Key:
    """Recover the local item key from its interface address."""
    return address.rpartition(":")[2]


def mapped_interface[I: Interface](interface: I, socket: Callable[[Socket], Socket], panel: Callable[[InterfacePanel], InterfacePanel], /) -> I:
    """Transforms sockets and panels bottom up, preserving root type and every other field."""
    panels = tuple(panel(mapped_interface(child, socket, panel)) for child in interface.panels)
    return msgspec.structs.replace(interface, outputs=tuple(map(socket, interface.outputs)), inputs=tuple(map(socket, interface.inputs)), panels=panels)


def found_item(panel: InterfacePanel, key: Key, /) -> Option[DesiredItem]:
    """Item the panel holds at `key` at any depth."""
    return option.of_optional(next((item for held, item, _, _ in panel.walked() if held == key), None))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesiredItem", "Interface", "InterfacePanel", "record_interface"]
