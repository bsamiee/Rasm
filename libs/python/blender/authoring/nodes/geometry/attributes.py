"""Attributes of a geometry, in geometry nodes and in a shader, and fields evaluated as lists and grids."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
from expression import Some
import msgspec.structs
import numpy

from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import Expr, Input, socket_type_of
from rasm.nodes.expressions.zones import closure_zone, InputRecord, itemized, items, projected
from rasm.nodes.interfaces.items import ItemCollection, SocketItems
from rasm.nodes.interfaces.socket_types import base_socket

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


def named_attribute(name: Input, socket_type: type[bpy.types.NodeSocket] | None = None, *, default: Input = None) -> Expr:
    """Reads a named attribute as a native field in the receiving geometry context, whether it exists at output `Exists`, or its default on geometry without it."""
    shape = socket_type or socket_type_of(default)
    field = Expr.of(bpy.types.GeometryNodeInputNamedAttribute, name, socket="Attribute", socket_type=shape, structure_type="FIELD", data_type=STORED_ATTRIBUTES[base_socket(shape)][0])
    return field if default is None else switch(field.at("Exists", bpy.types.NodeSocketBool), default, field)


def shader_attribute(name: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /, *, source: Literal["GEOMETRY", "OBJECT", "INSTANCER", "VIEW_LAYER"] = "GEOMETRY") -> Expr:
    """Reads an attribute of the mesh, the object, its instance or the view layer in a shader, zero where that lacks it."""
    outputs = {bpy.types.NodeSocketFloat: "Fac", bpy.types.NodeSocketVector: "Vector", bpy.types.NodeSocketColor: "Color"}
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": source, "attribute_name": name}, socket=outputs[socket_type], socket_type=socket_type)


INDEX: Final = Expr.of(bpy.types.GeometryNodeInputIndex, socket_type=bpy.types.NodeSocketInt, structure_type="FIELD")
POSITION: Final = named_attribute("position", bpy.types.NodeSocketVector)


def capture_attribute[S: InputRecord](geometry: Input, domain: "rna_enums.AttributeDomainItems", fields: S, /, *, selection: Input = True) -> tuple[Expr, S]:
    """Evaluates a record or mapping of fields on a geometry domain and returns the geometry and anonymous attributes."""
    section, given = ItemCollection.CAPTURE, (("Geometry", geometry), ("Selection", selection))
    held = itemized(Expr(kind=bpy.types.GeometryNodeCaptureAttribute, inputs=given, members={"domain": domain}, socket="Geometry", socket_type=bpy.types.NodeSocketGeometry), section, fields)
    return held, projected(fields, held, section, lambda _: "FIELD")


# --- [EVALUATION]


def field_to_list[S: InputRecord](count: Input, fields: S, /) -> S:
    """Evaluates a record of indexed fields as lists of one length."""
    section = ItemCollection.LIST
    return projected(fields, itemized(Expr(kind=bpy.types.GeometryNodeFieldToList, inputs=(("Count", count),)), section, fields), section, lambda _: "LIST")


def closure_to_list[S: InputRecord](count: Input, body: Callable[[Expr], S], /) -> S:
    """Evaluates a body once per index as lists, where its terms need more than a field can hold."""
    section = ItemCollection.LIST
    closure = closure_zone({"Index": INDEX.at(0, structure_type="SINGLE")}, lambda held: body(held["Index"]))
    evaluated = (msgspec.structs.replace(item, structure_type="SINGLE") if item.structure_type == "AUTO" else item for item in items(section, closure.results))
    node = Expr(kind=bpy.types.GeometryNodeClosureToList, inputs=(("Count", count), ("Closure", closure.value)), content=Some(SocketItems.of(section, evaluated)))
    return projected(closure.results, node, section, lambda _: "LIST")


def field_to_grid[S: InputRecord](topology: Input, fields: S, /) -> S:
    """Evaluates a record of fields over an existing grid's active voxels."""
    section = ItemCollection.GRID
    return projected(fields, itemized(Expr.of(bpy.types.GeometryNodeFieldToGrid, topology), section, fields), section, lambda _: "GRID")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["INDEX", "POSITION", "capture_attribute", "closure_to_list", "field_to_grid", "field_to_list", "named_attribute", "shader_attribute"]
