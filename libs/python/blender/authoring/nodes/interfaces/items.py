"""Items a node makes sockets of: zone states, bundles, captures, lists and menu choices, matched to the native items they declare."""

from abc import abstractmethod
from collections.abc import Callable, Collection, Hashable, Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial
import re
from types import MappingProxyType
from typing import Final, get_args, override, Protocol, Self, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, try_downcast
from expression.collections import seq
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import definition_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing, write
from rasm.nodes.interfaces.socket_types import base_socket, carriers, DATA_TYPES, StructureType
from rasm.nodes.settings.contents import ItemSettings, SocketMap
from rasm.nodes.trees.declarations import recalled, remembered, writable_members
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

VIEWER_ITEMS: Final[Mapping[str, str]] = MappingProxyType({"Geometry": "Item_0", "Value": "Item_1"})

# --- [TYPES] ----------------------------------------------------------------------------

# --- [NATIVE_ITEMS]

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

    @abstractmethod
    def members(self, definition: bpy.types.Struct, /) -> Mapping[str, Value]:
        """Values of the native item its definition describes, its name aside."""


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
    namespace: str
    slot: str
    items: NativeItems
    definition: bpy.types.Struct
    identifiers: Callable[[], tuple[str, ...]]

    @classmethod
    def of(cls, node: bpy.types.Node, member: str, namespace: str, identifiers: Callable[[], tuple[str, ...]], /) -> Outcome[Self]:
        """Finds a node's collection by member name, `identifiers` reading the socket of each item in order."""
        return (
            definition_at(node, f"{member}[0]")
            .map(lambda definition: cls(node=node, namespace=namespace, slot=f"bound_{member}", items=getattr(node, member), definition=definition, identifiers=identifiers))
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
        return recalled(self.node, self.namespace, tuple[Binding, ...], slot=self.slot)

    def bound(self, wanted: tuple[Item, ...], /) -> tuple[Binding, ...]:
        """Bindings the leading native items form with the declared ones."""
        return tuple(Binding(held, item.address, item.name, native.name) for held, native, item in zip(self.identifiers(), self.items, wanted))

    def holds(self, wanted: tuple[Item, ...], /) -> bool:
        """Whether the declared items lead the collection, whatever a user added behind them."""
        return len(self.items) >= len(wanted) and self.stored == self.bound(wanted) and not any(differing(native, item.members(self.definition)) for native, item in zip(self.items, wanted))

    def write(self, wanted: tuple[Item, ...], rollback: ExitStack, /) -> Outcome[bool]:
        """Puts the declared items first on the sockets they had, a new address taking an item of its name before it adds one, then those `prune` removes, then a user's own."""
        stored = self.stored
        bindings = {binding.identifier: binding for binding in stored or ()}

        def added(item: Item, /) -> str:
            self.items.new(*item.arguments, item.name)
            held = self.identifiers()[-1]
            rollback.callback(self._remove, (held,))
            return held

        try:
            prior = tuple((held, native.name, writable_members(native)) for held, native in self.live.items())
            rollback.callback(lambda: unwrap(self._arrange(prior)))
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
            return self._arrange(rows).bind(lambda _: remembered(self.node, self.namespace, (*self.bound(wanted), *map(Binding, obsolete)), rollback, slot=self.slot))
        except (LookupError, RuntimeError, TypeError, ValueError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, self.node, error, member=self.definition.identifier))

    def prune(self) -> None:
        """Removes the items the last write found no declaration for, which a rollback could not bring back."""
        stored = self.stored or ()
        self._remove(binding.identifier for binding in stored if binding.address is None)
        remembered(self.node, self.namespace, tuple(binding for binding in stored if binding.address is not None), None, slot=self.slot)

    def _remove(self, dropped: Iterable[str], /) -> None:
        seq.iter(lambda held: self.items.remove(self.live[held]))(dropped)

    def _arrange(self, rows: tuple[tuple[str, str, Mapping[str, Value]], ...], /) -> Outcome[None]:
        """Leads the collection with items in order, each under its name and members, a name one of them gives up freed first."""
        ordered_items(self.identifiers(), (held for held, _, _ in rows), self.items.move)
        live = self.live
        natives = tuple((live[held], name, members) for held, name, members in rows)
        requested = frozenset(name for native, name, _ in natives if native.name != name)
        for native in (native for native, _, _ in natives if native.name in requested):
            native.name = f"_{''.join(requested)}"
        for native, name in ((native, name) for native, name, _ in natives if native.name != name):
            native.name = name
        return accumulated(write(native, members) for native, _, members in natives).map(lambda _: None)


# --- [DECLARED_ITEMS]

type ZoneInput = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput
ZONE_INPUTS: Final = get_args(ZoneInput.__value__)


class ItemCollection(Enum):
    """Native item collections that back variable sockets, each with the socket identifiers Blender gives its items."""

    REPEAT = "repeat_items"
    STATE = "state_items"
    BUNDLE = "bundle_items"
    INPUT = "input_items", r"(?:Item|Input)_\d+"
    OUTPUT = "output_items"
    MAIN = "main_items", r"Main_\d+"
    GENERATION = "generation_items", r"Generation_\d+"
    LIST = "list_items", r"(?:Field|List)_\d+"
    GRID = "grid_items", r"(?:Field|Grid)_\d+"
    CAPTURE = "capture_items", r"(?:Value|Attribute)(?:_\d+)?"
    SAMPLE = "sample_attribute_items", r"(?:Value|Attribute)_\d+"
    BAKE = "bake_items"
    VIEWER = "viewer_items", r"Item_\d+|Geometry|Value"
    FORMAT = "format_items"
    MENU = "enum_items"

    pattern: re.Pattern[str]

    def __new__(cls, collection: str, pattern: str = r"Item_\d+") -> Self:
        """Keys the member by its collection."""
        member = object.__new__(cls)
        member._value_, member.pattern = collection, re.compile(pattern)
        return member

    def address(self, item: Item, /) -> str:
        """Names a declared address within this native item collection."""
        return f"{self.value}:{item.address}"

    def identifiers(self, node: bpy.types.Node, /, *, output: bool) -> tuple[str, ...]:
        """Sockets of this collection on one side of a node, in item order."""
        shown = _CLOSURES.get(type(node), (self, self))[output]
        return tuple(socket.identifier for socket in (node.outputs if output else node.inputs) if shown is self and self.pattern.fullmatch(socket.identifier))

    def owned(self, node: bpy.types.Node, /) -> tuple[str, ...]:
        """Item identifiers of a node, read on the paired zone input where they show there alone, a Viewer's first two items under the one that outlives a retype."""
        shown = tuple(VIEWER_ITEMS.get(name, name) for name in self.identifiers(node, output=True) or self.identifiers(node, output=False))
        match node.id_data:
            case bpy.types.NodeTree(nodes=nodes) if not shown:
                return next((self.identifiers(entry, output=True) for entry in nodes if is_zone(entry) and entry.paired_output == node), ())
            case _:
                return shown


_CLOSURES: Final[Mapping[type[bpy.types.Node], tuple[ItemCollection | None, ItemCollection | None]]] = MappingProxyType({
    bpy.types.NodeClosureInput: (None, ItemCollection.INPUT),
    bpy.types.NodeClosureOutput: (ItemCollection.OUTPUT, None),
    bpy.types.NodeEvaluateClosure: (ItemCollection.INPUT, ItemCollection.OUTPUT),
})


class SocketItem(Item, frozen=True):
    """Dynamic socket with a Blender type, shape, capture domain, and optional independent key."""

    kind: type[bpy.types.NodeSocket]
    structure_type: StructureType = "AUTO"
    domain: "rna_enums.AttributeDomainItems | None" = None
    key: Identifier | None = None
    settings: tuple[tuple[str, Value], ...] = ()

    @classmethod
    def read(cls, native: NativeItem, /) -> Self:
        """Reads the item that declares a native one as it stands, every member it has stated by name."""
        held = writable_members(native)
        carried = held.get("socket_type", held.get("data_type"))
        return cls(native.name, next((kind for kind in DATA_TYPES if carried in carriers(kind)), bpy.types.NodeSocketFloat), settings=tuple(held.items()))

    @property
    @override
    def address(self) -> str:
        return self.name if self.key is None else self.key

    @property
    def socket_type(self) -> "rna_enums.NodeSocketDataTypeItems":
        """Native socket item type."""
        return DATA_TYPES[base_socket(self.kind)]

    @property
    @override
    def arguments(self) -> tuple[str, ...]:
        return (self.socket_type,)

    @override
    def members(self, definition: bpy.types.Struct, /) -> Mapping[str, Value]:
        properties, native = definition.properties, self.socket_type
        kinds = try_downcast(bpy.types.EnumProperty, properties.get("data_type"))
        stated: dict[str, Value] = {
            "socket_type" if kinds is None else "data_type": native if kinds is None else next(filter(kinds.enum_items_static.__contains__, carriers(self.kind)), native),
            "structure_type": self.structure_type if "structure_type" in properties else None,
            "attribute_domain" if "attribute_domain" in properties else "domain": self.domain,
        }
        return {name: value for name, value in stated.items() if value is not None} | dict(self.settings)


class DeclaredItems(ItemSettings, frozen=True, kw_only=True):
    """Items a node holds in its native collections, each reached by its declared address."""

    @property
    @abstractmethod
    def declared(self) -> tuple[tuple[ItemCollection, tuple[Item, ...]], ...]:
        """Items of each collection in order."""

    def collections(self, live: bpy.types.Node, namespace: str, /) -> Outcome[tuple[tuple[NodeItems, tuple[Item, ...]], ...]]:
        """Finds the live collection beside the items of each section."""
        return accumulated(NodeItems.of(live, section.value, namespace, partial(section.owned, live)).map(lambda native: (native, items)) for section, items in self.declared)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return self.collections(live, namespace).map(lambda rows: all(native.holds(items) for native, items in rows))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, _scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        return self.collections(live, namespace).bind(lambda rows: accumulated(native.write(items, rollback) for native, items in rows)).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> SocketMap:
        def side(*, output: bool) -> Mapping[str, str]:
            fixed = frozenset(socket.identifier for socket in (live.outputs if output else live.inputs))
            rows = tuple((native, item, section.address(item)) for section, items in self.declared for native, item in zip(section.identifiers(live, output=output), items))
            return {item.address: native for native, item, _ in rows if item.address not in fixed} | {address: native for native, _, address in rows}

        return SocketMap(inputs=side(output=False), outputs=side(output=True))


class SocketItems(DeclaredItems, frozen=True, kw_only=True):
    """Ordered item declarations for regions, closures, bundles, and lists."""

    sections: tuple[tuple[ItemCollection, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, section: ItemCollection, items: Iterable[SocketItem], /) -> Self:
        """Declares one native item section."""
        return cls(sections=((section, tuple(items)),))

    @property
    @override
    def declared(self) -> tuple[tuple[ItemCollection, tuple[SocketItem, ...]], ...]:
        return self.sections


# --- [OPERATIONS] -----------------------------------------------------------------------


def matched_items[K: Hashable, T](live: Iterable[tuple[K, T]], requests: Iterable[K], /) -> tuple[T | None, ...]:
    """Matches each request to the next live item with that key in native order."""
    available = {key: iter(items) for key, items in grouped(live).items()}
    return tuple(next(available.get(request, iter(())), None) for request in requests)


def ordered_items[K](live: Iterable[K], desired: Iterable[K], moved: Callable[[int, int], None]) -> None:
    """Moves native items into desired identifier order, retaining every item and its identifier."""
    current = list(live)

    def move(change: tuple[int, int], /) -> None:
        position, index = change
        moved(position, index)
        current.insert(index, current.pop(position))

    seq.iter(move)((current.index(wanted), index) for index, wanted in enumerate(desired) if current[index] != wanted)


def is_zone(node: bpy.types.Node, /) -> TypeIs[ZoneInput]:
    """Whether a node opens a zone."""
    return isinstance(node, ZONE_INPUTS)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ordered_items"]
