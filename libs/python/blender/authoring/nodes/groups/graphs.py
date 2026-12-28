"""Nodes, links and zones of one tree as declarations, and the graph expressions come to."""

from collections import defaultdict
from collections.abc import Hashable, Iterable, Iterator, Mapping
from functools import cache, cached_property
from graphlib import TopologicalSorter
from itertools import chain, count, starmap
from pathlib import Path
from types import MappingProxyType
from typing import Final, override, Self

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, Some
import msgspec
import numpy

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.simplification import CHANNELS, fitted, input_shape, Inputs, shorter
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.settings.contents import Membered, NodeContent
from rasm.nodes.trees.editing import group_tree, node_class
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

INPUTS: Final[Identifier] = "inputs"
OUTPUTS: Final[Identifier] = "outputs"
RESULT: Final[Identifier] = "result"

# --- [TYPES] ----------------------------------------------------------------------------


class ZonePair(msgspec.Struct, frozen=True, kw_only=True):
    """Native input and output nodes paired by Blender."""

    input_key: Identifier
    output_key: Identifier


class End(msgspec.Struct, frozen=True, kw_only=True):
    """Link end at node key and socket address: identifier, item key, item name, or enabled position."""

    node: Identifier
    socket: str | int = "Value"


class Link(msgspec.Struct, frozen=True, kw_only=True):
    """One link occurrence between two ends."""

    source: End
    target: End
    muted: bool | None = None


class Node(Membered, frozen=True, kw_only=True):
    """Desired node with members by path and socket values by address."""

    kind: type[bpy.types.Node]
    inputs: Mapping[str | int, Value] = MappingProxyType({})
    outputs: Mapping[str | int, Value] = MappingProxyType({})
    content: Option[NodeContent] = NOTHING
    parent: Identifier | None = None
    derived: bool = False
    """Whether the key comes from what the node holds, so an edit gives the same step another key."""


class Graph(Membered, frozen=True, kw_only=True, dict=True):
    """Desired contents of one node tree, including nodes, links, and zone pairs."""

    kind: type[bpy.types.NodeTree]
    nodes: Mapping[Identifier, Node] = MappingProxyType({})
    links: tuple[Link, ...] = ()
    zones: tuple[ZonePair, ...] = ()

    @staticmethod
    def of(kind: type[bpy.types.NodeTree], /, *roots: Expr) -> Outcome["Graph"]:
        """Lowers expressions into one graph, sharing value nodes and leaving out those that change nothing, private occurrences, keyed nodes and kept roots staying.

        Returns:
            The graph, a fault for a tree class that has no nodes for expressions or for two
            declarations under one key.
        """
        return _lowered(kind, roots)

    @classmethod
    def merged(
        cls,
        kind: type[bpy.types.NodeTree],
        parts: Iterable["Graph"] = (),
        *,
        members: Mapping[str, Value] = MappingProxyType({}),
        nodes: Iterable[tuple[Identifier, Node]] = (),
        links: Iterable[Link] = (),
        zones: Iterable[ZonePair] = (),
    ) -> Outcome["Graph"]:
        """Compose graph parts, preserving link occurrences and applying final tree member overrides."""
        held = (*parts, cls(kind=kind, members=members, links=tuple(links), zones=tuple(zones)))
        entries = (*(item for part in held for item in part.nodes.items()), *nodes)
        pairs = tuple(dict.fromkeys(pair for part in held for pair in part.zones))

        def competing[K: Hashable, T](rows: tuple[tuple[K, T], ...], member: str, /) -> Iterator[Outcome[None]]:
            index = dict(rows)
            return (Error(Fault.of(Reason.OUTSIDE, kind, key, member=member)) for key in dict.fromkeys(key for key, value in rows if value != index[key]))

        def composed(_: object) -> "Graph":
            overrides = {path: value for part in held for path, value in part.members.items()}
            unique = dict.fromkeys(occurrence for part in held for occurrence in occurrences(part.links))
            return cls(kind=kind, members=overrides, nodes=dict(entries), links=tuple(link for link, _ in unique), zones=pairs)

        conflicts = chain(
            (Error(Fault.of(Reason.OUTSIDE, kind, part.kind, member="tree kind")) for part in held if part.kind is not kind),
            competing(entries, "distinct node keys"),
            competing(tuple((zone.input_key, zone.output_key) for zone in pairs), "one output per zone input"),
            competing(tuple((zone.output_key, zone.input_key) for zone in pairs), "one input per zone output"),
        )
        return accumulated(conflicts).map(composed)

    @property
    def contents(self) -> dict[Identifier, NodeContent]:
        """Content each placed node holds, by key."""
        return {key: content for key, node in self.nodes.items() for content in node.content.to_list()}

    @cached_property
    def digest_form(self) -> bytes:
        """Fingerprint of the topology and content, independent of node inventory order."""
        declarations = tuple(
            (key, node.kind.__name__, node.members, tuple(node.inputs.items()), tuple(node.outputs.items()), node.content.map(lambda content: content.digest_form).to_optional(), node.parent)
            for key, node in sorted(self.nodes.items())
        )
        return content_hash(Graph, encode((self.kind.__name__, self.members, declarations, self.links, self.zones)))

    @cached_property
    def steps(self) -> Mapping[Identifier, ContentHash]:
        """Hash of the declaration of each node, its links left out."""
        contents = {key: content.digest_form for key, content in self.contents.items()}
        rows = ((key, (node.kind.__name__, node.members, tuple(node.inputs.items()), tuple(node.outputs.items()), contents.get(key), node.parent, node.derived)) for key, node in self.nodes.items())
        return {key: digest(Node, row) for key, row in rows}


class GroupDefinition(NodeContent, frozen=True, kw_only=True):
    """What a node group is made from, and the tree it is stored as."""

    key: Identifier
    name: str
    graph: Graph
    interface: Interface = Interface()
    saved: Persistence = Persistence.USED
    single: bool = True
    reuse_imports: bool = False
    versioned: bool = False

    @property
    def ownership(self) -> Ownership[bpy.types.NodeTree]:
        """Native ownership of the generated definition."""
        return Ownership(kind=self.graph.kind, key=self.key, persistence=self.saved, single=self.single)

    @property
    @override
    def digest_form(self) -> object:
        return (self.key, self.saved, self.single, self.graph.digest_form, self.interface)

    @property
    @override
    def node_form(self) -> object:
        return (self.key, self.graph.kind.__name__, self.single)

    def imported_ownership(self) -> tuple[Ownership[bpy.types.NodeTree], ...]:
        """Returns this definition and descendant ownership rows that opt into import reuse."""
        own = (self.ownership,) if self.reuse_imports else ()
        return tuple(dict.fromkeys((*own, *(row for group in self.graph.contents.values() if isinstance(group, GroupDefinition) for row in group.imported_ownership()))))

    def version(self) -> Self:
        """The definition under a key that ends in a hash of its content, down to the groups inside it, whose tree no later edit touches."""
        if self.versioned:
            return self

        def kept(node: Node, /) -> Node:
            return msgspec.structs.replace(node, content=node.content.map(lambda content: content.version() if isinstance(content, GroupDefinition) else content))

        nodes = MappingProxyType({key: kept(node) for key, node in self.graph.nodes.items()})
        held = msgspec.structs.replace(self, graph=msgspec.structs.replace(self.graph, nodes=nodes), versioned=True)
        return msgspec.structs.replace(held, key=f"{self.key}_{content_hash(GroupDefinition, encode(held.digest_form)).hex()[:16]}")

    @property
    @override
    def outputs(self) -> Mapping[str | int, tuple[type[bpy.types.NodeSocket], StructureType]]:
        ports = enumerate(self.interface.socket_items("OUTPUT"))
        return {address: (port.refined, port.structure_type or "AUTO") for index, port in ports for address in (index, port.key)}

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return Ok(group_tree(live).bind(lambda tree: self.ownership.tag(namespace, tree)).is_some())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXPRESSIONS]


def _lowered(tree: type[bpy.types.NodeTree], roots: tuple[Expr, ...], /) -> Outcome[Graph]:
    shader = tree is bpy.types.ShaderNodeTree

    def stated(expr: Expr) -> tuple[tuple[str | int, Input], ...]:
        """Inputs the tree's own node class holds, shader trees combining no opacity."""
        return tuple(row for row in expr.inputs if CHANNELS.get(row[0]) != CHANNELS["Alpha"]) if shader and expr.kind is bpy.types.ShaderNodeCombineColor else expr.inputs

    @cache
    def settled(expr: Expr) -> Input:
        match None if expr.key.is_some() else shorter(expr, operands, shader=shader):
            case Expr(socket_type=shape) as found if shape is expr.socket_type:
                return settled(found)
            case None | Expr():
                return expr
            case constant:
                return constant

    @cache
    def operands(expr: Expr) -> tuple[tuple[str | int, Input], ...]:
        """Keep a literal thickness as the socket default and supply the link the material output reads."""
        values = tuple((address, fitted(settled(term), input_shape(expr, address)) if isinstance(term, Expr) else term) for address, term in stated(expr))
        if expr.kind is bpy.types.ShaderNodeOutputMaterial:
            thickness = (
                (address, Expr(kind=bpy.types.ShaderNodeValue, members={"outputs[0].default_value": float(value)}))
                for address, value in values
                if address in {"Thickness", 3} and isinstance(value, int | float)
            )
            return (*values, *thickness)
        return values

    def arranged(seeds: Iterable[Expr], inputs: Inputs) -> tuple[tuple[Expr, ...], tuple[Expr, ...]]:
        def sources(expr: Expr) -> tuple[Expr, ...]:
            return (*(term for _, term in inputs(expr.occurrence) if isinstance(term, Expr)), *expr.occurrence.paired.to_list())

        views = tuple(reachable(seeds, lambda expr: sources(expr) + expr.kept))
        return views, tuple(TopologicalSorter({expr.occurrence: tuple(source.occurrence for source in sources(expr)) for expr in views}).static_order())

    views, upstream_first = arranged(roots, stated)
    simplest = {expr: operands(expr) for expr in upstream_first}
    _, order = arranged((*roots, *(root for view in views for root in (*view.kept, *((view,) if view.key.is_some() else ())))), lambda expr: simplest[expr] if expr in simplest else operands(expr))

    indices: defaultdict[tuple[type[bpy.types.Node], object], count[int]] = defaultdict(count)
    regions = {
        region: next(indices[expr.kind, expr.content.map(lambda content: content.node_form).to_optional()])
        for region, expr in {expr.region: expr for expr in order if expr.region is not None and expr.key.is_none()}.items()
    }

    @cache
    def wired(expr: Expr) -> tuple[tuple[str | int, End | Value], ...]:
        return tuple((address, End(node=keyed(term.occurrence), socket=term.socket) if isinstance(term, Expr) else term) for address, term in operands(expr))

    @cache
    def declaration(expr: Expr) -> tuple[object, ...]:
        return (
            expr.kind.__name__,
            expr.members,
            wired(expr),
            expr.content.map(lambda content: content.node_form).to_optional(),
            expr.paired.map(lambda partner: keyed(partner.occurrence)).to_optional(),
        )

    @cache
    def keyed(expr: Expr) -> Identifier:
        match expr.key:
            case Some(key):
                return key
            case _:
                return f"n{content_hash(Expr, encode((*declaration(expr), *(() if expr.region is None else (regions[expr.region],))))).hex()}"

    def signature(expr: Expr) -> tuple[object, ...]:
        return expr.region, declaration(expr), expr.content.map(lambda content: content.digest_form).to_optional()

    placed = {keyed(expr): expr for expr in order}
    clashing = tuple(dict.fromkeys(key for expr in order if (held := placed[key := keyed(expr)]) is not expr and signature(held) != signature(expr)))
    if clashing:
        return Error(Fault.of(Reason.OUTSIDE, tree, clashing, member="distinct expression declarations"))

    def claimed(key: Identifier, expr: Expr) -> Outcome[tuple[Identifier, Node]]:
        literals = {address: term for address, term in wired(expr) if not isinstance(term, End)}
        return node_class(tree, expr.kind).map(lambda kind: (key, Node(kind=kind, members=expr.members, inputs=literals, content=expr.content, derived=expr.key.is_none())))

    links = (Link(source=term, target=End(node=key, socket=address)) for key, expr in placed.items() for address, term in wired(expr) if isinstance(term, End))
    zones = (ZonePair(input_key=keyed(partner.occurrence), output_key=key) for key, expr in placed.items() for partner in expr.paired.to_list())
    return accumulated(starmap(claimed, placed.items())).bind(lambda nodes: Graph.merged(tree, nodes=nodes, links=links, zones=zones))


# --- [DIGESTS]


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


def digest(scope: type[object], *parts: object) -> ContentHash:
    """Hash of graph declarations, `scope` naming what they declare."""
    return content_hash(scope, encode(parts))


def occurrences(links: Iterable[Link], /) -> Iterable[tuple[Link, int]]:
    indices: defaultdict[Link, count[int]] = defaultdict(count)
    return ((link, next(indices[link])) for link in links)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INPUTS", "OUTPUTS", "RESULT", "End", "Graph", "Link", "Node", "ZonePair"]
