"""Dynamic socket declarations, bundles, and paired zones."""

from collections.abc import Iterable, Mapping
from functools import partial
from itertools import starmap
from typing import override, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import written
from ..errors import HostReason
from .content import ItemContent
from .items import matched_items, ordered_items
from .sockets import base_socket, DATA_TYPES, node_side_sockets, StructureType

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] -------------------------------------------------------------------------------


class SocketItem(msgspec.Struct, frozen=True, kw_only=True):
    """Dynamic socket item declared on Blender 5.4 zone outputs, closures, or bundles."""

    name: str
    socket_type: "rna_enums.NodeSocketDataTypeItems"
    structure_type: StructureType = "AUTO"

    @classmethod
    def of(cls, name: str, socket_type: type[bpy.types.NodeSocket], /, *, structure_type: StructureType = "AUTO") -> Self:
        """Builds a dynamic socket item from a Blender `NodeSocket` class."""
        return cls(name=name, socket_type=DATA_TYPES[base_socket(socket_type)], structure_type=structure_type)


class ZoneItems(ItemContent, frozen=True, kw_only=True):
    """Ordered dynamic socket item sections for Blender 5.4 Repeat, Closure, Simulation, ForEach, and Bundle nodes."""

    sections: tuple[tuple[str, tuple[SocketItem, ...]], ...]

    @classmethod
    def of(cls, collection: str, items: Iterable[SocketItem], /) -> Self:
        """Builds a single-section `ZoneItems` for `collection` (e.g. `repeat_items`, `bundle_items`, `state_items`)."""
        return cls(sections=((collection, tuple(items)),))

    def side_positions(self, holder: bpy.types.Node, target: bpy.types.Node, *, output: bool) -> Mapping[int, str]:
        """Retained socket identifiers by position after updating one side."""
        sockets = target.outputs if output else target.inputs
        identifiers = tuple(socket.identifier for socket in sockets if socket.enabled and not isinstance(socket, bpy.types.NodeSocketVirtual))
        match section_name(target, output=output):
            case Some(None):
                return dict(enumerate(identifiers))
            case Some(str(member)) if member in (sections := dict(self.sections)) and (collection := getattr(holder, member, None)) is not None:
                live = tuple(collection)
                first_dynamic = len(identifiers) - len(live)
                future = indexed_items(live, sections[member]) if first_dynamic >= 0 else ()
                return {
                    **dict(enumerate(identifiers[:first_dynamic] if first_dynamic >= 0 else ())),
                    **{index: identifiers[first_dynamic + source] for index, source in enumerate(future, first_dynamic) if source is not None},
                }
            case _:
                return {}

    @override
    def holds(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[bool]:
        def item_matches(live_item: object, wanted: SocketItem) -> bool:
            return (
                getattr(live_item, "name", None) == wanted.name
                and getattr(live_item, "socket_type", None) == wanted.socket_type
                and (not hasattr(live_item, "structure_type") or getattr(live_item, "structure_type", None) == wanted.structure_type)
            )

        return accumulated(
            option
            .of_optional(getattr(live, member, None))
            .to_result_with(lambda: Fault.of(Reason.ABSENT, live, member=member))
            .map(lambda collection: len(collection) == len(expected) and all(starmap(item_matches, zip(collection, expected, strict=True))))
            for member, expected in self.sections
        ).map(all)

    @override
    def write(self, live: bpy.types.Node, identity: Identity, /) -> Outcome[None]:
        refused = partial(Fault.of, HostReason.REFUSED, live)

        def write_section(collection_name: str, expected: tuple[SocketItem, ...]) -> Outcome[None]:
            match getattr(live, collection_name, None):
                case None:
                    return Error(Fault.of(Reason.ABSENT, live, member=collection_name))
                case collection:
                    try:
                        matched = indexed_items(tuple(collection), expected)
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

    @override
    def sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[str, str]:
        return {**node_side_sockets(live.outputs), **node_side_sockets(live.inputs)}

    @override
    def directed_sockets(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[str, str]]:
        return {False: node_side_sockets(live.inputs), True: node_side_sockets(live.outputs)}

    @override
    def positions(self, live: bpy.types.Node, identity: Identity, /) -> Mapping[bool, Mapping[int, str]]:
        return {False: self.side_positions(live, live, output=False), True: self.side_positions(live, live, output=True)}

    def paired_positions(self, output_node: bpy.types.Node, input_node: bpy.types.Node, /) -> Mapping[bool, Mapping[int, str]]:
        """Returns retained future-position socket identifiers on a paired zone input node, empty when not yet paired to `output_node`."""
        return {output: self.side_positions(output_node, input_node, output=output) if getattr(input_node, "paired_output", None) == output_node else {} for output in (False, True)}


class ZonePair(msgspec.Struct, frozen=True, kw_only=True):
    """First-class Blender 5.4 zone pairing linking a zone input node (`GeometryNodeRepeatInput`, `NodeClosureInput`, `GeometryNodeSimulationInput`, `GeometryNodeForeachGeometryElementInput`) to its paired output node via `pair_with_output`."""

    input_key: Key
    output_key: Key


# --- [OPERATIONS] ---------------------------------------------------------------------------


def section_name(target: bpy.types.Node, *, output: bool) -> Option[str | None]:
    match target, output:
        case bpy.types.GeometryNodeRepeatOutput() | bpy.types.GeometryNodeRepeatInput(), _:
            return Some("repeat_items")
        case bpy.types.GeometryNodeSimulationOutput() | bpy.types.GeometryNodeSimulationInput(), _:
            return Some("state_items")
        case (bpy.types.NodeClosureOutput(), False) | (bpy.types.NodeEvaluateClosure(), True):
            return Some("output_items")
        case (bpy.types.NodeClosureInput(), True) | (bpy.types.NodeEvaluateClosure(), False):
            return Some("input_items")
        case (bpy.types.NodeCombineBundle(), False) | (bpy.types.NodeSeparateBundle(), True):
            return Some("bundle_items")
        case bpy.types.NodeClosureOutput() | bpy.types.NodeCombineBundle(), True:
            return Some(None)
        case bpy.types.NodeClosureInput() | bpy.types.NodeSeparateBundle(), False:
            return Some(None)
        case _:
            return NOTHING


def indexed_items(live: Iterable[object], expected: Iterable[SocketItem], /) -> tuple[int | None, ...]:
    return matched_items((((getattr(item, "name", None), getattr(item, "socket_type", None)), index) for index, item in enumerate(live)), ((item.name, item.socket_type) for item in expected))


# --- [EXPORTS] ------------------------------------------------------------------------------


__all__ = ["SocketItem", "ZoneItems", "ZonePair"]
