"""Native socket types and live socket addressing."""

from collections.abc import Iterable, Iterator, Mapping
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, option, Some
from expression.extra.result import catch

from rasm.datablocks.rna.paths import rna_definition
from rasm.records.faults import Fault, Outcome, Reason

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

# --- [TYPES] ----------------------------------------------------------------------------

type DefaultInput = Literal["VALUE", "INDEX", "ID_OR_INDEX", "NORMAL", "POSITION", "INSTANCE_TRANSFORM", "HANDLE_LEFT", "HANDLE_RIGHT", "SCENE_FRAME", "UNIFORM_IMAGE_COORDINATES", "SELF_OBJECT"]
type StructureType = Literal["AUTO", "DYNAMIC", "FIELD", "GRID", "LIST", "SINGLE"]

# --- [OPERATIONS] -----------------------------------------------------------------------


def base_socket(kind: type[bpy.types.NodeSocket]) -> type[bpy.types.NodeSocket]:
    """Returns the native value carrier of a refined builtin socket, retaining basic and custom socket classes."""
    rna = rna_definition(kind)
    prop = catch(rna.properties.__getitem__, exception=KeyError)("default_value").to_option() if kind not in DATA_TYPES and rna.base == rna_definition(bpy.types.NodeSocketStandard) else NOTHING
    match prop:
        case Some(bpy.types.FloatProperty(is_array=True)):
            return bpy.types.NodeSocketVector
        case Some(bpy.types.FloatProperty()):
            return bpy.types.NodeSocketFloat
        case Some(bpy.types.IntProperty(is_array=True)):
            return bpy.types.NodeSocketIntVector3D
        case Some(bpy.types.IntProperty()):
            return bpy.types.NodeSocketInt
        case Some(bpy.types.StringProperty()):
            return bpy.types.NodeSocketString
        case _:
            return kind


def socket_at(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, identifier: str | int, aliases: Mapping[str, str] = MappingProxyType({}), /) -> Outcome[bpy.types.NodeSocket]:
    """Finds socket by identifier, alias, or enabled position."""
    return option.of_optional(socket_index(sockets, aliases).get(identifier)).to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=identifier))


def socket_index(sockets: Iterable[bpy.types.NodeSocket], aliases: Mapping[str, str] = MappingProxyType({}), /) -> dict[str | int, bpy.types.NodeSocket]:
    """Index a live side by native ID, declared key, preferred label and enabled position."""
    entries = tuple(sockets)
    named = tuple(socket for socket in entries if not isinstance(socket, bpy.types.NodeSocketVirtual))
    enabled = tuple(socket for socket in named if socket.enabled)
    identifiers = {socket.identifier: socket for socket in entries}
    return {
        **dict(enumerate(enabled)),
        **{socket.name: socket for socket in (*reversed(named), *reversed(enabled))},
        **{key: identifiers[value] for key, value in aliases.items() if value in identifiers},
        **identifiers,
    }


def interface_of(tree: bpy.types.NodeTree, /) -> bpy.types.NodeTreeInterface:
    """Returns tree interface, raising `TypeError` for a tree built without one."""
    match tree.interface:
        case bpy.types.NodeTreeInterface() as interface:
            return interface
        case _:
            raise TypeError(tree)


def interface_sockets(tree: bpy.types.NodeTree, side: Literal["INPUT", "OUTPUT"] = "INPUT") -> Iterator[bpy.types.NodeTreeInterfaceSocket]:
    """Reads live interface sockets of one native side in tree order, including panel toggles."""
    return (item for item in interface_of(tree).items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == side)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DATA_TYPES", "DefaultInput", "StructureType", "base_socket", "interface_of", "interface_sockets", "socket_at", "socket_index"]
