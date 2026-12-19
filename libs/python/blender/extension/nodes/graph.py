"""Declarative nodes, links, and graph composition."""

from collections import defaultdict
from collections.abc import Hashable, Iterable, Mapping
from functools import cached_property
from itertools import count
from pathlib import Path
from types import MappingProxyType
from typing import Final

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, Some
import msgspec
import numpy

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.stores import content_hash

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
    """One link occurrence between two ends."""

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


class Graph(Membered, frozen=True, kw_only=True, dict=True):
    """Desired contents of one node tree, including nodes, links, and zone pairs."""

    kind: type[GraphTree]
    nodes: Mapping[Key, Node] = MappingProxyType({})
    links: tuple[Link, ...] = ()
    zones: tuple[ZonePair, ...] = ()

    @property
    def contents(self) -> dict[Key, Content]:
        """Content each placed node holds, by key."""
        return {key: content for key, node in self.nodes.items() for content in node.content.to_list()}

    @cached_property
    def digest_form(self) -> bytes:
        """Fingerprint of the topology and content, independent of node inventory order."""
        declarations = tuple(
            (
                key,
                node.kind.__name__,
                ordered_members(node.paths),
                tuple(node.inputs.items()),
                tuple(node.outputs.items()),
                node.content.map(lambda content: content.digest_form).to_optional(),
                node.parent,
            )
            for key, node in sorted(self.nodes.items())
        )
        return content_hash(Graph, encode((self.kind.__name__, ordered_members(self.paths), declarations, self.links, self.zones)))

    @classmethod
    def merged(cls, kind: type[GraphTree], parts: Iterable["Graph"] = (), *, nodes: Iterable[tuple[Key, Node]] = (), links: Iterable[Link] = (), zones: Iterable[ZonePair] = ()) -> Outcome["Graph"]:
        """Joins graph parts, keeping link occurrences in declaration order and coalescing shared occurrences across parts."""
        held = tuple(parts)
        entries = (*(item for part in held for item in part.nodes.items()), *nodes)
        paired = tuple(dict.fromkeys((*(pair for part in held for pair in part.zones), *zones)))

        def competing[K: Hashable, T](rows: tuple[tuple[K, T], ...], index: Mapping[K, T], member: str, /) -> Iterable[Fault]:
            return (fault for key in dict.fromkeys(key for key, value in rows if value != index[key]) for fault in Fault.of(Reason.OUTSIDE, kind, key, member=member))

        by_key = dict(entries)
        zone_inputs = tuple((zone.input_key, zone.output_key) for zone in paired)
        zone_outputs = tuple((output, entry) for entry, output in zone_inputs)
        faults = (
            *(fault for part in held if part.kind is not kind for fault in Fault.of(Reason.OUTSIDE, kind, part.kind, member="tree kind")),
            *competing(entries, by_key, "distinct node keys"),
            *competing(zone_inputs, dict(zone_inputs), "one output per zone input"),
            *competing(zone_outputs, dict(zone_outputs), "one input per zone output"),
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
                        links=tuple(link for link, _ in dict.fromkeys(occurrence for part in (*(part.links for part in held), links) for occurrence in occurrences(part))),
                        zones=paired,
                    )
                )


# --- [OPERATIONS] ---------------------------------------------------------------------------


def member_paths(members: Members) -> Mapping[RnaPath, Value]:
    """Returns members by RNA path, an identifier as its one-step path."""
    return MappingProxyType({(key,) if isinstance(key, str) else key: value for key, value in members.items()})


def ordered_members(members: Mapping[RnaPath, Value]) -> tuple[tuple[RnaPath, Value], ...]:
    """Orders RNA member paths with string and integer steps canonically."""
    return tuple(sorted(members.items(), key=lambda pair: msgspec.msgpack.encode(pair[0])))


def encode(value: object, /) -> bytes:
    """Encodes graph declarations using portable names for their native references."""

    def native(obj: object) -> object:
        match obj:
            case bpy.types.ID():
                return ("bpy.types.ID", type(obj).__name__, obj.name, obj.library.filepath if obj.library is not None else "")
            case type():
                return obj.__name__
            case Path():
                return ("Path", str(obj))
            case numpy.generic():
                return obj.item()
            case Some(some=value):
                return ("Some", value)
            case Nothing():
                return None
            case Mapping():
                return dict(obj)
            case _:
                raise TypeError(f"Unsupported graph declaration value {type(obj).__name__}")

    return msgspec.msgpack.encode(value, order="deterministic", enc_hook=native)


def occurrences(links: Iterable[Link], /) -> Iterable[tuple[Link, int]]:
    indices: defaultdict[Link, count[int]] = defaultdict(count)
    return ((link, next(indices[link])) for link in links)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["INPUTS", "OUTPUTS", "RESULT", "End", "Graph", "GraphTree", "Link", "Members", "Node", "encode", "member_paths", "ordered_members"]
