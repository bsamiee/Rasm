"""Group interface declarations with ordered sockets and panels."""

from collections.abc import Callable, Iterator, Mapping
import inspect
from typing import Literal, Self

import bpy
from expression import identity, NOTHING, Ok, Option, Some
import msgspec.structs

from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import meaning, Socket, value_types
from rasm.nodes.interfaces.records import item_key, Part, parts
from rasm.nodes.interfaces.stock import resolve_stocks
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type Side = Literal["INPUT", "OUTPUT", "PANEL"]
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

    def walked(self, parent: Option[Identifier] = NOTHING) -> Iterator[tuple[Identifier, DesiredItem, Option[Identifier], int]]:
        """Walks interface items in preorder, yielding key, item, parent key, and position after any panel toggle."""
        items: tuple[DesiredItem, ...] = (*((socket, "OUTPUT") for socket in self.outputs), *((socket, "INPUT") for socket in self.inputs), *self.panels)
        first = int(isinstance(self, InterfacePanel) and self.toggle.is_some())
        for position, item in enumerate(items, first):
            match item:
                case InterfacePanel(key=key):
                    yield key, item, parent, position
                    yield from item.walked(Some(key))
                case socket, _:
                    yield socket.key, item, parent, position

    def addressed(self) -> Iterator[tuple[tuple[Side, Identifier], DesiredItem, Identifier | None]]:
        """Walks interface items under the side and key that tell a panel, an input and an output of one key apart, each with its parent's key."""
        return ((("PANEL" if isinstance(item, InterfacePanel) else item[1], key), item, parent.to_optional()) for key, item, parent, _ in self.walked())

    def socket_items(self, side: Literal["INPUT", "OUTPUT"] | None = None, /) -> Iterator[Socket]:
        """Yields socket declarations in Blender order across nested panels."""
        return (item[0] for _, item, _, _ in self.walked() if not isinstance(item, InterfacePanel) and side in {None, item[1]})

    def resolved(self) -> Outcome[Self]:
        """Resolves stock inputs at the host boundary with native defaults and bounds."""
        stocks = tuple(dict.fromkeys(stock for socket in self.socket_items() for stock in socket.stock.to_list()))
        return resolve_stocks(stocks).map(lambda specs: self.mapped(lambda socket: socket.resolved(specs))) if stocks else Ok(self)

    def defaulted(self, values: Mapping[Identifier, Value], /) -> Self:
        """Returns the interface with the default of each socket at any depth `values` keys replaced."""
        return self.mapped(lambda held: msgspec.structs.replace(held, default_value=values[held.key]) if held.key in values else held)

    def mapped(self, socket: Callable[[Socket], Socket], panel: Callable[["InterfacePanel"], "InterfacePanel"] = identity) -> Self:
        """Transforms sockets and panels bottom up, preserving root type and every other field."""
        panels = tuple(panel(child.mapped(socket, panel)) for child in self.panels)
        return msgspec.structs.replace(self, outputs=tuple(map(socket, self.outputs)), inputs=tuple(map(socket, self.inputs)), panels=panels)


class InterfacePanel(Interface, frozen=True, kw_only=True):
    """Interface panel with optional toggle, titled by its key unless named."""

    key: Identifier
    name: str | None = None
    description: str = ""
    closed: bool = False
    toggle: Option[bool] = NOTHING

    @classmethod
    def of(
        cls,
        key: Identifier,
        source: Interface | msgspec.Struct | tuple[object, ...],
        /,
        *,
        name: str | None = None,
        description: str | None = None,
        closed: bool = False,
        toggle: Option[bool] = NOTHING,
        annotation: object = None,
    ) -> Self:
        """Builds the panel at `key` holding an interface's items or the controls of a record or tuple of records, prefixing every item key by `key`."""
        held = (source if isinstance(source, Interface) else record_interface(source, annotation)).mapped(
            lambda socket: msgspec.structs.replace(socket, key=item_key(key, socket.key), name=socket.title),
            lambda panel: msgspec.structs.replace(panel, key=item_key(key, panel.key), name=panel.title),
        )
        documented = "" if isinstance(source, Interface | tuple) else inspect.cleandoc(type(source).__doc__ or "")
        stated = meaning(value_types(annotation)[0][1]) or documented if description is None else description
        return cls(key=key, name=name, description=stated, closed=closed, toggle=toggle, outputs=held.outputs, inputs=held.inputs, panels=held.panels)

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
        return {held.key: held for held in reversed(tuple(self.socket_items()))}[item_key(self.key, *path)]

    def panel(self, *path: object) -> "InterfacePanel":
        """Returns the panel at a key path under the panel, raising `LookupError` when absent."""
        return {key: held for key, held, _, _ in self.walked() if isinstance(held, InterfacePanel)}[item_key(self.key, *path)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def record_interface(record: msgspec.Struct | tuple[object, ...], annotation: object = None, /) -> Interface:
    """Builds a socket from each control of a record or tuple, and a panel from each part holding controls of its own."""
    return shown(parts(record, annotation))


def shown(held: tuple[Part, ...], /) -> Interface:
    """Builds the interface of named parts, leaving out those without a control."""
    panels = (InterfacePanel.of(part.name, part.value, annotation=part.annotation) for part in held if part.socket.is_none() and isinstance(part.value, msgspec.Struct | tuple))
    return Interface(inputs=tuple(socket for part in held for socket in part.socket.to_list()), panels=tuple(panel for panel in panels if panel.inputs or panel.panels))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesiredItem", "Interface", "InterfacePanel", "Side", "record_interface"]
