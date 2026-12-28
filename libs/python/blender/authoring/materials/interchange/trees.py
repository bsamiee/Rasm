"""Read a live shader tree as expressions, groups entered and reroutes and muted nodes passed by."""

from collections.abc import Mapping
from functools import cache
from typing import Final

import bpy
from expression import NOTHING
from msgspec import Struct

from rasm.datablocks.rna.values import Value
from rasm.materials.interchange.nodes import CONTENTS
from rasm.nodes.expressions.values import Expr, Input
from rasm.nodes.interfaces.socket_types import base_socket
from rasm.nodes.trees.traversal import feeds, nested, SocketOccurrence, upstream
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

OUTPUT_VALUE: Final = ("outputs", 0, "default_value")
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
        taps: Crossing of each value read in the material's own tree, which a bake can sample.
        places: Name of each node with the groups around it.
    """

    terminals: Mapping[str, Input]
    nodes: Mapping[Expr, bpy.types.Node]
    taps: Mapping[Expr, Tap]
    places: Mapping[Expr, str]


# --- [OPERATIONS] -----------------------------------------------------------------------


def live_tree(tree: bpy.types.ShaderNodeTree, target: str, /) -> LiveTree:
    """Reads the output one engine renders, or the shared one for `ALL`."""
    follow = upstream(feeds(nested((tree,))))
    nodes: dict[Expr, bpy.types.Node] = {}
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
    return LiveTree({name: held for name, held in read.items() if isinstance(held, Expr) or (name == "Thickness" and held)}, nodes, taps, places)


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
