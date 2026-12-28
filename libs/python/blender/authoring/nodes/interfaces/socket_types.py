"""Socket classes, the data type each carries, and the sockets a node class declares."""

from collections.abc import Callable, Mapping
from functools import cache
from itertools import count, takewhile
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import try_downcast

from rasm.datablocks.rna.structs import rna_definition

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
SOCKET_BY_TEMPLATE: Final[Mapping[str, type[bpy.types.NodeSocket]]] = MappingProxyType({"VALUE": bpy.types.NodeSocketFloat, **{kind: socket for socket, kind in DATA_TYPES.items()}})

# --- [TYPES] ----------------------------------------------------------------------------

type DefaultInput = Literal["VALUE", "INDEX", "ID_OR_INDEX", "NORMAL", "POSITION", "INSTANCE_TRANSFORM", "HANDLE_LEFT", "HANDLE_RIGHT", "SCENE_FRAME", "UNIFORM_IMAGE_COORDINATES", "SELF_OBJECT"]
type StructureType = Literal["AUTO", "DYNAMIC", "FIELD", "GRID", "LIST", "SINGLE"]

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


@cache
def declared_type(node: type[bpy.types.Node], address: str | int, /, *, output: bool) -> type[bpy.types.NodeSocket] | None:
    """Socket class a node class declares at a position, identifier or name, none for a node that declares its sockets when it is placed."""
    template: Callable[[int], bpy.types.NodeInternalSocketTemplate | None] = getattr(node, "output_template" if output else "input_template", lambda _: None)
    held = tuple(item for item in takewhile(lambda item: item is not None, map(template, count())) if item is not None)
    named = {item.name: item for item in reversed(held)} | {item.identifier: item for item in reversed(held)}
    found = next(iter(held[address : address + 1]), None) if isinstance(address, int) else named.get(address)
    return None if found is None else SOCKET_BY_TEMPLATE.get(found.type)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DATA_TYPES", "DefaultInput", "StructureType", "base_socket"]
