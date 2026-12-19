"""Ordered native socket items and paired zone declarations."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from enum import Enum
from functools import partial
from itertools import starmap
from typing import override, Protocol, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import written
from ..errors import HostReason
from .content import ItemContent
from .items import matched_items, ordered_items
from .sockets import base_socket, DATA_TYPES, StructureType

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] --------------------------------------------------------------------------------

type ZoneInput = bpy.types.GeometryNodeRepeatInput | bpy.types.NodeClosureInput | bpy.types.GeometryNodeSimulationInput | bpy.types.GeometryNodeForeachGeometryElementInput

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


class NativeSocketItem(Protocol):
    @property
    def name(self) -> str: ...

    @property
    def socket_type(self) -> "rna_enums.NodeSocketDataTypeItems": ...


class SocketItem(msgspec.Struct, frozen=True, kw_only=True):
    """Dynamic socket item, optionally addressable by a distinct declaration key."""

    name: str
    socket_type: "rna_enums.NodeSocketDataTypeItems"
    structure_type: StructureType = "AUTO"
    key: Key | None = None

    @classmethod
    def of(cls, name: str, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO", key: Key | None = None) -> Self:
        """Builds a dynamic socket item from a Blender socket class."""
        return cls(name=name, socket_type=DATA_TYPES[base_socket(socket_type)], structure_type=structure_type, key=key)


class ZoneItems(ItemContent, frozen=True, kw_only=True):
    """Ordered item declarations for native zones, bundles, and closure evaluation."""

    sections: tuple[tuple[ZoneSection, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, section: ZoneSection, items: Iterable[SocketItem], /) -> Self:
        """Declares one native item section."""
        return cls(sections=((section, tuple(items)),))

    @property
    @override
    def digest_form(self) -> object:
        """Stable expression input, independent of native socket allocation."""
        return tuple((section.value, items) for section, items in self.sections)

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def same(item: NativeSocketItem, wanted: SocketItem) -> bool:
            return item.name == wanted.name and item.socket_type == wanted.socket_type and getattr(item, "structure_type", wanted.structure_type) == wanted.structure_type

        def matches(section: ZoneSection, expected: tuple[SocketItem, ...]) -> Outcome[bool]:
            match getattr(live, section.value, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=section.value))
                case collection:
                    return Ok(len(collection) == len(expected) and all(starmap(same, zip(collection, expected, strict=True))))

        return accumulated(starmap(matches, self.sections)).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
        refused = partial(Fault.of, HostReason.REFUSED, live)

        def write_section(section: ZoneSection, expected: tuple[SocketItem, ...]) -> Outcome[None]:
            match getattr(live, section.value, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=section.value))
                case collection:
                    try:
                        matched = indexed_items(collection, expected)
                        retained = frozenset(matched)
                        seq.iter(lambda index: collection.remove(collection[index]))(index for index in reversed(range(len(collection))) if index not in retained)
                        existing = tuple(sorted(index for index in retained if index is not None))

                        def append(index: int, wanted: SocketItem) -> int:
                            collection.new(wanted.socket_type, wanted.name)
                            return ~index

                        added = tuple(append(index, expected[index]) for index, held in enumerate(matched) if held is None)
                        ordered_items((*existing, *added), (~index if found is None else found for index, found in enumerate(matched)), collection.move)
                        return accumulated(
                            written(item, ("structure_type",), wanted.structure_type)
                            for item, wanted in zip(collection, expected, strict=True)
                            if getattr(item, "structure_type", wanted.structure_type) != wanted.structure_type
                        ).map(lambda _: None)
                    except (RuntimeError, TypeError, ValueError) as error:
                        return Error(refused(error))

        return accumulated(starmap(write_section, self.sections)).map(lambda _: None)

    def addressed(self, target: bpy.types.Node, /, *, output: bool) -> Mapping[str, str]:
        """Maps declared keys to native identifiers on one side of either paired node."""
        sockets = tuple(target.outputs if output else target.inputs)
        declarations = dict(self.sections)
        return {
            item.key or item.name: identifier
            for section, prefix in side_sections(target, output=output)
            if (items := declarations.get(section)) is not None
            for identifier, item in zip((socket.identifier for socket in sockets if socket.identifier.startswith(prefix)), items)
        }

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return {**self.addressed(live, output=True), **self.addressed(live, output=False)}

    @override
    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        return {output: self.addressed(live, output=output) for output in (False, True)}


class ZonePair(msgspec.Struct, frozen=True, kw_only=True):
    """Native input and output nodes paired by Blender."""

    input_key: Key
    output_key: Key


# --- [OPERATIONS] ---------------------------------------------------------------------------


def side_sections(target: bpy.types.Node, *, output: bool) -> tuple[tuple[ZoneSection, str], ...]:
    match target, output:
        case bpy.types.GeometryNodeRepeatOutput() | bpy.types.GeometryNodeRepeatInput(), _:
            return ((ZoneSection.REPEAT, "Item_"),)
        case bpy.types.GeometryNodeSimulationOutput() | bpy.types.GeometryNodeSimulationInput(), _:
            return ((ZoneSection.STATE, "Item_"),)
        case (bpy.types.NodeClosureOutput(), False) | (bpy.types.NodeEvaluateClosure(), True):
            return ((ZoneSection.OUTPUT, "Item_"),)
        case (bpy.types.NodeClosureInput(), True) | (bpy.types.NodeEvaluateClosure(), False):
            return ((ZoneSection.INPUT, "Item_"),)
        case (bpy.types.NodeCombineBundle(), False) | (bpy.types.NodeSeparateBundle(), True):
            return ((ZoneSection.BUNDLE, "Item_"),)
        case bpy.types.GeometryNodeForeachGeometryElementInput(), _:
            return ((ZoneSection.INPUT, "Input_"),)
        case bpy.types.GeometryNodeForeachGeometryElementOutput(), _:
            return ((ZoneSection.MAIN, "Main_"), (ZoneSection.GENERATION, "Generation_"))
        case _:
            return ()


def indexed_items(live: Iterable[NativeSocketItem], expected: Iterable[SocketItem], /) -> tuple[int | None, ...]:
    return matched_items((((item.name, item.socket_type), index) for index, item in enumerate(live)), ((item.name, item.socket_type) for item in expected))


__all__ = ["SocketItem", "ZoneItems", "ZonePair", "ZoneSection"]
