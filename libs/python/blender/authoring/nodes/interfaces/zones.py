"""Native dynamic socket declarations and region bindings."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from itertools import chain, count, repeat, starmap
from typing import Final, get_args, override, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import identifier, Key
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import differing
from rasm.nodes.graphs.content import ItemContent
from rasm.nodes.graphs.topology import ordered_members
from rasm.nodes.interfaces.collections import matched_items, reconciled_items
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES, StructureType
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type ZoneInput = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput
ZONE_INPUTS: Final = get_args(ZoneInput.__value__)


class ZoneSection(Enum):
    """Native item collections that back dynamic sockets."""

    REPEAT = "repeat_items"
    STATE = "state_items"
    BUNDLE = "bundle_items"
    INPUT = "input_items"
    OUTPUT = "output_items"
    MAIN = "main_items"
    GENERATION = "generation_items"
    LIST = "list_items"
    GRID = "grid_items"
    CAPTURE = "capture_items"
    BAKE = "bake_items"
    VIEWER = "viewer_items"

    def address(self, item: "SocketItem", /) -> str:
        """Names a semantic address within this native item collection."""
        return f"{self.value}:{item.address}"


_PORTS: Final[Mapping[type[bpy.types.Node], tuple[tuple[tuple[ZoneSection, str], ...], tuple[tuple[ZoneSection, str], ...]]]] = {
    bpy.types.GeometryNodeRepeatInput: (((ZoneSection.REPEAT, "Item_"),), ((ZoneSection.REPEAT, "Item_"),)),
    bpy.types.GeometryNodeRepeatOutput: (((ZoneSection.REPEAT, "Item_"),), ((ZoneSection.REPEAT, "Item_"),)),
    bpy.types.GeometryNodeSimulationInput: (((ZoneSection.STATE, "Item_"),), ((ZoneSection.STATE, "Item_"),)),
    bpy.types.GeometryNodeSimulationOutput: (((ZoneSection.STATE, "Item_"),), ((ZoneSection.STATE, "Item_"),)),
    bpy.types.NodeClosureInput: ((), ((ZoneSection.INPUT, "Item_"),)),
    bpy.types.NodeClosureOutput: (((ZoneSection.OUTPUT, "Item_"),), ()),
    bpy.types.NodeEvaluateClosure: (((ZoneSection.INPUT, "Item_"),), ((ZoneSection.OUTPUT, "Item_"),)),
    bpy.types.NodeCombineBundle: (((ZoneSection.BUNDLE, "Item_"),), ()),
    bpy.types.NodeSeparateBundle: ((), ((ZoneSection.BUNDLE, "Item_"),)),
    bpy.types.GeometryNodeForeachGeometryElementInput: (((ZoneSection.INPUT, "Input_"),), ((ZoneSection.INPUT, "Input_"),)),
    bpy.types.GeometryNodeForeachGeometryElementOutput: (
        ((ZoneSection.MAIN, "Main_"), (ZoneSection.GENERATION, "Generation_")),
        ((ZoneSection.MAIN, "Main_"), (ZoneSection.GENERATION, "Generation_")),
    ),
    bpy.types.GeometryNodeClosureToList: ((), ((ZoneSection.LIST, "List_"),)),
    bpy.types.GeometryNodeFieldToList: (((ZoneSection.LIST, "Field_"),), ((ZoneSection.LIST, "List_"),)),
    bpy.types.GeometryNodeFieldToGrid: (((ZoneSection.GRID, "Field_"),), ((ZoneSection.GRID, "Grid_"),)),
    bpy.types.GeometryNodeCaptureAttribute: (((ZoneSection.CAPTURE, "Value"),), ((ZoneSection.CAPTURE, "Attribute"),)),
    bpy.types.GeometryNodeBake: (((ZoneSection.BAKE, "Item_"),), ((ZoneSection.BAKE, "Item_"),)),
    bpy.types.GeometryNodeViewer: (((ZoneSection.VIEWER, "Item_"),), ()),
}


class SocketItem(msgspec.Struct, frozen=True, kw_only=True):
    """Dynamic socket with a Blender type, shape, capture domain, and optional independent key."""

    name: str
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
    def address(self) -> str:
        """Declaration's semantic key or case-sensitive native name."""
        return self.name if self.key is None else self.key

    @property
    def socket_type(self) -> "rna_enums.NodeSocketDataTypeItems":
        """Native socket item type."""
        return DATA_TYPES[base_socket(self.kind)]


class ZoneItems(ItemContent, frozen=True, kw_only=True):
    """Ordered item declarations for regions, closures, bundles, and lists."""

    sections: tuple[tuple[ZoneSection, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, section: ZoneSection, items: Iterable[SocketItem], /) -> Self:
        """Declares one native item section."""
        return cls(sections=((section, tuple(items)),))

    @property
    @override
    def digest_form(self) -> object:
        """Stable expression input, independent of native socket allocation."""
        return tuple(
            (section.value, tuple((item.name, item.socket_type, item.structure_type, item.domain, item.key, *((ordered_members(dict(item.settings)),) if item.settings else ())) for item in items))
            for section, items in self.sections
        )

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        def matches(section: ZoneSection, expected: tuple[SocketItem, ...]) -> Outcome[bool]:
            match getattr(live, section.value, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=section.value))
                case collection:
                    _, stored = _bindings(namespace, live, section)
                    keyed = any(item.key is not None for item in expected)
                    addresses = _identifiers(live, section) if stored or keyed else ()
                    return Ok(
                        len(collection) == len(expected)
                        and stored == _keys(addresses, expected)
                        and (not keyed or len(addresses) == len(expected))
                        and _types(live, section) == tuple(item.socket_type for item in expected)
                        and all(not differing(item, _members(item, section, wanted)) for item, wanted in zip(collection, expected))
                    )

        return accumulated(starmap(matches, self.sections)).map(all)

    @override
    def write(self, live: bpy.types.Node, namespace: str, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        def write_section(section: ZoneSection, expected: tuple[SocketItem, ...]) -> Outcome[None]:
            match getattr(live, section.value, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=section.value))
                case collection:
                    slot, stored = _bindings(namespace, live, section)
                    try:
                        addresses = _identifiers(live, section) if stored else ()
                        declarations = tuple((item.key, item.name, item.socket_type) for item in expected)
                        kinds = _types(live, section)
                        held = tuple((stored.get(identifier), item.name, kind) for identifier, item, kind in zip(chain(addresses, repeat("")), collection, kinds))
                        claimed = matched_items((((key, kind), index) for index, (key, _, kind) in enumerate(held) if key is not None), ((key, kind) for key, _, kind in declarations))
                        fallback = iter(
                            matched_items(
                                (((name, kind), index) for index, (key, name, kind) in enumerate(held) if key is None),
                                ((name, kind) for (_, name, kind), existing in zip(declarations, claimed, strict=True) if existing is None),
                            )
                        )
                        matched = tuple(next(fallback) if index is None else index for index in claimed)
                        occupied = frozenset(item.name for item in expected) | frozenset(name for _, name, _ in held)
                        temporary = (name for index in count() if (name := f".{index}") not in occupied)
                        reconciled_items(
                            len(collection),
                            matched,
                            lambda index: collection.remove(collection[index]),
                            lambda index, retained: collection.new(declarations[index][2], next(temporary)) if retained is None else None,
                            collection.move,
                        )

                        def configured() -> None:
                            if any(item.key is not None for item in expected):
                                live[slot] = _keys(_identifiers(live, section), expected)
                            elif stored:
                                del live[slot]

                        for item in (item for item, wanted in zip(collection, expected, strict=True) if item.name != wanted.name and item.name in occupied):
                            item.name = next(temporary)
                        return accumulated(assigned(item, differing(item, _members(item, section, wanted))) for item, wanted in zip(collection, expected, strict=True)).map(lambda _: configured())
                    except (KeyError, RuntimeError, TypeError, ValueError) as error:
                        return Error(Fault.of(HostReason.REFUSED, live, error, member=section.value))

        return accumulated(starmap(write_section, self.sections)).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, namespace: str, /) -> Mapping[str, str]:
        sides = self.directed_sockets(live, namespace)
        return {**sides[True], **sides[False]}

    @override
    def directed_sockets(self, live: bpy.types.Node, namespace: str, /) -> Mapping[bool, Mapping[str, str]]:
        declarations = dict(self.sections)
        return {
            output: {
                address: identifier
                for section, identifiers in _ports(live, output=output).items()
                for identifier, item in zip(identifiers, declarations.get(section, ()))
                for address in (item.address, section.address(item))
            }
            for output in (False, True)
        }


# --- [OPERATIONS] -----------------------------------------------------------------------


def _types(live: bpy.types.Node, section: ZoneSection, /) -> tuple[str, ...]:
    match section, live:
        case ZoneSection.GRID, bpy.types.GeometryNodeFieldToGrid():
            return tuple(item.data_type for item in live.grid_items)
        case ZoneSection.CAPTURE, _:
            addresses = frozenset(_identifiers(live, section))
            return tuple(DATA_TYPES[base_socket(type(socket))] for socket in live.outputs or () if socket.identifier in addresses)
        case _:
            return tuple(item.socket_type for item in getattr(live, section.value))


def _identifiers(live: bpy.types.Node, section: ZoneSection, /) -> tuple[str, ...]:
    match live, section:
        case ((bpy.types.NodeClosureOutput() | bpy.types.GeometryNodeForeachGeometryElementOutput()), ZoneSection.INPUT):
            tree = live.id_data
            if isinstance(tree, bpy.types.NodeTree):
                return next((_ports(node, output=True).get(section, ()) for node in tree.nodes if getattr(node, "paired_output", None) == live), ())
            return ()
        case _:
            return _ports(live, output=True).get(section, ()) or _ports(live, output=False).get(section, ())


def _ports(node: bpy.types.Node, /, *, output: bool) -> Mapping[ZoneSection, tuple[str, ...]]:
    sections = _PORTS.get(type(node), ((), ()))[output]
    sockets = (node.outputs if output else node.inputs) or ()
    return {section: tuple(socket.identifier for socket in sockets if socket.identifier.startswith(prefix)) for section, prefix in sections}


def _members(item: Struct, section: ZoneSection, wanted: SocketItem, /) -> dict[RnaPath, Value]:
    domain = "attribute_domain" if section in {ZoneSection.STATE, ZoneSection.BAKE} else "domain"
    return {
        ("name",): wanted.name,
        **({("structure_type",): wanted.structure_type} if hasattr(item, "structure_type") or wanted.structure_type != "AUTO" else {}),
        **({(domain,): wanted.domain} if wanted.domain is not None else {}),
    } | dict(wanted.settings)


def _bindings(namespace: str, live: bpy.types.Node, section: ZoneSection, /) -> tuple[str, dict[str, str]]:
    slot = identifier(namespace, f"socket_{section.value}")
    return slot, dict(live.get(slot, {}))


def _keys(identifiers: Iterable[str], expected: Iterable[SocketItem], /) -> dict[str, str]:
    return {identifier: item.key for identifier, item in zip(identifiers, expected) if item.key is not None}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SocketItem", "ZoneItems", "ZoneSection"]
