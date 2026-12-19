"""Ordered native socket items and Menu Switch choices."""

from collections import defaultdict, deque
from collections.abc import Callable, Hashable, Iterable, Mapping
from enum import Enum
from functools import partial
import inspect
from itertools import chain, islice
from typing import ClassVar, get_args, override, Self, TypeAliasType

import bpy
from expression import Error, Ok, Option, option, try_downcast
from expression.collections import seq
import msgspec.structs

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import differing, written
from ..data.rna.enums import titled
from ..errors import HostReason
from .content import ItemContent

# --- [TYPES] --------------------------------------------------------------------------------

type Choice = Enum | type[msgspec.Struct]

# --- [MODELS] -------------------------------------------------------------------------------


class MenuItem(msgspec.Struct, frozen=True, kw_only=True):
    """Menu Switch item."""

    name: str
    description: str = ""

    @classmethod
    def of(cls, choice: Choice, /) -> Self:
        """Builds the item an enum member or union case class selects, a member named by its name in words, a case by its class name in `titled` words and described by its own docstring."""
        match choice:
            case Enum(name=name):
                return cls(name=bpy.path.display_name(name.lower()))
            case _:
                return cls(name=titled(choice), description=option.of_optional(choice.__doc__).map(inspect.cleandoc).default_value(""))

    @staticmethod
    def member[C: Choice](choices: Iterable[C], name: str, /) -> Option[C]:
        """Returns the enum member or case class whose item `of` names `name`, the inverse of `of` over an enum class or a union alias's `get_args(alias.__value__)`."""
        return option.of_optional(next((choice for choice in choices if MenuItem.of(choice).name == name), None))


class MenuItems(ItemContent, frozen=True, kw_only=True):
    """Ordered Menu Switch items, the content a Menu Switch node holds, an absent selection keeping a native one that names an item and taking the first item otherwise."""

    items: tuple[MenuItem, ...]
    selected: MenuItem | None = None
    slot: ClassVar[Key] = "menu_items"

    @staticmethod
    def bound(live: bpy.types.GeometryNodeMenuSwitch, identity: Identity, /) -> tuple[Mapping[str, Mapping[str, str]], dict[str, bpy.types.NodeEnumItem], bpy.types.NodeInputs, bpy.types.NodeOutputs]:
        """Stored names, native items, and socket collections."""
        bindings = msgspec.convert(live.get(identity.identifier(MenuItems.slot), {}), dict[str, dict[str, str]])
        match live:
            case bpy.types.GeometryNodeMenuSwitch(inputs=bpy.types.bpy_prop_collection() as inputs, outputs=bpy.types.bpy_prop_collection() as outputs):
                return bindings, {socket.identifier: item for item, socket in zip(live.enum_items, islice(outputs, 1, None))}, inputs, outputs
            case _:
                raise TypeError(live)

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

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def matched(switch: bpy.types.GeometryNodeMenuSwitch) -> bool:
            bindings, inventory, inputs, _ = self.bound(switch, identity)
            selection = None if self.selected is None else next((native.name for native, wanted in zip(inventory.values(), self.items) if wanted == self.selected), self.selected.name)
            return (
                len(inventory) == len(self.items)
                and tuple(bindings[identifier]["request"] for identifier in inventory if identifier in bindings) == tuple(item.name for item in self.items)
                and all(native.name == bindings[identifier]["name"] and native.description == wanted.description for (identifier, native), wanted in zip(inventory.items(), self.items))
                and (selection is None or not differing(inputs["Menu"], {("default_value",): selection}))
            )

        return menu_switch(live).map(matched)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        def written_switch(switch: bpy.types.GeometryNodeMenuSwitch) -> Outcome[None]:
            bindings, inventory, inputs, outputs = self.bound(switch, identity)
            matched = matched_items(((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), (item.name for item in self.items))
            retained_ids = frozenset(matched)
            names = {identifier: item.name for identifier, item in inventory.items()}
            selected = next((index for index, item in enumerate(self.items) if item == self.selected), None)
            refused = partial(Fault.of, HostReason.REFUSED, switch)

            def retain(wanted: MenuItem, retained: str | None, /) -> tuple[str, dict[str, str], Outcome[object]]:
                item = switch.enum_items[names[retained]] if retained is not None else switch.enum_items.new(wanted.name)
                match retained:
                    case str(held) if item.name != bindings[held]["name"]:
                        item.name = wanted.name
                    case _:
                        pass
                identifier = retained if retained is not None else outputs[len(switch.enum_items)].identifier
                return identifier, {"request": wanted.name, "name": item.name}, written(item, ("description",), wanted.description)

            def reordered() -> Outcome[tuple[dict[str, dict[str, str]], tuple[Outcome[object], ...]]]:
                try:
                    removed = tuple(index for index, identifier in enumerate(inventory) if identifier not in retained_ids)
                    seq.iter(lambda index: switch.enum_items.remove(switch.enum_items[index]))(reversed(removed))
                    rows = tuple(map(retain, self.items, matched))
                    kept = {identifier: row for identifier, row, _ in rows}
                    current = (*(identifier for identifier in inventory if identifier in kept), *(identifier for (identifier, _, _), retained in zip(rows, matched) if retained is None))
                    ordered_items(current, kept, switch.enum_items.move)
                    chosen = rows[selected][1]["name"] if selected is not None else self.selected.name if self.selected is not None else None
                    final_choice = (
                        next((item.name for item in switch.enum_items), None)
                        if chosen is None and all(differing(inputs["Menu"], {("default_value",): item.name}) for item in switch.enum_items)
                        else chosen
                    )
                    writes = (*(status for _, _, status in rows), *(written(inputs["Menu"], ("default_value",), name) for name in option.of_optional(final_choice).to_list()))
                    return Ok((kept, writes))
                except (RuntimeError, TypeError, ValueError) as error:
                    return Error(refused(error))

            def stored(kept: dict[str, dict[str, str]], writes: tuple[Outcome[object], ...]) -> Outcome[None]:
                try:
                    switch[identity.identifier(self.slot)] = kept
                except (KeyError, TypeError, ValueError) as error:
                    return accumulated((*writes, Error(refused(error)))).map(lambda _: None)
                return accumulated(writes).map(lambda _: None)

            return reordered().bind(lambda pair: stored(*pair))

        return menu_switch(live).bind(written_switch)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        match live:
            case bpy.types.GeometryNodeMenuSwitch() as switch:
                bindings, inventory, inputs, outputs = self.bound(switch, identity)
            case _:
                return dict[str, str]()
        fixed = {socket.identifier for socket in chain(inputs, outputs)}
        rows = tuple(
            (name, identifier)
            for name, identifier in chain(
                ((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), ((item.name, identifier) for identifier, item in inventory.items())
            )
            if name not in fixed
        )
        first = dict(reversed(rows))
        return {name: first[name] for name, _ in rows}

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        match live:
            case bpy.types.GeometryNodeMenuSwitch() as switch:
                bindings, inventory, inputs, outputs = self.bound(switch, identity)
            case _:
                return {False: dict[int, str](), True: dict[int, str]()}
        matched = matched_items(((bindings[identifier]["request"], identifier) for identifier in inventory if identifier in bindings), (item.name for item in self.items))
        return {
            output: {
                index: identifier
                for index, identifier in enumerate((
                    sockets[0].identifier,
                    *matched,
                    *(socket.identifier for socket in islice(sockets, 1, None) if socket.identifier not in inventory and socket.enabled),
                ))
                if identifier is not None
            }
            for output, sockets in ((False, inputs), (True, outputs))
        }


# --- [OPERATIONS] ---------------------------------------------------------------------------


def matched_items[K: Hashable, T](live: Iterable[tuple[K, T]], requests: Iterable[K], /) -> tuple[T | None, ...]:
    """Matches each request to the next live item with that key in native order."""
    available: defaultdict[K, deque[T]] = defaultdict(deque)
    seq.iter(lambda pair: available[pair[0]].append(pair[1]))(live)
    return tuple(candidates.popleft() if (candidates := available.get(request)) is not None and candidates else None for request in requests)


def ordered_items[K](live: Iterable[K], desired: Iterable[K], moved: Callable[[int, int], None]) -> None:
    """Moves native items into desired identifier order, retaining every item and its identifier."""
    current = list(live)

    def move(change: tuple[int, int], /) -> None:
        position, index = change
        moved(position, index)
        current.insert(index, current.pop(position))

    seq.iter(move)((position, index) for index, identifier in enumerate(desired) if (position := current.index(identifier)) != index)


def menu_switch(live: bpy.types.Node) -> Outcome[bpy.types.GeometryNodeMenuSwitch]:
    """Node as Menu Switch, else `absent` fault naming its items."""
    return option.of_optional(try_downcast(bpy.types.GeometryNodeMenuSwitch, live)).to_result_with(lambda: Fault.of(Reason.ABSENT, live, member="enum_items"))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["Choice", "MenuItem", "MenuItems", "matched_items", "ordered_items"]
