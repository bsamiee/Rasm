"""Declarative nodes, links, and graph composition."""

from collections.abc import Iterable, Mapping
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ..data.lifecycle.identity import Key
from ..data.rna.descriptors import Value
from ..data.rna.paths import RnaPath
from .content import Content
from .zones import ZonePair

# --- [TYPES] --------------------------------------------------------------------------------

type GraphTree = bpy.types.CompositorNodeTree | bpy.types.GeometryNodeTree | bpy.types.ShaderNodeTree


type Members = Mapping[str | RnaPath, Value] | Mapping[RnaPath, Value] | Mapping[str, Value]

# --- [CONSTANTS] ----------------------------------------------------------------------------

INPUTS: Final[Key] = "inputs"


OUTPUTS: Final[Key] = "outputs"


RESULT: Final[Key] = "result"

# --- [MODELS] -------------------------------------------------------------------------------


class End(msgspec.Struct, frozen=True, kw_only=True):
    """Link end at node key and socket address: identifier, item key, item name, or enabled position."""

    node: Key
    socket: str | int = "Value"


class Link(msgspec.Struct, frozen=True, kw_only=True):
    """Declared link between two ends, equal links one link."""

    source: End
    target: End
    muted: bool | None = None


class Membered(msgspec.Struct, frozen=True, kw_only=True):
    """Record holding RNA members under their paths, an identifier given as its one-step path."""

    members: Members = MappingProxyType({})

    @property
    def paths(self) -> Mapping[RnaPath, Value]:
        """Members by RNA path."""
        return member_paths(self.members)


class Node(Membered, frozen=True, kw_only=True):
    """Desired node with members by path and socket values by address."""

    kind: type[bpy.types.Node]
    inputs: Mapping[str | int, Value] = MappingProxyType({})
    outputs: Mapping[str | int, Value] = MappingProxyType({})
    content: Option[Content] = NOTHING
    parent: Key | None = None


class Graph(Membered, frozen=True, kw_only=True):
    """Desired contents of one node tree, including nodes, links, and Blender 5.4 zone pairs."""

    kind: type[GraphTree]
    nodes: Mapping[Key, Node] = MappingProxyType({})
    links: tuple[Link, ...] = ()
    zones: tuple[ZonePair, ...] = ()

    @property
    def contents(self) -> dict[Key, Content]:
        """Content each placed node holds, by key."""
        return {key: content for key, node in self.nodes.items() for content in node.content.to_list()}

    @classmethod
    def merged(cls, kind: type[GraphTree], parts: Iterable["Graph"] = (), *, nodes: Iterable[tuple[Key, Node]] = (), links: Iterable[Link] = (), zones: Iterable[ZonePair] = ()) -> Outcome["Graph"]:
        """Joins graph parts of one tree class purely via comprehensions, keeping one node per key, each link once, and conflict-free zone pairs."""
        held = tuple(parts)
        entries = (*(item for part in held for item in part.nodes.items()), *nodes)
        by_key = dict(entries)
        paired = tuple(dict.fromkeys((*(pair for part in held for pair in part.zones), *zones)))
        zone_targets = {zone.input_key: zone.output_key for zone in paired}
        zone_sources = {zone.output_key: zone.input_key for zone in paired}
        collisions = tuple(dict.fromkeys(key for key, node in entries if node != by_key[key]))
        conflicts = tuple(dict.fromkeys(zone.input_key for zone in paired if zone_targets[zone.input_key] != zone.output_key))
        conflicting_outputs = tuple(dict.fromkeys(zone.output_key for zone in paired if zone_sources[zone.output_key] != zone.input_key))
        faults = (
            *(fault for part in held if part.kind is not kind for fault in Fault.of(Reason.OUTSIDE, kind, part.kind, member="tree kind")),
            *(fault for key in collisions for fault in Fault.of(Reason.OUTSIDE, kind, key, member="distinct node keys")),
            *(fault for key in conflicts for fault in Fault.of(Reason.OUTSIDE, kind, key, member="one output per zone input")),
            *(fault for key in conflicting_outputs for fault in Fault.of(Reason.OUTSIDE, kind, key, member="one input per zone output")),
        )
        match faults:
            case (first, *rest):
                return Error((first, *rest))
            case _:
                return Ok(
                    cls(
                        kind=kind,
                        members={path: value for part in held for path, value in part.paths.items()},
                        nodes=by_key,
                        links=tuple(dict.fromkeys((*(link for part in held for link in part.links), *links))),
                        zones=paired,
                    )
                )


# --- [OPERATIONS] ---------------------------------------------------------------------------


def member_paths(members: Members) -> Mapping[RnaPath, Value]:
    """Returns members by RNA path, an identifier as its one-step path."""
    return MappingProxyType({(key,) if isinstance(key, str) else key: value for key, value in members.items()})


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["INPUTS", "OUTPUTS", "RESULT", "End", "Graph", "GraphTree", "Link", "Members", "Node", "member_paths"]
