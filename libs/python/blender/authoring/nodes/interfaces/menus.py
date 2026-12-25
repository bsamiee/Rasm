"""Menu Switch items and the choices they name."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
import inspect
from typing import get_args, override, Self, TypeAliasType

import bpy
from expression import Option, option
import msgspec

from rasm.datablocks.rna.enums import titled
from rasm.datablocks.rna.paths import RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, written
from rasm.nodes.interfaces.collections import Item
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.interfaces.zones import VariableItems, ZoneSection
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Choice = Enum | type[msgspec.Struct]


class MenuItem(Item, frozen=True, kw_only=True):
    """Menu Switch item."""

    description: str = ""

    @classmethod
    def of(cls, choice: Choice, /) -> Self:
        """Builds the item an enum member or union case class selects, a member named by its name in words, a case by its class name in `titled` words and described by its own docstring."""
        match choice:
            case Enum(name=name):
                return cls(name=bpy.path.display_name(name.lower()))
            case _:
                return cls(name=titled(choice), description=option.of_optional(choice.__doc__).map(inspect.cleandoc).default_value(""))

    @override
    def members(self, _definition: bpy.types.Struct, /) -> Mapping[RnaPath, Value]:
        return {("description",): self.description}

    @staticmethod
    def member[C: Choice](choices: Iterable[C], name: str, /) -> Option[C]:
        """Returns the enum member or case class whose item `of` names `name`, the inverse of `of` over an enum class or a union alias's `get_args(alias.__value__)`."""
        return option.of_optional(next((choice for choice in choices if MenuItem.of(choice).name == name), None))


class MenuItems(VariableItems, frozen=True, kw_only=True):
    """Ordered Menu Switch items, the content a Menu Switch node holds, an absent selection keeping a native one that names an item and taking the first item otherwise."""

    items: tuple[MenuItem, ...]
    selected: MenuItem | None = None

    @classmethod
    def of(cls, source: bpy.types.EnumProperty | Iterable[Choice] | TypeAliasType, /) -> Self:
        """Builds items from the RNA enum the menu matches, from enum members or case classes, or from a union alias's cases, each item named and described as `MenuItem.of` states it."""
        match source:
            case bpy.types.EnumProperty(enum_items=items):
                return cls(items=tuple(MenuItem(name=item.name, description=item.description) for item in items))
            case TypeAliasType():
                return cls.of(get_args(source.__value__))
            case _:
                return cls(items=tuple(map(MenuItem.of, source)))

    @property
    @override
    def declared(self) -> tuple[tuple[ZoneSection, tuple[MenuItem, ...]], ...]:
        return ((ZoneSection.MENU, self.items),)

    def _menu(self, live: bpy.types.Node, /) -> Outcome[tuple[Struct, Value]]:
        """Reads the menu socket beside the native item name it should hold."""

        def chosen(menu: bpy.types.NodeSocket) -> tuple[Struct, Value]:
            names = tuple(entry.name for entry in getattr(live, ZoneSection.MENU.value))
            held = getattr(menu, "default_value", None)
            match self.selected:
                case None:
                    return menu, held if held in names else next(iter(names), held)
                case item:
                    return menu, dict(zip(self.items, names)).get(item, item.name)

        return socket_at(live.inputs, "Menu").map(chosen)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        entries = super().holds(live, namespace)
        return entries if self.selected is None else entries.bind(lambda held: self._menu(live).map(lambda pair: held and not differing(pair[0], {("default_value",): pair[1]})))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return super().apply(live, namespace, scope, rollback).bind(lambda _: self._menu(live)).bind(lambda pair: written(pair[0], ("default_value",), pair[1])).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Choice", "MenuItem", "MenuItems"]
