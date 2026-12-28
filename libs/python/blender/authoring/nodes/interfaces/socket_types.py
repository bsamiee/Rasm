"""Socket classes, the data type each carries, and the sockets Blender gives a node class."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache
from itertools import count, takewhile
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import try_downcast
import msgspec

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.writes import write
from rasm.nodes.trees.editing import new_group, new_node, tree_class
from rasm.records.transactions import remove_on_exit, unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

DATA_TYPES: Final[Mapping[type[bpy.types.NodeSocket], "rna_enums.NodeSocketDataTypeItems"]] = MappingProxyType({
    bpy.types.NodeSocketFloat: "FLOAT",
    bpy.types.NodeSocketInt: "INT",
    bpy.types.NodeSocketBool: "BOOLEAN",
    bpy.types.NodeSocketVector: "VECTOR",
    bpy.types.NodeSocketColor: "RGBA",
    bpy.types.NodeSocketRotation: "ROTATION",
    bpy.types.NodeSocketMatrix: "MATRIX",
    bpy.types.NodeSocketString: "STRING",
    bpy.types.NodeSocketMenu: "MENU",
    bpy.types.NodeSocketShader: "SHADER",
    bpy.types.NodeSocketObject: "OBJECT",
    bpy.types.NodeSocketImage: "IMAGE",
    bpy.types.NodeSocketGeometry: "GEOMETRY",
    bpy.types.NodeSocketCollection: "COLLECTION",
    bpy.types.NodeSocketTexture: "TEXTURE",
    bpy.types.NodeSocketMaterial: "MATERIAL",
    bpy.types.NodeSocketBundle: "BUNDLE",
    bpy.types.NodeSocketClosure: "CLOSURE",
    bpy.types.NodeSocketFont: "FONT",
    bpy.types.NodeSocketScene: "SCENE",
    bpy.types.NodeSocketText: "TEXT",
    bpy.types.NodeSocketMask: "MASK",
    bpy.types.NodeSocketSound: "SOUND",
    bpy.types.NodeSocketIntVector3D: "INT_VECTOR",
})
CARRIERS: Final[Mapping[type[bpy.types.NodeSocket], tuple[str, ...]]] = MappingProxyType({
    bpy.types.NodeSocketInt: ("INT", "FLOAT"),
    bpy.types.NodeSocketBool: ("BOOLEAN", "INT", "FLOAT"),
    bpy.types.NodeSocketVector: ("VECTOR", "FLOAT_VECTOR", "VECTOR_FLOAT"),
    bpy.types.NodeSocketColor: ("RGBA", "FLOAT_COLOR", "VECTOR", "FLOAT_VECTOR"),
    bpy.types.NodeSocketRotation: ("ROTATION", "QUATERNION"),
    bpy.types.NodeSocketMatrix: ("MATRIX", "FLOAT4X4", "TRANSFORM"),
})
"""Data types that carry a socket class, the closest first, as nodes over attributes name theirs apart from nodes over sockets and some take fewer."""
SOCKET_BY_TEMPLATE: Final[Mapping[str, type[bpy.types.NodeSocket]]] = MappingProxyType({"VALUE": bpy.types.NodeSocketFloat, **{kind: socket for socket, kind in DATA_TYPES.items()}})

# --- [TYPES] ----------------------------------------------------------------------------

type DefaultInput = Literal[
    "VALUE",
    "INDEX",
    "ID_OR_INDEX",
    "NORMAL",
    "POSITION",
    "INSTANCE_TRANSFORM",
    "HANDLE_LEFT",
    "HANDLE_RIGHT",
    "SCENE_FRAME",
    "UNIFORM_IMAGE_COORDINATES",
    "SELF_OBJECT",
    "GENERATED",
    "UV",
    "TANGENT",
    "AUTO",
]
type StructureType = Literal["AUTO", "DYNAMIC", "FIELD", "GRID", "LIST", "SINGLE"]


class NodeForm(msgspec.Struct, frozen=True):
    """Classes of the enabled sockets on both sides of a node, by position, name and identifier, with the data type it was given."""

    inputs: Mapping[str | int, type[bpy.types.NodeSocket]]
    outputs: Mapping[str | int, type[bpy.types.NodeSocket]]
    data_type: Mapping[str, str]


# --- [OPERATIONS] -----------------------------------------------------------------------


def base_socket(kind: type[bpy.types.NodeSocket]) -> type[bpy.types.NodeSocket]:
    """Returns the native value carrier of a refined builtin socket, retaining basic and custom socket classes."""
    rna = rna_definition(kind)
    refined = kind not in DATA_TYPES and rna.base == rna_definition(bpy.types.NodeSocketStandard)
    match try_downcast(bpy.types.Property, rna.properties.get("default_value")) if refined else None:
        case bpy.types.FloatProperty(is_array=array):
            return bpy.types.NodeSocketVector if array else bpy.types.NodeSocketFloat
        case bpy.types.IntProperty(is_array=array):
            return bpy.types.NodeSocketIntVector3D if array else bpy.types.NodeSocketInt
        case bpy.types.StringProperty():
            return bpy.types.NodeSocketString
        case _:
            return kind


def carriers(kind: type[bpy.types.NodeSocket], /) -> tuple[str, ...]:
    """Data types that carry a socket class, the closest first."""
    shape = base_socket(kind)
    return CARRIERS.get(shape, (DATA_TYPES.get(shape, "FLOAT"),))


@cache
def declared_type(node: type[bpy.types.Node], address: str | int, /, *, output: bool) -> type[bpy.types.NodeSocket] | None:
    """Socket class a node class declares at a position, identifier or name, none for a node that declares its sockets when it is placed."""
    template: Callable[[int], bpy.types.NodeInternalSocketTemplate | None] = getattr(node, "output_template" if output else "input_template", lambda _: None)
    held = tuple(item for item in takewhile(lambda item: item is not None, map(template, count())) if item is not None)
    named = {item.name: item for item in reversed(held)} | {item.identifier: item for item in reversed(held)}
    found = next(iter(held[address : address + 1]), None) if isinstance(address, int) else named.get(address)
    return None if found is None else SOCKET_BY_TEMPLATE.get(found.type)


def data_member(kind: type[bpy.types.Node], /) -> str | None:
    """Member by which a node class says what type it carries, none for a class of fixed types."""
    return next((name for name in ("data_type", "input_type", "socket_type") if name in kind.bl_rna.properties), None)


@cache
def node_form(kind: type[bpy.types.Node], modes: tuple[tuple[str, str], ...] = (), carried: type[bpy.types.NodeSocket] | None = None, /) -> NodeForm:
    """Reads the sockets of a node class under its modes from a node in a scratch tree, once per process, carrying a socket class where one is given."""

    def fitted(node: bpy.types.Node, member: str, shape: type[bpy.types.NodeSocket], /) -> Mapping[str, str]:
        return next(({member: choice} for choice in carriers(shape) if write(node, {member: choice}).is_ok()), {})

    def side(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, /) -> Mapping[str | int, type[bpy.types.NodeSocket]]:
        held = tuple((socket.identifier, socket.name, base_socket(type(socket))) for socket in sockets if socket.enabled and not isinstance(socket, bpy.types.NodeSocketVirtual))
        named = reversed(tuple((address, shape) for identifier, name, shape in held for address in (identifier, name)))
        return {**dict(named), **{index: shape for index, (_, _, shape) in enumerate(held)}}

    def read(node: bpy.types.Node, /) -> NodeForm:
        member = data_member(kind)
        chosen = {} if member is None or carried is None else fitted(node, member, carried)
        return NodeForm(side(node.inputs), side(node.outputs), chosen)

    with ExitStack() as scratch:
        tree = remove_on_exit(scratch, bpy.data.node_groups.remove, new_group(tree_class(kind), ".sockets"))
        return unwrap(tree.bind(lambda held: new_node(held, kind)).bind(lambda node: write(node, dict(modes)).map(lambda _: read(node))))


@cache
def data_inputs(kind: type[bpy.types.Node], /) -> tuple[int, ...]:
    """Positions of the inputs whose class follows the type a node carries."""
    number, vector = (node_form(kind, (), shape).inputs for shape in (bpy.types.NodeSocketFloat, bpy.types.NodeSocketVector))
    return tuple(address for address, shape in vector.items() if isinstance(address, int) and shape is not number.get(address))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DATA_TYPES", "base_socket"]
