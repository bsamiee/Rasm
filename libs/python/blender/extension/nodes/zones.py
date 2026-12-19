"""Ordered Blender socket items and native zone pairing."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from itertools import chain, count, repeat, starmap
from typing import Final, get_args, override, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import differing, Value
from ..data.rna.paths import RnaPath, Struct
from ..data.rna.snapshots import assigned
from ..errors import HostReason
from .content import ItemContent
from .items import matched_items, reconciled_items
from .sockets import base_socket, DATA_TYPES, StructureType

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] --------------------------------------------------------------------------------

type ZoneInput = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput

# --- [CONSTANTS] ----------------------------------------------------------------------------

ZONE_INPUTS: Final = get_args(ZoneInput.__value__)

# --- [MODELS] -------------------------------------------------------------------------------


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

    def address(self, item: "SocketItem", /) -> str:
        """Names a semantic address within this native item collection."""
        return f"{self.value}:{item.address}"


class SocketItem(msgspec.Struct, frozen=True, kw_only=True):
    """Dynamic socket with a Blender type, shape, capture domain, and optional independent key."""

    name: str
    kind: type[bpy.types.NodeSocket]
    structure_type: StructureType = "AUTO"
    domain: "rna_enums.AttributeDomainItems | None" = None
    key: Key | None = None

    @classmethod
    def of(cls, name: str, kind: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO", domain: "rna_enums.AttributeDomainItems | None" = None, key: Key | None = None) -> Self:
        """Declares one dynamic socket from a Blender socket class."""
        return cls(name=name, kind=kind, structure_type=structure_type, domain=domain, key=key)

    @property
    def address(self) -> str:
        """Declaration's semantic key or case-sensitive native name."""
        return self.name if self.key is None else self.key


class ZoneItems(ItemContent, frozen=True, kw_only=True):
    """Ordered item declarations for regions, closures, bundles, and lists."""

    sections: tuple[tuple[ZoneSection, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, section: ZoneSection, items: Iterable[SocketItem], /) -> Self:
        """Declares one native item section."""
        return cls(sections=((section, tuple(items)),))

    @classmethod
    def typed(cls, *sections: tuple[ZoneSection, Iterable[tuple[str, type[bpy.types.NodeSocket]]]]) -> Self:
        """Declares ordered native item sections from named socket classes."""
        return cls(sections=tuple((section, tuple(starmap(SocketItem.of, sockets))) for section, sockets in sections))

    @property
    @override
    def digest_form(self) -> object:
        """Stable expression input, independent of native socket allocation."""
        return tuple((section.value, tuple((item.name, DATA_TYPES[base_socket(item.kind)], item.structure_type, item.domain, item.key) for item in items)) for section, items in self.sections)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def matches(section: ZoneSection, expected: tuple[SocketItem, ...]) -> Outcome[bool]:
            match getattr(live, section.value, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=section.value))
                case collection:
                    slot = _slot(identity, section)
                    stored = _bindings(live, slot)
                    addresses = _identifiers(live, section) if stored or any(item.key is not None for item in expected) else ()
                    return Ok(
                        len(collection) == len(expected)
                        and stored == _keys(addresses, expected)
                        and (len(addresses) == len(expected) or all(item.key is None for item in expected))
                        and all(item.socket_type == DATA_TYPES[base_socket(wanted.kind)] and not differing(item, _members(item, section, wanted)) for item, wanted in zip(collection, expected))
                    )

        return accumulated(starmap(matches, self.sections)).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        def write_section(section: ZoneSection, expected: tuple[SocketItem, ...]) -> Outcome[None]:
            match getattr(live, section.value, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=section.value))
                case collection:
                    slot = _slot(identity, section)
                    stored = _bindings(live, slot)
                    try:
                        addresses = _identifiers(live, section) if stored else ()
                        kinds = tuple(DATA_TYPES[base_socket(item.kind)] for item in expected)
                        held = tuple((stored.get(identifier), item.name, item.socket_type) for identifier, item in zip(chain(addresses, repeat("")), collection))
                        claimed = matched_items(
                            (((key, kind), index) for index, (key, _, kind) in enumerate(held) if key is not None), ((item.key, kind) for item, kind in zip(expected, kinds, strict=True))
                        )
                        fallback = iter(
                            matched_items(
                                (((name, kind), index) for index, (key, name, kind) in enumerate(held) if key is None),
                                ((item.name, kind) for item, kind, index in zip(expected, kinds, claimed, strict=True) if index is None),
                            )
                        )
                        matched = tuple(next(fallback) if index is None else index for index in claimed)
                        occupied = frozenset(item.name for item in expected) | frozenset(name for _, name, _ in held)
                        temporary = (name for index in count() if (name := f".{index}") not in occupied)
                        reconciled_items(
                            len(collection),
                            matched,
                            lambda index: collection.remove(collection[index]),
                            lambda index, retained: collection.new(kinds[index], next(temporary)) if retained is None else None,
                            collection.move,
                        )

                        def configured() -> None:
                            if any(item.key is not None for item in expected):
                                live[slot] = _keys(_identifiers(live, section), expected)
                            elif stored:
                                del live[slot]

                        for index, wanted in enumerate(expected):
                            if collection[index].name != wanted.name and collection[index].name in occupied:
                                collection[index].name = next(temporary)
                        return accumulated(assigned(item, differing(item, _members(item, section, wanted))) for item, wanted in zip(collection, expected, strict=True)).map(lambda _: configured())
                    except (KeyError, RuntimeError, TypeError, ValueError) as error:
                        return Error(Fault.of(HostReason.REFUSED, live, error, member=section.value))

        return accumulated(starmap(write_section, self.sections)).map(lambda _: None)

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        sides = self.directed_sockets(live, identity)
        return {**sides[True], **sides[False]}

    @override
    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        declarations = dict(self.sections)
        return {
            output: {
                address: identifier
                for section, identifiers in _ports(live, output).items()
                for identifier, item in zip(identifiers, declarations.get(section, ()))
                for address in (item.address, section.address(item))
            }
            for output in (False, True)
        }


class ZonePair(msgspec.Struct, frozen=True, kw_only=True):
    """Native input and output nodes paired by Blender."""

    input_key: Key
    output_key: Key


# --- [OPERATIONS] ---------------------------------------------------------------------------


def _ports(node: bpy.types.Node, /, *, output: bool) -> Mapping[ZoneSection, tuple[str, ...]]:
    match node, output:
        case bpy.types.GeometryNodeRepeatInput() | bpy.types.GeometryNodeRepeatOutput(), _:
            sections = {"Item_": ZoneSection.REPEAT}
        case bpy.types.GeometryNodeSimulationInput() | bpy.types.GeometryNodeSimulationOutput(), _:
            sections = {"Item_": ZoneSection.STATE}
        case (bpy.types.NodeClosureInput(), True) | (bpy.types.NodeEvaluateClosure(), False):
            sections = {"Item_": ZoneSection.INPUT}
        case (bpy.types.NodeClosureOutput(), False) | (bpy.types.NodeEvaluateClosure(), True):
            sections = {"Item_": ZoneSection.OUTPUT}
        case (bpy.types.NodeCombineBundle(), False) | (bpy.types.NodeSeparateBundle(), True):
            sections = {"Item_": ZoneSection.BUNDLE}
        case bpy.types.GeometryNodeForeachGeometryElementInput(), _:
            sections = {"Input_": ZoneSection.INPUT}
        case bpy.types.GeometryNodeForeachGeometryElementOutput(), _:
            sections = {"Main_": ZoneSection.MAIN, "Generation_": ZoneSection.GENERATION}
        case (bpy.types.GeometryNodeClosureToList() | bpy.types.GeometryNodeFieldToList(), True):
            sections = {"List_": ZoneSection.LIST}
        case bpy.types.GeometryNodeFieldToList(), False:
            sections = {"Field_": ZoneSection.LIST}
        case _:
            return {}
    sockets = (node.outputs if output else node.inputs) or ()
    return {section: tuple(socket.identifier for socket in sockets if socket.identifier.startswith(prefix)) for prefix, section in sections.items()}


def _identifiers(live: bpy.types.Node, section: ZoneSection, /) -> tuple[str, ...]:
    match live, section:
        case ((bpy.types.NodeClosureOutput() | bpy.types.GeometryNodeForeachGeometryElementOutput()), ZoneSection.INPUT):
            tree = live.id_data
            if isinstance(tree, bpy.types.NodeTree):
                return next((_ports(node, output=True)[section] for node in tree.nodes if getattr(node, "paired_output", None) == live), ())
            return ()
        case _:
            return _ports(live, output=True).get(section, ()) or _ports(live, output=False).get(section, ())


def _members(item: Struct, section: ZoneSection, wanted: SocketItem, /) -> dict[RnaPath, Value]:
    domain = "attribute_domain" if section is ZoneSection.STATE else "domain"
    return {
        ("name",): wanted.name,
        **({("structure_type",): wanted.structure_type} if hasattr(item, "structure_type") or wanted.structure_type != "AUTO" else {}),
        **({(domain,): wanted.domain} if wanted.domain is not None else {}),
    }


def _slot(identity: Identity, section: ZoneSection, /) -> str:
    return identity.identifier(f"socket_{section.value}")


def _bindings(live: bpy.types.Node, slot: str, /) -> dict[str, str]:
    return dict(live.get(slot, {}))


def _keys(identifiers: Iterable[str], expected: Iterable[SocketItem], /) -> dict[str, str]:
    return {identifier: item.key for identifier, item in zip(identifiers, expected) if item.key is not None}


__all__ = ["SocketItem", "ZoneItems", "ZonePair", "ZoneSection"]
