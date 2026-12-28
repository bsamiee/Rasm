"""Variable sockets of zones, closures, bundles, lists, captures and menus."""

from abc import abstractmethod
from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial
import re
from types import MappingProxyType
from typing import Final, get_args, override, Self, TYPE_CHECKING, TypeIs

import bpy
from expression import Option, try_downcast

from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import ItemContent, SocketMap
from rasm.nodes.interfaces.collections import Item, NodeItems
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ATTRIBUTE_TYPES: Final[Mapping[str, str]] = MappingProxyType({"VECTOR": "FLOAT_VECTOR", "RGBA": "FLOAT_COLOR", "ROTATION": "QUATERNION", "MATRIX": "FLOAT4X4"})
VIEWER_ITEMS: Final[Mapping[str, str]] = MappingProxyType({"Geometry": "Item_0", "Value": "Item_1"})

# --- [TYPES] ----------------------------------------------------------------------------

type ZoneInput = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput
ZONE_INPUTS: Final = get_args(ZoneInput.__value__)


class ZoneSection(Enum):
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


_CLOSURES: Final[Mapping[type[bpy.types.Node], tuple[ZoneSection | None, ZoneSection | None]]] = MappingProxyType({
    bpy.types.NodeClosureInput: (None, ZoneSection.INPUT),
    bpy.types.NodeClosureOutput: (ZoneSection.OUTPUT, None),
    bpy.types.NodeEvaluateClosure: (ZoneSection.INPUT, ZoneSection.OUTPUT),
})


class SocketItem(Item, frozen=True):
    """Dynamic socket with a Blender type, shape, capture domain, and optional independent key."""

    kind: type[bpy.types.NodeSocket]
    structure_type: StructureType = "AUTO"
    domain: "rna_enums.AttributeDomainItems | None" = None
    key: Identifier | None = None
    settings: tuple[tuple[RnaPath, Value], ...] = ()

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
    def members(self, definition: bpy.types.Struct, /) -> Mapping[RnaPath, Value]:
        properties, native = definition.properties, self.socket_type
        kinds = try_downcast(bpy.types.EnumProperty, properties.get("data_type"))
        attribute = kinds is not None and native not in kinds.enum_items_static
        stated: dict[str, Value] = {
            "socket_type" if kinds is None else "data_type": ATTRIBUTE_TYPES.get(native, native) if attribute else native,
            "structure_type": self.structure_type if "structure_type" in properties else None,
            "attribute_domain" if "attribute_domain" in properties else "domain": self.domain,
        }
        return {(name,): value for name, value in stated.items() if value is not None} | dict(self.settings)


class VariableItems(ItemContent, frozen=True, kw_only=True):
    """Items a node holds in its native collections, each reachable by its declared address."""

    @property
    @abstractmethod
    def declared(self) -> tuple[tuple[ZoneSection, tuple[Item, ...]], ...]:
        """Items of each collection in order."""

    def collections(self, live: bpy.types.Node, namespace: str, /) -> Outcome[tuple[tuple[NodeItems, tuple[Item, ...]], ...]]:
        """Finds the live collection beside the items of each section."""
        return accumulated(NodeItems.of(live, section.value, namespace, partial(section.owned, live)).map(lambda native: (native, items)) for section, items in self.declared)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return self.collections(live, namespace).map(lambda rows: all(native.holds(items) for native, items in rows))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, _scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return self.collections(live, namespace).bind(lambda rows: accumulated(native.write(items, rollback) for native, items in rows)).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> SocketMap:
        def side(*, output: bool) -> Mapping[str, str]:
            return {address: native for section, items in self.declared for native, item in zip(section.identifiers(live, output=output), items) for address in (item.address, section.address(item))}

        return SocketMap(inputs=side(output=False), outputs=side(output=True))


class ZoneItems(VariableItems, frozen=True, kw_only=True):
    """Ordered item declarations for regions, closures, bundles, and lists."""

    sections: tuple[tuple[ZoneSection, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, section: ZoneSection, items: Iterable[SocketItem], /) -> Self:
        """Declares one native item section."""
        return cls(sections=((section, tuple(items)),))

    @property
    @override
    def declared(self) -> tuple[tuple[ZoneSection, tuple[SocketItem, ...]], ...]:
        return self.sections


# --- [OPERATIONS] -----------------------------------------------------------------------


def is_zone(node: bpy.types.Node, /) -> TypeIs[ZoneInput]:
    """Whether a node opens a zone."""
    return isinstance(node, ZONE_INPUTS)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SocketItem", "ZoneItems", "ZoneSection"]
