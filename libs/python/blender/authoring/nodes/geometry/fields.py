"""Geometry field expressions and attribute storage formats."""

from collections.abc import Iterable, Mapping
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Some
import msgspec.structs
import numpy

from rasm.nodes.expressions.regions import bind_sockets, project_sockets, wire_sockets
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES
from rasm.nodes.interfaces.zones import SocketItem, ZoneItems, ZoneSection

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

STORED_ATTRIBUTES: Final[Mapping[type[bpy.types.NodeSocket], tuple["rna_enums.AttributeTypeItems", str, tuple[int, ...], type[numpy.float32 | numpy.int32 | numpy.bool_]]]] = MappingProxyType({
    bpy.types.NodeSocketFloat: ("FLOAT", "value", (), numpy.float32),
    bpy.types.NodeSocketInt: ("INT", "value", (), numpy.int32),
    bpy.types.NodeSocketBool: ("BOOLEAN", "value", (), numpy.bool_),
    bpy.types.NodeSocketVector: ("FLOAT_VECTOR", "vector", (3,), numpy.float32),
    bpy.types.NodeSocketRotation: ("QUATERNION", "value", (4,), numpy.float32),
    bpy.types.NodeSocketColor: ("FLOAT_COLOR", "color", (4,), numpy.float32),
    bpy.types.NodeSocketMatrix: ("FLOAT4X4", "value", (4, 4), numpy.float32),
})

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ATTRIBUTES]


def column(name: Term, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads a named attribute as a native field in the receiving geometry context."""
    return Expr(
        kind=bpy.types.GeometryNodeInputNamedAttribute,
        inputs=(("Name", name),),
        members={"data_type": STORED_ATTRIBUTES[base_socket(socket_type)][0]},
        socket="Attribute",
        socket_type=socket_type,
        structure_type="FIELD",
    )


def stored(geometry: Term, name: Term, value: Expr, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT", selection: Term = True) -> Expr:
    """Stores a field as a named attribute on the selected elements of a geometry domain."""
    selected = () if selection is True else (("Selection", selection),)
    return Expr(
        kind=bpy.types.GeometryNodeStoreNamedAttribute,
        inputs=(("Geometry", geometry), *selected, ("Name", name), ("Value", value)),
        members={"data_type": STORED_ATTRIBUTES[value.socket_type][0], "domain": domain},
        socket="Geometry",
        socket_type=bpy.types.NodeSocketGeometry,
    )


POSITION: Final = column("position", bpy.types.NodeSocketVector)
W: Final = column("w")


def capture(geometry: Term, domain: "rna_enums.AttributeDomainItems", fields: Mapping[str, Expr], /, *, selection: Term = True) -> tuple[Expr, Mapping[str, Expr]]:
    """Evaluates fields on a geometry domain and returns the geometry and anonymous attributes."""
    ports = tuple(SocketItem.of(name, field.socket_type) for name, field in fields.items())
    node = Expr(
        kind=bpy.types.GeometryNodeCaptureAttribute,
        inputs=(("Geometry", geometry), ("Selection", selection), *bind_sockets(ZoneSection.CAPTURE, ports, fields)),
        content=Some(ZoneItems.of(ZoneSection.CAPTURE, ports)),
        members={"domain": domain},
        socket="Geometry",
        socket_type=bpy.types.NodeSocketGeometry,
    )
    return node, project_sockets(node, ZoneSection.CAPTURE, ports, structure_type="FIELD")


# --- [EVALUATION]


def at_index(value: Term, domain: "rna_enums.AttributeDomainItems", index: Expr, /) -> Expr:
    """Evaluates a field at an element of the current geometry on the given domain."""
    shape = widest(value)
    return Expr(
        kind=bpy.types.GeometryNodeFieldAtIndex, inputs=(("Value", value), ("Index", index)), members={"domain": domain, "data_type": STORED_ATTRIBUTES[base_socket(shape)][0]}, socket_type=shape
    )


def to_lists(count: Term, source: Expr | Mapping[str, Term], outputs: Iterable[SocketItem], /) -> Mapping[str, Expr]:
    """Evaluates indexed fields or an indexed closure and projects Blender list outputs."""
    ports = tuple(outputs)
    section = ZoneSection.LIST
    kind, operands, items = (
        (bpy.types.GeometryNodeClosureToList, (("Closure", source),), ports)
        if isinstance(source, Expr)
        else (bpy.types.GeometryNodeFieldToList, bind_sockets(section, ports, source), tuple(msgspec.structs.replace(port, structure_type="AUTO") for port in ports))
    )
    node = Expr(kind=kind, inputs=(("Count", count), *operands), content=Some(ZoneItems.of(section, items)))
    return project_sockets(node, section, ports, structure_type="LIST")


def to_grids(topology: Term, fields: Iterable[tuple[SocketItem, Term]], /, *, topology_type: type[bpy.types.NodeSocket] | None = None) -> Mapping[str, Expr]:
    """Evaluate fields over an existing grid's active voxels."""
    section = ZoneSection.GRID
    operands = tuple(fields)
    ports = tuple(item for item, _ in operands)
    node = Expr(
        kind=bpy.types.GeometryNodeFieldToGrid,
        members={"data_type": DATA_TYPES[base_socket(topology_type or widest(topology))]},
        inputs=(("Topology", topology), *wire_sockets(section, operands)),
        content=Some(ZoneItems.of(section, ports)),
    )
    return project_sockets(node, section, ports, structure_type="GRID")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["POSITION", "STORED_ATTRIBUTES", "W", "at_index", "capture", "column", "stored", "to_grids", "to_lists"]
