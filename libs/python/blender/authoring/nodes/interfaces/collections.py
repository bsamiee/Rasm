"""Match, add, rename and order the items of a native collection."""

from collections import defaultdict, deque
from collections.abc import Callable, Collection, Hashable, Iterable, Iterator, Mapping
from contextlib import ExitStack
from itertools import count
from types import MappingProxyType
from typing import Protocol

import bpy
from expression import Error
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.records.faults import accumulated, Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type NativeItem = bpy.types.RepeatItem | bpy.types.NodeGeometryCaptureAttributeItem | bpy.types.NodeEnumItem


class Item(msgspec.Struct, frozen=True, kw_only=True):
    """Declared entry of a node's item collection."""

    name: str

    @property
    def address(self) -> str:
        """Key a graph reaches the item's sockets under."""
        return self.name

    @property
    def arguments(self) -> tuple[str, ...]:
        """Arguments the collection takes before the name of a new item."""
        return ()

    def members(self, _definition: bpy.types.Struct, /) -> Mapping[RnaPath, Value]:
        """Values of the native item its definition describes."""
        return MappingProxyType({})


class Binding(msgspec.Struct, frozen=True, array_like=True):
    """Address a native item serves, with the name it asked for and the name Blender gave it."""

    identifier: str
    address: str
    request: str
    name: str


class NativeItems(Protocol):
    """Item collection of a node, its sockets following every edit."""

    def __len__(self) -> int: ...

    def __iter__(self) -> Iterator[NativeItem]: ...

    def __getitem__(self, index: int, /) -> NativeItem: ...

    def new(self, *arguments: str) -> NativeItem: ...

    def remove(self, item: NativeItem, /) -> None: ...

    def move(self, from_index: int, to_index: int, /) -> None: ...


class NodeItems(msgspec.Struct, frozen=True, kw_only=True):
    """Items of one node, found again by the socket identifiers that outlive renames, retypes and moves."""

    node: bpy.types.Node
    slot: str
    items: NativeItems
    definition: bpy.types.Struct
    identifiers: Callable[[], tuple[str, ...]]

    @property
    def stored(self) -> tuple[Binding, ...] | None:
        """Bindings of the last write, absent on a node no write has reached."""
        held = self.node.get(self.slot)
        return None if held is None else msgspec.json.decode(held, type=tuple[Binding, ...])

    def bound(self, wanted: tuple[Item, ...], /) -> tuple[Binding, ...]:
        """Bindings the leading native items form with the declared ones."""
        return tuple(Binding(identifier, item.address, item.name, native.name) for identifier, native, item in zip(self.identifiers(), self.items, wanted))

    def holds(self, wanted: tuple[Item, ...], /) -> bool:
        """Whether the declared items lead the collection, whatever a user added behind them."""
        return len(self.items) >= len(wanted) and self.stored == self.bound(wanted) and not any(differing(native, item.members(self.definition)) for native, item in zip(self.items, wanted))

    def write(self, wanted: tuple[Item, ...], rollback: ExitStack, /) -> Outcome[None]:
        """Keeps each declared item's sockets, adopts or adds the missing ones and drops those no declaration asks for, leaving a user's own items last."""
        stored = self.stored
        bindings = {binding.identifier: binding for binding in stored or ()}
        try:
            live = tuple(zip(self.identifiers(), (native.name for native in self.items), strict=True))
            served = matched_items(((bindings[identifier].address, identifier) for identifier, _ in live if identifier in bindings), (item.address for item in wanted))
            strangers = tuple((name, identifier) for identifier, name in live if identifier not in bindings)
            adopted = iter(matched_items(strangers, (item.name for item, held in zip(wanted, served, strict=True) if held is None)))
            claimed = tuple(next(adopted) if held is None else held for held in served)
            foreign = tuple(identifier for _, identifier in strangers if stored is not None and identifier not in claimed)
            occupied = {*(name for _, name in live), *(item.name for item in wanted)}
            temporary = (name for index in count() if (name := f"_{index}") not in occupied)

            def discard(dropped: Collection[str], /) -> None:
                positions = tuple(index for index, identifier in enumerate(self.identifiers()) if identifier in dropped)
                seq.iter(lambda index: self.items.remove(self.items[index]))(reversed(positions))

            def add(item: Item, /) -> str:
                self.items.new(*item.arguments, next(temporary))
                identifier = self.identifiers()[-1]
                rollback.callback(discard, (identifier,))
                return identifier

            discard({identifier for identifier, _ in live} - {*claimed, *foreign})
            placed = tuple(add(item) if held is None else held for item, held in zip(wanted, claimed, strict=True))
            ordered_items(self.identifiers(), (*placed, *foreign), self.items.move)

            renamed = tuple(
                (native, item.name)
                for native, item, identifier in zip(self.items, wanted, placed)
                if native.name != item.name and ((held := bindings.get(identifier)) is None or (held.request, held.name) != (item.name, native.name))
            )
            taken = frozenset(name for _, name in renamed)
            seq.iter(lambda native: setattr(native, "name", next(temporary)))(native for native, _ in renamed if native.name in taken)
            seq.iter(lambda row: setattr(row[0], "name", row[1]))(renamed)
            return accumulated(assigned(native, differing(native, item.members(self.definition))) for native, item in zip(self.items, wanted)).map(
                lambda _: self.node.__setitem__(self.slot, msgspec.json.encode(self.bound(wanted)))
            )
        except (LookupError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, self.node, error, member=self.definition.identifier))


# --- [OPERATIONS] -----------------------------------------------------------------------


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

    seq.iter(move)((current.index(identifier), index) for index, identifier in enumerate(desired) if current[index] != identifier)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ordered_items"]
