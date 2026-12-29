"""Nodes, links and zones of one tree as declarations, and the graph expressions come to."""

from collections import defaultdict
from collections.abc import Hashable, Iterable, Iterator, Mapping
from functools import cache, cached_property, reduce
from graphlib import TopologicalSorter
from itertools import chain, count
from pathlib import Path
from types import MappingProxyType
from typing import Final, override, Self

import bpy
from expression import Error, Nothing, Ok, Some
import msgspec
import numpy

from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.conditions import menu_switch, switch
from rasm.nodes.expressions.simplification import CHANNELS, fitted, input_shape, Inputs, shorter
from rasm.nodes.expressions.values import broadcast, Expr, Input
from rasm.nodes.interfaces.items import ItemCollection, MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import StructureType
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.settings.contents import NodeContent
from rasm.nodes.trees.editing import BUILT_TREES, group_tree, node_class
from rasm.records.faults import accumulated, combined, Fault, keyed, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped, reachable

# --- [VALUES] ---------------------------------------------------------------------------

INPUTS: Final[Identifier] = "inputs"
OUTPUTS: Final[Identifier] = "outputs"
RESULT: Final[Identifier] = "result"
COLORS: Final = frozenset({"Color", "Image"})
"""Names of the color input or output of a node that has a class of its own in each kind of tree."""
COORDINATES: Final = ("GENERATED", "POSITION", "UNIFORM_IMAGE_COORDINATES")
"""What a texture reads its place from while nothing is linked, in the order of `BUILT_TREES`."""

# --- [TYPES] ----------------------------------------------------------------------------


class End(msgspec.Struct, frozen=True, kw_only=True):
    """Link end at node key and socket address: identifier, item key, item name, or enabled position."""

    node: Identifier
    socket: str | int = "Value"


class Link(msgspec.Struct, frozen=True, kw_only=True):
    """One link occurrence between two ends."""

    source: End
    target: End
    muted: bool | None = None


class Node(msgspec.Struct, frozen=True, kw_only=True):
    """Desired node with members by path and socket values by address."""

    kind: type[bpy.types.Node]
    members: Mapping[str, Value] = MappingProxyType({})
    inputs: Mapping[str | int, Value] = MappingProxyType({})
    outputs: Mapping[str | int, Value] = MappingProxyType({})
    content: NodeContent | None = None
    parent: Identifier | None = None
    derived: bool = False
    """Whether the key comes from what the node holds, so an edit gives the same step another key."""


class Graph(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Desired contents of one node tree: its nodes, its links, and the output node each zone input is paired with."""

    kind: type[bpy.types.NodeTree]
    members: Mapping[str, Value] = MappingProxyType({})
    nodes: Mapping[Identifier, Node] = MappingProxyType({})
    links: tuple[Link, ...] = ()
    zones: Mapping[Identifier, Identifier] = MappingProxyType({})

    @staticmethod
    def of(tree: type[bpy.types.NodeTree], /, *roots: Expr) -> Outcome["Graph"]:
        """Lowers expressions into one graph, sharing value nodes and leaving out those that change nothing, private occurrences, keyed nodes and kept roots staying.

        Blender lets a menu reach one Menu Switch of a tree. One that several read reaches a switch of its own, whose outputs say what is chosen, and Switch nodes follow those.

        Returns:
            The graph, a fault for a tree class that has no nodes for expressions or for two
            declarations under one key.
        """
        shader = tree is bpy.types.ShaderNodeTree

        def stated(expr: Expr) -> tuple[tuple[str | int, Input], ...]:
            """Inputs the tree's own node class holds, shader trees combining no opacity."""
            return tuple(row for row in expr.inputs if CHANNELS.get(row[0]) != CHANNELS["Alpha"]) if shader and expr.kind is bpy.types.ShaderNodeCombineColor else expr.inputs

        def menu(expr: Expr) -> tuple[Expr, tuple[MenuItem, ...]] | None:
            """What a Menu Switch without a key chooses by, and between what."""
            match expr:
                case Expr(kind=bpy.types.GeometryNodeMenuSwitch, key=None, content=MenuItems(items=items), inputs=(("Menu", Expr() as read), *cases)) if items and len(cases) == len(items):
                    return read, items
                case _:
                    return None

        def source(read: Expr) -> tuple[object, str | int]:
            return read.key or read.occurrence, read.socket

        def chooser(readers: tuple[tuple[Expr, tuple[MenuItem, ...]], ...]) -> Expr:
            """One menu in order of first appearance, even where two switches list its items in different orders."""
            items = {item.address: item for _, cases in readers for item in cases}
            return menu_switch(readers[0][0], dict.fromkeys(items.values(), False), socket_type=bpy.types.NodeSocketBool)

        def gated(expr: Expr, shared: Expr, items: tuple[MenuItem, ...]) -> Input:
            """Reads the shared choice by item, keeping the branches where their inputs live, including inside a zone."""
            if expr.socket not in {"Output", 0}:
                address = ItemCollection.MENU.address(items[expr.socket - 1]) if isinstance(expr.socket, int) else expr.socket
                return shared.at(address, bpy.types.NodeSocketBool)
            branches = ((shared.at(ItemCollection.MENU.address(item), bpy.types.NodeSocketBool), value) for item, (_, value) in zip(items, expr.inputs[1:], strict=True))
            complete = isinstance(shared.content, MenuItems) and len(items) == len(shared.content.items)
            initial = broadcast(next(branches)[1], expr.socket_type) if complete else menu_switch(None, dict[MenuItem, Input](), socket_type=expr.socket_type)
            return reduce(lambda held, case: switch(case[0], held, case[1], socket_type=expr.socket_type), branches, initial)

        @cache
        def settled(expr: Expr) -> Input:
            if (read := menu(expr)) is not None and (shared := choosers.get(source(read[0]))) is not None and expr.occurrence is not shared:
                found = gated(expr, shared, read[1])
                return settled(found) if isinstance(found, Expr) else found
            match shorter(expr, operands, shader=shader) if expr.key is None else None:
                case Expr(socket_type=shape) as found if shape is expr.socket_type:
                    return settled(found)
                case None | Expr():
                    return expr
                case constant:
                    return constant

        @cache
        def operands(expr: Expr) -> tuple[tuple[str | int, Input], ...]:
            """States literals in as many lanes as their inputs hold. A literal thickness stays the socket default beside the link the material output reads."""
            shapes = ((address, term, input_shape(expr, address)) for address, term in stated(expr))
            values = tuple((address, fitted(settled(term), shape) if isinstance(term, Expr) else term if shape is None else broadcast(term, shape)) for address, term, shape in shapes)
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
                return (*(term for _, term in inputs(expr.occurrence) if isinstance(term, Expr)), *filter(None, (expr.occurrence.paired,)))

            views = tuple(reachable(seeds, lambda expr: sources(expr) + expr.kept))
            return views, tuple(TopologicalSorter({expr.occurrence: tuple(source.occurrence for source in sources(expr)) for expr in views}).static_order())

        views, upstream_first = arranged(roots, stated)
        read_menus = grouped((source(found[0]), found) for expr in upstream_first if (found := menu(expr)) is not None)
        choosers = {key: chooser(readers) for key, readers in read_menus.items() if len(readers) > 1}
        simplest = {expr: operands(expr) for expr in upstream_first}
        held = (root for view in views for root in (*view.kept, *(() if view.key is None else (view,))))
        _, order = arranged((*roots, *held), lambda expr: simplest[expr] if expr in simplest else operands(expr))

        def form(expr: Expr) -> object:
            return None if expr.content is None else expr.content.node_form

        indices: defaultdict[tuple[type[bpy.types.Node], object], count[int]] = defaultdict(count)
        regions = {region: next(indices[expr.kind, form(expr)]) for region, expr in {expr.region: expr for expr in order if expr.region is not None and expr.key is None}.items()}

        @cache
        def wired(expr: Expr) -> tuple[tuple[str | int, End | Value], ...]:
            return tuple((address, End(node=named(term.occurrence), socket=term.socket) if isinstance(term, Expr) else term) for address, term in operands(expr))

        @cache
        def declaration(expr: Expr) -> tuple[object, ...]:
            return expr.kind.__name__, expr.members, wired(expr), form(expr), None if expr.paired is None else named(expr.paired.occurrence)

        @cache
        def named(expr: Expr) -> Identifier:
            return f"n{digest(Expr, *declaration(expr), *(() if expr.region is None else (regions[expr.region],))).hex()}" if expr.key is None else expr.key

        def signature(expr: Expr) -> tuple[object, ...]:
            return expr.region, declaration(expr), None if expr.content is None else expr.content.digest_form

        placed = {named(expr): expr for expr in order}
        clashing = tuple(dict.fromkeys(key for expr in order if (other := placed[key := named(expr)]) is not expr and signature(other) != signature(expr)))
        if clashing:
            return Error(Fault.of(Reason.OUTSIDE, tree, clashing, member="distinct expression declarations"))

        def node(expr: Expr) -> Node:
            literals = {address: term for address, term in wired(expr) if not isinstance(term, End)}
            return Node(kind=expr.kind, members=expr.members, inputs=literals, content=expr.content, derived=expr.key is None)

        links = (Link(source=term, target=End(node=key, socket=address)) for key, expr in placed.items() for address, term in wired(expr) if isinstance(term, End))
        zones = ((named(expr.paired.occurrence), key) for key, expr in placed.items() if expr.paired is not None)
        return Graph.merged(tree, nodes=((key, node(expr)) for key, expr in placed.items()), links=links, zones=zones).bind(lambda graph: graph.within(tree))

    @classmethod
    def merged(
        cls,
        kind: type[bpy.types.NodeTree],
        parts: Iterable["Graph"] = (),
        *,
        members: Mapping[str, Value] = MappingProxyType({}),
        nodes: Iterable[tuple[Identifier, Node]] = (),
        links: Iterable[Link] = (),
        zones: Iterable[tuple[Identifier, Identifier]] = (),
    ) -> Outcome["Graph"]:
        """Compose graph parts, preserving link occurrences and applying final tree member overrides."""
        held = (*parts, cls(kind=kind, members=members, links=tuple(links)))
        entries = (*(item for part in held for item in part.nodes.items()), *nodes)
        pairs = tuple(dict.fromkeys((*(pair for part in held for pair in part.zones.items()), *zones)))

        def competing[K: Hashable, T](rows: tuple[tuple[K, T], ...], member: str, /) -> Iterator[Outcome[None]]:
            index = dict(rows)
            return (Error(Fault.of(Reason.OUTSIDE, kind, key, member=member)) for key in dict.fromkeys(key for key, value in rows if value != index[key]))

        def occurrences(part: "Graph") -> Iterator[tuple[Link, int]]:
            indices: defaultdict[Link, count[int]] = defaultdict(count)
            return ((link, next(indices[link])) for link in part.links)

        def composed(_: object) -> "Graph":
            overrides = {path: value for part in held for path, value in part.members.items()}
            unique = dict.fromkeys(chain.from_iterable(map(occurrences, held)))
            return cls(kind=kind, members=overrides, nodes=dict(entries), links=tuple(link for link, _ in unique), zones=dict(pairs))

        conflicts = chain(
            (Error(Fault.of(Reason.OUTSIDE, kind, part.kind, member="tree kind")) for part in held if part.kind is not kind),
            competing(entries, "distinct node keys"),
            competing(pairs, "one output per zone input"),
            competing(tuple((output, entry) for entry, output in pairs), "one input per zone output"),
        )
        return accumulated(conflicts).map(composed)

    def within(self, tree: type[bpy.types.NodeTree], /) -> Outcome["Graph"]:
        """The same graph for another class of tree, each node and group inside it in the class that tree builds.

        Those classes name the color of a node apart, which goes by position, and hold an image as a
        property or as an input.

        Returns:
            The graph, a fault for a tree class that has no nodes for expressions. A node one kind of
            tree has alone stays in it, and Blender refuses that one where the graph is applied.
        """

        def built(node: Node) -> Outcome[Node]:
            content: Outcome[NodeContent | None] = node.content.within(tree).map(lambda held: held) if isinstance(node.content, GroupDefinition) else Ok(node.content)
            return combined(node_class(tree, node.kind), content).map(lambda kind, held: msgspec.structs.replace(node, kind=kind, content=held))

        def moved(nodes: dict[Identifier, Node]) -> "Graph":
            renamed = frozenset(key for key, node in nodes.items() if node.kind is not self.nodes[key].kind and not isinstance(node.content, GroupDefinition))

            def end(held: End) -> End:
                return msgspec.structs.replace(held, socket=0) if held.node in renamed and held.socket in COLORS else held

            def told(node: Node) -> Node:
                image = next((value for value in (*node.inputs.values(), node.members.get("image")) if isinstance(value, IdName)), None)
                inputs = {0 if address in COLORS else address: value for address, value in node.inputs.items() if value is not image}
                members = {path: value for path, value in node.members.items() if path != "image"}
                if image is not None and node.kind is bpy.types.GeometryNodeImageTexture:
                    return msgspec.structs.replace(node, inputs={**inputs, "Image": image}, members=members)
                return msgspec.structs.replace(node, inputs=inputs, members=members if image is None else {**members, "image": image})

            links = tuple(msgspec.structs.replace(link, source=end(link.source), target=end(link.target)) for link in self.links)
            return msgspec.structs.replace(self, kind=tree, nodes=nodes | {key: told(nodes[key]) for key in renamed}, links=links)

        return keyed((key, built(node)) for key, node in self.nodes.items()).map(moved)

    @cached_property
    def contents(self) -> Mapping[Identifier, NodeContent]:
        """Content each placed node holds, by key."""
        return MappingProxyType({key: node.content for key, node in self.nodes.items() if node.content is not None})

    @cached_property
    def steps(self) -> Mapping[Identifier, ContentHash]:
        """Hash of the declaration of each node, its links left out."""

        def row(node: Node) -> tuple[object, ...]:
            content = None if node.content is None else node.content.digest_form
            return node.kind.__name__, node.members, tuple(node.inputs.items()), tuple(node.outputs.items()), content, node.parent, node.derived

        return {key: digest(Node, *row(node)) for key, node in self.nodes.items()}

    @cached_property
    def digest_form(self) -> ContentHash:
        """Hash of the topology and content, independent of the order of the nodes."""
        return digest(Graph, self.kind.__name__, self.members, sorted(self.steps.items()), self.links, sorted(self.zones.items()))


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
        groups = {key: msgspec.structs.replace(node, content=node.content.version()) for key, node in self.graph.nodes.items() if isinstance(node.content, GroupDefinition)}
        held = msgspec.structs.replace(self, graph=msgspec.structs.replace(self.graph, nodes={**self.graph.nodes, **groups}), versioned=True)
        return msgspec.structs.replace(held, key=f"{self.key}_{digest(GroupDefinition, held.digest_form).hex()[:16]}")

    def within(self, tree: type[bpy.types.NodeTree], /) -> Outcome[Self]:
        """The definition for another class of tree, so that one group opens in the shader, geometry and compositor editors, a texture in it reading its place as each kind of tree does."""

        def placed(socket: Socket) -> Socket:
            return msgspec.structs.replace(socket, default_input=COORDINATES[BUILT_TREES.index(tree)]) if socket.default_input in COORDINATES else socket

        if self.graph.kind is tree:
            return Ok(self)
        return self.graph.within(tree).map(lambda graph: msgspec.structs.replace(self, graph=graph, interface=self.interface.mapped(placed)))

    @property
    @override
    def outputs(self) -> Mapping[str | int, tuple[type[bpy.types.NodeSocket], StructureType]]:
        ports = enumerate(self.interface.socket_items("OUTPUT"))
        return {address: (port.refined, port.structure_type or "AUTO") for index, port in ports for address in (index, port.key)}

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return Ok(group_tree(live).bind(lambda tree: self.ownership.tag(namespace, tree)).is_some())


# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INPUTS", "OUTPUTS", "RESULT", "End", "Graph", "GroupDefinition", "Link", "Node"]
