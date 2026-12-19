"""Blender node-tree socket types, allocation, and addressing."""

from collections.abc import Iterable, Mapping
from functools import partial
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import NOTHING, option, Some
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason, typed

from ..data.rna.descriptors import converted_value
from ..data.rna.paths import rna_definition
from ..errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] --------------------------------------------------------------------------------

type DefaultInput = Literal["VALUE", "INDEX", "ID_OR_INDEX", "NORMAL", "POSITION", "INSTANCE_TRANSFORM", "HANDLE_LEFT", "HANDLE_RIGHT", "SCENE_FRAME", "UNIFORM_IMAGE_COORDINATES", "SELF_OBJECT"]


type StructureType = Literal["AUTO", "DYNAMIC", "FIELD", "GRID", "LIST", "SINGLE"]

# --- [CONSTANTS] ----------------------------------------------------------------------------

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

# --- [OPERATIONS] ---------------------------------------------------------------------------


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


def interface_of(tree: bpy.types.NodeTree, /) -> bpy.types.NodeTreeInterface:
    """Returns tree interface, raising `TypeError` for a tree built without one."""
    match tree.interface:
        case bpy.types.NodeTreeInterface() as interface:
            return interface
        case _:
            raise TypeError(tree)


def new_group[T: bpy.types.NodeTree](kind: type[T], name: str, /) -> Outcome[T]:
    """Creates empty node group of a tree class, `refused` fault for a class the host refuses."""
    refused = partial(Fault.of, HostReason.REFUSED, bpy.data.node_groups)
    identifier = rna_definition(kind).identifier
    return (
        converted_value(identifier, Literal["GeometryNodeTree", "CompositorNodeTree", "ShaderNodeTree", "TextureNodeTree"], bpy.data.node_groups)
        .map_error(lambda _: refused(identifier))
        .bind(lambda tree_type: catch(bpy.data.node_groups.new, exception=TypeError)(name, tree_type).map_error(refused))
        .bind(partial(typed, kind, name))
    )


class SocketIndex(msgspec.Struct, frozen=True, kw_only=True):
    """Native identities, display names and usable positions of one live node side."""

    identifiers: Mapping[str, bpy.types.NodeSocket]
    names: Mapping[str, bpy.types.NodeSocket]
    enabled: tuple[bpy.types.NodeSocket, ...]

    @classmethod
    def of(cls, sockets: Iterable[bpy.types.NodeSocket], /) -> "SocketIndex":
        """Indexes sockets until the next write that can rebuild their RNA."""
        entries = tuple(sockets)
        named = tuple(socket for socket in entries if not isinstance(socket, bpy.types.NodeSocketVirtual))
        enabled = tuple(socket for socket in named if socket.enabled)
        return cls(identifiers={socket.identifier: socket for socket in entries}, names={socket.name: socket for socket in (*reversed(named), *reversed(enabled))}, enabled=enabled)

    def get(self, address: str | int, aliases: Mapping[str, str], /) -> bpy.types.NodeSocket | None:
        """Resolves native identifiers before declaration aliases and display labels."""
        match address:
            case int(position):
                return self.enabled[position] if 0 <= position < len(self.enabled) else None
            case str():
                return self.identifiers.get(address) or self.identifiers.get(aliases.get(address, address)) or self.names.get(address)


def socket_at(sockets: bpy.types.NodeInputs | bpy.types.NodeOutputs, identifier: str | int, aliases: Mapping[str, str] = MappingProxyType({}), /) -> Outcome[bpy.types.NodeSocket]:
    """Finds socket by identifier, alias, or enabled position."""
    return option.of_optional(SocketIndex.of(sockets).get(identifier, aliases)).to_result_with(lambda: Fault.of(Reason.ABSENT, sockets, member=identifier))


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["DATA_TYPES", "DefaultInput", "SocketIndex", "StructureType", "base_socket", "interface_of", "new_group", "socket_at"]
