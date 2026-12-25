"""Geometry field expressions and attribute storage formats."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final, overload, TYPE_CHECKING

import bpy
from expression import Some
import msgspec
import numpy

from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.regions import closure_zone, items, ports, projected, wired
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

# --- [TYPES] ----------------------------------------------------------------------------


class Position(msgspec.Struct, frozen=True):
    """Argument Blender gives a closure it turns into a list."""

    index: Expr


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


def column_or(name: Term, default: Term, /) -> Expr:
    """Reads a named scalar, or its default on geometry that lacks the attribute."""
    field = column(name)
    return switched(field.at("Exists", bpy.types.NodeSocketBool), default, field)


POSITION: Final = column("position", bpy.types.NodeSocketVector)
W: Final = column("w")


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


@overload
def capture[S: msgspec.Struct](geometry: Term, domain: "rna_enums.AttributeDomainItems", fields: S, /, *, selection: Term = True) -> tuple[Expr, S]: ...


@overload
def capture(geometry: Term, domain: "rna_enums.AttributeDomainItems", fields: Mapping[str, Expr], /, *, selection: Term = True) -> tuple[Expr, Mapping[str, Expr]]: ...


def capture(geometry: Term, domain: "rna_enums.AttributeDomainItems", fields: msgspec.Struct | Mapping[str, Expr], /, *, selection: Term = True) -> tuple[Expr, msgspec.Struct | Mapping[str, Expr]]:
    """Evaluates a record or mapping of fields on a geometry domain and returns the geometry and anonymous attributes."""
    section = ZoneSection.CAPTURE
    entries = ports(fields) if isinstance(fields, msgspec.Struct) else tuple((SocketItem(name, field.socket_type), field) for name, field in fields.items())
    node = Expr(
        kind=bpy.types.GeometryNodeCaptureAttribute,
        inputs=(("Geometry", geometry), ("Selection", selection), *((section.address(item), field) for item, field in entries)),
        content=Some(ZoneItems.of(section, (item for item, _ in entries))),
        members={"domain": domain},
        socket="Geometry",
        socket_type=bpy.types.NodeSocketGeometry,
    )
    held = (
        projected(fields, node, section, structure_type="FIELD")
        if isinstance(fields, msgspec.Struct)
        else {item.name: node.at(section.address(item), item.kind, structure_type="FIELD") for item, _ in entries}
    )
    return node, held


# --- [EVALUATION]


def at_index(value: Term, domain: "rna_enums.AttributeDomainItems", index: Expr, /) -> Expr:
    """Evaluates a field at an element of the current geometry on the given domain."""
    shape = widest(value)
    return Expr(
        kind=bpy.types.GeometryNodeFieldAtIndex, inputs=(("Value", value), ("Index", index)), members={"domain": domain, "data_type": STORED_ATTRIBUTES[base_socket(shape)][0]}, socket_type=shape
    )


def to_lists[S: msgspec.Struct](count: Term, fields: S, /) -> S:
    """Evaluates a record of indexed fields as lists of one length."""
    section = ZoneSection.LIST
    node = Expr(kind=bpy.types.GeometryNodeFieldToList, inputs=(("Count", count), *wired(section, fields)), content=Some(ZoneItems.of(section, items(fields))))
    return projected(fields, node, section, structure_type="LIST")


def closure_lists[S: msgspec.Struct](count: Term, body: Callable[[Expr], S], /) -> S:
    """Evaluates a body once per index as lists, where its terms need more than a field can hold."""
    section, index = ZoneSection.LIST, Position(index=Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt, structure_type="SINGLE"))
    closure = closure_zone(index, lambda held: body(held.index))
    node = Expr(kind=bpy.types.GeometryNodeClosureToList, inputs=(("Count", count), ("Closure", closure.value)), content=Some(ZoneItems.of(section, items(closure.results))))
    return projected(closure.results, node, section, structure_type="LIST")


def to_grids[S: msgspec.Struct](topology: Term, fields: S, /, *, topology_type: type[bpy.types.NodeSocket] | None = None) -> S:
    """Evaluates a record of fields over an existing grid's active voxels."""
    section = ZoneSection.GRID
    node = Expr(
        kind=bpy.types.GeometryNodeFieldToGrid,
        members={"data_type": DATA_TYPES[base_socket(topology_type or widest(topology))]},
        inputs=(("Topology", topology), *wired(section, fields)),
        content=Some(ZoneItems.of(section, items(fields))),
    )
    return projected(fields, node, section, structure_type="GRID")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["POSITION", "STORED_ATTRIBUTES", "W", "at_index", "capture", "closure_lists", "column", "column_or", "stored", "to_grids", "to_lists"]
