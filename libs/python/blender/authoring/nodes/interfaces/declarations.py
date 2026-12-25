"""Group interface declarations with ordered sockets and panels."""

from collections.abc import Callable, Iterator, Mapping
import inspect
from typing import Literal, Self

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec.structs

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.records import item_key, parts
from rasm.nodes.interfaces.stock import resolve_stocks
from rasm.records.faults import Outcome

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

    def walked(self, parent: Option[Key] = NOTHING) -> Iterator[tuple[Key, DesiredItem, Option[Key], int]]:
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

    def addressed(self) -> Iterator[tuple[tuple[Side, Key], DesiredItem, Key | None]]:
        """Walks interface items under the side and key that tell a panel, an input and an output of one key apart, each with its parent's key."""
        return (((item[1] if isinstance(item, tuple) else "PANEL", key), item, parent.to_optional()) for key, item, parent, _ in self.walked())

    def socket_items(self, side: Literal["INPUT", "OUTPUT"] | None = None, /) -> Iterator[Socket]:
        """Yields socket declarations in Blender order across nested panels."""
        return (item[0] for _, item, _, _ in self.walked() if isinstance(item, tuple) and side in {None, item[1]})

    def resolved(self) -> Outcome[Self]:
        """Resolves stock inputs at the host boundary with native defaults and bounds."""
        stocks = tuple(dict.fromkeys(stock for socket in self.socket_items() for stock in socket.stock.to_list()))
        return resolve_stocks(stocks).map(lambda specs: mapped_interface(self, lambda socket: socket.resolved(specs), lambda panel: panel)) if stocks else Ok(self)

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
    def of(
        cls,
        key: Key,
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
        held = mapped_interface(
            source if isinstance(source, Interface) else record_interface(source, annotation),
            lambda socket: msgspec.structs.replace(socket, key=item_key(key, socket.key), name=socket.title),
            lambda panel: msgspec.structs.replace(panel, key=item_key(key, panel.key), name=panel.title),
        )
        documented = "" if isinstance(source, Interface | tuple) else inspect.cleandoc(type(source).__doc__ or "")
        return cls(
            key=key, name=name, description=documented if description is None else description, closed=closed, toggle=toggle, outputs=held.outputs, inputs=held.inputs, panels=held.panels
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
        return self._held(path, lambda item: item[0] if isinstance(item, tuple) else None)

    def panel(self, *path: object) -> "InterfacePanel":
        """Returns the panel at a key path under the panel, raising `LookupError` when absent."""
        return self._held(path, lambda item: item if isinstance(item, InterfacePanel) else None)

    def _held[T](self, path: tuple[object, ...], kind: Callable[[DesiredItem], T | None], /) -> T:
        wanted = item_key(self.key, *path)
        match next((found for key, item, _, _ in self.walked() if key == wanted and (found := kind(item)) is not None), None):
            case None:
                raise LookupError(f"{wanted} names no such item under {self.key}")
            case found:
                return found


# --- [OPERATIONS] -----------------------------------------------------------------------


def record_interface(record: msgspec.Struct | tuple[object, ...], annotation: object = None, /) -> Interface:
    """Builds a socket from each control of a record or tuple, and a panel from each part holding controls of its own."""
    held = parts(record, annotation)
    panels = (InterfacePanel.of(part.name, part.value, annotation=part.annotation) for part in held if part.socket.is_none() and isinstance(part.value, msgspec.Struct | tuple))
    return Interface(inputs=tuple(socket for part in held for socket in part.socket.to_list()), panels=tuple(panel for panel in panels if panel.inputs or panel.panels))


def mapped_interface[I: Interface](interface: I, socket: Callable[[Socket], Socket], panel: Callable[[InterfacePanel], InterfacePanel], /) -> I:
    """Transforms sockets and panels bottom up, preserving root type and every other field."""
    panels = tuple(panel(mapped_interface(child, socket, panel)) for child in interface.panels)
    return msgspec.structs.replace(interface, outputs=tuple(map(socket, interface.outputs)), inputs=tuple(map(socket, interface.inputs)), panels=panels)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DesiredItem", "Interface", "InterfacePanel", "Side", "record_interface"]
