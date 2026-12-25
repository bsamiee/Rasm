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
from expression import Option

from rasm.datablocks.ids.marks import identifier, Key
from rasm.datablocks.rna.paths import definition_at, rna_definition, RnaPath
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import ItemContent, SocketMap
from rasm.nodes.interfaces.collections import Item, NodeItems
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

ATTRIBUTE_TYPES: Final[Mapping[str, str]] = MappingProxyType({"VECTOR": "FLOAT_VECTOR", "RGBA": "FLOAT_COLOR", "ROTATION": "QUATERNION", "MATRIX": "FLOAT4X4"})

# --- [TYPES] ----------------------------------------------------------------------------

type ZoneInput = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput
ZONE_INPUTS: Final = get_args(ZoneInput.__value__)


class ZoneSection(Enum):
    """Native item collections that back variable sockets, each with the socket identifiers Blender gives its items."""

    REPEAT = "repeat_items", r"Item_\d+"
    STATE = "state_items", r"Item_\d+"
    BUNDLE = "bundle_items", r"Item_\d+"
    INPUT = "input_items", r"(?:Item|Input)_\d+"
    OUTPUT = "output_items", r"Item_\d+"
    MAIN = "main_items", r"Main_\d+"
    GENERATION = "generation_items", r"Generation_\d+"
    LIST = "list_items", r"(?:Field|List)_\d+"
    GRID = "grid_items", r"(?:Field|Grid)_\d+"
    CAPTURE = "capture_items", r"(?:Value|Attribute)(?:_\d+)?"
    SAMPLE = "sample_attribute_items", r"(?:Value|Attribute)_\d+"
    BAKE = "bake_items", r"Item_\d+"
    VIEWER = "viewer_items", r"Item_\d+|Geometry|Value"
    FORMAT = "format_items", r"Item_\d+"
    MENU = "enum_items", r"Item_\d+"

    pattern: re.Pattern[str]

    def __new__(cls, collection: str, pattern: str) -> Self:
        """Keys the member by its collection."""
        member = object.__new__(cls)
        member._value_, member.pattern = collection, re.compile(pattern)
        return member

    def address(self, item: Item, /) -> str:
        """Names a declared address within this native item collection."""
        return f"{self.value}:{item.address}"

    def identifiers(self, node: bpy.types.Node, /, *, output: bool) -> tuple[str, ...]:
        """Sockets of this collection on one side of a node, in item order."""
        sockets = node.outputs if output else node.inputs
        return tuple(socket.identifier for socket in sockets if self.pattern.fullmatch(socket.identifier)) if _CLOSURES.get(type(node), (self, self))[output] is self else ()

    def owned(self, node: bpy.types.Node, /) -> tuple[str, ...]:
        """Sockets of the items a node holds, read on the paired zone input where they show there alone."""
        shown = self.identifiers(node, output=True) or self.identifiers(node, output=False)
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


class SocketItem(Item, frozen=True, kw_only=True):
    """Dynamic socket with a Blender type, shape, capture domain, and optional independent key."""

    kind: type[bpy.types.NodeSocket]
    structure_type: StructureType = "AUTO"
    domain: "rna_enums.AttributeDomainItems | None" = None
    key: Key | None = None
    settings: tuple[tuple[RnaPath, Value], ...] = ()

    @classmethod
    def of(
        cls,
        name: str,
        kind: type[bpy.types.NodeSocket],
        /,
        *,
        structure_type: StructureType = "AUTO",
        domain: "rna_enums.AttributeDomainItems | None" = None,
        key: Key | None = None,
        settings: Iterable[tuple[RnaPath, Value]] = (),
    ) -> Self:
        """Declares one dynamic socket from a Blender socket class."""
        return cls(name=name, kind=kind, structure_type=structure_type, domain=domain, key=key, settings=tuple(settings))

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
        properties = definition.properties
        match properties.get("data_type"):
            case bpy.types.EnumProperty(enum_items_static=names) if self.socket_type not in names:
                kind = ("data_type", ATTRIBUTE_TYPES[self.socket_type])
            case held:
                kind = ("socket_type" if held is None else "data_type", self.socket_type)
        shape = () if self.structure_type == "AUTO" and "structure_type" not in properties else (("structure_type", self.structure_type),)
        domain = () if self.domain is None else (("attribute_domain" if "attribute_domain" in properties else "domain", self.domain),)
        return {**{(name,): value for name, value in (kind, *shape, *domain)}, **dict(self.settings)}


class VariableItems(ItemContent, frozen=True, kw_only=True):
    """Items a node holds in its native collections, each reachable by its declared address."""

    @property
    @abstractmethod
    def declared(self) -> tuple[tuple[ZoneSection, tuple[Item, ...]], ...]:
        """Items of each collection in order."""

    def _collections(self, live: bpy.types.Node, namespace: str, /) -> Outcome[tuple[tuple[NodeItems, tuple[Item, ...]], ...]]:
        definition = rna_definition(live)
        return accumulated(
            definition_at(definition, (section.value, 0))
            .map(lambda held: NodeItems(node=live, slot=identifier(namespace, f"bound_{section.value}"), items=getattr(live, section.value), definition=held, identifiers=partial(section.owned, live)))
            .map(lambda native: (native, items))
            .to_result_with(partial(Fault.of, Reason.ABSENT, live, member=section.value))
            for section, items in self.declared
        )

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return self._collections(live, namespace).map(lambda rows: all(native.holds(items) for native, items in rows))

    @override
    def apply(self, live: bpy.types.Node, namespace: str, _scope: Option[ExitStack], rollback: ExitStack, /) -> Outcome[None]:
        return self._collections(live, namespace).bind(lambda rows: accumulated(native.write(items, rollback) for native, items in rows)).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> SocketMap:
        def side(*, output: bool) -> Mapping[str, str]:
            return {
                address: native
                for section, items in self.declared
                for native, item in zip(section.identifiers(live, output=output), items)
                for address in (item.address, section.address(item))
            }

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
