"""Shader nodes as expressions: read from a live tree, kept as text beside what stands for them in a document, and placed again from it."""

from collections.abc import Callable, Mapping
from functools import cache
from types import MappingProxyType
from typing import Final

import bpy
from expression import NOTHING, option
from MaterialX.PyMaterialXCore import Node, NodeDef, PortElement
import msgspec
from msgspec import Struct
import numpy

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.materials.interchange.nodes import CONTENTS
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.trees.traversal import feeds, nested, SocketOccurrence, upstream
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
"""MaterialX type of each socket. Of several with one type the last reads it back."""
_RECORD: Final = "blender_node"
_STATE: Final = "blender_state"
_CARRIERS: Final[Mapping[type[bpy.types.NodeSocket], type[bpy.types.Node]]] = {
    bpy.types.NodeSocketFloat: bpy.types.ShaderNodeValue,
    bpy.types.NodeSocketColor: bpy.types.ShaderNodeRGB,
    bpy.types.NodeSocketVector: bpy.types.ShaderNodeCombineXYZ,
}

# --- [TYPES] ----------------------------------------------------------------------------


class Tap(Struct, frozen=True):
    """Where a value crosses the material's own tree, from the output that carries it into the input that reads it."""

    source: bpy.types.NodeSocket
    target: bpy.types.NodeSocket


class LiveTree(Struct, frozen=True):
    """Terminals of one material output as expressions.

    Attributes:
        terminals: Terms by socket identifier of the Material Output, the unlinked ones left out.
        nodes: Live node behind each expression.
        sockets: Type of every input of a node, which converts what is linked to it.
        taps: Crossing of each value read in the material's own tree, which a bake can sample.
        places: Name of each node with the groups around it.
    """

    terminals: Mapping[str, Input]
    nodes: Mapping[Expr, bpy.types.Node]
    sockets: Mapping[Expr, Mapping[str, type[bpy.types.NodeSocket]]]
    taps: Mapping[Expr, Tap]
    places: Mapping[Expr, str]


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
    members: dict[str, bool | int | float | str | tuple[float, ...]] = {}
    inputs: dict[str, "Term"] = {}
    content: dict[str, object] | None = None
    ports: dict[str, str] = {}


type Term = Record | Link | bool | int | float | str | tuple[float, ...] | None

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]


def recorded(expr: Expr, held: Callable[[Expr], Term], inputs: Mapping[str, Input] | None = None, ports: Mapping[str, str] = MappingProxyType({}), /) -> Record:
    """Keeps a node as it stands, `held` naming what the document states of the nodes behind it and those it states nothing of kept whole."""

    def kept(term: Input, /) -> Term:
        match term:
            case Expr():
                stated = held(term)
                return recorded(term, held) if stated is None else stated
            case tuple():
                return tuple(map(float, term))
            case _:
                return term

    content = expr.content.to_optional()
    return Record(
        node=rna_definition(expr.kind).identifier,
        socket=expr.socket,
        shape=SOCKET_KINDS.get(expr.socket_type, "vector3"),
        members=dict(expr.members),
        inputs={str(name): kept(term) for name, term in (dict(expr.inputs) if inputs is None else inputs).items()},
        content=None if content is None else msgspec.to_builtins(content),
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

    kind = getattr(bpy.types, record.node)
    given = {name: read(term) for name, term in record.inputs.items()} | dict(inputs)
    return Expr(
        kind=kind,
        members=record.members,
        inputs=tuple((int(name) if name.isdigit() else name, term) for name, term in given.items() if term is not None),
        content=option.of_optional(None if record.content is None else msgspec.convert(record.content, CONTENTS[kind], strict=False)),
        socket=record.socket,
        socket_type=next(shape for shape, name in reversed(SOCKET_KINDS.items()) if name == record.shape),
    )


def remember(element: Node | NodeDef, record: Record | Link, units: tuple[float, ...] = (), /) -> None:
    """Keeps a Blender node on the node or definition that stands for it, with what that one states now and the units it was counted in. A link says a node only restates another."""
    element.setAttribute(_RECORD, msgspec.json.encode(record).decode())
    element.setAttribute(_STATE, _stated(element, record, units))


def remembered(element: Node | NodeDef, units: tuple[float, ...] | None = (), /) -> Record | Link | None:
    """Finds the Blender node kept on a node or definition, none on one that states another value than when it was written or is counted in other `units`, which `None` ignores."""
    text = element.getAttribute(_RECORD)
    record = msgspec.json.decode(text, type=Record | Link) if text else None
    return record if record is None or units is None or element.getAttribute(_STATE) == _stated(element, record, units) else None


def _stated(element: Node | NodeDef, record: Record | Link, units: tuple[float, ...], /) -> str:
    """Hashes what a node, or the graph of a definition, states down to the nodes its record links to."""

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
            return source.getName() if source.getName() in ends else held(source)
        return port.getInterfaceName() or (value if isinstance(value, bool | str) else numpy.ravel(numpy.asarray(value, float)).tolist())

    def held(node: Node, /) -> object:
        return node.getCategory(), sorted((port.getName(), read(port)) for port in node.getInputs())

    body = element.getImplementation() if isinstance(element, NodeDef) else None
    return content_hash(Record, held(element) if body is None else [read(port) for port in body.getOutputs()], units).hex()[:16]


# --- [TREES]


def live_tree(tree: bpy.types.ShaderNodeTree, target: str, /) -> LiveTree:
    """Reads the output one engine renders, or the shared one for `ALL`."""
    follow = upstream(feeds(nested((tree,))))
    nodes: dict[Expr, bpy.types.Node] = {}
    sockets: dict[Expr, Mapping[str, type[bpy.types.NodeSocket]]] = {}
    taps: dict[Expr, Tap] = {}
    places: dict[Expr, str] = {}

    def providers(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        """Node outputs and unlinked inputs a socket reads."""
        return tuple(held for held in reachable((state,), lambda held: follow(held) or ()) if not follow(held))

    @cache
    def placed(node: bpy.types.Node, groups: tuple[bpy.types.Node, ...], /) -> Expr:
        state = SocketOccurrence(node.outputs[0], groups)
        content = CONTENTS[type(node)].read(node).to_option() if type(node) in CONTENTS else NOTHING
        made = Expr(
            kind=type(node),
            members=node_settings(node) | ({OUTPUT_VALUE: plain_value(node.outputs[0].default_value)} if isinstance(node, bpy.types.ShaderNodeValue | bpy.types.ShaderNodeRGB) else {}),
            inputs=tuple((inlet.socket.identifier, term(inlet)) for inlet in state.inputs()),
            content=content,
            socket=node.outputs[0].identifier,
            socket_type=base_socket(type(node.outputs[0])),
        )
        nodes[made], places[made] = node, " > ".join(held.label or held.name for held in (*groups, node))
        sockets[made] = {inlet.socket.identifier: base_socket(type(inlet.socket)) for inlet in state.inputs()}
        return made

    @cache
    def shared(held: SocketOccurrence, /) -> Expr:
        """Keeps one control for a group input that several nodes read."""
        value, shape = plain_value(held.socket.default_value), base_socket(type(held.socket))
        carrier = _CARRIERS[shape]
        made = (
            Expr(kind=carrier, inputs=tuple(zip("XYZ", value, strict=True)), socket="Vector", socket_type=shape)
            if carrier is bpy.types.ShaderNodeCombineXYZ
            else Expr(kind=carrier, members={OUTPUT_VALUE: value}, socket=0, socket_type=shape)
        )
        places[made] = f"{held.node.label or held.node.name} {held.socket.name}"
        return made

    @cache
    def term(inlet: SocketOccurrence, /) -> Input:
        match providers(inlet):
            case (held, *_) if held.socket.is_output:
                found = placed(held.node, held.groups).at(held.socket.identifier, base_socket(type(held.socket)))
            case (held, *_) if held.socket.hide_value or not hasattr(held.socket, "default_value"):
                return None
            case (held, *_) if held != inlet and base_socket(type(held.socket)) in _CARRIERS:
                found = shared(held).at(shared(held).socket)
            case (held, *_):
                return plain_value(held.socket.default_value)
            case _:
                return None
        if not inlet.groups and (link := next((link for link in inlet.socket.links if link.is_valid and not link.is_muted), None)) is not None and link.from_socket is not None:
            taps[found] = Tap(link.from_socket, inlet.socket)
        return found

    output = tree.get_output_node(target)
    read = {inlet.identifier: term(SocketOccurrence(inlet)) for inlet in (output.inputs if output is not None else ())}
    return LiveTree({name: held for name, held in read.items() if isinstance(held, Expr) or (name == "Thickness" and held)}, nodes, sockets, taps, places)


def node_settings(node: bpy.types.Node, /) -> dict[str, Value]:
    """Reads the choices, switches and numbers a node class adds to every node's own."""
    own = {name: prop for name, prop in node.bl_rna.properties.items() if name not in bpy.types.Node.bl_rna.properties}
    kinds = bpy.types.BoolProperty | bpy.types.EnumProperty | bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.StringProperty
    return {name: plain_value(getattr(node, name)) for name, prop in own.items() if isinstance(prop, kinds) and not prop.is_readonly}


def plain_value(value: object, /) -> Value:
    """Copies a number, text or array out of Blender's own storage."""
    match value:
        case bool() | int() | float() | str():
            return value
        case _:
            return tuple(map(float, value))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
