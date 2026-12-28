"""Menu Switch items and the choices they name."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial
import inspect
from typing import get_args, override, Self, TypeAliasType, TypeIs

import bpy
from expression import Option, option
import msgspec

from rasm.datablocks.rna.enums import DescribedEnum
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.nodes.interfaces.items import DeclaredItems, Item, ItemCollection, NodeItems
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.trees.sockets import socket_at
from rasm.nodes.trees.writes import written_member
from rasm.records.faults import combined, Outcome, typed
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

type Choice = Enum | type[msgspec.Struct]


class MenuItem(Item, frozen=True, kw_only=True):
    """Menu Switch item."""

    description: str = ""

    @classmethod
    def of(cls, choice: "MenuItem | Choice", /) -> "MenuItem":
        """Builds the item a choice selects, an item standing for itself.

        Returns:
            A case class under its class name in words and its docstring. An enum member that holds one
            goes by that class, and any other by its own name in words, with the description a
            `DescribedEnum` states beside its value.
        """
        match choice:
            case MenuItem():
                return choice
            case Enum(value=type() as case) if issubclass(case, msgspec.Struct):
                return cls.of(case)
            case DescribedEnum(name=name, description=description):
                return cls(name=bpy.path.display_name(name.lower()), description=description)
            case Enum(name=name):
                return cls(name=bpy.path.display_name(name.lower()))
            case _:
                return cls(name=label(choice.__name__), description=option.of_optional(choice.__doc__).map(inspect.cleandoc).default_value(""))

    @override
    def members(self, definition: bpy.types.Struct, /) -> Mapping[RnaPath, Value]:
        return {("description",): self.description}

    @staticmethod
    def member[C: Choice](choices: Iterable[C], name: str, /) -> Option[C]:
        """Returns the enum member or case class whose item `of` names `name`, the inverse of `of` over an enum class or a union alias's `get_args(alias.__value__)`."""
        return option.of_optional(next((choice for choice in choices if MenuItem.of(choice).name == name), None))


class MenuItems(DeclaredItems, frozen=True, kw_only=True):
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
    def declared(self) -> tuple[tuple[ItemCollection, tuple[MenuItem, ...]], ...]:
        return ((ItemCollection.MENU, self.items),)

    @property
    @override
    def outputs(self) -> Mapping[str | int, tuple[type[bpy.types.NodeSocket], StructureType]]:
        gate: tuple[type[bpy.types.NodeSocket], StructureType] = (bpy.types.NodeSocketBool, "AUTO")
        return {address: gate for index, item in enumerate(self.items, 1) for address in (index, item.name, ItemCollection.MENU.address(item))}

    def _choice(self, live: bpy.types.Node, namespace: str, /) -> Outcome[tuple[bpy.types.NodeSocketMenu, Value]]:
        """Reads the menu socket beside the native item name it should hold."""

        def named(menu: bpy.types.NodeSocketMenu, collections: tuple[tuple[NodeItems, tuple[Item, ...]], ...], /) -> tuple[bpy.types.NodeSocketMenu, Value]:
            names = tuple(name for native, _ in collections for name in native.names)
            match self.selected:
                case None:
                    return menu, menu.default_value if menu.default_value in names else next(iter(names), menu.default_value)
                case MenuItem(name=name):
                    return menu, {item.name: native for native, item in zip(names, self.items)}.get(name, name)

        return combined(socket_at(live.inputs, "Menu").bind(partial(typed, bpy.types.NodeSocketMenu, live)), self.collections(live, namespace)).map(named)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        entries = super().holds(live, namespace)
        return entries if self.selected is None else combined(entries, self._choice(live, namespace)).map(lambda held, choice: held and not differing(choice[0], {("default_value",): choice[1]}))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        def chosen(choice: tuple[bpy.types.NodeSocketMenu, Value], /) -> Outcome[bool]:
            return written_member(rollback, partial(socket_at, live.inputs, "Menu"), ("default_value",), choice[1])

        return super().apply(live, namespace, scope, rollback).bind(lambda _: self._choice(live, namespace)).bind(chosen).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def is_choice(value: object, /) -> TypeIs[MenuItem | Choice]:
    """Whether a value names one menu item, as an item, an enum member or a case class."""
    return isinstance(value, MenuItem | Enum) or (isinstance(value, type) and issubclass(value, msgspec.Struct))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Choice", "MenuItem", "MenuItems"]
