"""Fields over the attributes, mesh and surroundings of a geometry, and fields evaluated as lists and grids."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
import msgspec
import numpy

from rasm.nodes.expressions.conditions import compare, switch
from rasm.nodes.expressions.values import Expr, Input, socket_type_of, vector_math
from rasm.nodes.expressions.zones import closure_zone, InputRecord, itemized, items, mapped, projected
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

# --- [TYPES] ----------------------------------------------------------------------------


class EdgeFaces(msgspec.Struct, frozen=True, kw_only=True):
    """Corners and faces on both sides of an edge."""

    first: Expr
    second: Expr
    left: Expr
    right: Expr
    shared: Expr
    boundary: Expr

    @classmethod
    def of(cls, chart: Input, /) -> "EdgeFaces":
        """Resolves the two faces of each edge, shared where both lie in one chart."""
        first, second = (Expr.of(bpy.types.GeometryNodeCornersOfEdge, None, None, order) for order in (0, 1))
        left, right = (Expr.of(bpy.types.GeometryNodeFaceOfCorner, corner) for corner in (first, second))
        count, same = first.at("Total"), compare("EQUAL", _on_face(chart, left), _on_face(chart, right))
        shared = compare("EQUAL", count, 2) & (compare("NOT_EQUAL", left, right) & same)
        return cls(first=first, second=second, left=left, right=right, shared=shared, boundary=compare("EQUAL", count, 1))

    def sides(self, value: Input, /) -> tuple[Expr, Expr]:
        """Reads a face field on the left and right of the edge."""
        return _on_face(value, self.left), _on_face(value, self.right)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ATTRIBUTES]


def named_attribute(name: Input, socket_type: type[bpy.types.NodeSocket] | None = None, *, default: Input = None) -> Expr:
    """Reads a named attribute as a native field in the receiving geometry context, whether it exists at output `Exists`, or its default on geometry without it."""
    shape = socket_type or socket_type_of(default)
    field = Expr.of(bpy.types.GeometryNodeInputNamedAttribute, name, socket="Attribute", socket_type=shape, structure_type="FIELD", data_type=STORED_ATTRIBUTES[base_socket(shape)][0])
    return field if default is None else switch(field.at("Exists", bpy.types.NodeSocketBool), default, field)


def shader_attribute(name: str, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /, *, source: Literal["GEOMETRY", "OBJECT", "INSTANCER", "VIEW_LAYER"] = "GEOMETRY") -> Expr:
    """Reads an attribute of the mesh, the object, its instance or the view layer in a shader, zero where that lacks it. Any other type is read as a number, as Blender does."""
    shape = base_socket(socket_type)
    output = "Vector" if shape is bpy.types.NodeSocketVector else "Color" if shape is bpy.types.NodeSocketColor else "Fac"
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": source, "attribute_name": name}, socket=output, socket_type=bpy.types.NodeSocketFloat if output == "Fac" else shape)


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
    node = Expr(kind=bpy.types.GeometryNodeClosureToList, inputs=(("Count", count), ("Closure", closure.value)), content=SocketItems.of(section, evaluated))
    return projected(closure.results, node, section, lambda _: "LIST")


def field_to_grid[S: InputRecord](topology: Input, fields: S, /) -> S:
    """Evaluates a record of fields over an existing grid's active voxels."""
    section = ItemCollection.GRID
    return projected(fields, itemized(Expr.of(bpy.types.GeometryNodeFieldToGrid, topology), section, fields), section, lambda _: "GRID")


# --- [MESHES]


def _on_face(value: Input, face: Expr, /) -> Expr:
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, face, domain="FACE")


def next_edge_value(value: Input, /) -> Expr:
    """Reads the value on the outgoing edge at a corner."""
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, value, Expr.of(bpy.types.GeometryNodeEdgesOfCorner), domain="EDGE")


def face_corner_sum(value: Input, /) -> Expr:
    """Sums the corners of each face."""
    total = Expr.of(bpy.types.GeometryNodeAccumulateField, value, Expr.of(bpy.types.GeometryNodeFaceOfCorner, INDEX), socket="Total", domain="CORNER")
    return Expr.of(bpy.types.GeometryNodeFieldAtIndex, total, Expr.of(bpy.types.GeometryNodeCornersOfFace), domain="CORNER")


def sum_points_on_faces[S: InputRecord](mesh: Input, arrivals: Input, destination: Expr, values: S, /) -> S:
    """Sums a record of arriving points on the face each names, zero on a face none reaches."""
    faces = Expr.of(bpy.types.GeometryNodePoints, Expr.of(bpy.types.GeometryNodeAttributeDomainSize, mesh, socket="Face Count"))
    sites, site = capture_attribute(faces, "POINT", {"Face": INDEX, "Receives": compare("GREATER_EQUAL", INDEX, 0)})
    points, (face, held) = capture_attribute(arrivals, "POINT", (destination, values))
    group = Expr.of(bpy.types.FunctionNodeIntegerMath, site["Face"], face, operation="ADD")
    joined = Expr.of(bpy.types.GeometryNodeJoinGeometry, (sites, points))
    merged, sums = capture_attribute(joined, "POINT", mapped(held, lambda value: Expr.of(bpy.types.GeometryNodeAccumulateField, value, group, socket="Total", domain="POINT")))
    totals = Expr.of(bpy.types.GeometryNodeSeparateGeometry, merged, site["Receives"])
    return mapped(sums, lambda value: Expr.of(bpy.types.GeometryNodeSampleIndex, totals, value, INDEX))


# --- [OBJECTS]


def self_object_transform() -> Expr:
    """Reads the world transform of the object receiving the modifier."""
    return Expr.of(bpy.types.GeometryNodeObjectInfo, Expr.of(bpy.types.GeometryNodeSelfObject), socket="Transform")


def transform_geometry(geometry: Input, frame: Input, /) -> Expr:
    """Transforms geometry by a matrix."""
    return Expr(kind=bpy.types.GeometryNodeTransform, inputs=(("Geometry", geometry), ("Mode", "Matrix"), ("Transform", frame)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)


def object_geometry(source: Input, frame: Expr, /) -> Expr:
    """Realizes an object's geometry in the coordinates a world-space frame leads to."""
    info = Expr.of(bpy.types.GeometryNodeObjectInfo, source, socket="Geometry")
    return transform_geometry(Expr.of(bpy.types.GeometryNodeRealizeInstances, info), frame @ info.at("Transform"))


def sample_at_nearest(geometry: Input, field: Input, position: Input, /, *, domain: "rna_enums.AttributeDomainItems" = "POINT") -> Expr:
    """Samples a field on the element whose center lies nearest to a position."""
    return Expr.of(bpy.types.GeometryNodeSampleIndex, geometry, field, Expr.of(bpy.types.GeometryNodeSampleNearest, geometry, position, domain=domain), domain=domain)


def raycast(target: Input, origin: Input, offset: Expr, value: Input = 0, /) -> Expr:
    """Reports a hit along a finite ray, with the field at output `Attribute` and the hit's own outputs beside, whole numbers and flags read unmixed."""
    blend = "Nearest" if socket_type_of(value) in {bpy.types.NodeSocketInt, bpy.types.NodeSocketBool} else "Interpolated"
    return Expr.of(bpy.types.GeometryNodeRaycast, target, value, blend, origin, offset, vector_math("LENGTH", offset), socket="Is Hit")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "INDEX",
    "POSITION",
    "EdgeFaces",
    "capture_attribute",
    "closure_to_list",
    "face_corner_sum",
    "field_to_grid",
    "field_to_list",
    "named_attribute",
    "next_edge_value",
    "object_geometry",
    "raycast",
    "sample_at_nearest",
    "self_object_transform",
    "shader_attribute",
    "sum_points_on_faces",
    "transform_geometry",
]
