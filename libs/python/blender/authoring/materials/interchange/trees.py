"""Shader nodes as expressions: read from a live tree, kept as text beside what stands for them in a document, and placed again from it."""

from collections.abc import Callable, Iterator, Mapping
from functools import cache
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import option
from MaterialX.PyMaterialXCore import Node, NodeDef, PortElement, SURFACE_SHADER_TYPE_STRING
import msgspec
from msgspec import Struct
import numpy

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.materials.surfaces.inputs import value_or
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.settings.curves import ColorRamp, CurvePoints
from rasm.nodes.trees.editing import group_tree
from rasm.nodes.trees.links import feeds, nested, SocketOccurrence, upstream
from rasm.records.hashes import content_hash
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

OUTPUT_VALUE: Final = "outputs[0].default_value"
SOCKET_KINDS: Final[Mapping[type[bpy.types.NodeSocket], str]] = MappingProxyType({
    bpy.types.NodeSocketInt: "float",
    bpy.types.NodeSocketBool: "float",
    bpy.types.NodeSocketFloat: "float",
    bpy.types.NodeSocketVector: "vector3",
    bpy.types.NodeSocketColor: "color3",
    bpy.types.NodeSocketShader: "surfaceshader",
})
"""MaterialX type of each socket."""
SOCKET_TYPES: Final[Mapping[str, type[bpy.types.NodeSocket]]] = MappingProxyType({kind: shape for shape, kind in SOCKET_KINDS.items()})
"""Socket that reads each MaterialX type back, the last of several with one type."""
UNITS: Final = "units"
"""Name under which `changes` answers that a scene counts in other units."""
_RECORD: Final = "blender_node"
_STATE: Final = "blender_state"
CARRIERS: Final[Mapping[type[bpy.types.NodeSocket], type[bpy.types.Node]]] = MappingProxyType({
    bpy.types.NodeSocketFloat: bpy.types.ShaderNodeValue,
    bpy.types.NodeSocketColor: bpy.types.ShaderNodeRGB,
    bpy.types.NodeSocketVector: bpy.types.ShaderNodeCombineXYZ,
})
"""Node that holds a value of each kind."""
_SUPPLIED: Final[Mapping[str, Expr]] = MappingProxyType({
    **{name.upper(): Expr.of(bpy.types.ShaderNodeNewGeometry, socket=name, socket_type=bpy.types.NodeSocketVector) for name in ("Normal", "Position", "Tangent")},
    "GENERATED": Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector),
    "UV": Expr.of(bpy.types.ShaderNodeTexCoord, socket="UV", socket_type=bpy.types.NodeSocketVector),
})
"""What a group gives the nodes inside for an input nobody linked, by the default input it states."""

# --- [TYPES] ----------------------------------------------------------------------------

type Plain = bool | int | float | str | tuple[float, ...] | None


class Tap(Struct, frozen=True):
    """Where a value crosses the material's own tree, from the output that carries it into the input that reads it."""

    source: bpy.types.NodeSocket
    target: bpy.types.NodeSocket


class LiveNode(Struct, frozen=True):
    """A node behind an expression, named with the groups around it, and the type of each input, which converts what is linked to it."""

    name: str = ""
    node: bpy.types.Node | None = None
    sockets: Mapping[str, type[bpy.types.NodeSocket]] = MappingProxyType({})


class LiveTree(Struct, frozen=True):
    """Terminals of one material output as expressions.

    Attributes:
        terminals: Terms by socket identifier of the Material Output, the unlinked ones left out.
        nodes: Live node behind each expression.
        taps: Crossing of each value read in the material's own tree, which a bake can sample.
    """

    terminals: Mapping[str, Input]
    nodes: Mapping[Expr, LiveNode]
    taps: Mapping[Expr, Tap]

    @property
    def labels(self) -> frozenset[str]:
        """Labels somebody gave the nodes, which a document shows as they are."""
        return frozenset(str(expr.members["label"]) for expr in self.nodes if "label" in expr.members)

    def behind(self, expr: Expr, /) -> LiveNode:
        """Finds the live node of an expression, a blank one for what is written out from another."""
        return self.nodes.get(expr.occurrence, LiveNode())

    def place(self, expr: Expr, /) -> str:
        """Names a node with the groups around it, or by its class where no live node stands behind it."""
        return self.behind(expr).name or rna_definition(expr.kind).name

    def label(self, expr: Expr, /) -> str:
        """Names a live node alone, blank for one written out from another."""
        return self.behind(expr).name.rpartition(" > ")[2]


class Link(Struct, frozen=True, tag="link"):
    """Node of a document that states an input."""

    name: str


class Record(Struct, frozen=True, tag="node", omit_defaults=True):
    """A shader node as a document keeps it beside the nodes that stand for it.

    Attributes:
        node: Blender node class.
        socket: Output being read.
        shape: MaterialX type of that output.
        members: Settings of the node.
        inputs: Values typed on its sockets, and what is linked to the rest.
        content: Ramp or curves the node holds.
        ports: Socket behind each input of a definition that stands for the node.
    """

    node: str
    socket: str | int
    shape: str
    members: Mapping[str, Plain] = msgspec.field(default_factory=dict)
    inputs: Mapping[str, "Term"] = msgspec.field(default_factory=dict)
    content: Mapping[str, object] | None = None
    ports: Mapping[str, str] = msgspec.field(default_factory=dict)


type Term = Record | Link | Plain

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]


def recorded(expr: Expr, held: Callable[[Expr], Term], inputs: Mapping[str, Input] | None = None, ports: Mapping[str, str] = MappingProxyType({}), /) -> Record:
    """Keeps a node as it stands, `held` naming what the document states of the nodes behind it and those it states nothing of kept whole."""

    def kept(term: Input, /) -> Term:
        if not isinstance(term, Expr):
            return plain_value(term)
        stated = held(term)
        return recorded(term, held) if stated is None else stated

    return Record(
        node=rna_definition(expr.kind).identifier,
        socket=expr.socket,
        shape=SOCKET_KINDS.get(expr.socket_type, "vector3"),
        members={name: plain_value(value) for name, value in expr.members.items()},
        inputs={str(name): kept(term) for name, term in (dict(expr.inputs) if inputs is None else inputs).items()},
        content=None if expr.content is None else msgspec.to_builtins(expr.content),
        ports=dict(ports),
    )


def restored(record: Record, linked: Callable[[str], Input], inputs: Mapping[str, Input] = MappingProxyType({}), /) -> Expr:
    """Places a recorded node with what a document holds under its links, some inputs given over those it kept."""

    def read(term: Term, /) -> Input:
        match term:
            case Record():
                return restored(term, linked)
            case Link(name=name):
                return linked(name)
            case _:
                return term

    given = {name: inputs[name] if name in inputs else read(record.inputs[name]) for name in (*record.inputs, *inputs)}
    return Expr(
        kind=getattr(bpy.types, record.node),
        members=record.members,
        inputs=tuple((int(name) if name.isdigit() else name, term) for name, term in given.items() if term is not None),
        content=None if record.content is None else msgspec.convert(record.content, ColorRamp if "stops" in record.content else CurvePoints, strict=False),
        socket=record.socket,
        socket_type=SOCKET_TYPES[record.shape],
    )


def remember(element: Node | NodeDef, record: Record | Link, units: tuple[float, ...] = (), /) -> None:
    """Keeps a Blender node on the node or definition that stands for it, with what each input of that one states now and the units it was counted in. A link says a node only restates another."""
    element.setAttribute(_RECORD, msgspec.json.encode(record).decode())
    element.setAttribute(_STATE, msgspec.json.encode(_stated(element, record, units)).decode())


def remembered(element: Node | NodeDef, /) -> Record | Link | None:
    """Finds the Blender node kept on a node or definition."""
    text = element.getAttribute(_RECORD)
    return msgspec.json.decode(text, type=Record | Link) if text else None


def changes(element: Node | NodeDef, record: Record | Link, units: tuple[float, ...] = (), /) -> frozenset[str]:
    """Finds what states something else than when the record was written.

    Returns:
        Each input, or output of a definition, by name, and one of a surface the node mixes by the path to it, as `bg/base_color`.
        A blank name says that the node itself is another, `bg/` the same of one it mixes, and `UNITS` that the scene counts in others.
    """
    then, now = msgspec.json.decode(element.getAttribute(_STATE) or "{}", type=dict[str, str]), _stated(element, record, units)
    return frozenset(name for name in then.keys() | now.keys() if then.get(name) != now.get(name))


def _stated(element: Node | NodeDef, record: Record | Link, units: tuple[float, ...], /) -> dict[str, str]:
    """Hashes what each input of a node, or output of a definition, states down to the nodes its record links to."""

    def names(term: Term, /) -> frozenset[str]:
        match term:
            case Record(inputs=inputs):
                return frozenset[str]().union(*map(names, inputs.values()))
            case Link(name=name):
                return frozenset((name,))
            case _:
                return frozenset()

    ends = names(record)

    def read(port: PortElement, /) -> object:
        source, value = port.getConnectedNode(), port.getValue()
        if source is not None:
            return source.getName() if source.getName() in ends else (source.getCategory(), sorted((held.getName(), read(held)) for held in source.getInputs()))
        return port.getInterfaceName() or (value if isinstance(value, bool | str) else float_values(value))

    def rows(holder: Node | NodeDef, place: str = "", /) -> Iterator[tuple[str, object]]:
        yield place, holder.getCategory()
        for port in holder.getInputs() if isinstance(holder, Node) else (holder.getImplementation() or holder).getOutputs():
            yield f"{place}{port.getName()}", read(port)
            if (mixed := port.getConnectedNode()) is not None and mixed.getType() == SURFACE_SHADER_TYPE_STRING and mixed.getName() not in ends:
                yield from rows(mixed, f"{place}{port.getName()}/")

    return {name: content_hash(Record, held).hex()[:8] for name, held in ((UNITS, units), *rows(element))}


# --- [TREES]


def live_tree(tree: bpy.types.ShaderNodeTree, target: Literal["ALL", "CYCLES", "EEVEE"], /) -> LiveTree:
    """Reads the output one engine renders, or the shared one for `ALL`."""
    links = feeds(nested((tree,)))
    follow = upstream(links)
    nodes: dict[Expr, LiveNode] = {}
    taps: dict[Expr, Tap] = {}

    def feeding(held: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        return value_or(follow(held), ())

    @cache
    def placed(node: bpy.types.Node, groups: tuple[bpy.types.Node, ...], /) -> Expr:
        outlet = node.outputs[0]
        made = Expr(
            kind=type(node),
            members={
                **node_settings(node),
                **({OUTPUT_VALUE: typed_value(outlet)} if type(node) in {bpy.types.ShaderNodeValue, bpy.types.ShaderNodeRGB} else {}),
                **({"label": node.label} if node.label else {}),
            },
            inputs=tuple((inlet.socket.identifier, term(inlet)) for inlet in SocketOccurrence(outlet, groups).inputs()),
            content=next((held for read in (ColorRamp.read, CurvePoints.read) for held in read(node).to_option().to_list()), None),
            socket=outlet.identifier,
            socket_type=base_socket(type(outlet)),
        )
        nodes[made] = LiveNode(" > ".join(held.label or held.name for held in (*groups, node)), node, {socket.identifier: base_socket(type(socket)) for socket in node.inputs})
        return made

    @cache
    def shared(held: SocketOccurrence, /) -> Expr:
        """Keeps one control for a group input that several nodes read."""
        made = carried(typed_value(held.socket), base_socket(type(held.socket)))
        nodes[made] = LiveNode(f"{held.node.label or held.node.name} {held.socket.name}")
        return made

    @cache
    def term(inlet: SocketOccurrence, /) -> Input:
        match next((held for held in reachable((inlet,), feeding) if not feeding(held)), inlet):
            case SocketOccurrence(socket, groups) as held if socket.is_output:
                found = placed(held.node, groups).at(socket.identifier, base_socket(type(socket)))
            case held if inlet.socket.hide_value and (held == inlet or default_input(held) == "AUTO"):
                return None
            case held if held != inlet and (supplied := _SUPPLIED.get(default_input(held))) is not None:
                found = supplied
            case held if held != inlet and base_socket(type(held.socket)) in CARRIERS:
                found = shared(held)
            case held:
                return typed_value(held.socket)
        if not inlet.groups and (sources := links.get(inlet.socket, ())):
            taps[found] = Tap(sources[0][1], inlet.socket)
        return found

    output = tree.get_output_node(target)
    read = {inlet.identifier: term(SocketOccurrence(inlet)) for inlet in (output.inputs if output is not None else ())}
    return LiveTree({name: held for name, held in read.items() if isinstance(held, Expr) or (name == "Thickness" and held not in {None, 0.0})}, nodes, taps)


def carried(value: Plain, shape: type[bpy.types.NodeSocket], label: str = "", /) -> Expr:
    """Holds a number, vector or color on a node of its own, which several others can read."""
    named = {"label": label} if label else {}
    if shape is bpy.types.NodeSocketVector:
        return Expr(kind=CARRIERS[shape], members=named, inputs=tuple(zip("XYZ", (*float_values(value), 0.0), strict=False)), socket="Vector", socket_type=shape)
    return Expr(kind=CARRIERS[shape], members={OUTPUT_VALUE: value, **named}, socket=0, socket_type=shape)


def default_input(held: SocketOccurrence, /) -> str:
    """Names what a group gives an input nobody linked, `AUTO` where it leaves that to the node inside."""
    interface = group_tree(held.node).bind(lambda tree: option.of_optional(tree.interface))
    match interface.map(lambda found: found.items_tree.get(held.socket.identifier)).to_optional():
        case bpy.types.NodeTreeInterfaceSocket(default_input=source):
            return source
        case _:
            return "AUTO"


def node_settings(node: bpy.types.Node, /) -> dict[str, Value]:
    """Reads the choices, switches and numbers a node class adds to every node's own."""
    own = {name: prop for name, prop in node.bl_rna.properties.items() if name not in bpy.types.Node.bl_rna.properties}
    kinds = bpy.types.BoolProperty | bpy.types.EnumProperty | bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.StringProperty
    return {name: plain_value(getattr(node, name)) for name, prop in own.items() if isinstance(prop, kinds) and not prop.is_readonly}


def typed_value(socket: bpy.types.NodeSocket, /) -> Plain:
    """Copies what a person typed on a socket, nothing for one that takes a link alone."""
    return plain_value(getattr(socket, "default_value", None))


def plain_value(value: object, /) -> Plain:
    """Copies a number, text or array out of Blender's own storage."""
    match value:
        case None | bool() | int() | float() | str():
            return value
        case _:
            return float_values(value)


def float_values(value: object, /) -> tuple[float, ...]:
    """Flattens numbers into a tuple of floats."""
    return tuple(numpy.asarray(value, dtype=numpy.float64).ravel().tolist())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
