"""Geometry field expressions and attribute storage formats."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final, TYPE_CHECKING

import bpy
from expression import Some
import msgspec.structs
import numpy

from rasm.nodes.expressions.choices import switched
from rasm.nodes.expressions.regions import closure_zone, itemized, items, projected, Terms
from rasm.nodes.expressions.terms import Expr, Term, widest
from rasm.nodes.interfaces.sockets import base_socket, DATA_TYPES
from rasm.nodes.interfaces.zones import ZoneItems, ZoneSection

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


def attribute_type(value: Term, /) -> "rna_enums.AttributeTypeItems":
    """Storage format of the attribute a term evaluates to."""
    return STORED_ATTRIBUTES[widest(value)][0]


def column(name: Term, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat) -> Expr:
    """Reads a named attribute as a native field in the receiving geometry context, whether it exists at output `Exists`."""
    return Expr(
        kind=bpy.types.GeometryNodeInputNamedAttribute,
        inputs=(("Name", name),),
        members={"data_type": STORED_ATTRIBUTES[base_socket(socket_type)][0]},
        socket="Attribute",
        socket_type=socket_type,
        structure_type="FIELD",
    )


def column_or(name: Term, default: Term, /) -> Expr:
    """Reads a named attribute in the type of its default, which geometry without the attribute gives."""
    field = column(name, widest(default))
    return switched(field.at("Exists", bpy.types.NodeSocketBool), default, field)


INDEX: Final = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt, structure_type="FIELD")
POSITION: Final = column("position", bpy.types.NodeSocketVector)
W: Final = column("w")


def stored(geometry: Term, name: Term, value: Term, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT", selection: Term = True) -> Expr:
    """Stores a field as a named attribute on the selected elements of a geometry domain."""
    return Expr.of(
        bpy.types.GeometryNodeStoreNamedAttribute, geometry, selection, name, value, socket_type=bpy.types.NodeSocketGeometry, members={"data_type": attribute_type(value), "domain": domain}
    )


def capture[S: Terms](geometry: Term, domain: "rna_enums.AttributeDomainItems", fields: S, /, *, selection: Term = True) -> tuple[Expr, S]:
    """Evaluates a record or mapping of fields on a geometry domain and returns the geometry and anonymous attributes."""
    section = ZoneSection.CAPTURE
    node = Expr(
        kind=bpy.types.GeometryNodeCaptureAttribute, inputs=(("Geometry", geometry), ("Selection", selection)), members={"domain": domain}, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry
    )
    held = itemized(node, section, fields)
    return held, projected(fields, held, section, lambda _: "FIELD")


# --- [EVALUATION]


def at_index(value: Term, domain: "rna_enums.AttributeDomainItems", index: Term, /) -> Expr:
    """Evaluates a field at an element of the current geometry on the given domain."""
    members = {"domain": domain, "data_type": attribute_type(value)}
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, index, members=members, socket_type=widest(value), structure_type="FIELD")


def to_lists[S: Terms](count: Term, fields: S, /) -> S:
    """Evaluates a record of indexed fields as lists of one length."""
    section = ZoneSection.LIST
    return projected(fields, itemized(Expr(kind=bpy.types.GeometryNodeFieldToList, inputs=(("Count", count),)), section, fields), section, lambda _: "LIST")


def closure_lists[S: Terms](count: Term, body: Callable[[Expr], S], /) -> S:
    """Evaluates a body once per index as lists, where its terms need more than a field can hold."""
    section = ZoneSection.LIST
    closure = closure_zone({"Index": INDEX.at(0, structure_type="SINGLE")}, lambda held: body(held["Index"]))
    evaluated = (msgspec.structs.replace(item, structure_type="SINGLE") if item.structure_type == "AUTO" else item for item in items(section, closure.results))
    node = Expr(kind=bpy.types.GeometryNodeClosureToList, inputs=(("Count", count), ("Closure", closure.value)), content=Some(ZoneItems.of(section, evaluated)))
    return projected(closure.results, node, section, lambda _: "LIST")


def to_grids[S: Terms](topology: Term, fields: S, /, *, topology_type: type[bpy.types.NodeSocket] | None = None) -> S:
    """Evaluates a record of fields over an existing grid's active voxels."""
    section = ZoneSection.GRID
    node = Expr(kind=bpy.types.GeometryNodeFieldToGrid, members={"data_type": DATA_TYPES[base_socket(topology_type or widest(topology))]}, inputs=(("Topology", topology),))
    return projected(fields, itemized(node, section, fields), section, lambda _: "GRID")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INDEX", "POSITION", "STORED_ATTRIBUTES", "W", "at_index", "attribute_type", "capture", "closure_lists", "column", "column_or", "stored", "to_grids", "to_lists"]
