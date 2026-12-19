"""Declarative nodes, links, and graph composition."""

from collections.abc import Iterable, Iterator, Mapping
from functools import reduce
from itertools import groupby
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome

from ..data.lifecycle.identity import Key
from ..data.rna.descriptors import Value
from ..data.rna.paths import RnaPath
from ..errors import HostReason
from .content import Content
from .zones import ZonePair

# --- [TYPES] --------------------------------------------------------------------------------

type GraphTree = bpy.types.CompositorNodeTree | bpy.types.GeometryNodeTree | bpy.types.ShaderNodeTree


type Members = Mapping[str | RnaPath, Value]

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


class Membered(msgspec.Struct, frozen=True, kw_only=True):
    """Record holding RNA members under their paths, an identifier given as its one-step path."""

    members: Members = MappingProxyType({})

    def __post_init__(self) -> None:
        """Stores normalized RNA paths."""
        msgspec.structs.force_setattr(self, "members", member_paths(self.members))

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


class FrameNode(Membered, frozen=True, kw_only=True):
    """Frame node members and framed nodes."""

    nodes: Mapping[Key, "Node | FrameNode"] = MappingProxyType({})


class Graph(Membered, frozen=True, kw_only=True):
    """Desired contents of one node tree, including nodes, links, and Blender 5.4 zone pairs."""

    kind: type[GraphTree]
    nodes: Mapping[Key, Node | FrameNode] = MappingProxyType({})
    links: tuple[Link, ...] = ()
    zones: tuple[ZonePair, ...] = ()

    @property
    def placed(self) -> dict[Key, tuple[Node, Option[Key]]]:
        """Node and parent frame key per key in preorder, frames as `NodeFrame` nodes."""

        def rows(key: Key, node: Node | FrameNode, parent: Option[Key], /) -> Iterator[tuple[Key, tuple[Node, Option[Key]]]]:
            match node:
                case FrameNode(members=members, nodes=inner):
                    yield key, (Node(kind=bpy.types.NodeFrame, members=members), parent)
                    yield from (row for name, child in inner.items() for row in rows(name, child, Some(key)))
                case Node():
                    yield key, (node, parent)

        return dict(row for key, node in self.nodes.items() for row in rows(key, node, NOTHING))

    @property
    def contents(self) -> dict[Key, Content]:
        """Content each placed node holds, by key."""
        return {key: content for key, (node, _) in self.placed.items() for content in node.content.to_list()}

    @classmethod
    def merged(cls, kind: type[GraphTree], parts: Iterable["Graph"]) -> Outcome["Graph"]:
        """Joins graph parts of one tree class purely via comprehensions, keeping one node per key, each link once, and conflict-free zone pairs."""
        held = tuple(parts)
        entries = tuple((key, item) for part in held for key, item in part.nodes.items())
        key_order = tuple(dict.fromkeys(key for key, _ in entries))
        grouped = {key: tuple(item for _, item in group) for key, group in groupby(sorted(entries, key=lambda row: row[0]), key=lambda row: row[0])}

        def distinct_items(items: tuple[Node | FrameNode, ...]) -> tuple[Node | FrameNode, ...]:
            return reduce(lambda acc, item: acc if any(prev == item for prev in acc) else (*acc, item), items, ())

        node_checks = accumulated(
            Ok((key, unique[0])) if len(unique) == 1 else Error(Fault.of(HostReason.REFUSED, f"Graph.nodes[{key!r}]", ValueError(f"{len(unique)} different nodes share key {key!r}")))
            for key in key_order
            for unique in (distinct_items(grouped[key]),)
        )
        zone_list = tuple(dict.fromkeys(zone for part in held for zone in part.zones))
        zone_inputs = {key: tuple(z for _, z in group) for key, group in groupby(sorted(((z.input_key, z) for z in zone_list), key=lambda row: row[0]), key=lambda row: row[0])}
        zone_checks = accumulated(
            Ok(pairs[0]) if len(pairs) == 1 else Error(Fault.of(HostReason.REFUSED, f"Graph.zones[{key!r}]", ValueError(f"Zone input {key!r} pairs with multiple outputs")))
            for key, pairs in zone_inputs.items()
        )
        return combined(
            lambda nodes, _: cls(
                kind=kind,
                members={path: value for part in held for path, value in part.paths.items()},
                nodes=dict(nodes),
                links=tuple(dict.fromkeys(link for part in held for link in part.links)),
                zones=zone_list,
            ),
            node_checks,
            zone_checks,
        )


# --- [OPERATIONS] ---------------------------------------------------------------------------


def member_paths(members: Members) -> Mapping[RnaPath, Value]:
    """Returns members by RNA path, an identifier as its one-step path."""
    return MappingProxyType({(key,) if isinstance(key, str) else key: value for key, value in members.items()})


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["INPUTS", "OUTPUTS", "RESULT", "End", "FrameNode", "Graph", "GraphTree", "Link", "Membered", "Members", "Node", "member_paths"]
