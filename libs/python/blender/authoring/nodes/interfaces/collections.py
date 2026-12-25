"""Match, add, rename and order the items of a native collection."""

from collections import defaultdict, deque
from collections.abc import Callable, Collection, Hashable, Iterable, Mapping
from contextlib import ExitStack
from types import MappingProxyType
from typing import Protocol, Self

import bpy
from expression import Error
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import identifier
from rasm.datablocks.rna.edits import assigned, restored
from rasm.datablocks.rna.paths import definition_at, rna_definition, RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.nodes.trees.writes import recalled, remembered, writable_members
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------

type NativeItem = bpy.types.RepeatItem | bpy.types.NodeGeometryCaptureAttributeItem | bpy.types.NodeEnumItem


class Item(msgspec.Struct, frozen=True):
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
    """Address a native item serves, with the name it asked for and the name Blender gave it. No address marks an item to prune."""

    identifier: str
    address: str | None = None
    request: str = ""
    name: str = ""


class NativeItems(Collection[NativeItem], Protocol):
    """Item collection of a node, whose sockets follow every edit."""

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

    @classmethod
    def of(cls, node: bpy.types.Node, member: str, namespace: str, identifiers: Callable[[], tuple[str, ...]], /) -> Outcome[Self]:
        """Finds a node's collection by member name, `identifiers` reading the socket of each item in order."""
        return (
            definition_at(rna_definition(node), (member, 0))
            .map(lambda definition: cls(node=node, slot=identifier(namespace, f"bound_{member}"), items=getattr(node, member), definition=definition, identifiers=identifiers))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, node, member=member))
        )

    @property
    def live(self) -> dict[str, NativeItem]:
        """Native items by socket identifier, read again after each edit that moves them in memory."""
        return dict(zip(self.identifiers(), self.items, strict=True))

    @property
    def names(self) -> tuple[str, ...]:
        """Names of the items `prune` keeps."""
        obsolete = {binding.identifier for binding in self.stored or () if binding.address is None}
        return tuple(native.name for held, native in self.live.items() if held not in obsolete)

    @property
    def stored(self) -> tuple[Binding, ...] | None:
        """Bindings of the last write, absent on a node no write has reached."""
        return recalled(self.node, self.slot, tuple[Binding, ...])

    def bound(self, wanted: tuple[Item, ...], /) -> tuple[Binding, ...]:
        """Bindings the leading native items form with the declared ones."""
        return tuple(Binding(held, item.address, item.name, native.name) for held, native, item in zip(self.identifiers(), self.items, wanted))

    def holds(self, wanted: tuple[Item, ...], /) -> bool:
        """Whether the declared items lead the collection, whatever a user added behind them."""
        return len(self.items) >= len(wanted) and self.stored == self.bound(wanted) and not any(differing(native, item.members(self.definition)) for native, item in zip(self.items, wanted))

    def write(self, wanted: tuple[Item, ...], rollback: ExitStack, /) -> Outcome[bool]:
        """Puts the declared items first on the sockets they had, then those `prune` removes, then a user's own.

        A new address takes an item of its name before it adds one.
        """
        stored = self.stored
        bindings = {binding.identifier: binding for binding in stored or ()}

        def added(item: Item, /) -> str:
            self.items.new(*item.arguments, item.name)
            held = self.identifiers()[-1]
            rollback.callback(self._remove, (held,))
            return held

        try:
            prior = tuple((held, native.name, writable_members(native)) for held, native in self.live.items())
            rollback.callback(lambda: restored(self._arrange(prior)))
            names = {held: name for held, name, _ in prior}
            served = matched_items(((bindings[held].address, held) for held in names if held in bindings), (item.address for item in wanted))
            unserved = ((name, held) for held, name in names.items() if held not in served)
            adopted = iter(matched_items(unserved, (item.name for item, held in zip(wanted, served, strict=True) if held is None)))
            placed = tuple(held or next(adopted) or added(item) for item, held in zip(wanted, served, strict=True))
            obsolete = tuple(held for held in names if held not in placed and (stored is None or held in bindings))
            given = {(binding.identifier, binding.request): binding.name for binding in bindings.values() if binding.name == names.get(binding.identifier)}
            rows = (
                *((held, given.get((held, item.name), item.name), item.members(self.definition)) for held, item in zip(placed, wanted, strict=True)),
                *((held, names[held], {}) for held in obsolete),
            )
            return self._arrange(rows).bind(lambda _: remembered(self.node, self.slot, (*self.bound(wanted), *map(Binding, obsolete)), rollback))
        except (LookupError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, self.node, error, member=self.definition.identifier))

    def prune(self) -> None:
        """Removes the items the last write found no declaration for, which a rollback could not bring back."""
        stored = self.stored or ()
        self._remove(binding.identifier for binding in stored if binding.address is None)
        self.node[self.slot] = msgspec.json.encode(tuple(binding for binding in stored if binding.address is not None))

    def _remove(self, dropped: Iterable[str], /) -> None:
        seq.iter(lambda held: self.items.remove(self.live[held]))(dropped)

    def _arrange(self, rows: tuple[tuple[str, str, Mapping[RnaPath, Value]], ...], /) -> Outcome[None]:
        """Leads the collection with items in order, each under its name and members, a name one of them gives up freed first."""
        ordered_items(self.identifiers(), (held for held, _, _ in rows), self.items.move)
        live = self.live
        natives = tuple((live[held], name, members) for held, name, members in rows)
        requested = frozenset(name for native, name, _ in natives if native.name != name)
        for native in (native for native, _, _ in natives if native.name in requested):
            native.name = f"_{''.join(requested)}"
        for native, name in ((native, name) for native, name, _ in natives if native.name != name):
            native.name = name
        return accumulated(assigned(native, differing(native, members)) for native, _, members in natives).map(lambda _: None)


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

    seq.iter(move)((current.index(wanted), index) for index, wanted in enumerate(desired) if current[index] != wanted)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ordered_items"]
